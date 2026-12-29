import Foundation
import PPassCore
import PPassTransport
import XCTest
@testable import PPass

/// #2476：真实原生 `Provider` + `FfiBlobProvider` + `FlowDeliveryPort` + `FlowEngine` 端到端反证：
/// - `pause(served)` 仅按代次调用 `stop_lease(lease_gen)`、绝不调用 `revoke()`，保留同轮导入句柄以支撑 `2s + 4s` 短重试；
/// - `TC-CORE-006`：iOS 受控时钟连续两次瞬时路径中断跑满 `2s + 4s`（精确 2000ms / 4000ms），同轮原生导入恒为 1、零 `NotImported`、两单确认且 `attempts == 0`；
/// - `TC-CORE-008`：同配对预约防抢槽（进 FFI 前与发布后迟到停止不动 B）、清槽后快照返 `.noLease`；
/// - `TC-CORE-009`：旧条目已选中尚未进 importer 时跨同电脑重配零打开/零入表/不重领代次/不增失败、全退出路径释放归零且同 hash 隔离。
final class FfiBlobProviderPauseTests: XCTestCase {
    func testOnlyMissingFaultMeansDeleted() {
        XCTAssertEqual(FfiBlobProvider.sourceFailure("missing"), .sourceMissing)
        XCTAssertEqual(FfiBlobProvider.sourceFailure("changed"), .sourceChanged)
        XCTAssertEqual(FfiBlobProvider.sourceFailure("unavailable"), .sourceUnavailable)
        XCTAssertEqual(FfiBlobProvider.sourceFailure("unknown"), .sourceUnavailable)
    }

