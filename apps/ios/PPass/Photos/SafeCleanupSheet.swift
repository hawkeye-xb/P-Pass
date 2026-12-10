import PPassCore
import SwiftUI
import UIKit

/// 真渲染布局边界键（仅上报各真实渲染 `Text` 节点的屏幕坐标矩形，绝不经 PreferenceKey 传递文案字符串）。
struct SafeCleanupTextFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, rhs in rhs })
    }
}

private extension View {
    func measureCleanupFrame(_ id: String) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: SafeCleanupTextFramePreferenceKey.self,
                    value: [id: proxy.frame(in: .global)]
                )
            }
        )
    }
}

/// 安全释放空间字节格式化辅助。
enum SafeCleanupFormat {
    static func bytesText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}

/// 确认页与结果页必须同时呈现的两条核心提示卡片（`INV-M3-9`）：
/// 1) iCloud 照片同步提示（包含云端优化项时使用高显眼警告配色与文案）；
/// 2) 30 天「最近删除」预期提示。
struct SafeCleanupNoticesCard: View {
    let presentation: SafeCleanupNoticePresentation
    let cloudItemCount: Int

    init(hasCloudOptimizedItems: Bool, cloudItemCount: Int = 0) {
        self.presentation = SafeCleanupEntryProjection.noticePresentation(hasCloudOptimizedItems: hasCloudOptimizedItems)
        self.cloudItemCount = max(cloudItemCount, hasCloudOptimizedItems ? 1 : 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            iCloudNoticeCard
            recentlyDeletedCard
        }
    }

    private var iCloudNoticeCard: some View {
        let highWarning = presentation.cloudNoticeSeverity == .highVisibilityWarning
        let titleText = highWarning
            ? L.f("ios_cleanup_notice_icloud_warning_title", cloudItemCount)
            : L.s("ios_cleanup_notice_icloud_standard_title")
        let bodyText = highWarning
            ? L.s("ios_cleanup_notice_icloud_warning_body")
            : L.s("ios_cleanup_notice_icloud_standard_body")
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: highWarning ? "exclamationmark.icloud.fill" : "icloud")
                .font(PPFont.cardTitle)
                .foregroundStyle(highWarning ? PPColor.act : PPColor.waiting)
            VStack(alignment: .leading, spacing: 4) {
                Text(titleText)
                    .font(PPFont.cardTitle)
                    .foregroundStyle(highWarning ? PPColor.act : PPColor.ink)
                    .measureCleanupFrame("icloudTitle")
                Text(bodyText)
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink60)
                    .fixedSize(horizontal: false, vertical: true)
                    .measureCleanupFrame("icloudBody")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(highWarning ? PPColor.actBg : PPColor.waitingBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(highWarning ? PPColor.act : PPColor.waiting, lineWidth: highWarning ? 1.5 : 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("safeCleanupICloudNotice")
    }

    private var recentlyDeletedCard: some View {
        let titleText = L.s("ios_cleanup_notice_recently_deleted_title")
        let bodyText = L.s("ios_cleanup_notice_recently_deleted_body")
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "trash")
                .font(PPFont.cardTitle)
                .foregroundStyle(PPColor.safe)
            VStack(alignment: .leading, spacing: 4) {
                Text(titleText)
                    .font(PPFont.cardTitle)
                    .foregroundStyle(PPColor.ink)
                    .measureCleanupFrame("recentlyDeletedTitle")
                Text(bodyText)
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink60)
                    .fixedSize(horizontal: false, vertical: true)
                    .measureCleanupFrame("recentlyDeletedBody")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PPColor.safeBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(PPColor.safe, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("safeCleanupRecentlyDeletedNotice")
    }
}

/// 授权目录（`folder:*`）只读摘要条（不参与释放空间，不提供删除触发器）。
struct SafeCleanupFolderReadOnlyBanner: View {
    var body: some View {
        let text = L.s("ios_cleanup_folder_album_readonly")
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "folder")
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink60)
            Text(text)
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink60)
                .fixedSize(horizontal: false, vertical: true)
                .measureCleanupFrame("folderReadOnlyBanner")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, PPUI.Layout.photosGutter)
        .padding(.vertical, 8)
        .background(PPColor.linen)
        .accessibilityIdentifier("safeCleanupFolderReadOnlyBanner")
    }
}

