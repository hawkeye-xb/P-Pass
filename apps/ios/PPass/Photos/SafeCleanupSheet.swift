import PPassCore
import SwiftUI

/// 真渲染检验快照（供无 XCUITest 环境下通过 `PreferenceKey` 验证实际渲染文案与布局边界）。
struct SafeCleanupRenderedSnapshot: Equatable {
    struct Entry: Equatable {
        let id: String
        let text: String
        let frame: CGRect
    }

    var entries: [Entry] = []

    mutating func merge(_ other: SafeCleanupRenderedSnapshot) {
        entries.append(contentsOf: other.entries)
    }

    func text(for id: String) -> String? {
        entries.last(where: { $0.id == id })?.text
    }

    func frame(for id: String) -> CGRect? {
        entries.last(where: { $0.id == id })?.frame
    }
}

struct SafeCleanupRenderedPreferenceKey: PreferenceKey {
    static var defaultValue = SafeCleanupRenderedSnapshot()
    static func reduce(value: inout SafeCleanupRenderedSnapshot, nextValue: () -> SafeCleanupRenderedSnapshot) {
        value.merge(nextValue())
    }
}

private extension View {
    func reportCleanupRender(id: String, text: String) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: SafeCleanupRenderedPreferenceKey.self,
                    value: SafeCleanupRenderedSnapshot(
                        entries: [SafeCleanupRenderedSnapshot.Entry(id: id, text: text, frame: proxy.frame(in: .global))]
                    )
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
                Text(bodyText)
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink60)
                    .fixedSize(horizontal: false, vertical: true)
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
        .reportCleanupRender(id: "icloudNotice", text: "\(titleText)\n\(bodyText)")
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
                Text(bodyText)
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink60)
                    .fixedSize(horizontal: false, vertical: true)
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
        .reportCleanupRender(id: "recentlyDeletedNotice", text: "\(titleText)\n\(bodyText)")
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, PPUI.Layout.photosGutter)
        .padding(.vertical, 8)
        .background(PPColor.linen)
        .reportCleanupRender(id: "folderReadOnlyBanner", text: text)
        .accessibilityIdentifier("safeCleanupFolderReadOnlyBanner")
    }
}

/// 相册详情页顶部内联入口条（仅在「我的相册」本机系统相册可见，共享相册或他机相册完全隐藏）。
struct SafeCleanupAlbumInlineBanner: View {
    let entryState: SafeCleanupEntryState
    let onTapCleanup: () -> Void

    var body: some View {
        switch entryState {
        case .hidden:
            EmptyView()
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

/// 预览/确认页纯展示主体（与状态管理拆分，便于无 PhotoKit 真渲染单测验证每条文案与元素）。
struct SafeCleanupConfirmationContent: View {
    let scopeTitle: String
    let snapshot: SafeCleanupScanSnapshot
    @Binding var options: CleanupFilterOptions
    let canExecute: Bool
    let onStartCleanup: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryCard
                filterCard
                if snapshot.filterResult.favoriteIncludedCount > 0 {
                    favoriteIncludedBadge
                }
                if snapshot.filterResult.totalExcludedCount > 0 {
                    excludedCard
                }
                if let folderSummary = snapshot.folderSummary, folderSummary.folderCount > 0 {
                    folderSummaryCard(folderSummary)
                }
                SafeCleanupNoticesCard(
                    hasCloudOptimizedItems: snapshot.hasCloudOptimizedItems,
                    cloudItemCount: snapshot.filterResult.cloudOptimizedCount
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
                    snapshot.eligibleCount,
                    SafeCleanupFormat.bytesText(snapshot.estimatedBytes)
                )
            )
            .font(PPFont.serif(24, .regular, relativeTo: .title3))
            .foregroundStyle(PPColor.ink)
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
                        }
                        .buttonStyle(.plain)
                        .reportCleanupRender(id: "window_\(window.rawValue)", text: title)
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

    private var favoriteIncludedBadge: some View {
        let badgeText = L.f("ios_cleanup_favorites_badge", snapshot.filterResult.favoriteIncludedCount)
        return HStack(spacing: 8) {
            Image(systemName: "heart.fill")
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.waiting)
            Text(badgeText)
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PPColor.waitingBg))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(PPColor.waiting, lineWidth: 1))
        .reportCleanupRender(id: "favoritesBadge", text: badgeText)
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PPColor.linen))
        .reportCleanupRender(id: "folderSummary", text: hintText)
    }

    @ViewBuilder
    private var actionArea: some View {
        if snapshot.eligibleCount == 0 {
            Text(L.s("ios_cleanup_empty_eligible"))
                .font(PPFont.cardBody)
                .foregroundStyle(PPColor.ink40)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 8)
        } else {
            PPButton(
                title: L.f("ios_cleanup_confirm_action", SafeCleanupFormat.bytesText(snapshot.estimatedBytes)),
                enabled: canExecute
            ) {
                onStartCleanup()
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

/// 结果页纯展示主体（包含已释放统计与两条必现核心提示）。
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
                        .reportCleanupRender(id: "resultTitle", text: titleText)
                    Text(summaryText)
                        .font(PPFont.cardBody)
                        .foregroundStyle(PPColor.ink60)
                        .reportCleanupRender(id: "resultSummary", text: summaryText)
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

/// Fail-Closed 错误页展示主体。
struct SafeCleanupErrorContent: View {
    let message: String
    let onRetry: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(PPFont.cardTitle)
                    .foregroundStyle(PPColor.act)
                Text(L.s("ios_cleanup_error_title"))
                    .font(PPFont.cardTitle)
                    .foregroundStyle(PPColor.act)
                Text(message)
                    .font(PPFont.cardBody)
                    .foregroundStyle(PPColor.ink60)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(PPColor.actBg))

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
            Spacer()
        }
        .padding(.horizontal, PPUI.Layout.photosGutter)
        .padding(.vertical, 14)
    }
}

