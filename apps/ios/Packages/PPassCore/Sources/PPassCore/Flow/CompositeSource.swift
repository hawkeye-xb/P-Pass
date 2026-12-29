// 组合多来源为单一 MediaSource / MediaImporter：不返回部分可信的 presence 并集，引擎仍串行处理每一项。
import Foundation

/// 多来源的 mediaId 分发：`folder:` 前缀 = 目录来源（FolderImporter/FolderMediaSource），其余 = PhotoKit。
/// 分发规则与装配一一对应，两个类共用。
public enum MediaSourceRouting {
    public static func isFolder(_ mediaId: String) -> Bool {
        mediaId.hasPrefix("folder:")
    }

    /// `folder:<sourceId>:<opaqueItemId>` 的第二段（sourceId）；非 folder id 或段数不对返回 nil。
    public static func sourceId(of mediaId: String) -> String? {
        guard isFolder(mediaId) else { return nil }
        let body = String(mediaId.dropFirst("folder:".count))
        let parts = body.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return String(parts[0])
    }
}

/// FolderMediaSource 自报 sourceId（PPassCore 不知道 app 层类型；装配时向下转型取一次）。
public protocol FolderSourceIdentifying: MediaSource {
    var folderSourceId: String { get }
}

public protocol FolderScanInvalidating: MediaSource {
    func discardFolderScan()
}

public extension MediaSource {
    func invalidateFolderScan() { (self as? FolderScanInvalidating)?.discardFolderScan() }
}

/// 合成多个 MediaSource：按 mediaId 字节序分页合并；presence 任一不可信即整体 nil；任意 SourceUnavailable 原样上抛。
public final class CompositeMediaSource: FolderScanInvalidating, @unchecked Sendable {
    /// PhotoKit 来源（唯一的库身份与游标持有者）。
    private let library: MediaSource
    /// 目录来源（按 mediaId 内 sourceId 路由，受锁保护以支持设置页运行时替换）。
    private var generation = UUID()
    private var others: [MediaSource]
    private var bySourceId: [String: MediaSource]
    private let setLock = NSLock()

    public init(library: MediaSource, others: [MediaSource] = []) {
        self.library = library
        self.others = []
        self.bySourceId = [:]
        replaceFolderSources(others)
    }

    /// 运行时替换目录来源集合：持锁整体替换，已发起的扫描继续沿用替换前快照。
    public func replaceFolderSources(_ sources: [MediaSource]) {
        setLock.lock(); defer { setLock.unlock() }
        generation = UUID()
        for source in others + sources { source.invalidateFolderScan() }
        others = sources
        var map: [String: MediaSource] = [:]
        for source in sources {
            if let folder = source as? FolderSourceIdentifying {
                map[folder.folderSourceId] = source
            }
        }
        bySourceId = map
    }

    /// 当前目录集合快照（替换与读取互斥；快照后再替换不影响这次遍历）。
    private func folderSnapshot() -> (sources: [MediaSource], byId: [String: MediaSource], generation: UUID) {
        setLock.lock(); defer { setLock.unlock() }
        return (others, bySourceId, generation)
    }

    /// 按 mediaId 路由：folder:<sourceId>:<opaque> → 对应 sourceId 的目录来源（没有则 nil，装配与 id 不一致直接暴露）；
    /// 其余 → library。
    private func route(_ mediaId: String) -> MediaSource? {
        if MediaSourceRouting.isFolder(mediaId) {
            let byId = folderSnapshot().byId
            return MediaSourceRouting.sourceId(of: mediaId).flatMap { byId[$0] }
        }
        return library
    }

    public func discardFolderScan() {
        setLock.withLock {
            generation = UUID()
            for source in [library] + others { source.invalidateFolderScan() }
        }
    }