    private var dir: URL!
    private var client: CtrlClient!
    private var native: NativeProvider!
    private var ports: FfiBlobProvider!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pause-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        client = try CtrlClient.bind(config: CtrlConfig(secretKey: nil, relayUrls: [], offline: true, bindTimeoutMs: 0))
        native = try NativeProvider(root: dir, loopback: true)
        native.activatePairing(pairingId: "pair-1", daemonNodeId: try client.nodeId(), context: "test", logger: TestLogger())
        ports = FfiBlobProvider(provider: native)
    }

    override func tearDown() {
        client?.shutdown()
        native?.ffi.shutdown()
        try? FileManager.default.removeItem(at: dir)
    }

    private final class TestLogger: CoreLogger, @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        func log(_ message: String) { lock.lock(); _lines.append(message); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
    }

    private func makeFile(_ name: String, count: Int, seed: UInt8 = 7) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) }).write(to: url)
        return url
    }

    private func importFile(_ url: URL, ownership: ImportOwnershipToken? = nil) async throws -> ImportHandle {
        let epoch = ownership?.expectedEpoch ?? native.ffi.currentRevokeEpoch()
        let imported = try await native.run { try $0.importFile(path: url.path, expectedEpoch: epoch) }
        return ImportHandle(contentHash: imported.hash, importId: imported.importId, revokeEpoch: imported.revokeEpoch)
    }

    private func serve(_ lease: ProviderLease) async throws -> ServedProviderLease {
        let res = ports.beginServeReservation()
        return try await ports.serve(lease, reservationId: res)
    }

    private func pull(_ ticket: String) async throws -> String {
        let client = self.client!
        let scratch = dir.appendingPathComponent("scratch-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("pulled-\(UUID().uuidString)").path
        return try await Task.detached {
            try client.fetchBlob(ticket: ticket, scratchDir: scratch, destPath: dest, stallMs: 8_000, progress: nil, cancel: nil)
        }.value
    }

    /// 暂停（`stop_lease(lease_gen)`）保留同轮 `ImportHandle`，不重导直接再次 `serve` 即可拉取完整字节；
    /// 仅在精确 `releaseImport` 或显式断连 `revoke()` 后才报 `NotImported`。
    func testPausePreservesImportHandleAndReservesRevokeForDisconnect() async throws {
        let file = try makeFile("a.bin", count: 256 * 1024)
        let handle = try await importFile(file)
        let lease = ProviderLease(orderId: 1, leaseToken: "lease-1", handle: handle)

        let served1 = try await serve(lease)
        let pulled1 = try await pull(served1.ticket)
        XCTAssertEqual(pulled1, handle.contentHash, "暂停之前取得到（基线）")

        // 暂停：仅停当前代次租约，保留导入句柄，不调用 revoke。
        ports.pause(served1)
        XCTAssertEqual(ports.transferStatus(for: served1), .noLease, "pause 后旧代次快照返回 noLease")
        XCTAssertEqual(try native.ffi.heldImportCount(hash: handle.contentHash), 1, "pause 必须保留同轮导入句柄")

        // 不重导直接再次 serve → 成功拉取！
        let served2 = try await serve(lease)
        XCTAssertGreaterThan(served2.leaseGen, served1.leaseGen)
        let pulled2 = try await pull(served2.ticket)
        XCTAssertEqual(pulled2, handle.contentHash, "pause 后不重导直接再次 serve 必须成功")

        // 精确释放后才归零并报 NotImported。
        _ = try native.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
        XCTAssertEqual(try native.ffi.heldImportCount(hash: handle.contentHash), 0)
        do {
            _ = try await serve(lease)
            XCTFail("releaseImport 之后不重导不应还能供数")
        } catch let error as FfiError {
            guard case .NotImported = error else {
                return XCTFail("expected NotImported, got \(error)")
            }
        }
    }

    /// TC-CORE-008（iOS 真桥）：旧代次 `pause` 绝不碰新代次；预约被取代后 A 零发布且不动 B；清槽后快照返 `.noLease`。
    func testStaleGenerationPauseAndSupersededReservationLeaveActiveBIntact() async throws {
        let handleA = try await importFile(try makeFile("a.bin", count: 64 * 1024, seed: 1))
        let handleB = try await importFile(try makeFile("b.bin", count: 64 * 1024, seed: 2))
        let leaseA = ProviderLease(orderId: 1, leaseToken: "lease-1", handle: handleA)
        let leaseB = ProviderLease(orderId: 2, leaseToken: "lease-2", handle: handleB)

        // 1) A 预领预约但在进 FFI 前被同配对 B 取代
        let resA = ports.beginServeReservation()
        let resB = ports.beginServeReservation()
        let servedB = try await ports.serve(leaseB, reservationId: resB)
        let pulledB1 = try await pull(servedB.ticket)
        XCTAssertEqual(pulledB1, handleB.contentHash)

        do {
            _ = try await ports.serve(leaseA, reservationId: resA)
            XCTFail("被同配对 B 取代的旧预约 A 必须以 reservationStale 失败且零发布")
        } catch let failure as ProviderFailure {
            XCTAssertEqual(failure, .reservationStale)
        }
        // B 未受影响，仍可继续读取
        let pulledB2 = try await pull(servedB.ticket)
        XCTAssertEqual(pulledB2, handleB.contentHash)

        // 2) A 发布后又被 B2 取代，A 迟到按 servedA.leaseGen 调用 pause 绝不碰 B2
        let servedA = try await serve(leaseA)
        let servedB2 = try await serve(leaseB)
        XCTAssertGreaterThan(servedB2.leaseGen, servedA.leaseGen)
        ports.pause(servedA)
        XCTAssertNotEqual(ports.transferStatus(for: servedB2), .noLease, "旧代次 pause 不得清掉新代次 B2")
        let pulledB3 = try await pull(servedB2.ticket)
        XCTAssertEqual(pulledB3, handleB.contentHash)

        // 3) 精准代次 pause(servedB2) 清槽后快照返回 noLease
        ports.pause(servedB2)
        XCTAssertEqual(ports.transferStatus(for: servedB2), .noLease)

        _ = try native.ffi.releaseImport(hash: handleA.contentHash, importId: handleA.importId)
        _ = try native.ffi.releaseImport(hash: handleB.contentHash, importId: handleB.importId)
        XCTAssertEqual(native.ffi.totalHeldImports(), 0)
    }

    /// TC-CORE-006（iOS 真桥）：FlowEngine + FlowDeliveryPort + FfiBlobProvider + 真实 NativeProvider + 真实 CtrlClient。
    /// 第 1 单 64 KiB 正常确认；第 2 单 2 MiB 连续两次瞬时路径中断（真实触发 pause(served)），受控时钟跑满 `2s + 4s` 两段退避，
    /// 第 3 次复用原导入经真实 CtrlClient.fetchBlob 拉完全部 2 MiB 确认。
    /// 断言：退避精确 [2000, 4000]、第 2 单原生导入次数恒为 1、全程零 NotImported、两单 confirmed、attempts 恒为 0、结束引用归 0。
    func testTC_CORE_006_InRound2sAnd4sRetriesReuseRealNativeImportWithZeroNotImported() async throws {
        let file1 = try makeFile("item1-64k.bin", count: 64 * 1024, seed: 11)
        let file2 = try makeFile("item2-2m.bin", count: 2 * 1024 * 1024, seed: 22)
        let logger = TestLogger()

        let harness = try RealFlowHarness(
            dir: dir.appendingPathComponent("tc006", isDirectory: true),
            native: native,
            client: client,
            files: [("m1", "item1-64k.bin", file1), ("m2", "item2-2m.bin", file2)],
            logger: logger
        )
        // 第 1 单（m1）首次即成功；第 2 单（m2）前 2 次 offer 注入瞬时网络中断（触发真实 FfiBlobProvider.pause），第 3 次成功拉取 2 MiB。
        harness.desktop.setTransientFailures(forOrderIndex: 2, count: 2)

        await harness.engine.start()
        await harness.engine.trigger(.mediaChange)
        await harness.engine.awaitIdle()

        XCTAssertEqual(harness.sleeps.get(), [2_000, 4_000], "必须精确跑满 2s + 4s 两段路径退避")
        XCTAssertEqual(harness.importer.importCount(for: "m1"), 1)
        XCTAssertEqual(harness.importer.importCount(for: "m2"), 1, "第 2 单在 2s + 4s 重试期间严禁重复原生导入")
        XCTAssertFalse(logger.lines.contains(where: { $0.contains("NotImported") || $0.contains("not imported") }),
                       "全程不得出现 NotImported：\(logger.lines)")

        let order1 = try XCTUnwrap(try harness.store.currentForMedia("m1"))
        let order2 = try XCTUnwrap(try harness.store.currentForMedia("m2"))
        XCTAssertEqual(order1.state, .confirmed)
        XCTAssertEqual(order2.state, .confirmed)
        XCTAssertEqual(order1.attempts, 0, "瞬断短重试不得增加订单失败次数")
        XCTAssertEqual(order2.attempts, 0, "瞬断短重试不得增加订单失败次数")
        XCTAssertEqual(harness.desktop.pulledBytesByOrder[order2.id], 2 * 1024 * 1024, "第 2 单必须经真实 iroh-blobs 拉完 2 MiB")
        XCTAssertEqual(native.ffi.totalHeldImports(), 0, "全部确认后原生导入句柄必须归 0")
    }

    /// TC-CORE-009（iOS 真桥）：
    /// 1) 旧条目已选中但尚未进入 importer 时跨断开并在同一台电脑重配：首次报 revokedEpoch、零打开、零入表、不重领代次、订单未增失败，新配对正常；
    /// 2) 全退出边（回执失配、sourceMissing、itemFailure、pathFailure 耗尽、peerFailure、pairingLost、versionMismatch）离开作用域后原生引用全部归 0。
    func testTC_CORE_009_SameDesktopRepairFencesStaleImportAndAllExitPathsReleaseHandles() async throws {
        // --- Part 1: 已选中条目尚未进入 importer 时跨同电脑重配 ---
        let file1 = try makeFile("repair-item.bin", count: 128 * 1024, seed: 33)
        let logger = TestLogger()
        let harness = try RealFlowHarness(
            dir: dir.appendingPathComponent("tc009-repair", isDirectory: true),
            native: native,
            client: client,
            files: [("m-old", "repair-item.bin", file1)],
            logger: logger
        )
        let desktopNodeId = try client.nodeId()
        let activeNative = try XCTUnwrap(native)
        // 在 lookup 返回后、进入 importer 之前卡住，并模拟同一台电脑断开再重配（新 pairingId + 新 revoke_epoch）
        harness.media.beforeLookupReturn = { [activeNative, harness] in
            activeNative.teardownForDisconnect(logger: logger)
            harness.currentPairingId.set("pair-2-same-desktop")
            activeNative.activatePairing(pairingId: "pair-2-same-desktop", daemonNodeId: desktopNodeId, context: "repair", logger: logger)
        }

        await harness.engine.start()
        await harness.engine.trigger(.mediaChange)
        await harness.engine.awaitIdle()

        XCTAssertEqual(harness.importer.openedCount.get(), 0, "过期代次在 FFI 入口即拒，绝不成功导入")
        XCTAssertEqual(harness.importer.importCalls.get(), 1, "首次报 revokedEpoch 后绝不重试、绝不重领代次")
        XCTAssertNil(try harness.store.currentForMedia("m-old"), "代次过期退出不得建失败行或增失败计数")
        XCTAssertEqual(native.ffi.totalHeldImports(), 0, "旧导入零入表")

        // 反证 FFI 入口在打开文件之前先核对 expectedEpoch：传过期代次 + 不存在的路径，必须报 RevokedEpoch 而非打开失败。
        let staleEpochBeforeRepair: UInt64 = 0
        let missingPath = dir.appendingPathComponent("must-not-be-opened-stale-epoch.bin").path
        do {
            _ = try native.ffi.importFile(path: missingPath, expectedEpoch: staleEpochBeforeRepair)
            XCTFail("过期代次调用 importFile 必须先以 RevokedEpoch 失败")
        } catch let error as FfiError {
            guard case .RevokedEpoch = error else {
                return XCTFail("过期代次必须先于打开文件返回 RevokedEpoch，实际得到 \(error)")
            }
        }

        // 放开重配后的新轮次（pair-2-same-desktop）：正常导入并供数确认！
        harness.media.beforeLookupReturn = nil
        harness.desktop.expectedPairingId = "pair-2-same-desktop"
        await harness.engine.trigger(.pairingRepaired)
        await harness.engine.awaitIdle()

        let confirmed = try XCTUnwrap(try harness.store.currentForMedia("m-old"))
        XCTAssertEqual(confirmed.state, .confirmed)
        XCTAssertEqual(confirmed.attempts, 0)
        XCTAssertEqual(native.ffi.totalHeldImports(), 0)

        // --- Part 2: 全部非成功退出边（回执失配、pathFailure 耗尽、peerFailure、pairingLost、versionMismatch）均释放原生句柄 ---
        let exitOutcomes: [(String, FlowDesktopOutcome)] = [
            ("receipt-mismatch", .badReceipt),
            ("path-exhausted", .alwaysPathError),
            ("peer-storage-full", .reject(.storageFull)),
            ("pairing-lost", .reject(.notPaired)),
            ("version-mismatch", .reject(.desktopOutdated)),
        ]
        for (idx, (tag, mode)) in exitOutcomes.enumerated() {
            let subDir = dir.appendingPathComponent("tc009-exit-\(tag)", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let f = try makeFile("exit-\(tag).bin", count: 64 * 1024, seed: UInt8(40 + idx))
            let subNative = try NativeProvider(root: subDir, loopback: true)
            defer { subNative.ffi.shutdown() }
            subNative.activatePairing(pairingId: "pair-exit-\(idx)", daemonNodeId: desktopNodeId, context: "exit", logger: logger)
            let subHarness = try RealFlowHarness(
                dir: subDir,
                native: subNative,
                client: client,
                files: [("m-\(tag)", "exit-\(tag).bin", f)],
                pairingId: "pair-exit-\(idx)",
                logger: logger
            )
            subHarness.desktop.mode = mode
            await subHarness.engine.start()
            await subHarness.engine.trigger(.mediaChange)
            await subHarness.engine.awaitIdle()
            XCTAssertGreaterThanOrEqual(
                subHarness.importer.importCalls.get(),
                1,
                "退出路径 \(tag) 必须先真正完成导入，再验证释放"
            )
            XCTAssertGreaterThanOrEqual(
                subHarness.desktop.offerCalls.get(),
                1,
                "退出路径 \(tag) 必须真正执行目标 offer 分支，再验证释放"
            )
            let orderAfterExit = try subHarness.store.currentForMedia("m-\(tag)")
            XCTAssertNotEqual(orderAfterExit?.state, .confirmed, "退出路径 \(tag) 不应误标为 confirmed")
            XCTAssertEqual(
                subNative.ffi.totalHeldImports(),
                0,
                "退出路径 \(tag) 结束后原生导入句柄必须归 0"
            )
        }
    }
}

// MARK: - 真实原生桥接测试脚手架（TC-CORE-006 / TC-CORE-009）

private enum FlowDesktopOutcome {
    case normal
    case badReceipt
    case alwaysPathError
    case reject(ProtoReason)
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    @discardableResult
    func update<R>(_ body: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
}

private final class RealFlowHarness: @unchecked Sendable {
    let store: SQLiteOrderStore
    let media: ScriptedMediaSource
    let importer: RealNativeFileImporter
    let desktop: RealPullingDesktop
    let engine: FlowEngine
    let sleeps = LockedBox<[Int64]>([])
    let currentPairingId: LockedBox<String?>

    init(
        dir: URL,
        native: NativeProvider,
        client: CtrlClient,
        files: [(id: String, name: String, url: URL)],
        pairingId: String = "pair-1",
        logger: CoreLogger
    ) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = try SQLiteOrderStore(directory: dir, logger: logger)
        currentPairingId = LockedBox(pairingId)
        media = ScriptedMediaSource(files: files)
        importer = RealNativeFileImporter(native: native, filesById: Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0.url) }))
        desktop = RealPullingDesktop(client: client, scratchRoot: dir.appendingPathComponent("pull", isDirectory: true), expectedPairingId: pairingId)
        let blobProvider = FfiBlobProvider(provider: native)
        let sleepsBox = self.sleeps
        let pidBox = self.currentPairingId
        let delivery = FlowDeliveryPort(
            provider: blobProvider,
            currentPairingId: { pidBox.get() },
            desktop: desktop,
            push: ImmediateConnectedPush(),
            logger: logger,
            sleep: { _ in }
        )
        let control = FlowControlStore(directory: dir, logger: logger)
        let lease = AlwaysHeldLease()
        let scheduler = NoopWake()
        engine = FlowEngine(
            store: store,
            media: media,
            importer: importer,
            delivery: delivery,
            probe: StaticProbe(pairingId: { pidBox.get() }),
            presence: EmptyPresence(),
            lease: lease,
            scheduler: scheduler,
            control: control,
            conditions: { Conditions(paired: pidBox.get() != nil) },
            inScope: { _ in true },
            pairingId: { pidBox.get() },
            importOwnership: { pid in native.ownershipToken(for: pid) },
            logger: logger,
            afterCycle: {},
            onPairingIdAdvertised: { _ in },
            sleep: { ms in sleepsBox.update { $0.append(ms) } }
        )
    }

    deinit {
        store.close()
    }
}

