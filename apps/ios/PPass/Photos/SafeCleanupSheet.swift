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
        L.byteCount(max(0, bytes))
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

/// 克制脚注（收敛 30 天「最近删除」与 iCloud 同步说明，绝不使用大块彩色/绿色描边警示卡）。
struct SafeCleanupFootnote: View {
    var body: some View {
        Text(L.s("ios_cleanup_footnote_summary"))
            .font(PPFont.footnote)
            .foregroundStyle(PPColor.ink40)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .measureCleanupFrame("cleanupFootnote")
            .accessibilityIdentifier("safeCleanupFootnote")
    }
}

/// 待清理缩略图单卡（用于二级清单页，支持逐项勾选切换及收藏/实况/云端角标）。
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
                        SelectBadge(selected: isSelected)
                            .padding(6)
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        if candidate.isFavorite {
                            Image(systemName: "heart.fill")
                                .font(PPFont.iconBadge)
                                .foregroundStyle(PPColor.paper)
                                .padding(4)
                                .background(PPColor.surfaceDark.opacity(0.68), in: Circle())
                                .accessibilityIdentifier("safeCleanupTileFavorite_\(candidate.localIdentifier)")
                        }
                        Spacer()
                        if candidate.isLivePhoto || !candidate.locallyAvailable {
                            HStack(spacing: 3) {
                                if candidate.isLivePhoto {
                                    Image(systemName: "livephoto")
                                        .font(PPFont.iconBadge)
                                }
                                if !candidate.locallyAvailable {
                                    Image(systemName: "icloud")
                                        .font(PPFont.iconBadge)
                                }
                            }
                            .foregroundStyle(PPColor.paper)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(PPColor.surfaceDark.opacity(0.68), in: Capsule())
                        }
                    }
                    .padding(6)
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

/// 二级可点入待释放照片清单（保留逐张取消勾选与全选/全不选，返回主页后大数字与底部按钮 0ms 同步更新）。
struct SafeCleanupReviewListView: View {
    let eligible: [SafeCleanupCandidate]
    @Binding var deselectedIds: Set<String>
    let loadThumbnail: (SafeCleanupCandidate) async -> UIImage?
    var onVisibilityChange: ((Bool) -> Void)? = nil

    private var selectedCandidates: [SafeCleanupCandidate] {
        eligible.filter { !deselectedIds.contains($0.localIdentifier) }
    }

    private var selectedEstimatedBytes: Int64 {
        selectedCandidates.reduce(0) { $0 + $1.estimatedBytes }
    }

    private var allSelected: Bool {
        !eligible.isEmpty && selectedCandidates.count == eligible.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(
                    L.f(
                        "ios_cleanup_grid_selected_header",
                        selectedCandidates.count,
                        eligible.count,
                        SafeCleanupFormat.bytesText(selectedEstimatedBytes)
                    )
                )
                .font(PPFont.subheadline)
                .foregroundStyle(PPColor.ink60)
                .measureCleanupFrame("gridHeader")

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
            .padding(.horizontal, PPUI.Layout.photosGutter)
            .padding(.vertical, 14)
        }
        .ppScreen()
        .ppNavBar()
        .navigationTitle(L.s("ios_cleanup_review_list_title"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { onVisibilityChange?(true) }
        .onDisappear { onVisibilityChange?(false) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if allSelected {
                        deselectedIds.formUnion(eligible.map(\.localIdentifier))
                    } else {
                        deselectedIds.subtract(eligible.map(\.localIdentifier))
                    }
                } label: {
                    Text(allSelected ? L.s("ios_cleanup_grid_deselect_all") : L.s("ios_cleanup_grid_select_all"))
                        .font(PPFont.subheadline)
                        .foregroundStyle(PPColor.ink)
                }
                .accessibilityIdentifier("safeCleanupGridToggleAll")
            }
        }
    }
}

/// 释放空间主预览内容（L4 薄 UI 投影：原生 `List(.insetGrouped)` 节奏 + 收敛结论卡 + 原生分段控件 + 原生清单入口 + 克制脚注 + 吸底主按钮）。
struct SafeCleanupConfirmationContent: View {
    let scopeTitle: String
    let snapshot: SafeCleanupScanSnapshot
    @Binding var options: CleanupFilterOptions
    @Binding var deselectedIds: Set<String>
    let canExecute: Bool
    let loadThumbnail: (SafeCleanupCandidate) async -> UIImage?
    var onReviewListVisibilityChange: ((Bool) -> Void)? = nil
    let onStartCleanup: ([SafeCleanupCandidate]) -> Void

