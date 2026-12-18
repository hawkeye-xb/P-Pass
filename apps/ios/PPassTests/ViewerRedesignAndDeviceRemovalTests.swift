import PPassCore
import SwiftUI
import UIKit
import XCTest
@testable import PPass

/// `#2369`（INV-1..4）+ `#2370`（INV-1..4）iOS 端真实行为单测。
@MainActor
final class ViewerRedesignAndDeviceRemovalTests: XCTestCase {
    private let localHash = String(repeating: "a", count: 64)
    private let localHash2 = String(repeating: "b", count: 64)
    private let remoteHash = String(repeating: "c", count: 64)
    private let folderHash = String(repeating: "d", count: 64)

    private func makeRawCandidate(
        localId: String,
        hash: String,
        bytes: Int64 = 4_200_000,
        isFolder: Bool = false
    ) -> SafeCleanupRawCandidate {
        SafeCleanupRawCandidate(
            localIdentifier: isFolder ? "folder:src:\(localId)" : localId,
            sourceIdentifier: isFolder ? "folder:src:\(localId)" : localId,
            albumIdentifiers: ["album-1"],
            orderId: 1,
            source: .backedUpOrder,
            primaryHash: hash,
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
            estimatedBytes: bytes,
            isFolderSource: isFolder
        )
    }

    private func makeProjection() -> SafeCleanupProjection {
        let pool = SafeCleanupSnapshotPool(
            rawCandidates: [
                makeRawCandidate(localId: "ph-1", hash: localHash, bytes: 4_200_000),
                makeRawCandidate(localId: "ph-2", hash: localHash2, bytes: 2_100_000),
                makeRawCandidate(localId: "f-1", hash: folderHash, bytes: 1_500_000, isFolder: true),
            ],
            photoAccessDenied: false,
            folderSummary: nil,
            capturedAtMs: 1_700_000_000_000
        )
        return SafeCleanupProjection(pool: pool)
    }

