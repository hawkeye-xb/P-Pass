import Foundation
import PPassCore
import SwiftUI

/// `#2369` / `#2370` 全屏看图页「···」菜单互斥主动作投影。
enum ViewerPrimaryMenuAction: Equatable {
    /// 照片仅在电脑：显示「存回手机相册」。
    case saveToGallery
    /// 照片在本机且通过 L2 安全门禁：显示「仅从手机移除（腾出 X MB）」。
    case removeFromPhone(releasableBytes: Int64)
    /// 本机持有但不可安全移除（如授权素材文件夹、未确认或只读资产）：不显示移除或重复保存。
    case none
}

/// `#2424` 布局 C 浮岛胶囊次动作投影（与「ⓘ 详情」同居一胶囊，零二级嵌套胶囊）。
enum ViewerDockSecondaryAction: Equatable {
    /// 本机存在原图且通过 L2 安全门禁：显示 `[🗑 移除本机]`（离线态透明度 0.65）。
    case removeFromPhone(isOfflineDimmed: Bool)
    /// 仅电脑端 1440 预览态（非视频）：显示 `[↓ 原图 · 4.2 MB]`，加载中显示百分比进度。
    case loadOriginal(label: String, isLoading: Bool, progressPercent: Int?, isOfflineDimmed: Bool)
    /// 其余态（本机不可移除或已加载原图缓存且无本机副本）：仅保留单按钮 `[ⓘ 详情]`。
    case none
}

/// `#2424` 照片详情 Sheet 纯状态投影。
struct ViewerPhotoDetailSnapshot: Equatable {
    let fileName: String
    let takenAtText: String
    let fileSizeText: String
    let dimensionsText: String?
    let durationText: String?
    let sourceDeviceText: String
    let storageLocationText: String
}

/// `#2369` / `#2370` / `#2424` 看图页纯状态投影（顶栏时间、布局 C 浮岛、贴底居中精简元信息、互斥菜单主动作）。
enum ViewerPresentationProjection {
    static func formatBytes(_ bytes: Int64, locale: Locale = L.currentLocale) -> String {
        max(0, bytes).formatted(.byteCount(style: .file).locale(locale))
    }

    static func compactDateText(
        for date: Date,
        now: Date = Date(),
        calendar: Calendar? = nil,
        timeZone: TimeZone = .current,
        locale: Locale = L.currentLocale
    ) -> String {
        var cal = calendar ?? Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.locale = locale
        let sameYear = cal.component(.year, from: date) == cal.component(.year, from: now)
        let formatter = DateFormatter()
        formatter.calendar = cal
        formatter.timeZone = timeZone
        formatter.locale = locale
        formatter.dateFormat = sameYear ? "MM-dd HH:mm" : "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func fullDateText(
        for date: Date,
        timeZone: TimeZone = .current,
        locale: Locale = L.currentLocale
    ) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.locale = locale
        let formatter = DateFormatter()
        formatter.calendar = cal
        formatter.timeZone = timeZone
        formatter.locale = locale
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    static func primaryMenuAction(
        onLocalDevice: Bool,
        eligibility: SafeCleanupAssetEligibility
    ) -> ViewerPrimaryMenuAction {
        if !onLocalDevice {
            return .saveToGallery
        }
        if eligibility.isEligible {
            return .removeFromPhone(releasableBytes: eligibility.releasableBytes)
        }
        return .none
    }

    static func removeActionLabel(releasableBytes: Int64, locale: Locale = L.currentLocale) -> String {
        if releasableBytes > 0 {
            return L.f("viewer_remove_from_phone_size", formatBytes(releasableBytes, locale: locale))
        }
        return L.s("viewer_remove_from_phone_plain")
    }

    static func dockOriginalLabel(for pageState: PageAssetState, locale: Locale = L.currentLocale) -> String {
        if case .loading(let progress) = pageState.loadPhase {
            let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
            let percent = Int((clamped * 100).rounded())
            return L.f("ios_viewer_dock_loading_original_pct", percent)
        }
        if let bytes = pageState.declaredBytes, bytes > 0 {
            return L.f("ios_viewer_dock_original_size", formatBytes(bytes, locale: locale))
        }
        return L.s("ios_viewer_dock_original_plain")
    }

