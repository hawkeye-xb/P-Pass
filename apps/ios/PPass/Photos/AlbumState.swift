import Foundation
import PPassCore

/// 公共相册 / 我的相册的纯函数业务模型（权限投影、离线只读闸门、分区排序与多选状态），对齐 Android `AlbumState.kt`。
enum AlbumKind {
    static let shared = "shared"
    static let source = "source"
    /// 本地已选备份范围镜像前缀（用于兼容老版本已备份过、服务端尚无 `kind=source` 记录的相册，点开时不发服务端 RPC）。
    static let localMirrorPrefix = "local-scope:"
}

/// 本地已选备份范围中的单个来源镜像条目（系统相册或授权文件夹）。
struct LocalScopeAlbumMirror: Equatable, Hashable, Sendable {
    let sourceId: String
    let name: String
    let itemCount: Int
    let coverHash: String?
}

/// 相册页两个主区块：公共相册（家庭共享）与我的相册（本机来源映射）。
struct AlbumSections: Equatable {
    let shared: [AlbumSummaryV2]
    let mine: [AlbumSummaryV2]
}

enum AlbumProjection {
    /// 大小写无关比对设备 NodeId（服务端与本地可能大小写不同）。
    static func matchesLocalDevice(_ deviceId: String?, localNodeId: String?) -> Bool {
        guard let local = localNodeId?.trimmingCharacters(in: .whitespacesAndNewlines), !local.isEmpty else {
            return true
        }
        guard let dev = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines), !dev.isEmpty else {
            return true
        }
        return dev.caseInsensitiveCompare(local) == .orderedSame
    }

    static func isLocalMirrorAlbum(_ album: AlbumSummaryV2) -> Bool {
        album.albumId.hasPrefix(AlbumKind.localMirrorPrefix)
    }

    /// 将 `album.list` 结果拆分为「公共相册」与「我的相册」，并结合本地已选备份范围镜像去重：
    /// - 公共相册：`kind == "shared"`，按最近更新时间倒序；
    /// - 我的相册：`kind == "source"` 且属于当前设备（大小写无关匹配 `ownerDevice`，或 `ownerDevice == nil` 兜底），
    ///   同时补入老版本已备份过但服务端尚无 `source` 记录的本地已选来源（按规范化名称去重，避免一片空白），按名称排序。
    static func partitionAlbums(
        _ albums: [AlbumSummaryV2],
        localNodeId: String?,
        localScopeMirrors: [LocalScopeAlbumMirror] = []
    ) -> AlbumSections {
        let shared = albums
            .filter { $0.kind == AlbumKind.shared }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.albumId < rhs.albumId
            }
        var mine = albums
            .filter { album in
                album.kind == AlbumKind.source && matchesLocalDevice(album.ownerDevice, localNodeId: localNodeId)
            }
        var existingNames = Set(mine.map { normalizedAlbumKey($0.name) })
        var existingSourceKeys = Set(mine.compactMap { $0.sourceKey.map(normalizedAlbumKey) })
        for mirror in localScopeMirrors {
            let trimmedName = mirror.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else { continue }
            let key = normalizedAlbumKey(trimmedName)
            let sourceKey = normalizedAlbumKey(mirror.sourceId)
            if existingNames.contains(key) || existingSourceKeys.contains(sourceKey) { continue }
            existingNames.insert(key)
            existingSourceKeys.insert(sourceKey)
            mine.append(
                AlbumSummaryV2(
                    albumId: "\(AlbumKind.localMirrorPrefix)\(mirror.sourceId)",
                    kind: AlbumKind.source,
                    ownerDevice: localNodeId,
                    sourceKey: mirror.sourceId,
                    name: trimmedName,
                    coverHash: mirror.coverHash,
                    itemCount: UInt64(max(mirror.itemCount, 0)),
                    rev: 0,
                    createdAt: 0,
                    updatedAt: 0
                )
            )
        }
        mine.sort { lhs, rhs in
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.albumId < rhs.albumId
        }
        return AlbumSections(shared: shared, mine: mine)
    }

    private static func normalizedAlbumKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 单个相册的写权限投影（对齐服务端 `album_repo.rs` 鉴权口径）。
    static func permissions(for album: AlbumSummaryV2, localNodeId: String?, isOnline: Bool) -> AlbumPermissions {
        let isShared = album.kind == AlbumKind.shared
        let local = localNodeId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasLocal = (local?.isEmpty == false)
        let owner = album.ownerDevice?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isCreator = isShared && hasLocal && (owner?.isEmpty == false) && owner!.caseInsensitiveCompare(local!) == .orderedSame
        return AlbumPermissions(
            isShared: isShared,
            isOnline: isOnline,
            canAddItems: isShared && isOnline,
            canRename: isCreator && isOnline,
            canDelete: isCreator && isOnline,
            isCreator: isCreator
        )
    }

    /// 公共相册单条照片的「移出」权限投影：
    /// - 仅公共相册且电脑在线时可操作；
    /// - 相册创建者可移出任意照片；其他成员仅可移出自己添加的（`addedBy == localNodeId`）。
    static func canRemoveItem(in album: AlbumSummaryV2, entry: AlbumEntry, localNodeId: String?, isOnline: Bool) -> Bool {
        guard album.kind == AlbumKind.shared, isOnline else { return false }
        guard let local = localNodeId?.trimmingCharacters(in: .whitespacesAndNewlines), !local.isEmpty else { return false }
        if let owner = album.ownerDevice, owner.caseInsensitiveCompare(local) == .orderedSame { return true }
        if let addedBy = entry.addedBy, addedBy.caseInsensitiveCompare(local) == .orderedSame { return true }
        return false
    }

    /// 批量移出前过滤出当前设备有权移出的 hash 列表。
    static func removableHashes(in album: AlbumSummaryV2, entries: [AlbumEntry], selectedHashes: Set<String>,
                                localNodeId: String?, isOnline: Bool) -> [String] {
        entries
            .filter { selectedHashes.contains($0.item.id) && canRemoveItem(in: album, entry: $0, localNodeId: localNodeId, isOnline: isOnline) }
            .map(\.item.id)
    }

    /// 公共相册写操作前在线检查：新建/加图/改名/删相册均要求电脑在线。
    static func canCreateSharedAlbum(isOnline: Bool) -> Bool { isOnline }
}

