import PPassCore
import SwiftUI

struct PhotosScreen: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject var app: AppModel
    @StateObject private var model = TimelineModel()
    @State private var viewer: ViewerSession?
    @State private var multiSelect = MultiSelectState()
    @State private var batchBusy = false
    @State private var batchStatus: BatchBusyStatus?
    @State private var sharePayload: BatchMediaActions.PreparedSharePayload?
    @StateObject private var albumPicker = SharedAlbumPickerController()
    @StateObject private var deviceRemoval = DeviceRemovalController()
    @State private var toast: String?

    private var conn: ConnectionState { app.connection }
    private var isOnline: Bool { conn.status == .connected }
    private var selectedItems: [TimelineItem] {
        model.shown.filter { multiSelect.selectedHashes.contains($0.id) }
    }
    private var removableSelectedCount: Int {
        guard multiSelect.active, !multiSelect.selectedHashes.isEmpty else { return 0 }
        return app.cleanupProjection.batchEligibility(forHashes: Array(multiSelect.selectedHashes)).eligibleCandidates.count
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if conn.needsRepair { lostCard }
                if guideShown { guideCard(app.photosGuide) }
                if let banner = reviewPromptBanner { reviewPromptCard(banner) }
                if multiSelect.active {
                    multiSelectHeader
                } else {
                    filterHeader
                }
                disconnected
                if let hint = app.scopeEmptyHint { scopeEmptyLine(hint) }
                content
                if multiSelect.active {
                    BatchActionBar(
                        selectedCount: multiSelect.count,
                        busy: batchBusy || deviceRemoval.isBusy,
                        busyStatus: deviceRemoval.isBusy ? .removingFromPhone : batchStatus,
                        canAddToShared: isOnline,
                        canRemoveFromAlbum: false,
                        removableOnPhoneCount: removableSelectedCount,
                        onSave: { Task { await runBatchSave() } },
                        onShare: { Task { await runBatchShare() } },
                        onAddToShared: { openSharedAlbumPicker() },
                        onRemoveFromAlbum: nil,
                        onRemoveFromPhone: app.backend.isDemo ? nil : {
                            _ = deviceRemoval.requestBatchRemoval(
                                selectedHashes: Array(multiSelect.selectedHashes),
                                projection: app.cleanupProjection,
                                isOnline: isOnline,
                                requireWrite: { app.requireWriteOrPresentBuyout() }
                            )
                        }
                    )
                }
            }
            .ppScreen()
            .toolbar(.hidden, for: .navigationBar)
            .ppToast($toast)
        }
        .task { model.bind(app.backend.timeline); model.attach(app.backend.live); await model.loadFirst() }
        .onDisappear {
            model.detach()
            deviceRemoval.cancelActiveWork()
        }
        .onAppear { model.attach(app.backend.live) }
        .onAppear {
            if LaunchRoute.current == .viewer || LaunchRoute.current == .video { model.openOnLoad = LaunchRoute.current }
            if LaunchRoute.current == .family { model.filter = .family }
        }
        .onChange(of: multiSelect.active) { active in
            if active { app.refreshCleanupProjection() }
        }
        .onChange(of: deviceRemoval.toast) { nextToast in
            if let nextToast {
                toast = nextToast
                deviceRemoval.toast = nil
            }
        }
        .onChange(of: model.autoOpen) { item in if let item { open(item) } }
        .onChange(of: model.shown) { shown in
            multiSelect = multiSelect.retainingVisible(Set(shown.map(\.id)))
        }
        .fullScreenCover(item: $viewer) { session in
            MediaViewer(
                session: session,
                timeline: app.backend.timeline,
                media: app.backend.media,
                rangeLoopback: app.backend.rangeLoopback,
                livePhotoViewing: app.backend.livePhotoViewing,
                originals: app.backend.originals,
                safeCleanup: app.backend.isDemo ? nil : app.backend.safeCleanup,
                cleanupProjection: app.cleanupProjection,
                isOnline: isOnline,
                requireWriteOrPresentBuyout: { app.requireWriteOrPresentBuyout() },
                onPresentBuyout: { app.presentBuyout(trigger: .expiredGate) },
                onRemovedFromPhone: { removedIds in
                    app.applyRemovedFromPhone(localIdentifiers: removedIds)
                },
                onSavedToGallery: {
                    await app.reloadCleanupProjection(forceReload: false)
                }
            )
        }
        .sheet(item: $sharePayload, onDismiss: {
            sharePayload?.cleanup()
            sharePayload = nil
        }) { payload in
            ShareSheet(items: payload.urls)
        }
        .sheet(isPresented: $albumPicker.isPresented, onDismiss: {
            albumPicker.dismiss()
        }) {
            SharedAlbumPickerSheet(
                sharedAlbums: albumPicker.sharedAlbums,
                loading: albumPicker.refreshing
            ) { album in
                Task { await addSelectedToSharedAlbum(album) }
            }
        }
        .ppDeviceRemovalAlerts(
            controller: deviceRemoval,
            service: app.backend.safeCleanup,
            onEntitlementBlocked: {
                app.presentBuyout(trigger: .expiredGate)
            },
            onRemoved: { removedIds, result in
                app.applyRemovedFromPhone(localIdentifiers: removedIds)
                multiSelect = multiSelect.cleared()
                if !result.ledgerCommitFailed {
                    Haptics.success()
                }
            }
        )
    }

    private var lostCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L.s("photos_lost_title")).font(PPFont.cardTitle).foregroundStyle(PPColor.act)
            Text(conn.daysUnreachable.map { L.p("photos_lost_body_days", $0) } ?? L.s("photos_lost_body_unknown"))
                .font(PPFont.cardBody).foregroundStyle(PPColor.ink60)
            PPButton(title: L.s("photos_lost_action")) { app.startOver() }.padding(.top, 6)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.actBg, in: RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous).stroke(PPColor.act.opacity(0.3), lineWidth: 1))
        .padding(.horizontal, PPUI.Layout.photosGutter).padding(.top, 8).padding(.bottom, 12)
    }

    private func guideCard(_ guide: PhotosGuide) -> some View {
        let text = guide == .enableScope ? L.s("photos_guide_scope") : L.s("photos_guide_background")
        let action = guide == .enableScope ? L.s(app.scopeGuideActionKey) : L.s(app.backgroundGuideActionKey)
        return NoticeRow(text: text, action: (action, { app.guideAction(guide) }),
                         close: (L.s("photos_guide_close"), { app.dismissGuide() }), standalone: true)
        .padding(.horizontal, PPUI.Layout.photosGutter).padding(.top, 8).padding(.bottom, 12)
        .onAppear { AppLog.log("photos-guide: shown \(guide.logName)") }
        .id(guide)
    }

    struct ReviewPromptBannerModel: Equatable {
        let text: String
        let actionTitle: String
        let closeLabel: String
        let writeURL: URL
        let accessibilityID: String
    }

    static func reviewPromptBannerModel(app: AppModel, connection: ConnectionState) -> ReviewPromptBannerModel? {
        guard !connection.needsRepair, app.photosGuide == .none, app.showsReviewPromptBanner else { return nil }
        return ReviewPromptBannerModel(
            text: L.f("review_prompt_banner_body", Int(app.facts.confirmed)),
            actionTitle: L.s("review_prompt_banner_action"),
            closeLabel: L.s("review_prompt_banner_close"),
            writeURL: app.reviewPromptWriteURL,
            accessibilityID: "photosReviewPromptBanner"
        )
    }

    static func performReviewBannerRate(app: AppModel, openURL: (URL) -> Void) {
        app.recordReviewBannerRateTapped()
        openURL(app.reviewPromptWriteURL)
    }

    private func reviewPromptCard(_ banner: ReviewPromptBannerModel) -> some View {
        NoticeRow(
            text: banner.text,
            action: (banner.actionTitle, {
                Self.performReviewBannerRate(app: app) { openURL($0) }
            }),
            close: (banner.closeLabel, {
                app.dismissReviewPromptBanner()
            }),
            standalone: true
        )
        .padding(.horizontal, PPUI.Layout.photosGutter).padding(.top, 8).padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(banner.accessibilityID)
        .onAppear { AppLog.log("review-prompt: banner shown confirmed=\(app.facts.confirmed)") }
    }

    private func scopeEmptyLine(_ hint: String) -> some View {
        Text(hint).font(PPFont.sans(13)).foregroundStyle(PPColor.ink40)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, PPUI.Layout.photosGutter).padding(.bottom, 12)
            .background(PPColor.paper)
            .onAppear { AppLog.log("photos-guide: scope empty hint") }
            .accessibilityIdentifier("photosScopeEmptyHint")
    }

    private var multiSelectHeader: some View {
        HStack {
            Text(L.f("batch_selected_count", multiSelect.count))
                .font(PPFont.subheadlineBold)
                .foregroundStyle(PPColor.ink)
            Spacer()
            Button(L.s("batch_cancel_action")) {
                multiSelect = multiSelect.cleared()
            }
            .font(PPFont.subheadline)
            .foregroundStyle(PPColor.ink)
            .accessibilityIdentifier("photosBatchCancel")
        }
        .padding(.horizontal, PPUI.Layout.photosGutter)
        .padding(.top, topBannerShown ? 0 : 8)
        .padding(.bottom, 12)
        .background(PPColor.paper)
    }

    /// 产品负责人拍板：将顶部 3 筛选折叠为原生轻量下拉菜单（`Menu`），3 态统一干净标题样式、无胶囊框与跳动，左边缘与网格对齐。
    private var filterHeader: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(TimelineFilter.allCases, id: \.self) { f in
                    Button {
                        model.filter = f
                    } label: {
                        if model.filter == f {
                            Label(L.s(f.key), systemImage: "checkmark")
                        } else {
                            Text(L.s(f.key))
                        }
                    }
                }
            } label: {
                PhotosFilterMenuLabel(filter: model.filter)
            }
            .id(model.filter)
            .fixedSize()
            .accessibilityLabel(L.s("photos_filter_menu_a11y"))
            .accessibilityIdentifier("photosFilterMenu")

            Spacer(minLength: 8)

            if !model.shown.isEmpty {
                Button(L.s("batch_select_action")) {
                    multiSelect = multiSelect.enteringEmpty()
                }
                .font(PPFont.subheadline)
                .foregroundStyle(PPColor.ink60)
                .frame(minHeight: 36)
                .fixedSize()
                .accessibilityIdentifier("photosSelectButton")
            }
        }
        .padding(.horizontal, PPUI.Layout.photosGutter)
        .padding(.top, topBannerShown ? 0 : 8)
        .padding(.bottom, 10)
        .background(PPColor.paper)
    }

    private var guideShown: Bool { !conn.needsRepair && app.photosGuide != .none }
    private var reviewPromptBanner: ReviewPromptBannerModel? { Self.reviewPromptBannerModel(app: app, connection: conn) }
    private var topBannerShown: Bool { conn.needsRepair || guideShown || reviewPromptBanner != nil }

    @ViewBuilder private var disconnected: some View {
        let chrome = TimelineLiveChrome(connection: conn)
        if model.showingOfflineCache && !model.items.isEmpty && !chrome.showReconnecting && !chrome.showExhaustedRetry {
            Text(L.s("photos_offline_cache_notice")).font(PPFont.footnote).foregroundStyle(PPColor.ink40)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, PPUI.Layout.photosGutter).padding(.bottom, 12)
                .background(PPColor.paper)
                .accessibilityIdentifier("photosOfflineCacheNotice")
        }
        if chrome.showReconnecting {
            Text(L.s("photos_live_reconnecting")).font(PPFont.sans(13)).foregroundStyle(PPColor.ink40)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, PPUI.Layout.photosGutter).padding(.bottom, 12)
                .background(PPColor.paper)
        }
        if chrome.showExhaustedRetry {
            HStack {
                Text(L.s(model.showingOfflineCache && !model.items.isEmpty ? "photos_offline_cache_notice" : "photos_live_disconnected"))
                    .font(PPFont.sans(13)).foregroundStyle(PPColor.ink40)
                Spacer()
                Button(L.s("photos_live_retry")) { model.retryLive() }
                    .font(PPFont.sans(13, .semibold)).foregroundStyle(PPColor.ink).padding(6)
            }
            .padding(.horizontal, PPUI.Layout.photosGutter).padding(.bottom, 12)
            .background(PPColor.paper)
        }
    }

    @ViewBuilder private var content: some View {
        if model.loading && model.items.isEmpty {
            PPStateMessage(text: L.s("photos_loading"), loading: true)
        } else if model.error != nil, model.items.isEmpty, conn.needsRepair {
            Spacer()
        } else if let error = model.error, model.items.isEmpty {
            PPStateMessage(text: L.s("photos_unreachable"), symbol: "wifi.exclamationmark")
                .onAppear { AppLog.log("photos: timeline load failed (\(error))") }
        } else if model.items.isEmpty {
            PPStateMessage(text: L.s("home_empty_albums"), symbol: "photo.on.rectangle")
        } else if model.shown.isEmpty {
            PPStateMessage(text: L.s("photos_filter_empty"), symbol: "line.3.horizontal.decrease.circle")
        } else {
            grid
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4) {
                ForEach(model.sections, id: \.title) { section in
                    Section {
                        ForEach(section.items) { item in
                            Thumb(
                                item: item,
                                timeline: app.backend.timeline,
                                selectionMode: multiSelect.active,
                                isSelected: multiSelect.selectedHashes.contains(item.id),
                                showOnDeviceRemovableBadge: multiSelect.active
                                    && !app.backend.isDemo
                                    && app.cleanupProjection.eligibility(forHash: item.id).isEligible
                            )
                            .onTapGesture {
                                if multiSelect.active {
                                    multiSelect = multiSelect.toggling(item.id)
                                    Haptics.selection()
                                } else {
                                    open(item)
                                }
                            }
                            .onLongPressGesture {
                                if !multiSelect.active {
                                    multiSelect = multiSelect.entering(with: item.id)
                                    Haptics.selection()
                                }
                            }
                            .onAppear { if item == model.shown.last { Task { await model.loadMore() } } }
                        }
                    } header: {
                        Text(section.title)
                            .font(PPFont.serif(18, .regular, relativeTo: .title3))
                            .foregroundStyle(PPColor.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.init(top: 16, leading: 0, bottom: 6, trailing: 0))
                    }
                }
            }
            .padding(.horizontal, PPUI.Layout.photosGutter).padding(.bottom, 8)
        }
        .refreshable { await model.loadFirst(reason: .pull) }
    }

    private func open(_ item: TimelineItem) {
        guard let index = model.shown.firstIndex(of: item) else { return }
        app.refreshCleanupProjection()
        viewer = ViewerSession(items: model.shown, start: index)
    }

    private func runBatchSave() async {
        guard !batchBusy else { return }
        let items = selectedItems
        guard !items.isEmpty else { return }
        batchBusy = true
        batchStatus = .saving(completed: 0, total: items.count)
        defer {
            batchBusy = false
            batchStatus = nil
        }
        let summary = await BatchMediaActions.saveBatch(
            items: items,
            timeline: app.backend.timeline,
            media: app.backend.media,
            coordinator: app.backend.originals,
            isOnline: isOnline
        ) { done, total in
            batchStatus = .saving(completed: done, total: total)
        }
        if summary.saved > 0 || summary.alreadyExisted > 0 {
            await app.reloadCleanupProjection(forceReload: true)
        }
        toast = BatchMediaActions.saveSummaryText(summary)
        if summary.failed == 0 { Haptics.success() } else { Haptics.failure() }
        multiSelect = multiSelect.cleared()
    }

    private func runBatchShare() async {
        guard !batchBusy else { return }
        let items = selectedItems
        guard !items.isEmpty else { return }
        batchBusy = true
        batchStatus = .sharing(completed: 0, total: items.count)
        defer {
            batchBusy = false
            batchStatus = nil
        }
        var shareErrorMessage: String?
        if let payload = await BatchMediaActions.prepareShare(
            items: items,
            timeline: app.backend.timeline,
            coordinator: app.backend.originals,
            isOnline: isOnline,
            onError: { shareErrorMessage = $0 }
        ) { done, total in
            batchStatus = .sharing(completed: done, total: total)
        } {
            sharePayload = payload
            multiSelect = multiSelect.cleared()
        } else {
            toast = shareErrorMessage ?? L.s("batch_share_failed")
            Haptics.failure()
        }
    }

    private func openSharedAlbumPicker() {
        guard !batchBusy else { return }
        if let blocked = albumPicker.open(
            albums: app.backend.albums,
            localNodeId: app.backend.timeline.localNodeId(),
            isOnline: isOnline
        ) {
            toast = blocked
        }
    }

    private func addSelectedToSharedAlbum(_ album: AlbumSummaryV2) async {
        let hashes = Array(multiSelect.selectedHashes)
        guard !hashes.isEmpty, !batchBusy else { return }
        batchBusy = true
        batchStatus = .addingToAlbum
        defer {
            batchBusy = false
            batchStatus = nil
        }
        do {
            let added = try await app.backend.albums.addItems(albumId: album.albumId, hashes: hashes)
            toast = L.f("albums_added_notice", added)
            multiSelect = multiSelect.cleared()
            Haptics.success()
        } catch {
            toast = L.s("albums_op_failed")
            Haptics.failure()
        }
    }
}

