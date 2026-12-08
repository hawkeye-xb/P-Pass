import Foundation
import PPassCore

/// 虚拟相册实时服务：封装 `album.*` RPC、`OfflineMetadataIndex` 快照读写，以及老版本已备份相册的本地范围镜像。
final class LiveAlbumService: AlbumService, @unchecked Sendable {
    private let client: () -> ProtoClient?
    private let timeline: LiveTimeline
    private let offlineIndex: OfflineMetadataIndex?
    private let orders: OrderStore?
    private let media: MediaLibrary?
    private let folders: FolderRegistry?
    private let logger: CoreLogger
    private let listStateLock = NSLock()
    private var listAlbumsGeneration: UInt64 = 0
    private let fetchListAlbums: (() async throws -> AlbumListReplyV2)?

    init(
        client: @escaping () -> ProtoClient?,
        timeline: LiveTimeline,
        offlineIndex: OfflineMetadataIndex?,
        orders: OrderStore? = nil,
        media: MediaLibrary? = nil,
        folders: FolderRegistry? = nil,
        logger: CoreLogger,
        fetchListAlbums: (() async throws -> AlbumListReplyV2)? = nil
    ) {
        self.client = client
        self.timeline = timeline
        self.offlineIndex = offlineIndex
        self.orders = orders
        self.media = media
        self.folders = folders
        self.logger = logger
        self.fetchListAlbums = fetchListAlbums
    }

    func cachedAlbums() -> [AlbumSummaryV2] {
        timeline.cachedOfflineAlbums().map(LiveTimeline.summary(from:))
    }

    func listAlbums() async throws -> [AlbumSummaryV2] {
        let generation: UInt64 = listStateLock.withLock {
            listAlbumsGeneration &+= 1
            return listAlbumsGeneration
        }
        let reply: AlbumListReplyV2
        if let fetchListAlbums {
            reply = try await fetchListAlbums()
        } else {
            guard let client = client() else { throw LiveTimeline.Failure.notPaired }
            reply = try await client.call(AlbumMethodsV2.list, AlbumListQueryV2(), as: AlbumListReplyV2.self)
        }
        try Task.checkCancellation()
        let isLatest: Bool = listStateLock.withLock {
            generation == listAlbumsGeneration
        }
        if isLatest, let offlineIndex {
            let snapshots = reply.albums.map(LiveTimeline.snapshot(from:))
            do { try offlineIndex.replaceAlbums(snapshots, rev: reply.albumsRev) } catch {
                logger.log("offline-index: replaceAlbums failed: \(error)")
            }
        }
        return reply.albums
    }

    /// 根据本地已选备份范围（系统相册 + 授权文件夹）与已确认账本构建「我的相册」镜像，
    /// 兼容老版本已备份过但服务端尚无 `kind=source` 记录的相册。
    func localScopeMirrors() async -> [LocalScopeAlbumMirror] {
        guard let orders, let media else { return [] }
        let savedScope = (try? media.savedScope()) ?? nil
        let folderRecords = folders?.allRecords() ?? []
        let effectiveScope = LiveBackend.engineSelectedScope(
            saved: savedScope,
            known: media.knownAlbums(),
            records: folderRecords
        )
        guard !effectiveScope.isEmpty else { return [] }

        var hashesBySource: [String: [String]] = [:]
        var seenPerSource: [String: Set<String>] = [:]
        if let cursor = try? orders.currentOrders().cursor() {
            while let order = try? cursor.next() {
                guard order.state == .confirmed else { continue }
                guard let hash = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines), !hash.isEmpty else { continue }
                let decoded = ScopeKey.decode(order.bucketId)
                let ids = decoded.albums.isEmpty ? [order.bucketId] : decoded.albums
                for id in ids where effectiveScope.contains(id) {
                    var seen = seenPerSource[id] ?? []
                    if seen.insert(hash).inserted {
                        seenPerSource[id] = seen
                        hashesBySource[id, default: []].append(hash)
                    }
                }
            }
        }
        guard !hashesBySource.isEmpty else { return [] }

        var nameBySourceId = await media.albumNames()
        for record in folderRecords where record.status != FolderMediaSource.pendingScopeStatus {
            let key = FolderMediaSource.bucketId(sourceId: record.id)
            let name = record.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { nameBySourceId[key] = name }
        }

