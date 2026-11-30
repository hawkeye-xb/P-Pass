import PPassCore

/// 当前可用备份来源与传输态统一判据，供通知、首页状态卡与按钮共用。
struct BackupAvailability: Equatable, Sendable {
    let hasUsableSource: Bool
    let isTransferring: Bool

    var isBackingUp: Bool { hasUsableSource && isTransferring }
}

struct SourceAvailability: Equatable, Sendable {
    let autoRule: Bool
    let photoAccess: MediaAccess
    let hasUsableFolder: Bool
    let hasSelectedAlbum: Bool

    var folderOnly: Bool { hasUsableFolder && !hasSelectedAlbum }
    var hasUsableSource: Bool { hasUsableFolder || (photoAccess == .full && hasSelectedAlbum) }

    /// 只有实际选了相册才报相册权限阻塞；空范围缺的是来源而非权限。
    var showsGlobalPhotoBlock: Bool { autoRule && photoAccess != .full && !hasUsableFolder && hasSelectedAlbum }
    var mixedAlbumIncomplete: Bool { autoRule && photoAccess != .full && hasUsableFolder && hasSelectedAlbum }
    var showsDeniedPhotoHint: Bool { photoAccess == .none && !hasUsableFolder }
    var needsFullPhotoAccessSettings: Bool { photoAccess == .partial && !hasUsableFolder }

    static func hasUsableFolder(selected: Set<String>?, known: Set<String>, folderCount: Int) -> Bool {
        if selected?.contains(where: { $0.hasPrefix("folder:") }) == true { return true }
        let unified = known.union(selected ?? []).contains { $0.hasPrefix("folder:") }
        return !unified && folderCount > 0
    }

    static func usableSource(selected: Set<String>?, known: Set<String>, folderCount: Int,
                             existingAlbums: Set<String>?, photoAccess: MediaAccess) -> Bool {
        if hasUsableFolder(selected: selected, known: known, folderCount: folderCount) { return true }
        guard photoAccess == .full else { return false }
        let albumScope = selected.map { $0.filter { !$0.hasPrefix("folder:") } }
        return (ScopePolicy.selectedExistingCount(selected: albumScope, existing: existingAlbums) ?? 0) > 0
    }
}