/// 相册详情页顶部内联入口条（仅在「我的相册」本机系统相册可见，共享相册或他机相册完全隐藏）。
struct SafeCleanupAlbumInlineBanner: View {
    let entryState: SafeCleanupEntryState
    let onTapCleanup: () -> Void
    var onRetryCapability: () -> Void = {}

    var body: some View {
        switch entryState {
        case .hidden:
            EmptyView()
        case .disabledPendingCapability(let estimatedBytes):
            Button(action: onRetryCapability) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.clockwise")
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink40)
                    Text(
                        estimatedBytes > 0
                            ? "\(L.s("ios_cleanup_pending_capability_hint")) · \(L.f("ios_cleanup_entry_estimate", SafeCleanupFormat.bytesText(estimatedBytes)))"
                            : L.s("ios_cleanup_pending_capability_hint")
                    )
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink40)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, PPUI.Layout.photosGutter)
                .padding(.vertical, 8)
                .background(PPColor.linen)
                .overlay(Rectangle().fill(PPColor.divider).frame(height: 1), alignment: .bottom)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("safeCleanupAlbumPendingHint")
        case .disabledUpgradeDesktop:
            disabledRow(icon: "arrow.up.circle", text: L.s("ios_cleanup_upgrade_desktop_hint"))
        case .disabledOffline:
            disabledRow(icon: "wifi.slash", text: L.s("ios_cleanup_offline_hint"))
        case .enabled:
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L.s("ios_cleanup_entry_title"))
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink)
                    Text(L.s("ios_cleanup_entry_inline_action"))
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink40)
                }
                Spacer(minLength: 8)
                Button(action: onTapCleanup) {
                    Text(L.s("ios_cleanup_entry_inline_action"))
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.paper)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(PPColor.ink))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("safeCleanupAlbumActionButton")
            }
            .padding(.horizontal, PPUI.Layout.photosGutter)
            .padding(.vertical, 10)
            .background(PPColor.linen)
            .overlay(Rectangle().fill(PPColor.divider).frame(height: 1), alignment: .bottom)
        }
    }

    private func disabledRow(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink40)
            Text(text)
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink40)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, PPUI.Layout.photosGutter)
        .padding(.vertical, 8)
        .background(PPColor.linen)
        .overlay(Rectangle().fill(PPColor.divider).frame(height: 1), alignment: .bottom)
    }
}

/// 待清理缩略图单卡（支持逐项勾选切换、明显收藏角标及实况/云端状态角标）。
struct SafeCleanupPreviewTile: View {
    let candidate: SafeCleanupCandidate
    let isSelected: Bool
    let loadThumbnail: (SafeCleanupCandidate) async -> UIImage?
    let onToggle: () -> Void

    @State private var image: UIImage?

