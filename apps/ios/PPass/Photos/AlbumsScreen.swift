import PPassCore
import SwiftUI

/// 「相册」一级页的状态模型（订阅 `albums.changed` + 离线快照优先）。
@MainActor
final class AlbumsModel: ObservableObject {
    @Published private(set) var albums: [AlbumSummaryV2] = []
    @Published private(set) var localScopeMirrors: [LocalScopeAlbumMirror] = []
    @Published private(set) var loading = false
    @Published private(set) var showingOfflineCache = false
    @Published private(set) var error: String?

    private var service: AlbumService?
    private var feed: TimelineLiveFeed?
    private var feedToken: UUID?

    func bind(_ service: AlbumService) {
        if self.service == nil { self.service = service }
    }

    func attach(_ feed: TimelineLiveFeed) {
        guard feedToken == nil else { return }
        self.feed = feed
        feedToken = feed.observe { [weak self] event in
            guard let self else { return }
            switch event {
            case .albumsChanged, .invalidated:
                Task { await self.refresh() }
            case .state(let state):
                if state.connected, (self.showingOfflineCache || self.error != nil) {
                    Task { await self.refresh() }
                }
            case .fallbackTick:
                break
            }
        }
    }

    func detach() {
        if let token = feedToken { feed?.remove(token) }
        feedToken = nil
    }

    func loadFirst() async {
        guard let service else { return }
        let cached = service.cachedAlbums()
        if !cached.isEmpty {
            albums = cached
            showingOfflineCache = true
        }
        localScopeMirrors = await service.localScopeMirrors()
        await refresh()
    }

    func refresh() async {
        guard let service else { return }
        loading = true
        defer { loading = false }
        localScopeMirrors = await service.localScopeMirrors()
        do {
            let fresh = try await service.listAlbums()
            albums = fresh
            showingOfflineCache = false
            error = nil
        } catch {
            if albums.isEmpty {
                self.error = String(describing: error)
            } else {
                showingOfflineCache = true
            }
        }
    }

    func sections(localNodeId: String?) -> AlbumSections {
        AlbumProjection.partitionAlbums(albums, localNodeId: localNodeId, localScopeMirrors: localScopeMirrors)
    }

    func createShared(name: String) async throws -> AlbumSummaryV2 {
        guard let service else { throw LiveTimeline.Failure.notPaired }
        let created = try await service.createSharedAlbum(name: name)
        await refresh()
        return created
    }

    func renameShared(albumId: String, name: String) async throws -> AlbumSummaryV2 {
        guard let service else { throw LiveTimeline.Failure.notPaired }
        let renamed = try await service.renameSharedAlbum(albumId: albumId, name: name)
        await refresh()
        return renamed
    }

    func deleteShared(albumId: String) async throws {
        guard let service else { throw LiveTimeline.Failure.notPaired }
        try await service.deleteSharedAlbum(albumId: albumId)
        await refresh()
    }
}

/// 独立「相册」一级页：无框圆角封面网格，分区展示「公共相册」与「我的相册」。
struct AlbumsScreen: View {
    enum Route: Hashable {
        case detail(AlbumSummaryV2)
        case cleanup(albumId: String, title: String)
    }

    @EnvironmentObject var app: AppModel
    @StateObject private var model = AlbumsModel()
    @State private var path: [Route] = []
    @State private var showCreateAlert = false
    @State private var newAlbumName = ""
    @State private var toast: String?

    private var isOnline: Bool { app.connection.status == .connected }
    private var localNodeId: String? { app.backend.timeline.localNodeId() }
    private var sections: AlbumSections { model.sections(localNodeId: localNodeId) }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !isOnline {
                        Text(L.s("albums_offline_readonly_hint"))
                            .font(PPFont.footnote)
                            .foregroundStyle(PPColor.ink40)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("albumsOfflineHint")
                    }

