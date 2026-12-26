import Combine
@testable import PPass
@testable import PPassCore
import Photos
import SwiftUI
import UIKit
import XCTest

private func integrationHash(_ byte: UInt8) -> String {
    String(repeating: String(format: "%02x", byte), count: 32)
}

/// 确定性测试栅栏：仅基于 actor + sticky 状态控制等待与取消，绝不使用固定 `sleep` 或无锁 `Task.yield`。
private actor IntegrationAsyncGate {
    private var opened = false
    private var cancelled = false
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var onWaitStarted: (@Sendable () -> Void)?

    func wait(onStart: (@Sendable () -> Void)? = nil) async throws {
        if let onStart {
            onWaitStarted = onStart
        }
        onWaitStarted?()
        if cancelled { throw CancellationError() }
        if opened { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                } else if opened {
                    continuation.resume(returning: ())
                } else {
                    waiters.append(continuation)
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for w in pending { w.resume(returning: ()) }
    }

    func cancel() {
        cancelled = true
        let pending = waiters
        waiters.removeAll()
        for w in pending { w.resume(throwing: CancellationError()) }
    }
}

private protocol BodyInspectable {
    func erasedChildren() -> [Any]
}

extension BodyInspectable where Self: View {
    func erasedChildren() -> [Any] { [body] }
}

extension ForEach: BodyInspectable where Content: View {
    func erasedChildren() -> [Any] {
        data.map { content($0) as Any }
    }
}

extension SafeCleanupFootnote: BodyInspectable {}
extension SafeCleanupFolderReadOnlyBanner: BodyInspectable {}
extension SafeCleanupAlbumInlineBanner: BodyInspectable {}
extension SafeCleanupPreviewTile: BodyInspectable {}
extension SelectBadge: BodyInspectable {}
extension SafeCleanupReviewListView: BodyInspectable {}
extension SafeCleanupConfirmationContent: BodyInspectable {}
extension SafeCleanupResultContent: BodyInspectable {}
extension SafeCleanupErrorContent: BodyInspectable {}
extension PPButton: BodyInspectable {}

@MainActor
final class SafeCleanupIntegrationTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        suiteName = "ppass.tests.cleanup.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        L.reset()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppass-cleanup-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private final class StubPairing: PairingService {
        var currentStatus: PairingStatus
        var pairedAt: Int64?

        init(status: PairingStatus, pairedAt: Int64? = 1_700_000_000_000) {
            self.currentStatus = status
            self.pairedAt = pairedAt
        }

        func status() -> PairingStatus { currentStatus }
        func pairedAtMs() -> Int64? { pairedAt }
        func pair(code: String, onCode: @escaping PairCodeSink) async -> PairOutcome { .joined(firstTime: false) }
        func cancel() async {}
        func disconnect() async { currentStatus = .notPaired }
        func clearLocal() async { currentStatus = .notPaired }
    }

    private final class StubSafeCleanupService: SafeCleanupService {
        var peerRole: CleanupPeerRole
        var desktopCapability: CleanupDesktopCapability
        var scanSnapshot: SafeCleanupScanSnapshot
        var pool: SafeCleanupSnapshotPool
        var cloudOptimizedCountOverride: Int?
        var executeDeletionOverride: ((SafeCleanupVerifiedPlan) -> SafeCleanupExecutionResult)?

        private(set) var refreshCapabilityCallCount = 0
        private(set) var loadPoolCallCount = 0
        private(set) var scanCallCount = 0
        private(set) var detectCloudCallCount = 0
        private(set) var verifyCallCount = 0
        private(set) var deleteCallCount = 0

        init(
            peerRole: CleanupPeerRole = .member,
            desktopCapability: CleanupDesktopCapability = .supported,
            scanSnapshot: SafeCleanupScanSnapshot = .empty,
            pool: SafeCleanupSnapshotPool = .empty
        ) {
            self.peerRole = peerRole
            self.desktopCapability = desktopCapability
            self.scanSnapshot = scanSnapshot
            self.pool = pool
        }

        func refreshDesktopCapability() async {
            refreshCapabilityCallCount += 1
        }

        func loadPool() async -> SafeCleanupSnapshotPool {
            loadPoolCallCount += 1
            return pool
        }

        func detectCloudOptimizedCount(for candidates: [SafeCleanupCandidate]) async -> Int {
            detectCloudCallCount += 1
            if let override = cloudOptimizedCountOverride {
                return override
            }
            return candidates.filter { !$0.locallyAvailable }.count
        }

        func scan(scope: SafeCleanupScope, options: CleanupFilterOptions) async -> SafeCleanupScanSnapshot {
            scanCallCount += 1
            return scanSnapshot
        }

        func verify(candidates: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome {
            verifyCallCount += 1
            return .readyToDelete(SafeCleanupVerifiedPlan(verifiedCandidates: candidates, skippedMissingCount: 0))
        }

        func executeDeletion(
            plan: SafeCleanupVerifiedPlan,
            onProgress: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
        ) async throws -> SafeCleanupExecutionResult {
            deleteCallCount += 1
            if let override = executeDeletionOverride {
                return override(plan)
            }
            return SafeCleanupExecutionResult(
                deletedCount: plan.verifiedCandidates.count,
                freedBytes: plan.totalEstimatedBytes,
                committedBatches: 1,
                totalBatches: 1,
                skippedMissingCount: 0,
                skippedCannotDeleteCount: 0,
                cancelledMidWay: false,
                includesCloudOptimizedItems: plan.hasCloudOptimizedItems
            )
        }

        func thumbnail(for candidate: SafeCleanupCandidate, targetPx: Int) async -> UIImage? {
            nil
        }
    }

    private final class FixedVerifier: SafeCleanupCapabilityVerifying, @unchecked Sendable {
        let binding = VerifyBinding(
            pairingId: "pair-int",
            libraryId: "0123456789abcdef0123456789abcdef",
            daemonInstanceId: "fedcba9876543210fedcba9876543210",
            rootFingerprint: integrationHash(0xef)
        )
        func checkDesktopCapability() async throws {}
        func verifyPresent(hashes: [String], expectedBinding: VerifyBinding?) async throws -> AssetVerifyPresentReply {
            AssetVerifyPresentReply(verified: hashes, missing: [], binding: binding)
        }
    }

    private final class ScriptedDeleter: SystemPhotoDeleting, @unchecked Sendable {
        private let lock = NSLock()
        private var index = 0
        private let outcomes: [SystemDeleteHandoffOutcome?]
        private let onBatchStart: ((Int) -> Void)?

        init(outcomes: [SystemDeleteHandoffOutcome?], onBatchStart: ((Int) -> Void)? = nil) {
            self.outcomes = outcomes
            self.onBatchStart = onBatchStart
        }

        func prepareDeleteBatch(_ candidates: [SafeCleanupCandidate], batchAttemptId: String) async throws -> PreparedDeleteBatch {
            PreparedDeleteBatch(batchAttemptId: batchAttemptId, submittedCandidates: candidates)
        }

        func executePreparedDeleteBatch(
            _ prepared: PreparedDeleteBatch,
            preHandoffCheck: @Sendable () -> PreHandoffCheckFailure?
        ) async throws -> SystemDeleteHandoffOutcome {
            if let failure = preHandoffCheck() {
                return .abortedBeforeSystemCall(failure)
            }
            let batchIdx = lock.withLock { () -> Int in
                let current = index
                index += 1
                return current
            }
            onBatchStart?(batchIdx)
            guard batchIdx < outcomes.count, let scripted = outcomes[batchIdx] else {
                return .deleted(deletedIdentifiers: Set(prepared.submittedIds))
            }
            return scripted
        }
    }

    private struct FakeOriginalReader: LocalOriginalReading {
        func currentPhotoAccess() -> LocalPhotoLibraryAccess { .full }
        func thumb(mediaId: String, sourceVersion: String, isVideo: Bool, maxPx: Int) async -> UIImage? { nil }
        func copy(mediaId: String, sourceVersion: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool { false }
    }

    private final class StubLiveFeed: TimelineLiveFeed {
        private let state: TimelineLiveState

        init(connected: Bool) {
            var s = TimelineLiveState()
            s.connected = connected
            self.state = s
        }

        @MainActor func observe(_ handler: @escaping @MainActor (TimelineLiveEvent) -> Void) -> UUID {
            handler(.state(state))
            return UUID()
        }

        @MainActor func remove(_ token: UUID) {}
        @MainActor func retry() {}
    }

    private func makeApp(
        dir: URL,
        isDemo: Bool = false,
        pairingStatus: PairingStatus = .paired(desktopName: "Home-Mac"),
        online: Bool = true,
        peerRole: CleanupPeerRole = .member,
        desktopCapability: CleanupDesktopCapability = .supported,
        prefs: ReviewPromptPrefs? = nil
    ) throws -> (AppModel, StubLiveFeed, ReviewPromptPrefs) {
        let live = StubLiveFeed(connected: online)
        let resolvedPrefs = prefs ?? ReviewPromptPrefs(directory: dir)
        let cleanup = StubSafeCleanupService(peerRole: peerRole, desktopCapability: desktopCapability)
        let media = FakeMediaLibrary(scenario: .allSafe)
        let backend = Backend(
            isDemo: isDemo,
            timeline: FakeTimeline(scenario: .allSafe),
            live: live,
            media: media,
            pairing: StubPairing(status: pairingStatus),
            engine: FakeEngine(scenario: .allSafe, media: media),
            reviewPrompt: LiveReviewPromptService(prefs: resolvedPrefs, logger: NoopLogger()),
            safeCleanup: cleanup
        )
        let app = AppModel(backend: backend, languageStore: AppLanguageStore(userDefaults: defaults))
        app.refresh()
        return (app, live, resolvedPrefs)
    }

    /// 递归提取真实 SwiftUI 视图树中的 `Text` 字符串（不经过任何辅助 PreferenceKey 传字符串）。
    private func extractRenderedSwiftUITexts(in root: Any) -> [String] {
        var result: [String] = []
        var visitedObjects: Set<ObjectIdentifier> = []

        func extractTextString(_ text: Text) -> String? {
            func findString(_ value: Any, depth: Int) -> String? {
                guard depth < 12 else { return nil }
                if let str = value as? String { return str }
                if let sub = value as? Substring { return String(sub) }
                if let key = value as? LocalizedStringKey {
                    let keyMirror = Mirror(reflecting: key)
                    if let raw = keyMirror.children.first(where: { $0.label == "key" })?.value as? String {
                        return raw
                    }
                }
                for child in Mirror(reflecting: value).children {
                    if let found = findString(child.value, depth: depth + 1) {
                        return found
                    }
                }
                return nil
            }
            return findString(text, depth: 0)
        }

        func walk(_ value: Any, depth: Int) {
            guard depth < 100 else { return }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .class {
                let obj = value as AnyObject
                let id = ObjectIdentifier(obj)
                if visitedObjects.contains(id) { return }
                visitedObjects.insert(id)
            }
            if value is String || value is Substring || value is Int || value is Int64 || value is Double || value is Float || value is Bool || value is CGFloat || value is CGRect || value is CGSize || value is Font || value is Color || value is Image || value is UIImage {
                return
            }
            if let text = value as? Text {
                if let str = extractTextString(text), !str.isEmpty {
                    result.append(str)
                }
                return
            }
            if let inspectable = value as? BodyInspectable {
                for child in inspectable.erasedChildren() {
                    walk(child, depth: depth + 1)
                }
                return
            }
            if let opt = mirror.displayStyle, opt == .optional {
                if let unwrapped = mirror.children.first?.value {
                    walk(unwrapped, depth: depth + 1)
                }
                return
            }
            for child in mirror.children {
                walk(child.value, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return result
    }

    /// 递归提取视图中对应可达性标识符附近 `Button` 的动作闭包，供真实交互闭环测试触发。
    private func extractButtonActions(in root: Any) -> [(texts: [String], action: () -> Void)] {
        var found: [(texts: [String], action: () -> Void)] = []
        var visited: Set<ObjectIdentifier> = []

        func walk(_ value: Any, depth: Int) {
            guard depth < 100 else { return }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .class {
                let id = ObjectIdentifier(value as AnyObject)
                if visited.contains(id) { return }
                visited.insert(id)
            }
            if value is String || value is Int || value is Double || value is Bool || value is Font || value is Color || value is Image {
                return
            }
            let typeName = String(describing: type(of: value))
            if typeName.hasPrefix("Button<"),
               let actionObj = mirror.children.first(where: { $0.label == "action" })?.value {
                let closureVal = Mirror(reflecting: actionObj).children.first(where: { $0.label == "closure" })?.value
                let texts = extractRenderedSwiftUITexts(in: value)
                if let fn = closureVal as? (() -> Void) {
                    found.append((texts, fn))
                } else if let fn = closureVal as? (@MainActor () -> Void) {
                    found.append((texts, { MainActor.assumeIsolated { fn() } }))
                }
                return
            }
            if let inspectable = value as? BodyInspectable {
                for child in inspectable.erasedChildren() {
                    walk(child, depth: depth + 1)
                }
                return
            }
            for child in mirror.children {
                walk(child.value, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return found
    }

    /// 提取真实 SwiftUI 视图中的 `Image(systemName:)` 符号名（检验收藏心形 / 实况 / iCloud 徽标）。
    private func extractRenderedSwiftUISymbols(in root: Any) -> [String] {
        var names: [String] = []
        var visited: Set<ObjectIdentifier> = []

        func findSystemName(_ value: Any, depth: Int) -> String? {
            guard depth < 8 else { return nil }
            for child in Mirror(reflecting: value).children {
                if child.label == "name", let s = child.value as? String {
                    return s
                }
                if let nested = findSystemName(child.value, depth: depth + 1) {
                    return nested
                }
            }
            return nil
        }

        func walk(_ value: Any, depth: Int) {
            guard depth < 100 else { return }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .class {
                let id = ObjectIdentifier(value as AnyObject)
                if visited.contains(id) { return }
                visited.insert(id)
            }
            if let img = value as? Image {
                if let name = findSystemName(img, depth: 0) {
                    names.append(name)
                }
                return
            }
            if let inspectable = value as? BodyInspectable {
                for child in inspectable.erasedChildren() {
                    walk(child, depth: depth + 1)
                }
                return
            }
            for child in mirror.children {
                walk(child.value, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return names
    }

    /// 遍历真实 UIWindow 宿主下无障碍树（含 `UIView.subviews`、`accessibilityElements` 与容器动态子项），
    /// 补齐 SwiftUI `ForEach`/`LazyVGrid` 等延迟展开节点在屏幕上的实际渲染文本。
    private func extractAccessibleTexts(from rootView: UIView) -> [String] {
        var out: [String] = []
        var visited: Set<ObjectIdentifier> = []

        func visitObject(_ obj: Any) {
            guard let nsObj = obj as? NSObject else { return }
            let id = ObjectIdentifier(nsObj)
            if visited.contains(id) { return }
            visited.insert(id)

            if let label = nsObj.accessibilityLabel, !label.isEmpty {
                out.append(label)
            }
            if let value = nsObj.accessibilityValue, !value.isEmpty {
                out.append(value)
            }
            if let children = nsObj.accessibilityElements {
                for child in children {
                    visitObject(child)
                }
            } else {
                let count = nsObj.accessibilityElementCount()
                if count != NSNotFound, count > 0, count < 10_000 {
                    for index in 0..<count {
                        if let child = nsObj.accessibilityElement(at: index) {
                            visitObject(child)
                        }
                    }
                }
            }
            if let view = nsObj as? UIView {
                for subview in view.subviews {
                    visitObject(subview)
                }
            }
        }

        visitObject(rootView)
        return out
    }

    /// 在真实 `UIWindowScene` 宿主中渲染 SwiftUI 视图，收集几何边界（非空容器/零字框拦截）与像素渲染结果。
    private func renderInScene<Content: View>(
        _ view: Content,
        size: CGSize = CGSize(width: 393, height: 852)
    ) throws -> (frames: [String: CGRect], png: Data, rootView: UIView) {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        var captured: [String: CGRect] = [:]
        let wrapped = view.onPreferenceChange(SafeCleanupTextFramePreferenceKey.self) { frames in
            captured = frames
        }
        let host = UIHostingController(rootView: wrapped)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let renderer = UIGraphicsImageRenderer(size: window.bounds.size)
        let img = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return (captured, img.pngData() ?? Data(), host.view)
    }

    // MARK: - INV-7 + Item 9: 第 2 批刚开始时即刻断言第 1 批已落账，取消第 2 批不丢失第 1 批
    func testLedgerCommitterMidBatchCancelWithRealStoresINV7() async throws {
        let dir = try makeTempDir()
        let orders = try SQLiteOrderStore(directory: dir, logger: NoopLogger())
        let savedStore = SavedToGalleryStore(directory: dir, logger: NoopLogger())

        let h1 = integrationHash(0x01)
        let h2 = integrationHash(0x02)
        let h3 = integrationHash(0x03)
        let h4 = integrationHash(0x04)

        let o1 = try orders.insert(
            NewOrder(mediaId: "ph-1", sourceVersion: "v1", bucketId: "alb-1", contentHash: h1, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        let o2 = try orders.insert(
            NewOrder(mediaId: "ph-2", sourceVersion: "v1", bucketId: "alb-1", contentHash: h2, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        let o3 = try orders.insert(
            NewOrder(mediaId: "ph-3", sourceVersion: "v1", bucketId: "alb-1", contentHash: h3, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        let o4 = try orders.insert(
            NewOrder(mediaId: "ph-4", sourceVersion: "v1", bucketId: "alb-1", contentHash: h4, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )

        try savedStore.remember(hash: h1, localIdentifier: "ph-1")
        try savedStore.remember(hash: h3, localIdentifier: "ph-3")

        let localLib = LocalFirstOriginals(
            reader: FakeOriginalReader(),
            loadIndex: { LocalSourceIndex.read(from: orders) },
            orderStore: orders,
            savedStore: savedStore
        )

        XCTAssertTrue(localLib.hasIndexedEntry(hash: h1))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h2))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h3))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h4))

        let committer = LiveSafeCleanupLedgerCommitter(
            orders: orders,
            savedToGalleryStore: savedStore,
            localLibrary: localLib
        )

        var batch1CommittedAtBatch2Start = false
        let deleter = ScriptedDeleter(
            outcomes: [nil, .cancelled],
            onBatchStart: { batchIndex in
                guard batchIndex == 1 else { return }
                // Item 9：在第 2 批系统确认弹窗刚发起时，第 1 批必须已完成落账与句柄失效
                let o1Missing = (try? orders.get(o1.id)?.sourceMissing) == true
                let o2Missing = (try? orders.get(o2.id)?.sourceMissing) == true
                let h1SavedRemoved = savedStore.allEntries()[h1] == nil
                let h1Invalidated = !localLib.hasIndexedEntry(hash: h1)
                let h2Invalidated = !localLib.hasIndexedEntry(hash: h2)
                batch1CommittedAtBatch2Start = o1Missing && o2Missing && h1SavedRemoved && h1Invalidated && h2Invalidated
            }
        )

        let verifier = FixedVerifier()
        let executor = SafeCleanupExecutor(
            verifier: verifier,
            deleter: deleter,
            ledgerCommitter: committer,
            livePairingIdProvider: { verifier.binding.pairingId },
            verifyBatchMax: 200,
            deleteBatchMax: 2
        )

        let candidates = [
            SafeCleanupCandidate(localIdentifier: "ph-1", orderIds: [o1.id], source: .both, primaryHash: h1, estimatedBytes: 100),
            SafeCleanupCandidate(localIdentifier: "ph-2", orderIds: [o2.id], source: .backedUpOrder, primaryHash: h2, estimatedBytes: 200),
            SafeCleanupCandidate(localIdentifier: "ph-3", orderIds: [o3.id], source: .both, primaryHash: h3, estimatedBytes: 300),
            SafeCleanupCandidate(localIdentifier: "ph-4", orderIds: [o4.id], source: .backedUpOrder, primaryHash: h4, estimatedBytes: 400),
        ]

        guard case .readyToDelete(let plan) = try await executor.verify(candidates: candidates) else {
            return XCTFail("expected readyToDelete")
        }
        let result = try await executor.executeDeletion(plan: plan)

        XCTAssertTrue(batch1CommittedAtBatch2Start)
        XCTAssertEqual(result.deletedCount, 2)
        XCTAssertEqual(result.freedBytes, 300)
        XCTAssertEqual(result.committedBatches, 1)
        XCTAssertEqual(result.totalBatches, 2)
        XCTAssertTrue(result.cancelledMidWay)

        XCTAssertEqual(try orders.get(o1.id)?.sourceMissing, true)
        XCTAssertEqual(try orders.get(o2.id)?.sourceMissing, true)
        XCTAssertEqual(try orders.get(o3.id)?.sourceMissing, false)
        XCTAssertEqual(try orders.get(o4.id)?.sourceMissing, false)

        let remainingSaved = savedStore.allEntries()
        XCTAssertNil(remainingSaved[h1])
        XCTAssertNotNil(remainingSaved[h3])

        XCTAssertFalse(localLib.hasIndexedEntry(hash: h1))
        XCTAssertFalse(localLib.hasIndexedEntry(hash: h2))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h3))
        XCTAssertTrue(localLib.hasIndexedEntry(hash: h4))
    }

    // MARK: - Item 11 + 阻断 #3: 同哈希存在另一张存活本机照片时精准解绑，绝不误删存活副本映射
    func testDuplicateHashDeletionPreservesSurvivingAssetMappingItem11() async throws {
        let dir = try makeTempDir()
        let orders = try SQLiteOrderStore(directory: dir, logger: NoopLogger())
        let savedStore = SavedToGalleryStore(directory: dir, logger: NoopLogger())

        let hDup = integrationHash(0xaa)
        let oA = try orders.insert(
            NewOrder(mediaId: "ph-A", sourceVersion: "v1", bucketId: "alb-1", contentHash: hDup, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        let oB = try orders.insert(
            NewOrder(mediaId: "ph-B", sourceVersion: "v1", bucketId: "alb-2", contentHash: hDup, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        // ph-B 存在 SavedToGalleryStore 映射
        try savedStore.remember(hash: hDup, localIdentifier: "ph-B")

        // 另一组对照：SavedToGalleryStore 指向 ph-C，而 ph-D 另有订单持有相同哈希 hDup2
        let hDup2 = integrationHash(0xbb)
        let oC = try orders.insert(
            NewOrder(mediaId: "ph-C", sourceVersion: "v1", bucketId: "alb-1", contentHash: hDup2, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        let oD = try orders.insert(
            NewOrder(mediaId: "ph-D", sourceVersion: "v1", bucketId: "alb-2", contentHash: hDup2, state: .confirmed, pairingId: "pair-1"),
            advance: nil, scanTo: nil, audit: nil
        )
        try savedStore.remember(hash: hDup2, localIdentifier: "ph-C")

        let localLib = LocalFirstOriginals(
            reader: FakeOriginalReader(),
            loadIndex: { LocalSourceIndex.read(from: orders) },
            orderStore: orders,
            savedStore: savedStore
        )

        let committer = LiveSafeCleanupLedgerCommitter(
            orders: orders,
            savedToGalleryStore: savedStore,
            localLibrary: localLib
        )

        // 仅删除 ph-A 与 ph-C
        try committer.commitDeletedBatch([
            SafeCleanupCandidate(localIdentifier: "ph-A", orderIds: [oA.id], source: .both, primaryHash: hDup, estimatedBytes: 1024),
            SafeCleanupCandidate(localIdentifier: "ph-C", orderIds: [oC.id], source: .both, primaryHash: hDup2, estimatedBytes: 1024),
        ])

        XCTAssertEqual(try orders.get(oA.id)?.sourceMissing, true)
        XCTAssertEqual(try orders.get(oB.id)?.sourceMissing, false)
        // ph-B 指向的 SavedToGalleryStore 与本机索引必须完整保留
        XCTAssertEqual(savedStore.allEntries()[hDup]?.localIdentifier, "ph-B")
        XCTAssertTrue(localLib.hasIndexedEntry(hash: hDup))

        // ph-C 指向的 SavedToGalleryStore 应精确移除，但 ph-D 订单仍在故 hDup2 本机索引继续有效
        XCTAssertEqual(try orders.get(oC.id)?.sourceMissing, true)
        XCTAssertEqual(try orders.get(oD.id)?.sourceMissing, false)
        XCTAssertNil(savedStore.allEntries()[hDup2])
        XCTAssertTrue(localLib.hasIndexedEntry(hash: hDup2))

        // 最后将 ph-B 与 ph-D 也删除后，索引与存回映射应全部清空
        try committer.commitDeletedBatch([
            SafeCleanupCandidate(localIdentifier: "ph-B", orderIds: [oB.id], source: .both, primaryHash: hDup, estimatedBytes: 1024),
            SafeCleanupCandidate(localIdentifier: "ph-D", orderIds: [oD.id], source: .backedUpOrder, primaryHash: hDup2, estimatedBytes: 1024),
        ])
        XCTAssertNil(savedStore.allEntries()[hDup])
        XCTAssertFalse(localLib.hasIndexedEntry(hash: hDup))
        XCTAssertFalse(localLib.hasIndexedEntry(hash: hDup2))
    }

    // MARK: - Items 1, 10, 18, 20: 角色/能力矩阵 + 确定性原生评分调度与断连取消复位
    func testEntryVisibilityMatrixAndFirstCleanupNativeReviewINV8() async throws {
        let dir = try makeTempDir()

        let (demoApp, _, _) = try makeApp(dir: dir, isDemo: true)
        XCTAssertEqual(demoApp.safeCleanupEntryState, .hidden)

        let (unpairedApp, _, _) = try makeApp(dir: dir, pairingStatus: .notPaired)
        XCTAssertEqual(unpairedApp.safeCleanupEntryState, .hidden)

        let (guestApp, _, _) = try makeApp(dir: dir, peerRole: .guest)
        XCTAssertEqual(guestApp.safeCleanupEntryState, .hidden)

        let (viewerApp, _, _) = try makeApp(dir: dir, peerRole: .viewer)
        XCTAssertEqual(viewerApp.safeCleanupEntryState, .hidden)

        let (unknownRoleApp, _, _) = try makeApp(dir: dir, peerRole: .unknown)
        XCTAssertEqual(unknownRoleApp.safeCleanupEntryState, .hidden)

        let (pendingCapApp, _, _) = try makeApp(dir: dir, peerRole: .member, desktopCapability: .unknown)
        XCTAssertEqual(pendingCapApp.safeCleanupEntryState, .disabledPendingCapability(estimatedBytes: 0))

        let (upgradeApp, _, _) = try makeApp(dir: dir, peerRole: .member, desktopCapability: .unsupported)
        XCTAssertEqual(upgradeApp.safeCleanupEntryState, .disabledUpgradeDesktop)

        let (offlineApp, _, _) = try makeApp(dir: dir, online: false, peerRole: .member, desktopCapability: .supported)
        XCTAssertEqual(offlineApp.safeCleanupEntryState, .disabledOffline(estimatedBytes: 0))

        let (memberApp, _, prefs) = try makeApp(dir: dir, peerRole: .member, desktopCapability: .supported)
        XCTAssertEqual(memberApp.safeCleanupEntryState, .enabled(estimatedBytes: 0))

        // 相册入口矩阵：共享隐藏 / 他机隐藏 / Guest+Viewer 隐藏 / folder:* 只读 / .unknown 能力待确认 / 本机 source 可用
        let sharedAlbum = AlbumSummaryV2(
            albumId: "sh-1", kind: AlbumKind.shared, ownerDevice: "dev-self",
            sourceKey: nil, name: "Family", coverHash: nil, itemCount: 5, rev: 1, createdAt: 0, updatedAt: 0
        )
        let remoteSourceAlbum = AlbumSummaryV2(
            albumId: "src-remote", kind: AlbumKind.source, ownerDevice: "other-phone",
            sourceKey: "recents", name: "Other", coverHash: nil, itemCount: 5, rev: 1, createdAt: 0, updatedAt: 0
        )
        let folderAlbum = AlbumSummaryV2(
            albumId: "local-scope:folder:uuid-1", kind: AlbumKind.source, ownerDevice: "dev-self",
            sourceKey: "folder:uuid-1", name: "CameraImport", coverHash: nil, itemCount: 5, rev: 1, createdAt: 0, updatedAt: 0
        )
        let localSourceAlbum = AlbumSummaryV2(
            albumId: "local-scope:ph-album-1", kind: AlbumKind.source, ownerDevice: "dev-self",
            sourceKey: "ph-album-1", name: "Recents", coverHash: nil, itemCount: 5, rev: 1, createdAt: 0, updatedAt: 0
        )

        XCTAssertEqual(memberApp.albumCleanupEntryKind(for: sharedAlbum, localNodeId: "dev-self"), .hidden)
        XCTAssertEqual(memberApp.albumCleanupEntryKind(for: remoteSourceAlbum, localNodeId: "dev-self"), .hidden)
        XCTAssertEqual(viewerApp.albumCleanupEntryKind(for: localSourceAlbum, localNodeId: "dev-self"), .hidden)
        XCTAssertEqual(guestApp.albumCleanupEntryKind(for: localSourceAlbum, localNodeId: "dev-self"), .hidden)
        XCTAssertEqual(
            pendingCapApp.albumCleanupEntryKind(for: localSourceAlbum, localNodeId: "dev-self"),
            .cleanupEntry(.disabledPendingCapability(estimatedBytes: 0))
        )
        XCTAssertEqual(memberApp.albumCleanupEntryKind(for: folderAlbum, localNodeId: "dev-self"), .folderReadOnlySummary)
        XCTAssertEqual(memberApp.albumCleanupEntryKind(for: localSourceAlbum, localNodeId: "dev-self"), .cleanupEntry(.enabled(estimatedBytes: 0)))

        // Demo / zero / hadError / cancelled 不得调度评分
        let okResult = SafeCleanupExecutionResult(
            deletedCount: 3, freedBytes: 1_024, committedBatches: 1, totalBatches: 1,
            skippedMissingCount: 0, skippedCannotDeleteCount: 0, cancelledMidWay: false, includesCloudOptimizedItems: false
        )
        let zeroResult = SafeCleanupExecutionResult(
            deletedCount: 0, freedBytes: 0, committedBatches: 0, totalBatches: 1,
            skippedMissingCount: 1, skippedCannotDeleteCount: 0, cancelledMidWay: false, includesCloudOptimizedItems: false
        )
        let cancelledResult = SafeCleanupExecutionResult(
            deletedCount: 2, freedBytes: 512, committedBatches: 1, totalBatches: 2,
            skippedMissingCount: 0, skippedCannotDeleteCount: 0, cancelledMidWay: true, includesCloudOptimizedItems: false
        )

        var demoCalls = 0
        demoApp.cleanupReviewRequester = { demoCalls += 1 }
        demoApp.scheduleCleanupReviewIfEligible(for: okResult)
        XCTAssertFalse(demoApp.hasPendingCleanupReviewTask)
        XCTAssertEqual(demoCalls, 0)

        memberApp.scheduleCleanupReviewIfEligible(for: zeroResult)
        XCTAssertFalse(memberApp.hasPendingCleanupReviewTask)

        memberApp.scheduleCleanupReviewIfEligible(for: cancelledResult)
        XCTAssertFalse(memberApp.hasPendingCleanupReviewTask)

        memberApp.scheduleCleanupReviewIfEligible(for: okResult, hadError: true)
        XCTAssertFalse(memberApp.hasPendingCleanupReviewTask)
        XCTAssertFalse(prefs.state().cleanupReviewRequested)

        // Item 10 + 18：延迟等待期间发生断连取消 -> 清除瞬态标记且绝不消耗终生标记 cleanupReviewRequested
        let cancelGate = IntegrationAsyncGate()
        let waitEntered = expectation(description: "entered cleanup review delay wait")
        let sleepCancelled = expectation(description: "cleanup review sleep caught CancellationError")
        var cancelledCalls = 0
        memberApp.cleanupReviewDelayNs = 1_500_000_000
        memberApp.cleanupReviewSleep = { _ in
            do {
                try await cancelGate.wait {
                    waitEntered.fulfill()
                }
            } catch is CancellationError {
                sleepCancelled.fulfill()
                throw CancellationError()
            }
        }
        memberApp.cleanupReviewRequester = { cancelledCalls += 1 }

        memberApp.scheduleCleanupReviewIfEligible(for: okResult)
        await fulfillment(of: [waitEntered], timeout: 2.0)
        XCTAssertTrue(memberApp.hasPendingCleanupReviewTask)
        XCTAssertFalse(prefs.state().cleanupReviewRequested)
        XCTAssertEqual(cancelledCalls, 0)

        await memberApp.disconnect()
        await fulfillment(of: [sleepCancelled], timeout: 2.0)
        XCTAssertFalse(memberApp.hasPendingCleanupReviewTask)
        XCTAssertFalse(prefs.state().cleanupReviewRequested)
        XCTAssertEqual(cancelledCalls, 0)

        // 真实首次完成（确定性 XCTestExpectation + 无 sleep）：仅真正调用 requester 时落盘 cleanupReviewRequested
        let (repairedApp, _, _) = try makeApp(dir: dir, prefs: prefs)
        let reviewExpectation = expectation(description: "native review requester invoked")
        var reviewCalls = 0
        let openGate = IntegrationAsyncGate()
        repairedApp.cleanupReviewDelayNs = 1_500_000_000
        repairedApp.cleanupReviewSleep = { _ in
            try await openGate.wait()
        }
        repairedApp.cleanupReviewRequester = {
            reviewCalls += 1
            reviewExpectation.fulfill()
        }

        repairedApp.scheduleCleanupReviewIfEligible(for: okResult)
        XCTAssertTrue(repairedApp.hasPendingCleanupReviewTask)
        XCTAssertFalse(prefs.state().cleanupReviewRequested)
        // 重复调度期间被瞬态标记防抖挡住
        repairedApp.scheduleCleanupReviewIfEligible(for: okResult)

        await openGate.open()
        await fulfillment(of: [reviewExpectation], timeout: 2.0)

        XCTAssertEqual(reviewCalls, 1)
        XCTAssertFalse(repairedApp.hasPendingCleanupReviewTask)
        XCTAssertTrue(prefs.state().cleanupReviewRequested)
        XCTAssertTrue(prefs.state().isSuppressed)
        XCTAssertFalse(repairedApp.showsReviewPromptBanner)

        // 终生已请求后不再调度
        repairedApp.scheduleCleanupReviewIfEligible(for: okResult)
        XCTAssertFalse(repairedApp.hasPendingCleanupReviewTask)
        XCTAssertEqual(reviewCalls, 1)
    }

    // MARK: - Items 12, 13, 14: 备份范围边界（空集/失败/月份移出相册）与实况双文件字节估算
    func testBackupScopeBoundsAndLivePhotoCombinedBytes() {
        // Item 12: 空范围 [] 或读取失败 nil 绝不放行历史确认订单
        XCTAssertFalse(
            LiveSafeCleanupService.isOrderInActiveBackupScope(
                orderBucketAlbums: ["alb-1"],
                assetAlbums: ["alb-1"],
                creationDateMs: 1_700_000_000_000,
                activePhotoScope: [],
                activeSince: .all
            )
        )
        XCTAssertFalse(
            LiveSafeCleanupService.isOrderInActiveBackupScope(
                orderBucketAlbums: ["alb-1"],
                assetAlbums: ["alb-1"],
                creationDateMs: 1_700_000_000_000,
                activePhotoScope: nil,
                activeSince: .all
            )
        )

        // Item 13: .month / .album 下同样拒绝已移出当前备份范围的历史相册照片
        XCTAssertFalse(
            LiveSafeCleanupService.isOrderInActiveBackupScope(
                orderBucketAlbums: ["alb-removed"],
                assetAlbums: ["alb-removed"],
                creationDateMs: 1_700_000_000_000,
                activePhotoScope: ["alb-active"],
                activeSince: .all
            )
        )
        XCTAssertTrue(
            LiveSafeCleanupService.isOrderInActiveBackupScope(
                orderBucketAlbums: ["alb-active"],
                assetAlbums: [],
                creationDateMs: 1_700_000_000_000,
                activePhotoScope: ["alb-active"],
                activeSince: .all
            )
        )

        // Item 14: 实况照片字节合计主静图 + 配对 MOV 视频
        XCTAssertEqual(
            PhotoKitAssetVersionChecker.combinedEstimatedBytes(
                primaryIndexedBytes: 1_200,
                primaryResourceBytes: 1_500,
                isLivePhoto: false,
                companionIndexedBytes: 900,
                pairedVideoResourceBytes: 900
            ),
            1_500
        )
        XCTAssertEqual(
            PhotoKitAssetVersionChecker.combinedEstimatedBytes(
                primaryIndexedBytes: 2_000,
                primaryResourceBytes: 1_800,
                isLivePhoto: true,
                companionIndexedBytes: 3_000,
                pairedVideoResourceBytes: 3_200
            ),
            5_200
        )
    }

    // MARK: - INV-4: 暖纸大数字视觉对齐、正向释放范围、二级可点入列表、吸底墨黑主按钮与克制脚注
    func testRenderedConfirmationResultPartialErrorAndPreviewGrid() throws {
        L.apply(.zh, defaults: defaults)

        // 自检文本提取器：确认提取来自真实 SwiftUI Text 元素而非空匹配或假字符串
        XCTAssertEqual(extractRenderedSwiftUITexts(in: Text("probe-text-check")), ["probe-text-check"])
        XCTAssertTrue(extractRenderedSwiftUITexts(in: EmptyView()).isEmpty)

        let cloudFavCand = SafeCleanupCandidate(
            localIdentifier: "cloud-fav-1", orderIds: [1], source: .backedUpOrder,
            primaryHash: integrationHash(0x51), isLivePhoto: true, companionHash: integrationHash(0x52),
            protectAnchorTimeMs: 1_700_000_000_000, isFavorite: true, locallyAvailable: false, estimatedBytes: 4_096
        )
        let localCand = SafeCleanupCandidate(
            localIdentifier: "local-2", orderIds: [2], source: .backedUpOrder,
            primaryHash: integrationHash(0x53), isLivePhoto: false,
            protectAnchorTimeMs: 1_700_000_000_000, isFavorite: false, locallyAvailable: true, estimatedBytes: 8_192
        )
        let snapshot = SafeCleanupScanSnapshot(
            filterResult: SafeCleanupFilterResult(
                eligible: [cloudFavCand, localCand],
                totalEstimatedBytes: 12_288,
                cloudOptimizedCount: 1,
                favoriteIncludedCount: 1,
                excludedByTimeWindowCount: 2,
                excludedByFavoriteCount: 0,
                excludedByCannotDeleteCount: 1,
                excludedByIncompleteLivePhotoCount: 1,
                excludedByUnconfirmedOrMissingCount: 0,
                excludedByFolderSourceCount: 1
            ),
            photoAccessDenied: false,
            folderSummary: FolderCleanupSummary(folderCount: 1, localPhotoCount: 10, backedUpCount: 3)
        )

        var deselected: Set<String> = []
        var submittedBatch: [SafeCleanupCandidate] = []
        let deselectedBinding = Binding(get: { deselected }, set: { deselected = $0 })
        let confirmViewFull = SafeCleanupConfirmationContent(
            scopeTitle: "全部照片",
            snapshot: snapshot,
            options: .constant(CleanupFilterOptions(protectionWindow: .days30, includeFavorites: true)),
            deselectedIds: deselectedBinding,
            canExecute: true,
            loadThumbnail: { _ in nil },
            onStartCleanup: { submittedBatch = $0 }
        )

        let confirmTextsFull = extractRenderedSwiftUITexts(in: confirmViewFull)
        let joinedConfirmFull = confirmTextsFull.joined(separator: "\n")
        // INV-1: 顶部结论卡单数字 + 1 行精简副文，容量不重复念两遍
        let fullBytesText = SafeCleanupFormat.bytesText(12_288)
        XCTAssertTrue(confirmTextsFull.contains(fullBytesText))
        XCTAssertTrue(joinedConfirmFull.contains(L.f("ios_cleanup_hero_subtitle", 2)))
        XCTAssertFalse(L.f("ios_cleanup_hero_subtitle", 2).contains(fullBytesText))
        // INV-2: 原生分段控件 4 档短标签严格单调递增顺序（90天前 / 30天前 / 7天前 / 全部，默认 30天前）与保护个人收藏开关
        XCTAssertEqual(CleanupProtectionWindow.displayOrder, [.days90, .days30, .days7, .all])
        XCTAssertEqual(CleanupFilterOptions().protectionWindow, .days30)
        XCTAssertEqual(L.s("ios_cleanup_window_label"), "释放范围")
        XCTAssertEqual(L.s("ios_cleanup_window_7d"), "7天前")
        XCTAssertEqual(L.s("ios_cleanup_window_30d"), "30天前")
        XCTAssertEqual(L.s("ios_cleanup_window_90d"), "90天前")
        XCTAssertEqual(L.s("ios_cleanup_window_all"), "全部")
        XCTAssertTrue(joinedConfirmFull.contains(L.s("ios_cleanup_window_label")))
        XCTAssertTrue(joinedConfirmFull.contains(L.s("ios_cleanup_window_7d")))
        XCTAssertTrue(joinedConfirmFull.contains(L.s("ios_cleanup_window_30d")))
        XCTAssertTrue(joinedConfirmFull.contains(L.s("ios_cleanup_window_90d")))
        XCTAssertTrue(joinedConfirmFull.contains(L.s("ios_cleanup_window_all")))
        XCTAssertTrue(joinedConfirmFull.contains(L.s("ios_cleanup_protect_favorites_toggle")))
        // 英文短标签对齐（7d+ / 30d+ / 90d+ / All）
        L.apply(.en, defaults: defaults)
        XCTAssertEqual(L.s("ios_cleanup_window_7d"), "7d+")
        XCTAssertEqual(L.s("ios_cleanup_window_30d"), "30d+")
        XCTAssertEqual(L.s("ios_cleanup_window_90d"), "90d+")
        XCTAssertEqual(L.s("ios_cleanup_window_all"), "All")
        L.apply(.zh, defaults: defaults)
        // 二级清单入口行
        XCTAssertTrue(joinedConfirmFull.contains(L.f("ios_cleanup_review_list_entry", 2)))
        // 克制脚注与必要摘要（含 #2478 弹窗期间无法跨端锁盘与回收站边界说明）
        XCTAssertTrue(joinedConfirmFull.contains(L.s("ios_cleanup_footnote_summary")))
        XCTAssertTrue(joinedConfirmFull.contains(L.s("ios_cleanup_footnote_window_boundary")))
        XCTAssertTrue(joinedConfirmFull.contains(L.f("ios_cleanup_excluded_live_incomplete", 1)))
        XCTAssertTrue(joinedConfirmFull.contains(L.f("ios_cleanup_folder_readonly_hint", 1, 3)))
        // 吸底主按钮带可释放容量（「释放 X MB」）
        let fullPrimaryTitle = L.f("ios_cleanup_confirm_action", fullBytesText)
        XCTAssertTrue(fullPrimaryTitle.hasPrefix("释放 "))
        XCTAssertTrue(joinedConfirmFull.contains(fullPrimaryTitle))

        let confirmScene = try renderInScene(NavigationStack { confirmViewFull })
        XCTAssertGreaterThan(confirmScene.frames["heroNumber"]?.height ?? 0, 16)
        XCTAssertGreaterThan(confirmScene.frames["heroSubtitle"]?.height ?? 0, 10)
        XCTAssertGreaterThan(confirmScene.frames["windowPicker"]?.height ?? 0, 10)
        XCTAssertGreaterThan(confirmScene.frames["reviewListEntry"]?.height ?? 0, 10)
        XCTAssertGreaterThan(confirmScene.frames["cleanupFootnote"]?.height ?? 0, 10)

        // INV-3: 二级清单缩略图勾选复用 SelectBadge（绝不用 checkmark.circle.fill 厚白圆圈）
        var tileToggled = false
        let previewTile = SafeCleanupPreviewTile(
            candidate: cloudFavCand,
            isSelected: true,
            loadThumbnail: { _ in nil },
            onToggle: { tileToggled = true }
        )
        let previewTileImages = extractRenderedSwiftUISymbols(in: previewTile)
        XCTAssertTrue(previewTileImages.contains("checkmark"), "选中态应复用 SelectBadge 的 checkmark")
        XCTAssertFalse(previewTileImages.contains("checkmark.circle.fill"), "不得再使用带厚白圆圈的 checkmark.circle.fill")
        XCTAssertTrue(previewTileImages.contains("heart.fill"))
        XCTAssertTrue(previewTileImages.contains("livephoto"))
        XCTAssertTrue(previewTileImages.contains("icloud"))
        let tileButtons = extractButtonActions(in: previewTile)
        XCTAssertEqual(tileButtons.count, 1)
        tileButtons.first?.action()
        XCTAssertTrue(tileToggled)

        let unselectedTile = SafeCleanupPreviewTile(
            candidate: localCand,
            isSelected: false,
            loadThumbnail: { _ in nil },
            onToggle: {}
        )
        let unselectedSymbols = extractRenderedSwiftUISymbols(in: unselectedTile)
        XCTAssertFalse(unselectedSymbols.contains("checkmark"))
        XCTAssertFalse(unselectedSymbols.contains("circle"))

        let reviewListView = SafeCleanupReviewListView(
            eligible: [cloudFavCand, localCand],
            deselectedIds: deselectedBinding,
            loadThumbnail: { _ in nil }
        )
        let reviewListTexts = extractRenderedSwiftUITexts(in: reviewListView).joined(separator: "\n")
        XCTAssertTrue(
            reviewListTexts.contains(
                L.f("ios_cleanup_grid_selected_header", 2, 2, fullBytesText)
            )
        )

        // 取消勾选第一张后返回主页：结论卡、入口行计数与底部主按钮金额实时更新，提交仅传剩余勾选子集
        deselected = [cloudFavCand.localIdentifier]
        let confirmViewOne = SafeCleanupConfirmationContent(
            scopeTitle: "全部照片",
            snapshot: snapshot,
            options: .constant(CleanupFilterOptions(protectionWindow: .days30, includeFavorites: true)),
            deselectedIds: deselectedBinding,
            canExecute: true,
            loadThumbnail: { _ in nil },
            onStartCleanup: { submittedBatch = $0 }
        )
        let confirmTextsOne = extractRenderedSwiftUITexts(in: confirmViewOne).joined(separator: "\n")
        XCTAssertTrue(confirmTextsOne.contains(SafeCleanupFormat.bytesText(8_192)))
        XCTAssertTrue(confirmTextsOne.contains(L.f("ios_cleanup_hero_subtitle", 1)))
        XCTAssertTrue(confirmTextsOne.contains(L.f("ios_cleanup_review_list_entry_partial", 1, 2)))

        let confirmButtons = extractButtonActions(in: confirmViewOne)
        let expectedActionTitle = L.f("ios_cleanup_confirm_action", SafeCleanupFormat.bytesText(8_192))
        let confirmBtn = try XCTUnwrap(confirmButtons.first(where: { $0.texts.contains(expectedActionTitle) }))
        confirmBtn.action()
        XCTAssertEqual(submittedBatch.map(\.localIdentifier), [localCand.localIdentifier])

        // 全部取消勾选态
        deselected = [cloudFavCand.localIdentifier, localCand.localIdentifier]
        let confirmViewNone = SafeCleanupConfirmationContent(
            scopeTitle: "全部照片",
            snapshot: snapshot,
            options: .constant(CleanupFilterOptions(protectionWindow: .days30, includeFavorites: true)),
            deselectedIds: deselectedBinding,
            canExecute: true,
            loadThumbnail: { _ in nil },
            onStartCleanup: { _ in }
        )
        let noneTexts = extractRenderedSwiftUITexts(in: confirmViewNone)
        XCTAssertTrue(noneTexts.contains(L.s("ios_cleanup_none_selected_title")))
        XCTAssertTrue(noneTexts.contains(L.s("ios_cleanup_none_selected_hint")))

        // 空态清晰写「暂无可释放照片」并保持筛选条可切换
        let emptyEligibleSnap = SafeCleanupScanSnapshot(
            filterResult: SafeCleanupFilterResult(
                eligible: [],
                totalEstimatedBytes: 0,
                cloudOptimizedCount: 0,
                favoriteIncludedCount: 0,
                excludedByTimeWindowCount: 5,
                excludedByFavoriteCount: 0,
                excludedByCannotDeleteCount: 0,
                excludedByIncompleteLivePhotoCount: 0,
                excludedByUnconfirmedOrMissingCount: 0,
                excludedByFolderSourceCount: 0
            ),
            photoAccessDenied: false,
            folderSummary: nil
        )
        let emptyEligibleView = SafeCleanupConfirmationContent(
            scopeTitle: "全部照片",
            snapshot: emptyEligibleSnap,
            options: .constant(CleanupFilterOptions(protectionWindow: .days30, includeFavorites: false)),
            deselectedIds: .constant([]),
            canExecute: true,
            loadThumbnail: { _ in nil },
            onStartCleanup: { _ in }
        )
        let emptyTexts = extractRenderedSwiftUITexts(in: emptyEligibleView)
        XCTAssertTrue(emptyTexts.contains(L.s("ios_cleanup_empty_title")))
        XCTAssertTrue(emptyTexts.contains(L.f("ios_cleanup_empty_filtered_hint", 5)))
        XCTAssertTrue(emptyTexts.contains(L.s("ios_cleanup_window_all")))

        // 结论卡稳高：有图态、未勾选态、空态切换时卡片高度 0 抖动
        let noneScene = try renderInScene(NavigationStack { confirmViewNone })
        let emptyScene = try renderInScene(NavigationStack { emptyEligibleView })
        let fullCardHeight = try XCTUnwrap(confirmScene.frames["heroCard"]?.height)
        let noneCardHeight = try XCTUnwrap(noneScene.frames["heroCard"]?.height)
        let emptyCardHeight = try XCTUnwrap(emptyScene.frames["heroCard"]?.height)
        XCTAssertGreaterThan(fullCardHeight, 60)
        XCTAssertEqual(fullCardHeight, emptyCardHeight, accuracy: 1.0, "有图态与空态结论卡高度必须一致以消除切换抖动")
        XCTAssertEqual(fullCardHeight, noneCardHeight, accuracy: 1.0, "有图态与未勾选态结论卡高度必须一致以消除切换抖动")

        // INV-4: 全部完成结果页居中构图（绿勾 + 已释放容量 + 人话副文 + 脚注）
        let resultView = SafeCleanupResultContent(
            result: SafeCleanupExecutionResult(
                deletedCount: 2, freedBytes: 4_096, committedBatches: 1, totalBatches: 1,
                skippedMissingCount: 1, skippedCannotDeleteCount: 0, skippedVersionChangedCount: 3,
                cancelledMidWay: false, includesCloudOptimizedItems: false
            ),
            onDone: {}
        )
        let resultRender = try renderInScene(resultView)
        XCTAssertGreaterThan(resultRender.frames["resultTitle"]?.height ?? 0, 12)
        let resultSymbols = extractRenderedSwiftUISymbols(in: resultView)
        XCTAssertTrue(resultSymbols.contains("checkmark.circle.fill"))
        let resultTexts = extractRenderedSwiftUITexts(in: resultView).joined(separator: "\n")
        XCTAssertTrue(resultTexts.contains(L.f("ios_cleanup_result_title", SafeCleanupFormat.bytesText(4_096))))
        XCTAssertTrue(resultTexts.contains(L.f("ios_cleanup_result_summary", 2)))
        XCTAssertTrue(resultTexts.contains(L.f("ios_cleanup_result_version_changed_note", 3)))
        XCTAssertTrue(resultTexts.contains(L.s("ios_cleanup_footnote_summary")))

        // INV-4: 多批中途取消（deletedCount > 0）使用中性图标，不打绿勾、不出现工程黑话或「1–0」
        let partialCancelledResultView = SafeCleanupResultContent(
            result: SafeCleanupExecutionResult(
                deletedCount: 2, freedBytes: 4_096, committedBatches: 1, totalBatches: 2,
                skippedMissingCount: 0, skippedCannotDeleteCount: 0, skippedVersionChangedCount: 0,
                cancelledMidWay: true, includesCloudOptimizedItems: false
            ),
            onDone: {}
        )
        let partialCancelledSymbols = extractRenderedSwiftUISymbols(in: partialCancelledResultView)
        XCTAssertTrue(partialCancelledSymbols.contains("info.circle"))
        XCTAssertFalse(partialCancelledSymbols.contains("checkmark.circle.fill"))
        XCTAssertFalse(partialCancelledSymbols.contains("checkmark.circle"))
        let partialCancelledTexts = extractRenderedSwiftUITexts(in: partialCancelledResultView).joined(separator: "\n")
        XCTAssertTrue(partialCancelledTexts.contains(L.f("ios_cleanup_result_partial_cancelled_title", 2)))
        XCTAssertTrue(partialCancelledTexts.contains(L.f("ios_cleanup_result_partial_cancelled_summary", SafeCleanupFormat.bytesText(4_096))))
        XCTAssertFalse(partialCancelledTexts.contains("已保存已完成批次"))
        XCTAssertFalse(partialCancelledTexts.contains("1–0"))

        // 第 1 批成功后第 2 批失败 -> 错误页同时呈现已完成删除成果、错误消息及克制脚注
        let partialCompleted = SafeCleanupExecutionResult(
            deletedCount: 5, freedBytes: 20_480, committedBatches: 1, totalBatches: 2,
            skippedMissingCount: 0, skippedCannotDeleteCount: 0, skippedVersionChangedCount: 1,
            cancelledMidWay: false, includesCloudOptimizedItems: true
        )
        let partialErrView = SafeCleanupErrorContent(
            message: "disk io timeout",
            partialCompleted: partialCompleted,
            onRetry: {},
            onClose: {}
        )
        let partialErrTexts = extractRenderedSwiftUITexts(in: partialErrView).joined(separator: "\n")
        XCTAssertTrue(partialErrTexts.contains(L.s("ios_cleanup_error_partial_title")))
        XCTAssertTrue(partialErrTexts.contains(L.f("ios_cleanup_partial_error_completed", 5, SafeCleanupFormat.bytesText(20_480))))
        XCTAssertTrue(partialErrTexts.contains("disk io timeout"))
        XCTAssertTrue(partialErrTexts.contains(L.s("ios_cleanup_footnote_summary")))

        // 只读目录条
        let folderView = SafeCleanupFolderReadOnlyBanner()
        let folderRender = try renderInScene(folderView)
        XCTAssertTrue(extractRenderedSwiftUITexts(in: folderView).contains(L.s("ios_cleanup_folder_album_readonly")))
        XCTAssertGreaterThan(folderRender.frames["folderReadOnlyBanner"]?.height ?? 0, 12)

        // 相册内联条处于 .disabledPendingCapability 时显示待确认重试文案，不误示升级桌面端，点击可重查
        var retried = false
        let pendingBanner = SafeCleanupAlbumInlineBanner(
            entryState: .disabledPendingCapability(estimatedBytes: 2_048),
            onTapCleanup: {},
            onRetryCapability: { retried = true }
        )
        let pendingTexts = extractRenderedSwiftUITexts(in: pendingBanner).joined(separator: "\n")
        XCTAssertTrue(pendingTexts.contains(L.s("ios_cleanup_pending_capability_hint")))
        XCTAssertFalse(pendingTexts.contains(L.s("ios_cleanup_upgrade_desktop_hint")))
        let pendingButtons = extractButtonActions(in: pendingBanner)
        XCTAssertEqual(pendingButtons.count, 1)
        pendingButtons.first?.action()
        XCTAssertTrue(retried)
    }

    // MARK: - INV-1: 进页仅 1 次 L1 元数据批读；切换 30天前/7天前/90天前/全部已备份 与收藏保护开关走 L2 纯内存 0ms 更新，绝不回 Loading、不发 hello、不重扫
    func testSheetModelLoadsPoolOnceAndSwitchesFiltersInMemoryWithoutRescanOrHello() async {
        let dayMs: Int64 = 86_400_000
        let nowMs: Int64 = 1_800_000_000_000
        let pool = SafeCleanupSnapshotPool(
            rawCandidates: [
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-3d",
                    orderId: 1,
                    source: .backedUpOrder,
                    primaryHash: integrationHash(0x61),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 3 * dayMs,
                    isFavorite: false,
                    canDelete: true,
                    estimatedBytes: 1_000
                ),
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-15d",
                    orderId: 2,
                    source: .backedUpOrder,
                    primaryHash: integrationHash(0x62),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 15 * dayMs,
                    isFavorite: false,
                    canDelete: true,
                    estimatedBytes: 2_000
                ),
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-45d-fav",
                    orderId: 3,
                    source: .backedUpOrder,
                    primaryHash: integrationHash(0x63),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 45 * dayMs,
                    isFavorite: true,
                    canDelete: true,
                    estimatedBytes: 4_000
                ),
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-120d",
                    orderId: 4,
                    source: .backedUpOrder,
                    primaryHash: integrationHash(0x64),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 120 * dayMs,
                    isFavorite: false,
                    canDelete: true,
                    estimatedBytes: 8_000
                ),
            ],
            photoAccessDenied: false,
            folderSummary: nil,
            capturedAtMs: nowMs
        )

        let spy = StubSafeCleanupService(pool: pool)
        let model = SafeCleanupSheetModel(service: spy, scope: .allInBackupScope)

        await model.loadInitialPoolIfNeeded()
        XCTAssertEqual(spy.loadPoolCallCount, 1)
        XCTAssertEqual(spy.scanCallCount, 0)
        XCTAssertEqual(spy.refreshCapabilityCallCount, 0, "进页加载严禁触发 hello 网络握手")

        guard case .preview(let initial) = model.stage else {
            return XCTFail("expected .preview, got \(model.stage)")
        }
        // 默认 30 天前 + 保护个人收藏 → 仅 ph-120d
        XCTAssertEqual(initial.filterResult.eligible.map(\.localIdentifier), ["ph-120d"])
        XCTAssertEqual(initial.estimatedBytes, 8_000)

        var sawLoadingAfterInitialLoad = false
        let cancellable = model.$stage.dropFirst().sink { nextStage in
            if case .loading = nextStage {
                sawLoadingAfterInitialLoad = true
            }
        }
        defer { cancellable.cancel() }

        // 连续切换 7 天前 / 90 天前 / 全部已备份 / 关闭收藏保护 → 全部纯内存同步切换
        model.applyOptions(CleanupFilterOptions(protectionWindow: .days7, includeFavorites: false))
        guard case .preview(let d7) = model.stage else { return XCTFail("expected .preview") }
        XCTAssertEqual(Set(d7.filterResult.eligible.map(\.localIdentifier)), ["ph-15d", "ph-120d"])
        XCTAssertEqual(d7.estimatedBytes, 10_000)

        model.applyOptions(CleanupFilterOptions(protectionWindow: .days90, includeFavorites: false))
        guard case .preview(let d90) = model.stage else { return XCTFail("expected .preview") }
        XCTAssertEqual(d90.filterResult.eligible.map(\.localIdentifier), ["ph-120d"])

        model.applyOptions(CleanupFilterOptions(protectionWindow: .all, includeFavorites: true))
        guard case .preview(let allFav) = model.stage else { return XCTFail("expected .preview") }
        XCTAssertEqual(allFav.eligibleCount, 4)
        XCTAssertEqual(allFav.estimatedBytes, 15_000)

        XCTAssertFalse(sawLoadingAfterInitialLoad, "切换筛选条件绝不可退回 .loading 状态")
        XCTAssertEqual(spy.loadPoolCallCount, 1, "切换筛选条件后 L1 批读次数必须恒为 1")
        XCTAssertEqual(spy.scanCallCount, 0)
        XCTAssertEqual(spy.refreshCapabilityCallCount, 0, "切换筛选条件绝不可发 hello 握手")
        XCTAssertEqual(spy.detectCloudCallCount, 0, "浏览与切筛选阶段绝不可触发读流探测")
    }

    // MARK: - INV-4: 仅当提交前检出仅在 iCloud 优化项时弹出确认提醒；否则直接走 L3 验真与删除
    func testSheetModelPreSubmitCloudConfirmationTriggersOnlyWhenCloudItemsDetected() async {
        let dayMs: Int64 = 86_400_000
        let nowMs: Int64 = 1_800_000_000_000
        let pool = SafeCleanupSnapshotPool(
            rawCandidates: [
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-old-1",
                    orderId: 1,
                    source: .backedUpOrder,
                    primaryHash: integrationHash(0x71),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 40 * dayMs,
                    canDelete: true,
                    estimatedBytes: 4_096
                ),
            ],
            capturedAtMs: nowMs
        )

        // 1) 检出 iCloud 优化项 → 暂停并弹出确认框，不提前调 verify/delete
        let cloudSpy = StubSafeCleanupService(pool: pool)
        cloudSpy.cloudOptimizedCountOverride = 1
        let cloudModel = SafeCleanupSheetModel(service: cloudSpy, scope: .allInBackupScope)
        await cloudModel.loadInitialPoolIfNeeded()
        guard case .preview(let snap) = cloudModel.stage else { return XCTFail("expected .preview") }

        let cloudAlertShown = expectation(description: "cloud confirm shown")
        let cancellable = cloudModel.$showCloudConfirm.dropFirst().sink { shown in
            if shown { cloudAlertShown.fulfill() }
        }
        cloudModel.beginSubmission(
            candidates: snap.filterResult.eligible,
            fallbackSnapshot: snap,
            onEntitlementBlocked: {},
            onRoleForbidden: {},
            onSummaryInvalidated: {},
            onPartialFailure: { _ in }
        )
        await fulfillment(of: [cloudAlertShown], timeout: 2.0)
        cancellable.cancel()

        XCTAssertEqual(cloudModel.pendingCloudConfirm?.cloudCount, 1)
        XCTAssertEqual(cloudSpy.verifyCallCount, 0, "未确认 iCloud 提醒前严禁进入 L3 验真或删除")

        // 用户确认继续 → 走 L3 verify + executeDeletion
        let completed = expectation(description: "cleanup completed after cloud confirm")
        let resultCancel = cloudModel.$stage.sink { stage in
            if case .result = stage { completed.fulfill() }
        }
        cloudModel.confirmCloudAndSubmit(
            onEntitlementBlocked: {},
            onRoleForbidden: {},
            onSummaryInvalidated: {},
            onPartialFailure: { _ in }
        )
        await fulfillment(of: [completed], timeout: 2.0)
        resultCancel.cancel()

        XCTAssertEqual(cloudSpy.verifyCallCount, 1)
        XCTAssertEqual(cloudSpy.deleteCallCount, 1)
    }

    // MARK: - INV-4: 第 1 批系统弹窗拒绝/取消（deletedCount == 0）绝不进绿勾结果页，停留在预览页并保留勾选态；多批中途取消（deletedCount > 0）才进结果页
    func testFirstBatchSystemCancelStaysOnPreviewAndMidWayPartialCancelEntersResult() async {
        L.apply(.zh, defaults: defaults)
        let dayMs: Int64 = 86_400_000
        let nowMs: Int64 = 1_800_000_000_000
        let pool = SafeCleanupSnapshotPool(
            rawCandidates: [
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-cancel-1",
                    orderId: 1,
                    source: .backedUpOrder,
                    primaryHash: integrationHash(0x81),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 40 * dayMs,
                    canDelete: true,
                    estimatedBytes: 4_096
                ),
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-cancel-2",
                    orderId: 2,
                    source: .backedUpOrder,
                    primaryHash: integrationHash(0x82),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 45 * dayMs,
                    canDelete: true,
                    estimatedBytes: 8_192
                ),
            ],
            capturedAtMs: nowMs
        )

        // 1) 第 1 批直接拒绝（deletedCount == 0, cancelledMidWay == true）→ 留在 .preview，绝不进 .result
        let spy = StubSafeCleanupService(pool: pool)
        spy.executeDeletionOverride = { _ in
            SafeCleanupExecutionResult(
                deletedCount: 0,
                freedBytes: 0,
                committedBatches: 0,
                totalBatches: 1,
                skippedMissingCount: 0,
                skippedCannotDeleteCount: 0,
                cancelledMidWay: true,
                includesCloudOptimizedItems: false
            )
        }
        let model = SafeCleanupSheetModel(service: spy, scope: .allInBackupScope)
        await model.loadInitialPoolIfNeeded()
        model.deselectedIds = ["ph-cancel-2"]
        guard case .preview(let initialSnap) = model.stage else {
            return XCTFail("expected .preview")
        }

        let toastShown = expectation(description: "cancelled toast shown")
        let toastCancel = model.$toastMessage.dropFirst().sink { msg in
            if msg != nil { toastShown.fulfill() }
        }
        var sawResultStage = false
        let stageCancel = model.$stage.dropFirst().sink { stage in
            if case .result = stage { sawResultStage = true }
        }

        model.beginSubmission(
            candidates: initialSnap.filterResult.eligible.filter { !model.deselectedIds.contains($0.localIdentifier) },
            fallbackSnapshot: initialSnap,
            onEntitlementBlocked: {},
            onRoleForbidden: {},
            onSummaryInvalidated: {},
            onPartialFailure: { _ in }
        )
        await fulfillment(of: [toastShown], timeout: 2.0)
        toastCancel.cancel()
        stageCancel.cancel()

        XCTAssertFalse(sawResultStage, "0 张被删时绝不能进入 .result 结果页")
        guard case .preview(let restoredSnap) = model.stage else {
            return XCTFail("第 1 批取消后必须停留在 .preview，实际为 \(model.stage)")
        }
        XCTAssertEqual(restoredSnap, initialSnap)
        XCTAssertEqual(model.deselectedIds, ["ph-cancel-2"], "取消后必须保留用户之前的勾选状态")
        XCTAssertEqual(model.toastMessage, L.s("ios_cleanup_cancelled_toast"))

        // 2) 多批中途取消且 deletedCount > 0 → 才进入 .result(partial)
        spy.executeDeletionOverride = { _ in
            SafeCleanupExecutionResult(
                deletedCount: 1,
                freedBytes: 4_096,
                committedBatches: 1,
                totalBatches: 2,
                skippedMissingCount: 0,
                skippedCannotDeleteCount: 0,
                cancelledMidWay: true,
                includesCloudOptimizedItems: false
            )
        }
        let partialResultReached = expectation(description: "partial result reached")
        let partialCancel = model.$stage.dropFirst().sink { stage in
            if case .result(let res) = stage, res.deletedCount == 1, res.cancelledMidWay {
                partialResultReached.fulfill()
            }
        }
        model.beginSubmission(
            candidates: initialSnap.filterResult.eligible,
            fallbackSnapshot: initialSnap,
            onEntitlementBlocked: {},
            onRoleForbidden: {},
            onSummaryInvalidated: {},
            onPartialFailure: { _ in }
        )
        await fulfillment(of: [partialResultReached], timeout: 2.0)
        partialCancel.cancel()
    }

    // MARK: - INV-1 / INV-2: 全屏二级页呈现形态（SafeCleanupScreen 直推 vs SafeCleanupFullScreenView 全屏关闭）与图库分段筛选切换
    func testCleanupFullScreenPresentationAndTimelineFilterSwitching() {
        let pushedScreen = SafeCleanupScreen(scope: .allInBackupScope, scopeTitle: L.s("ios_cleanup_nav_title"))
        XCTAssertFalse(pushedScreen.showsCloseButton, "push 进 NavigationStack 时使用系统返回按钮，不叠加自定义关闭按钮")

        let modalFullScreen = SafeCleanupFullScreenView(scope: .month(year: 2026, month: 3), scopeTitle: "2026.03")
        XCTAssertEqual(modalFullScreen.scope, .month(year: 2026, month: 3))
        XCTAssertEqual(modalFullScreen.scopeTitle, "2026.03")

        let mine = TimelineItem(id: "mine-1", takenAt: Date(), isVideo: false, width: 100, height: 100, bytes: 100, isMine: true)
        let family = TimelineItem(id: "family-1", takenAt: Date(), isVideo: false, width: 100, height: 100, bytes: 100, isMine: false)
        XCTAssertEqual(TimelineFilter.allCases, [.all, .local, .family])
        XCTAssertTrue(TimelineFilter.all.keeps(mine) && TimelineFilter.all.keeps(family))
        XCTAssertTrue(TimelineFilter.local.keeps(mine) && !TimelineFilter.local.keeps(family))
        XCTAssertTrue(!TimelineFilter.family.keeps(mine) && TimelineFilter.family.keeps(family))
    }

    // MARK: - #2478 App 层交接终检、精确版本幂等补账、ledgerCommitFailed 结果页与四语文案校验
    func test2478PhotoKitDeleterHandoffExactVersionLedgerAndResultPresentation() async throws {
        // 1. PhotoKitSafeCleanupDeleter 2 阶段交接：prepare -> 持久写窗口内资产变版本或超龄 -> performSystemDelete 调用 = 0
        final class FakeDriver: PhotoKitDeleteDriver, @unchecked Sendable {
            private let lock = NSLock()
            var syncFailure: PreHandoffCheckFailure?
            var performCalls = 0
            var releasedAttemptIds: [String] = []

            func prepareBatch(_ candidates: [SafeCleanupCandidate], batchAttemptId: String) async throws -> PreparedPhotoKitBatchToken {
                let prepared = PreparedDeleteBatch(batchAttemptId: batchAttemptId, submittedCandidates: candidates, localToken: "gen-1")
                return PreparedPhotoKitBatchToken(prepared: prepared, fingerprintsById: [:], observedBaselineGeneration: 1)
            }

            func validatePreparedSynchronously(_ token: PreparedPhotoKitBatchToken) -> PreHandoffCheckFailure? {
                lock.withLock { syncFailure }
            }

            func performSystemDelete(_ token: PreparedPhotoKitBatchToken) async throws -> SystemDeleteHandoffOutcome {
                lock.withLock { performCalls += 1 }
                return .deleted(deletedIdentifiers: Set(token.prepared.submittedIds))
            }

            func releasePreparedBatch(batchAttemptId: String) {
                lock.withLock { releasedAttemptIds.append(batchAttemptId) }
            }
        }

        let cand = SafeCleanupCandidate(
            localIdentifier: "ph-handoff-1",
            orderIds: [1],
            source: .backedUpOrder,
            primaryHash: integrationHash(0x9a),
            estimatedBytes: 2_048,
            expectedSourceVersion: "1:original"
        )
        let driver = FakeDriver()
        let deleter = PhotoKitSafeCleanupDeleter(driver: driver)

        // 1a. 预登记后同一 PHAsset 换版本 -> 0 次 performChanges，且释放观察令牌
        let p1 = try await deleter.prepareDeleteBatch([cand], batchAttemptId: "att-vchange")
        driver.syncFailure = .assetVersionOrTokenChanged(changedIds: ["ph-handoff-1"])
        let out1 = try await deleter.executePreparedDeleteBatch(p1, preHandoffCheck: { nil })
        XCTAssertEqual(out1, .abortedBeforeSystemCall(.assetVersionOrTokenChanged(changedIds: ["ph-handoff-1"])))
        XCTAssertEqual(driver.performCalls, 0)
        XCTAssertEqual(driver.releasedAttemptIds, ["att-vchange"])

        // 1b. 预登记耗时耗尽证据有效期 -> 0 次 performChanges
        driver.syncFailure = nil
        let p2 = try await deleter.prepareDeleteBatch([cand], batchAttemptId: "att-expired")
        let out2 = try await deleter.executePreparedDeleteBatch(p2, preHandoffCheck: { .evidenceExpired })
        XCTAssertEqual(out2, .abortedBeforeSystemCall(.evidenceExpired))
        XCTAssertEqual(driver.performCalls, 0)

        // 1c. 终检全通过 -> 精确提交 1 次
        let p3 = try await deleter.prepareDeleteBatch([cand], batchAttemptId: "att-ok")
        let out3 = try await deleter.executePreparedDeleteBatch(p3, preHandoffCheck: { nil })
        XCTAssertEqual(out3, .deleted(deletedIdentifiers: ["ph-handoff-1"]))
        XCTAssertEqual(driver.performCalls, 1)

        // 2. LiveSafeCleanupLedgerCommitter 精确版本校验与幂等重放
        let dir = try makeTempDir()
        let orders = try SQLiteOrderStore(directory: dir)
        try orders.claimOwner("desktop-2478", idFloor: 0)
        let hMatch = integrationHash(0x9b)
        let hMismatch = integrationHash(0x9c)
        let orderMatch = try orders.insert(NewOrder(
            mediaId: "ph-match",
            sourceVersion: "1:original",
            bucketId: "a",
            contentHash: hMatch,
            state: .confirmed,
            pairingId: "pair-1"
        ))
        let orderMismatch = try orders.insert(NewOrder(
            mediaId: "ph-mismatch",
            sourceVersion: "1:adj:newver",
            bucketId: "a",
            contentHash: hMismatch,
            state: .confirmed,
            pairingId: "pair-1"
        ))
        let savedStore = SavedToGalleryStore(directory: dir)
        try savedStore.remember(hash: hMatch, localIdentifier: "ph-match")
        let localLib = LocalFirstOriginals(
            reader: FakeOriginalReader(),
            loadIndex: { LocalSourceIndex.read(from: orders) },
            orderStore: orders,
            savedStore: savedStore
        )
        let committer = LiveSafeCleanupLedgerCommitter(
            orders: orders,
            savedToGalleryStore: savedStore,
            localLibrary: localLib
        )
        let batch = [
            SafeCleanupCandidate(localIdentifier: "ph-match", orderIds: [orderMatch.id], source: .both, primaryHash: hMatch, expectedSourceVersion: "1:original"),
            SafeCleanupCandidate(localIdentifier: "ph-mismatch", orderIds: [orderMismatch.id], source: .backedUpOrder, primaryHash: hMismatch, expectedSourceVersion: "1:original"),
        ]
        // 连续两次幂等落账：版本匹配行标 missing，版本已变行原样保留
        try committer.commitDeletedBatch(batch)
        try committer.commitDeletedBatch(batch)
        XCTAssertEqual(try orders.get(orderMatch.id)?.sourceMissing, true)
        XCTAssertEqual(try orders.get(orderMismatch.id)?.sourceMissing, false)
        XCTAssertNil(savedStore.localIdentifier(for: hMatch))

        // 3. ledgerCommitFailed 结果页：展示中性图标 + 补账提示，且抑制 App Store 评分弹窗
        L.apply(.zh, defaults: defaults)
        let ledgerFailedResult = SafeCleanupExecutionResult(
            deletedCount: 3,
            systemDeletedCount: 3,
            ledgerCommitFailed: true,
            freedBytes: 6_144,
            committedBatches: 0,
            totalBatches: 1,
            skippedMissingCount: 0,
            skippedCannotDeleteCount: 0,
            cancelledMidWay: false,
            includesCloudOptimizedItems: false
        )
        let ledgerFailedView = SafeCleanupResultContent(result: ledgerFailedResult, onDone: {})
        let ledgerFailedSymbols = extractRenderedSwiftUISymbols(in: ledgerFailedView)
        XCTAssertTrue(ledgerFailedSymbols.contains("info.circle"))
        XCTAssertFalse(ledgerFailedSymbols.contains("checkmark.circle.fill"))
        let ledgerFailedTexts = extractRenderedSwiftUITexts(in: ledgerFailedView).joined(separator: "\n")
        XCTAssertTrue(ledgerFailedTexts.contains(L.s("ios_cleanup_result_ledger_commit_failed_note")))
        let (memberApp, _, _) = try makeApp(dir: dir)
        XCTAssertFalse(memberApp.shouldRequestCleanupReview(for: ledgerFailedResult))

        // 4. 新错误文案映射覆盖所有新增 SafeCleanupError，且英文/德文/日文无中文泄露
        for lang in [AppLanguage.en, .de, .ja, .zh] {
            L.apply(lang, defaults: defaults)
            let keys = [
                "ios_cleanup_footnote_window_boundary",
                "ios_cleanup_error_reverify_changed",
                "ios_cleanup_result_ledger_commit_failed_note",
            ]
            for key in keys {
                let text = L.s(key)
                XCTAssertFalse(text.isEmpty)
                XCTAssertNotEqual(text, key)
                if lang != .zh {
                    XCTAssertFalse(text.contains("电脑") || text.contains("删除") || text.contains("原图"), "non-zh leaked Chinese in \(lang):\(key)")
                }
            }
            XCTAssertEqual(SafeCleanupSheetModel.errorMessage(for: .bindingMismatch("x")), L.s("ios_cleanup_error_library_unavailable"))
            XCTAssertEqual(SafeCleanupSheetModel.errorMessage(for: .reverificationFailed(missingCount: 1)), L.s("ios_cleanup_error_reverify_changed"))
            XCTAssertEqual(SafeCleanupSheetModel.errorMessage(for: .evidenceExpired), L.s("ios_cleanup_error_reverify_changed"))
            XCTAssertEqual(SafeCleanupSheetModel.errorMessage(for: .localStateChanged), L.s("ios_cleanup_error_reverify_changed"))
        }

        // 5. DeviceRemovalController 遇到 ledgerCommitFailed == true：保留 systemDeletedCount(1) 并展示待补账提示而非纯成功文案
        L.apply(.zh, defaults: defaults)
        let singleLedgerFailedResult = SafeCleanupExecutionResult(
            deletedCount: 1,
            systemDeletedCount: 1,
            ledgerCommitFailed: true,
            freedBytes: 2_048,
            committedBatches: 0,
            totalBatches: 1,
            skippedMissingCount: 0,
            skippedCannotDeleteCount: 0,
            cancelledMidWay: false,
            includesCloudOptimizedItems: false
        )
        let ledgerFailService = StubSafeCleanupService()
        ledgerFailService.executeDeletionOverride = { _ in singleLedgerFailedResult }
        let removalController = DeviceRemovalController()
        let removalCand = SafeCleanupCandidate(
            localIdentifier: "ph-manual-1",
            orderIds: [77],
            source: .backedUpOrder,
            primaryHash: integrationHash(0x9d),
            estimatedBytes: 2_048
        )
        let removalPool = SafeCleanupSnapshotPool(
            rawCandidates: [
                SafeCleanupRawCandidate(
                    localIdentifier: removalCand.localIdentifier,
                    orderId: 77,
                    source: .backedUpOrder,
                    primaryHash: removalCand.primaryHash,
                    orderConfirmed: true,
                    creationDateMs: 1_700_000_000_000,
                    canDelete: true,
                    estimatedBytes: 2_048
                ),
            ],
            capturedAtMs: 1_800_000_000_000
        )
        let started = removalController.requestSingleRemoval(
            hash: removalCand.primaryHash,
            projection: SafeCleanupProjection(pool: removalPool),
            isOnline: true,
            requireWrite: { true }
        )
        XCTAssertTrue(started)
        var capturedRemovedIds: Set<String>?
        var capturedResult: SafeCleanupExecutionResult?
        removalController.confirmRemoval(
            service: ledgerFailService,
            onEntitlementBlocked: {},
            onRemoved: { ids, res in
                capturedRemovedIds = ids
                capturedResult = res
            }
        )
        await removalController.waitForActiveWork()
        XCTAssertEqual(capturedRemovedIds, Set<String>(), "单项删除成功但账本提交失败时不得把该项当成已落账乐观移除")
        XCTAssertEqual(capturedResult?.systemDeletedCount, 1)
        XCTAssertEqual(capturedResult?.ledgerCommitFailed, true)
        XCTAssertEqual(removalController.toast, L.s("ios_cleanup_result_ledger_commit_failed_note"))
    }
}