struct AlbumPermissions: Equatable {
    let isShared: BooleanLiteralType
    let isOnline: Bool
    let canAddItems: Bool
    let canRename: Bool
    let canDelete: Bool
    let isCreator: Bool
}

/// 网格多选状态机（图库与相册详情共用）。
struct MultiSelectState: Equatable {
    var active: Bool = false
    var selectedHashes: Set<String> = []

    var count: Int { selectedHashes.count }
    var hasSelection: Bool { !selectedHashes.isEmpty }

    func entering(with hash: String) -> MultiSelectState {
        MultiSelectState(active: true, selectedHashes: [hash])
    }

    func enteringEmpty() -> MultiSelectState {
        MultiSelectState(active: true, selectedHashes: [])
    }

    func toggling(_ hash: String) -> MultiSelectState {
        guard active else { return entering(with: hash) }
        var next = selectedHashes
        if next.contains(hash) { next.remove(hash) } else { next.insert(hash) }
        return MultiSelectState(active: true, selectedHashes: next)
    }

    func selectingAll(_ hashes: [String]) -> MultiSelectState {
        MultiSelectState(active: true, selectedHashes: Set(hashes))
    }

    func cleared() -> MultiSelectState {
        MultiSelectState()
    }

    func retainingVisible(_ visibleHashes: Set<String>) -> MultiSelectState {
        guard active else { return self }
        return MultiSelectState(active: true, selectedHashes: selectedHashes.intersection(visibleHashes))
    }
}

/// 批量存回系统相册的结果汇总。
struct BatchSaveSummary: Equatable {
    var saved: Int = 0
    var alreadyExisted: Int = 0
    var failed: Int = 0
    var firstFailure: OriginalAssetFailure? = nil

    init(
        saved: Int = 0,
        alreadyExisted: Int = 0,
        failed: Int = 0,
        firstFailure: OriginalAssetFailure? = nil
    ) {
        self.saved = saved
        self.alreadyExisted = alreadyExisted
        self.failed = failed
        self.firstFailure = firstFailure
    }