    private var selectedCandidates: [SafeCleanupCandidate] {
        snapshot.filterResult.eligible.filter { !deselectedIds.contains($0.localIdentifier) }
    }

    private var selectedEstimatedBytes: Int64 {
        selectedCandidates.reduce(0) { $0 + $1.estimatedBytes }
    }

    private var protectedByFilterCount: Int {
        snapshot.filterResult.excludedByTimeWindowCount + snapshot.filterResult.excludedByFavoriteCount
    }

    private var protectFavoritesBinding: Binding<Bool> {
        Binding(
            get: { !options.includeFavorites },
            set: { options.includeFavorites = !$0 }
        )
    }

    var body: some View {
        List {
            // 分组 1：顶部结论卡（单数字 + 1 行精简副文，绝不重复念容量）
            Section {
                heroConclusionContent
            }
            .ppTinted(PPUI.Surface.settingsCard)

            // 分组 2：释放范围（原生分段控件置暖纸底面，清晰分界）
            Section {
                Picker(L.s("ios_cleanup_window_label"), selection: $options.protectionWindow) {
                    ForEach(CleanupProtectionWindow.displayOrder, id: \.self) { window in
                        Text(windowTitle(window)).tag(window)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                .accessibilityIdentifier("safeCleanupWindowPicker")
                .measureCleanupFrame("windowPicker")
            } header: {
                Text(L.s("ios_cleanup_window_label"))
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink40)
                    .textCase(nil)
                    .measureCleanupFrame("rangeLabel")
            }

            // 分组 3：保护个人收藏 + 二级清单原生入口行 + Section Footer 脚注
            Section {
                Toggle(isOn: protectFavoritesBinding) {
                    Text(L.s("ios_cleanup_protect_favorites_toggle"))
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink)
                }
                .tint(PPColor.safe)
                .accessibilityIdentifier("safeCleanupProtectFavoritesToggle")

                if snapshot.eligibleCount > 0 {
                    reviewListEntryRow
                }
            } footer: {
                footnotesArea
            }
            .ppTinted(PPUI.Surface.settingsCard)
        }
        .listStyle(.insetGrouped)
        .ppList()
        .ppCardSpacing()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            stickyBottomActionBar
        }
    }

    /// 顶部结论卡：三态统一使用 `PPFont.title3`（24pt）与一致最小高度，确保切换范围时 0 抖动。
    private var heroConclusionContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !scopeTitle.isEmpty && scopeTitle != L.s("ios_cleanup_nav_title") {
                Text(scopeTitle)
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink40)
            }
            if snapshot.eligibleCount == 0 {
                Text(L.s("ios_cleanup_empty_title"))
                    .font(PPFont.title3)
                    .foregroundStyle(PPColor.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .measureCleanupFrame("heroHeadline")
                Text(
                    protectedByFilterCount > 0
                        ? L.f("ios_cleanup_empty_filtered_hint", protectedByFilterCount)
                        : L.s("ios_cleanup_empty_hint")
                )
                .font(PPFont.subheadline)
                .foregroundStyle(PPColor.ink60)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                .measureCleanupFrame("heroExplanation")
            } else if selectedCandidates.isEmpty {
                Text(L.s("ios_cleanup_none_selected_title"))
                    .font(PPFont.title3)
                    .foregroundStyle(PPColor.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .measureCleanupFrame("heroHeadline")
                Text(L.s("ios_cleanup_none_selected_hint"))
                    .font(PPFont.subheadline)
                    .foregroundStyle(PPColor.ink60)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                    .measureCleanupFrame("heroExplanation")
            } else {
                let bytesText = SafeCleanupFormat.bytesText(selectedEstimatedBytes)
                Text(bytesText)
                    .font(PPFont.title3)
                    .foregroundStyle(PPColor.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .measureCleanupFrame("heroNumber")
                Text(L.f("ios_cleanup_hero_subtitle", selectedCandidates.count))
                    .font(PPFont.subheadline)
                    .foregroundStyle(PPColor.ink60)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                    .measureCleanupFrame("heroSubtitle")
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .measureCleanupFrame("heroCard")
        .accessibilityIdentifier("safeCleanupHeroCard")
    }

    /// 二级可点入清单原生入口行（`NavigationLink` 自带系统右箭头）。
    private var reviewListEntryRow: some View {
        let eligible = snapshot.filterResult.eligible
        let entryText = selectedCandidates.count == eligible.count
            ? L.f("ios_cleanup_review_list_entry", selectedCandidates.count)
            : L.f("ios_cleanup_review_list_entry_partial", selectedCandidates.count, eligible.count)
        return NavigationLink {
            SafeCleanupReviewListView(
                eligible: eligible,
                deselectedIds: $deselectedIds,
                loadThumbnail: loadThumbnail,
                onVisibilityChange: onReviewListVisibilityChange
            )
        } label: {
            Text(entryText)
                .font(PPFont.cardBody)
                .foregroundStyle(PPColor.ink)
                .measureCleanupFrame("reviewListEntry")
        }
        .accessibilityIdentifier("safeCleanupReviewListEntry")
    }

    /// Section Footer 脚注区（简洁克制，明示每批复核口径与弹窗期间外部变动边界）。
    private var footnotesArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            SafeCleanupFootnote()
            Text(L.s("ios_cleanup_footnote_window_boundary"))
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink40)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .measureCleanupFrame("cleanupWindowBoundaryFootnote")
                .accessibilityIdentifier("safeCleanupWindowBoundaryFootnote")
            if snapshot.filterResult.excludedByIncompleteLivePhotoCount > 0 {
                Text(L.f("ios_cleanup_excluded_live_incomplete", snapshot.filterResult.excludedByIncompleteLivePhotoCount))
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink40)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let folderSummary = snapshot.folderSummary, folderSummary.folderCount > 0 {
                Text(L.f("ios_cleanup_folder_readonly_hint", folderSummary.folderCount, folderSummary.backedUpCount))
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink40)
                    .fixedSize(horizontal: false, vertical: true)
                    .measureCleanupFrame("folderSummary")
            }
        }
        .padding(.top, 4)
    }

    /// 底部吸底固定墨黑主按钮（直接标明可释放容量）。
    private var stickyBottomActionBar: some View {
        let candidatesToDelete = selectedCandidates
        let hasSelection = !candidatesToDelete.isEmpty
        let title = hasSelection
            ? L.f("ios_cleanup_confirm_action", SafeCleanupFormat.bytesText(selectedEstimatedBytes))
            : L.s("ios_cleanup_empty_title")
        return VStack(spacing: 0) {
            PPDivider()
            PPButton(
                title: title,
                kind: .main,
                enabled: canExecute && hasSelection
            ) {
                onStartCleanup(candidatesToDelete)
            }
            .accessibilityIdentifier("safeCleanupPrimaryActionButton")
            .padding(.horizontal, PPUI.Layout.photosGutter)
            .padding(.vertical, 12)
        }
        .background(PPColor.paper.ignoresSafeArea(edges: .bottom))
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

/// 结果页纯展示主体（仅 `deletedCount > 0` 进入：居中清爽构图；中途取消用中性图标，绝不打绿勾装全部成功）。
struct SafeCleanupResultContent: View {
    let result: SafeCleanupExecutionResult
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            VStack(spacing: 12) {
                let usesNeutralIcon = result.cancelledMidWay || result.ledgerCommitFailed
                Image(systemName: usesNeutralIcon ? "info.circle" : "checkmark.circle.fill")
                    .font(PPFont.largeTitle)
                    .foregroundStyle(usesNeutralIcon ? PPColor.ink60 : PPColor.safe)
                    .accessibilityHidden(true)

                let bytesText = SafeCleanupFormat.bytesText(result.freedBytes)
                let titleText = result.cancelledMidWay
                    ? L.f("ios_cleanup_result_partial_cancelled_title", result.systemDeletedCount)
                    : L.f("ios_cleanup_result_title", bytesText)
                let summaryText = result.cancelledMidWay
                    ? L.f("ios_cleanup_result_partial_cancelled_summary", bytesText)
                    : L.f("ios_cleanup_result_summary", result.systemDeletedCount)

                Text(titleText)
                    .font(PPFont.title3)
                    .foregroundStyle(PPColor.ink)
                    .multilineTextAlignment(.center)
                    .measureCleanupFrame("resultTitle")

                Text(summaryText)
                    .font(PPFont.subheadline)
                    .foregroundStyle(PPColor.ink60)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .measureCleanupFrame("resultSummary")

                if result.ledgerCommitFailed {
                    Text(L.s("ios_cleanup_result_ledger_commit_failed_note"))
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.waiting)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("safeCleanupLedgerCommitFailedNote")
                }

                let totalSkipped = result.skippedMissingCount + result.skippedCannotDeleteCount
                if totalSkipped > 0 {
                    Text(L.f("ios_cleanup_result_skipped_note", totalSkipped))
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink40)
                        .multilineTextAlignment(.center)
                }
                if result.skippedVersionChangedCount > 0 {
                    Text(L.f("ios_cleanup_result_version_changed_note", result.skippedVersionChangedCount))
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.waiting)
                        .multilineTextAlignment(.center)
                }

                Text(L.s("ios_cleanup_footnote_summary"))
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink40)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                    .measureCleanupFrame("cleanupFootnote")
            }
            .padding(.horizontal, PPUI.Layout.photosGutter)

            Spacer(minLength: 24)

            PPButton(title: L.s("ios_cleanup_done_button")) {
                onDone()
            }
            .accessibilityIdentifier("safeCleanupDoneButton")
            .padding(.horizontal, PPUI.Layout.photosGutter)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Fail-Closed 错误页展示主体（含第 1..k 批已落账、第 k+1 批失败时的已完成统计与克制脚注）。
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
            VStack(alignment: .leading, spacing: PPUI.Layout.cardGap) {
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
                .padding(PPUI.Layout.photosGutter)
                .background(RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous).fill(PPColor.actBg))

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
                    .padding(PPUI.Layout.photosGutter)
                    .background(RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous).fill(PPColor.linen))

                    SafeCleanupFootnote()
                        .padding(.horizontal, 4)
                }

                PPButton(title: L.s("ios_cleanup_retry_button")) {
                    onRetry()
                }
                PPButton(title: L.s("ios_cleanup_close_button"), kind: .quiet) {
                    onClose()
                }
            }
            .padding(.horizontal, PPUI.Layout.photosGutter)
            .padding(.vertical, 14)
        }
    }
}

