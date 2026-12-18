import SwiftUI
import PPassCore
import PPassMedia

/// 备份范围选择页：时间档、相册与按需展示的文件夹共享同一保存动作。
struct BucketScreen: View {
    let firstTime: Bool
    let onDone: (Set<String>, Set<String>, Bool) -> Void
    @EnvironmentObject var app: AppModel
    @State private var albums: [AlbumBucket]?
    @State private var checked: Set<String> = []
    @State private var wantsAll = false
    @State private var savedSince: BackupSince?
    @State private var known: Set<String> = []
    @State private var error: String?
    @State private var folders: [FolderSourceInfo] = []
    @State private var showingAddPicker = false
    @State private var reauthTarget: FolderSourceInfo?
    @State private var removeTarget: FolderSourceInfo?
    @State private var folderBusy = false
    @State private var hasLoaded = false

    var body: some View {
        content
            .navigationTitle(L.s("backup_scope"))
            .ppNavBar()
            .ppScreen()
            .navigationBarTitleDisplayMode(.large)
            .safeAreaInset(edge: .bottom, spacing: 0) { if albums != nil, error == nil { footer } }
            .toolbar(firstTime ? .automatic : .hidden, for: .tabBar) // 选范围是一次完整任务，底部主按钮占位
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        if app.requireWriteOrPresentBuyout() {
                            showingAddPicker = true
                        }
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    .disabled(folderBusy || albums == nil)
                    .accessibilityLabel(L.s("folder_sources_add"))
                    .accessibilityIdentifier("folderSourceAdd")
                }
            }
            .task { await load() }
            .onChange(of: app.access) { _ in Task { await load() } }
            .sheet(isPresented: $showingAddPicker) {
                FolderPicker { url in Task { await addFolder(url) } }
            }
            .sheet(item: $reauthTarget) { target in
                FolderPicker { url in Task { await reauthorize(target, at: url) } }
            }
            .alert(L.f("folder_sources_remove_confirm_title", removeTarget?.displayName ?? ""), isPresented: Binding(
                get: { removeTarget != nil }, set: { if !$0 { removeTarget = nil } })) {
                Button(L.s("folder_sources_remove"), role: .destructive) {
                    if let target = removeTarget {
                        removeTarget = nil
                        Task { await remove(target) }
                    }
                }
                Button(L.s("cancel"), role: .cancel) { removeTarget = nil }
            } message: { Text(L.s("folder_sources_remove_confirm_body")) }
    }

    @ViewBuilder private var content: some View {
        if let error {
            PPStateMessage(text: error, symbol: "exclamationmark.triangle", actionTitle: L.s("try_again")) { Task { await load() } }
        } else if let albums {
            let visible = Self.visibleAlbums(albums, checked: checked, photoAccess: app.access)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    timeSection
                    if Self.notice(for: app.access) == .noAccess { noAccess }
                    if albums.isEmpty, folders.isEmpty, Self.notice(for: app.access) != .noAccess {
                        Text(L.s("bucket_empty")).font(PPFont.sans(15, relativeTo: .subheadline)).foregroundStyle(PPColor.ink40)
                            .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    if !visible.isEmpty {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2), spacing: 10) {
                            ForEach(visible) { album in card(album) }
                        }
                    }
                    if Self.showsFolderSection(folders: folders) {
                        folderSection
                    }
                }
                .padding(.horizontal, 24).padding(.top, 6).padding(.bottom, 14)
            }
        } else {
            PPStateMessage(text: L.s("bucket_loading"), loading: true)
        }
    }

    enum AccessNotice: Equatable { case none, noAccess }

    /// 完整授权才把相册当成自动备份来源；有限与拒绝统一为「相册未完整授权」。
    static func notice(for access: MediaAccess) -> AccessNotice {
        access == .full ? .none : .noAccess
    }

    static func noticeTitleKey(for access: MediaAccess) -> String? {
        notice(for: access) == .noAccess ? "scope_album_no_access_title" : nil
    }

    /// 未完整授权时只展示已勾选相册供取消；列表中不可见的已保存相册仍留在 checked，防止静默丢范围。
    static func visibleAlbums(_ albums: [AlbumBucket], checked: Set<String>, photoAccess: MediaAccess) -> [AlbumBucket] {
        guard photoAccess != .full else { return albums }
        return albums.filter { checked.contains($0.id) }
    }

    static func showsFolderSection(folders: [FolderSourceInfo]) -> Bool {
        !folders.isEmpty
    }

    static func selectedCounts(albums: [AlbumBucket], folders: [FolderSourceInfo], checked: Set<String>,
                               photoAccess: MediaAccess) -> (albums: Int, folders: Int) {
        let albumCount: Int
        if photoAccess == .full {
            let availableIds = Set(albums.map(\.id))
            albumCount = checked.filter { !$0.hasPrefix("folder:") && availableIds.contains($0) }.count
        } else {
            albumCount = checked.filter { !$0.hasPrefix("folder:") }.count
        }
        let folderCount = folders.filter { checked.contains(FolderMediaSource.bucketId(sourceId: $0.id)) }.count
        return (albumCount, folderCount)
    }

    static func actionButtonTitle(firstTime: Bool, albumCount: Int, folderCount: Int,
                                  bundle: Bundle? = nil, locale: Locale? = nil) -> String {
        let resolvedLocale = locale ?? L.currentLocale
        let base = L.s(firstTime ? "bucket_start" : "bucket_save", bundle: bundle)
        let albumPart = albumCount > 0 ? String(format: L.s("backup_scope_n", bundle: bundle), locale: resolvedLocale, arguments: [albumCount]) : nil
        let folderPart = folderCount > 0 ? String(format: L.s("backup_scope_folder_n", bundle: bundle), locale: resolvedLocale, arguments: [folderCount]) : nil
        let summary = [albumPart, folderPart].compactMap { $0 }.joined(separator: " · ")
        if summary.isEmpty {
            return String(format: L.s("bucket_action_empty", bundle: bundle), locale: resolvedLocale, arguments: [base])
        }
        return String(format: L.s("bucket_action_with_summary", bundle: bundle), locale: resolvedLocale, arguments: [base, summary])
    }

    /// 首次加载不预选任何来源；已保存但当前不可见的相册保留在集合中，避免权限切换后丢范围。
    static func initialSelectionWithUnavailable(saved: Set<String>?, availableAlbums: Set<String>,
                                                cameraAlbum: String?) -> Set<String> {
        guard let saved else { return [] }
        let visible = ScopePolicy.initialSelection(saved: saved, available: availableAlbums, cameraAlbum: cameraAlbum)
        let invisibleSaved = saved.filter { !$0.hasPrefix("folder:") && !availableAlbums.contains($0) }
        return visible.union(invisibleSaved)
    }

    /// 授权刷新仅更新编辑态：保留已保存与仍可见的未保存勾选，不覆盖用户取消选择也不写持久范围。
    static func selectionForReload(current: Set<String>, saved: Set<String>?, availableAlbums: Set<String>,
                                   availableFolders: Set<String>, photoAccess: MediaAccess) -> Set<String> {
        current.filter { id in
            if id.hasPrefix("folder:") { return availableFolders.contains(id) }
            if saved?.contains(id) == true { return true }
            if photoAccess == .full { return true }
            return availableAlbums.contains(id)
        }
    }

    private var noAccess: some View {
        let presentation = PhotoAccessPresentation.of(PhotoKitAuthorization().currentLevel())
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            Text(L.s("scope_album_no_access_title"))
                .font(PPFont.sans(15, .semibold, relativeTo: .subheadline))
                .foregroundStyle(PPColor.ink)
            Text(L.s("scope_album_no_access_body"))
                .font(PPFont.sans(13, relativeTo: .footnote))
                .foregroundStyle(PPColor.ink40)
                .fixedSize(horizontal: false, vertical: true)
            switch presentation.notice?.action {
            case .requestAccess:
                noticeActionButton(L.s("scope_album_no_access_action")) {
                    Task {
                        let granted = await app.backend.media.requestAccess()
                        AppLog.log("scope: photo access after prompt=\(granted)")
                        app.refreshAccess()
                        await load()
                    }
                }
                .accessibilityIdentifier("bucketRequestAccess")
                .padding(.top, 4)
            case .openAppSettings:
                noticeActionButton(L.s("auto_backup_blocked_action")) { app.openAppSettings() }
                    .accessibilityIdentifier("bucketOpenSettings")
                    .padding(.top, 4)
            case nil:
                EmptyView()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.actBg, in: shape)
    }

    private func noticeActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(PPFont.sans(15, .bold, relativeTo: .subheadline))
                .foregroundStyle(PPColor.act)
                .padding(.horizontal, 20)
                .frame(height: 40)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(PPColor.act.opacity(0.4), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func kindBadge(symbol: String, label: String) -> some View {
        Image(systemName: symbol)
            .font(PPFont.iconBadge)
            .foregroundStyle(PPColor.ink)
            .padding(6)
            .background(PPColor.paper.opacity(0.92), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(8)
            .accessibilityLabel(label)
    }

    private func card(_ album: AlbumBucket) -> some View {
        let on = checked.contains(album.id)
        return Button {
            if on { checked.remove(album.id) } else { checked.insert(album.id) }
            Haptics.selection()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                AlbumCover(album: album)
                    .overlay(alignment: .topTrailing) { SelectBadge(selected: on).padding(8) }
                    .overlay(alignment: .bottomLeading) { kindBadge(symbol: "photo.on.rectangle", label: L.s("source_kind_album")) }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(album.name ?? L.s("bucket_unnamed")).font(PPFont.sans(14.5, .semibold, relativeTo: .subheadline))
                            .foregroundStyle(PPColor.ink).lineLimit(1)
                        Spacer(minLength: 0)
                        if !known.isEmpty, !known.contains(album.id) {
                            Text(L.s("bucket_new")).font(PPFont.sans(11, .bold, relativeTo: .caption2)).foregroundStyle(PPColor.waiting)
                        }
                    }
                    Text(L.f("bucket_count", album.count)).font(PPFont.sans(12.5, relativeTo: .caption)).foregroundStyle(PPColor.ink40)
                }
                .padding(.init(top: 9, leading: 12, bottom: 11, trailing: 12))
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
        .modifier(SourceCardChrome(selected: on))
    }

    private var folderSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L.s("scope_folders_section"))
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink60)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("folderSectionHeader")

            VStack(spacing: 0) {
                ForEach(Array(folders.enumerated()), id: \.element.id) { index, folder in
                    if index > 0 { PPDivider() }
                    folderRow(folder)
                }
            }
            .background(PPColor.paper, in: RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous)
                    .strokeBorder(PPColor.border, lineWidth: 1)
            )
        }
        .padding(.top, 4)
    }

    private func folderRow(_ source: FolderSourceInfo) -> some View {
        let id = FolderMediaSource.bucketId(sourceId: source.id)
        let on = checked.contains(id)
        let needsAuth = !source.available
        return HStack(alignment: .center, spacing: 10) {
            Button {
                if on { checked.remove(id) } else { checked.insert(id) }
                Haptics.selection()
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    SelectBadge(selected: on)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(PPFont.iconBadge)
                                .foregroundStyle(needsAuth ? PPColor.act : PPColor.ink60)
                                .accessibilityLabel(L.s("source_kind_folder"))
                            Text(source.displayName)
                                .font(PPFont.sans(15, .semibold, relativeTo: .subheadline))
                                .foregroundStyle(PPColor.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .accessibilityIdentifier("folderSourceName")
                        }
                        Text(needsAuth ? L.s("folder_sources_status_wait") : L.f("bucket_count", source.count))
                            .font(PPFont.footnote)
                            .foregroundStyle(needsAuth ? PPColor.act : PPColor.ink40)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(on ? [.isSelected] : [])
            .accessibilityValue(L.s(on ? "source_selected" : "source_unselected"))

            if needsAuth {
                Button(L.s("folder_sources_reauth")) {
                    if app.requireWriteOrPresentBuyout() { reauthTarget = source }
                }
                    .font(PPFont.sans(13, .bold, relativeTo: .footnote))
                    .foregroundStyle(PPColor.act)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 36)
                    .background(PPColor.actBg, in: RoundedRectangle(cornerRadius: PPRadius.controlSm, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: PPRadius.controlSm, style: .continuous)
                            .strokeBorder(PPColor.act.opacity(0.45), lineWidth: 1)
                    )
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("folderSourceReauthDirect")
            }

            Menu {
                if needsAuth {
                    Button(L.s("folder_sources_reauth")) {
                        if app.requireWriteOrPresentBuyout() { reauthTarget = source }
                    }
                        .accessibilityIdentifier("folderSourceReauth")
                }
                Button(L.s("folder_sources_remove"), role: .destructive) { removeTarget = source }
                    .accessibilityIdentifier("folderSourceRemove")
            } label: {
                Image(systemName: "ellipsis")
                    .font(PPFont.iconAction)
                    .foregroundStyle(PPColor.ink60)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L.s("source_more_actions"))
            .accessibilityIdentifier("folderSourceMore")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 10)
        .disabled(folderBusy)
    }

    private func addFolder(_ url: URL) async {
        guard app.requireWriteOrPresentBuyout() else { return }
        let before = Set(folders.map(\.id))
        _ = await runFolder("folder-add", failureKey: "folder_sources_add_failed", operation: {
            try await app.backend.engine.addFolderSource(at: url, displayName: url.lastPathComponent)
        }, apply: { updated in
            if let added = updated.first(where: { !before.contains($0.id) }) {
                checked.insert(FolderMediaSource.bucketId(sourceId: added.id))
            }
        })
    }

    private func reauthorize(_ target: FolderSourceInfo, at url: URL) async {
        guard app.requireWriteOrPresentBuyout() else { return }
        _ = await runFolder("folder-reauth", failureKey: "folder_sources_reauth_failed") {
            try await app.backend.engine.reauthorizeFolderSource(id: target.id, at: url)
        }
    }

    private func remove(_ target: FolderSourceInfo) async {
        _ = await runFolder("folder-remove", failureKey: "folder_sources_remove_failed",
                            operation: { try await app.backend.engine.removeFolderSource(id: target.id) }, apply: { _ in
            checked.remove(FolderMediaSource.bucketId(sourceId: target.id))
        })
    }

    @discardableResult
    private func runFolder(_ what: String, failureKey: String, operation: () async throws -> Void,
                           apply: ([FolderSourceInfo]) -> Void = { _ in }) async -> Bool {
        guard !folderBusy else { return false }
        folderBusy = true
        defer { folderBusy = false }
        do {
            try await operation()
            AppLog.log("\(what): ok")
        } catch EntitlementGateError.readOnlyBlocked {
            app.presentBuyout(trigger: .expiredGate)
            return false
        } catch {
            AppLog.log("\(what): failed: \(error)")
            app.notice = UserNotice(message: L.s(failureKey))
            return false
        }
        let updated = await app.backend.engine.folderSources()
        folders = updated
        apply(updated)
        app.refreshFolderCount()
        return true
    }

    private var timeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L.s("scope_time_section"))
                .font(PPFont.footnote)
                .foregroundStyle(PPColor.ink60)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("bucketTimeSection")
            Picker(L.s("scope_time_section"), selection: $wantsAll) {
                Text(Self.sinceOptionLabel(savedSince, now: Date())).tag(false)
                Text(L.s("scope_time_all")).tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("bucketSince")
        }
    }

    /// 「某天起的照片」选项：保存过某天用该天，否则用今天（保存时按当天零点落盘）。
    static func sinceOptionLabel(_ saved: BackupSince?, now: Date, calendar: Calendar = .current, locale: Locale = L.currentLocale) -> String {
        let start: Date
        if case .since(let ms)? = saved {
            start = Date(timeIntervalSince1970: Double(ms) / 1000)
        } else {
            start = calendar.startOfDay(for: now)
        }
        return L.f("scope_time_since_date", SettingsScreen.scopeDate(start, calendar: calendar, locale: locale))
    }

    private var footer: some View {
        let counts = Self.selectedCounts(albums: albums ?? [], folders: folders, checked: checked, photoAccess: app.access)
        let title = Self.actionButtonTitle(firstTime: firstTime, albumCount: counts.albums, folderCount: counts.folders)
        return PPButton(title: title, height: 60, fontSize: 18) {
            let knownSources = Set((albums ?? []).map(\.id)).union(folders.map { FolderMediaSource.bucketId(sourceId: $0.id) })
            onDone(checked, knownSources, wantsAll)
        }
        .disabled(folderBusy)
        .padding(.horizontal, 24).padding(.vertical, 14)
        .background(PPColor.paper.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { PPDivider() }
    }

    private func load() async {
        error = nil
        do {
            let list = try await app.backend.media.albums()
            guard !Task.isCancelled else { return }
            app.refreshAccess() // 读相册时可能刚弹过系统照片权限框（时间档初值看这一档，所以要在下面之前）
            known = app.backend.media.knownAlbums()
            let saved = try app.backend.media.savedScope() // 读失败走下面的 catch（显示错误 + 重试），不当成「从未保存」
            let folderList = await app.backend.engine.folderSources()
            guard !Task.isCancelled else { return }
            let folderIds = Set(folderList.map { FolderMediaSource.bucketId(sourceId: $0.id) })
            if hasLoaded {
                // 已保存来源保留在编辑态（含当前不可见的）；本次未保存勾选只在能展示时保留；不写持久 scope。
                checked = Self.selectionForReload(current: checked, saved: saved, availableAlbums: Set(list.map(\.id)),
                                                  availableFolders: folderIds, photoAccess: app.access)
            } else {
                let selectedAlbums = Self.initialSelectionWithUnavailable(saved: saved, availableAlbums: Set(list.map(\.id)),
                                                                          cameraAlbum: list.first(where: \.isCameraAlbum)?.id)
                let selectedFolders = ScopePolicy.initialFolderSelection(saved: saved, known: known, available: folderIds)
                checked = checked.union(selectedAlbums).union(selectedFolders)
            }
            // 时间档只在首次进入时初始化；授权刷新不覆盖用户尚未保存的选择。
            if !hasLoaded {
                let since = try app.backend.media.savedSince()
                savedSince = since
                wantsAll = ScopePolicy.initialWantsAll(saved: since, partialAccess: app.access == .partial)
            }
            folders = folderList
            albums = list
            hasLoaded = true
        } catch {
            guard !Task.isCancelled else { return }
            AppLog.log("scope: load failed: \(error)")
            self.error = L.s("command_failed")
        }
    }
}

