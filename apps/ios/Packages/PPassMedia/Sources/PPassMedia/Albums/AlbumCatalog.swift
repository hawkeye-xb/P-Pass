import Foundation
import Photos

/// 可选范围里的一个相册。因一张照片可同时属于多个相册，范围计数需由 ``AlbumScope`` 算并集而非各 ``count`` 之和。
public struct MediaAlbum: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// 「最近项目 / Recents」（`smartAlbumUserLibrary`）：iOS 相机拍的照片只在这里，不在任何用户相册中，必须可选。
        case library
        /// 用户自建相册、同步相册与导入相册。
        case userAlbum
        /// 系统智能相册，白名单见 ``AlbumCatalog/selectableSmartSubtypes``。
        case smartAlbum(PHAssetCollectionSubtype)
    }

    /// `PHAssetCollection.localIdentifier`（字符串形式的系统相册唯一标识）。
    public let id: String
    /// nil = 系统未给名或空白，由 UI 本地化成「未命名相册」。
    public let title: String?
    public let kind: Kind
    /// 照片 + 视频（不含隐藏项），仅代表本相册自身计数。
    public let count: Int
    public let imageCount: Int
    public let videoCount: Int
    /// 封面 = 相册内 `creationDate` 最新的一项；空相册为 nil。
    public let coverAssetId: String?
}

/// 枚举可选范围相册：收「最近项目」、用户相册（含空相册）及非空智能相册白名单；
/// 排除「已隐藏」「最近删除」「最近添加」、iCloud 共享相簿与照片流。
public struct AlbumCatalog {
    /// 可选的智能相册子类型，顺序即列表里的顺序（对齐「照片」App 的「媒体类型」一栏）。
    /// 用原始值比较而不是 Swift case，`smartAlbumSpatial`（iOS 18）在 iOS 16 上也能编译、只是枚举不到。
    public static let selectableSmartSubtypes: [Int] = [
        PHAssetCollectionSubtype.smartAlbumFavorites.rawValue,       // 203
        PHAssetCollectionSubtype.smartAlbumVideos.rawValue,          // 202
        PHAssetCollectionSubtype.smartAlbumSelfPortraits.rawValue,   // 210
        PHAssetCollectionSubtype.smartAlbumLivePhotos.rawValue,      // 213
        PHAssetCollectionSubtype.smartAlbumDepthEffect.rawValue,     // 212
        PHAssetCollectionSubtype.smartAlbumPanoramas.rawValue,       // 201
        PHAssetCollectionSubtype.smartAlbumTimelapses.rawValue,      // 204
        PHAssetCollectionSubtype.smartAlbumSlomoVideos.rawValue,     // 208
        PHAssetCollectionSubtype.smartAlbumCinematic.rawValue,       // 218
        219,                                                         // smartAlbumSpatial（iOS 18+）
        PHAssetCollectionSubtype.smartAlbumBursts.rawValue,          // 207
        PHAssetCollectionSubtype.smartAlbumScreenshots.rawValue,     // 211
        PHAssetCollectionSubtype.smartAlbumScreenRecordings.rawValue, // 220
        PHAssetCollectionSubtype.smartAlbumAnimated.rawValue,        // 214
        PHAssetCollectionSubtype.smartAlbumLongExposures.rawValue,   // 215
        PHAssetCollectionSubtype.smartAlbumRAW.rawValue,             // 217
    ]

    /// 可选的用户相册子类型。共享相簿（101）与照片流（100）不在内。
    public static let selectableAlbumSubtypes: Set<Int> = [
        PHAssetCollectionSubtype.albumRegular.rawValue,      // 2
        PHAssetCollectionSubtype.albumSyncedEvent.rawValue,  // 3
        PHAssetCollectionSubtype.albumSyncedFaces.rawValue,  // 4
        PHAssetCollectionSubtype.albumSyncedAlbum.rawValue,  // 5
        PHAssetCollectionSubtype.albumImported.rawValue,     // 6
    ]

    private let library: PhotoLibraryReading

    public init(library: PhotoLibraryReading) {
        self.library = library
    }

    /// 可选相册列表：「最近项目」最前，用户相册保持「照片」App 原序，最后是非空智能相册。
    public func listAlbums() -> [MediaAlbum] {
        var library: [MediaAlbum] = []
        var userAlbums: [MediaAlbum] = []
        var smartBySubtype: [Int: [MediaAlbum]] = [:]

        // 一次批量统计：直接复用枚举出的集合实例，不按 id 逐个反查。
        for (collection, summary) in self.library.collectionSummaries(matching: { Self.selectableKind(of: $0) != nil }) {
            guard let kind = Self.selectableKind(of: collection) else { continue }
            let album = makeAlbum(collection, kind: kind, summary: summary)
            switch kind {
            case .library: library.append(album)
            case .userAlbum: userAlbums.append(album)
            case .smartAlbum:
                guard album.count > 0 else { continue }
                smartBySubtype[collection.subtype.rawValue, default: []].append(album)
            }
        }
        let smart = Self.selectableSmartSubtypes.flatMap { smartBySubtype[$0] ?? [] }
        return library + userAlbums + smart
    }

    /// 可选的集合（不算统计、不排序）。与 ``listAlbums()`` 用同一条取舍规则，只是不查统计，也就没有
    /// 「智能相册只列非空的」与「集合已消失就跳过」这两条（后一条只在批量统计的默认实现里成立；
    /// ``PhotoKitLibrary`` 的批量实现把枚举后被删的集合按空相册给出）。按张判断「照片属于哪些可选相册」时
    /// 这两条自然成立（照片在里面，相册就非空、就还在），所以 ``AlbumMembership`` 用它，免掉每个相册 3 次 fetch。
    public func selectableCollections() -> [LibraryCollection] {
        library.collections().filter { Self.selectableKind(of: $0) != nil }
    }

    /// 一个集合能不能进可选列表、以什么身份进；nil = 不可选。``listAlbums()`` 与 ``selectableCollections()`` 共用。
    static func selectableKind(of collection: LibraryCollection) -> MediaAlbum.Kind? {
        switch collection.type {
        case .smartAlbum where collection.subtype == .smartAlbumUserLibrary:
            return .library
        case .smartAlbum where selectableSmartSubtypes.contains(collection.subtype.rawValue):
            return .smartAlbum(collection.subtype)
        case .album where selectableAlbumSubtypes.contains(collection.subtype.rawValue):
            return .userAlbum
        default:
            return nil
        }
    }

    private func makeAlbum(_ collection: LibraryCollection, kind: MediaAlbum.Kind, summary: CollectionSummary) -> MediaAlbum {
        MediaAlbum(
            id: collection.id,
            title: albumTitleOrNil(collection.title),
            kind: kind,
            count: summary.count,
            imageCount: summary.imageCount,
            videoCount: summary.videoCount,
            coverAssetId: summary.newestAssetId
        )
    }
}

/// 名字为空或全是空白时返回 nil，交给 UI 本地化。
public func albumTitleOrNil(_ title: String?) -> String? {
    guard let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return title
}