    var totalHandled: Int { saved + alreadyExisted + failed }
}

/// INV-2：非多选状态下相册详情顶栏动作投影（对齐 Android `AlbumDetailTopBarActions`）。
struct AlbumDetailTopBarActions: Equatable {
    let showAddPhotos: Bool
    let showMoreMenu: Bool
    let menuShowSelect: Bool
    let menuShowRename: Bool
    let menuShowDelete: Bool
}

extension AlbumProjection {
    static func detailTopBarActions(
        permissions: AlbumPermissions,
        hasItems: Bool,
        multiSelectActive: Bool
    ) -> AlbumDetailTopBarActions {
        if multiSelectActive {
            return AlbumDetailTopBarActions(
                showAddPhotos: false,
                showMoreMenu: false,
                menuShowSelect: false,
                menuShowRename: false,
                menuShowDelete: false
            )
        }
        let showAdd = permissions.isShared
        let menuSelect = hasItems
        let menuRename = permissions.isCreator
        let menuDelete = permissions.isCreator
        return AlbumDetailTopBarActions(
            showAddPhotos: showAdd,
            showMoreMenu: menuSelect || menuRename || menuDelete,
            menuShowSelect: menuSelect,
            menuShowRename: menuRename,
            menuShowDelete: menuDelete
        )
    }
}

/// INV-4：批量操作实时执行状态与文案投影。
enum BatchBusyStatus: Equatable {
    case saving(completed: Int, total: Int)
    case sharing(completed: Int, total: Int)
    case addingToAlbum
    case removingFromAlbum
    case removingFromPhone

    var localizedText: String {
        switch self {
        case let .saving(completed, total):
            return L.f("batch_saving_progress", completed, total)
        case let .sharing(completed, total):
            return L.f("batch_sharing_progress", completed, total)
        case .addingToAlbum:
            return L.s("batch_adding_to_album")
        case .removingFromAlbum:
            return L.s("batch_removing_from_album")
        case .removingFromPhone:
            return L.s("batch_removing_from_phone")
        }
    }

    var progressFraction: Double? {
        switch self {
        case let .saving(completed, total), let .sharing(completed, total):
            guard total > 0 else { return nil }
            return min(max(Double(completed) / Double(total), 0), 1)
        case .addingToAlbum, .removingFromAlbum, .removingFromPhone:
            return nil
        }
    }
}

/// INV-4：目标公共相册选择器控制器——点击「加入相册」先用 `cachedAlbums()` 秒开弹窗，再后台静默刷新。
@MainActor
final class SharedAlbumPickerController: ObservableObject {
    @Published var isPresented = false
    @Published private(set) var sharedAlbums: [AlbumSummaryV2] = []
    @Published private(set) var refreshing = false

    private var refreshTask: Task<Void, Never>?
    private(set) var refreshGeneration: UInt64 = 0
    private var tasksByGeneration: [UInt64: Task<Void, Never>] = [:]

    @discardableResult
    func open(albums: AlbumService, localNodeId: String?, isOnline: Bool) -> String? {
        guard isOnline else {
            return L.s("albums_offline_write_blocked")
        }
        refreshTask?.cancel()
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let cached = albums.cachedAlbums()
        sharedAlbums = AlbumProjection.partitionAlbums(cached, localNodeId: localNodeId).shared
        isPresented = true
        refreshing = true
        let task = Task { [weak self] in
            defer {
                if let self {
                    if self.refreshGeneration == generation {
                        self.refreshing = false
                    }
                    self.tasksByGeneration[generation] = nil
                }
            }
            guard let fresh = try? await albums.listAlbums(), !Task.isCancelled else { return }
            guard let self, self.refreshGeneration == generation else { return }
            self.sharedAlbums = AlbumProjection.partitionAlbums(fresh, localNodeId: localNodeId).shared
        }
        refreshTask = task
        tasksByGeneration[generation] = task
        return nil
    }

    func dismiss() {
        refreshGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        isPresented = false
        refreshing = false
    }

    func waitForRefresh() async {
        await refreshTask?.value
    }

    func waitForGeneration(_ generation: UInt64) async {
        await tasksByGeneration[generation]?.value
    }
}
