import PPassCore
import SwiftUI

struct PhotosScreen: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject var app: AppModel
    @StateObject private var model = TimelineModel()
    @State private var viewer: ViewerSession?
    @State private var multiSelect = MultiSelectState()
    @State private var batchBusy = false
    @State private var sharePayload: BatchMediaActions.PreparedSharePayload?
    @State private var showAlbumPicker = false
    @State private var sharedAlbumsForPicker: [AlbumSummaryV2] = []
    @State private var toast: String?

    private var conn: ConnectionState { app.connection }
    private var isOnline: Bool { conn.status == .connected }
    private var selectedItems: [TimelineItem] {
        model.shown.filter { multiSelect.selectedHashes.contains($0.id) }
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
                    chips
                }
                disconnected
                if let hint = app.scopeEmptyHint { scopeEmptyLine(hint) }
                content
                if multiSelect.active {
                    BatchActionBar(
                        selectedCount: multiSelect.count,
                        busy: batchBusy,
                        canAddToShared: isOnline,
                        canRemoveFromAlbum: false,
                        onSave: { Task { await runBatchSave() } },
                        onShare: { Task { await runBatchShare() } },
                        onAddToShared: { Task { await openSharedAlbumPicker() } },
                        onRemoveFromAlbum: nil
                    )
                }
            }
            .ppScreen()
            .toolbar(.hidden, for: .navigationBar)
            .ppToast($toast)
        }
        .task { model.bind(app.backend.timeline); model.attach(app.backend.live); await model.loadFirst() }
        .onDisappear { model.detach() }
        .onAppear { model.attach(app.backend.live) }
        .onAppear {
            if LaunchRoute.current == .viewer || LaunchRoute.current == .video { model.openOnLoad = LaunchRoute.current }
            if LaunchRoute.current == .family { model.filter = .family }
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
                livePhotoViewing: app.backend.livePhotoViewing
            )
        }
        .sheet(item: $sharePayload, onDismiss: {
            sharePayload?.discardable.forEach(LiveTimeline.discardShared)
            sharePayload = nil
        }) { payload in
            ShareSheet(items: payload.urls)
        }
        .sheet(isPresented: $showAlbumPicker) {
            SharedAlbumPickerSheet(sharedAlbums: sharedAlbumsForPicker) { album in
                Task { await addSelectedToSharedAlbum(album) }
            }
        }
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

    private var chips: some View {
        HStack(spacing: 8) {
            ForEach(TimelineFilter.allCases, id: \.self) { f in
                let on = model.filter == f
                Button { model.filter = f } label: {
                    Text(L.s(f.key)).font(PPFont.sans(14, .semibold, relativeTo: .subheadline))
                        .foregroundStyle(on ? PPColor.paper : PPColor.ink60)
                        .padding(.horizontal, 16).frame(height: 36)
                        .background(on ? PPColor.ink : PPColor.linen, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            if !model.shown.isEmpty {
                Button(L.s("batch_select_action")) {
                    multiSelect = multiSelect.enteringEmpty()
                }
                .font(PPFont.subheadline)
                .foregroundStyle(PPColor.ink60)
                .accessibilityIdentifier("photosSelectButton")
            }
        }
        .padding(.horizontal, PPUI.Layout.photosGutter).padding(.top, topBannerShown ? 0 : 8).padding(.bottom, 12)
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
                                isSelected: multiSelect.selectedHashes.contains(item.id)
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
                        Text(section.title).font(PPFont.serif(18, .regular, relativeTo: .title3))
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
        viewer = ViewerSession(items: model.shown, start: index)
    }

    private func runBatchSave() async {
        guard !batchBusy else { return }
        batchBusy = true
        defer { batchBusy = false }
        let summary = await BatchMediaActions.saveBatch(items: selectedItems, timeline: app.backend.timeline, media: app.backend.media)
        toast = BatchMediaActions.saveSummaryText(summary)
        if summary.failed == 0 { Haptics.success() } else { Haptics.failure() }
        multiSelect = multiSelect.cleared()
    }

    private func runBatchShare() async {
        guard !batchBusy else { return }
        batchBusy = true
        defer { batchBusy = false }
        if let payload = await BatchMediaActions.prepareShare(items: selectedItems, timeline: app.backend.timeline) {
            sharePayload = payload
            multiSelect = multiSelect.cleared()
        } else {
            toast = L.s("batch_share_failed")
            Haptics.failure()
        }
    }

    private func openSharedAlbumPicker() async {
        guard isOnline else {
            toast = L.s("albums_offline_write_blocked")
            return
        }
        let all = (try? await app.backend.albums.listAlbums()) ?? app.backend.albums.cachedAlbums()
        sharedAlbumsForPicker = AlbumProjection.partitionAlbums(all, localNodeId: app.backend.timeline.localNodeId()).shared
        showAlbumPicker = true
    }

    private func addSelectedToSharedAlbum(_ album: AlbumSummaryV2) async {
        let hashes = Array(multiSelect.selectedHashes)
        guard !hashes.isEmpty, !batchBusy else { return }
        batchBusy = true
        defer { batchBusy = false }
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
    @State private var image: UIImage?
    @State private var placeholder: UIImage?

    private var durationText: String? {
        item.isVideo ? VideoDurationFormatter.format(durationMs: item.durationMs) : nil
    }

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

    static func accessibilityLabel(for item: TimelineItem) -> String {
        L.s(item.isVideo ? "a11y_thumb_video" : (item.isLivePhoto ? "a11y_thumb_live_photo" : "a11y_thumb_photo"))
    }

    /// 固定列数照片网格统一使用 1:1 正方形单元格裁切填充，避免同行横竖图高矮参差。
    static func tileAspectRatio(width: Int?, height: Int?) -> CGFloat {
        1
    }

    var body: some View {
        let ratio = Self.tileAspectRatio(width: item.width, height: item.height)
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
            .overlay(alignment: .topTrailing) {
                if selectionMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(PPFont.iconAction)
                        .foregroundStyle(isSelected ? PPColor.ink : PPColor.paper)
                        .background(
                            Circle()
                                .fill(isSelected ? PPColor.paper : PPColor.surfaceDark.opacity(0.42))
                                .padding(2)
                        )
                        .padding(6)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if item.isLivePhoto {
                    HStack(spacing: 3) {
                        Image(systemName: "livephoto")
                            .font(PPFont.iconBadge)
                        Text(L.s("ios_live_photo_badge"))
                            .font(PPFont.captionBold)
                    }
                    .foregroundStyle(PPColor.paper)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(PPColor.surfaceDark.opacity(0.68), in: Capsule())
                    .padding(6)
                    .accessibilityHidden(true)
                    .accessibilityIdentifier("thumbLiveBadge_\(item.id)")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if item.isVideo {
                    if let durationText {
                        Text(durationText)
                            .font(PPFont.captionBold)
                            .foregroundStyle(PPColor.paper)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(PPColor.surfaceDark.opacity(0.68), in: Capsule())
                            .padding(6)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "play.fill").font(PPFont.iconPlay)
                            .foregroundStyle(PPColor.paper)
                            .frame(width: 22, height: 22)
                            .background(PPColor.surfaceDark.opacity(0.62), in: Circle())
                            .padding(6)
                            .accessibilityHidden(true)
                    }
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