    static func dockSecondaryAction(
        onLocalDevice: Bool,
        eligibility: SafeCleanupAssetEligibility,
        hasSafeCleanup: Bool,
        hasOriginalsCoordinator: Bool,
        pageState: PageAssetState,
        isOnline: Bool,
        locale: Locale = L.currentLocale
    ) -> ViewerDockSecondaryAction {
        if onLocalDevice && eligibility.isEligible && hasSafeCleanup {
            return .removeFromPhone(isOfflineDimmed: !isOnline)
        }
        if hasOriginalsCoordinator && pageState.showsViewOriginalButton {
            let label = dockOriginalLabel(for: pageState, locale: locale)
            if case .loading(let progress) = pageState.loadPhase {
                let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
                let percent = Int((clamped * 100).rounded())
                return .loadOriginal(label: label, isLoading: true, progressPercent: percent, isOfflineDimmed: false)
            }
            return .loadOriginal(label: label, isLoading: false, progressPercent: nil, isOfflineDimmed: !isOnline)
        }
        return .none
    }

    static func bottomInfoText(
        item: TimelineItem,
        onLocalDevice: Bool,
        releasableBytes: Int64,
        locale: Locale = L.currentLocale
    ) -> String {
        let statusSegment: String
        if onLocalDevice {
            let effectiveBytes = releasableBytes > 0 ? releasableBytes : max(item.bytes ?? 0, 0)
            if effectiveBytes > 0 {
                statusSegment = L.f("ios_viewer_meta_on_phone", formatBytes(effectiveBytes, locale: locale))
            } else {
                statusSegment = L.s("ios_viewer_meta_on_phone_plain")
            }
        } else {
            let effectiveBytes = max(item.bytes ?? 0, 0)
            if effectiveBytes > 0 {
                statusSegment = L.f("ios_viewer_meta_computer_only_size", formatBytes(effectiveBytes, locale: locale))
            } else {
                statusSegment = L.s("ios_viewer_meta_computer_only_plain")
            }
        }

        var parts: [String] = [statusSegment]

        if let w = item.width, let h = item.height, w > 0, h > 0 {
            parts.append("\(w)×\(h)")
        }

        if item.isVideo, let durationText = VideoDurationFormatter.format(durationMs: item.durationMs) {
            parts.append(durationText)
        }

        return parts.joined(separator: " · ")
    }

    static func showsCompactOriginalButton(
        hasOriginalsCoordinator: Bool,
        pageState: PageAssetState
    ) -> Bool {
        hasOriginalsCoordinator && pageState.showsViewOriginalButton
    }
}