/// 释放页会话状态机（可脱离 SwiftUI 单测，严格执行 L1 进页一次批读 + L2 0ms 纯内存投影 + L3 仅最终提交时连电脑验真与删除）。
@MainActor
final class SafeCleanupSheetModel: ObservableObject {
    enum Stage: Equatable {
        case loading
        case photoAccessRequired
        case preview(SafeCleanupScanSnapshot)
        case verifying
        case deleting(SafeCleanupBatchProgress)
        case result(SafeCleanupExecutionResult)
        case failed(String, SafeCleanupExecutionResult?)
    }

    struct PendingCloudConfirmation: Equatable {
        let candidates: [SafeCleanupCandidate]
        let cloudCount: Int
        let fallbackSnapshot: SafeCleanupScanSnapshot
    }

    @Published var options = CleanupFilterOptions(protectionWindow: .days30, includeFavorites: false)
    @Published var deselectedIds: Set<String> = []
    @Published private(set) var stage: Stage = .loading
    @Published private(set) var projection: SafeCleanupProjection?
    @Published var pendingCloudConfirm: PendingCloudConfirmation?
    @Published var pendingPartialPlan: SafeCleanupVerifiedPlan?
    @Published var showCloudConfirm = false
    @Published var showPartialConfirm = false
    @Published var toastMessage: String?