                    sectionsContent(app: app, sections: sections)
                }
                .padding(.horizontal, PPUI.Layout.photosGutter)
                .padding(.vertical, 12)
            }
            .refreshable { await model.refresh() }
            .ppScreen()
            .navigationTitle(L.s("tab_albums"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        if AlbumProjection.canCreateSharedAlbum(isOnline: isOnline) {
                            newAlbumName = ""
                            showCreateAlert = true
                        } else {
                            toast = L.s("albums_offline_write_blocked")
                        }
                    } label: {
                        Label(L.s("albums_create_action"), systemImage: "plus")
                    }
                    .accessibilityIdentifier("albumsCreateButton")
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .detail(let album):
                    AlbumDetailScreen(
                        initialAlbum: album,
                        albumsModel: model,
                        onOpenCleanup: { albumId, title in
                            path.append(.cleanup(albumId: albumId, title: title))
                        }
                    )
                case .cleanup(let albumId, let title):
                    SafeCleanupScreen(
                        scope: .album(id: albumId),
                        scopeTitle: title
                    )
                    .toolbar(.hidden, for: .tabBar)
                }
            }
            .alert(L.s("albums_create_title"), isPresented: $showCreateAlert) {
                TextField(L.s("albums_name_placeholder"), text: $newAlbumName)
                Button(L.s("confirm_action")) {
                    let trimmed = newAlbumName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    Task {
                        do {
                            _ = try await model.createShared(name: trimmed)
                            Haptics.success()
                        } catch {
                            toast = L.s("albums_op_failed")
                            Haptics.failure()
                        }
                    }
                }
                Button(L.s("batch_cancel_action"), role: .cancel) {}
            }
            .ppToast($toast)
        }
        .task {
            model.bind(app.backend.albums)
            model.attach(app.backend.live)
            await model.loadFirst()
        }
        .onAppear { model.attach(app.backend.live) }
        .onDisappear { model.detach() }
    }

    @ViewBuilder
    internal func sectionsContent(app: AppModel, sections: AlbumSections) -> some View {
        albumSection(
            title: L.s("albums_section_shared"),
            emptyText: L.s("albums_shared_empty"),
            albums: sections.shared
        ) {
            Text(L.s("albums_section_shared"))
                .font(PPFont.headline)
                .foregroundStyle(PPColor.ink)
                .accessibilityAddTraits(.isHeader)
        }

        albumSection(
            title: L.s("albums_section_mine"),
            emptyText: L.s("albums_mine_empty"),
            albums: sections.mine
        ) {
            MyAlbumsSectionHeaderView(onOpenBackupScope: { app.openScopeEditor() })
        }
    }

    private func albumSection<Header: View>(
        title _: String,
        emptyText: String,
        albums: [AlbumSummaryV2],
        @ViewBuilder header: () -> Header
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            header()

            if albums.isEmpty {
                Text(emptyText)
                    .font(PPFont.subheadline)
                    .foregroundStyle(PPColor.ink40)
                    .padding(.vertical, 12)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 16) {
                    ForEach(albums) { album in
                        Button { path.append(.detail(album)) } label: {
                            AlbumCoverTile(album: album, timeline: app.backend.timeline)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("albumTile_\(album.albumId)")
                    }
                }
            }
        }
    }
}

/// 「我的相册」分组头部：标题 + 右侧「备份范围 ›」直达入口 + 来源只读副标题。
struct MyAlbumsSectionHeaderView: View {
    let onOpenBackupScope: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L.s("albums_section_mine"))
                    .font(PPFont.headline)
                    .foregroundStyle(PPColor.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button(action: onOpenBackupScope) {
                    HStack(spacing: 3) {
                        Text(L.s("backup_scope"))
                        Image(systemName: "chevron.right")
                            .font(PPFont.caption)
                            .accessibilityHidden(true)
                    }
                    .font(PPFont.subheadline)
                    .foregroundStyle(PPColor.ink60)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L.s("backup_scope"))
                .accessibilityIdentifier("albumsMineScopeButton")
            }
            Text(L.s("albums_mine_readonly_hint"))
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink40)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("albumsMineSubtitle")
        }
    }
}