/// 手机端安全释放空间独立交互 sheet（严格串行校验 + Fail-Closed + 系统回收站分批删除）。
struct SafeCleanupSheet: View {
    enum Stage: Equatable {
        case loading
        case photoAccessRequired
        case preview(SafeCleanupScanSnapshot)
        case verifying
        case deleting(SafeCleanupBatchProgress)
        case result(SafeCleanupExecutionResult)
        case failed(String)
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var app: AppModel

    let scope: SafeCleanupScope
    let scopeTitle: String

    @State private var options = CleanupFilterOptions(protectionWindow: .days30, includeFavorites: false)
    @State private var stage: Stage = .loading
    @State private var pendingPartialPlan: SafeCleanupVerifiedPlan?
    @State private var showPartialConfirm = false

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
                        canExecute: app.safeCleanupEntryState.isActionable
                    ) {
                        Task { await runVerifyAndDelete(from: snapshot) }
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
                        dismiss()
                    }
                    .onAppear {
                        app.scheduleCleanupReviewIfEligible(for: result, hadError: false)
                        app.refreshSafeCleanupSummary()
                    }
                case .failed(let message):
                    SafeCleanupErrorContent(
                        message: message,
                        onRetry: { Task { await reloadScan() } },
                        onClose: { dismiss() }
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
                        dismiss()
                    }
                    .foregroundStyle(PPColor.ink)
                }
            }
            .alert(L.s("ios_cleanup_partial_confirm_title"), isPresented: $showPartialConfirm) {
                Button(L.s("ios_cleanup_partial_continue"), role: .destructive) {
                    if let plan = pendingPartialPlan {
                        pendingPartialPlan = nil
                        Task { await runDelete(plan: plan) }
                    }
                }
                Button(L.s("ios_cleanup_cancel_button"), role: .cancel) {
                    pendingPartialPlan = nil
                    Task { await reloadScan() }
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
        .task { await reloadScan() }
        .onChange(of: options) { _ in
            if case .preview = stage {
                Task { await reloadScan() }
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
        let snapshot = await app.backend.safeCleanup.scan(scope: scope, options: options)
        if snapshot.photoAccessDenied {
            stage = .photoAccessRequired
        } else {
            stage = .preview(snapshot)
        }
    }

    @MainActor
    private func runVerifyAndDelete(from snapshot: SafeCleanupScanSnapshot) async {
        stage = .verifying
        do {
            let outcome = try await app.backend.safeCleanup.verify(candidates: snapshot.filterResult.eligible)
            switch outcome {
            case .nothingToDelete(let skipped):
                stage = .failed(L.f("ios_cleanup_error_nothing_verified", skipped))
            case .readyToDelete(let plan):
                await runDelete(plan: plan)
            case .needsPartialConfirmation(let plan):
                pendingPartialPlan = plan
                showPartialConfirm = true
                stage = .preview(snapshot)
            }
        } catch let error as SafeCleanupError {
            stage = .failed(errorMessage(for: error))
        } catch {
            stage = .failed(L.s("ios_cleanup_error_timeout_or_connection"))
        }
    }

    @MainActor
    private func runDelete(plan: SafeCleanupVerifiedPlan) async {
        let totalCount = max(1, (plan.verifiedCandidates.count + SafeCleanupProto.deleteBatchMax - 1) / SafeCleanupProto.deleteBatchMax)
        stage = .deleting(SafeCleanupBatchProgress(currentBatch: 1, totalBatches: totalCount))
        do {
            let result = try await app.backend.safeCleanup.executeDeletion(plan: plan) { progress in
                Task { @MainActor in
                    stage = .deleting(progress)
                }
            }
            stage = .result(result)
        } catch let error as SafeCleanupError {
            stage = .failed(errorMessage(for: error))
        } catch {
            stage = .failed(L.s("ios_cleanup_error_timeout_or_connection"))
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
        case .timedOut, .disconnected, .invalidRequest, .invalidReply, .transportFailed, .phoneOutdated, .deletionFailed:
            return L.s("ios_cleanup_error_timeout_or_connection")
        }
    }
}