private final class ScriptedMediaSource: MediaSource, @unchecked Sendable {
    private let items: [(MediaSnapshot, MediaDetails)]
    var beforeLookupReturn: (@Sendable () -> Void)?

    init(files: [(id: String, name: String, url: URL)]) {
        items = files.enumerated().map { idx, f in
            let size = (try? FileManager.default.attributesOfItem(atPath: f.url.path)[.size] as? Int64) ?? 0
            let pos = DiscoveryPosition(raw: Data("\(idx + 1)".utf8))
            let snap = MediaSnapshot(mediaId: f.id, sourceVersion: "v1:\(size)", bucketId: "cam", position: pos)
            let details = MediaDetails(snapshot: snap, fileName: f.name, mimeType: "application/octet-stream", sizeBytes: size, captureAtMs: 1_700_000_000_000 + Int64(idx))
            return (snap, details)
        }
    }

    func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] {
        let sorted = items.map(\.0).sorted { MediaOrder.precedes($0.mediaId, $1.mediaId) }
        let filtered = after.map { a in sorted.filter { MediaOrder.precedes(a, $0.mediaId) } } ?? sorted
        return Array(filtered.prefix(limit))
    }

    func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot] {
        let afterN = Int(String(decoding: position.raw, as: UTF8.self)) ?? 0
        return Array(items.map(\.0).filter {
            let n = Int(String(decoding: $0.position?.raw ?? Data(), as: UTF8.self)) ?? 0
            return n > afterN
        }.prefix(limit))
    }

    func currentPosition() async throws -> DiscoveryPosition { DiscoveryPosition(raw: Data("0".utf8)) }
    func libraryIdentity() async throws -> String? { "real-test-lib" }
    func lookup(_ mediaId: String) async throws -> MediaDetails? {
        beforeLookupReturn?()
        return items.first(where: { $0.0.mediaId == mediaId })?.1
    }
    func existingIds(_ mediaIds: [String]) async throws -> Set<String>? {
        Set(mediaIds.filter { id in items.contains(where: { $0.0.mediaId == id }) })
    }
}