/// 无边框 4:3 圆角封面 + 下方标题与张数副标题。
private struct AlbumCoverTile: View {
    let album: AlbumSummaryV2
    let timeline: TimelineSource
    @State private var cover: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PPColor.linen
                .aspectRatio(4 / 3, contentMode: .fit)
                .overlay {
                    if let cover {
                        Image(uiImage: cover).resizable().scaledToFill()
                    } else {
                        Image(systemName: album.kind == AlbumKind.shared ? "rectangle.stack" : "photo.on.rectangle")
                            .font(PPFont.iconAction)
                            .foregroundStyle(PPColor.ink40)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous))
            Text(album.name)
                .font(PPFont.subheadlineBold)
                .foregroundStyle(PPColor.ink)
                .lineLimit(1)
            Text(L.f("albums_item_count", Int(clamping: album.itemCount)))
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink40)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .task(id: album.coverHash ?? album.albumId) {
            guard let hash = album.coverHash, !hash.isEmpty else { cover = nil; return }
            let stub = TimelineItem(id: hash, takenAt: .distantPast, isVideo: false, width: nil, height: nil, bytes: nil, isMine: nil)
            cover = try? await timeline.thumbnail(stub, large: false)
        }
    }
}

/// 相册详情页：支持多选批量存回/分享、公共相册在线加图/移出/改名/删相册（删相册二次确认仅删引用不删原图）。
struct AlbumDetailScreen: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    let initialAlbum: AlbumSummaryV2
    @ObservedObject var albumsModel: AlbumsModel
    var onOpenCleanup: ((String, String) -> Void)? = nil

    @State private var album: AlbumSummaryV2
    @State private var entries: [AlbumEntry] = []
    @State private var loading = false
    @State private var loadFailed = false
    @State private var viewer: ViewerSession?
    @State private var multiSelect = MultiSelectState()
    @State private var batchBusy = false
    @State private var batchStatus: BatchBusyStatus?
    @State private var sharePayload: BatchMediaActions.PreparedSharePayload?
    @State private var showAddPhotosSheet = false
    @State private var showRenameAlert = false
    @State private var renameText = ""
    @State private var showDeleteConfirm = false
    @StateObject private var deviceRemoval = DeviceRemovalController()
    @State private var toast: String?

    init(
        initialAlbum: AlbumSummaryV2,
        albumsModel: AlbumsModel,
        onOpenCleanup: ((String, String) -> Void)? = nil
    ) {
        self.initialAlbum = initialAlbum
        self.albumsModel = albumsModel
        self.onOpenCleanup = onOpenCleanup
        _album = State(initialValue: initialAlbum)
    }

    private var isOnline: Bool { app.connection.status == .connected }
    private var localNodeId: String? { app.backend.timeline.localNodeId() }
    private var permissions: AlbumPermissions {
        AlbumProjection.permissions(for: album, localNodeId: localNodeId, isOnline: isOnline)
    }

    private var removableSelected: [String] {
        AlbumProjection.removableHashes(
            in: album,
            entries: entries,
            selectedHashes: multiSelect.selectedHashes,
            localNodeId: localNodeId,
            isOnline: isOnline
        )
    }

    private var selectedItems: [TimelineItem] {
        entries.map(\.item).filter { multiSelect.selectedHashes.contains($0.id) }
    }

    private var removableOnPhoneCount: Int {
        guard multiSelect.active, !multiSelect.selectedHashes.isEmpty, !app.backend.isDemo else { return 0 }
        return app.cleanupProjection.batchEligibility(forHashes: Array(multiSelect.selectedHashes)).eligibleCandidates.count
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isOnline {
                Text(L.s("albums_offline_readonly_hint"))
                    .font(PPFont.footnote)
                    .foregroundStyle(PPColor.ink40)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, PPUI.Layout.photosGutter)
                    .padding(.vertical, 8)
            }

            switch app.albumCleanupEntryKind(for: album, localNodeId: localNodeId) {
            case .hidden:
                EmptyView()
            case .folderReadOnlySummary:
                SafeCleanupFolderReadOnlyBanner()
            case .cleanupEntry(let entryState):
                SafeCleanupAlbumInlineBanner(
                    entryState: entryState,
                    onTapCleanup: {
                        if app.requireWriteOrPresentBuyout() {
                            onOpenCleanup?(app.resolvedSourceAlbumId(for: album), album.name)
                        }
                    },
                    onRetryCapability: {
                        app.refreshSafeCleanupSummary()
                    }
                )
            }

            content

            if multiSelect.active {
                BatchActionBar(
                    selectedCount: multiSelect.count,
                    busy: batchBusy || deviceRemoval.isBusy,
                    busyStatus: deviceRemoval.isBusy ? .removingFromPhone : batchStatus,
                    canAddToShared: false,
                    canRemoveFromAlbum: !removableSelected.isEmpty,
                    removableOnPhoneCount: removableOnPhoneCount,
                    onSave: { Task { await runBatchSave() } },
                    onShare: { Task { await runBatchShare() } },
                    onAddToShared: nil,
                    onRemoveFromAlbum: permissions.isShared ? { Task { await runBatchRemove() } } : nil,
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
        .navigationTitle(multiSelect.active ? L.f("batch_selected_count", multiSelect.count) : album.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .ppAlbumDetailToolbar(
            permissions: permissions,
            hasItems: !entries.isEmpty,
            multiSelectActive: multiSelect.active,
            onCancelMultiSelect: { multiSelect = multiSelect.cleared() },
            onAddPhotos: {
                if permissions.canAddItems {
                    showAddPhotosSheet = true
                } else {
                    toast = L.s("albums_offline_write_blocked")
                }
            },
            onEnterMultiSelect: { multiSelect = multiSelect.enteringEmpty() },
            onRename: {
                if permissions.canRename {
                    renameText = album.name
                    showRenameAlert = true
                } else {
                    toast = L.s("albums_offline_write_blocked")
                }
            },
            onDelete: {
                if permissions.canDelete {
                    showDeleteConfirm = true
                } else {
                    toast = L.s("albums_offline_write_blocked")
                }
            }
        )
        .task { await loadItems() }
        .onChange(of: multiSelect.active) { active in
            if active { app.refreshCleanupProjection() }
        }
        .onChange(of: deviceRemoval.toast) { nextToast in
            if let nextToast {
                toast = nextToast
                deviceRemoval.toast = nil
            }
        }
        .onDisappear {
            deviceRemoval.cancelActiveWork()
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
        .sheet(isPresented: $showAddPhotosSheet) {
            AddPhotosToAlbumSheet(
                albumName: album.name,
                existingHashes: Set(entries.map(\.item.id)),
                timeline: app.backend.timeline
            ) { hashes in
                Task { await addPhotos(hashes) }
            }
        }
        .alert(L.s("albums_rename_title"), isPresented: $showRenameAlert) {
            TextField(L.s("albums_name_placeholder"), text: $renameText)
            Button(L.s("confirm_action")) {
                let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                Task {
                    do {
                        album = try await albumsModel.renameShared(albumId: album.albumId, name: trimmed)
                        Haptics.success()
                    } catch {
                        toast = L.s("albums_op_failed")
                        Haptics.failure()
                    }
                }
            }
            Button(L.s("batch_cancel_action"), role: .cancel) {}
        }
        .alert(L.f("albums_delete_confirm_title", album.name), isPresented: $showDeleteConfirm) {
            Button(L.s("albums_delete_action"), role: .destructive) {
                Task {
                    do {
                        try await albumsModel.deleteShared(albumId: album.albumId)
                        Haptics.success()
                        dismiss()
                    } catch {
                        toast = L.s("albums_op_failed")
                        Haptics.failure()
                    }
                }
            }
            Button(L.s("batch_cancel_action"), role: .cancel) {}
        } message: {
            Text(L.s("albums_delete_confirm_body"))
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
        .ppToast($toast)
    }

    @ViewBuilder private var content: some View {
        if loading && entries.isEmpty {
            PPStateMessage(text: L.s("photos_loading"), loading: true)
        } else if entries.isEmpty {
            PPStateMessage(
                text: L.s(!isOnline && loadFailed ? "albums_detail_offline_empty" : "albums_detail_empty"),
                symbol: "photo.on.rectangle"
            )
        } else {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4) {
                    ForEach(entries) { entry in
                        let selected = multiSelect.selectedHashes.contains(entry.item.id)
                        Thumb(
                            item: entry.item,
                            timeline: app.backend.timeline,
                            selectionMode: multiSelect.active,
                            isSelected: selected,
                            showOnDeviceRemovableBadge: multiSelect.active
                                && !app.backend.isDemo
                                && app.cleanupProjection.eligibility(forHash: entry.item.id).isEligible
                        )
                        .onTapGesture {
                            if multiSelect.active {
                                multiSelect = multiSelect.toggling(entry.item.id)
                                Haptics.selection()
                            } else if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                                app.refreshCleanupProjection()
                                viewer = ViewerSession(items: entries.map(\.item), start: idx)
                            }
                        }
                        .onLongPressGesture {
                            if !multiSelect.active {
                                multiSelect = multiSelect.entering(with: entry.item.id)
                                Haptics.selection()
                            }
                        }
                    }
                }
                .padding(.horizontal, PPUI.Layout.photosGutter)
                .padding(.vertical, 8)
            }
            .refreshable { await loadItems() }
        }
    }

    private func loadItems() async {
        loading = true
        defer { loading = false }
        do {
            let page = try await app.backend.albums.items(albumId: album.albumId, cursor: nil)
            entries = page.entries
            loadFailed = false
            multiSelect = multiSelect.retainingVisible(Set(entries.map(\.item.id)))
        } catch {
            loadFailed = true
        }
    }

    private func addPhotos(_ hashes: [String]) async {
        guard !hashes.isEmpty else { return }
        do {
            let added = try await app.backend.albums.addItems(albumId: album.albumId, hashes: hashes)
            toast = L.f("albums_added_notice", added)
            Haptics.success()
            await loadItems()
            await albumsModel.refresh()
        } catch {
            toast = L.s("albums_op_failed")
            Haptics.failure()
        }
    }

    private func runBatchRemove() async {
        let hashes = removableSelected
        guard !hashes.isEmpty, !batchBusy else { return }
        batchBusy = true
        batchStatus = .removingFromAlbum
        defer {
            batchBusy = false
            batchStatus = nil
        }
        do {
            let removed = try await app.backend.albums.removeItems(albumId: album.albumId, hashes: hashes)
            toast = L.f("albums_removed_notice", removed)
            multiSelect = multiSelect.cleared()
            Haptics.success()
            await loadItems()
            await albumsModel.refresh()
        } catch {
            toast = L.s("albums_op_failed")
            Haptics.failure()
        }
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
}

/// INV-2：相册详情顶栏「更多」菜单内部条目（对齐 Android `DropdownMenu`，不含已提升为顶栏 `+` 按钮的加图项）。
struct AlbumDetailMoreMenuItems: View {
    let actions: AlbumDetailTopBarActions
    let onEnterMultiSelect: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        if actions.menuShowSelect {
            Button(action: onEnterMultiSelect) {
                Label(L.s("batch_select_action"), systemImage: "checkmark.circle")
            }
        }
        if actions.menuShowRename {
            Button(action: onRename) {
                Label(L.s("albums_rename_action"), systemImage: "pencil")
            }
        }
        if actions.menuShowDelete {
            Button(role: .destructive, action: onDelete) {
                Label(L.s("albums_delete_action"), systemImage: "trash")
            }
        }
    }
}