    private let service: any SafeCleanupService
    private let scope: SafeCleanupScope
    private var activeTask: Task<Void, Never>?
    private var lastFallbackSnapshot: SafeCleanupScanSnapshot?

    init(service: any SafeCleanupService, scope: SafeCleanupScope) {
        self.service = service
        self.scope = scope
    }

    /// 进页仅执行 1 次 L0+L1 批读；严禁调用 `refreshDesktopCapability`（`hello`）。
    func loadInitialPoolIfNeeded() async {
        guard projection == nil else { return }
        await reloadPool()
    }

    /// 显式刷新（如错误页点重试）：失效缓存并重新拉取一次 L0+L1 快照。
    func reloadPool() async {
        stage = .loading
        let pool = await service.loadPool()
        guard !Task.isCancelled else { return }
        let nextProjection = SafeCleanupProjection(pool: pool)
        projection = nextProjection
        if nextProjection.photoAccessDenied {
            stage = .photoAccessRequired
        } else {
            let snapshot = SafeCleanupScanSnapshot.project(from: nextProjection, scope: scope, options: options)
            stage = .preview(snapshot)
        }
    }

    /// L2 纯内存筛选（0ms）：切换释放范围或保护收藏开关，绝不回退 `.loading`，绝不发网络或重扫图库。
    func applyOptions(_ next: CleanupFilterOptions) {
        options = next
        guard let projection, case .preview = stage else { return }
        let snapshot = SafeCleanupScanSnapshot.project(from: projection, scope: scope, options: next)
        stage = .preview(snapshot)
    }