    var body: some View {
        Button(action: onToggle) {
            ZStack {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .background(PPColor.linen)
                    .overlay {
                        if let image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Image(systemName: "photo")
                                .font(PPFont.cardTitle)
                                .foregroundStyle(PPColor.ink40)
                        }
                    }
                    .clipped()
                    .opacity(isSelected ? 1.0 : 0.45)

                VStack {
                    HStack {
                        Spacer()
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(PPFont.cardTitle)
                            .foregroundStyle(isSelected ? PPColor.ink : PPColor.ink40)
                            .padding(4)
                            .background(Circle().fill(PPColor.paper))
                            .padding(5)
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        if candidate.isFavorite {
                            Image(systemName: "heart.fill")
                                .font(PPFont.footnote)
                                .foregroundStyle(PPColor.waiting)
                                .padding(4)
                                .background(Circle().fill(PPColor.waitingBg))
                                .overlay(Circle().stroke(PPColor.waiting, lineWidth: 1))
                                .accessibilityIdentifier("safeCleanupTileFavorite_\(candidate.localIdentifier)")
                        }
                        Spacer()
                        if candidate.isLivePhoto || !candidate.locallyAvailable {
                            HStack(spacing: 3) {
                                if candidate.isLivePhoto {
                                    Image(systemName: "livephoto")
                                        .font(PPFont.footnote)
                                        .foregroundStyle(PPColor.ink)
                                }
                                if !candidate.locallyAvailable {
                                    Image(systemName: "icloud")
                                        .font(PPFont.footnote)
                                        .foregroundStyle(PPColor.act)
                                }
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(PPColor.paper))
                        }
                    }
                    .padding(5)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("safeCleanupTile_\(candidate.localIdentifier)")
        .task(id: candidate.localIdentifier) {
            image = await loadThumbnail(candidate)
        }
    }
}

/// 预览/确认页纯展示主体（与状态管理拆分，便于无 PhotoKit 真渲染单测验证每条文案、缩略图网格与交互勾选）。
struct SafeCleanupConfirmationContent: View {
    let scopeTitle: String
    let snapshot: SafeCleanupScanSnapshot
    @Binding var options: CleanupFilterOptions
    @Binding var deselectedIds: Set<String>
    let canExecute: Bool
    let loadThumbnail: (SafeCleanupCandidate) async -> UIImage?
    let onStartCleanup: ([SafeCleanupCandidate]) -> Void

    private var selectedCandidates: [SafeCleanupCandidate] {
        snapshot.filterResult.eligible.filter { !deselectedIds.contains($0.localIdentifier) }
    }

    private var selectedEstimatedBytes: Int64 {
        selectedCandidates.reduce(0) { $0 + $1.estimatedBytes }
    }

    private var selectedCloudCount: Int {
        selectedCandidates.filter { !$0.locallyAvailable }.count
    }

    private var selectedFavoriteCount: Int {
        selectedCandidates.filter(\.isFavorite).count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryCard
                filterCard
                if !snapshot.filterResult.eligible.isEmpty {
                    previewGridSection
                }
                if selectedFavoriteCount > 0 {
                    favoriteIncludedBadge
                }
                if snapshot.filterResult.totalExcludedCount > 0 {
                    excludedCard
                }
                if let folderSummary = snapshot.folderSummary, folderSummary.folderCount > 0 {
                    folderSummaryCard(folderSummary)
                }
                SafeCleanupNoticesCard(
                    hasCloudOptimizedItems: selectedCloudCount > 0,
                    cloudItemCount: selectedCloudCount
                )
                actionArea
            }
            .padding(.horizontal, PPUI.Layout.photosGutter)
            .padding(.vertical, 14)
        }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(scopeTitle)
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink40)
            Text(L.s("ios_cleanup_summary_card_title"))
                .font(PPFont.cardTitle)
                .foregroundStyle(PPColor.ink)
            Text(
                L.f(
                    "ios_cleanup_summary_counts",
                    selectedCandidates.count,
                    SafeCleanupFormat.bytesText(selectedEstimatedBytes)
                )
            )
            .font(PPFont.serif(24, .regular, relativeTo: .title3))
            .foregroundStyle(PPColor.ink)
            .measureCleanupFrame("summaryCounts")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PPColor.linen))
    }

    private var filterCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L.s("ios_cleanup_window_label"))
                .font(PPFont.cardTitle)
                .foregroundStyle(PPColor.ink)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(CleanupProtectionWindow.allCases, id: \.self) { window in
                        let selected = options.protectionWindow == window
                        let title = windowTitle(window)
                        Button {
                            options.protectionWindow = window
                        } label: {
                            Text(title)
                                .font(PPFont.footnote)
                                .foregroundStyle(selected ? PPColor.paper : PPColor.ink)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule().fill(selected ? PPColor.ink : PPColor.paper)
                                )
                                .overlay(
                                    Capsule().stroke(selected ? PPColor.ink : PPColor.borderStrong, lineWidth: 1)
                                )
                                .measureCleanupFrame("window_\(window.rawValue)")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Toggle(isOn: $options.includeFavorites) {
                Text(L.s("ios_cleanup_include_favorites_toggle"))
                    .font(PPFont.cardBody)
                    .foregroundStyle(PPColor.ink)
            }
            .tint(PPColor.ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PPColor.linen))
    }

    private var previewGridSection: some View {
        let eligible = snapshot.filterResult.eligible
        let allSelected = selectedCandidates.count == eligible.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L.f("ios_cleanup_grid_selected_header", selectedCandidates.count, eligible.count))
                    .font(PPFont.cardTitle)
                    .foregroundStyle(PPColor.ink)
                    .measureCleanupFrame("gridHeader")
                Spacer(minLength: 8)
                Button {
                    if allSelected {
                        deselectedIds.formUnion(eligible.map(\.localIdentifier))
                    } else {
                        deselectedIds.subtract(eligible.map(\.localIdentifier))
                    }
                } label: {
                    Text(allSelected ? L.s("ios_cleanup_grid_deselect_all") : L.s("ios_cleanup_grid_select_all"))
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(PPColor.paper))
                        .overlay(Capsule().stroke(PPColor.borderStrong, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("safeCleanupGridToggleAll")
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 4)], spacing: 4) {
                ForEach(eligible, id: \.localIdentifier) { candidate in
                    let isSelected = !deselectedIds.contains(candidate.localIdentifier)
                    SafeCleanupPreviewTile(
                        candidate: candidate,
                        isSelected: isSelected,
                        loadThumbnail: loadThumbnail
                    ) {
                        if deselectedIds.contains(candidate.localIdentifier) {
                            deselectedIds.remove(candidate.localIdentifier)
                        } else {
                            deselectedIds.insert(candidate.localIdentifier)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PPColor.linen))
    }

    private var favoriteIncludedBadge: some View {
        let badgeText = L.f("ios_cleanup_favorites_badge", selectedFavoriteCount)
        return HStack(spacing: 8) {
            Image(systemName: "heart.fill")
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.waiting)
            Text(badgeText)
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink)
                .measureCleanupFrame("favoritesBadge")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PPColor.waitingBg))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(PPColor.waiting, lineWidth: 1))
        .accessibilityIdentifier("safeCleanupFavoritesBadge")
    }

    private var excludedCard: some View {
        let r = snapshot.filterResult
        return VStack(alignment: .leading, spacing: 6) {
            Text(L.s("ios_cleanup_excluded_heading"))
                .font(PPFont.cardTitle)
                .foregroundStyle(PPColor.ink)
            if r.excludedByTimeWindowCount > 0 {
                excludedLine(L.f("ios_cleanup_excluded_time", r.excludedByTimeWindowCount))
            }
            if r.excludedByFavoriteCount > 0 {
                excludedLine(L.f("ios_cleanup_excluded_favorites", r.excludedByFavoriteCount))
            }
            if r.excludedByIncompleteLivePhotoCount > 0 {
                excludedLine(L.f("ios_cleanup_excluded_live_incomplete", r.excludedByIncompleteLivePhotoCount))
            }
            if r.excludedByCannotDeleteCount > 0 {
                excludedLine(L.f("ios_cleanup_excluded_cannot_delete", r.excludedByCannotDeleteCount))
            }
            if r.excludedByUnconfirmedOrMissingCount > 0 {
                excludedLine(L.f("ios_cleanup_excluded_unconfirmed", r.excludedByUnconfirmedOrMissingCount))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PPColor.linen))
    }

    private func excludedLine(_ text: String) -> some View {
        Text(text)
            .font(PPFont.footnote)
            .foregroundStyle(PPColor.ink60)
    }

    private func folderSummaryCard(_ summary: FolderCleanupSummary) -> some View {
        let hintText = L.f("ios_cleanup_folder_readonly_hint", summary.folderCount, summary.backedUpCount)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "folder")
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink60)
            Text(hintText)
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink60)
                .fixedSize(horizontal: false, vertical: true)
                .measureCleanupFrame("folderSummary")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PPColor.linen))
    }

    @ViewBuilder
    private var actionArea: some View {
        if snapshot.eligibleCount == 0 {
            Text(L.s("ios_cleanup_empty_eligible"))
                .font(PPFont.cardBody)
                .foregroundStyle(PPColor.ink40)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 8)
                .measureCleanupFrame("emptyEligible")
        } else if selectedCandidates.isEmpty {
            VStack(spacing: 8) {
                Text(L.s("ios_cleanup_none_selected_hint"))
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.waiting)
                    .frame(maxWidth: .infinity, alignment: .center)
                PPButton(
                    title: L.f("ios_cleanup_confirm_action", SafeCleanupFormat.bytesText(0)),
                    enabled: false
                ) {}
            }
        } else {
            let candidatesToDelete = selectedCandidates
            PPButton(
                title: L.f("ios_cleanup_confirm_action", SafeCleanupFormat.bytesText(selectedEstimatedBytes)),
                enabled: canExecute
            ) {
                onStartCleanup(candidatesToDelete)
            }
        }
    }

    private func windowTitle(_ window: CleanupProtectionWindow) -> String {
        switch window {
        case .days7: return L.s("ios_cleanup_window_7d")
        case .days30: return L.s("ios_cleanup_window_30d")
        case .days90: return L.s("ios_cleanup_window_90d")
        case .all: return L.s("ios_cleanup_window_all")
        }
    }
}