/// INV-2：相册详情顶栏动作组（非多选态只露 `[+ 添加]` 与 `[... 更多]`，将多选/重命名/删除收进更多菜单）。
/// 直接挂载内联 `ToolbarItemGroup`（不使用外层 `HStack`，也不套自定义 `ToolbarContent` struct 避免 pushed destination
/// 在 `@State` 异步加载出照片后漏刷导航栏胶囊）。
extension View {
    func ppAlbumDetailToolbar(
        permissions: AlbumPermissions,
        hasItems: Bool,
        multiSelectActive: Bool,
        onCancelMultiSelect: @escaping () -> Void,
        onAddPhotos: @escaping () -> Void,
        onEnterMultiSelect: @escaping () -> Void,
        onRename: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) -> some View {
        let actions = AlbumProjection.detailTopBarActions(
            permissions: permissions,
            hasItems: hasItems,
            multiSelectActive: multiSelectActive
        )
        return self.toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if multiSelectActive {
                    Button(L.s("batch_cancel_action"), action: onCancelMultiSelect)
                        .accessibilityIdentifier("albumDetailCancelButton")
                } else {
                    if actions.showAddPhotos {
                        Button(action: onAddPhotos) {
                            Image(systemName: "plus")
                                .foregroundStyle(permissions.canAddItems ? PPColor.ink : PPColor.ink40)
                        }
                        .accessibilityLabel(L.s("albums_add_photos_action"))
                        .accessibilityIdentifier("albumDetailAddButton")
                    }
                    if actions.showMoreMenu {
                        Menu {
                            AlbumDetailMoreMenuItems(
                                actions: actions,
                                onEnterMultiSelect: onEnterMultiSelect,
                                onRename: onRename,
                                onDelete: onDelete
                            )
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .foregroundStyle(PPColor.ink)
                        }
                        .accessibilityLabel(L.s("source_more_actions"))
                        .accessibilityIdentifier("albumDetailMenu")
                    }
                }
            }
        }
    }
}