        return hashesBySource.compactMap { sourceId, hashes in
            guard let name = nameBySourceId[sourceId], !hashes.isEmpty else { return nil }
            return LocalScopeAlbumMirror(
                sourceId: sourceId,
                name: name,
                itemCount: hashes.count,
                coverHash: hashes.last
            )
        }
    }

    func localMirrorItems(sourceId: String) async -> [AlbumEntry] {
        guard let orders else { return [] }
        var matchingHashes: Set<String> = []
        if let cursor = try? orders.currentOrders().cursor() {
            while let order = try? cursor.next() {
                guard order.state == .confirmed else { continue }
                guard let hash = order.contentHash?.trimmingCharacters(in: .whitespacesAndNewlines), !hash.isEmpty else { continue }
                let decoded = ScopeKey.decode(order.bucketId)
                let ids = decoded.albums.isEmpty ? [order.bucketId] : decoded.albums
                if ids.contains(sourceId) {
                    matchingHashes.insert(hash.lowercased())
                }
            }
        }
        guard !matchingHashes.isEmpty else { return [] }
        let offlineItems = timeline.cachedOfflineItems()
        let matched = offlineItems.filter { matchingHashes.contains($0.id.lowercased()) }
        return matched.map { AlbumEntry(item: $0, addedBy: timeline.localNodeId(), addedAt: Int64($0.takenAt.timeIntervalSince1970 * 1000)) }
    }

    func items(albumId: String, cursor: String?) async throws -> AlbumItemsPage {
        if albumId.hasPrefix(AlbumKind.localMirrorPrefix) {
            let sourceId = String(albumId.dropFirst(AlbumKind.localMirrorPrefix.count))
            let entries = await localMirrorItems(sourceId: sourceId)
            return AlbumItemsPage(albumId: albumId, albumsRev: 0, entries: entries, nextCursor: nil)
        }
        guard let client = client() else { throw LiveTimeline.Failure.notPaired }
        let reply = try await client.call(
            AlbumMethodsV2.items,
            AlbumItemsQueryV2(albumId: albumId, cursor: cursor, limit: 200),
            as: AlbumItemsReplyV2.self
        )
        let entries = reply.items.map { meta in
            AlbumEntry(item: timeline.item(from: meta.asset), addedBy: meta.addedBy, addedAt: meta.addedAt)
        }
        return AlbumItemsPage(albumId: reply.albumId, albumsRev: reply.albumsRev, entries: entries, nextCursor: reply.next)
    }

    func createSharedAlbum(name: String) async throws -> AlbumSummaryV2 {
        guard let client = client() else { throw LiveTimeline.Failure.notPaired }
        let reply = try await client.call(AlbumMethodsV2.create, AlbumCreateRequestV2(name: name), as: AlbumCreateReplyV2.self)
        return reply.album
    }

    func renameSharedAlbum(albumId: String, name: String) async throws -> AlbumSummaryV2 {
        guard let client = client() else { throw LiveTimeline.Failure.notPaired }
        let reply = try await client.call(
            AlbumMethodsV2.rename,
            AlbumRenameRequestV2(albumId: albumId, name: name),
            as: AlbumRenameReplyV2.self
        )
        return reply.album
    }

    func deleteSharedAlbum(albumId: String) async throws {
        guard let client = client() else { throw LiveTimeline.Failure.notPaired }
        _ = try await client.call(AlbumMethodsV2.delete, AlbumDeleteRequestV2(albumId: albumId), as: AlbumDeleteReplyV2.self)
    }

    func addItems(albumId: String, hashes: [String]) async throws -> Int {
        guard !hashes.isEmpty else { return 0 }
        guard let client = client() else { throw LiveTimeline.Failure.notPaired }
        let reply = try await client.call(
            AlbumMethodsV2.addItems,
            AlbumAddItemsRequestV2(albumId: albumId, hashes: hashes),
            as: AlbumAddItemsReplyV2.self
        )
        return Int(clamping: reply.added)
    }

    func removeItems(albumId: String, hashes: [String]) async throws -> Int {
        guard !hashes.isEmpty else { return 0 }
        guard let client = client() else { throw LiveTimeline.Failure.notPaired }
        let reply = try await client.call(
            AlbumMethodsV2.removeItems,
            AlbumRemoveItemsRequestV2(albumId: albumId, hashes: hashes),
            as: AlbumRemoveItemsReplyV2.self
        )
        return Int(clamping: reply.removed)
    }
}