/// 结果页纯展示主体（包含已释放统计、跳过/版本变化提示与两条必现核心提示）。
struct SafeCleanupResultContent: View {
    let result: SafeCleanupExecutionResult
    let onDone: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: result.cancelledMidWay ? "checkmark.circle" : "checkmark.circle.fill")
                        .font(PPFont.cardTitle)
                        .foregroundStyle(PPColor.safe)
                    let titleText = result.cancelledMidWay
                        ? L.s("ios_cleanup_result_partial_cancelled_title")
                        : L.s("ios_cleanup_result_title")
                    let summaryText = L.f(
                        "ios_cleanup_result_summary",
                        result.deletedCount,
                        SafeCleanupFormat.bytesText(result.freedBytes)
                    )
                    Text(titleText)
                        .font(PPFont.serif(22, .regular, relativeTo: .title3))
                        .foregroundStyle(PPColor.ink)
                        .measureCleanupFrame("resultTitle")
                    Text(summaryText)
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink60)
                        .measureCleanupFrame("resultSummary")
                    if result.cancelledMidWay {
                        Text(
                            L.f(
                                "ios_cleanup_result_cancelled_note",
                                result.committedBatches,
                                result.totalBatches
                            )
                        )
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.waiting)
                    }
                    let totalSkipped = result.skippedMissingCount + result.skippedCannotDeleteCount
                    if totalSkipped > 0 {
                        Text(L.f("ios_cleanup_result_skipped_note", totalSkipped))
                            .font(PPFont.footnote)
                            .foregroundStyle(PPColor.ink40)
                    }
                    if result.skippedVersionChangedCount > 0 {
                        Text(L.f("ios_cleanup_result_version_changed_note", result.skippedVersionChangedCount))
                            .font(PPFont.footnote)
                            .foregroundStyle(PPColor.waiting)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PPColor.linen))

                SafeCleanupNoticesCard(
                    hasCloudOptimizedItems: result.includesCloudOptimizedItems,
                    cloudItemCount: result.includesCloudOptimizedItems ? 1 : 0
                )

                PPButton(title: L.s("ios_cleanup_done_button")) {
                    onDone()
                }
            }
            .padding(.horizontal, PPUI.Layout.photosGutter)
            .padding(.vertical, 14)
        }
    }
}