    /// 用户点击「释放 X MB」后才进入提交前检测与 L3 执行引擎。
    func beginSubmission(
        candidates: [SafeCleanupCandidate],
        fallbackSnapshot: SafeCleanupScanSnapshot,
        onEntitlementBlocked: @escaping () -> Void,
        onRoleForbidden: @escaping () -> Void,
        onSummaryInvalidated: @escaping () -> Void,
        onPartialFailure: @escaping (SafeCleanupExecutionResult) -> Void
    ) {
        startTrackedTask {
            guard !Task.isCancelled else { return }
            let cloudCount = await self.service.detectCloudOptimizedCount(for: candidates)
            guard !Task.isCancelled else { return }
            if cloudCount > 0 {
                self.pendingCloudConfirm = PendingCloudConfirmation(
                    candidates: candidates,
                    cloudCount: cloudCount,
                    fallbackSnapshot: fallbackSnapshot
                )
                self.showCloudConfirm = true
                return
            }
            await self.runVerifyAndDelete(
                candidates: candidates,
                fallbackSnapshot: fallbackSnapshot,
                onEntitlementBlocked: onEntitlementBlocked,
                onRoleForbidden: onRoleForbidden,
                onSummaryInvalidated: onSummaryInvalidated,
                onPartialFailure: onPartialFailure
            )
        }
    }

    func confirmCloudAndSubmit(
        onEntitlementBlocked: @escaping () -> Void,
        onRoleForbidden: @escaping () -> Void,
        onSummaryInvalidated: @escaping () -> Void,
        onPartialFailure: @escaping (SafeCleanupExecutionResult) -> Void
    ) {
        guard let pending = pendingCloudConfirm else { return }
        pendingCloudConfirm = nil
        showCloudConfirm = false
        startTrackedTask {
            await self.runVerifyAndDelete(
                candidates: pending.candidates,
                fallbackSnapshot: pending.fallbackSnapshot,
                onEntitlementBlocked: onEntitlementBlocked,
                onRoleForbidden: onRoleForbidden,
                onSummaryInvalidated: onSummaryInvalidated,
                onPartialFailure: onPartialFailure
            )
        }
    }

    func cancelCloudConfirm() {
        pendingCloudConfirm = nil
        showCloudConfirm = false
    }

    func confirmPartialPlan(
        onEntitlementBlocked: @escaping () -> Void,
        onRoleForbidden: @escaping () -> Void,
        onSummaryInvalidated: @escaping () -> Void,
        onPartialFailure: @escaping (SafeCleanupExecutionResult) -> Void
    ) {
        guard let plan = pendingPartialPlan else { return }
        pendingPartialPlan = nil
        showPartialConfirm = false
        startTrackedTask {
            await self.runDelete(
                plan: plan,
                onEntitlementBlocked: onEntitlementBlocked,
                onRoleForbidden: onRoleForbidden,
                onSummaryInvalidated: onSummaryInvalidated,
                onPartialFailure: onPartialFailure
            )
        }
    }

    func cancelPartialPlan() {
        pendingPartialPlan = nil
        showPartialConfirm = false
        if let fallback = lastFallbackSnapshot {
            stage = .preview(fallback)
        }
    }

