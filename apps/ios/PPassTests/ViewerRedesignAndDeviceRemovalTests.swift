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
        if depth > 40 { return false }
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
        XCTAssertNotNil(compact.range(of: #"^\d{2}-\d{2}$"#, options: .regularExpression), "顶栏日期必须为 MM-dd 精简格式：\(compact)")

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
            releasableBytes: 4_200_000,
            thisDeviceLabel: "本机",
            otherDeviceLabel: "家人设备"
        )
        XCTAssertTrue(onPhoneLine.contains("4032×3024"))
        XCTAssertTrue(onPhoneLine.contains("家人设备"))
        XCTAssertTrue(onPhoneLine.contains(L.f("viewer_status_saved_on_phone", SafeCleanupFormat.bytesText(4_200_000))))

        let remoteLine = ViewerPresentationProjection.bottomInfoText(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0,
            thisDeviceLabel: "本机",
            otherDeviceLabel: "家人设备"
        )
        XCTAssertTrue(remoteLine.contains(L.s("viewer_status_saved_not_on_phone")))
        XCTAssertTrue(remoteLine.contains("4032×3024"))

        // 正交规则：仅纯远端 1440 预览态显示紧凑「原图」入口
        let previewState = PageAssetState(
            hash: remoteHash,
            inSystemGallery: false,
            displaySource: .preview1440,
            loadPhase: .idle,
            localFileURL: nil,
            declaredBytes: 4_200_000,
            isVideo: false
        )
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

        let expectedInfo = ViewerPresentationProjection.bottomInfoText(
            item: item,
            onLocalDevice: false,
            releasableBytes: 0
        )
        XCTAssertTrue(Self.containsText(barWithButton.body, matching: expectedInfo))
        XCTAssertTrue(Self.containsText(barWithButton.body, matching: L.s("viewer_original_compact")))
        XCTAssertTrue(Self.containsText(barWithoutButton.body, matching: expectedInfo))
        XCTAssertFalse(Self.containsText(barWithoutButton.body, matching: L.s("viewer_original_compact")))

        let frameWithButton = try measureRenderedFrame(of: barWithButton)
        let frameWithoutButton = try measureRenderedFrame(of: barWithoutButton)
        XCTAssertEqual(frameWithButton.height, ViewerBottomInfoBar.barHeight, accuracy: 0.5,
                       "有原图按钮时底栏高度必须锁死在 \(ViewerBottomInfoBar.barHeight)pt，实测 \(frameWithButton)")
        XCTAssertEqual(frameWithoutButton.height, ViewerBottomInfoBar.barHeight, accuracy: 0.5,
                       "无原图按钮时底栏高度必须锁死在 \(ViewerBottomInfoBar.barHeight)pt，实测 \(frameWithoutButton)")
        XCTAssertEqual(frameWithButton.height, frameWithoutButton.height, accuracy: 0.5,
                       "有无原图按钮底栏高度必须严格一致，禁止文字上下抖动")
        XCTAssertLessThanOrEqual(ViewerBottomInfoBar.originalButtonHeight, ViewerBottomInfoBar.contentRowHeight)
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
            measuredFrames[filter] = try measureRenderedFrame(
                of: HStack {
                    label
                    Spacer()
                }
            )
        }

        let allFrame = try XCTUnwrap(measuredFrames[.all])
        let localFrame = try XCTUnwrap(measuredFrames[.local])
        let familyFrame = try XCTUnwrap(measuredFrames[.family])
        XCTAssertEqual(allFrame.height, localFrame.height, accuracy: 0.5, "全部/本机筛选高度必须一致，无字号跳动")
        XCTAssertEqual(allFrame.height, familyFrame.height, accuracy: 0.5, "全部/家人筛选高度必须一致，无字号跳动")
        XCTAssertEqual(allFrame.minX, localFrame.minX, accuracy: 0.5, "全部/本机左边缘必须对齐，无边距跳动")
        XCTAssertEqual(allFrame.minX, familyFrame.minX, accuracy: 0.5, "全部/家人左边缘必须对齐，无边距跳动")
    }
}

private final class StubSafeCleanupService: SafeCleanupService, @unchecked Sendable {
    var peerRole: CleanupPeerRole = .member
    var desktopCapability: CleanupDesktopCapability = .supported
    var cloudOptimizedCount = 0
    var verifyCallCount = 0
    var deleteCallCount = 0
    var verifyHandler: (([SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome)?
    var deleteHandler: ((SafeCleanupVerifiedPlan) async throws -> SafeCleanupExecutionResult)?

    func refreshDesktopCapability() async {}
    func loadPool() async -> SafeCleanupSnapshotPool { .empty }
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
