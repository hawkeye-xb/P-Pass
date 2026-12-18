import PPassCore
import SwiftUI
import UIKit
import XCTest
@testable import PPass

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

    private func makeEligibility(hash: String, isEligible: Bool, bytes: Int64 = 4_200_000) -> SafeCleanupAssetEligibility {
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
            ineligibleReason: isEligible ? nil : .folderSource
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
        XCTAssertGreaterThanOrEqual(infoFrame.width, 44, "详情按钮触控宽度必须 ≥ 44pt：\(infoFrame)")
        XCTAssertGreaterThanOrEqual(infoFrame.height, 44, "详情按钮触控高度必须 ≥ 44pt：\(infoFrame)")
        XCTAssertGreaterThanOrEqual(removeFrame.width, 44, "移除按钮触控宽度必须 ≥ 44pt：\(removeFrame)")
        XCTAssertGreaterThanOrEqual(removeFrame.height, 44, "移除按钮触控高度必须 ≥ 44pt：\(removeFrame)")

        let renderedDockTexts = Self.collectRenderedTextAndLabels(in: mounted.host.view)
        XCTAssertTrue(renderedDockTexts.contains(L.s("ios_viewer_dock_info")))
        XCTAssertTrue(renderedDockTexts.contains(L.s("ios_viewer_dock_remove")))
        XCTAssertTrue(
            renderedDockTexts.contains(
                ViewerPresentationProjection.bottomInfoText(
                    item: item,
                    onLocalDevice: true,
                    releasableBytes: 4_200_000
                )
            )
        )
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
        let viewer = MediaViewer(
            session: ViewerSession(items: [item], start: 0),
            timeline: FakeTimeline(scenario: .normal),
            media: FakeMediaLibrary(scenario: .normal),
            safeCleanup: NoopSafeCleanupService(),
            cleanupProjection: projection,
            isOnline: false
        )
        let mounted = try mountInWindow(viewer)
        defer {
            mounted.host.willMove(toParent: nil)
            mounted.window.rootViewController = nil
            mounted.window.isHidden = true
        }

        let removeObj = try XCTUnwrap(
            findAccessibilityObject(identifier: "viewerDockRemoveButton", in: mounted.host.view),
            "离线态本机可移除照片必须在浮岛挂载移除按钮"
        )
        XCTAssertTrue(removeObj.accessibilityActivate(), "点击浮岛移除按钮应激活触发")

        let expectedOfflineToast = L.s("viewer_original_computer_offline")
        let deadline = Date().addingTimeInterval(2.0)
        var foundToast = false
        while Date() < deadline {
            mounted.host.view.setNeedsLayout()
            mounted.host.view.layoutIfNeeded()
            if Self.collectRenderedTextAndLabels(in: mounted.host.view).contains(expectedOfflineToast) {
                foundToast = true
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(foundToast, "离线点击浮岛移除按钮必须弹出「\(expectedOfflineToast)」轻提示")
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

    // MARK: - 7. 照片详情 Sheet 投影与真实渲染文本

    func test_photo_detail_sheet_projection_and_rendered_rows() throws {
        let tz = TimeZone(secondsFromGMT: 0)!
        let videoItem = makeItem(
            id: remoteHash,
            takenAt: Date(timeIntervalSince1970: 1_733_702_400),
            isVideo: true,
            width: 1920,
            height: 1080,
            bytes: 24_000_000,
            isMine: false,
            durationMs: 65_000,
            srcDevice: "peer-1",
            sourceCount: 2
        )

        let folderState = PageAssetState(
            hash: folderHash,
            inSystemGallery: false,
            displaySource: .original(.localFolder),
            loadPhase: .ready(.localFolder),
            localFileURL: URL(fileURLWithPath: "/tmp/holiday.mov"),
            declaredBytes: 24_000_000,
            isVideo: true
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

        let phoneSnap = ViewerPhotoDetailProjection.snapshot(
            item: videoItem,
            onLocalDevice: true,
            releasableBytes: 24_000_000,
            pageState: previewState,
            localFilename: "IMG_2024.MOV",
            timeZone: tz,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(phoneSnap.fileName, "IMG_2024.MOV")
        XCTAssertEqual(phoneSnap.takenAtText, "2024-12-09 00:00:00")
        XCTAssertEqual(phoneSnap.dimensionsText, "1920×1080")
        XCTAssertEqual(phoneSnap.durationText, "1:05")
        XCTAssertEqual(phoneSnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_and_phone"))

        let folderSnap = ViewerPhotoDetailProjection.snapshot(
            item: videoItem,
            onLocalDevice: true,
            releasableBytes: 0,
            pageState: folderState,
            localFilename: nil,
            timeZone: tz
        )
        XCTAssertEqual(folderSnap.fileName, "\(String(remoteHash.prefix(12))).mov")
        XCTAssertEqual(folderSnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_and_folder"))

        let cachedSnap = ViewerPhotoDetailProjection.snapshot(
            item: videoItem,
            onLocalDevice: false,
            releasableBytes: 0,
            pageState: cachedState,
            localFilename: nil,
            timeZone: tz
        )
        XCTAssertEqual(cachedSnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_cached"))

        let computerOnlySnap = ViewerPhotoDetailProjection.snapshot(
            item: videoItem,
            onLocalDevice: false,
            releasableBytes: 0,
            pageState: previewState,
            localFilename: nil,
            timeZone: tz
        )
        XCTAssertEqual(computerOnlySnap.fileName, String(remoteHash.prefix(12)))
        XCTAssertEqual(computerOnlySnap.storageLocationText, L.s("ios_viewer_detail_storage_computer_only"))

        let mounted = try mountInWindow(ViewerPhotoDetailSheet(snapshot: phoneSnap))
        defer {
            mounted.window.rootViewController = nil
            mounted.window.isHidden = true
        }
        let rendered = Self.collectRenderedTextAndLabels(in: mounted.host.view)
        XCTAssertTrue(rendered.contains(L.s("ios_viewer_detail_title")), "详情页标题缺失：\(rendered)")
        XCTAssertTrue(rendered.contains("IMG_2024.MOV"), "详情页文件名缺失：\(rendered)")
        XCTAssertTrue(rendered.contains("2024-12-09 00:00:00"), "详情页完整拍摄时间缺失：\(rendered)")
        XCTAssertTrue(rendered.contains("1920×1080"), "详情页分辨率缺失：\(rendered)")
        XCTAssertTrue(rendered.contains("1:05"), "详情页视频时长缺失：\(rendered)")
        XCTAssertTrue(rendered.contains(phoneSnap.storageLocationText), "详情页存储位置缺失：\(rendered)")
    }

    // MARK: - 8. 中英文切换零汉字泄漏

    func test_cross_language_switch_en_and_zh_zero_cjk_leakage() {
        let keys = [
            "ios_viewer_dock_info",
            "ios_viewer_dock_remove",
            "ios_viewer_dock_original_plain",
            "ios_viewer_original_loaded_toast",
            "ios_viewer_meta_on_phone_plain",
            "ios_viewer_meta_computer_only_plain",
            "ios_viewer_detail_title",
            "ios_viewer_detail_filename",
            "ios_viewer_detail_taken_at",
            "ios_viewer_detail_size",
            "ios_viewer_detail_dimensions",
            "ios_viewer_detail_duration",
            "ios_viewer_detail_source",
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

        L.apply(.en, defaults: defaults)
        for key in keys {
            let text = L.s(key)
            XCTAssertNotEqual(text, key, "英文环境缺失 key：\(key)")
            XCTAssertFalse(Self.containsCJK(text), "英文环境文案不得包含汉字：\(key) = \(text)")
        }
        let enSizeDock = L.f("ios_viewer_dock_original_size", ViewerPresentationProjection.formatBytes(4_200_000))
        let enLoadingDock = L.f("ios_viewer_dock_loading_original_pct", 55)
        let enMetaPhone = ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: true, releasableBytes: 4_200_000)
        let enMetaRemote = ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: false, releasableBytes: 0)
        let enDetail = ViewerPhotoDetailProjection.snapshot(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0,
            pageState: previewState,
            localFilename: nil
        )
        for text in [
            enSizeDock,
            enLoadingDock,
            enMetaPhone,
            enMetaRemote,
            enDetail.fileSizeText,
            enDetail.sourceDeviceText,
            enDetail.storageLocationText,
        ] {
            XCTAssertFalse(Self.containsCJK(text), "英文投影出现汉字泄漏：\(text)")
        }

        L.apply(.zh, defaults: defaults)
        XCTAssertEqual(L.s("ios_viewer_dock_info"), "详情")
        XCTAssertEqual(L.s("ios_viewer_dock_remove"), "移除本机")
        XCTAssertEqual(L.s("ios_viewer_original_loaded_toast"), "已加载原图")
        XCTAssertTrue(ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: true, releasableBytes: 4_200_000).contains("已备份"))
        XCTAssertTrue(ViewerPresentationProjection.bottomInfoText(item: item, onLocalDevice: false, releasableBytes: 0).contains("仅电脑端"))
        XCTAssertEqual(
            ViewerPhotoDetailProjection.snapshot(
                item: item,
                onLocalDevice: false,
                releasableBytes: 0,
                pageState: previewState,
                localFilename: nil
            ).storageLocationText,
            "仅电脑端"
        )
    }
}