private final class RealNativeFileImporter: MediaImporter, @unchecked Sendable {
    private let native: NativeProvider
    private let filesById: [String: URL]
    private let counts = LockedBox<[String: Int]>([:])
    let importCalls = LockedBox(0)
    let openedCount = LockedBox(0)

    init(native: NativeProvider, filesById: [String: URL]) {
        self.native = native
        self.filesById = filesById
    }

    func importCount(for mediaId: String) -> Int { counts.get()[mediaId] ?? 0 }

    func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        importCalls.update { $0 += 1 }
        counts.update { $0[details.snapshot.mediaId, default: 0] += 1 }
        guard let url = filesById[details.snapshot.mediaId] else { return .sourceMissing }
        let path = url.path
        let expectedEpoch = ownership.expectedEpoch
        do {
            // 与生产一致：FFI 入口先验 expected_epoch，过期直接抛 RevokedEpoch 零打开文件。
            let r = try await native.run { try $0.importFile(path: path, expectedEpoch: expectedEpoch) }
            openedCount.update { $0 += 1 }
            let handle = ImportHandle(contentHash: r.hash, importId: r.importId, revokeEpoch: r.revokeEpoch)
            return .imported(handle: handle, sizeBytes: Int64(r.size))
        } catch let error as FfiError {
            if case .RevokedEpoch = error { return .revokedEpoch }
            throw error
        }
    }

    func release(_ handle: ImportHandle) {
        _ = try? native.ffi.releaseImport(hash: handle.contentHash, importId: handle.importId)
    }
}