struct SourceCardChrome: ViewModifier {
    let selected: Bool

    var cornerRadius: CGFloat { 16 }
    var backgroundColor: Color { selected ? PPColor.paper : PPColor.linen }
    var borderColor: Color { PPColor.border }
    var borderLineWidth: CGFloat { 1 }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return content
            .background(backgroundColor, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(borderColor, lineWidth: borderLineWidth))
    }
}

struct SelectBadge: View {
    let selected: Bool

    var diameter: CGFloat { 22 }
    var fillColor: Color { selected ? PPColor.ink : PPColor.paperDim }
    var unselectedBorderColor: Color { PPColor.borderStrong }
    var unselectedBorderWidth: CGFloat { 1.5 }

    var body: some View {
        ZStack {
            Circle().fill(fillColor)
            if selected {
                Image(systemName: "checkmark").font(PPFont.iconCheckSmall).foregroundStyle(PPColor.paper)
            } else {
                Circle().strokeBorder(unselectedBorderColor, lineWidth: unselectedBorderWidth)
            }
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}

private struct AlbumCover: View {
    let album: AlbumBucket
    @EnvironmentObject var app: AppModel
    @State private var image: UIImage?

    var body: some View {
        PPColor.linen
            .aspectRatio(1.6, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .task(id: "\(album.id)|\(album.coverAssetId ?? "")") {
                let loaded = await app.backend.media.cover(album, side: 120)
                guard !Task.isCancelled else { return }
                image = loaded
            }
    }
}