enum ViewerPhotoDetailProjection {
    static func snapshot(
        item: TimelineItem,
        onLocalDevice: Bool,
        releasableBytes: Int64,
        pageState: PageAssetState,
        localFilename: String?,
        thisDeviceLabel: String = L.s("detail_source_this_device"),
        otherDeviceLabel: String = L.s("detail_source_other_device"),
        timeZone: TimeZone = .current,
        locale: Locale = L.currentLocale
    ) -> ViewerPhotoDetailSnapshot {
        let fileName: String
        if let trimmed = localFilename?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            fileName = trimmed
        } else if let ext = pageState.localFileURL?.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines),
                  !ext.isEmpty,
                  !item.id.isEmpty {
            fileName = "\(String(item.id.prefix(12))).\(ext)"
        } else if !item.id.isEmpty {
            fileName = String(item.id.prefix(12))
        } else {
            fileName = "—"
        }

        let effectiveBytes = releasableBytes > 0 ? releasableBytes : max(item.bytes ?? 0, 0)
        let fileSizeText = effectiveBytes > 0
            ? ViewerPresentationProjection.formatBytes(effectiveBytes, locale: locale)
            : L.s("ios_viewer_detail_unknown")

        let dimensionsText: String? = {
            if let w = item.width, let h = item.height, w > 0, h > 0 {
                return "\(w)×\(h)"
            }
            return nil
        }()

        let durationText = item.isVideo ? VideoDurationFormatter.format(durationMs: item.durationMs) : nil

        let detailInfo = AssetDetailProjection.detailInfo(
            item: item,
            onLocalDevice: onLocalDevice,
            thisDeviceLabel: thisDeviceLabel,
            otherDeviceLabel: otherDeviceLabel
        )
        let sourceDeviceText: String
        if !detailInfo.backupSources.isEmpty {
            let joined = detailInfo.backupSources.joined(separator: " / ")
            sourceDeviceText = detailInfo.extraSourceCount > 0
                ? "\(joined) \(L.f("detail_sources_more", detailInfo.backupSources.count + detailInfo.extraSourceCount))"
                : joined
        } else {
            sourceDeviceText = L.s("ios_viewer_detail_unknown")
        }

        let storageLocationText: String
        if onLocalDevice {
            storageLocationText = pageState.displaySource == .original(.localFolder)
                ? L.s("ios_viewer_detail_storage_computer_and_folder")
                : L.s("ios_viewer_detail_storage_computer_and_phone")
        } else if pageState.isShowingOriginal {
            storageLocationText = L.s("ios_viewer_detail_storage_computer_cached")
        } else {
            storageLocationText = L.s("ios_viewer_detail_storage_computer_only")
        }

        return ViewerPhotoDetailSnapshot(
            fileName: fileName,
            takenAtText: ViewerPresentationProjection.fullDateText(for: item.takenAt, timeZone: timeZone, locale: locale),
            fileSizeText: fileSizeText,
            dimensionsText: dimensionsText,
            durationText: durationText,
            sourceDeviceText: sourceDeviceText,
            storageLocationText: storageLocationText
        )
    }
}

/// `#2370` 图库/相册多选与全屏单张「仅从手机移除」统一编排控制器：
/// 100% 复用 L2 `SafeCleanupProjection` 与 L3 `SafeCleanupService`（`SafeCleanupExecutor`）。
@MainActor
final class DeviceRemovalController: ObservableObject {
    struct PendingConfirm: Equatable {
        let isSingle: Bool
        let requestedCount: Int
        let candidates: [SafeCleanupCandidate]
        let totalReleasableBytes: Int64
        let skippedCount: Int

        var message: String {
            let sizeText = ViewerPresentationProjection.formatBytes(totalReleasableBytes)
            if isSingle {
                return totalReleasableBytes > 0
                    ? L.f("remove_from_phone_confirm_single", sizeText)
                    : L.s("remove_from_phone_confirm_single_plain")
            }
            if skippedCount > 0 {
                return L.f("remove_from_phone_confirm_mixed", requestedCount, candidates.count, sizeText)
            }
            return L.f("remove_from_phone_confirm_all", candidates.count, sizeText)
        }
    }

    struct PendingCloudConfirm: Equatable {
        let isSingle: Bool
        let candidates: [SafeCleanupCandidate]
        let cloudCount: Int
    }

    @Published private(set) var isBusy = false
    @Published var pendingConfirm: PendingConfirm?
    @Published var showConfirm = false
    @Published var pendingCloudConfirm: PendingCloudConfirm?
    @Published var showCloudConfirm = false
    @Published var pendingPartialPlan: SafeCleanupVerifiedPlan?
    @Published var showPartialConfirm = false
    @Published var toast: String?

    private var activeTask: Task<Void, Never>?
    private var activeIsSingle = false

    @discardableResult
    func requestSingleRemoval(
        hash: String,
        projection: SafeCleanupProjection,
        isOnline: Bool,
        requireWrite: () -> Bool
    ) -> Bool {
        guard !isBusy else { return false }
        guard requireWrite() else { return false }
        guard isOnline else {
            toast = L.s("remove_from_phone_offline")
            return false
        }
        let eligibility = projection.eligibility(forHash: hash)
        guard eligibility.isEligible, let candidate = eligibility.candidate else {
            toast = L.s("remove_from_phone_none_eligible")
            return false
        }
        pendingConfirm = PendingConfirm(
            isSingle: true,
            requestedCount: 1,
            candidates: [candidate],
            totalReleasableBytes: candidate.estimatedBytes,
            skippedCount: 0
        )
        showConfirm = true
        return true
    }

