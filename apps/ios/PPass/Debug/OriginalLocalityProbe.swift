#if DEBUG
import Foundation
import Photos
import PPassCore
import PPassMedia

/// 仅 DEBUG：启动时只读记录 `ppass-test-` 前缀测试文件的在库状态（不下载、不碰用户照片）。
enum OriginalLocalityProbe {
    static func logTestFilesAtLaunch() {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        Task.detached(priority: .utility) {
            let all = PHAsset.fetchAssets(with: nil)
            var found: [(String, PHAsset, [PHAssetResource])] = []
            all.enumerateObjects { asset, _, _ in
                let resources = PHAssetResource.assetResources(for: asset)
                if let name = resources.first(where: { $0.type == .photo || $0.type == .video })?.originalFilename,
                   name.hasPrefix("ppass-test-") {
                    let label = String(name.dropFirst("ppass-test-".count).prefix { $0 != "." })
                    found.append((label, asset, resources))
                }
            }
            AppLog.log("probe: test files found=\(found.count) library=\(all.count)")
            for (label, asset, resources) in found.sorted(by: { $0.0 < $1.0 }) {
                let content = await OriginalContentReader().read(asset, resources: resources)
                let selected = content.resourceIndex.map { resources[$0] }
                let local = await selected.asyncMap { await PhotoKitOriginalSource.isLocal($0) } ?? nil
                let modified = Int64((asset.modificationDate ?? .distantPast).timeIntervalSince1970)
                // 所属用户相册的子类型（不写相册名）：看测试相册有没有同步到手机。
                var albums: [String] = []
                PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
                    .enumerateObjects { c, _, _ in albums.append(String(c.assetCollectionSubtype.rawValue)) }
                AppLog.log("probe: test=\(label) \(LogRedact.id(asset.localIdentifier)) mediaType=\(asset.mediaType.rawValue) "
                    + "resources=[\(resources.map { String($0.type.rawValue) }.joined(separator: ","))] "
                    + "selected=\(selected.map { String($0.type.rawValue) } ?? "-") local=\(local.map { $0 ? "yes" : "no" } ?? "unknown") "
                    + "version=\(content.version) degraded=\(content.degraded) modified=\(modified) "
                    + "userAlbums=[\(albums.joined(separator: ","))]")
            }
        }
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async -> T) async -> T? {
        guard let value = self else { return nil }
        return await transform(value)
    }
}
#endif