enum TimelineFilter: CaseIterable {
    case all, local, family
    var key: String { ["chip_all", "chip_local", "chip_family"][TimelineFilter.allCases.firstIndex(of: self)!] }

    func keeps(_ item: TimelineItem) -> Bool {
        switch self {
        case .all: return true
        case .local: return item.isMine == true
        case .family: return item.isMine == false
        }
    }
}

struct PhotosFilterMenuLabel: View {
    let filter: TimelineFilter

    var body: some View {
        HStack(spacing: 5) {
            Text(L.s(filter.key))
                .font(PPFont.headline)
                .foregroundStyle(PPColor.ink)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(PPFont.iconBadge)
                .foregroundStyle(PPColor.ink60)
        }
        .fixedSize()
        .padding(.vertical, 6)
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }
}

struct ViewerSession: Identifiable {
    let id = UUID()
    let items: [TimelineItem]
    let start: Int
}

struct Thumb: View {
    enum Badge: Equatable {
        case none
        case live(String)
        case videoDuration(String)
        case videoPlay
    }

    let item: TimelineItem
    let timeline: TimelineSource
    var selectionMode: Bool = false
    var isSelected: Bool = false
    var showOnDeviceRemovableBadge: Bool = false
    @State private var image: UIImage?
    @State private var placeholder: UIImage?