    @discardableResult
    func requestBatchRemoval(
        selectedHashes: [String],
        projection: SafeCleanupProjection,
        isOnline: Bool,
        requireWrite: () -> Bool
    ) -> Bool {
        guard !isBusy, !selectedHashes.isEmpty else { return false }
        guard requireWrite() else { return false }
        guard isOnline else {
            toast = L.s("remove_from_phone_offline")
            return false
        }
        let batch = projection.batchEligibility(forHashes: selectedHashes)
        guard !batch.eligibleCandidates.isEmpty else {
            toast = L.s("remove_from_phone_none_eligible")
            return false
        }
        pendingConfirm = PendingConfirm(
            isSingle: false,
            requestedCount: batch.requestedCount,
            candidates: batch.eligibleCandidates,
            totalReleasableBytes: batch.totalReleasableBytes,
            skippedCount: batch.skippedCount
        )
        showConfirm = true
        return true
    }

    func cancelConfirm() {
        pendingConfirm = nil
        showConfirm = false
    }

    func cancelCloudConfirm() {
        pendingCloudConfirm = nil
        showCloudConfirm = false
    }

    func cancelPartialConfirm() {
        pendingPartialPlan = nil
        showPartialConfirm = false
    }

    func cancelActiveWork() {
        activeTask?.cancel()
        activeTask = nil
        isBusy = false
        pendingConfirm = nil
        showConfirm = false
        pendingCloudConfirm = nil
        showCloudConfirm = false
        pendingPartialPlan = nil
        showPartialConfirm = false
    }

    func confirmRemoval(
        service: any SafeCleanupService,
        onEntitlementBlocked: @escaping () -> Void,
        onRemoved: @escaping (_ removedLocalIds: Set<String>, _ result: SafeCleanupExecutionResult) -> Void
    ) {
        guard let pending = pendingConfirm else { return }
        pendingConfirm = nil
        showConfirm = false
        activeIsSingle = pending.isSingle
        startTracked { [weak self] in
            guard let self else { return }
            self.isBusy = true
            let cloudCount = await service.detectCloudOptimizedCount(for: pending.candidates)
            guard !Task.isCancelled else {
                self.isBusy = false
                return
            }
            if cloudCount > 0 {
                self.isBusy = false
                self.pendingCloudConfirm = PendingCloudConfirm(
                    isSingle: pending.isSingle,
                    candidates: pending.candidates,
                    cloudCount: cloudCount
                )
                self.showCloudConfirm = true
                return
            }
            await self.verifyAndDelete(
                candidates: pending.candidates,
                isSingle: pending.isSingle,
                service: service,
                onEntitlementBlocked: onEntitlementBlocked,
                onRemoved: onRemoved
            )
        }
    }

    func confirmCloudRemoval(
        service: any SafeCleanupService,
        onEntitlementBlocked: @escaping () -> Void,
        onRemoved: @escaping (_ removedLocalIds: Set<String>, _ result: SafeCleanupExecutionResult) -> Void
    ) {
        guard let pending = pendingCloudConfirm else { return }
        pendingCloudConfirm = nil
        showCloudConfirm = false
        activeIsSingle = pending.isSingle
        startTracked { [weak self] in
            guard let self else { return }
            await self.verifyAndDelete(
                candidates: pending.candidates,
                isSingle: pending.isSingle,
                service: service,
                onEntitlementBlocked: onEntitlementBlocked,
                onRemoved: onRemoved
            )
        }
    }

