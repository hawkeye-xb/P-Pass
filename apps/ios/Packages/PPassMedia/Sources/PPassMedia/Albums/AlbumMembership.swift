import Foundation

/// 照片所属的可选相册列表（按 `String` 升序）：``all()`` 拼全表用于对账，``of(_:)`` 仅算给定资产用于取件与 lookup，两者结果必须严格一致。
public struct AlbumMembership {
    private let library: PhotoLibraryReading

    public init(library: PhotoLibraryReading) {
        self.library = library
    }

    /// 全图库：assetId → 所属可选相册（升序）。不在任何可选相册里的照片不出现。
    public func all() -> [String: [String]] {
        var out: [String: [String]] = [:]
        for collection in AlbumCatalog(library: library).selectableCollections() {
            for id in library.assetIdentifiers(inCollection: collection.id) ?? [] {
                out[id, default: []].append(collection.id)
            }
        }
        for key in out.keys { out[key]?.sort() }
        return out
    }

    /// 只算 [assetIds] 这几张：普通用户相册走 PhotoKit 反查（`fetchAssetCollectionsContaining`），
    /// 智能相册（反查实测恒空）与同步/导入相册逐集合带谓词精确查。
    public func of(_ assetIds: [String]) -> [String: [String]] {
        guard !assetIds.isEmpty else { return [:] }
        var out: [String: [String]] = [:]
        var regular = Set<String>()
        for collection in AlbumCatalog(library: library).selectableCollections() {
            if Self.trustsReverseLookup(collection) {
                regular.insert(collection.id)
                continue
            }
            for id in library.assetIdentifiers(inCollection: collection.id, among: assetIds) ?? [] {
                out[id, default: []].append(collection.id)
            }
        }
        if !regular.isEmpty {
            for (id, albums) in library.userAlbumIdentifiers(containing: assetIds) {
                out[id, default: []].append(contentsOf: albums.filter { regular.contains($0) })
            }
        }
        for key in out.keys { out[key]?.sort() }
        return out.filter { !$0.value.isEmpty }
    }

    /// 哪些集合按反查算：只有普通用户相册（真库实测反查准确）。其余一律逐个精确查。
    static func trustsReverseLookup(_ collection: LibraryCollection) -> Bool {
        collection.type == .album && collection.subtype == .albumRegular
    }

    /// 范围键：所属相册 id（已排序）用换行连接；没有所属相册时为空串。
    public static func key(_ albums: [String]?) -> String {
        (albums ?? []).joined(separator: "\n")
    }
}