/// Fail-Closed 错误页展示主体（含第 1..k 批已落账、第 k+1 批失败时的已完成统计与必要提示）。
struct SafeCleanupErrorContent: View {
    let message: String
    let partialCompleted: SafeCleanupExecutionResult?
    let onRetry: () -> Void
    let onClose: () -> Void

    init(
        message: String,
        partialCompleted: SafeCleanupExecutionResult? = nil,
        onRetry: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.message = message
        self.partialCompleted = partialCompleted
        self.onRetry = onRetry
        self.onClose = onClose
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(PPFont.cardTitle)
                        .foregroundStyle(PPColor.act)
                    Text(partialCompleted != nil ? L.s("ios_cleanup_error_partial_title") : L.s("ios_cleanup_error_title"))
                        .font(PPFont.cardTitle)
                        .foregroundStyle(PPColor.act)
                        .measureCleanupFrame("errorTitle")
                    Text(message)
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink60)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PPColor.actBg))

                if let partial = partialCompleted, partial.deletedCount > 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(
                            L.f(
                                "ios_cleanup_partial_error_completed",
                                partial.deletedCount,
                                SafeCleanupFormat.bytesText(partial.freedBytes)
                            )
                        )
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .measureCleanupFrame("partialErrorCompleted")
                        if partial.skippedVersionChangedCount > 0 {
                            Text(L.f("ios_cleanup_result_version_changed_note", partial.skippedVersionChangedCount))
                                .font(PPFont.footnote)
                                .foregroundStyle(PPColor.waiting)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PPColor.waitingBg))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(PPColor.waiting, lineWidth: 1))

                    SafeCleanupNoticesCard(
                        hasCloudOptimizedItems: partial.includesCloudOptimizedItems,
                        cloudItemCount: partial.includesCloudOptimizedItems ? 1 : 0
                    )
                }

                PPButton(title: L.s("ios_cleanup_retry_button")) {
                    onRetry()
                }
                Button {
                    onClose()
                } label: {
                    Text(L.s("ios_cleanup_close_button"))
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(PPColor.paper))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(PPColor.borderStrong, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, PPUI.Layout.photosGutter)
            .padding(.vertical, 14)
        }
    }
}

