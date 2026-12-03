import Foundation
import PPassCore

/// 非核心层扩展的线协议结构（不触碰核心路径 `PPassCore/Proto/Messages.swift`）。
/// 对齐 Rust `crates/proto/src/msgs.rs` 中的 M1/M2 字段：`duration_ms`、`thumbhash`、`source_count`、
/// `ThumbSize::S1440`、`album.*` RPC 与 `FlowFetchRequest.source_album`。
struct TimelinePageV2: Decodable, Equatable, Sendable {
    let items: [AssetMetaV2]
    let next: String?

    enum CodingKeys: String, CodingKey { case items, next }

    init(items: [AssetMetaV2] = [], next: String? = nil) {
        self.items = items
        self.next = next
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([AssetMetaV2].self, forKey: .items) ?? []
        next = try c.decodeIfPresent(String.self, forKey: .next)
    }
}

struct MotionClipWireV2: Decodable, Equatable, Sendable {
    let blobHash: String
    let offset: Int64
    let length: Int64
    let kind: String

    enum CodingKeys: String, CodingKey {
        case blobHash = "blob_hash"
        case offset
        case length
        case kind
    }

    init(blobHash: String = "", offset: Int64 = 0, length: Int64 = 0, kind: String = "") {
        self.blobHash = blobHash
        self.offset = offset
        self.length = length
        self.kind = kind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        blobHash = try c.decodeIfPresent(String.self, forKey: .blobHash) ?? ""
        offset = try c.decodeIfPresent(Int64.self, forKey: .offset) ?? 0
        length = try c.decodeIfPresent(Int64.self, forKey: .length) ?? 0
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
    }
}

struct AssetMetaV2: Decodable, Equatable, Sendable {
    let hash: String
    let takenAt: Int64
    let mediaType: String
    let width: UInt32
    let height: UInt32
    let bytes: UInt64
    let srcDevice: String?
    let durationMs: UInt64?
    let thumbhash: String?
    let sourceCount: UInt32?
    let motionClip: MotionClipWireV2?

    enum CodingKeys: String, CodingKey {
        case hash
        case takenAt = "taken_at"
        case mediaType = "media_type"
        case width, height, bytes
        case srcDevice = "src_device"
        case durationMs = "duration_ms"
        case thumbhash
        case sourceCount = "source_count"
        case motionClip = "motion_clip"
    }

    init(hash: String = "", takenAt: Int64 = 0, mediaType: String = "", width: UInt32 = 0, height: UInt32 = 0,
         bytes: UInt64 = 0, srcDevice: String? = nil, durationMs: UInt64? = nil, thumbhash: String? = nil,
         sourceCount: UInt32? = nil, motionClip: MotionClipWireV2? = nil) {
        self.hash = hash
        self.takenAt = takenAt
        self.mediaType = mediaType
        self.width = width
        self.height = height
        self.bytes = bytes
        self.srcDevice = srcDevice
        self.durationMs = durationMs
        self.thumbhash = thumbhash
        self.sourceCount = sourceCount
        self.motionClip = motionClip
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hash = try c.decodeIfPresent(String.self, forKey: .hash) ?? ""
        takenAt = try c.decodeIfPresent(Int64.self, forKey: .takenAt) ?? 0
        mediaType = try c.decodeIfPresent(String.self, forKey: .mediaType) ?? ""
        width = try c.decodeIfPresent(UInt32.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(UInt32.self, forKey: .height) ?? 0
        bytes = try c.decodeIfPresent(UInt64.self, forKey: .bytes) ?? 0
        srcDevice = try c.decodeIfPresent(String.self, forKey: .srcDevice)
        durationMs = try c.decodeIfPresent(UInt64.self, forKey: .durationMs)
        thumbhash = try c.decodeIfPresent(String.self, forKey: .thumbhash)
        sourceCount = try c.decodeIfPresent(UInt32.self, forKey: .sourceCount)
        motionClip = try c.decodeIfPresent(MotionClipWireV2.self, forKey: .motionClip)
    }
}

/// 扩展 `thumb.get` 请求，支持 `256` / `1024` / `1440`（线上为裸 u32）。
struct ThumbGetV2: Encodable, Equatable, Sendable {
    let hash: String
    let size: UInt32
}

/// 扩展 `flow.offer` 请求（带可选 `source_album`，nil 时不上线保持与旧桌面兼容）。
struct FlowFetchRequestV2: Encodable, Equatable, Sendable {
    let queueSequence: UInt64
    let pairingId: String
    let leaseToken: String
    let contentHash: String
    let fileName: String
    let mediaType: String
    let provider: String
    let captureAtMs: Int64
    let sizeBytes: Int64
    let source: String?
    let sourceAlbum: String?