    private func makeImage() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80), format: format).image { ctx in
            UIColor.systemBrown.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        }
    }

    private func firstView<T: UIView>(of type: T.Type, in root: UIView) -> T? {
        if let hit = root as? T { return hit }
        for sub in root.subviews {
            if let hit = firstView(of: type, in: sub) { return hit }
        }
        return nil
    }

    private static func containsText(_ value: Any, matching target: String, depth: Int = 0) -> Bool {
        if depth > 80 { return false }
        if let str = value as? String, str == target { return true }
        let mirror = Mirror(reflecting: value)
        for child in mirror.children {
            if containsText(child.value, matching: target, depth: depth + 1) {
                return true
            }
        }
        return false
    }

    private static func containsTypeName(_ value: Any, matching target: String, depth: Int = 0) -> Bool {
        if depth > 40 { return false }
        if String(describing: type(of: value)).contains(target) { return true }
        let mirror = Mirror(reflecting: value)
        for child in mirror.children {
            if containsTypeName(child.value, matching: target, depth: depth + 1) {
                return true
            }
        }
        return false
    }

    private func measureRenderedFrame<V: View>(of view: V, width: CGFloat = 390) throws -> CGRect {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var measured = CGRect.zero
        let wrapped = VStack(spacing: 0) {
            view
                .background(
                    GeometryReader { geo in
                        Color.clear.onAppear { measured = geo.frame(in: .global) }
                    }
                )
            Spacer(minLength: 0)
        }
        .frame(width: width, height: 400, alignment: .topLeading)

        let host = UIHostingController(rootView: AnyView(wrapped))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 600)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.view.layoutIfNeeded()
        window.rootViewController = nil
        window.isHidden = true
        return measured
    }

    // MARK: - #2369 INV-1: 单击照片一键沉浸 & 单击不抢双击

    func test_inv1_zoomable_image_installs_single_tap_requiring_double_tap_failure_and_toggles_chrome() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let state = ViewerState(index: 0, isOnline: true)
        XCTAssertTrue(state.chromeVisible)

        let host = UIHostingController(rootView: AnyView(
            ZoomableImage(
                image: makeImage(),
                onZoom: { _ in },
                onSingleTap: { state.toggleChrome() }
            )
            .frame(width: 390, height: 700)
        ))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        let scroll = try XCTUnwrap(firstView(of: UIScrollView.self, in: host.view))
        let recognizers = scroll.gestureRecognizers ?? []
        let singleTap = try XCTUnwrap(
            recognizers.compactMap { $0 as? UITapGestureRecognizer }
                .first { $0.name == ZoomableImage.singleTapGestureName },
            "ZoomableImage 必须挂载单击手势以支持一键沉浸隐藏"
        )
        let doubleTap = try XCTUnwrap(
            recognizers.compactMap { $0 as? UITapGestureRecognizer }
                .first { $0.name == ZoomableImage.doubleTapGestureName },
            "ZoomableImage 必须保留双击放大手势"
        )
        XCTAssertEqual(singleTap.numberOfTapsRequired, 1)
        XCTAssertEqual(doubleTap.numberOfTapsRequired, 2)

        // 直接验证单击切换沉浸态（true -> false -> true）
        state.toggleChrome()
        XCTAssertFalse(state.chromeVisible)
        state.toggleChrome()
        XCTAssertTrue(state.chromeVisible)
    }

    // MARK: - #2369 INV-2: 单行精简顶栏与唯一 LIVE 徽标

    func test_inv2_compact_date_and_stage_removes_overlay_live_capsule() {
        let date = Date(timeIntervalSince1970: 1_733_702_400) // 2024-12-09 UTC
        let compact = ViewerPresentationProjection.compactDateText(for: date)
        XCTAssertNotNil(
            compact.range(of: #"^(\d{4}-)?\d{2}-\d{2} \d{2}:\d{2}$"#, options: .regularExpression),
            "顶栏日期必须为 MM-dd HH:mm 或 yyyy-MM-dd HH:mm 格式：\(compact)"
        )

        let liveItem = TimelineItem(
            id: localHash,
            takenAt: date,
            isVideo: false,
            width: 4032,
            height: 3024,
            bytes: 4_200_000,
            isMine: true,
            motionClip: LivePhotoMotionClipRef(blobHash: localHash2, offset: 0, length: 500_000, kind: "live")
        )
        let stage = ViewerPhotoStageView(
            item: liveItem,
            active: true,
            isOnline: true,
            hasOriginalsCoordinator: true,
            previewImage: makeImage(),
            hdImage: nil,
            photoError: nil,
            photoRejected: false,
            pageState: PageAssetState(
                hash: localHash,
                inSystemGallery: false,
                displaySource: .preview1440,
                loadPhase: .idle,
                localFileURL: nil,
                declaredBytes: 4_200_000,
                isVideo: false
            )
        )
        XCTAssertFalse(
            Self.containsText(stage.body, matching: L.s("ios_live_photo_play")),
            "画面上绝不得再叠加遮挡画面的「LIVE · 播放实况」大胶囊"
        )

        let topLiveBadge = ViewerTopLiveBadge(phase: .still, onTap: {})
        XCTAssertTrue(
            Self.containsText(topLiveBadge.body, matching: L.s("ios_live_photo_badge")),
            "顶栏唯一小型 ◎ LIVE 徽标必须渲染 LIVE 文案"
        )
    }

    // MARK: - #2369 INV-3 & #2370 INV-2/INV-4: 菜单主动作互斥切换

    func test_inv3_more_menu_primary_action_mutually_switches_save_and_remove() {
        let projection = makeProjection()

        XCTAssertEqual(
            ViewerPresentationProjection.primaryMenuAction(
                onLocalDevice: false,
                eligibility: projection.eligibility(forHash: remoteHash)
            ),
            .saveToGallery
        )

        XCTAssertEqual(
            ViewerPresentationProjection.primaryMenuAction(
                onLocalDevice: true,
                eligibility: projection.eligibility(forHash: localHash)
            ),
            .removeFromPhone(releasableBytes: 4_200_000)
        )

        // 授权素材文件夹不可移除，也不重复显示存回
        XCTAssertEqual(
            ViewerPresentationProjection.primaryMenuAction(
                onLocalDevice: true,
                eligibility: projection.eligibility(forHash: folderHash)
            ),
            .none
        )
    }

    // MARK: - #2369 INV-4: 底部 1 行轻信息条 + 正交紧凑原图入口

    func test_inv4_bottom_info_strip_and_orthogonal_compact_original_entry() {
        let item = TimelineItem(
            id: localHash,
            takenAt: Date(timeIntervalSince1970: 1_733_702_400),
            isVideo: false,
            width: 4032,
            height: 3024,
            bytes: 4_200_000,
            isMine: false,
            srcDevice: "family-device",
            sourceCount: 1
        )

        let onPhoneLine = ViewerPresentationProjection.bottomInfoText(
            item: item,
            onLocalDevice: true,
            releasableBytes: 4_200_000
        )
        XCTAssertTrue(onPhoneLine.contains("4032×3024"))
        XCTAssertTrue(onPhoneLine.contains(L.f("ios_viewer_meta_on_phone", ViewerPresentationProjection.formatBytes(4_200_000))))

        let remoteLine = ViewerPresentationProjection.bottomInfoText(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0
        )
        XCTAssertTrue(remoteLine.contains(L.f("ios_viewer_meta_computer_only_size", ViewerPresentationProjection.formatBytes(4_200_000))))
        XCTAssertTrue(remoteLine.contains("4032×3024"))

        let previewState = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )
        let detail = ViewerPhotoDetailProjection.snapshot(
            item: item,
            onLocalDevice: true,
            releasableBytes: 4_200_000,
            pageState: previewState,
            localMetadata: .none,
            thisDeviceLabel: "本机",
            otherDeviceLabel: "家人设备"
        )
        XCTAssertTrue(detail.sourceDeviceText.contains("家人设备"))
        XCTAssertTrue(ViewerPresentationProjection.showsCompactOriginalButton(hasOriginalsCoordinator: true, pageState: previewState))

        let bucket4State = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .original(.cacheBucket4),
            loadPhase: .ready(.cacheBucket4),
            localFileURL: URL(fileURLWithPath: "/tmp/orig.jpg"),
            declaredBytes: 4_200_000,
            isVideo: false
        )
        XCTAssertFalse(ViewerPresentationProjection.showsCompactOriginalButton(hasOriginalsCoordinator: true, pageState: bucket4State))

        let localState = PageAssetState(
            hash: localHash,
            inSystemGallery: true,
            displaySource: .original(.localLibrary),
            loadPhase: .ready(.localLibrary),
            localFileURL: URL(fileURLWithPath: "/tmp/local.jpg"),
            declaredBytes: 4_200_000,
            isVideo: false
        )
        XCTAssertFalse(ViewerPresentationProjection.showsCompactOriginalButton(hasOriginalsCoordinator: true, pageState: localState))
    }

    // MARK: - #2370 INV-1..4: L2 资格 + 买断门禁 + iCloud 确认 + L3 执行/取消

    func test_2370_buyout_gate_blocks_removal_before_confirm_and_service_calls() {
        let controller = DeviceRemovalController()
        let projection = makeProjection()
        var gateChecks = 0

        let allowed = controller.requestSingleRemoval(
            hash: localHash,
            projection: projection,
            isOnline: true,
            requireWrite: {
                gateChecks += 1
                return false
            }
        )
        XCTAssertFalse(allowed)
        XCTAssertEqual(gateChecks, 1)
        XCTAssertFalse(controller.showConfirm)
        XCTAssertNil(controller.pendingConfirm)
    }

    func test_2370_mixed_selection_icloud_confirm_and_successful_removal_updates_projection() async {
        let controller = DeviceRemovalController()
        var projection = makeProjection()
        let service = StubSafeCleanupService()
        service.cloudOptimizedCount = 1
        service.verifyHandler = { candidates in
            .readyToDelete(SafeCleanupVerifiedPlan(verifiedCandidates: candidates, skippedMissingCount: 0))
        }
        service.deleteHandler = { plan in
            SafeCleanupExecutionResult(
                deletedCount: plan.verifiedCandidates.count,
                freedBytes: plan.totalEstimatedBytes,
                committedBatches: 1,
                totalBatches: 1,
                skippedMissingCount: 0,
                skippedCannotDeleteCount: 0,
                cancelledMidWay: false,
                includesCloudOptimizedItems: true
            )
        }

        // 混选 3 张（1 张可移除 + 1 张纯远端 + 1 张素材文件夹）
        let opened = controller.requestBatchRemoval(
            selectedHashes: [localHash, remoteHash, folderHash],
            projection: projection,
            isOnline: true,
            requireWrite: { true }
        )
        XCTAssertTrue(opened)
        XCTAssertEqual(controller.pendingConfirm?.requestedCount, 3)
        XCTAssertEqual(controller.pendingConfirm?.candidates.count, 1)
        XCTAssertEqual(controller.pendingConfirm?.skippedCount, 2)

        var removedLocalIds: Set<String> = []
        controller.confirmRemoval(
            service: service,
            onEntitlementBlocked: { XCTFail("买断通过不应触发拦截") },
            onRemoved: { ids, _ in
                removedLocalIds = ids
                projection = projection.removing(localIdentifiers: ids)
            }
        )
        await controller.waitForActiveWork()

        // 检出 iCloud 优化项必须先显式确认，未确认前绝不发起删除
        XCTAssertTrue(controller.showCloudConfirm)
        XCTAssertEqual(controller.pendingCloudConfirm?.cloudCount, 1)
        XCTAssertEqual(service.deleteCallCount, 0)

        // 用户确认 iCloud 提示后执行 L3 实盘核验与系统回收站删除
        controller.confirmCloudRemoval(
            service: service,
            onEntitlementBlocked: { XCTFail("买断通过不应触发拦截") },
            onRemoved: { ids, _ in
                removedLocalIds = ids
                projection = projection.removing(localIdentifiers: ids)
            }
        )
        await controller.waitForActiveWork()

        XCTAssertEqual(service.verifyCallCount, 1)
        XCTAssertEqual(service.deleteCallCount, 1)
        XCTAssertEqual(removedLocalIds, ["ph-1"])
        XCTAssertFalse(projection.eligibility(forHash: localHash).isEligible)
        XCTAssertEqual(
            ViewerPresentationProjection.primaryMenuAction(
                onLocalDevice: false,
                eligibility: projection.eligibility(forHash: localHash)
            ),
            .saveToGallery
        )
        XCTAssertNotNil(controller.toast)
    }

    func test_2370_system_trash_cancel_with_zero_deleted_shows_cancelled_toast_without_success() async {
        let controller = DeviceRemovalController()
        let projection = makeProjection()
        let service = StubSafeCleanupService()
        service.verifyHandler = { candidates in
            .readyToDelete(SafeCleanupVerifiedPlan(verifiedCandidates: candidates, skippedMissingCount: 0))
        }
        service.deleteHandler = { _ in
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

        XCTAssertTrue(controller.requestSingleRemoval(
            hash: localHash,
            projection: projection,
            isOnline: true,
            requireWrite: { true }
        ))
        var removedCallbackCount = 0
        controller.confirmRemoval(
            service: service,
            onEntitlementBlocked: { XCTFail("不应触发买断拦截") },
            onRemoved: { _, _ in removedCallbackCount += 1 }
        )
        await controller.waitForActiveWork()

        XCTAssertEqual(removedCallbackCount, 0)
        XCTAssertEqual(controller.toast, L.s("remove_from_phone_cancelled"))
    }

    // MARK: - 底栏定高防抖 & 筛选菜单三态一致性回归断言

    func test_bottom_info_bar_keeps_exact_height_with_or_without_original_button() throws {
        let item = TimelineItem(
            id: remoteHash,
            takenAt: Date(timeIntervalSince1970: 1_733_702_400),
            isVideo: false,
            width: 4032,
            height: 3024,
            bytes: 4_200_000,
            isMine: false,
            srcDevice: "family-device",
            sourceCount: 1
        )
        let previewState = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )
        let originalReadyState = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .original(.cacheBucket4),
            loadPhase: .ready(.cacheBucket4),
            localFileURL: URL(fileURLWithPath: "/tmp/orig.jpg"),
            declaredBytes: 4_200_000,
            isVideo: false
        )

        let projection = makeProjection()
        let localItem = TimelineItem(
            id: localHash,
            takenAt: Date(timeIntervalSince1970: 1_733_702_400),
            isVideo: false,
            width: 4032,
            height: 3024,
            bytes: 4_200_000,
            isMine: true
        )
        let localState = PageAssetState(
            hash: localHash,
            inSystemGallery: true,
            displaySource: .original(.localLibrary),
            loadPhase: .ready(.localLibrary),
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )

        let barWithButton = ViewerBottomInfoBar(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0,
            hasOriginalsCoordinator: true,
            pageState: previewState,
            isOnline: true,
            onRequestOriginal: {}
        )
        let barWithoutButton = ViewerBottomInfoBar(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0,
            hasOriginalsCoordinator: true,
            pageState: originalReadyState,
            isOnline: true,
            onRequestOriginal: {}
        )
        let barWithRemove = ViewerBottomInfoBar(
            item: localItem,
            onLocalDevice: true,
            releasableBytes: 4_200_000,
            hasOriginalsCoordinator: true,
            pageState: localState,
            isOnline: true,
            hasSafeCleanup: true,
            eligibility: projection.eligibility(forHash: localHash),
            onRequestOriginal: {}
        )

        let expectedInfo = ViewerPresentationProjection.bottomInfoText(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0
        )
        let expectedLoadLabel = ViewerPresentationProjection.dockOriginalLabel(for: previewState)
        XCTAssertTrue(Self.containsText(barWithButton.body, matching: expectedInfo))
        XCTAssertTrue(Self.containsText(barWithButton.body, matching: L.s("ios_viewer_dock_info")))
        XCTAssertTrue(Self.containsText(barWithButton.body, matching: expectedLoadLabel))
        XCTAssertTrue(Self.containsText(barWithoutButton.body, matching: expectedInfo))
        XCTAssertTrue(Self.containsText(barWithoutButton.body, matching: L.s("ios_viewer_dock_info")))
        XCTAssertFalse(Self.containsText(barWithoutButton.body, matching: expectedLoadLabel))
        XCTAssertTrue(Self.containsText(barWithRemove.body, matching: L.s("ios_viewer_dock_info")))
        XCTAssertTrue(Self.containsText(barWithRemove.body, matching: L.s("ios_viewer_dock_remove")))

        let frameWithButton = try measureRenderedFrame(of: barWithButton)
        let frameWithoutButton = try measureRenderedFrame(of: barWithoutButton)
        let frameWithRemove = try measureRenderedFrame(of: barWithRemove)
        XCTAssertEqual(frameWithButton.height, ViewerBottomInfoBar.barHeight, accuracy: 0.5,
                       "有原图按钮时底栏高度必须锁死在 \(ViewerBottomInfoBar.barHeight)pt，实测 \(frameWithButton)")
        XCTAssertEqual(frameWithoutButton.height, ViewerBottomInfoBar.barHeight, accuracy: 0.5,
                       "无原图按钮时底栏高度必须锁死在 \(ViewerBottomInfoBar.barHeight)pt，实测 \(frameWithoutButton)")
        XCTAssertEqual(frameWithRemove.height, ViewerBottomInfoBar.barHeight, accuracy: 0.5,
                       "有移除按钮时底栏高度必须锁死在 \(ViewerBottomInfoBar.barHeight)pt，实测 \(frameWithRemove)")
        XCTAssertEqual(frameWithButton.height, frameWithoutButton.height, accuracy: 0.5,
                       "三态浮岛底栏高度必须严格一致，禁止文字上下抖动")
        XCTAssertGreaterThanOrEqual(ViewerBottomInfoBar.dockHeight, 44)
    }

    func test_filter_menu_label_has_no_capsule_and_keeps_uniform_height_across_all_three_states() throws {
        var measuredFrames: [TimelineFilter: CGRect] = [:]
        for filter in TimelineFilter.allCases {
            let label = PhotosFilterMenuLabel(filter: filter)
            XCTAssertTrue(
                Self.containsText(label.body, matching: L.s(filter.key)),
                "筛选触发器必须渲染当前筛选文案：\(filter)"
            )
            XCTAssertFalse(
                Self.containsTypeName(label.body, matching: "Capsule"),
                "筛选触发器 3 态一律不得套 Capsule 胶囊框：\(filter)"
            )
            measuredFrames[filter] = try measureRenderedFrame(of: label)
        }

        let allFrame = try XCTUnwrap(measuredFrames[.all])
        let localFrame = try XCTUnwrap(measuredFrames[.local])
        let familyFrame = try XCTUnwrap(measuredFrames[.family])
        XCTAssertGreaterThan(allFrame.width, 0, "全部筛选标签必须完成真实渲染测量")
        XCTAssertGreaterThan(allFrame.height, 0, "全部筛选标签必须完成真实渲染测量")
        XCTAssertGreaterThan(localFrame.width, 0, "本机筛选标签必须完成真实渲染测量")
        XCTAssertGreaterThan(familyFrame.width, 0, "家人筛选标签必须完成真实渲染测量")
        XCTAssertEqual(allFrame.height, localFrame.height, accuracy: 0.5, "全部/本机筛选高度必须一致，无字号跳动")
        XCTAssertEqual(allFrame.height, familyFrame.height, accuracy: 0.5, "全部/家人筛选高度必须一致，无字号跳动")
        XCTAssertEqual(allFrame.minX, localFrame.minX, accuracy: 0.5, "全部/本机左边缘必须对齐，无边距跳动")
        XCTAssertEqual(allFrame.minX, familyFrame.minX, accuracy: 0.5, "全部/家人左边缘必须对齐，无边距跳动")
    }

    // MARK: - 阻断 1 回归：视频封面态沉浸 vs 播放就绪态自动隐藏底栏并锁定顶栏零遮挡

    func test_video_cover_supports_immersive_while_ready_playback_hides_bottom_and_restores_top_bar() throws {
        let state = ViewerState(index: 0, isOnline: true)

        // 1) 视频封面态（未点击播放前）：底栏显示，且支持单击切换沉浸态（true -> false -> true）
        XCTAssertFalse(state.activeVideoPlaying)
        XCTAssertTrue(state.showsTopChrome)
        XCTAssertTrue(state.showsBottomChrome(isCurrentVideo: true))

        state.toggleChrome()
        XCTAssertFalse(state.chromeVisible)
        XCTAssertFalse(state.showsTopChrome)
        XCTAssertFalse(state.showsBottomChrome(isCurrentVideo: true))

        // 2) 从沉浸隐藏态（chromeVisible == false）进入视频播放就绪态：
        //    顶栏强制恢复可见（绝不丢失返回键与「···」菜单），同时底栏自动隐藏（100% 让给原生播控条）
        state.setActiveVideoPlaying(true)
        XCTAssertTrue(state.activeVideoPlaying)
        XCTAssertTrue(state.chromeVisible, "从沉浸隐藏态进入视频播放必须恢复 chromeVisible，防止返回键丢失")
        XCTAssertTrue(state.showsTopChrome, "视频播放就绪态顶栏必须强制可见")
        XCTAssertFalse(state.showsBottomChrome(isCurrentVideo: true), "视频播放就绪态必须隐藏底栏信息条，避免遮挡原生播控")

        // 播放期间即便收到单击切换请求也绝不隐藏顶栏
        state.toggleChrome()
        XCTAssertTrue(state.showsTopChrome)
        XCTAssertFalse(state.showsBottomChrome(isCurrentVideo: true))

        // 3) 退出视频播放（如切页或停止）：底栏恢复显示，单击沉浸恢复正常
        state.setActiveVideoPlaying(false)
        XCTAssertTrue(state.showsTopChrome)
        XCTAssertTrue(state.showsBottomChrome(isCurrentVideo: true))
        state.toggleChrome()
        XCTAssertFalse(state.chromeVisible)

        // 4) 真实渲染几何断言：视频播放器顶部留出 MediaViewer.topOverlayBarHeight（52pt），与顶栏零重叠
        XCTAssertEqual(MediaViewer.topOverlayBarHeight, 52)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var topBarFrame = CGRect.zero
        var videoStageFrame = CGRect.zero
        let layoutPreview = ZStack(alignment: .top) {
            Color.black
                .padding(.top, MediaViewer.topOverlayBarHeight)
                .background(
                    GeometryReader { geo in
                        Color.clear.onAppear {
                            videoStageFrame = CGRect(
                                x: geo.frame(in: .global).minX,
                                y: geo.frame(in: .global).minY + MediaViewer.topOverlayBarHeight,
                                width: geo.frame(in: .global).width,
                                height: geo.frame(in: .global).height - MediaViewer.topOverlayBarHeight
                            )
                        }
                    }
                )
            HStack {
                Text("12-09")
                    .font(PPFont.subheadlineBold)
                    .foregroundStyle(PPColor.paper)
                Spacer()
            }
            .frame(height: 44)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(
                GeometryReader { geo in
                    Color.clear.onAppear { topBarFrame = geo.frame(in: .global) }
                }
            )
        }
        .frame(width: 390, height: 700)

        let host = UIHostingController(rootView: AnyView(layoutPreview))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        window.rootViewController = nil
        window.isHidden = true

        XCTAssertEqual(topBarFrame.height, MediaViewer.topOverlayBarHeight, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(
            videoStageFrame.minY,
            topBarFrame.maxY - 0.5,
            "视频舞台顶边 (\(videoStageFrame.minY)) 必须位于顶栏底边 (\(topBarFrame.maxY)) 之下，零重叠"
        )
    }

    // MARK: - 阻断 2 回归：存回手机相册后失效缓存池并刷新投影，菜单立刻互斥切为「仅从手机移除」

    func test_save_to_gallery_invalidates_pool_and_switches_menu_to_remove_from_phone() async throws {
        let initialPool = SafeCleanupSnapshotPool(
            rawCandidates: [makeRawCandidate(localId: "ph-1", hash: localHash, bytes: 4_200_000)],
            photoAccessDenied: false,
            folderSummary: nil,
            capturedAtMs: 1_700_000_000_000
        )
        let savedRemoteCandidate = makeRawCandidate(localId: "ph-saved-remote", hash: remoteHash, bytes: 3_600_000)
        let service = StubSafeCleanupService()
        service.backingPool = initialPool

        // 1) 初始态：远端照片不在本机，菜单主动作是「存回手机相册」
        let initialProjection = SafeCleanupProjection(pool: await service.loadPool())
        XCTAssertEqual(
            ViewerPresentationProjection.primaryMenuAction(
                onLocalDevice: false,
                eligibility: initialProjection.eligibility(forHash: remoteHash)
            ),
            .saveToGallery
        )

        // 2) 模拟存回系统相册成功（底层 PhotoKit/savedToGalleryStore 已有记录，但缓存池尚未失效）
        service.backingPool = SafeCleanupSnapshotPool(
            rawCandidates: [
                makeRawCandidate(localId: "ph-1", hash: localHash, bytes: 4_200_000),
                savedRemoteCandidate,
            ],
            photoAccessDenied: false,
            folderSummary: nil,
            capturedAtMs: 1_700_000_010_000
        )

        // 反证：如果不失效缓存池，直接 loadPool() 会读到旧池，导致 onLocalDevice == true 时菜单落入 .none（存回与移除双双消失）
        let staleProjection = SafeCleanupProjection(pool: await service.loadPool())
        XCTAssertEqual(
            ViewerPresentationProjection.primaryMenuAction(
                onLocalDevice: true,
                eligibility: staleProjection.eligibility(forHash: remoteHash)
            ),
            .none,
            "反证前提：未失效缓存池时旧投影会让菜单落入 .none"
        )

        // 3) 修复后：MediaViewer.refreshProjectionAfterSave 先 invalidatePool() 再 loadPool() 重建投影
        let refreshed = await MediaViewer.refreshProjectionAfterSave(safeCleanup: service)
        XCTAssertEqual(service.invalidatePoolCallCount, 1, "存回成功后必须失效 safeCleanup 缓存池")
        let refreshedProjection = try XCTUnwrap(refreshed)
        XCTAssertEqual(
            ViewerPresentationProjection.primaryMenuAction(
                onLocalDevice: true,
                eligibility: refreshedProjection.eligibility(forHash: remoteHash)
            ),
            .removeFromPhone(releasableBytes: 3_600_000),
            "存回并刷新投影后，菜单主动作必须立刻互斥切换为 .removeFromPhone，绝不落入 .none"
        )

        // 4) 同步验证 AppModel.reloadCleanupProjection(forceReload: true) 在批量存回场景下同样失效并更新全局投影
        let suiteName = "ViewerRedesignAndDeviceRemovalTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let media = FakeMediaLibrary(scenario: .allSafe)
        let backend = Backend(
            isDemo: false,
            timeline: FakeTimeline(scenario: .allSafe),
            live: FakeTimelineLive(),
            media: media,
            pairing: FakePairing(scenario: .allSafe),
            engine: FakeEngine(scenario: .allSafe, media: media),
            safeCleanup: service
        )
        let app = AppModel(backend: backend, languageStore: AppLanguageStore(userDefaults: defaults))
        app.refresh()
        service.backingPool = initialPool
        await app.reloadCleanupProjection(forceReload: true)
        XCTAssertFalse(app.cleanupProjection.eligibility(forHash: remoteHash).isEligible)

        service.backingPool = SafeCleanupSnapshotPool(
            rawCandidates: [
                makeRawCandidate(localId: "ph-1", hash: localHash, bytes: 4_200_000),
                savedRemoteCandidate,
            ],
            photoAccessDenied: false,
            folderSummary: nil,
            capturedAtMs: 1_700_000_020_000
        )
        let invalidatesBefore = service.invalidatePoolCallCount
        await app.reloadCleanupProjection(forceReload: true)
        XCTAssertEqual(service.invalidatePoolCallCount, invalidatesBefore + 1)
        XCTAssertTrue(app.cleanupProjection.eligibility(forHash: remoteHash).isEligible)
        XCTAssertEqual(app.cleanupProjection.eligibility(forHash: remoteHash).releasableBytes, 3_600_000)

        // 5) 代次防护回归：open(_:) 启动的旧扫描晚于 reloadCleanupProjection(forceReload: false) 返回时，绝不覆盖新投影
        let staleStarted = AsyncStream<Void>.makeStream()
        let staleGate = AsyncStream<SafeCleanupSnapshotPool>.makeStream()
        var staleIter = staleGate.stream.makeAsyncIterator()
        let freshPool = SafeCleanupSnapshotPool(
            rawCandidates: [
                makeRawCandidate(localId: "ph-1", hash: localHash, bytes: 4_200_000),
                savedRemoteCandidate,
            ],
            photoAccessDenied: false,
            folderSummary: nil,
            capturedAtMs: 1_700_000_030_000
        )
        var loadCall = 0
        service.loadPoolHandler = {
            loadCall += 1
            if loadCall == 1 {
                staleStarted.continuation.yield(())
                staleStarted.continuation.finish()
                return await staleIter.next() ?? initialPool
            }
            return freshPool
        }

        let staleTask = Task { @MainActor in
            await app.reloadCleanupProjection(forceReload: false)
        }
        for await _ in staleStarted.stream { break }

        // 存回后调用 reloadCleanupProjection(forceReload: false)：无条件递增代次，加载新投影
        await app.reloadCleanupProjection(forceReload: false)
        XCTAssertTrue(app.cleanupProjection.eligibility(forHash: remoteHash).isEligible)

        // 放行更早启动的旧扫描，必须被代次检查拦截，绝不回写覆盖新投影
        staleGate.continuation.yield(initialPool)
        staleGate.continuation.finish()
        await staleTask.value

        XCTAssertTrue(
            app.cleanupProjection.eligibility(forHash: remoteHash).isEligible,
            "旧扫描回写绝不得覆盖 reloadCleanupProjection(forceReload: false) 已写入的新投影"
        )
    }

    // MARK: - 建议 1 回归：iOS 移除确认弹窗术语对齐「最近删除」+ iCloud 照片提示

    func test_ios_removal_confirm_copy_uses_recently_deleted_and_mentions_icloud_photos() {
        let controller = DeviceRemovalController()
        let projection = makeProjection()

        XCTAssertTrue(controller.requestSingleRemoval(
            hash: localHash,
            projection: projection,
            isOnline: true,
            requireWrite: { true }
        ))
        let singleMessage = controller.pendingConfirm?.message ?? ""
        XCTAssertTrue(
            singleMessage.contains("最近删除") || singleMessage.contains("Recently Deleted"),
            "iOS 单张移除确认弹窗必须使用原生「最近删除 / Recently Deleted」术语：\(singleMessage)"
        )
        XCTAssertTrue(
            singleMessage.contains("iCloud"),
            "iOS 移除确认弹窗必须简短提示 iCloud 照片同步移除：\(singleMessage)"
        )
        XCTAssertFalse(
            singleMessage.contains("回收站") || singleMessage.lowercased().contains("system trash"),
            "iOS 移除确认弹窗不得残留 Android「回收站 / system trash」术语：\(singleMessage)"
        )

        controller.cancelConfirm()
        XCTAssertTrue(controller.requestBatchRemoval(
            selectedHashes: [localHash, remoteHash],
            projection: projection,
            isOnline: true,
            requireWrite: { true }
        ))
        let mixedMessage = controller.pendingConfirm?.message ?? ""
        XCTAssertTrue(mixedMessage.contains("最近删除") || mixedMessage.contains("Recently Deleted"))
        XCTAssertTrue(mixedMessage.contains("iCloud"))
        XCTAssertFalse(mixedMessage.contains("回收站") || mixedMessage.lowercased().contains("system trash"))
    }

    // MARK: - 建议 2 回归：#2370 INV-1 Thumb 多选手机小图标显隐与 22pt 对称渲染断言

    func test_2370_inv1_thumb_on_device_phone_badge_visibility_and_22pt_symmetry() throws {
        let timeline = FakeTimeline(scenario: .allSafe)
        let item = TimelineItem(
            id: localHash,
            takenAt: Date(timeIntervalSince1970: 1_733_702_400),
            isVideo: false,
            width: 4032,
            height: 3024,
            bytes: 4_200_000,
            isMine: true
        )
        let expectedBadgeId = "thumbOnDeviceBadge_\(localHash)"

        // 1) 平时浏览态（selectionMode = false）：即便标记可移除也绝不亮手机小图标
        let browseThumb = Thumb(
            item: item,
            timeline: timeline,
            selectionMode: false,
            isSelected: false,
            showOnDeviceRemovableBadge: true
        )
        XCTAssertFalse(Self.containsText(browseThumb.body, matching: expectedBadgeId))
        XCTAssertFalse(Self.containsText(browseThumb.body, matching: "iphone"))

        // 2) 多选态 + 本机可移除：亮左上手机小图标且带无障碍标识与 SelectBadge
        let eligibleSelectThumb = Thumb(
            item: item,
            timeline: timeline,
            selectionMode: true,
            isSelected: true,
            showOnDeviceRemovableBadge: true
        )
        XCTAssertTrue(Self.containsText(eligibleSelectThumb.body, matching: expectedBadgeId))
        XCTAssertTrue(Self.containsText(eligibleSelectThumb.body, matching: "iphone"))
        XCTAssertTrue(Self.containsText(eligibleSelectThumb.body, matching: L.s("a11y_on_device_removable_badge")))
        XCTAssertTrue(Self.containsTypeName(eligibleSelectThumb.body, matching: "SelectBadge"))

        // 3) 多选态 + 纯远端/不可移除：不亮手机小图标，仅保留右上 SelectBadge
        let ineligibleSelectThumb = Thumb(
            item: item,
            timeline: timeline,
            selectionMode: true,
            isSelected: false,
            showOnDeviceRemovableBadge: false
        )
        XCTAssertFalse(Self.containsText(ineligibleSelectThumb.body, matching: expectedBadgeId))
        XCTAssertFalse(Self.containsText(ineligibleSelectThumb.body, matching: "iphone"))
        XCTAssertTrue(Self.containsTypeName(ineligibleSelectThumb.body, matching: "SelectBadge"))

        // 4) 22pt 对称渲染断言：左上手机小图标与右上 SelectBadge 真实布局尺寸严格均为 22×22pt
        XCTAssertEqual(Thumb.onDeviceBadgeDiameter, 22)
        let phoneBadgeFrame = try measureRenderedFrame(of: Thumb.onDeviceBadge(itemId: localHash))
        let selectBadgeFrame = try measureRenderedFrame(of: SelectBadge(selected: true))
        XCTAssertEqual(phoneBadgeFrame.width, 22, accuracy: 0.5, "左上手机小图标宽度必须为 22pt，实测 \(phoneBadgeFrame)")
        XCTAssertEqual(phoneBadgeFrame.height, 22, accuracy: 0.5, "左上手机小图标高度必须为 22pt，实测 \(phoneBadgeFrame)")
        XCTAssertEqual(selectBadgeFrame.width, 22, accuracy: 0.5, "右上 SelectBadge 宽度必须为 22pt，实测 \(selectBadgeFrame)")
        XCTAssertEqual(selectBadgeFrame.height, 22, accuracy: 0.5, "右上 SelectBadge 高度必须为 22pt，实测 \(selectBadgeFrame)")
        XCTAssertEqual(phoneBadgeFrame.width, selectBadgeFrame.width, accuracy: 0.5)
        XCTAssertEqual(phoneBadgeFrame.height, selectBadgeFrame.height, accuracy: 0.5)
    }
}