/// 手机端安全释放空间独立交互 sheet（严格串行校验 + Fail-Closed + 系统回收站分批删除 + 任务生命周期取消管控）。
struct SafeCleanupSheet: View {
    enum Stage: Equatable {
        case loading
        case photoAccessRequired
        case preview(SafeCleanupScanSnapshot)
        case verifying
        case deleting(SafeCleanupBatchProgress)
        case result(SafeCleanupExecutionResult)
        case failed(String, SafeCleanupExecutionResult?)
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var app: AppModel

    let scope: SafeCleanupScope
    let scopeTitle: String

    @State private var options = CleanupFilterOptions(protectionWindow: .days30, includeFavorites: false)
    @State private var deselectedIds: Set<String> = []
    @State private var stage: Stage = .loading
    @State private var pendingPartialPlan: SafeCleanupVerifiedPlan?
    @State private var showPartialConfirm = false
    @State private var activeTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Group {
                switch stage {
                case .loading:
                    loadingView(status: L.s("ios_cleanup_scanning"), subtitle: nil)
                case .photoAccessRequired:
                    photoAccessView
                case .preview(let snapshot):
                    SafeCleanupConfirmationContent(
                        scopeTitle: scopeTitle,
                        snapshot: snapshot,
                        options: $options,
                        deselectedIds: $deselectedIds,
                        canExecute: app.safeCleanupEntryState.isActionable,
                        loadThumbnail: { candidate in
                            await app.backend.safeCleanup.thumbnail(for: candidate, targetPx: 220)
                        }
                    ) { selectedCandidates in
                        startTrackedTask {
                            await runVerifyAndDelete(candidates: selectedCandidates, fallbackSnapshot: snapshot)
                        }
                    }
                case .verifying:
                    loadingView(status: L.s("ios_cleanup_verifying_status"), subtitle: nil)
                case .deleting(let progress):
                    loadingView(
                        status: L.s("ios_cleanup_deleting_status"),
                        subtitle: L.f("ios_cleanup_batch_progress", progress.currentBatch, progress.totalBatches)
                    )
                case .result(let result):
                    SafeCleanupResultContent(result: result) {
                        cancelActiveWorkAndDismiss()
                    }
                    .onAppear {
                        app.scheduleCleanupReviewIfEligible(for: result, hadError: false)
                        app.refreshSafeCleanupSummary()
                    }
                case .failed(let message, let partialCompleted):
                    SafeCleanupErrorContent(
                        message: message,
                        partialCompleted: partialCompleted,
                        onRetry: {
                            startTrackedTask { await reloadScan() }
                        },
                        onClose: {
                            cancelActiveWorkAndDismiss()
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ppScreen()
            .navigationTitle(L.s("ios_cleanup_nav_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L.s("ios_cleanup_close_button")) {
                        cancelActiveWorkAndDismiss()
                    }
                    .foregroundStyle(PPColor.ink)
                }
            }
            .alert(L.s("ios_cleanup_partial_confirm_title"), isPresented: $showPartialConfirm) {
                Button(L.s("ios_cleanup_partial_continue"), role: .destructive) {
                    if let plan = pendingPartialPlan {
                        pendingPartialPlan = nil
                        startTrackedTask { await runDelete(plan: plan) }
                    }
                }
                Button(L.s("ios_cleanup_cancel_button"), role: .cancel) {
                    pendingPartialPlan = nil
                    startTrackedTask { await reloadScan() }
                }
            } message: {
                if let plan = pendingPartialPlan {
                    Text(
                        L.f(
                            "ios_cleanup_partial_confirm_body",
                            plan.skippedMissingCount,
                            plan.verifiedCandidates.count,
                            SafeCleanupFormat.bytesText(plan.totalEstimatedBytes)
                        )
                    )
                }
            }
        }
        .onAppear {
            if case .loading = stage, activeTask == nil {
                startTrackedTask { await reloadScan() }
            }
        }
        .onDisappear {
            activeTask?.cancel()
            activeTask = nil
            pendingPartialPlan = nil
        }
        .onChange(of: options) { _ in
            if case .preview = stage {
                startTrackedTask { await reloadScan() }
            }
        }
    }

    @MainActor
    private func startTrackedTask(_ operation: @escaping @MainActor () async -> Void) {
        activeTask?.cancel()
        activeTask = Task {
            await operation()
        }
    }

    @MainActor
    private func cancelActiveWorkAndDismiss() {
        activeTask?.cancel()
        activeTask = nil
        pendingPartialPlan = nil
        dismiss()
    }

    private var photoAccessView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L.s("ios_cleanup_photo_access_title"))
                    .font(PPFont.cardTitle)
                    .foregroundStyle(PPColor.ink)
                Text(L.s("ios_cleanup_photo_access_body"))
                    .font(PPFont.cardBody)
                    .foregroundStyle(PPColor.ink60)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PPColor.linen))

            PPButton(title: L.s("ios_cleanup_open_settings")) {
                app.openAppSettings()
            }
            Spacer()
        }
        .padding(.horizontal, PPUI.Layout.photosGutter)
        .padding(.vertical, 14)
    }

    private func loadingView(status: String, subtitle: String?) -> some View {
        VStack(spacing: 12) {
            Spacer()
            ProgressView()
                .tint(PPColor.ink)
            Text(status)
                .font(PPFont.cardBody)
                .foregroundStyle(PPColor.ink)
                .multilineTextAlignment(.center)
            if let subtitle {
                Text(subtitle)
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink60)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
        .padding(.horizontal, PPUI.Layout.photosGutter)
    }

    @MainActor
    private func reloadScan() async {
        stage = .loading
        if app.connection.status == .connected {
            await app.backend.safeCleanup.refreshDesktopCapability()
        }
        guard !Task.isCancelled else { return }
        let snapshot = await app.backend.safeCleanup.scan(scope: scope, options: options)
        guard !Task.isCancelled else { return }
        if snapshot.photoAccessDenied {
            stage = .photoAccessRequired
        } else {
            stage = .preview(snapshot)
        }
    }

    @MainActor
    private func runVerifyAndDelete(
        candidates: [SafeCleanupCandidate],
        fallbackSnapshot: SafeCleanupScanSnapshot
    ) async {
        guard !Task.isCancelled else { return }
        stage = .verifying
        do {
            let outcome = try await app.backend.safeCleanup.verify(candidates: candidates)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .nothingToDelete(let skipped):
                stage = .failed(L.f("ios_cleanup_error_nothing_verified", skipped), nil)
            case .readyToDelete(let plan):
                await runDelete(plan: plan)
            case .needsPartialConfirmation(let plan):
                pendingPartialPlan = plan
                showPartialConfirm = true
                stage = .preview(fallbackSnapshot)
            }
        } catch EntitlementGateError.readOnlyBlocked {
            app.refreshSafeCleanupSummary()
            guard !Task.isCancelled else { return }
            dismiss()
            app.presentBuyout(trigger: .expiredGate)
        } catch is CancellationError {
            return
        } catch let error as SafeCleanupError {
            guard !Task.isCancelled else { return }
            if case .roleForbidden = error {
                app.refresh()
            }
            stage = .failed(errorMessage(for: error), nil)
        } catch {
            guard !Task.isCancelled else { return }
            stage = .failed(L.s("ios_cleanup_error_timeout_or_connection"), nil)
        }
    }

    @MainActor
    private func runDelete(plan: SafeCleanupVerifiedPlan) async {
        guard !Task.isCancelled else { return }
        let totalCount = max(1, (plan.verifiedCandidates.count + SafeCleanupProto.deleteBatchMax - 1) / SafeCleanupProto.deleteBatchMax)
        stage = .deleting(SafeCleanupBatchProgress(currentBatch: 1, totalBatches: totalCount))
        do {
            let result = try await app.backend.safeCleanup.executeDeletion(plan: plan) { progress in
                Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    stage = .deleting(progress)
                }
            }
            app.refreshSafeCleanupSummary()
            guard !Task.isCancelled else { return }
            stage = .result(result)
        } catch EntitlementGateError.readOnlyBlocked {
            app.refreshSafeCleanupSummary()
            guard !Task.isCancelled else { return }
            dismiss()
            app.presentBuyout(trigger: .expiredGate)
        } catch is CancellationError {
            app.refreshSafeCleanupSummary()
            return
        } catch SafeCleanupError.partialDeletionFailed(let completed, let reason) {
            app.scheduleCleanupReviewIfEligible(for: completed, hadError: true)
            app.refreshSafeCleanupSummary()
            guard !Task.isCancelled else { return }
            let resolved = reason.isEmpty ? L.s("ios_cleanup_error_timeout_or_connection") : reason
            stage = .failed(resolved, completed)
        } catch let error as SafeCleanupError {
            app.refreshSafeCleanupSummary()
            guard !Task.isCancelled else { return }
            if case .roleForbidden = error {
                app.refresh()
            }
            stage = .failed(errorMessage(for: error), nil)
        } catch {
            app.refreshSafeCleanupSummary()
            guard !Task.isCancelled else { return }
            stage = .failed(L.s("ios_cleanup_error_timeout_or_connection"), nil)
        }
    }

    private func errorMessage(for error: SafeCleanupError) -> String {
        switch error {
        case .desktopLacksCapability, .desktopOutdated:
            return L.s("ios_cleanup_error_upgrade")
        case .roleForbidden:
            return L.s("ios_cleanup_error_role_forbidden")
        case .notPaired:
            return L.s("ios_cleanup_error_not_paired")
        case .libraryUnavailable:
            return L.s("ios_cleanup_error_library_unavailable")
        case .photoLibraryPermissionDenied:
            return L.s("ios_cleanup_photo_access_body")
        case .partialDeletionFailed(_, let reason):
            return reason.isEmpty ? L.s("ios_cleanup_error_timeout_or_connection") : reason
        case .timedOut, .disconnected, .invalidRequest, .invalidReply, .transportFailed, .phoneOutdated, .deletionFailed:
            return L.s("ios_cleanup_error_timeout_or_connection")
        }
    }
}