    enum CodingKeys: String, CodingKey {
        case queueSequence = "queue_sequence"
        case pairingId = "pairing_id"
        case leaseToken = "lease_token"
        case contentHash = "content_hash"
        case fileName = "file_name"
        case mediaType = "media_type"
        case provider
        case captureAtMs = "capture_at_ms"
        case sizeBytes = "size_bytes"
        case source
        case sourceAlbum = "source_album"
    }

    init(from base: FlowFetchRequest, sourceAlbum: String?) {
        self.queueSequence = base.queueSequence
        self.pairingId = base.pairingId
        self.leaseToken = base.leaseToken
        self.contentHash = base.contentHash
        self.fileName = base.fileName
        self.mediaType = base.mediaType
        self.provider = base.provider
        self.captureAtMs = base.captureAtMs
        self.sizeBytes = base.sizeBytes
        self.source = base.source
        let trimmed = sourceAlbum?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceAlbum = (trimmed?.isEmpty == false) ? trimmed : nil
    }
}

/// `album.*` 虚拟相册线协议结构，对齐 Rust `crates/proto/src/msgs.rs`。
struct AlbumListQueryV2: Encodable, Equatable, Sendable {}

struct AlbumSummaryV2: Decodable, Equatable, Hashable, Sendable, Identifiable {
    let albumId: String
    let kind: String
    let ownerDevice: String?
    let sourceKey: String?
    let name: String
    let coverHash: String?
    let itemCount: UInt64
    let rev: Int64
    let createdAt: Int64
    let updatedAt: Int64

    var id: String { albumId }

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case kind
        case ownerDevice = "owner_device"
        case sourceKey = "source_key"
        case name
        case coverHash = "cover_hash"
        case itemCount = "item_count"
        case rev
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(albumId: String = "", kind: String = "shared", ownerDevice: String? = nil, sourceKey: String? = nil,
         name: String = "", coverHash: String? = nil, itemCount: UInt64 = 0, rev: Int64 = 0,
         createdAt: Int64 = 0, updatedAt: Int64 = 0) {
        self.albumId = albumId
        self.kind = kind
        self.ownerDevice = ownerDevice
        self.sourceKey = sourceKey
        self.name = name
        self.coverHash = coverHash
        self.itemCount = itemCount
        self.rev = rev
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        albumId = try c.decodeIfPresent(String.self, forKey: .albumId) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "shared"
        ownerDevice = try c.decodeIfPresent(String.self, forKey: .ownerDevice)
        sourceKey = try c.decodeIfPresent(String.self, forKey: .sourceKey)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        coverHash = try c.decodeIfPresent(String.self, forKey: .coverHash)
        itemCount = try c.decodeIfPresent(UInt64.self, forKey: .itemCount) ?? 0
        rev = try c.decodeIfPresent(Int64.self, forKey: .rev) ?? 0
        createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        updatedAt = try c.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
    }
}

struct AlbumListReplyV2: Decodable, Equatable, Sendable {
    let albumsRev: Int64
    let albums: [AlbumSummaryV2]

    enum CodingKeys: String, CodingKey {
        case albumsRev = "albums_rev"
        case albums
    }

    init(albumsRev: Int64 = 0, albums: [AlbumSummaryV2] = []) {
        self.albumsRev = albumsRev
        self.albums = albums
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        albumsRev = try c.decodeIfPresent(Int64.self, forKey: .albumsRev) ?? 0
        albums = try c.decodeIfPresent([AlbumSummaryV2].self, forKey: .albums) ?? []
    }
}

struct AlbumItemMetaV2: Decodable, Equatable, Sendable {
    let asset: AssetMetaV2
    let addedBy: String?
    let addedAt: Int64

    enum CodingKeys: String, CodingKey {
        case asset
        case addedBy = "added_by"
        case addedAt = "added_at"
    }

    init(asset: AssetMetaV2 = AssetMetaV2(), addedBy: String? = nil, addedAt: Int64 = 0) {
        self.asset = asset
        self.addedBy = addedBy
        self.addedAt = addedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        asset = try c.decodeIfPresent(AssetMetaV2.self, forKey: .asset) ?? AssetMetaV2()
        addedBy = try c.decodeIfPresent(String.self, forKey: .addedBy)
        addedAt = try c.decodeIfPresent(Int64.self, forKey: .addedAt) ?? 0
    }
}

struct AlbumItemsQueryV2: Encodable, Equatable, Sendable {
    let albumId: String
    let cursor: String?
    let limit: UInt32

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case cursor, limit
    }

    init(albumId: String, cursor: String? = nil, limit: UInt32 = 200) {
        self.albumId = albumId
        self.cursor = cursor
        self.limit = limit
    }
}

