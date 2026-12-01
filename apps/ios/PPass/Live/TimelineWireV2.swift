import Foundation
import PPassCore

/// 非核心层扩展的线协议结构（不触碰核心路径 `PPassCore/Proto/Messages.swift`）。
/// 对齐 Rust `crates/proto/src/msgs.rs` 中的 M1 字段：`duration_ms`、`thumbhash` 与 `ThumbSize::S1440`。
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

    enum CodingKeys: String, CodingKey {
        case hash
        case takenAt = "taken_at"
        case mediaType = "media_type"
        case width, height, bytes
        case srcDevice = "src_device"
        case durationMs = "duration_ms"
        case thumbhash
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
    }
}

/// 扩展 `thumb.get` 请求，支持 `256` / `1024` / `1440`（线上为裸 u32）。
struct ThumbGetV2: Encodable, Equatable, Sendable {
    let hash: String
    let size: UInt32
}

/// `album.list` 请求（空对象）与应答，对齐 Rust `crates/proto/src/msgs.rs`。
struct AlbumListQueryV2: Encodable, Equatable, Sendable {}

struct AlbumSummaryV2: Decodable, Equatable, Sendable {
    let albumId: String
    let name: String
    let coverHash: String?
    let itemCount: UInt64
    let rev: Int64
    let updatedAt: Int64

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case name
        case coverHash = "cover_hash"
        case itemCount = "item_count"
        case rev
        case updatedAt = "updated_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        albumId = try c.decodeIfPresent(String.self, forKey: .albumId) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        coverHash = try c.decodeIfPresent(String.self, forKey: .coverHash)
        itemCount = try c.decodeIfPresent(UInt64.self, forKey: .itemCount) ?? 0
        rev = try c.decodeIfPresent(Int64.self, forKey: .rev) ?? 0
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

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        albumsRev = try c.decodeIfPresent(Int64.self, forKey: .albumsRev) ?? 0
        albums = try c.decodeIfPresent([AlbumSummaryV2].self, forKey: .albums) ?? []
    }
}

enum AlbumMethodsV2 {
    static let list = "album.list"
}