    static func badge(for item: TimelineItem) -> Badge {
        if item.isVideo {
            if let text = VideoDurationFormatter.format(durationMs: item.durationMs) {
                return .videoDuration(text)
            }
            return .videoPlay
        }
        if item.isLivePhoto {
            return .live(L.s("ios_live_photo_badge"))
        }
        return .none
    }

    @ViewBuilder
    static func liveBadgeOverlay(for item: TimelineItem) -> some View {
        if case .live(let label) = badge(for: item) {
            HStack(spacing: 3) {
                Image(systemName: "livephoto")
                    .font(PPFont.iconBadge)
                Text(label)
                    .font(PPFont.captionBold)
            }
            .foregroundStyle(PPColor.paper)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(PPColor.surfaceDark.opacity(0.68), in: Capsule())
            .padding(6)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("thumbLiveBadge_\(item.id)")
        }
    }

    static func accessibilityLabel(for item: TimelineItem) -> String {
        L.s(item.isVideo ? "a11y_thumb_video" : (item.isLivePhoto ? "a11y_thumb_live_photo" : "a11y_thumb_photo"))
    }

    /// 固定列数照片网格统一使用 1:1 正方形单元格裁切填充，避免同行横竖图高矮参差。
    static func tileAspectRatio(width: Int?, height: Int?) -> CGFloat {
        1
    }