    func startTrackedTask(_ operation: @escaping @MainActor () async -> Void) {
        activeTask?.cancel()
        activeTask = Task {
            await operation()
        }
    }

    func cancelActiveWork() {
        activeTask?.cancel()
        activeTask = nil
        pendingCloudConfirm = nil
        pendingPartialPlan = nil
        showCloudConfirm = false
        showPartialConfirm = false
    }

    private func runVerifyAndDelete(
        candidates: [SafeCleanupCandidate],
        fallbackSnapshot: SafeCleanupScanSnapshot,
        onEntitlementBlocked: @escaping () -> Void,
        onRoleForbidden: @escaping () -> Void,
        onSummaryInvalidated: @escaping () -> Void,
        onPartialFailure: @escaping (SafeCleanupExecutionResult) -> Void
    ) async {
        guard !Task.isCancelled else { return }
        lastFallbackSnapshot = fallbackSnapshot
        stage = .verifying
        do {
            let outcome = try await service.verify(candidates: candidates)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .nothingToDelete(let skipped):
                stage = .failed(L.f("ios_cleanup_error_nothing_verified", skipped), nil)
            case .readyToDelete(let plan):
                await runDelete(
                    plan: plan,
                    onEntitlementBlocked: onEntitlementBlocked,
                    onRoleForbidden: onRoleForbidden,
                    onSummaryInvalidated: onSummaryInvalidated,
                    onPartialFailure: onPartialFailure
                )
            case .needsPartialConfirmation(let plan):
                pendingPartialPlan = plan
                showPartialConfirm = true
                stage = .preview(fallbackSnapshot)
            }
        } catch EntitlementGateError.readOnlyBlocked {
            onSummaryInvalidated()
            guard !Task.isCancelled else { return }
            onEntitlementBlocked()
        } catch is CancellationError {
            return
        } catch let error as SafeCleanupError {
            guard !Task.isCancelled else { return }
            if case .roleForbidden = error {
                onRoleForbidden()
            }
            stage = .failed(Self.errorMessage(for: error), nil)
        } catch {
            guard !Task.isCancelled else { return }
            stage = .failed(L.s("ios_cleanup_error_timeout_or_connection"), nil)
        }
    }

    private func runDelete(
        plan: SafeCleanupVerifiedPlan,
        onEntitlementBlocked: @escaping () -> Void,
        onRoleForbidden: @escaping () -> Void,
        onSummaryInvalidated: @escaping () -> Void,
        onPartialFailure: @escaping (SafeCleanupExecutionResult) -> Void
    ) async {
        guard !Task.isCancelled else { return }
        let totalCount = max(1, (plan.verifiedCandidates.count + SafeCleanupProto.deleteBatchMax - 1) / SafeCleanupProto.deleteBatchMax)
        stage = .deleting(SafeCleanupBatchProgress(currentBatch: 1, totalBatches: totalCount))
        do {
            let result = try await service.executeDeletion(plan: plan) { progress in
                Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.stage = .deleting(progress)
                }
            }
            if result.systemDeletedCount > 0 {
                if !result.cancelledMidWay && !result.ledgerCommitFailed {
                    projection = projection?.removing(localIdentifiers: Set(plan.verifiedCandidates.map(\.localIdentifier)))
                }
                onSummaryInvalidated()
                guard !Task.isCancelled else { return }
                stage = .result(result)
            } else {
                onSummaryInvalidated()
                guard !Task.isCancelled else { return }
                if result.cancelledMidWay {
                    // 用户在第 1 批系统弹窗点取消/拒绝（0 张被删）：直接留在确认页，保留勾选态，绝不进绿勾结果页
                    if let fallback = lastFallbackSnapshot {
                        stage = .preview(fallback)
                    } else if let projection {
                        stage = .preview(SafeCleanupScanSnapshot.project(from: projection, scope: scope, options: options))
                    }
                    toastMessage = L.s("ios_cleanup_cancelled_toast")
                } else if result.skippedVersionChangedCount > 0 {
                    stage = .failed(L.f("ios_cleanup_result_version_changed_note", result.skippedVersionChangedCount), nil)
                } else {
                    stage = .failed(L.f("ios_cleanup_error_nothing_verified", plan.verifiedCandidates.count), nil)
                }
            }
        } catch EntitlementGateError.readOnlyBlocked {
            onSummaryInvalidated()
            guard !Task.isCancelled else { return }
            onEntitlementBlocked()
        } catch is CancellationError {
            onSummaryInvalidated()
            return
        } catch SafeCleanupError.partialDeletionFailed(let completed, let reason) {
            onPartialFailure(completed)
            onSummaryInvalidated()
            guard !Task.isCancelled else { return }
            let resolved = reason.isEmpty ? L.s("ios_cleanup_error_timeout_or_connection") : reason
            stage = .failed(resolved, completed)
        } catch let error as SafeCleanupError {
            onSummaryInvalidated()
            guard !Task.isCancelled else { return }
            if case .roleForbidden = error {
                onRoleForbidden()
            }
            stage = .failed(Self.errorMessage(for: error), nil)
        } catch {
            onSummaryInvalidated()
            guard !Task.isCancelled else { return }
            stage = .failed(L.s("ios_cleanup_error_timeout_or_connection"), nil)
        }
    }

    static func errorMessage(for error: SafeCleanupError) -> String {
        switch error {
        case .desktopLacksCapability, .desktopOutdated:
            return L.s("ios_cleanup_error_upgrade")
        case .roleForbidden:
            return L.s("ios_cleanup_error_role_forbidden")
        case .notPaired:
            return L.s("ios_cleanup_error_not_paired")
        case .libraryUnavailable, .bindingMismatch:
            return L.s("ios_cleanup_error_library_unavailable")
        case .reverificationFailed, .evidenceExpired, .localStateChanged:
            return L.s("ios_cleanup_error_reverify_changed")
        case .photoLibraryPermissionDenied:
            return L.s("ios_cleanup_photo_access_body")
        case .partialDeletionFailed(_, let reason):
            return reason.isEmpty ? L.s("ios_cleanup_error_timeout_or_connection") : reason
        case .timedOut, .disconnected, .invalidRequest, .invalidReply, .transportFailed, .phoneOutdated, .deletionFailed, .journalWriteFailed:
            return L.s("ios_cleanup_error_timeout_or_connection")
        }
    }
}