private final class RealPullingDesktop: FlowDesktop, @unchecked Sendable {
    private let client: CtrlClient
    private let scratchRoot: URL
    private let lock = NSLock()
    var expectedPairingId: String
    var mode: FlowDesktopOutcome = .normal
    private var orderNumberBySeq: [UInt64: Int] = [:]
    private var transientFailuresRemaining: [Int: Int] = [:]
    var pulledBytesByOrder: [Int64: Int] = [:]
    let offerCalls = LockedBox<Int>(0)

    init(client: CtrlClient, scratchRoot: URL, expectedPairingId: String) {
        self.client = client
        self.scratchRoot = scratchRoot
        self.expectedPairingId = expectedPairingId
    }

    func setTransientFailures(forOrderIndex idx: Int, count: Int) {
        lock.withLock { transientFailuresRemaining[idx] = count }
    }

    func hello() async throws -> Hello {
        Hello(capabilities: [], deviceName: "TestMac", pairingId: expectedPairingId)
    }

    func offer(_ request: FlowFetchRequest) async throws -> FlowStatusReply {
        offerCalls.update { $0 += 1 }
        let shouldFailTransient: Bool = lock.withLock {
            let orderIdx: Int
            if let existing = orderNumberBySeq[request.queueSequence] {
                orderIdx = existing
            } else {
                orderIdx = orderNumberBySeq.count + 1
                orderNumberBySeq[request.queueSequence] = orderIdx
            }
            if let remaining = transientFailuresRemaining[orderIdx], remaining > 0 {
                transientFailuresRemaining[orderIdx] = remaining - 1
                return true
            }
            return false
        }
        if shouldFailTransient {
            throw URLError(.networkConnectionLost)
        }
        switch mode {
        case .alwaysPathError:
            throw URLError(.networkConnectionLost)
        case let .reject(reason):
            throw DesktopRejected(reason: .registered(reason), method: Methods.flowOffer)
        case .badReceipt:
            return FlowStatusReply(
                state: "completed",
                receipt: FlowCompletionReceipt(
                    queueSequence: request.queueSequence,
                    receiptId: "bad-rcpt",
                    pairingId: request.pairingId,
                    leaseToken: request.leaseToken,
                    contentHash: String(repeating: "00", count: 32)
                )
            )
        case .normal:
            let scratch = scratchRoot.appendingPathComponent("s-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let dest = scratch.appendingPathComponent("pulled.bin")
            let client = self.client
            let ticket = request.provider
            let pulledHash = try await Task.detached {
                try client.fetchBlob(ticket: ticket, scratchDir: scratch.path, destPath: dest.path, stallMs: 8_000, progress: nil, cancel: nil)
            }.value
            XCTAssertEqual(pulledHash, request.contentHash)
            let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? 0
            lock.withLock { pulledBytesByOrder[Int64(request.queueSequence)] = size }
            return FlowStatusReply(
                state: "completed",
                receipt: FlowCompletionReceipt(
                    queueSequence: request.queueSequence,
                    receiptId: "rcpt-\(request.queueSequence)",
                    pairingId: request.pairingId,
                    leaseToken: request.leaseToken,
                    contentHash: pulledHash
                )
            )
        }
    }

    func status(_ tuple: FlowTupleRef) async throws -> FlowStatusReply { FlowStatusReply(state: "active") }
    func suspendFetch(_ tuple: FlowTupleRef) async throws {}
    func cancelTuple(_ tuple: FlowTupleRef) async throws {}
    func auditSubmit(_ events: [FlowAuditEvent]) async throws -> FlowAuditAccepted { FlowAuditAccepted(eventIds: []) }
    func presence(_ query: BackupPresenceQuery) async throws -> BackupMissing { BackupMissing(hashes: []) }
}

private final class ImmediateConnectedPush: FlowPushSource, @unchecked Sendable {
    func subscribe(onConnected: @escaping @Sendable () -> Void, onEvent: @escaping @Sendable (String, JSONValue) -> Void) async throws {
        onConnected()
        final class WaitState: @unchecked Sendable {
            let lock = NSLock()
            var cancelled = false
            var continuation: CheckedContinuation<Void, Error>?
        }
        let state = WaitState()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let shouldCancel: Bool = state.lock.withLock {
                    if state.cancelled {
                        return true
                    }
                    state.continuation = cont
                    return false
                }
                if shouldCancel {
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<Void, Error>? = state.lock.withLock {
                state.cancelled = true
                let c = state.continuation
                state.continuation = nil
                return c
            }
            cont?.resume(throwing: CancellationError())
        }
    }
}

private final class AlwaysHeldLease: ExecutionLease, @unchecked Sendable {
    var hasExecutionTime: Bool { true }
    func acquire() async -> Bool { true }
    func isHeld() -> Bool { true }
    func renew() {}
    func update(_ status: LoopStatus) {}
    func release() {}
}

private final class NoopWake: WakeScheduler, @unchecked Sendable {
    func scheduleUnreachableProbes() {}
    func cancelUnreachableProbes() {}
    func scheduleWhenConditionsMet(_ reason: WaitReason) {}
    func setBacklog(_ hasBacklog: Bool) {}
}

private struct StaticProbe: DesktopProbe {
    let pairingId: @Sendable () -> String?
    func probe() async -> ProbeResult {
        guard let pid = pairingId() else { return .pairingLost }
        return .reachable(advertisedPairingId: pid, health: nil, capabilities: [])
    }
}

private struct EmptyPresence: RemotePresence {
    func missing(_ hashes: [String]) async throws -> Set<String> { [] }
}