    public func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] {
        if after == nil { discardFolderScan() }
        let round = folderSnapshot()
        do {
            var merged: [MediaSnapshot] = []
            for source in [library] + round.sources {
                try Task.checkCancellation()
                merged += try await source.inScope(after: after, limit: limit)
            }
            try Task.checkCancellation()
            guard folderSnapshot().generation == round.generation else { throw CancellationError() }
            return Array(merged.sorted { MediaOrder.precedes($0.mediaId, $1.mediaId) }.prefix(limit))
        } catch {
            if folderSnapshot().generation == round.generation { discardFolderScan() }
            throw error
        }
    }

    /// 合并各来源的增量（目录来源返回空批）。
    public func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot] {
        var merged: [MediaSnapshot] = try await library.changes(after: position, limit: limit)
        for source in folderSnapshot().sources {
            merged += try await source.changes(after: position, limit: limit)
        }
        return merged
    }

    /// PhotoKit 游标。
    public func currentPosition() async throws -> DiscoveryPosition {
        try await library.currentPosition()
    }

    /// 只有 PhotoKit 有库身份语义。
    public func libraryIdentity() async throws -> String? {
        try await library.libraryIdentity()
    }

    /// 按前缀路由 lookup；路由不到返回 nil。
    public func lookup(_ mediaId: String) async throws -> MediaDetails? {
        guard let source = route(mediaId) else { return nil }
        return try await source.lookup(mediaId)
    }

    /// 合并 presence：任一来源不可信即整体 nil；未知 sourceId 视作缺席以免阻塞对账。
    public func existingIds(_ mediaIds: [String]) async throws -> Set<String>? {
        // 按 mediaId 里的 sourceId 分组，每组路由到对应来源（与 lookup / import 同一规则，不只 others.first）；
        // 非 folder → library。sourceId 在装配里没有的 folder id（来源已移除或 id 不成形）：本组合不认领，视作缺席——
        // 与 lookup 路由不到返回 nil 同一口径，不会让一个已移除的来源把对账永久卡在「不知道」。
        let round = folderSnapshot()
        var libraryIds: [String] = []
        var folderBySource: [String: [String]] = [:]
        for id in mediaIds {
            if MediaSourceRouting.isFolder(id) {
                folderBySource[MediaSourceRouting.sourceId(of: id) ?? "", default: []].append(id)
            } else {
                libraryIds.append(id)
            }
        }
        var present: Set<String> = []
        if !libraryIds.isEmpty {
            guard let ids = try await library.existingIds(libraryIds) else { return nil }
            present.formUnion(ids)
        }
        for (sourceId, ids) in folderBySource {
            guard sourceId != "", let source = round.byId[sourceId] else { continue } // 装配里没有 → 缺席
            guard let r = try await source.existingIds(ids) else { return nil }
            present.formUnion(r)
        }
        guard !Task.isCancelled, round.generation == folderSnapshot().generation else { return nil }
        return present
    }

    /// 全部来源都精确才算精确（协议默认 false，目录来源显式 false）。
    public var preciseDiscovery: Bool {
        ([library] + folderSnapshot().sources).allSatisfy { $0.preciseDiscovery }
    }
}

/// 合成多个 MediaImporter：import 按前缀分发，release 广播给全部子导入器（各自幂等）。
public final class CompositeImporter: MediaImporter, @unchecked Sendable {
    private let library: MediaImporter
    private var others: [MediaImporter]
    private var bySourceId: [String: MediaImporter]
    private let setLock = NSLock()

    public init(library: MediaImporter, others: [MediaImporter] = []) {
        self.library = library
        self.others = []
        self.bySourceId = [:]
        replaceFolderSources(others)
    }

    /// 运行时替换目录导入器集合；在飞导入沿用替换前快照，已移除来源的租约释放由装配方在退役时调用。
    public func replaceFolderSources(_ importers: [MediaImporter]) {
        setLock.lock(); defer { setLock.unlock() }
        others = importers
        var map: [String: MediaImporter] = [:]
        for importer in importers {
            if let folder = importer as? FolderImportIdentifying {
                map[folder.folderSourceId] = importer
            }
        }
        bySourceId = map
    }

    /// 当前目录导入器集合快照。
    private func folderSnapshot() -> (importers: [MediaImporter], byId: [String: MediaImporter]) {
        setLock.lock(); defer { setLock.unlock() }
        return (others, bySourceId)
    }

    public func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        if MediaSourceRouting.isFolder(details.snapshot.mediaId) {
            guard let sourceId = MediaSourceRouting.sourceId(of: details.snapshot.mediaId),
                  let folder = folderSnapshot().byId[sourceId] else {
                throw FolderMediaMissing()
            }
            return try await folder.importMedia(details, ownership: ownership, onFetch: onFetch)
        }
        return try await library.importMedia(details, ownership: ownership, onFetch: onFetch)
    }

    /// 手选只来自 PhotoKit 路径。
    public func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        try await library.importPicked(item, ownership: ownership, onFetch: onFetch)
    }

    public func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken) async throws -> ImportResult {
        try await library.importPicked(item, ownership: ownership, onFetch: { _ in })
    }

    /// 广播给全部子导入器（各自按精确 `importId` 释放、幂等）：不做来源推断。
    public func release(_ handle: ImportHandle) {
        library.release(handle)
        for importer in folderSnapshot().importers {
            importer.release(handle)
        }
    }
}

/// Composite 装配里没有对应目录来源却收到 folder: 的 id——装配错误，直接暴露。
public struct FolderMediaMissing: Error {
    public init() {}
}

/// FolderImporter 自报 sourceId（与 FolderSourceIdentifying 同理；PPassCore 不知道 app 层类型）。
public protocol FolderImportIdentifying: MediaImporter {
    var folderSourceId: String { get }
}

