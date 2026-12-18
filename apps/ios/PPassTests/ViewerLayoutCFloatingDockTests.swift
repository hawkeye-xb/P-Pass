import PPassCore
import SwiftUI
import UIKit
import XCTest
@testable import PPass

private protocol ViewerDockBodyInspectable {
    func viewerDockChildren() -> [Any]
}

extension ViewerDockBodyInspectable where Self: View {
    func viewerDockChildren() -> [Any] { [body] }
}

extension ForEach: ViewerDockBodyInspectable where Content: View {
    func viewerDockChildren() -> [Any] {
        data.map { content($0) as Any }
    }
}

extension ViewerBottomInfoBar: ViewerDockBodyInspectable {}
extension ViewerPhotoDetailSheet: ViewerDockBodyInspectable {}

private final class BlockingOriginalCoordinator: OriginalAssetCoordinating, @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL
    private var _viewOriginalCalls = 0
    private var _preparePageCalls = 0
    private var _cancelledCount = 0
    private var _leaseReleaseCount = 0
    private var suspendGate = false
    private var startedCont: AsyncStream<Void>.Continuation?
    private var releaseCont: AsyncStream<Void>.Continuation?
    private var releaseStream: AsyncStream<Void>?
    private var observers: [UUID: @Sendable (Set<String>) -> Void] = [:]
    var viewOriginalStarted: AsyncStream<Void>?

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    var viewOriginalCalls: Int { lock.withLock { _viewOriginalCalls } }
    var preparePageCalls: Int { lock.withLock { _preparePageCalls } }
    var cancelledCount: Int { lock.withLock { _cancelledCount } }
    var leaseReleaseCount: Int { lock.withLock { _leaseReleaseCount } }

    func armSuspendingNextViewOriginal() {
        var started: AsyncStream<Void>.Continuation!
        let stream = AsyncStream<Void> { started = $0 }
        var released: AsyncStream<Void>.Continuation!
        let rStream = AsyncStream<Void> { released = $0 }
        lock.withLock {
            suspendGate = true
            startedCont = started
            viewOriginalStarted = stream
            releaseCont = released
            releaseStream = rStream
        }
    }

    func releaseSuspendedViewOriginal() {
        lock.withLock {
            suspendGate = false
            releaseCont?.yield()
            releaseCont?.finish()
            releaseCont = nil
        }
    }

    func disarmSuspending() {
        lock.withLock {
            suspendGate = false
            startedCont?.finish()
            startedCont = nil
            releaseCont?.finish()
            releaseCont = nil
            releaseStream = nil
        }
    }

    func emitObservedChange(_ hashes: Set<String>) {
        let list = lock.withLock { Array(observers.values) }
        for handler in list {
            handler(hashes)
        }
    }

    func initialState(for item: TimelineItem) -> PageAssetState {
        PageAssetState(
            hash: item.id,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: item.bytes,
            isVideo: item.isVideo
        )
    }

    func preparePage(for item: TimelineItem) async -> (PageAssetState, OriginalAssetLease?) {
        lock.withLock { _preparePageCalls += 1 }
        return (initialState(for: item), nil)
    }

    func existingLocalOriginal(for item: TimelineItem) async -> OriginalAssetLease? { nil }

    func viewOriginal(
        for item: TimelineItem,
        isOnline: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease {
        guard isOnline else { throw OriginalAssetFailure.computerOffline }
        let (shouldSuspend, started, rStream) = lock.withLock {
            () -> (Bool, AsyncStream<Void>.Continuation?, AsyncStream<Void>?) in
            _viewOriginalCalls += 1
            return (suspendGate, startedCont, releaseStream)
        }
        progress(0.25)
        if shouldSuspend {
            started?.yield()
            started?.finish()
            try await withTaskCancellationHandler {
                if let rStream {
                    for await _ in rStream { break }
                }
                try Task.checkCancellation()
                if lock.withLock({ suspendGate }) {
                    throw OriginalAssetFailure.originalUnavailable
                }
            } onCancel: {
                self.lock.withLock {
                    self._cancelledCount += 1
                    self.releaseCont?.finish()
                }
            }
        }
        try Task.checkCancellation()
        return OriginalAssetLease(
            hash: item.id,
            fileURL: fileURL,
            origin: .cacheBucket4,
            onRelease: { [weak self] in
                self?.lock.withLock {
                    self?._leaseReleaseCount += 1
                }
            }
        )
    }

    func saveToGallery(item _: TimelineItem, isOnline _: Bool, progress _: @escaping @Sendable (Double) -> Void) async throws -> SaveToGalleryOutcome { .saved }
    func prepareSingleShare(item _: TimelineItem, isOnline _: Bool, progress _: @escaping @Sendable (Double) -> Void) async throws -> OriginalAssetLease {
        throw OriginalAssetFailure.originalUnavailable
    }
    func saveBatch(items _: [TimelineItem], isOnline _: Bool, maxConcurrency _: Int, onProgress _: @escaping @Sendable (Int, Int) -> Void) async -> CoordinatorBatchSaveResult {
        CoordinatorBatchSaveResult()
    }
    func prepareBatchShare(items _: [TimelineItem], isOnline _: Bool, maxConcurrency _: Int, onProgress _: @escaping @Sendable (Int, Int) -> Void) async throws -> BatchSharePreparedPayload {
        throw OriginalAssetFailure.originalUnavailable
    }
    @discardableResult func observeStateChanges(_ handler: @escaping @Sendable (Set<String>) -> Void) -> UUID {
        let token = UUID()
        lock.withLock { observers[token] = handler }
        return token
    }
    func removeStateObserver(_ token: UUID) {
        _ = lock.withLock { observers.removeValue(forKey: token) }
    }
    func cancelAllForDisconnect() {}
}

private final class StubDockTimeline: TimelineSource {
    private let base = FakeTimeline(scenario: .normal)
    private let storageKinds: [String: LocalAssetStorageKind]

    init(storageKinds: [String: LocalAssetStorageKind]) {
        self.storageKinds = storageKinds
    }

    func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage {
        try await base.page(cursor: cursor, reason: reason)
    }

    func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage {
        try await base.thumbnail(item, large: large)
    }

    func cachedOriginal(_ item: TimelineItem) -> URL? {
        base.cachedOriginal(item)
    }

    func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL {
        try await base.original(item, progress: progress)
    }

    func hasLocalOriginal(hash: String) -> Bool {
        localStorageKind(hash: hash) != .computerOnly
    }

    func localStorageKind(hash: String) -> LocalAssetStorageKind {
        storageKinds[hash.lowercased()] ?? .computerOnly
    }
}

/// `#2424` 布局 C（单层居中毛玻璃浮岛胶囊、贴底居中元信息、顶栏时间、照片详情 Sheet、
/// 浏览方向跟踪、程序化平滑翻页、单手移除后顺向自动翻页、跨语言零汉字泄漏）单元测试。
@MainActor
final class ViewerLayoutCFloatingDockTests: XCTestCase {
    private let localHash = String(repeating: "a", count: 64)
    private let remoteHash = String(repeating: "b", count: 64)
    private let folderHash = String(repeating: "c", count: 64)

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ViewerLayoutCFloatingDockTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        L.reset()
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeEligibility(
        hash: String,
        isEligible: Bool,
        bytes: Int64 = 4_200_000,
        ineligibleReason: SafeCleanupIneligibleReason = .notPresentOnDevice
    ) -> SafeCleanupAssetEligibility {
        let candidate: SafeCleanupCandidate? = isEligible
            ? SafeCleanupCandidate(
                localIdentifier: "ph-\(hash.prefix(6))",
                orderIds: [1],
                source: .backedUpOrder,
                primaryHash: hash,
                isLivePhoto: false,
                companionHash: nil,
                protectAnchorTimeMs: 1_700_000_000_000,
                isFavorite: false,
                locallyAvailable: true,
                estimatedBytes: bytes
            )
            : nil
        return SafeCleanupAssetEligibility(
            hash: hash,
            isEligible: isEligible,
            candidate: candidate,
            releasableBytes: isEligible ? bytes : 0,
            ineligibleReason: isEligible ? nil : ineligibleReason
        )
    }

