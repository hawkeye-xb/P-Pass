import Foundation
import PPassCore
import PPassTransport
import XCTest
@testable import PPass

/// 断开时 provider 清理。
/// 走真实的原生 provider + 控制端点（离线回环）：断开之后旧 ticket 拉不到、导入被放掉；重新配对（同一进程）之后
/// 重新导入 → 供数 → 取原图正常——与 同一套语义（stop + revoke 之后 handler 重建）。
final class DisconnectProviderTests: XCTestCase {
    private var dir: URL!
    private var client: CtrlClient!
    private var native: NativeProvider!
    private var ports: FfiBlobProvider!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("disconnect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        client = try CtrlClient.bind(config: CtrlConfig(secretKey: nil, relayUrls: [], offline: true, bindTimeoutMs: 0))
        native = try NativeProvider(root: dir, loopback: true)
        try native.ffi.setAllowedPeer(nodeId: try client.nodeId())
        ports = FfiBlobProvider(provider: native)
    }

    override func tearDown() {
        client?.shutdown()
        native?.ffi.shutdown()
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeFile(_ name: String, count: Int) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }).write(to: url)
        return url
    }

    private func importFile(_ url: URL) async throws -> ImportHandle {
        let epoch = native.ffi.currentRevokeEpoch()
        let r = try await native.run { try $0.importFile(path: url.path, expectedEpoch: epoch) }
        return ImportHandle(contentHash: r.hash, importId: r.importId, revokeEpoch: r.revokeEpoch)
    }

    private func serve(_ lease: ProviderLease) async throws -> ServedProviderLease {
        let res = ports.beginServeReservation()
        return try await ports.serve(lease, reservationId: res)
    }

    private func pull(_ ticket: String) async throws -> String {
        let client = self.client!
        let scratch = dir.appendingPathComponent("scratch").path
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("pulled-\(UUID().uuidString)").path
        return try await Task.detached {
            try client.fetchBlob(ticket: ticket, scratchDir: scratch, destPath: dest, stallMs: 3_000, progress: nil, cancel: nil)
        }.value
    }

    private final class LogLines: CoreLogger, @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func log(_ message: String) { lock.lock(); lines.append(message); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }

    /// 断开后：旧对端（桌面若仍持有旧 ticket）拉不到；导入被放掉（不重新导入不能供数）；旧租约快照返回 noLease。
    /// 反证：teardown 去掉 revoke → 末尾的「不重新导入不能供数」红；去掉 setAllowedPeer(nil) → 旧 ticket 仍拉得到，红。
    func testTeardownRefusesTheOldPeerAndDropsTheImports() async throws {
        let handle = try await importFile(try makeFile("a.bin", count: 256 * 1024))
        let lease = ProviderLease(orderId: 1, leaseToken: "lease-1", handle: handle)
        let served = try await serve(lease)
        let baseline = try await pull(served.ticket)
        XCTAssertEqual(baseline, handle.contentHash, "断开之前取得到（基线）")

        native.teardownForDisconnect(logger: LogLines())

        do {
            _ = try await pull(served.ticket)
            XCTFail("断开之后旧 ticket 不应还能拉到")
        } catch {}
        XCTAssertEqual(ports.transferStatus(for: served), .noLease, "断开清掉活跃租约")
        XCTAssertEqual(native.ffi.totalHeldImports(), 0, "断开清掉全部导入")
        do {
            _ = try await serve(lease)
            XCTFail("revoke 之后不重新导入不应还能供数")
        } catch {}
    }

    /// 重新配对（同一进程）：允许新对端 → 重新导入 → 供数 → 取原图正常。
    func testAfterTeardownAReconnectedPeerCanFetchOriginalsAgain() async throws {
        let file = try makeFile("a.bin", count: 256 * 1024)
        let handle = try await importFile(file)
        _ = try await serve(ProviderLease(orderId: 1, leaseToken: "lease-1", handle: handle))

        native.teardownForDisconnect(logger: LogLines())
        // 断开期间没有允许的对端：同一个对端此刻也拉不到。
        let reimported = try await importFile(file)
        let during = try await serve(ProviderLease(orderId: 1, leaseToken: "lease-2", handle: reimported))
        do {
            _ = try await pull(during.ticket)
            XCTFail("断开期间（允许对端为空）不应有人拉得到")
        } catch {}

        // 重新配对：paired() 里 setAllowedPeer(新对端)。
        try native.ffi.setAllowedPeer(nodeId: try client.nodeId())
        let again = try await importFile(file)
        let served = try await serve(ProviderLease(orderId: 1, leaseToken: "lease-3", handle: again))
        let pulled = try await pull(served.ticket)
        XCTAssertEqual(pulled, handle.contentHash, "重新配对后同进程取原图正常")
    }

    /// 断开清单驱动：`stopFlowRuntime` 不再是空函数——走 manifest 之后 provider 已撤销，且三个运行时都被调到。
    func testTheManifestDrivesTheProviderTeardown() async throws {
        let handle = try await importFile(try makeFile("a.bin", count: 64 * 1024))
        let lease = ProviderLease(orderId: 1, leaseToken: "lease-1", handle: handle)
        let served = try await serve(lease)
        _ = try await pull(served.ticket)

        var calls: [String] = []
        let logger = LogLines()
        let actions = DisconnectActions(
            stopFlow: { [native] in native!.teardownForDisconnect(logger: logger); calls.append("flow") },
            cancelWakes: { calls.append("wakes") },
            stopMedia: { calls.append("media") },
            clearThumbs: { calls.append("thumbs") })
        let root = dir.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try applyDisconnectManifest(root: root, runtime: actions, logger: logger)

        XCTAssertEqual(Set(calls), ["flow", "wakes", "media", "thumbs"])
        do {
            _ = try await serve(lease)
            XCTFail("断开清单执行后 provider 应已 revoke")
        } catch {}
    }

    /// setAllowedPeer 失败（node id 非法）必须留日志并返回 false；合法 id 返回 true 且不写日志。
    /// 反证：把 applyAllowedPeer 里的 logger.log 去掉 → 日志断言红；改回 `try?` 同样红。
    func testApplyAllowedPeerLogsFailure() throws {
        let log = LogLines()
        XCTAssertTrue(native.applyAllowedPeer(try client.nodeId(), context: "paired", logger: log))
        XCTAssertTrue(log.all.isEmpty)
        XCTAssertFalse(native.applyAllowedPeer("not-a-node-id", context: "paired", logger: log))
        XCTAssertEqual(log.all.count, 1)
        XCTAssertTrue(log.all[0].hasPrefix("paired: setAllowedPeer failed"), log.all.joined())
    }
}