struct AlbumItemsReplyV2: Decodable, Equatable, Sendable {
    let albumId: String
    let albumsRev: Int64
    let items: [AlbumItemMetaV2]
    let next: String?

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case albumsRev = "albums_rev"
        case items, next
    }

    init(albumId: String = "", albumsRev: Int64 = 0, items: [AlbumItemMetaV2] = [], next: String? = nil) {
        self.albumId = albumId
        self.albumsRev = albumsRev
        self.items = items
        self.next = next
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        albumId = try c.decodeIfPresent(String.self, forKey: .albumId) ?? ""
        albumsRev = try c.decodeIfPresent(Int64.self, forKey: .albumsRev) ?? 0
        items = try c.decodeIfPresent([AlbumItemMetaV2].self, forKey: .items) ?? []
        next = try c.decodeIfPresent(String.self, forKey: .next)
    }
}

struct AlbumCreateRequestV2: Encodable, Equatable, Sendable {
    let name: String
}

struct AlbumCreateReplyV2: Decodable, Equatable, Sendable {
    let album: AlbumSummaryV2
    let albumsRev: Int64
    let snapshotPending: Bool

    enum CodingKeys: String, CodingKey {
        case album
        case albumsRev = "albums_rev"
        case snapshotPending = "snapshot_pending"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        album = try c.decodeIfPresent(AlbumSummaryV2.self, forKey: .album) ?? AlbumSummaryV2()
        albumsRev = try c.decodeIfPresent(Int64.self, forKey: .albumsRev) ?? 0
        snapshotPending = try c.decodeIfPresent(Bool.self, forKey: .snapshotPending) ?? false
    }
}

struct AlbumRenameRequestV2: Encodable, Equatable, Sendable {
    let albumId: String
    let name: String

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case name
    }
}

struct AlbumRenameReplyV2: Decodable, Equatable, Sendable {
    let album: AlbumSummaryV2
    let albumsRev: Int64
    let snapshotPending: Bool

    enum CodingKeys: String, CodingKey {
        case album
        case albumsRev = "albums_rev"
        case snapshotPending = "snapshot_pending"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        album = try c.decodeIfPresent(AlbumSummaryV2.self, forKey: .album) ?? AlbumSummaryV2()
        albumsRev = try c.decodeIfPresent(Int64.self, forKey: .albumsRev) ?? 0
        snapshotPending = try c.decodeIfPresent(Bool.self, forKey: .snapshotPending) ?? false
    }
}

struct AlbumDeleteRequestV2: Encodable, Equatable, Sendable {
    let albumId: String

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
    }
}

struct AlbumDeleteReplyV2: Decodable, Equatable, Sendable {
    let deleted: Bool
    let albumsRev: Int64
    let snapshotPending: Bool

    enum CodingKeys: String, CodingKey {
        case deleted
        case albumsRev = "albums_rev"
        case snapshotPending = "snapshot_pending"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        albumsRev = try c.decodeIfPresent(Int64.self, forKey: .albumsRev) ?? 0
        snapshotPending = try c.decodeIfPresent(Bool.self, forKey: .snapshotPending) ?? false
    }
}

struct AlbumAddItemsRequestV2: Encodable, Equatable, Sendable {
    let albumId: String
    let hashes: [String]

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case hashes
    }
}

struct AlbumAddItemsReplyV2: Decodable, Equatable, Sendable {
    let added: UInt64
    let albumsRev: Int64
    let snapshotPending: Bool

    enum CodingKeys: String, CodingKey {
        case added
        case albumsRev = "albums_rev"
        case snapshotPending = "snapshot_pending"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        added = try c.decodeIfPresent(UInt64.self, forKey: .added) ?? 0
        albumsRev = try c.decodeIfPresent(Int64.self, forKey: .albumsRev) ?? 0
        snapshotPending = try c.decodeIfPresent(Bool.self, forKey: .snapshotPending) ?? false
    }
}

struct AlbumRemoveItemsRequestV2: Encodable, Equatable, Sendable {
    let albumId: String
    let hashes: [String]

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case hashes
    }
}

struct AlbumRemoveItemsReplyV2: Decodable, Equatable, Sendable {
    let removed: UInt64
    let albumsRev: Int64
    let snapshotPending: Bool

    enum CodingKeys: String, CodingKey {
        case removed
        case albumsRev = "albums_rev"
        case snapshotPending = "snapshot_pending"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        removed = try c.decodeIfPresent(UInt64.self, forKey: .removed) ?? 0
        albumsRev = try c.decodeIfPresent(Int64.self, forKey: .albumsRev) ?? 0
        snapshotPending = try c.decodeIfPresent(Bool.self, forKey: .snapshotPending) ?? false
    }
}

enum AlbumMethodsV2 {
    static let list = "album.list"
    static let items = "album.items"
    static let create = "album.create"
    static let rename = "album.rename"
    static let delete = "album.delete"
    static let addItems = "album.add_items"
    static let removeItems = "album.remove_items"
}