/// 手机端安全释放空间标准二级页（直接在已有 `NavigationStack` 内 push 使用，绝不嵌套双 `NavigationStack`）。
struct SafeCleanupScreen: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var app: AppModel

    let scope: SafeCleanupScope
    let scopeTitle: String
    var showsCloseButton: Bool = false
    var onDismissOverride: (() -> Void)? = nil

    @State private var model: SafeCleanupSheetModel?

    var body: some View {
        Group {
            if let model {
                SafeCleanupScreenBody(
                    model: model,
                    scopeTitle: scopeTitle,
                    showsCloseButton: showsCloseButton,
                    onDismiss: {
                        model.cancelActiveWork()
                        if let onDismissOverride {
                            onDismissOverride()
                        } else {
                            dismiss()
                        }
                    }
                )
            } else {
                VStack(spacing: 12) {
                    Spacer()
                    ProgressView().tint(PPColor.ink)
                    Text(L.s("ios_cleanup_scanning"))
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ppScreen()
                .ppNavBar()
                .navigationTitle(L.s("ios_cleanup_nav_title"))
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .onAppear {
            if model == nil {
                let created = SafeCleanupSheetModel(service: app.backend.safeCleanup, scope: scope)
                model = created
                created.startTrackedTask {
                    await created.loadInitialPoolIfNeeded()
                }
            }
        }
    }
}

/// 供 `.fullScreenCover` 独立全屏展示的包装（自带唯一外层 `NavigationStack` 与顶栏关闭按钮）。
struct SafeCleanupFullScreenView: View {
    @Environment(\.dismiss) private var dismiss

    let scope: SafeCleanupScope
    let scopeTitle: String

    var body: some View {
        NavigationStack {
            SafeCleanupScreen(
                scope: scope,
                scopeTitle: scopeTitle,
                showsCloseButton: true,
                onDismissOverride: { dismiss() }
            )
        }
    }
}

private struct SafeCleanupScreenBody: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var model: SafeCleanupSheetModel
    let scopeTitle: String
    let showsCloseButton: Bool
    let onDismiss: () -> Void

    @State private var isReviewListVisible = false

    var body: some View {
        Group {
            switch model.stage {
            case .loading:
                loadingView(status: L.s("ios_cleanup_scanning"), subtitle: nil)
            case .photoAccessRequired:
                photoAccessView
            case .preview(let snapshot):
                SafeCleanupConfirmationContent(
                    scopeTitle: scopeTitle,
                    snapshot: snapshot,
                    options: Binding(
                        get: { model.options },
                        set: { model.applyOptions($0) }
                    ),
                    deselectedIds: $model.deselectedIds,
                    canExecute: app.safeCleanupEntryState != .disabledUpgradeDesktop,
                    loadThumbnail: { candidate in
                        await app.backend.safeCleanup.thumbnail(for: candidate, targetPx: 220)
                    },
                    onReviewListVisibilityChange: { visible in
                        isReviewListVisible = visible
                    }
                ) { selectedCandidates in
                    model.beginSubmission(
                        candidates: selectedCandidates,
                        fallbackSnapshot: snapshot,
                        onEntitlementBlocked: {
                            onDismiss()
                            app.presentBuyout(trigger: .expiredGate)
                        },
                        onRoleForbidden: { app.refresh() },
                        onSummaryInvalidated: { app.refreshSafeCleanupSummary() },
                        onPartialFailure: { completed in
                            app.scheduleCleanupReviewIfEligible(for: completed, hadError: true)
                        }
                    )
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
                    onDismiss()
                }
                .onAppear {
                    app.scheduleCleanupReviewIfEligible(for: result, hadError: result.ledgerCommitFailed)
                    app.refreshSafeCleanupSummary()
                }
            case .failed(let message, let partialCompleted):
                SafeCleanupErrorContent(
                    message: message,
                    partialCompleted: partialCompleted,
                    onRetry: {
                        app.backend.safeCleanup.invalidatePool()
                        model.startTrackedTask { await model.reloadPool() }
                    },
                    onClose: {
                        onDismiss()
                    }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ppScreen()
        .ppNavBar()
        .ppToast($model.toastMessage)
        .navigationTitle(L.s("ios_cleanup_nav_title"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L.s("ios_cleanup_close_button")) {
                        onDismiss()
                    }
                    .foregroundStyle(PPColor.ink)
                    .accessibilityIdentifier("safeCleanupCloseButton")
                }
            }
        }
        .alert(
            model.pendingCloudConfirm.map { L.f("ios_cleanup_icloud_confirm_title", $0.cloudCount) } ?? "",
            isPresented: $model.showCloudConfirm
        ) {
            Button(L.s("ios_cleanup_icloud_confirm_continue"), role: .destructive) {
                model.confirmCloudAndSubmit(
                    onEntitlementBlocked: {
                        onDismiss()
                        app.presentBuyout(trigger: .expiredGate)
                    },
                    onRoleForbidden: { app.refresh() },
                    onSummaryInvalidated: { app.refreshSafeCleanupSummary() },
                    onPartialFailure: { completed in
                        app.scheduleCleanupReviewIfEligible(for: completed, hadError: true)
                    }
                )
            }
            Button(L.s("ios_cleanup_cancel_button"), role: .cancel) {
                model.cancelCloudConfirm()
            }
        } message: {
            Text(L.s("ios_cleanup_icloud_confirm_body"))
        }
        .alert(L.s("ios_cleanup_partial_confirm_title"), isPresented: $model.showPartialConfirm) {
            Button(L.s("ios_cleanup_partial_continue"), role: .destructive) {
                model.confirmPartialPlan(
                    onEntitlementBlocked: {
                        onDismiss()
                        app.presentBuyout(trigger: .expiredGate)
                    },
                    onRoleForbidden: { app.refresh() },
                    onSummaryInvalidated: { app.refreshSafeCleanupSummary() },
                    onPartialFailure: { completed in
                        app.scheduleCleanupReviewIfEligible(for: completed, hadError: true)
                    }
                )
            }
            Button(L.s("ios_cleanup_cancel_button"), role: .cancel) {
                model.cancelPartialPlan()
            }
        } message: {
            if let plan = model.pendingPartialPlan {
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
        .onDisappear {
            if !isReviewListVisible {
                model.cancelActiveWork()
            }
        }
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
            .padding(PPUI.Layout.photosGutter)
            .background(RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous).fill(PPColor.linen))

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
}
