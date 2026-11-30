import Foundation

/// 范围内照片为所选相册照片与视频的去重并集（一张照片可同时属于多个相册，分母须取并集而非各相册计数之和）。
public struct AlbumScope {
    private let library: PhotoLibraryReading

    public init(library: PhotoLibraryReading) {
        self.library = library
    }

    /// 所选相册并集；空集直接返回空，已删除相册贡献空集。
    public func assetIdentifiers(inAlbums albumIds: Set<String>) -> Set<String> {
        var union = Set<String>()
        for id in albumIds.sorted() {
            guard let ids = library.assetIdentifiers(inCollection: id) else { continue }
            union.formUnion(ids)
        }
        return union
    }

    /// 范围计数（精确、去重）。
    public func count(inAlbums albumIds: Set<String>) -> Int {
        assetIdentifiers(inAlbums: albumIds).count
    }
}