    func confirmPartialRemoval(
        service: any SafeCleanupService,
        onEntitlementBlocked: @escaping () -> Void,
        onRemoved: @escaping (_ removedLocalIds: Set<String>, _ result: SafeCleanupExecutionResult) -> Void
    ) {
        guard let plan = pendingPartialPlan else { return }
        pendingPartialPlan = nil
        showPartialConfirm = false
        let isSingle = activeIsSingle
        startTracked { [weak self] in
            guard let self else { return }
            await self.executePlan(
                plan: plan,
                isSingle: isSingle,
                service: service,
                onEntitlementBlocked: onEntitlementBlocked,
                onRemoved: onRemoved
            )
        }
    }

    /// 供单测确定性等待当前移除流程完成，严禁使用固定 sleep 轮询。
    func waitForActiveWork() async {
        if let task = activeTask {
            await task.value
        }
    }

    private func startTracked(_ work: @escaping @MainActor () async -> Void) {
        activeTask?.cancel()
        activeTask = Task {
            await work()
        }
    }

    private func verifyAndDelete(
        candidates: [SafeCleanupCandidate],
        isSingle: Bool,
        service: any SafeCleanupService,
        onEntitlementBlocked: @escaping () -> Void,
        onRemoved: @escaping (_ removedLocalIds: Set<String>, _ result: SafeCleanupExecutionResult) -> Void
    ) async {
        isBusy = true
        defer { isBusy = false }
        do {
            let outcome = try await service.verify(candidates: candidates)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .nothingToDelete(let skipped):
                toast = L.f("ios_cleanup_error_nothing_verified", skipped)
            case .needsPartialConfirmation(let plan):
                pendingPartialPlan = plan
                showPartialConfirm = true
            case .readyToDelete(let plan):
                await executePlanInternal(
                    plan: plan,
                    isSingle: isSingle,
                    service: service,
                    onEntitlementBlocked: onEntitlementBlocked,
                    onRemoved: onRemoved
                )
            }
        } catch EntitlementGateError.readOnlyBlocked {
            guard !Task.isCancelled else { return }
            onEntitlementBlocked()
        } catch is CancellationError {
            return
        } catch let error as SafeCleanupError {
            guard !Task.isCancelled else { return }
            toast = SafeCleanupSheetModel.errorMessage(for: error)
        } catch {
            guard !Task.isCancelled else { return }
            toast = L.s("remove_from_phone_failed")
        }
    }

    private func executePlan(
        plan: SafeCleanupVerifiedPlan,
        isSingle: Bool,
        service: any SafeCleanupService,
        onEntitlementBlocked: @escaping () -> Void,
        onRemoved: @escaping (_ removedLocalIds: Set<String>, _ result: SafeCleanupExecutionResult) -> Void
    ) async {
        isBusy = true
        defer { isBusy = false }
        await executePlanInternal(
            plan: plan,
            isSingle: isSingle,
            service: service,
            onEntitlementBlocked: onEntitlementBlocked,
            onRemoved: onRemoved
        )
    }

    private func executePlanInternal(
        plan: SafeCleanupVerifiedPlan,
        isSingle: Bool,
        service: any SafeCleanupService,
        onEntitlementBlocked: @escaping () -> Void,
        onRemoved: @escaping (_ removedLocalIds: Set<String>, _ result: SafeCleanupExecutionResult) -> Void
    ) async {
        do {
            let result = try await service.executeDeletion(plan: plan) { _ in }
            if result.deletedCount > 0 {
                let removedIds = (result.cancelledMidWay || result.deletedCount != plan.verifiedCandidates.count)
                    ? Set<String>()
                    : Set(plan.verifiedCandidates.map(\.localIdentifier))
                onRemoved(removedIds, result)
                guard !Task.isCancelled else { return }
                let sizeText = ViewerPresentationProjection.formatBytes(result.freedBytes)
                toast = (isSingle && result.deletedCount == 1)
                    ? L.f("remove_from_phone_done_single", sizeText)
                    : L.f("remove_from_phone_done_batch", result.deletedCount, sizeText)
            } else {
                guard !Task.isCancelled else { return }
                if result.cancelledMidWay {
                    // 系统「最近删除」弹窗点取消且实际移除 0 张：轻提示「已取消」留在原页，绝不报成功
                    toast = L.s("remove_from_phone_cancelled")
                } else if result.skippedVersionChangedCount > 0 {
                    toast = L.f("ios_cleanup_result_version_changed_note", result.skippedVersionChangedCount)
                } else {
                    toast = L.s("remove_from_phone_failed")
                }
            }
        } catch EntitlementGateError.readOnlyBlocked {
            guard !Task.isCancelled else { return }
            onEntitlementBlocked()
        } catch is CancellationError {
            return
        } catch let error as SafeCleanupError {
            if case .partialDeletionFailed(let completed, _) = error, completed.deletedCount > 0 {
                onRemoved(Set(), completed)
            }
            guard !Task.isCancelled else { return }
            toast = SafeCleanupSheetModel.errorMessage(for: error)
        } catch {
            guard !Task.isCancelled else { return }
            toast = L.s("remove_from_phone_failed")
        }
    }
}