    private func makeItem(
        id: String,
        takenAt: Date = Date(timeIntervalSince1970: 1_733_702_400),
        isVideo: Bool = false,
        width: Int? = 4032,
        height: Int? = 3024,
        bytes: Int64? = 4_200_000,
        isMine: Bool? = true,
        durationMs: Int64? = nil,
        srcDevice: String? = nil,
        sourceCount: Int? = nil
    ) -> TimelineItem {
        TimelineItem(
            id: id,
            takenAt: takenAt,
            isVideo: isVideo,
            width: width,
            height: height,
            bytes: bytes,
            isMine: isMine,
            durationMs: durationMs,
            srcDevice: srcDevice,
            sourceCount: sourceCount
        )
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00 ... 0x9FFF).contains(scalar.value)
        }
    }

    private nonisolated static func makeSolidTestImage() -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
        return renderer.image { ctx in
            UIColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1.0).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
    }

    private static func extractRenderedSwiftUITexts(in root: Any) -> [String] {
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
            if let inspectable = value as? ViewerDockBodyInspectable {
                for child in inspectable.viewerDockChildren() {
                    walk(child, depth: depth + 1)
                }
                return
            }
            if mirror.displayStyle == .optional {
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

    private static func extractButtonActions(in root: Any) -> [(texts: [String], action: () -> Void)] {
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
            if let inspectable = value as? ViewerDockBodyInspectable {
                for child in inspectable.viewerDockChildren() {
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

    private static func collectRenderedTextAndLabels(in root: AnyObject) -> [String] {
        var result: [String] = []
        var visited = Set<ObjectIdentifier>()

        func walk(_ node: AnyObject) {
            let oid = ObjectIdentifier(node)
            guard visited.insert(oid).inserted else { return }
            if let label = node as? UILabel, let text = label.text, !text.isEmpty {
                result.append(text)
            }
            if let obj = node as? NSObject {
                if let a11yLabel = obj.accessibilityLabel, !a11yLabel.isEmpty {
                    result.append(a11yLabel)
                }
                if let a11yValue = obj.accessibilityValue, !a11yValue.isEmpty {
                    result.append(a11yValue)
                }
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        walk(child as AnyObject)
                    }
                }
                let count = obj.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for i in 0 ..< count {
                        if let child = obj.accessibilityElement(at: i) {
                            walk(child as AnyObject)
                        }
                    }
                }
            }
            if let view = node as? UIView {
                for sub in view.subviews {
                    walk(sub)
                }
            }
        }

        walk(root)
        return result
    }

    private static func collectButtonLabels(in root: Any, results: inout [Any]) {
        let typeName = String(describing: type(of: root))
        let mirror = Mirror(reflecting: root)
        if typeName.hasPrefix("Button<"),
           let label = mirror.children.first(where: { $0.label == "label" })?.value {
            results.append(label)
            return
        }
        for child in mirror.children {
            collectButtonLabels(in: child.value, results: &results)
        }
    }

    private static func containsTypeName(_ value: Any, matching target: String, depth: Int = 0) -> Bool {
        if depth > 40 { return false }
        if String(describing: type(of: value)).contains(target) { return true }
        for child in Mirror(reflecting: value).children {
            if containsTypeName(child.value, matching: target, depth: depth + 1) {
                return true
            }
        }
        return false
    }

    private static func layoutAllCollectionViews(in root: UIView) {
        if let cv = root as? UICollectionView {
            cv.setNeedsLayout()
            cv.layoutIfNeeded()
        }
        for sub in root.subviews {
            layoutAllCollectionViews(in: sub)
        }
    }

    private func mountInWindow<V: View>(_ view: V, size: CGSize = CGSize(width: 393, height: 852)) throws -> (window: UIWindow, host: UIHostingController<AnyView>) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: AnyView(view))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        Self.layoutAllCollectionViews(in: host.view)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.view.layoutIfNeeded()
        return (window, host)
    }

    private static func accessibilityIdentifier(of node: AnyObject) -> String? {
        if let ident = node as? UIAccessibilityIdentification {
            return ident.accessibilityIdentifier
        }
        if let obj = node as? NSObject {
            let sel = NSSelectorFromString("accessibilityIdentifier")
            if obj.responds(to: sel) {
                return obj.perform(sel)?.takeUnretainedValue() as? String
            }
        }
        return nil
    }

    private func findAccessibilityObject(identifier: String, in root: AnyObject) -> NSObject? {
        var visited = Set<ObjectIdentifier>()

        func walk(_ node: AnyObject) -> NSObject? {
            let oid = ObjectIdentifier(node)
            guard visited.insert(oid).inserted else { return nil }
            if Self.accessibilityIdentifier(of: node) == identifier,
               let obj = node as? NSObject {
                return obj
            }
            if let obj = node as? NSObject {
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        if let hit = walk(child as AnyObject) {
                            return hit
                        }
                    }
                }
                let count = obj.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for i in 0 ..< count {
                        if let child = obj.accessibilityElement(at: i),
                           let hit = walk(child as AnyObject) {
                            return hit
                        }
                    }
                }
            }
            if let view = node as? UIView {
                for sub in view.subviews {
                    if let hit = walk(sub) {
                        return hit
                    }
                }
            }
            return nil
        }

        return walk(root)
    }

    // MARK: - 1. 布局 C 浮岛三态投影 & 离线态 & 进度百分比

    func test_dock_secondary_action_three_states_and_offline_dimming() {
        let localEligible = makeEligibility(hash: localHash, isEligible: true, bytes: 4_200_000)
        let ineligible = makeEligibility(hash: folderHash, isEligible: false, bytes: 0)
        let localPage = PageAssetState(
            hash: localHash,
            inSystemGallery: true,
            displaySource: .original(.localLibrary),
            loadPhase: .ready(.localLibrary),
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )

        // 状态 1：本机可安全移除（在线 / 离线）
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: true,
                eligibility: localEligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: localPage,
                isOnline: true
            ),
            .removeFromPhone(isOfflineDimmed: false)
        )
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: true,
                eligibility: localEligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: localPage,
                isOnline: false
            ),
            .removeFromPhone(isOfflineDimmed: true)
        )
        // 无 safeCleanup 能力时不展示移除按钮
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: true,
                eligibility: localEligible,
                hasSafeCleanup: false,
                hasOriginalsCoordinator: true,
                pageState: localPage,
                isOnline: true
            ),
            .none
        )

        // 状态 2：仅电脑端 1440 预览态（在线 / 离线 / 加载百分比 / 无声明大小 / 原图加载完切换回单按钮）
        let remotePreview = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )
        let expectedSizeLabel = L.f("ios_viewer_dock_original_size", ViewerPresentationProjection.formatBytes(4_200_000))
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: false,
                eligibility: ineligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: remotePreview,
                isOnline: true
            ),
            .loadOriginal(label: expectedSizeLabel, isLoading: false, progressPercent: nil, isOfflineDimmed: false)
        )
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: false,
                eligibility: ineligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: remotePreview,
                isOnline: false
            ),
            .loadOriginal(label: expectedSizeLabel, isLoading: false, progressPercent: nil, isOfflineDimmed: true)
        )

        let remoteLoading = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .loading(progress: 0.42),
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: false,
                eligibility: ineligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: remoteLoading,
                isOnline: false
            ),
            .loadOriginal(
                label: L.f("ios_viewer_dock_loading_original_pct", 42),
                isLoading: true,
                progressPercent: 42,
                isOfflineDimmed: false
            )
        )

        let remoteNoBytes = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: nil,
            isVideo: false
        )
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: false,
                eligibility: ineligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: remoteNoBytes,
                isOnline: true
            ),
            .loadOriginal(
                label: L.s("ios_viewer_dock_original_plain"),
                isLoading: false,
                progressPercent: nil,
                isOfflineDimmed: false
            )
        )

        // 状态 3：原图缓存加载完成、本机不可移除文件夹、视频封面态均保持单按钮
        let remoteCachedOriginal = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .original(.cacheBucket4),
            loadPhase: .ready(.cacheBucket4),
            localFileURL: URL(fileURLWithPath: "/tmp/orig.jpg"),
            declaredBytes: 4_200_000,
            isVideo: false
        )
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: false,
                eligibility: ineligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: remoteCachedOriginal,
                isOnline: true
            ),
            .none
        )

        let folderState = PageAssetState(
            hash: folderHash,
            inSystemGallery: false,
            displaySource: .original(.localFolder),
            loadPhase: .ready(.localFolder),
            localFileURL: URL(fileURLWithPath: "/tmp/folder.jpg"),
            declaredBytes: 1_500_000,
            isVideo: false
        )
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: true,
                eligibility: ineligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: folderState,
                isOnline: true
            ),
            .none
        )

        let remoteVideoPreview = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: 12_000_000,
            isVideo: true
        )
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: false,
                eligibility: ineligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: remoteVideoPreview,
                isOnline: true
            ),
            .none
        )
    }

    // MARK: - 2. 单层胶囊视觉红线 & ≥44pt 触控热区实测

    func test_single_layer_capsule_has_no_inner_pills_and_enforces_44pt_tap_targets() throws {
        let item = makeItem(id: localHash)
        let localEligible = makeEligibility(hash: localHash, isEligible: true, bytes: 4_200_000)
        var infoTapped = false
        var removeTapped = false
        let bar = ViewerBottomInfoBar(
            item: item,
            onLocalDevice: true,
            releasableBytes: 4_200_000,
            hasOriginalsCoordinator: true,
            pageState: PageAssetState(
                hash: localHash,
                inSystemGallery: true,
                displaySource: .original(.localLibrary),
                loadPhase: .ready(.localLibrary),
                localFileURL: nil,
                declaredBytes: 4_200_000,
                isVideo: false
            ),
            isOnline: true,
            hasSafeCleanup: true,
            eligibility: localEligible,
            storageKind: .systemGallery,
            onShowInfo: { infoTapped = true },
            onRequestRemove: { removeTapped = true },
            onRequestOriginal: {}
        )

        var buttonLabels: [Any] = []
        Self.collectButtonLabels(in: bar.body, results: &buttonLabels)
        XCTAssertEqual(buttonLabels.count, 2, "本机可移除态浮岛应精确包含详情与移除本机两枚按钮")
        for label in buttonLabels {
            XCTAssertFalse(Self.containsTypeName(label, matching: "Capsule"), "严禁在浮岛按钮内部嵌套第二层 Capsule")
            XCTAssertFalse(Self.containsTypeName(label, matching: "RoundedRectangle"), "严禁在浮岛按钮内部嵌套圆角矩形背景")
        }

        var frames: [String: CGRect] = [:]
        let mounted = try mountInWindow(
            VStack {
                Spacer()
                bar
            }
            .onPreferenceChange(ViewerDockFramePreferenceKey.self) { measured in
                frames = measured
            }
        )
        defer {
            mounted.window.rootViewController = nil
            mounted.window.isHidden = true
        }

        let infoFrame = try XCTUnwrap(frames["viewerDockInfoButton"], "必须实测到详情按钮布局矩形")
        let removeFrame = try XCTUnwrap(frames["viewerDockRemoveButton"], "必须实测到移除按钮布局矩形")
        let metaFrame = try XCTUnwrap(frames["viewerBottomInfoText"], "必须实测到底部居中元信息布局矩形")
        XCTAssertGreaterThanOrEqual(infoFrame.width, 44, "详情按钮触控宽度必须 ≥ 44pt：\(infoFrame)")
        XCTAssertGreaterThanOrEqual(infoFrame.height, 44, "详情按钮触控高度必须 ≥ 44pt：\(infoFrame)")
        XCTAssertGreaterThanOrEqual(removeFrame.width, 44, "移除按钮触控宽度必须 ≥ 44pt：\(removeFrame)")
        XCTAssertGreaterThanOrEqual(removeFrame.height, 44, "移除按钮触控高度必须 ≥ 44pt：\(removeFrame)")
        XCTAssertGreaterThanOrEqual(metaFrame.height, 16, "底部元信息行必须有实测非零高度：\(metaFrame)")
        XCTAssertGreaterThanOrEqual(metaFrame.minY, infoFrame.maxY, "元信息行必须位于浮岛胶囊下方：meta=\(metaFrame), dock=\(infoFrame)")

        let renderedSwiftUITexts = Self.extractRenderedSwiftUITexts(in: bar.body)
        XCTAssertTrue(renderedSwiftUITexts.contains(L.s("ios_viewer_dock_info")))
        XCTAssertTrue(renderedSwiftUITexts.contains(L.s("ios_viewer_dock_remove")))
        XCTAssertTrue(
            renderedSwiftUITexts.contains(
                ViewerPresentationProjection.bottomInfoText(
                    item: item,
                    onLocalDevice: true,
                    releasableBytes: 4_200_000,
                    storageKind: .systemGallery
                )
            )
        )

        let buttons = Self.extractButtonActions(in: bar.body)
        try XCTUnwrap(buttons.first(where: { $0.texts.contains(L.s("ios_viewer_dock_info")) })).action()
        try XCTUnwrap(buttons.first(where: { $0.texts.contains(L.s("ios_viewer_dock_remove")) })).action()
        XCTAssertTrue(infoTapped)
        XCTAssertTrue(removeTapped)
    }

    func test_offline_dock_remove_tap_shows_computer_offline_toast() throws {
        let item = makeItem(id: localHash, bytes: 4_200_000)
        let pool = SafeCleanupSnapshotPool(
            rawCandidates: [
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-offline-1",
                    sourceIdentifier: "ph-offline-1",
                    albumIdentifiers: ["album-1"],
                    orderId: 1,
                    source: .backedUpOrder,
                    primaryHash: localHash,
                    orderConfirmed: true,
                    sourceMissing: false,
                    sourceVersionMatches: true,
                    isLivePhoto: false,
                    companionConfirmed: false,
                    companionHash: nil,
                    creationDateMs: 1_700_000_000_000,
                    savedAtMs: nil,
                    hasAdjustmentData: false,
                    modificationDateMs: nil,
                    isFavorite: false,
                    locallyAvailable: true,
                    canDelete: true,
                    estimatedBytes: 4_200_000,
                    isFolderSource: false
                )
            ],
            photoAccessDenied: false,
            folderSummary: nil,
            capturedAtMs: 1_700_000_000_000
        )
        let projection = SafeCleanupProjection(pool: pool)
        let viewerState = ViewerState(index: 0, isOnline: false)
        var frames: [String: CGRect] = [:]
        let viewer = MediaViewer(
            session: ViewerSession(items: [item], start: 0),
            timeline: StubDockTimeline(storageKinds: [localHash.lowercased(): .systemGallery]),
            media: FakeMediaLibrary(scenario: .normal),
            safeCleanup: NoopSafeCleanupService(),
            cleanupProjection: projection,
            isOnline: false,
            state: viewerState
        )
        .onPreferenceChange(ViewerDockFramePreferenceKey.self) { measured in
            frames = measured
        }
        let mounted = try mountInWindow(viewer)
        defer {
            mounted.host.willMove(toParent: nil)
            mounted.window.rootViewController = nil
            mounted.window.isHidden = true
        }

        let mountDeadline = Date().addingTimeInterval(2.0)
        while Date() < mountDeadline && frames["viewerDockRemoveButton"] == nil {
            mounted.host.view.setNeedsLayout()
            mounted.host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let removeFrame = try XCTUnwrap(
            frames["viewerDockRemoveButton"],
            "离线态本机可移除照片必须在浮岛挂载移除按钮并完成真实渲染测量"
        )
        XCTAssertGreaterThanOrEqual(removeFrame.width, 44)
        XCTAssertGreaterThanOrEqual(removeFrame.height, 44)

        let removal = DeviceRemovalController()
        var buyoutTriggered = false
        let bar = ViewerBottomInfoBar(
            item: item,
            onLocalDevice: true,
            releasableBytes: 4_200_000,
            hasOriginalsCoordinator: false,
            pageState: PageAssetState(
                hash: localHash,
                inSystemGallery: true,
                displaySource: .original(.localLibrary),
                loadPhase: .ready(.localLibrary),
                localFileURL: nil,
                declaredBytes: 4_200_000,
                isVideo: false
            ),
            isOnline: false,
            hasSafeCleanup: true,
            eligibility: projection.eligibility(forHash: localHash),
            storageKind: .systemGallery,
            onRequestRemove: {
                _ = MediaViewer.handleRemoveFromPhoneRequest(
                    hash: item.id,
                    isBusy: false,
                    isOnline: false,
                    projection: projection,
                    removal: removal,
                    state: viewerState,
                    requireWrite: {
                        buyoutTriggered = true
                        return false
                    }
                )
            },
            onRequestOriginal: {}
        )
        let actions = Self.extractButtonActions(in: bar.body)
        let removeAction = try XCTUnwrap(
            actions.first(where: { $0.texts.contains(L.s("ios_viewer_dock_remove")) }),
            "浮岛必须挂载「移除本机」按钮动作"
        )
        removeAction.action()

        let expectedOfflineToast = L.s("viewer_original_computer_offline")
        XCTAssertEqual(viewerState.toast, expectedOfflineToast, "离线点击浮岛移除按钮必须弹出「\(expectedOfflineToast)」轻提示")
        XCTAssertFalse(removal.showConfirm, "离线态绝不能发起系统删除确认流程")
        XCTAssertFalse(buyoutTriggered, "离线提示应在买断/写入门禁前拦住")
    }

    // MARK: - 3. 居中精简元信息行

    func test_centered_meta_info_line_variants() {
        let localItem = makeItem(id: localHash, bytes: 4_200_000)
        let localMeta = ViewerPresentationProjection.bottomInfoText(
            item: localItem,
            onLocalDevice: true,
            releasableBytes: 4_200_000
        )
        XCTAssertEqual(
            localMeta,
            "\(L.f("ios_viewer_meta_on_phone", ViewerPresentationProjection.formatBytes(4_200_000))) · 4032×3024"
        )

        let remoteVideo = makeItem(
            id: remoteHash,
            isVideo: true,
            width: 1080,
            height: 1920,
            bytes: 12_500_000,
            isMine: false,
            durationMs: 125_000
        )
        let remoteVideoMeta = ViewerPresentationProjection.bottomInfoText(
            item: remoteVideo,
            onLocalDevice: false,
            releasableBytes: 0
        )
        XCTAssertEqual(
            remoteVideoMeta,
            "\(L.f("ios_viewer_meta_computer_only_size", ViewerPresentationProjection.formatBytes(12_500_000))) · 1080×1920 · 2:05"
        )

        let plainRemote = makeItem(id: remoteHash, width: nil, height: nil, bytes: nil)
        XCTAssertEqual(
            ViewerPresentationProjection.bottomInfoText(item: plainRemote, onLocalDevice: false, releasableBytes: 0),
            L.s("ios_viewer_meta_computer_only_plain")
        )
    }

    // MARK: - 4. 顶栏当年/跨年日期格式化（绑定 L.currentLocale）

    func test_compact_date_same_year_vs_cross_year_and_full_date() {
        let tz = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 16, minute: 30, second: 0))!
        let sameYear = cal.date(from: DateComponents(year: 2026, month: 6, day: 5, hour: 9, minute: 7, second: 42))!
        let crossYear = cal.date(from: DateComponents(year: 2024, month: 12, day: 9, hour: 23, minute: 45, second: 11))!

        for locale in [Locale(identifier: "en_US"), Locale(identifier: "zh_Hans_CN")] {
            XCTAssertEqual(
                ViewerPresentationProjection.compactDateText(for: sameYear, now: now, timeZone: tz, locale: locale),
                "06-05 09:07"
            )
            XCTAssertEqual(
                ViewerPresentationProjection.compactDateText(for: crossYear, now: now, timeZone: tz, locale: locale),
                "2024-12-09 23:45"
            )
            XCTAssertEqual(
                ViewerPresentationProjection.fullDateText(for: crossYear, timeZone: tz, locale: locale),
                "2024-12-09 23:45:11"
            )
        }
    }

    // MARK: - 5. 浏览方向跟踪 + 边界反退 + 单张停原地 + 沉浸状态保留

    func test_browse_direction_and_removal_auto_advance_boundaries_and_chrome_preservation() {
        let state = ViewerState(index: 2, isOnline: true)
        XCTAssertEqual(state.browseDirection, 1, "初始未左右滑动时默认正向 (+1)")

        state.recordUserNavigation(to: 3)
        XCTAssertEqual(state.index, 3)
        XCTAssertEqual(state.browseDirection, 1)

        state.recordUserNavigation(to: 2)
        XCTAssertEqual(state.index, 2)
        XCTAssertEqual(state.browseDirection, -1)

        // 停在同页不改写方向
        state.recordUserNavigation(to: 2)
        XCTAssertEqual(state.browseDirection, -1)

        // 沉浸隐藏态下删除并自动翻页，chromeVisible 必须保持 false
        state.chromeVisible = false
        let backwardStep = state.advanceAfterRemoval(count: 5)
        XCTAssertEqual(backwardStep, ViewerAutoAdvanceTarget(targetIndex: 1, navigationDirection: -1))
        XCTAssertEqual(state.index, 1)
        XCTAssertEqual(state.browseDirection, -1)
        XCTAssertFalse(state.chromeVisible)

        // 触及首张 (index == 0) 且方向为 -1：反退至 index 1 并将方向更新为 +1
        let headState = ViewerState(index: 0, isOnline: true, browseDirection: -1)
        let headBounce = headState.advanceAfterRemoval(count: 4)
        XCTAssertEqual(headBounce, ViewerAutoAdvanceTarget(targetIndex: 1, navigationDirection: 1))
        XCTAssertEqual(headState.index, 1)
        XCTAssertEqual(headState.browseDirection, 1)
        let followAfterHead = headState.advanceAfterRemoval(count: 4)
        XCTAssertEqual(followAfterHead, ViewerAutoAdvanceTarget(targetIndex: 2, navigationDirection: 1))

        // 触及末张 (index == 3, count == 4) 且方向为 +1：反退至 index 2 并将方向更新为 -1
        let tailState = ViewerState(index: 3, isOnline: true, browseDirection: 1)
        let tailBounce = tailState.advanceAfterRemoval(count: 4)
        XCTAssertEqual(tailBounce, ViewerAutoAdvanceTarget(targetIndex: 2, navigationDirection: -1))
        XCTAssertEqual(tailState.index, 2)
        XCTAssertEqual(tailState.browseDirection, -1)
        let followAfterTail = tailState.advanceAfterRemoval(count: 4)
        XCTAssertEqual(followAfterTail, ViewerAutoAdvanceTarget(targetIndex: 1, navigationDirection: -1))

        // 全表仅剩 1 张：返回 nil 并停原地
        let singleState = ViewerState(index: 0, isOnline: true)
        XCTAssertNil(singleState.advanceAfterRemoval(count: 1))
        XCTAssertEqual(singleState.index, 0)
    }

    // MARK: - 6. PageViewer 程序化翻页驱动真实 UIPageViewController

    func test_programmatic_index_change_drives_real_page_viewer() throws {
        let items = [
            makeItem(id: localHash),
            makeItem(id: remoteHash),
            makeItem(id: folderHash),
        ]
        let viewerState = ViewerState(index: 1, isOnline: true, browseDirection: 1)
        let viewer = MediaViewer(
            session: ViewerSession(items: items, start: 1),
            timeline: FakeTimeline(scenario: .normal),
            media: FakeMediaLibrary(scenario: .normal),
            isOnline: true,
            state: viewerState
        )
        let mounted = try mountInWindow(viewer)
        defer {
            mounted.host.willMove(toParent: nil)
            mounted.window.rootViewController = nil
            mounted.window.isHidden = true
        }

        func findPageVC(in vc: UIViewController) -> UIPageViewController? {
            if let pvc = vc as? UIPageViewController { return pvc }
            for child in vc.children {
                if let hit = findPageVC(in: child) { return hit }
            }
            return nil
        }

        func waitUntil(_ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(3.0)
            while Date() < deadline {
                mounted.host.view.setNeedsLayout()
                mounted.host.view.layoutIfNeeded()
                if condition() { return true }
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
            return condition()
        }

        var pageVC: UIPageViewController?
        XCTAssertTrue(waitUntil {
            pageVC = findPageVC(in: mounted.host)
            return pageVC?.viewControllers?.first != nil
        }, "MediaViewer 必须挂载真实 UIPageViewController")
        let vcAtPage1 = try XCTUnwrap(pageVC?.viewControllers?.first)

        // 正向推进 1 -> 2
        viewerState.advanceAfterRemoval(count: items.count)
        XCTAssertEqual(viewerState.index, 2)
        XCTAssertTrue(waitUntil {
            guard let currentVC = pageVC?.viewControllers?.first else { return false }
            return currentVC !== vcAtPage1
        }, "程序化更改 state.index 后 UIPageViewController 必须切换到下一页")
        let vcAtPage2 = try XCTUnwrap(pageVC?.viewControllers?.first)

        // 反向推进 2 -> 1，必须复用或切回页 1 控制器（与页 2 不同）
        viewerState.browseDirection = -1
        viewerState.advanceAfterRemoval(count: items.count)
        XCTAssertEqual(viewerState.index, 1)
        XCTAssertTrue(waitUntil {
            guard let currentVC = pageVC?.viewControllers?.first else { return false }
            return currentVC !== vcAtPage2
        }, "反向程序化翻页必须将 UIPageViewController 切回上一页")
    }

    // MARK: - 7. 照片详情 Sheet 投影、存储与清理资格解耦、真实渲染行

    func test_photo_detail_sheet_projection_and_rendered_rows() throws {
        let tz = TimeZone(secondsFromGMT: 0)!
        let videoItem = TimelineItem(
            id: remoteHash,
            takenAt: Date(timeIntervalSince1970: 1_733_702_400),
            isVideo: true,
            width: 1920,
            height: 1080,
            bytes: 24_000_000,
            isMine: false,
            durationMs: 65_000,
            srcDevice: "peer-1",
            sourceCount: 2,
            mediaType: "video/quicktime"
        )

        let localEligible = makeEligibility(hash: localHash, isEligible: true, bytes: 24_000_000)
        let keptIneligible = makeEligibility(hash: localHash, isEligible: false, bytes: 0, ineligibleReason: .cannotDelete)
        let folderIneligible = SafeCleanupAssetEligibility(
            hash: folderHash,
            isEligible: false,
            candidate: nil,
            releasableBytes: 0,
            ineligibleReason: .folderSource
        )
        let remoteIneligible = makeEligibility(hash: remoteHash, isEligible: false, bytes: 0, ineligibleReason: .notPresentOnDevice)

        let systemGalleryState = PageAssetState(
            hash: localHash,
            inSystemGallery: true,
            displaySource: .original(.localLibrary),
            loadPhase: .ready(.localLibrary),
            localFileURL: nil,
            declaredBytes: 24_000_000,
            isVideo: true
        )
        let folderPhotoState = PageAssetState(
            hash: folderHash,
            inSystemGallery: false,
            displaySource: .original(.localFolder),
            loadPhase: .ready(.localFolder),
            localFileURL: URL(fileURLWithPath: "/tmp/holiday.heic"),
            declaredBytes: 4_200_000,
            isVideo: false
        )
        let cachedState = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .original(.cacheBucket4),
            loadPhase: .ready(.cacheBucket4),
            localFileURL: URL(fileURLWithPath: "/tmp/cache.mov"),
            declaredBytes: 24_000_000,
            isVideo: true
        )
        let previewState = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: 24_000_000,
            isVideo: true
        )

        let archivedDate = Date(timeIntervalSince1970: 1_733_819_400) // 2024-12-10 08:30:00 UTC
        let phoneMeta = LocalAssetMetadata(
            storageKind: .systemGallery,
            fileName: "IMG_2024.MOV",
            formatLabel: "MOV",
            archivedAt: archivedDate
        )
        let phoneSnap = ViewerPhotoDetailProjection.snapshot(
            item: videoItem,
            onLocalDevice: true,
            releasableBytes: 24_000_000,
            pageState: systemGalleryState,
            eligibility: localEligible,
            localMetadata: phoneMeta,
            timeZone: tz,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(phoneSnap.fileName, "IMG_2024.MOV")
        XCTAssertEqual(phoneSnap.formatText, "MOV")
        XCTAssertEqual(phoneSnap.takenAtText, "2024-12-09 00:00:00")
        XCTAssertEqual(phoneSnap.archivedAtText, "2024-12-10 08:30:00")
        XCTAssertEqual(phoneSnap.dimensionsText, "1920×1080")
        XCTAssertEqual(phoneSnap.durationText, "1:05")
        XCTAssertEqual(phoneSnap.backupStatusText, L.s("ios_viewer_detail_backup_removable"))
        XCTAssertEqual(phoneSnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_and_phone"))

        // 本机相册保留态（不可清理）vs 可清理态必须区分备份状态
        let keptSnap = ViewerPhotoDetailProjection.snapshot(
            item: videoItem,
            onLocalDevice: true,
            releasableBytes: 0,
            pageState: systemGalleryState,
            eligibility: keptIneligible,
            localMetadata: phoneMeta,
            timeZone: tz
        )
        XCTAssertEqual(keptSnap.backupStatusText, L.s("ios_viewer_detail_backup_kept_on_phone"))
        XCTAssertEqual(keptSnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_and_phone"))

        // 有效本地文件夹照片：存储位置必须准确显示为「电脑与手机文件夹」，绝不误报为「仅电脑端」，且不显示移除本机按钮
        let folderPhotoItem = makeItem(id: folderHash, bytes: 4_200_000)
        let folderMeta = LocalAssetMetadata(
            storageKind: .authorizedFolder,
            fileName: "DSC_0042.HEIC",
            formatLabel: "HEIC",
            archivedAt: archivedDate
        )
        let resolvedFolderKind = ViewerPresentationProjection.resolveLocalStorageKind(
            pageState: folderPhotoState,
            indexedStorageKind: .authorizedFolder
        )
        XCTAssertEqual(resolvedFolderKind, .authorizedFolder)
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: false,
                eligibility: localEligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: folderPhotoState,
                isOnline: true,
                storageKind: resolvedFolderKind
            ),
            .none,
            "结构解耦：本地文件夹照片即便存在陈旧资格标记也绝不能显示系统相册移除按钮"
        )
        XCTAssertFalse(
            ViewerPresentationProjection.bottomInfoText(
                item: folderPhotoItem,
                onLocalDevice: false,
                releasableBytes: 0,
                storageKind: resolvedFolderKind
            ).contains(L.s("ios_viewer_meta_computer_only_plain")),
            "有效本地文件夹照片底栏绝不能误报仅电脑端"
        )
        let folderSnap = ViewerPhotoDetailProjection.snapshot(
            item: folderPhotoItem,
            onLocalDevice: false,
            releasableBytes: 0,
            pageState: folderPhotoState,
            eligibility: folderIneligible,
            localMetadata: folderMeta,
            timeZone: tz,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(folderSnap.fileName, "DSC_0042.HEIC")
        XCTAssertEqual(folderSnap.formatText, "HEIC")
        XCTAssertEqual(folderSnap.archivedAtText, "2024-12-10 08:30:00")
        XCTAssertEqual(folderSnap.backupStatusText, L.s("ios_viewer_detail_backup_folder_readonly"))
        XCTAssertEqual(folderSnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_and_folder"))

        // 文件夹视频（pageState 保持 .preview1440）：依赖 indexedStorageKind 也不误报仅电脑端
        let folderVideoKind = ViewerPresentationProjection.resolveLocalStorageKind(
            pageState: previewState,
            indexedStorageKind: .authorizedFolder
        )
        XCTAssertEqual(folderVideoKind, .authorizedFolder)

        // 仅电脑端且无真实文件名时：fileName 必须为 nil（绝不能把 contentHash 前缀当作文件名）
        let cachedSnap = ViewerPhotoDetailProjection.snapshot(
            item: videoItem,
            onLocalDevice: false,
            releasableBytes: 0,
            pageState: cachedState,
            eligibility: remoteIneligible,
            localMetadata: .none,
            timeZone: tz
        )
        XCTAssertNil(cachedSnap.fileName, "无真实文件名时绝不能以内容哈希伪造展示文件名")
        XCTAssertEqual(cachedSnap.formatText, "MOV")
        XCTAssertEqual(cachedSnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_cached"))

        let computerOnlyPhoto = TimelineItem(
            id: remoteHash,
            takenAt: Date(timeIntervalSince1970: 1_733_702_400),
            isVideo: false,
            width: 4032,
            height: 3024,
            bytes: 3_500_000,
            isMine: false,
            mediaType: "image/jpeg"
        )
        let remotePhotoPreview = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: 3_500_000,
            isVideo: false
        )
        let computerOnlySnap = ViewerPhotoDetailProjection.snapshot(
            item: computerOnlyPhoto,
            onLocalDevice: false,
            releasableBytes: 0,
            pageState: remotePhotoPreview,
            eligibility: remoteIneligible,
            localMetadata: .none,
            timeZone: tz
        )
        XCTAssertNil(computerOnlySnap.fileName)
        XCTAssertEqual(computerOnlySnap.formatText, "JPEG")
        XCTAssertEqual(computerOnlySnap.archivedAtText, L.s("ios_viewer_detail_archived_at_on_computer"))
        XCTAssertEqual(computerOnlySnap.backupStatusText, L.s("ios_viewer_detail_backup_computer_only"))
        XCTAssertEqual(computerOnlySnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_only"))

        // 真实渲染行检查（兼容 Xcode 26 与 xcode-27：通过 SwiftUI body 渲染树核对全部详情行并挂载窗口验标题）
        let sheet = ViewerPhotoDetailSheet(snapshot: phoneSnap)
        let rendered = Self.extractRenderedSwiftUITexts(in: sheet.body)
        for expected in [
            L.s("ios_viewer_detail_filename"),
            "IMG_2024.MOV",
            L.s("ios_viewer_detail_format"),
            "MOV",
            L.s("ios_viewer_detail_taken_at"),
            "2024-12-09 00:00:00",
            L.s("ios_viewer_detail_archived_at"),
            "2024-12-10 08:30:00",
            L.s("ios_viewer_detail_size"),
            L.s("ios_viewer_detail_dimensions"),
            "1920×1080",
            L.s("ios_viewer_detail_duration"),
            "1:05",
            L.s("ios_viewer_detail_source"),
            L.s("ios_viewer_detail_backup_status"),
            phoneSnap.backupStatusText,
            L.s("ios_viewer_detail_storage"),
            phoneSnap.storageLocationText,
        ] {
            XCTAssertTrue(rendered.contains(expected), "详情页缺失预期渲染文案 \(expected)：\(rendered)")
        }

        let computerOnlyRendered = Self.extractRenderedSwiftUITexts(in: ViewerPhotoDetailSheet(snapshot: computerOnlySnap).body)
        XCTAssertFalse(computerOnlyRendered.contains(String(remoteHash.prefix(12))), "仅电脑端详情页不得把哈希前缀当文件名展示")
        XCTAssertFalse(computerOnlyRendered.contains(L.s("ios_viewer_detail_filename")), "无真实文件名时应省略文件名行")
        XCTAssertFalse(computerOnlyRendered.contains(L.s("ios_viewer_detail_duration")), "静态照片详情页不应展示视频时长行")
        XCTAssertTrue(computerOnlyRendered.contains("JPEG"))
        XCTAssertTrue(computerOnlyRendered.contains(L.s("ios_viewer_detail_archived_at_on_computer")))
        XCTAssertTrue(computerOnlyRendered.contains(L.s("ios_viewer_detail_backup_computer_only")))

        let mounted = try mountInWindow(sheet)
        defer {
            mounted.window.rootViewController = nil
            mounted.window.isHidden = true
        }
        let navLabels = Self.collectRenderedTextAndLabels(in: mounted.host.view)
        XCTAssertTrue(navLabels.contains(L.s("ios_viewer_detail_title")), "详情页导航栏标题缺失：\(navLabels)")
    }

    // MARK: - 8. 按需原图取消重置 & 解码失败为 nil 时保留重试入口

    func test_original_load_tap_while_loading_cancels_and_resets_to_downloadable_state() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("orig.jpg")
        try Data("img".utf8).write(to: fileURL)

        let coord = BlockingOriginalCoordinator(fileURL: fileURL)
        let item = makeItem(id: remoteHash, bytes: 4_200_000)
        let model = ViewerPageAssetModel(item: item, originals: coord, decodeImage: { _, _ in Self.makeSolidTestImage() })
        await model.activate(maxDisplayPixelSize: 2048)
        XCTAssertFalse(model.state.isLoadingOriginal)
        XCTAssertTrue(model.state.showsViewOriginalButton)

        coord.armSuspendingNextViewOriginal()
        var toasts: [String] = []
        let firstTask = ViewerPageAssetModel.handleOriginalButtonTap(
            assetModel: model,
            isOnline: true,
            maxDisplayPixelSize: 2048,
            onShowToast: { toasts.append($0) }
        )
        XCTAssertNotNil(firstTask)
        if let startedStream = coord.viewOriginalStarted {
            for await _ in startedStream { break }
        }
        XCTAssertTrue(model.state.isLoadingOriginal, "加载启动后应处于 loading 态")

        // 加载中再次点击原图按钮（即便此时网络恰好离线也应能取消并重置为可下载态）
        let secondTask = ViewerPageAssetModel.handleOriginalButtonTap(
            assetModel: model,
            isOnline: false,
            maxDisplayPixelSize: 2048,
            onShowToast: { toasts.append($0) }
        )
        XCTAssertNil(secondTask)
        await firstTask?.value

        XCTAssertEqual(coord.cancelledCount, 1, "加载中二次点击必须真正取消在途加载任务")
        XCTAssertFalse(model.state.isLoadingOriginal)
        XCTAssertEqual(model.state.displaySource, .preview1440)
        XCTAssertEqual(model.state.loadPhase, .idle)
        XCTAssertTrue(model.state.showsViewOriginalButton, "取消后必须恢复为可再次点按下载态")
        XCTAssertNil(model.lastError)
        XCTAssertTrue(toasts.isEmpty, "主动取消不应误弹完成或失败提示")

        // 重试点按恢复正常加载
        coord.disarmSuspending()
        let retryTask = ViewerPageAssetModel.handleOriginalButtonTap(
            assetModel: model,
            isOnline: true,
            maxDisplayPixelSize: 2048,
            onShowToast: { toasts.append($0) }
        )
        await retryTask?.value
        XCTAssertTrue(model.state.isShowingOriginal)
        XCTAssertNotNil(model.hdImage)
        XCTAssertEqual(toasts, [L.s("ios_viewer_original_loaded_toast")])
    }

    func test_original_decode_nil_enters_failed_state_keeps_retry_entry_and_retries_cleanly() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-nil-decode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("orig.jpg")
        try Data("corrupt".utf8).write(to: fileURL)

        let coord = BlockingOriginalCoordinator(fileURL: fileURL)
        let decodeLock = NSLock()
        var decodeAttempt = 0
        let item = makeItem(id: remoteHash, bytes: 4_200_000)
        let model = ViewerPageAssetModel(item: item, originals: coord) { _, _ in
            let current = decodeLock.withLock { () -> Int in
                decodeAttempt += 1
                return decodeAttempt
            }
            return current == 1 ? nil : Self.makeSolidTestImage()
        }
        await model.activate(maxDisplayPixelSize: 2048)

        var toasts: [String] = []
        let firstTask = ViewerPageAssetModel.handleOriginalButtonTap(
            assetModel: model,
            isOnline: true,
            maxDisplayPixelSize: 2048,
            onShowToast: { toasts.append($0) }
        )
        await firstTask?.value

        XCTAssertEqual(coord.leaseReleaseCount, 1, "解码返回 nil 时必须释放租约，不能持有无效租约")
        XCTAssertNil(model.hdImage)
        XCTAssertFalse(model.state.isShowingOriginal, "解码返回 nil 时绝不能标记为已显示原图")
        XCTAssertEqual(model.state.displaySource, .preview1440)
        XCTAssertEqual(model.state.loadPhase, .failed(.invalidContent))
        XCTAssertTrue(model.state.showsViewOriginalButton, "解码失败后必须继续保留用户重试下载入口")
        let expectedFailMsg = OriginalAssetFailure.invalidContent.userMessage(forSave: false)
        XCTAssertEqual(model.lastError, expectedFailMsg)
        XCTAssertEqual(toasts, [expectedFailMsg])

        let dock = ViewerBottomInfoBar(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0,
            hasOriginalsCoordinator: true,
            pageState: model.state,
            isOnline: true,
            storageKind: .computerOnly,
            onRequestOriginal: {}
        )
        let retryLabel = L.f("ios_viewer_dock_original_size", ViewerPresentationProjection.formatBytes(4_200_000))
        XCTAssertNotNil(
            Self.extractButtonActions(in: dock.body).first(where: { $0.texts.contains(retryLabel) }),
            "解码失败态底部浮岛仍必须保留可重试点按入口"
        )

        // 第二次重试点按解码成功
        let retryTask = ViewerPageAssetModel.handleOriginalButtonTap(
            assetModel: model,
            isOnline: true,
            maxDisplayPixelSize: 2048,
            onShowToast: { toasts.append($0) }
        )
        await retryTask?.value
        XCTAssertTrue(model.state.isShowingOriginal)
        XCTAssertNotNil(model.hdImage)
        XCTAssertNil(model.lastError)
        XCTAssertEqual(toasts.last, L.s("ios_viewer_original_loaded_toast"))
    }

    // MARK: - 9. 移除完成与用户滑动手势交叠防竞态

    func test_removal_completion_and_swipe_gesture_overlap_never_misjumps_or_out_of_bounds() throws {
        let items = [
            makeItem(id: localHash),
            makeItem(id: remoteHash),
            makeItem(id: folderHash),
        ]
        let ids = items.map(\.id)

        // 1) 删除请求发出后，用户在移除回调前已划走至下一页：陈旧 token 必须被 generation + assetId 拦住，不得错跳
        let alreadyMovedState = ViewerState(index: 1, isOnline: true, browseDirection: 1)
        let staleToken = alreadyMovedState.beginRemovalToken(assetId: ids[1])
        alreadyMovedState.finishUserTransition(completed: true, landedIndex: 2, count: items.count)
        XCTAssertNil(alreadyMovedState.completeRemovalAndAdvance(token: staleToken, itemIds: ids))
        XCTAssertEqual(alreadyMovedState.index, 2)

        // 2) 移除完成恰好落在用户滑动手势进行中（用户随后完成滑向 0 页）：挂起自动翻页须在手势完成后丢弃，停留用户落点 0
        let completedSwipeState = ViewerState(index: 1, isOnline: true, browseDirection: 1)
        let tokenMidCompleted = completedSwipeState.beginRemovalToken(assetId: ids[1])
        completedSwipeState.beginUserTransition()
        XCTAssertNil(completedSwipeState.completeRemovalAndAdvance(token: tokenMidCompleted, itemIds: ids))
        XCTAssertEqual(completedSwipeState.index, 1)
        XCTAssertNotNil(completedSwipeState.pendingAutoAdvance)
        completedSwipeState.finishUserTransition(completed: true, landedIndex: 0, count: items.count)
        XCTAssertEqual(completedSwipeState.index, 0)
        XCTAssertEqual(completedSwipeState.browseDirection, -1)
        XCTAssertNil(completedSwipeState.pendingAutoAdvance)

        // 3) 真实 UIPageViewController + Coordinator：手势中途回弹取消时，串行冲刷挂起自动翻页并保留 chromeVisible
        let overlapState = ViewerState(index: 1, isOnline: true, browseDirection: 1)
        overlapState.chromeVisible = false
        let pager = PageViewer(count: items.count, state: overlapState) { i in
            AnyView(Color.clear.tag(i))
        }
        let coordinator = pager.makeCoordinator()
        let pvc = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        pvc.dataSource = coordinator
        pvc.delegate = coordinator
        coordinator.pager = pvc
        pvc.setViewControllers([coordinator.controller(1)], direction: .forward, animated: false)

        let overlapToken = overlapState.beginRemovalToken(assetId: ids[1])
        let prevVC = try XCTUnwrap(pvc.viewControllers?.first)
        coordinator.pageViewController(pvc, willTransitionTo: [coordinator.controller(0)])
        XCTAssertTrue(overlapState.isUserTransitioning)
        XCTAssertNil(overlapState.completeRemovalAndAdvance(token: overlapToken, itemIds: ids))
        XCTAssertEqual(overlapState.index, 1, "手势进行中不得提前改变页码")

        // 模拟手势未过半回弹取消：页面仍停在 index 1，didFinishAnimating(completed: false) 后自动顺向推进到 2 并同步 UIPageViewController
        coordinator.pageViewController(pvc, didFinishAnimating: true, previousViewControllers: [prevVC], transitionCompleted: false)
        XCTAssertFalse(overlapState.isUserTransitioning)
        XCTAssertEqual(overlapState.index, 2, "手势取消后应由主协调器串行执行被挂起的顺向自动翻页")
        XCTAssertFalse(overlapState.chromeVisible, "串行延迟推进也必须保持原沉浸态")
        XCTAssertEqual((pvc.viewControllers?.first as? IndexedHost)?.pageIndex, 2)
    }

    // MARK: - 10. 中英文切换零汉字泄漏（含 0 字节 L.byteCount 格式与新增详情/文件夹文案）

    func test_video_cover_zero_bytes_under_zh_system_and_en_app_outputs_english_zero_never_cjk() {
        L.apply(.en, defaults: defaults, systemPreferredLanguages: ["zh-Hans-CN"])
        XCTAssertEqual(ViewerPresentationProjection.formatBytes(0), "Zero kB")
        XCTAssertEqual(VideoCover.playLabel(bytes: 0), "Play (Zero kB)")
        XCTAssertEqual(VideoCover.playLabel(bytes: nil), "Play (Zero kB)")
        XCTAssertFalse(VideoCover.playLabel(bytes: 0).contains("零"))
        XCTAssertFalse(Self.containsCJK(VideoCover.playLabel(bytes: 0)))
    }

    func test_cross_language_switch_en_and_zh_zero_cjk_leakage() {
        let keys = [
            "ios_viewer_dock_info",
            "ios_viewer_dock_remove",
            "ios_viewer_dock_original_plain",
            "ios_viewer_original_loaded_toast",
            "ios_viewer_meta_on_phone_plain",
            "ios_viewer_meta_on_folder_plain",
            "ios_viewer_meta_computer_only_plain",
            "ios_viewer_detail_title",
            "ios_viewer_detail_filename",
            "ios_viewer_detail_format",
            "ios_viewer_detail_format_photo",
            "ios_viewer_detail_format_video",
            "ios_viewer_detail_format_live_photo",
            "ios_viewer_detail_taken_at",
            "ios_viewer_detail_archived_at",
            "ios_viewer_detail_archived_at_on_computer",
            "ios_viewer_detail_size",
            "ios_viewer_detail_dimensions",
            "ios_viewer_detail_duration",
            "ios_viewer_detail_source",
            "ios_viewer_detail_backup_status",
            "ios_viewer_detail_backup_removable",
            "ios_viewer_detail_backup_kept_on_phone",
            "ios_viewer_detail_backup_folder_readonly",
            "ios_viewer_detail_backup_computer_only",
            "ios_viewer_detail_storage",
            "ios_viewer_detail_storage_computer_and_phone",
            "ios_viewer_detail_storage_computer_and_folder",
            "ios_viewer_detail_storage_computer_cached",
            "ios_viewer_detail_storage_computer_only",
            "ios_viewer_detail_unknown",
        ]
        let item = makeItem(id: remoteHash, bytes: 4_200_000, isMine: false, srcDevice: "peer-1")
        let previewState = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )

        L.apply(.en, defaults: defaults, systemPreferredLanguages: ["zh-Hans-CN"])
        for key in keys {
            let text = L.s(key)
            XCTAssertNotEqual(text, key, "英文环境缺失 key：\(key)")
            XCTAssertFalse(Self.containsCJK(text), "英文环境文案不得包含汉字：\(key) = \(text)")
        }
        let enSizeDock = L.f("ios_viewer_dock_original_size", ViewerPresentationProjection.formatBytes(4_200_000))
        let enLoadingDock = L.f("ios_viewer_dock_loading_original_pct", 55)
        let enMetaPhone = ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: true, releasableBytes: 4_200_000, storageKind: .systemGallery)
        let enMetaFolder = ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: true, releasableBytes: 0, storageKind: .authorizedFolder)
        let enMetaRemote = ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: false, releasableBytes: 0, storageKind: .computerOnly)
        let enDetail = ViewerPhotoDetailProjection.snapshot(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0,
            pageState: previewState,
            localMetadata: .none
        )
        for text in [
            enSizeDock,
            enLoadingDock,
            enMetaPhone,
            enMetaFolder,
            enMetaRemote,
            enDetail.formatText,
            enDetail.archivedAtText,
            enDetail.fileSizeText,
            enDetail.sourceDeviceText,
            enDetail.backupStatusText,
            enDetail.storageLocationText,
            VideoCover.playLabel(bytes: 0),
        ] {
            XCTAssertFalse(Self.containsCJK(text), "英文投影出现汉字泄漏：\(text)")
        }

        L.apply(.zh, defaults: defaults, systemPreferredLanguages: ["en-US"])
        XCTAssertEqual(L.s("ios_viewer_dock_info"), "详情")
        XCTAssertEqual(L.s("ios_viewer_dock_remove"), "移除本机")
        XCTAssertEqual(L.s("ios_viewer_original_loaded_toast"), "已加载原图")
        XCTAssertTrue(ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: true, releasableBytes: 4_200_000, storageKind: .systemGallery).contains("已备份"))
        XCTAssertTrue(ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: true, releasableBytes: 0, storageKind: .authorizedFolder).contains("手机文件夹"))
        XCTAssertTrue(ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: false, releasableBytes: 0, storageKind: .computerOnly).contains("仅电脑端"))
        XCTAssertEqual(
            ViewerPhotoDetailProjection.snapshot(
                item: item,
                onLocalDevice: false,
                releasableBytes: 0,
                pageState: previewState,
                localMetadata: .none
            ).storageLocationText,
            "仅电脑端"
        )
    }

    // MARK: - 11. LocalFirstOriginals 本机索引元数据提取与文件夹/系统相册分流

    func test_local_first_originals_asset_metadata_distinguishes_folder_gallery_and_archived_time() throws {
        struct MetadataStubReader: LocalOriginalReading {
            let entries: [String: (fileName: String?, formatLabel: String?)]
            func thumb(mediaId _: String, sourceVersion _: String, isVideo _: Bool, maxPx _: Int) async -> UIImage? { nil }
            func copy(mediaId _: String, sourceVersion _: String, isVideo _: Bool, dest _: URL, progress _: @escaping @Sendable (Double) -> Void) async -> Bool { false }
            func originalMetadata(mediaId: String) -> (fileName: String?, formatLabel: String?) {
                entries[mediaId] ?? (nil, nil)
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-meta-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = try SQLiteOrderStore(directory: tmpDir, logger: NoopLogger())
        defer { store.close() }

        let folderRow = try store.insert(
            NewOrder(
                mediaId: "folder:src-1:opaque-1",
                sourceVersion: "v1",
                bucketId: "folder:src-1",
                contentHash: folderHash,
                state: .transferring,
                pairingId: "pair-1"
            )
        )
        _ = try store.transition(folderRow.id, expected: [.transferring], to: .confirmed)

        let galleryRow = try store.insert(
            NewOrder(
                mediaId: "ph-gallery-1",
                sourceVersion: "v1",
                bucketId: "album-1",
                contentHash: localHash,
                state: .transferring,
                pairingId: "pair-1"
            )
        )
        _ = try store.transition(galleryRow.id, expected: [.transferring], to: .confirmed)

        let reader = MetadataStubReader(entries: [
            "folder:src-1:opaque-1": ("TRIP_001.HEIC", "HEIC"),
            "ph-gallery-1": ("IMG_8888.JPG", "JPEG"),
        ])
        let originals = LocalFirstOriginals(
            reader: reader,
            loadIndex: { LocalSourceIndex.read(from: store) },
            orderStore: store
        )

        XCTAssertEqual(originals.localStorageKind(hash: folderHash), .authorizedFolder)
        XCTAssertEqual(originals.localStorageKind(hash: localHash), .systemGallery)
        XCTAssertEqual(originals.localStorageKind(hash: remoteHash), .computerOnly)

        let folderMeta = originals.assetMetadata(hash: folderHash)
        XCTAssertEqual(folderMeta.storageKind, .authorizedFolder)
        XCTAssertEqual(folderMeta.fileName, "TRIP_001.HEIC")
        XCTAssertEqual(folderMeta.formatLabel, "HEIC")
        XCTAssertNotNil(folderMeta.archivedAt)

        let galleryMeta = originals.assetMetadata(hash: localHash)
        XCTAssertEqual(galleryMeta.storageKind, .systemGallery)
        XCTAssertEqual(galleryMeta.fileName, "IMG_8888.JPG")
        XCTAssertEqual(galleryMeta.formatLabel, "JPEG")
        XCTAssertNotNil(galleryMeta.archivedAt)

        XCTAssertEqual(originals.assetMetadata(hash: remoteHash), .none)
    }

    // MARK: - 12. R2 阻断反证：加载中观察保护 / 被打断程序翻页同步 / 仅数据端口定位置

    func test_observer_refresh_same_generation_does_not_overwrite_active_loading() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-obs-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("orig.jpg")
        try XCTUnwrap(Self.makeSolidTestImage().jpegData(compressionQuality: 0.9)).write(to: fileURL)

        let coord = BlockingOriginalCoordinator(fileURL: fileURL)
        let item = makeItem(id: remoteHash, bytes: 4_200_000)
        let model = ViewerPageAssetModel(item: item, originals: coord, decodeImage: { _, _ in Self.makeSolidTestImage() })
        await model.activate(maxDisplayPixelSize: 2048)
        XCTAssertEqual(model.state.loadPhase, .idle)

        coord.armSuspendingNextViewOriginal()
        var toasts: [String] = []
        let loadTask = ViewerPageAssetModel.handleOriginalButtonTap(
            assetModel: model,
            isOnline: true,
            maxDisplayPixelSize: 2048,
            onShowToast: { toasts.append($0) }
        )
        if let startedStream = coord.viewOriginalStarted {
            for await _ in startedStream { break }
        }
        XCTAssertTrue(model.state.isLoadingOriginal)

        // 加载在途触发同代状态观察刷新：绝不能把 .loading 覆写回 .idle
        let prepareCountBefore = coord.preparePageCalls
        coord.emitObservedChange([remoteHash])
        await model.handleObservedChange()
        XCTAssertEqual(coord.preparePageCalls, prepareCountBefore, "主动加载独占期间不应执行被动观察刷新")
        XCTAssertTrue(model.state.isLoadingOriginal, "主动原图加载期间，同代观察刷新绝不能覆写 .loading 状态")

        coord.releaseSuspendedViewOriginal()
        await loadTask?.value
        XCTAssertTrue(model.state.isShowingOriginal)
        XCTAssertNotNil(model.hdImage)
        XCTAssertEqual(toasts, [L.s("ios_viewer_original_loaded_toast")])
    }

    func test_interrupted_programmatic_paging_keeps_token_and_reconciles_displayed_page() throws {
        let state = ViewerState(index: 0, isOnline: true)
        let pager = PageViewer(count: 3, state: state) { idx in
            AnyView(Color.clear.accessibilityIdentifier("pager-item-\(idx)"))
        }
        let coordinator = pager.makeCoordinator()
        let vc = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        vc.dataSource = coordinator
        vc.delegate = coordinator
        vc.setViewControllers([coordinator.controller(0)], direction: .forward, animated: false)

        var setCalls = 0
        var pendingCompletion: ((Bool) -> Void)?
        coordinator.performSetViewControllers = { pageVC, controllers, direction, _, completion in
            setCalls += 1
            // 模拟 UIKit 在动画完成前已把目标页暂时放到 viewControllers，但动画完成回调尚未触发
            pageVC.setViewControllers(controllers, direction: direction, animated: false)
            pendingCompletion = completion
        }

        // 1) 启动程序翻页到 index = 1，模拟动画完成前收到 updateUIViewController 再同步：必须保住 activeProgrammaticToken
        state.index = 1
        coordinator.syncProgrammaticPageIfNeeded(on: vc)
        XCTAssertEqual(setCalls, 1)
        let token1 = try XCTUnwrap(coordinator.activeProgrammaticToken)

        coordinator.syncProgrammaticPageIfNeeded(on: vc)
        XCTAssertEqual(
            coordinator.activeProgrammaticToken,
            token1,
            "UIKit setViewControllers 完成回调触达前绝不能提前清空 activeProgrammaticToken"
        )
        XCTAssertEqual(setCalls, 1)

        // 2) 动画被打断（finished == false），UIKit 停回第 0 页，而目标仍为 1：必须释放令牌并按实际显示页将 state.index 核对回 0
        vc.setViewControllers([coordinator.controller(0)], direction: .reverse, animated: false)
        pendingCompletion?(false)
        XCTAssertNil(coordinator.activeProgrammaticToken)
        XCTAssertEqual(state.index, 0, "动画被打断且目标看似未变时，仍须按当前实际显示页同步恢复 state.index")
        XCTAssertEqual(setCalls, 1)

        // 3) 再次程序翻页到 1，并在动画在途时目标被改为 2，随后动画被打断并停在 0：也必须同步回实际显示页 0
        pendingCompletion = nil
        state.index = 1
        coordinator.syncProgrammaticPageIfNeeded(on: vc)
        XCTAssertEqual(setCalls, 2)
        XCTAssertNotNil(coordinator.activeProgrammaticToken)
        state.index = 2
        vc.setViewControllers([coordinator.controller(0)], direction: .reverse, animated: false)
        pendingCompletion?(false)
        XCTAssertNil(coordinator.activeProgrammaticToken)
        XCTAssertEqual(state.index, 0, "无论目标是否变更，动画未完成都必须按当前实际显示的 VC 同步状态")
    }

    func test_storage_kind_port_driven_and_authorized_folder_preview_hides_remote_original() throws {
        let localEligible = makeEligibility(hash: remoteHash, isEligible: true, bytes: 4_200_000)
        let folderIneligible = makeEligibility(hash: folderHash, isEligible: false, bytes: 0, ineligibleReason: .folderSource)
        let previewState = PageAssetState(
            hash: folderHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )

        // 1) 存储位置只由数据端口决定，绝不用清理资格反推
        XCTAssertEqual(
            ViewerPresentationProjection.resolveLocalStorageKind(
                pageState: previewState,
                indexedStorageKind: .computerOnly
            ),
            .computerOnly
        )
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: false,
                eligibility: localEligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: previewState,
                isOnline: true
            ),
            .loadOriginal(
                label: L.f("ios_viewer_dock_original_size", ViewerPresentationProjection.formatBytes(4_200_000)),
                isLoading: false,
                progressPercent: nil,
                isOfflineDimmed: false
            ),
            "无本机数据端口依据时，仅传 eligibility.isEligible 绝不得反推出「移除本机」"
        )

        // 2) 授权本地目录处于 .preview1440 时，严格禁止显示「下载电脑原图」动作与按钮
        let folderKind = ViewerPresentationProjection.resolveLocalStorageKind(
            pageState: previewState,
            indexedStorageKind: .authorizedFolder
        )
        XCTAssertEqual(folderKind, .authorizedFolder)
        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: true,
                eligibility: folderIneligible,
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: previewState,
                isOnline: true,
                storageKind: folderKind
            ),
            .none,
            "授权本地文件夹照片即便处于 preview1440 也不得显示远端下载原图按钮"
        )
        XCTAssertFalse(
            ViewerPresentationProjection.showsCompactOriginalButton(
                hasOriginalsCoordinator: true,
                pageState: previewState,
                storageKind: .authorizedFolder
            )
        )

        let item = makeItem(id: folderHash, bytes: 4_200_000)
        let dock = ViewerBottomInfoBar(
            item: item,
            onLocalDevice: true,
            releasableBytes: 0,
            hasOriginalsCoordinator: true,
            pageState: previewState,
            isOnline: true,
            hasSafeCleanup: true,
            eligibility: folderIneligible,
            storageKind: .authorizedFolder,
            onRequestOriginal: {}
        )
        var buttonLabels: [Any] = []
        Self.collectButtonLabels(in: dock.body, results: &buttonLabels)
        XCTAssertEqual(buttonLabels.count, 1, "授权文件夹 1440 预览态浮岛必须保持单按钮「详情」")
        let texts = Self.extractRenderedSwiftUITexts(in: dock.body)
        XCTAssertTrue(texts.contains(L.s("ios_viewer_dock_info")))
        XCTAssertFalse(texts.contains(L.s("ios_viewer_dock_original_plain")))
    }

    // MARK: - 13. R3 边界反证：手势打断程序翻页仅由完成回调清令牌 / 同哈希移除相册后保留授权文件夹

    func test_user_gesture_interrupting_programmatic_paging_preserves_token_until_completion_and_reconciles() throws {
        let state = ViewerState(index: 0, isOnline: true)
        let pager = PageViewer(count: 3, state: state) { idx in
            AnyView(Color.clear.accessibilityIdentifier("pager-item-\(idx)"))
        }
        let coordinator = pager.makeCoordinator()
        let vc = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        vc.dataSource = coordinator
        vc.delegate = coordinator
        vc.setViewControllers([coordinator.controller(0)], direction: .forward, animated: false)

        var setCalls = 0
        var pendingCompletion: ((Bool) -> Void)?
        coordinator.performSetViewControllers = { pageVC, controllers, direction, _, completion in
            setCalls += 1
            pageVC.setViewControllers(controllers, direction: direction, animated: false)
            pendingCompletion = completion
        }

        // 场景 A：程序翻页 0 -> 1 动画进行中，用户手指滑动触发 willTransitionTo，随后 UIKit 完成回调以 finished == false 触发
        state.index = 1
        coordinator.syncProgrammaticPageIfNeeded(on: vc)
        XCTAssertEqual(setCalls, 1)
        let token1 = try XCTUnwrap(coordinator.activeProgrammaticToken)

        coordinator.pageViewController(vc, willTransitionTo: [coordinator.controller(2)])
        XCTAssertEqual(
            coordinator.activeProgrammaticToken,
            token1,
            "手势代理 willTransitionTo 绝不能提前清掉 activeProgrammaticToken，必须等完成回调统一核销"
        )
        XCTAssertTrue(state.isUserTransitioning)

        vc.setViewControllers([coordinator.controller(0)], direction: .reverse, animated: false)
        pendingCompletion?(false)
        XCTAssertNil(coordinator.activeProgrammaticToken, "仅由 setViewControllers 完成回调统一核销令牌")
        XCTAssertEqual(state.index, 0, "程序翻页被手势打断回第 0 页时，完成回调必须按实际显示页同步回 0，不能被忽略")

        coordinator.pageViewController(vc, didFinishAnimating: true, previousViewControllers: [coordinator.controller(0)], transitionCompleted: false)
        XCTAssertFalse(state.isUserTransitioning)
        XCTAssertEqual(state.index, 0)
        XCTAssertEqual(setCalls, 1)

        // 场景 B：若 UIKit 先投递取消手势的 didFinishAnimating(completed: false) 再投递 setViewControllers 完成回调(finished: false)，令牌也不能在手势代理提前清空
        pendingCompletion = nil
        state.index = 1
        coordinator.syncProgrammaticPageIfNeeded(on: vc)
        XCTAssertEqual(setCalls, 2)
        let token2 = try XCTUnwrap(coordinator.activeProgrammaticToken)

        coordinator.pageViewController(vc, willTransitionTo: [coordinator.controller(2)])
        vc.setViewControllers([coordinator.controller(0)], direction: .reverse, animated: false)
        coordinator.pageViewController(vc, didFinishAnimating: true, previousViewControllers: [coordinator.controller(0)], transitionCompleted: false)
        XCTAssertEqual(
            coordinator.activeProgrammaticToken,
            token2,
            "手势代理 didFinishAnimating 也不得提前清掉 activeProgrammaticToken，同时不得在完成前重入翻页"
        )
        XCTAssertEqual(setCalls, 2)

        pendingCompletion?(false)
        XCTAssertNil(coordinator.activeProgrammaticToken)
        XCTAssertEqual(state.index, 0)
    }

    func test_removing_gallery_copy_preserves_same_hash_authorized_folder_storage_and_metadata() throws {
        struct StubMetadataReader: LocalOriginalReading {
            let entries: [String: (fileName: String?, formatLabel: String?)]
            func thumb(mediaId _: String, sourceVersion _: String, isVideo _: Bool, maxPx _: Int) async -> UIImage? { nil }
            func copy(mediaId _: String, sourceVersion _: String, isVideo _: Bool, dest _: URL, progress _: @escaping @Sendable (Double) -> Void) async -> Bool { false }
            func originalMetadata(mediaId: String) -> (fileName: String?, formatLabel: String?) {
                entries[mediaId] ?? (nil, nil)
            }
        }

        final class PortBackedTimeline: TimelineSource {
            private let base = FakeTimeline(scenario: .normal)
            private let library: LocalFirstOriginals
            init(library: LocalFirstOriginals) { self.library = library }
            func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage { try await base.page(cursor: cursor, reason: reason) }
            func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { try await base.thumbnail(item, large: large) }
            func cachedOriginal(_ item: TimelineItem) -> URL? { base.cachedOriginal(item) }
            func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL { try await base.original(item, progress: progress) }
            func hasLocalOriginal(hash: String) -> Bool { library.hasIndexedEntry(hash: hash) }
            func localStorageKind(hash: String) -> LocalAssetStorageKind { library.localStorageKind(hash: hash) }
            func localAssetMetadata(hash: String) -> LocalAssetMetadata { library.assetMetadata(hash: hash) }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-r3-shared-hash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = try SQLiteOrderStore(directory: tmpDir, logger: NoopLogger())
        defer { store.close() }
        let savedStore = SavedToGalleryStore(directory: tmpDir)

        // 1) 同哈希同时存在授权文件夹主副本 + 系统相册 SavedToGallery 副本
        let folderMediaId = "folder:src-1:opaque-keep"
        let savedLocalId = "ph-saved-to-remove"
        let folderOrder = try store.insert(
            NewOrder(
                mediaId: folderMediaId,
                sourceVersion: "v1",
                bucketId: "folder:src-1",
                contentHash: folderHash,
                state: .transferring,
                pairingId: "pair-1"
            )
        )
        XCTAssertTrue(try store.transition(folderOrder.id, expected: [.transferring], to: .confirmed))
        try savedStore.remember(hash: folderHash, localIdentifier: savedLocalId, savedAtEpochMs: 1_733_819_400_000)

        // 2) 仅系统相册副本用于对照组
        let galleryOnlyId = "ph-only-to-remove"
        let galleryOrder = try store.insert(
            NewOrder(
                mediaId: galleryOnlyId,
                sourceVersion: "v1",
                bucketId: "album-1",
                contentHash: localHash,
                state: .transferring,
                pairingId: "pair-1"
            )
        )
        XCTAssertTrue(try store.transition(galleryOrder.id, expected: [.transferring], to: .confirmed))

        let reader = StubMetadataReader(entries: [
            folderMediaId: ("FOLDER_KEEP.HEIC", "HEIC"),
            savedLocalId: ("SAVED_GALLERY.JPG", "JPEG"),
            galleryOnlyId: ("ONLY_GALLERY.JPG", "JPEG"),
        ])
        let library = LocalFirstOriginals(
            reader: reader,
            loadIndex: { LocalSourceIndex.read(from: store) },
            orderStore: store,
            savedStore: savedStore
        )
        let timeline = PortBackedTimeline(library: library)
        let committer = LiveSafeCleanupLedgerCommitter(
            orders: store,
            savedToGalleryStore: savedStore,
            localLibrary: library
        )

        let sharedItem = makeItem(id: folderHash, bytes: 4_200_000)
        let existingSharedState = PageAssetState(
            hash: folderHash,
            inSystemGallery: true,
            displaySource: .original(.localLibrary),
            loadPhase: .ready(.localLibrary),
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )
        XCTAssertEqual(
            MediaViewer.resolvedStorageKind(pageState: existingSharedState, timeline: timeline, hash: folderHash),
            .systemGallery
        )

        // 仅移除该哈希在系统相册里的 saved 副本
        let deleteSharedCandidate = SafeCleanupCandidate(
            localIdentifier: savedLocalId,
            orderIds: [],
            source: .savedToGallery,
            primaryHash: folderHash
        )
        try committer.commitDeletedBatch([deleteSharedCandidate])

        // 移除相册副本后，必须重读数据端口：同哈希的授权文件夹存量与元数据必须完整保留，绝不误退为 .computerOnly
        let postSharedState = MediaViewer.postRemovalPageState(
            for: sharedItem,
            existing: existingSharedState,
            originals: nil,
            timeline: timeline
        )
        let postSharedKind = MediaViewer.resolvedStorageKind(
            pageState: postSharedState,
            timeline: timeline,
            hash: folderHash
        )
        let postSharedMeta = MediaViewer.resolvedDetailMetadata(timeline: timeline, hash: folderHash)
        XCTAssertEqual(postSharedKind, .authorizedFolder, "同哈希授权文件夹存量必须保留为 .authorizedFolder，绝不硬覆盖为 .computerOnly")
        XCTAssertEqual(postSharedMeta.storageKind, .authorizedFolder)
        XCTAssertEqual(postSharedMeta.fileName, "FOLDER_KEEP.HEIC")
        XCTAssertEqual(postSharedMeta.formatLabel, "HEIC")
        XCTAssertNotNil(postSharedMeta.archivedAt)

        XCTAssertEqual(
            ViewerPresentationProjection.dockSecondaryAction(
                onLocalDevice: postSharedKind != .computerOnly,
                eligibility: makeEligibility(hash: folderHash, isEligible: false, bytes: 0, ineligibleReason: .folderSource),
                hasSafeCleanup: true,
                hasOriginalsCoordinator: true,
                pageState: postSharedState,
                isOnline: true,
                storageKind: postSharedKind
            ),
            .none
        )
        let postSharedSnap = ViewerPhotoDetailProjection.snapshot(
            item: sharedItem,
            onLocalDevice: postSharedKind != .computerOnly,
            releasableBytes: 0,
            pageState: postSharedState,
            localMetadata: postSharedMeta
        )
        XCTAssertEqual(postSharedSnap.fileName, "FOLDER_KEEP.HEIC")
        XCTAssertEqual(postSharedSnap.formatText, "HEIC")
        XCTAssertEqual(postSharedSnap.backupStatusText, L.s("ios_viewer_detail_backup_folder_readonly"))
        XCTAssertEqual(postSharedSnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_and_folder"))

        // 对照：确实只有系统相册副本的哈希在移除后正常退回 .computerOnly 与 .none
        let galleryOnlyItem = makeItem(id: localHash, bytes: 4_200_000)
        try committer.commitDeletedBatch([
            SafeCleanupCandidate(
                localIdentifier: galleryOnlyId,
                orderIds: [galleryOrder.id],
                source: .backedUpOrder,
                primaryHash: localHash
            )
        ])
        let postOnlyState = MediaViewer.postRemovalPageState(
            for: galleryOnlyItem,
            existing: PageAssetState(
                hash: localHash,
                inSystemGallery: true,
                displaySource: .original(.localLibrary),
                loadPhase: .ready(.localLibrary),
                localFileURL: nil,
                declaredBytes: 4_200_000,
                isVideo: false
            ),
            originals: nil,
            timeline: timeline
        )
        XCTAssertEqual(
            MediaViewer.resolvedStorageKind(pageState: postOnlyState, timeline: timeline, hash: localHash),
            .computerOnly
        )
        XCTAssertEqual(MediaViewer.resolvedDetailMetadata(timeline: timeline, hash: localHash), .none)
    }
}