/// 从图库挑选照片加入公共相册的轻量弹窗。
private struct AddPhotosToAlbumSheet: View {
    let albumName: String
    let existingHashes: Set<String>
    let timeline: TimelineSource
    let onConfirm: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [TimelineItem] = []
    @State private var selected: Set<String> = []
    @State private var loading = false

    var body: some View {
        NavigationStack {
            Group {
                if loading && candidates.isEmpty {
                    PPStateMessage(text: L.s("photos_loading"), loading: true)
                } else if candidates.isEmpty {
                    PPStateMessage(
                        text: L.s(existingHashes.isEmpty ? "home_empty_albums" : "albums_add_photos_all_added"),
                        symbol: "photo.on.rectangle"
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4) {
                            ForEach(candidates) { item in
                                Thumb(
                                    item: item,
                                    timeline: timeline,
                                    selectionMode: true,
                                    isSelected: selected.contains(item.id)
                                )
                                .onTapGesture {
                                    if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
                                    Haptics.selection()
                                }
                            }
                        }
                        .padding(.horizontal, PPUI.Layout.photosGutter)
                        .padding(.vertical, 8)
                    }
                }
            }
            .ppScreen()
            .navigationTitle(L.s("albums_add_photos_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L.s("batch_cancel_action")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L.s("confirm_action")) {
                        let picked = Array(selected)
                        dismiss()
                        onConfirm(picked)
                    }
                    .disabled(selected.isEmpty)
                }
            }
            .task {
                loading = true
                defer { loading = false }
                let offline = timeline.cachedOfflineItems().filter { !existingHashes.contains($0.id) }
                if !offline.isEmpty { candidates = offline }
                if let page = try? await timeline.page(cursor: nil, reason: .open) {
                    candidates = page.items.filter { !existingHashes.contains($0.id) }
                }
            }
        }
    }
}