/// 供图库多选、相册详情多选与全屏看图页共用的「仅从手机移除」三段确认弹窗（主确认 / iCloud 提示 / 电脑部分缺失确认）。
extension View {
    func ppDeviceRemovalAlerts(
        controller: DeviceRemovalController,
        service: (any SafeCleanupService)?,
        onEntitlementBlocked: @escaping () -> Void,
        onRemoved: @escaping (_ removedLocalIds: Set<String>, _ result: SafeCleanupExecutionResult) -> Void
    ) -> some View {
        self
            .alert(
                L.s("remove_from_phone_confirm_title"),
                isPresented: Binding(
                    get: { controller.showConfirm },
                    set: { if !$0 { controller.cancelConfirm() } }
                )
            ) {
                Button(L.s("remove_from_phone_confirm_action"), role: .destructive) {
                    guard let service else { return }
                    controller.confirmRemoval(
                        service: service,
                        onEntitlementBlocked: onEntitlementBlocked,
                        onRemoved: onRemoved
                    )
                }
                Button(L.s("batch_cancel_action"), role: .cancel) {
                    controller.cancelConfirm()
                }
            } message: {
                if let pending = controller.pendingConfirm {
                    Text(pending.message)
                }
            }
            .alert(
                controller.pendingCloudConfirm.map { L.f("ios_cleanup_icloud_confirm_title", $0.cloudCount) } ?? "",
                isPresented: Binding(
                    get: { controller.showCloudConfirm },
                    set: { if !$0 { controller.cancelCloudConfirm() } }
                )
            ) {
                Button(L.s("ios_cleanup_icloud_confirm_continue"), role: .destructive) {
                    guard let service else { return }
                    controller.confirmCloudRemoval(
                        service: service,
                        onEntitlementBlocked: onEntitlementBlocked,
                        onRemoved: onRemoved
                    )
                }
                Button(L.s("batch_cancel_action"), role: .cancel) {
                    controller.cancelCloudConfirm()
                }
            } message: {
                Text(L.s("ios_cleanup_icloud_confirm_body"))
            }
            .alert(
                L.s("remove_from_phone_partial_title"),
                isPresented: Binding(
                    get: { controller.showPartialConfirm },
                    set: { if !$0 { controller.cancelPartialConfirm() } }
                )
            ) {
                Button(L.s("remove_from_phone_partial_continue"), role: .destructive) {
                    guard let service else { return }
                    controller.confirmPartialRemoval(
                        service: service,
                        onEntitlementBlocked: onEntitlementBlocked,
                        onRemoved: onRemoved
                    )
                }
                Button(L.s("batch_cancel_action"), role: .cancel) {
                    controller.cancelPartialConfirm()
                }
            } message: {
                if let plan = controller.pendingPartialPlan {
                    Text(
                        L.f(
                            "remove_from_phone_partial_body",
                            plan.skippedMissingCount,
                            plan.verifiedCandidates.count,
                            ViewerPresentationProjection.formatBytes(plan.totalEstimatedBytes)
                        )
                    )
                }
            }
    }
}

