import Foundation
import Photos
import PPassCore
import PPassMedia
import UniformTypeIdentifiers

/// 有限访问时用户允许的相册照片句柄，轮到传输时再取原图。
struct PHAssetPayload: PickedPayload, @unchecked Sendable {
    let localIdentifier: String
    private let metadataResolver: @Sendable (String) -> (fileName: String?, mimeType: String?)?

    init(
        localIdentifier: String,
        metadataResolver: @escaping @Sendable (String) -> (fileName: String?, mimeType: String?)? = PHAssetPayload.resolveResourceMetadata(for:)
    ) {
        self.localIdentifier = localIdentifier
        self.metadataResolver = metadataResolver
    }

    static func fetchAllowedImageIdentifiers(limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        let options = PHFetchOptions()
        options.fetchLimit = limit
        let result = PHAsset.fetchAssets(with: .image, options: options)
        var ids: [String] = []
        ids.reserveCapacity(min(result.count, limit))
        result.enumerateObjects { asset, _, stop in
            ids.append(asset.localIdentifier)
            if ids.count >= limit { stop.pointee = true }
        }
        return ids
    }

    static func resolveResourceMetadata(for localIdentifier: String) -> (fileName: String?, mimeType: String?)? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject else {
            return nil
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let index = selectOriginalResource(types: resources.map(\.type), mediaType: asset.mediaType)
            ?? resources.firstIndex { $0.type == .photo || $0.type == .fullSizePhoto }
        guard let resource = index.map({ resources[$0] }) else { return nil }
        let mime = UTType(resource.uniformTypeIdentifier)?.preferredMIMEType
        return (resource.originalFilename, mime)
    }

    static func allowedImages(
        limit: Int = PickedQueue.maxPick,
        fetchIdentifiers: (Int) -> [String] = PHAssetPayload.fetchAllowedImageIdentifiers(limit:),
        metadataResolver: @escaping @Sendable (String) -> (fileName: String?, mimeType: String?)? = PHAssetPayload.resolveResourceMetadata(for:)
    ) -> [(fileName: String, mimeType: String, payload: PickedPayload)] {
        guard limit > 0 else { return [] }
        let ids = Array(fetchIdentifiers(limit).prefix(limit))
        return ids.enumerated().map { index, id in
            ("IMG_\(index + 1).jpg", "image/jpeg", PHAssetPayload(localIdentifier: id, metadataResolver: metadataResolver))
        }
    }

    func resolveMetadata(fallbackFileName: String, fallbackMimeType: String) async -> (fileName: String, mimeType: String) {
        let resolved = metadataResolver(localIdentifier)
        let rawName = resolved?.fileName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (rawName?.isEmpty == false ? rawName : nil) ?? fallbackFileName
        let rawMime = resolved?.mimeType?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mime = (rawMime?.isEmpty == false ? rawMime : nil) ?? fallbackMimeType
        return (name, mime)
    }
}

/// PHPicker 选中的项：`NSItemProvider` 仅在本进程内有效，轮到时再拷出临时文件（系统临时文件在回调返回后即删除）。
struct PHPickedPayload: PickedFilePayload, @unchecked Sendable {
    let provider: NSItemProvider
    let type: UTType

    /// 选择器不提供 assetIdentifier 与拍摄时间；只接受照片或视频。
    static func describe(_ provider: NSItemProvider, index: Int) -> (name: String, mime: String, payload: PickedPayload)? {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        guard let type = types.first(where: { $0.conforms(to: .image) || $0.conforms(to: .movie) }) else { return nil }
        let isImage = type.conforms(to: .image)
        let base = (provider.suggestedName ?? "").isEmpty ? "PICK_\(index + 1)" : provider.suggestedName!
        let ext = type.preferredFilenameExtension ?? (isImage ? "jpg" : "mov")
        let name = base.lowercased().hasSuffix(".\(ext)") ? base : "\(base).\(ext)"
        let fallback = isImage ? "image/jpeg" : "video/quicktime"
        return (name, type.preferredMIMEType ?? fallback, PHPickedPayload(provider: provider, type: type))
    }

    /// 取这一张的原始文件，拷进 [directory] 下一个独立子目录，返回拷贝的路径。响应 Task 取消（停掉系统的加载）。
    func copy(into directory: URL, fileName: String) async throws -> URL {
        let fm = FileManager.default
        let dir = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent((fileName as NSString).lastPathComponent)
        let progress = ProgressBox()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    progress.set(provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                        guard let url else { return cont.resume(throwing: error ?? PickedLoadError.noFile) }
                        do {
                            try fm.copyItem(at: url, to: dest) // 回调一返回，系统就删 url：必须在这里拷
                            cont.resume()
                        } catch { cont.resume(throwing: error) }
                    })
                }
            } onCancel: { progress.cancel() }
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
        if Task.isCancelled { try? fm.removeItem(at: dir); throw CancellationError() }
        return dest
    }
}

struct FilePickedPayload: PickedFilePayload, @unchecked Sendable {
    let url: URL
    let type: UTType
    let selectionLimit: Int?
    let coordinateRead: (URL, (URL) -> Void) -> NSError?

    static func coordinateFile(at url: URL, accessor: (URL) -> Void) -> NSError? {
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { newURL in
            accessor(newURL)
        }
        return error
    }

    init(url: URL, type: UTType, selectionLimit: Int? = nil, coordinateRead: @escaping (URL, (URL) -> Void) -> NSError? = FilePickedPayload.coordinateFile) {
        self.url = url
        self.type = type
        self.selectionLimit = selectionLimit
        self.coordinateRead = coordinateRead
    }

    static func describe(_ url: URL, index: Int) -> (name: String, mime: String, payload: PickedPayload)? {
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image) || type.conforms(to: .movie) else { return nil }
        let name = url.lastPathComponent.isEmpty ? "FILE_\(index + 1)" : url.lastPathComponent
        let fallback = type.conforms(to: .image) ? "image/jpeg" : "video/quicktime"
        return (name, type.preferredMIMEType ?? fallback, FilePickedPayload(url: url, type: type))
    }

    /// 只在读取这一张时持有安全作用域；provider 按引用导入后仍使用 App 自己持有的副本。
    func copy(into directory: URL, fileName: String) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        let dir = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent((fileName as NSString).lastPathComponent)
        do {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            var copyError: Error?
            let coordinationError = coordinateRead(url) { coordinatedURL in
                do { try fm.copyItem(at: coordinatedURL, to: dest) } catch { copyError = error }
            }
            if let coordinationError { throw coordinationError }
            if let copyError { throw copyError }
            try Task.checkCancellation()
            return dest
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }
}

enum PickedLoadError: Error { case noFile }

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var progress: Progress?
    private var cancelled = false
    func set(_ p: Progress) { lock.lock(); progress = p; let c = cancelled; lock.unlock(); if c { p.cancel() } }
    func cancel() { lock.lock(); cancelled = true; let p = progress; lock.unlock(); p?.cancel() }
}
