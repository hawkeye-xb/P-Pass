import Foundation
import PPassCore

/// 解析一条待上传条目的来源相册名（`FlowFetchRequestV2.source_album`）：
/// - 手选单次传输（`source == "picked"`）无来源相册，返回 nil；
/// - 授权素材文件夹按 `FolderRegistry` 的展示名返回；
/// - 系统相册按 `ScopeKey` 解码出的相册 id 查缓存映射（按需刷新相册列表，优先非「最近项目」的具体相册）。
final class SourceAlbumResolver: @unchecked Sendable {
    private let lookupFolderName: @Sendable (String) -> String?
    private let listAlbumNames: @Sendable () -> [(id: String, name: String, isCameraAlbum: Bool)]
    private let clockMs: @Sendable () -> Int64
    private let cacheTtlMs: Int64

    private let lock = NSLock()
    private var albumInfoById: [String: (name: String, isCameraAlbum: Bool)] = [:]
    private var loadedAtMs: Int64 = .min

    init(
        lookupFolderName: @escaping @Sendable (String) -> String?,
        listAlbumNames: @escaping @Sendable () -> [(id: String, name: String, isCameraAlbum: Bool)],
        clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        cacheTtlMs: Int64 = 60_000
    ) {
        self.lookupFolderName = lookupFolderName
        self.listAlbumNames = listAlbumNames
        self.clockMs = clockMs
        self.cacheTtlMs = cacheTtlMs
    }

    func invalidateCache() {
        lock.lock()
        albumInfoById = [:]
        loadedAtMs = .min
        lock.unlock()
    }

    func resolve(source: String?, bucketId: String) -> String? {
        if source == "picked" { return nil }
        let decoded = ScopeKey.decode(bucketId)
        let albums = decoded.albums.isEmpty ? [bucketId] : decoded.albums
        for id in albums where id.hasPrefix("folder:") {
            let sourceId = String(id.dropFirst("folder:".count))
            if let name = lookupFolderName(sourceId)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return name
            }
        }
        let photoAlbumIds = albums.filter { !$0.hasPrefix("folder:") && !$0.isEmpty }
        guard !photoAlbumIds.isEmpty else { return nil }
        return lookupMediaAlbumName(ids: photoAlbumIds)
    }

    private func lookupMediaAlbumName(ids: [String]) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let now = clockMs()
        let stale = loadedAtMs == .min || now < loadedAtMs || now - loadedAtMs >= cacheTtlMs
        let missing = ids.contains { albumInfoById[$0] == nil }
        if stale || missing {
            let refreshed = listAlbumNames()
            if !refreshed.isEmpty {
                var next: [String: (name: String, isCameraAlbum: Bool)] = [:]
                for entry in refreshed {
                    let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    next[entry.id] = (trimmed, entry.isCameraAlbum)
                }
                albumInfoById = next
                loadedAtMs = now
            }
        }
        // 优先匹配具体用户相册，其次回退「最近项目」（相机胶卷）
        var cameraFallback: String?
        for id in ids {
            guard let info = albumInfoById[id] else { continue }
            if !info.isCameraAlbum { return info.name }
            if cameraFallback == nil { cameraFallback = info.name }
        }
        return cameraFallback
    }
}

/// 包装 `FlowDesktop`，在不修改核心路径 `PPassCore/Proto/Messages.swift` 的前提下，
/// 将 `flow.offer` 升级为带 `source_album` 的 `FlowFetchRequestV2`；其余方法透明转发。
final class SourceAlbumAwareDesktop: FlowDesktop, @unchecked Sendable {
    private let inner: ControlPlaneDesktop
    private let resolveBucketId: @Sendable (UInt64) -> String?
    private let resolver: SourceAlbumResolver

    init(
        inner: ControlPlaneDesktop,
        resolveBucketId: @escaping @Sendable (UInt64) -> String?,
        resolver: SourceAlbumResolver
    ) {
        self.inner = inner
        self.resolveBucketId = resolveBucketId
        self.resolver = resolver
    }

    func hello() async throws -> Hello { try await inner.hello() }

    func offer(_ request: FlowFetchRequest) async throws -> FlowStatusReply {
        let sourceAlbum: String?
        if request.source == "picked" {
            sourceAlbum = nil
        } else if let bucketId = resolveBucketId(request.queueSequence) {
            sourceAlbum = resolver.resolve(source: request.source, bucketId: bucketId)
        } else {
            sourceAlbum = nil
        }
        let wire = FlowFetchRequestV2(from: request, sourceAlbum: sourceAlbum)
        do {
            return try await inner.client.call(Methods.flowOffer, wire, as: FlowStatusReply.self)
        } catch let rejection as ProtoRejection {
            throw DesktopRejected(rejection.error, method: Methods.flowOffer)
        }
    }

    func status(_ tuple: FlowTupleRef) async throws -> FlowStatusReply { try await inner.status(tuple) }
    func suspendFetch(_ tuple: FlowTupleRef) async throws { try await inner.suspendFetch(tuple) }
    func cancelTuple(_ tuple: FlowTupleRef) async throws { try await inner.cancelTuple(tuple) }
    func auditSubmit(_ events: [FlowAuditEvent]) async throws -> FlowAuditAccepted { try await inner.auditSubmit(events) }
    func presence(_ query: BackupPresenceQuery) async throws -> BackupMissing { try await inner.presence(query) }
}
