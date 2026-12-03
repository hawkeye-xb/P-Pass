import Photos
import PhotosUI
import SwiftUI
import UIKit

/// `PHLivePhoto` 合成与 `PHLivePhotoView` 播放桥接（隔离在 `Live/`，遵守 M.1 不让 UI 目录碰 PhotoKit）。
final class LivePhotoViewBridge: LivePhotoViewing, @unchecked Sendable {
    typealias RequestSynthesizer = @MainActor (
        _ urls: [URL],
        _ placeholder: UIImage?,
        _ targetSize: CGSize,
        _ completion: @escaping (PHLivePhoto?, [AnyHashable: Any]?) -> Void
    ) -> PHLivePhotoRequestID

    private let requestLivePhoto: RequestSynthesizer
    private let cancelRequest: @Sendable (PHLivePhotoRequestID) -> Void

    init(
        requestLivePhoto: RequestSynthesizer? = nil,
        cancelRequest: (@Sendable (PHLivePhotoRequestID) -> Void)? = nil
    ) {
        self.requestLivePhoto = requestLivePhoto ?? { urls, placeholder, targetSize, completion in
            PHLivePhoto.request(
                withResourceFileURLs: urls,
                placeholderImage: placeholder,
                targetSize: targetSize,
                contentMode: .aspectFit,
                resultHandler: completion
            )
        }
        self.cancelRequest = cancelRequest ?? { id in
            PHLivePhoto.cancelRequest(withRequestID: id)
        }
    }

    @MainActor
    func synthesizeLivePhoto(stillImageURL: URL, pairedVideoURL: URL, placeholderImage: UIImage?) async -> AnyObject? {
        guard !Task.isCancelled else { return nil }
        let targetSize = placeholderImage?.size ?? CGSize(width: 1440, height: 1440)
        let box = LivePhotoSynthesisBox(cancelRequest: cancelRequest)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<AnyObject?, Never>) in
                guard box.install(continuation) else { return }
                let reqId = requestLivePhoto([stillImageURL, pairedVideoURL], placeholderImage, targetSize) { livePhoto, info in
                    let degraded = (info?[PHLivePhotoInfoIsDegradedKey] as? Bool) == true
                    let cancelled = (info?[PHLivePhotoInfoCancelledKey] as? Bool) == true
                    if degraded && !cancelled { return }
                    let hasError = info?[PHLivePhotoInfoErrorKey] != nil
                    let resolved: AnyObject? = (!cancelled && !hasError) ? livePhoto : nil
                    box.complete(with: resolved)
                }
                box.setRequestId(reqId)
            }
        } onCancel: {
            box.cancel()
        }
    }

    @MainActor
    func makeLivePhotoView(livePhoto: AnyObject, muted: Bool, onEnded: @escaping () -> Void) -> AnyView {
        guard let typed = livePhoto as? PHLivePhoto else {
            return AnyView(Color.clear)
        }
        return AnyView(
            SystemLivePhotoView(livePhoto: typed, muted: muted, onEnded: onEnded)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
    }
}

private struct SystemLivePhotoView: UIViewRepresentable {
    let livePhoto: PHLivePhoto
    let muted: Bool
    let onEnded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onEnded: onEnded)
    }

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.backgroundColor = .clear
        view.contentMode = .scaleAspectFit
        view.isMuted = muted
        view.delegate = context.coordinator
        view.livePhoto = livePhoto
        context.coordinator.startIfNeeded(on: view, for: livePhoto)
        return view
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        view.contentMode = .scaleAspectFit
        view.isMuted = muted
        context.coordinator.onEnded = onEnded
        if view.livePhoto !== livePhoto {
            view.stopPlayback()
            view.livePhoto = livePhoto
            context.coordinator.resetStarted()
        }
        context.coordinator.startIfNeeded(on: view, for: livePhoto)
    }

    static func dismantleUIView(_ view: PHLivePhotoView, coordinator: Coordinator) {
        view.stopPlayback()
        view.delegate = nil
        view.livePhoto = nil
    }

    final class Coordinator: NSObject, PHLivePhotoViewDelegate {
        var onEnded: () -> Void
        private weak var startedFor: PHLivePhoto?

        init(onEnded: @escaping () -> Void) {
            self.onEnded = onEnded
        }

        func resetStarted() {
            startedFor = nil
        }

        func startIfNeeded(on view: PHLivePhotoView, for livePhoto: PHLivePhoto) {
            guard startedFor !== livePhoto else { return }
            startedFor = livePhoto
            DispatchQueue.main.async {
                view.startPlayback(with: .full)
            }
        }

        func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            DispatchQueue.main.async { [weak self] in
                self?.onEnded()
            }
        }
    }
}

private final class LivePhotoSynthesisBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AnyObject?, Never>?
    private var requestId: PHLivePhotoRequestID?
    private var cancelled = false
    private var finished = false
    private let cancelRequest: @Sendable (PHLivePhotoRequestID) -> Void

    init(cancelRequest: @escaping @Sendable (PHLivePhotoRequestID) -> Void) {
        self.cancelRequest = cancelRequest
    }

    func install(_ continuation: CheckedContinuation<AnyObject?, Never>) -> Bool {
        let alreadyCancelled: Bool = lock.withLock {
            if cancelled {
                finished = true
                return true
            }
            self.continuation = continuation
            return false
        }
        if alreadyCancelled {
            continuation.resume(returning: nil)
            return false
        }
        return true
    }

    func setRequestId(_ id: PHLivePhotoRequestID) {
        let shouldCancel: Bool = lock.withLock {
            if cancelled { return true }
            if !finished { requestId = id }
            return false
        }
        if shouldCancel { cancelRequest(id) }
    }

    func complete(with value: AnyObject?) {
        let cont: CheckedContinuation<AnyObject?, Never>? = lock.withLock {
            guard !finished, let c = continuation else { return nil }
            finished = true
            continuation = nil
            requestId = nil
            return c
        }
        cont?.resume(returning: value)
    }

    func cancel() {
        let (cont, id): (CheckedContinuation<AnyObject?, Never>?, PHLivePhotoRequestID?) = lock.withLock {
            cancelled = true
            let req = requestId
            requestId = nil
            guard !finished, let c = continuation else { return (nil, req) }
            finished = true
            continuation = nil
            return (c, req)
        }
        if let id { cancelRequest(id) }
        cont?.resume(returning: nil)
    }
}