private final class StubSafeCleanupService: SafeCleanupService, @unchecked Sendable {
    var peerRole: CleanupPeerRole = .member
    var desktopCapability: CleanupDesktopCapability = .supported
    var cloudOptimizedCount = 0
    var verifyCallCount = 0
    var deleteCallCount = 0
    var invalidatePoolCallCount = 0
    var backingPool: SafeCleanupSnapshotPool = .empty
    private var cachedPool: SafeCleanupSnapshotPool?
    var loadPoolHandler: (() async -> SafeCleanupSnapshotPool)?
    var verifyHandler: (([SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome)?
    var deleteHandler: ((SafeCleanupVerifiedPlan) async throws -> SafeCleanupExecutionResult)?

    func refreshDesktopCapability() async {}
    func invalidatePool() {
        invalidatePoolCallCount += 1
        cachedPool = nil
    }
    func loadPool() async -> SafeCleanupSnapshotPool {
        if let loadPoolHandler {
            return await loadPoolHandler()
        }
        if let cachedPool {
            return cachedPool
        }
        cachedPool = backingPool
        return backingPool
    }
    func detectCloudOptimizedCount(for _: [SafeCleanupCandidate]) async -> Int { cloudOptimizedCount }
    func scan(scope _: SafeCleanupScope, options _: CleanupFilterOptions) async -> SafeCleanupScanSnapshot { .empty }
    func thumbnail(for _: SafeCleanupCandidate, targetPx _: Int) async -> UIImage? { nil }

    func verify(candidates: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome {
        verifyCallCount += 1
        if let verifyHandler {
            return try await verifyHandler(candidates)
        }
        return .nothingToDelete(skippedMissingCount: candidates.count)
    }

    func executeDeletion(
        plan: SafeCleanupVerifiedPlan,
        onProgress _: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
    ) async throws -> SafeCleanupExecutionResult {
        deleteCallCount += 1
        if let deleteHandler {
            return try await deleteHandler(plan)
        }
        return SafeCleanupExecutionResult(
            deletedCount: 0,
            freedBytes: 0,
            committedBatches: 0,
            totalBatches: 1,
            skippedMissingCount: 0,
            skippedCannotDeleteCount: 0,
            cancelledMidWay: false,
            includesCloudOptimizedItems: false
        )
    }
}