    static let onDeviceBadgeDiameter: CGFloat = 22

    static func onDeviceBadge(itemId: String) -> some View {
        Image(systemName: "iphone")
            .font(PPFont.iconCheckSmall)
            .foregroundStyle(PPColor.paper)
            .frame(width: onDeviceBadgeDiameter, height: onDeviceBadgeDiameter)
            .background(PPColor.surfaceDark.opacity(0.68), in: Circle())
            .accessibilityLabel(L.s("a11y_on_device_removable_badge"))
            .accessibilityIdentifier("thumbOnDeviceBadge_\(itemId)")
    }

    var body: some View {
        let ratio = Self.tileAspectRatio(width: item.width, height: item.height)
        let badge = Self.badge(for: item)
        PPColor.linen
            .aspectRatio(ratio, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if let placeholder {
                    Image(uiImage: placeholder).resizable().scaledToFill()
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .topLeading) {
                if selectionMode && showOnDeviceRemovableBadge {
                    Self.onDeviceBadge(itemId: item.id)
                        .padding(6)
                }
            }
            .overlay(alignment: .topTrailing) {
                if selectionMode {
                    SelectBadge(selected: isSelected)
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Self.liveBadgeOverlay(for: item)
            }
            .overlay(alignment: .bottomTrailing) {
                switch badge {
                case .videoDuration(let text):
                    Text(text)
                        .font(PPFont.captionBold)
                        .foregroundStyle(PPColor.paper)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PPColor.surfaceDark.opacity(0.68), in: Capsule())
                        .padding(6)
                        .accessibilityHidden(true)
                case .videoPlay:
                    Image(systemName: "play.fill").font(PPFont.iconPlay)
                        .foregroundStyle(PPColor.paper)
                        .frame(width: 22, height: 22)
                        .background(PPColor.surfaceDark.opacity(0.62), in: Circle())
                        .padding(6)
                        .accessibilityHidden(true)
                case .live, .none:
                    EmptyView()
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.accessibilityLabel(for: item))
            .accessibilityAddTraits(.isButton)
            .task(id: item.id) {
                if placeholder == nil, let th = item.thumbhash {
                    placeholder = ThumbHashImageCache.shared.image(for: th)
                }
                image = try? await timeline.thumbnail(item, large: false)
            }
    }
}
