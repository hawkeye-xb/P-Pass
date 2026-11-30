// 备份来源范围语义：相册与文件夹共用选中和时间过滤，不另起口径。
import Foundation

public enum ScopePolicy {
    /// 相对上次新增的相册；previous == nil 表示从未保存过，选中项全算新增。
    public static func added(previous: Set<String>?, selected: Set<String>) -> Set<String> {
        guard let previous else { return selected }
        return selected.subtracting(previous)
    }

    /// 已选且当前存在的相册数；existing == nil 时（无完整授权）沿用 selected.count。
    public static func selectedExistingCount(selected: Set<String>?, existing: Set<String>?) -> Int? {
        guard let selected else { return nil }
        guard let existing else { return selected.count }
        return selected.intersection(existing).count
    }
}

/// 备份范围时间档：仅「从今天起」与「全部」。
/// 「从今天起」存选定当天零点绝对时间戳（ms），避免窗口每日滑动；优先拍摄时间，缺失时回退文件修改时间。
public enum BackupSince: Equatable, Sendable {
    case all
    case since(ms: Int64)

    public var isAll: Bool { self == .all }
}

extension ScopePolicy {
    /// 落盘的时间档：已在「从今天起」时编辑相册保持原锚点不动，其余取当天零点。
    public static func sinceForSave(previous: BackupSince?, wantsAll: Bool, now: Date, calendar: Calendar = .current) -> BackupSince {
        if wantsAll { return .all }
        if case .since(let ms)? = previous { return .since(ms: ms) }
        return .since(ms: Int64(calendar.startOfDay(for: now).timeIntervalSince1970 * 1000))
    }

    /// 时间档有没有**放宽**（「从今天起 → 全部」或起点提前）：放宽就和新增相册一样走 SCOPE_ADDED 补扫。
    /// previous == nil = 从未保存过（新增相册那条已经会触发），这里不重复算。
    public static func widened(previous: BackupSince?, next: BackupSince) -> Bool {
        guard case .since(let old)? = previous else { return false }
        switch next {
        case .all: return true
        case .since(let new): return new < old
        }
    }

    /// 选范围页初始时间档：已保存则回显；未保存且部分授权默认「全部」，完整访问默认「从今天起」。
    public static func initialWantsAll(saved: BackupSince?, partialAccess: Bool) -> Bool {
        if let saved { return saved.isAll }
        return partialAccess
    }

    /// 选范围页初始勾选：未保存时默认勾选「最近项目」，已保存时只保留仍存在的已选项（新相册默认不勾）。
    public static func initialSelection(saved: Set<String>?, available: Set<String>, cameraAlbum: String?) -> Set<String> {
        guard let saved else { return cameraAlbum.map { available.contains($0) ? [$0] : [] } ?? [] }
        return saved.intersection(available)
    }

    /// 文件夹也进入同一份 selected。旧版已登记目录本来就会备份，第一次打开新页面时按当前真实状态默认选中；
    /// 新语义保存过以后，known 会记录当时全部文件夹，明确取消的不能被默认勾回。
    public static func initialFolderSelection(saved: Set<String>?, known: Set<String>, available: Set<String>) -> Set<String> {
        available.filter { id in
            if saved?.contains(id) == true { return true }
            // known 里有、selected 里没有 = 新版明确取消，不能备份。
            // known 里也没有 = 旧版已授权目录，按当前真实状态保持备份。
            return !known.contains(id)
        }
    }

    /// 是否有可恢复的有效范围。统一保存后只看显式选中；旧版目录没有勾选存值，按当前已登记来源保持备份。
    public static func hasUsableScope(selected: Set<String>?, known: Set<String>, existingAlbums: Set<String>?, folderCount: Int) -> Bool {
        if (selectedExistingCount(selected: selected, existing: existingAlbums) ?? 0) > 0 { return true }
        if selected?.contains(where: { $0.hasPrefix("folder:") }) == true { return true }
        let unified = known.union(selected ?? []).contains { $0.hasPrefix("folder:") }
        return !unified && folderCount > 0
    }
}

/// 范围键编码：可选 `t:<unix ms>` 行加所属来源 id 行。将时间编入键中以便已落库订单也能按当前时间档过滤；无时间行在「从今天起」下算范围外。
public enum ScopeKey {
    static let timePrefix = "t:"

    public static func encode(albums: [String], capturedAtMs: Int64?) -> String {
        let lines = (capturedAtMs.map { ["\(timePrefix)\($0)"] } ?? []) + albums
        return lines.joined(separator: "\n")
    }

    public static func decode(_ key: String) -> (albums: [String], capturedAtMs: Int64?) {
        var albums: [String] = []
        var captured: Int64?
        for line in key.split(separator: "\n").map(String.init) {
            if line.hasPrefix(timePrefix), let ms = Int64(line.dropFirst(timePrefix.count)) { captured = ms } else { albums.append(line) }
        }
        return (albums, captured)
    }

    /// 时间档单独判断（发现路径上相册已经筛过，只差时间）。
    public static func inTime(capturedAtMs: Int64?, since: BackupSince) -> Bool {
        switch since {
        case .all: return true
        case .since(let start): return capturedAtMs.map { $0 >= start } ?? false
        }
    }

    /// 范围 = 任一所属相册被选中 **且** 时间档内。
    public static func inScope(_ key: String, selected: Set<String>, since: BackupSince) -> Bool {
        let (albums, captured) = decode(key)
        return !selected.isDisjoint(with: albums) && inTime(capturedAtMs: captured, since: since)
    }
}
