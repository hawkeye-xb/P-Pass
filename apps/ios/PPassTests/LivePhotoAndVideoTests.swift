import AVFoundation
import Foundation
import PPassCore
import PPassMedia
import SwiftUI
import UIKit
import XCTest
@testable import PPass

@MainActor
final class LivePhotoAndVideoTests: XCTestCase {
    private var tmpDir: URL!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("m25-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        LiveTimeline.clearShareDir()
        try? FileManager.default.removeItem(at: LiveTimeline.videoCacheDir)
    }

    override func tearDownWithError() throws {
        LiveTimeline.clearShareDir()
        try? FileManager.default.removeItem(at: LiveTimeline.videoCacheDir)
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
    }

    // MARK: - 1. 视频默认静音切条复位（#156）

    func test_video_defaults_muted_and_resets_mute_across_item_switches_and_reentry() {
        let controller = InlineVideoPlayerController()
        let urlA = tmpDir.appendingPathComponent("a.mp4")
        let urlB = tmpDir.appendingPathComponent("b.mp4")

        controller.prepare(url: urlA, asset: nil, itemId: "video-a", active: true)
        XCTAssertTrue(controller.isMuted, "首次进入视频必须默认静音")
        XCTAssertEqual(controller.player?.isMuted, true)

        controller.toggleMute()
        XCTAssertFalse(controller.isMuted)
        XCTAssertEqual(controller.player?.isMuted, false)

        // 切到下一条视频：禁止延续上一条的未静音状态。
        controller.prepare(url: urlB, asset: nil, itemId: "video-b", active: true)
        XCTAssertTrue(controller.isMuted, "切到新视频条目必须强行复位为静音")
        XCTAssertEqual(controller.player?.isMuted, true)

        // 取消静音后滑走再滑回同一条：同样必须复位为静音。
        controller.toggleMute()
        XCTAssertFalse(controller.isMuted)
        controller.handleActiveChange(false)
        XCTAssertTrue(controller.isMuted)
        XCTAssertEqual(controller.player?.isMuted, true)

        controller.handleActiveChange(true)
        XCTAssertTrue(controller.isMuted, "滑回视频条目必须重新从静音起播")
        XCTAssertEqual(controller.player?.isMuted, true)
    }

    // MARK: - 2. 流式播放、取消与编码/断流错误分类（#847）

    func test_video_error_classifier_distinguishes_unsupported_codec_and_network() {
        XCTAssertEqual(
            VideoPlaybackErrorClassifier.classify(NSError(domain: AVFoundationErrorDomain, code: AVError.fileFormatNotRecognized.rawValue)),
            .unsupportedCodec
        )
        XCTAssertEqual(
            VideoPlaybackErrorClassifier.classify(NSError(domain: AVFoundationErrorDomain, code: AVError.decoderNotFound.rawValue)),
            .unsupportedCodec
        )
        XCTAssertEqual(
            VideoPlaybackErrorClassifier.classify(NSError(domain: AVFoundationErrorDomain, code: AVError.undecodableMediaData.rawValue)),
            .unsupportedCodec
        )
        let wrappedCodec = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.unknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -12910)]
        )
        XCTAssertEqual(VideoPlaybackErrorClassifier.classify(wrappedCodec), .unsupportedCodec)

        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertEqual(VideoPlaybackErrorClassifier.classify(offline), .network)
        let wrappedNetwork = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.unknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))]
        )
        XCTAssertEqual(VideoPlaybackErrorClassifier.classify(wrappedNetwork), .network)
        XCTAssertEqual(VideoPlaybackErrorClassifier.classify(CancellationError()), .cancelled)
    }

    func test_loopback_stream_opens_and_cancels_immediately_on_stop_and_retry() async throws {
        let session = FakeRangeSession(url: URL(string: "ppass-range://stream/test-1")!)
        let provider = FakeRangeLoopbackProvider(session: session)
        let timeline = DummyTimelineSource()
        let item = TimelineItem(
            id: String(repeating: "aa", count: 32),
            takenAt: Date(),
            isVideo: true,
            width: 1920,
            height: 1080,
            bytes: 4_096,
            isMine: false
        )

        let model = VideoPlaybackModel(item: item, timeline: timeline, rangeLoopback: provider)
        model.play()

        let deadline = Date().addingTimeInterval(3)
        while model.phase != .ready(session.playbackURL), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.phase, .ready(session.playbackURL))
        XCTAssertNotNil(model.streamAsset, "接入 VideoRangeLoopbackProviding 后应构造对应 AVURLAsset")
        XCTAssertEqual(provider.openCount, 1)

        // 切走/关闭时立即取消在飞请求并关闭会话，退回 cover。
        model.stop()
        XCTAssertEqual(session.cancelCount, 1)
        XCTAssertEqual(session.closeCount, 1)
        XCTAssertEqual(model.phase, .cover)
        XCTAssertNil(model.streamAsset)
    }

    func test_loopback_network_failure_does_not_hang_and_records_network_kind() async throws {
        let provider = FailingRangeLoopbackProvider(error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost))
        let timeline = DummyTimelineSource()
        let item = TimelineItem(
            id: String(repeating: "bb", count: 32),
            takenAt: Date(),
            isVideo: true,
            width: 1280,
            height: 720,
            bytes: 2_048,
            isMine: false
        )

        let model = VideoPlaybackModel(item: item, timeline: timeline, rangeLoopback: provider)
        model.play()

        let deadline = Date().addingTimeInterval(3)
        while model.phase != .failed, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.phase, .failed)
        XCTAssertEqual(model.errorKind, .network)
    }

    func test_inline_video_controller_stops_buffering_and_exposes_codec_and_network_errors() {
        let controller = InlineVideoPlayerController()
        let url = tmpDir.appendingPathComponent("bad-codec.mkv")
        controller.prepare(url: url, asset: nil, itemId: "bad-1", active: true)

        controller.handleItemError(NSError(domain: AVFoundationErrorDomain, code: AVError.decoderNotFound.rawValue))
        XCTAssertFalse(controller.isBuffering, "出错后绝不允许继续转圈")
        XCTAssertEqual(controller.playbackFailure, .unsupportedCodec)

        controller.handleItemError(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        XCTAssertFalse(controller.isBuffering)
        XCTAssertEqual(controller.playbackFailure, .network)
    }

    func test_inline_video_renders_codec_guidance_and_share_button_and_network_retry_in_hosted_view() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)

        let codecPres = InlineVideoErrorCard.presentation(for: .unsupportedCodec, hasRetry: true, hasShareOriginal: true)
        XCTAssertEqual(codecPres.message, L.s("ios_video_unsupported_codec"))
        XCTAssertEqual(codecPres.actionTitle, L.s("ios_video_share_original"))
        XCTAssertEqual(codecPres.actionIdentifier, "viewerVideoShareOriginalButton")

        let netPres = InlineVideoErrorCard.presentation(for: .network, hasRetry: true, hasShareOriginal: true)
        XCTAssertEqual(netPres.message, L.s("ios_video_stream_interrupted"))
        XCTAssertEqual(netPres.actionTitle, L.s("try_again"))
        XCTAssertEqual(netPres.actionIdentifier, "viewerVideoRetryButton")

        func renderCard(_ failure: VideoPlaybackErrorKind) -> Data? {
            let host = UIHostingController(
                rootView: InlineVideoErrorCard(failure: failure, onRetry: {}, onShareOriginal: {})
                    .frame(width: 393, height: 300)
            )
            let win = UIWindow(windowScene: scene)
            win.frame = CGRect(x: 0, y: 0, width: 393, height: 400)
            win.rootViewController = host
            win.makeKeyAndVisible()
            host.view.frame = win.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let png = UIGraphicsImageRenderer(size: win.bounds.size).image { _ in
                win.drawHierarchy(in: win.bounds, afterScreenUpdates: true)
            }.pngData()
            host.willMove(toParent: nil)
            win.rootViewController = nil
            win.isHidden = true
            return png
        }

        let codecPNG = try XCTUnwrap(renderCard(.unsupportedCodec))
        let networkPNG = try XCTUnwrap(renderCard(.network))
        XCTAssertNotEqual(codecPNG, networkPNG, "不支持编码提示卡与断流重试卡必须在界面上真实渲染为不同内容")
    }

    func test_byte_range_loopback_session_cancels_and_closes_reader() {
        final class FakeByteReader: VideoByteRangeReading, @unchecked Sendable {
            let totalBytes: Int64 = 1024
            let contentTypeUTI = "public.mpeg-4"
            private let lock = NSLock()
            var cancelled = 0
            var closed = 0

            func readRange(offset: Int64, length: Int) async throws -> Data {
                Data(repeating: 0x11, count: length)
            }
            func cancel() { lock.withLock { cancelled += 1 } }
            func close() { lock.withLock { closed += 1 } }
        }

        let reader = FakeByteReader()
        let session = ByteRangeLoopbackSession(reader: reader)
        XCTAssertEqual(session.playbackURL.scheme, "ppass-range")
        XCTAssertNotNil(session.resourceLoaderDelegate)

        session.cancelInFlight()
        XCTAssertEqual(reader.cancelled, 1)
        session.close()
        XCTAssertEqual(reader.closed, 1)
    }

    func test_byte_range_loopback_session_cancels_inflight_read_on_resource_loader_didCancel() async throws {
        let readStarted = expectation(description: "AVAssetResourceLoader entered readRange")
        let readTaskCancelled = expectation(description: "in-flight readRange task cancelled")

        final class BlockingByteReader: VideoByteRangeReading, @unchecked Sendable {
            let totalBytes: Int64 = 1024 * 1024
            let contentTypeUTI = "public.mpeg-4"
            private let lock = NSLock()
            private var startedFulfilled = false
            private var taskCancelledFulfilled = false
            private let onStart: @Sendable () -> Void
            private let onTaskCancel: @Sendable () -> Void
            private var _cancelCalls = 0
            private var _readTaskCancelCount = 0
            var cancelCalls: Int { lock.withLock { _cancelCalls } }
            var readTaskCancelCount: Int { lock.withLock { _readTaskCancelCount } }

            init(onStart: @escaping @Sendable () -> Void, onTaskCancel: @escaping @Sendable () -> Void) {
                self.onStart = onStart
                self.onTaskCancel = onTaskCancel
            }

            func readRange(offset: Int64, length: Int) async throws -> Data {
                // 放行首个 2 字节探针请求，让 AVPlayer 进入正文分片拉取并阻塞在在途 readRange。
                if length <= 2 {
                    return Data(repeating: 0x00, count: length)
                }
                let fireStart = lock.withLock { () -> Bool in
                    guard !startedFulfilled else { return false }
                    startedFulfilled = true
                    return true
                }
                if fireStart { onStart() }

                return try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    return Data(repeating: 0x22, count: length)
                } onCancel: {
                    let fireCancel = self.lock.withLock { () -> Bool in
                        self._readTaskCancelCount += 1
                        guard !self.taskCancelledFulfilled else { return false }
                        self.taskCancelledFulfilled = true
                        return true
                    }
                    if fireCancel { self.onTaskCancel() }
                }
            }

            func cancel() { lock.withLock { _cancelCalls += 1 } }
            func close() {}
        }

        final class SpyResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
            let session: ByteRangeLoopbackSession
            private let lock = NSLock()
            private var _shouldWaitCount = 0
            private var _didCancelCount = 0
            var shouldWaitCount: Int { lock.withLock { _shouldWaitCount } }
            var didCancelCount: Int { lock.withLock { _didCancelCount } }
            private var lastLoader: AVAssetResourceLoader?
            private var lastBlockedRequest: AVAssetResourceLoadingRequest?

            init(session: ByteRangeLoopbackSession) {
                self.session = session
            }

            func resourceLoader(
                _ resourceLoader: AVAssetResourceLoader,
                shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
            ) -> Bool {
                lock.withLock {
                    _shouldWaitCount += 1
                    lastLoader = resourceLoader
                    if let dr = loadingRequest.dataRequest, dr.requestedLength > 2 {
                        lastBlockedRequest = loadingRequest
                    }
                }
                return session.resourceLoader(resourceLoader, shouldWaitForLoadingOfRequestedResource: loadingRequest)
            }

            func resourceLoader(
                _ resourceLoader: AVAssetResourceLoader,
                didCancel loadingRequest: AVAssetResourceLoadingRequest
            ) {
                lock.withLock { _didCancelCount += 1 }
                session.resourceLoader(resourceLoader, didCancel: loadingRequest)
            }

            func snapshotBlocked() -> (AVAssetResourceLoader, AVAssetResourceLoadingRequest)? {
                lock.withLock {
                    guard let l = lastLoader, let r = lastBlockedRequest else { return nil }
                    return (l, r)
                }
            }
        }

        let reader = BlockingByteReader(
            onStart: { readStarted.fulfill() },
            onTaskCancel: { readTaskCancelled.fulfill() }
        )
        let session = ByteRangeLoopbackSession(reader: reader)
        let spy = SpyResourceLoaderDelegate(session: session)
        let queue = DispatchQueue(label: "com.ppass.tests.resource-loader-cancel")
        let asset = AVURLAsset(url: session.playbackURL)
        asset.resourceLoader.setDelegate(spy, queue: queue)

        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        player.play()

        await fulfillment(of: [readStarted], timeout: 5.0)
        let (loader, activeRequest) = try XCTUnwrap(spy.snapshotBlocked(), "AVPlayer 必须发出真实的正文 AVAssetResourceLoadingRequest")

        // 先尝试通过 AVPlayer 切走触发系统 didCancel；若模拟器 AVPlayer 未主动回调 didCancel，则直接对真实在途请求驱动 resourceLoader(_:didCancel:)。
        player.replaceCurrentItem(with: nil)
        asset.cancelLoading()
        if spy.didCancelCount == 0 {
            queue.sync {
                spy.resourceLoader(loader, didCancel: activeRequest)
            }
        }

        await fulfillment(of: [readTaskCancelled], timeout: 5.0)
        XCTAssertGreaterThanOrEqual(spy.shouldWaitCount, 1)
        XCTAssertGreaterThanOrEqual(spy.didCancelCount, 1, "必须经过 resourceLoader(_:didCancel:) 路径取消")
        XCTAssertGreaterThanOrEqual(reader.cancelCalls, 1, "didCancel 必须立即通知 reader.cancel()")
        XCTAssertGreaterThanOrEqual(reader.readTaskCancelCount, 1, "didCancel 必须取消在飞的 readRange 协程任务")
        session.close()
    }

    // MARK: - 3. Live Photo 元数据、角标与退回静图（#2264 / #2265）

    func test_asset_meta_v2_decodes_motion_clip_and_ignores_it_for_videos() throws {
        let json = """
        {
          "hash": "\(String(repeating: "12", count: 32))",
          "taken_at": 1700000000,
          "media_type": "image/heic",
          "width": 4032,
          "height": 3024,
          "bytes": 2400000,
          "motion_clip": {
            "blob_hash": "\(String(repeating: "34", count: 32))",
            "offset": 0,
            "length": 1500000,
            "kind": "live_photo"
          }
        }
        """.data(using: .utf8)!
        let meta = try JSONDecoder().decode(AssetMetaV2.self, from: json)
        let tl = LiveTimeline(client: { nil }, myNodeId: { nil }, fetchBlob: { _, _, _ in "" }, logger: OSLogger())
        let item = tl.item(from: meta)
        XCTAssertTrue(item.isLivePhoto)
        XCTAssertEqual(item.motionClip?.kind, "live_photo")
        XCTAssertEqual(item.motionClip?.offset, 0)
        XCTAssertEqual(item.motionClip?.length, 1_500_000)

        let videoJSON = """
        {
          "hash": "\(String(repeating: "56", count: 32))",
          "taken_at": 1700000000,
          "media_type": "video/mp4",
          "width": 1920,
          "height": 1080,
          "bytes": 5000000,
          "motion_clip": {
            "blob_hash": "\(String(repeating: "78", count: 32))",
            "offset": 0,
            "length": 1500000,
            "kind": "live_photo"
          }
        }
        """.data(using: .utf8)!
        let videoMeta = try JSONDecoder().decode(AssetMetaV2.self, from: videoJSON)
        let videoItem = tl.item(from: videoMeta)
        XCTAssertTrue(videoItem.isVideo)
        XCTAssertFalse(videoItem.isLivePhoto, "视频条目绝不显示 LIVE")
        XCTAssertNil(videoItem.motionClip)
    }

    func test_live_photo_playback_plays_and_immediately_reverts_to_still_on_end_failure_and_stop() async throws {
        let clipURL = tmpDir.appendingPathComponent("clip.mov")
        try Data("ftypqt  ".utf8).write(to: clipURL)
        let stillURL = tmpDir.appendingPathComponent("still.heic")
        try Data("heic".utf8).write(to: stillURL)

        let timeline = StubLiveTimeline(stillURL: stillURL, clipURL: clipURL)
        let bridge = FakeLivePhotoViewing(synthesized: NSObject())
        let item = TimelineItem(
            id: String(repeating: "cc", count: 32),
            takenAt: Date(),
            isVideo: false,
            width: 4032,
            height: 3024,
            bytes: 1_000,
            isMine: false,
            motionClip: LivePhotoMotionClipRef(
                blobHash: String(repeating: "dd", count: 32),
                offset: 0,
                length: 500,
                kind: "live_photo"
            )
        )

        // INV-9：已落入 L1/L2 现成静图时复用合成 PHLivePhoto，播完立即退回清晰静图（0 远端静图下载）
        let model = LivePhotoPlaybackModel(
            item: item,
            timeline: timeline,
            livePhotoViewing: bridge,
            existingLocalOriginal: { _ in
                OriginalAssetLease(hash: item.id, fileURL: stillURL, origin: .cacheBucket4)
            }
        )
        XCTAssertEqual(model.phase, .still)

        await model.playAndWait(stillImage: UIImage(), muted: true)
        XCTAssertEqual(model.phase, .playingSynthesized)
        XCTAssertNotNil(model.synthesizedLivePhoto)

        // 播完立即退回清晰静图，不留假 LIVE 空白帧。
        model.onPlaybackEnded()
        XCTAssertEqual(model.phase, .still)
        XCTAssertNil(model.synthesizedLivePhoto)

        // 未缓存静图（existingLocalOriginal == nil）或无法合成 PHLivePhoto 时，直接以静音片段层叠 1440 秒播，失败时退回静图并给轻提示。
        let fallbackBridge = FakeLivePhotoViewing(synthesized: nil)
        let fallbackModel = LivePhotoPlaybackModel(item: item, timeline: timeline, livePhotoViewing: fallbackBridge)
        await fallbackModel.playAndWait(stillImage: UIImage(), muted: true)
        guard case .playingClip(let playedURL) = fallbackModel.phase else {
            return XCTFail("无法合成或未缓存静图时应退回片段回放，实测 \(fallbackModel.phase)")
        }
        XCTAssertEqual(playedURL, clipURL)

        fallbackModel.onPlaybackFailed(showNotice: true)
        XCTAssertEqual(fallbackModel.phase, .still)
        XCTAssertEqual(fallbackModel.noticeText, L.s("ios_live_photo_unavailable"))
        XCTAssertNil(fallbackModel.clipAsset)

        // 切走/关闭调用 stop() 立即清状态。
        fallbackModel.stop()
        XCTAssertEqual(fallbackModel.phase, .still)
        XCTAssertNil(fallbackModel.noticeText)
    }

    @MainActor
    func test_thumb_renders_live_badge_for_live_photo_only() throws {
        let liveItem = TimelineItem(
            id: String(repeating: "e1", count: 32),
            takenAt: Date(),
            isVideo: false,
            width: 100,
            height: 100,
            bytes: 100,
            isMine: true,
            motionClip: LivePhotoMotionClipRef(blobHash: String(repeating: "e2", count: 32), offset: 0, length: 50, kind: "live_photo")
        )
        let stillItem = TimelineItem(
            id: String(repeating: "f1", count: 32),
            takenAt: Date(),
            isVideo: false,
            width: 100,
            height: 100,
            bytes: 100,
            isMine: true
        )
        let videoItem = TimelineItem(
            id: String(repeating: "f2", count: 32),
            takenAt: Date(),
            isVideo: true,
            width: 1920,
            height: 1080,
            bytes: 4_000,
            isMine: true,
            durationMs: 12_000
        )

        func viewTreeContainsString(_ value: Any, _ target: String) -> Bool {
            if let s = value as? String, s == target { return true }
            if let key = value as? LocalizedStringKey {
                let mirror = Mirror(reflecting: key)
                if let k = mirror.children.first(where: { $0.label == "key" })?.value as? String, k == target {
                    return true
                }
            }
            for child in Mirror(reflecting: value).children {
                if viewTreeContainsString(child.value, target) { return true }
            }
            return false
        }

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )

        func renderThumbPNG(_ item: TimelineItem) -> Data? {
            let host = UIHostingController(
                rootView: Thumb(item: item, timeline: DummyTimelineSource())
                    .frame(width: 120, height: 120)
                    .ignoresSafeArea()
            )
            if #available(iOS 16.4, *) {
                host.safeAreaRegions = []
            }
            let win = UIWindow(windowScene: scene)
            win.frame = CGRect(x: 0, y: 0, width: 120, height: 120)
            win.rootViewController = host
            win.makeKeyAndVisible()
            defer {
                host.willMove(toParent: nil)
                win.rootViewController = nil
                win.isHidden = true
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            host.view.frame = win.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.view.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            var drew = false
            let image = UIGraphicsImageRenderer(size: win.bounds.size, format: format).image { _ in
                drew = win.drawHierarchy(in: win.bounds, afterScreenUpdates: true)
            }
            XCTAssertTrue(drew, "Thumb 离屏 drawHierarchy 快照必须完整绘制")
            guard drew else { return nil }
            return image.pngData()
        }

        // 1. 直接验证 Thumb.body 实际渲染出的视图树（复用 Thumb.badge(for:)），包含 thumbLiveBadge_<id> 与 LIVE 文案。
        let liveThumbBody = Thumb(item: liveItem, timeline: DummyTimelineSource()).body
        XCTAssertTrue(
            viewTreeContainsString(liveThumbBody, "thumbLiveBadge_\(liveItem.id)"),
            "实况照片 Thumb.body 必须包含 thumbLiveBadge_<id>"
        )
        XCTAssertTrue(
            viewTreeContainsString(liveThumbBody, L.s("ios_live_photo_badge")),
            "实况照片 Thumb.body 必须渲染 LIVE 文案"
        )
        XCTAssertTrue(
            viewTreeContainsString(liveThumbBody, "livephoto"),
            "实况照片 Thumb.body 必须渲染 livephoto 图标"
        )
        XCTAssertTrue(
            viewTreeContainsString(liveThumbBody, L.s("a11y_thumb_live_photo")),
            "实况照片 Thumb.body 必须设置实况无障碍标签"
        )

        // 2. 普通静态照片与视频条目绝不渲染 thumbLiveBadge_<id> 或 LIVE 文案。
        let stillThumbBody = Thumb(item: stillItem, timeline: DummyTimelineSource()).body
        XCTAssertFalse(viewTreeContainsString(stillThumbBody, "thumbLiveBadge_\(stillItem.id)"))
        XCTAssertFalse(viewTreeContainsString(stillThumbBody, L.s("ios_live_photo_badge")))
        XCTAssertTrue(viewTreeContainsString(stillThumbBody, L.s("a11y_thumb_photo")))

        let videoThumbBody = Thumb(item: videoItem, timeline: DummyTimelineSource()).body
        XCTAssertFalse(viewTreeContainsString(videoThumbBody, "thumbLiveBadge_\(videoItem.id)"))
        XCTAssertFalse(viewTreeContainsString(videoThumbBody, L.s("ios_live_photo_badge")))
        XCTAssertTrue(viewTreeContainsString(videoThumbBody, "0:12"), "视频条目应通过 Thumb.badge(for:) 渲染时长角标")

        // 3. 真实离屏像素渲染验证 LIVE 角标在画布上可见。
        let livePNG = try XCTUnwrap(renderThumbPNG(liveItem))
        let stillPNG = try XCTUnwrap(renderThumbPNG(stillItem))
        XCTAssertTrue(liveItem.isLivePhoto)
        XCTAssertFalse(stillItem.isLivePhoto)
        XCTAssertEqual(Thumb.badge(for: liveItem), .live(L.s("ios_live_photo_badge")))
        XCTAssertEqual(Thumb.badge(for: stillItem), .none)
        XCTAssertEqual(Thumb.badge(for: videoItem), .videoDuration("0:12"))
        XCTAssertEqual(Thumb.accessibilityLabel(for: liveItem), L.s("a11y_thumb_live_photo"))
        XCTAssertEqual(Thumb.accessibilityLabel(for: stillItem), L.s("a11y_thumb_photo"))
        XCTAssertNotEqual(livePNG, stillPNG, "实况照片缩略图必须真实渲染 LIVE 角标")
    }

    // MARK: - 4. PHLivePhoto 导出保存系统相册桥接与切片提取（#2264 / #2265）

    func test_live_media_library_saves_paired_live_photo_and_deduplicates_via_saved_store() async throws {
        final class SaveRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var savedPairs: [(URL, URL)] = []
            var existingIDs: Set<String> = []
            func record(still: URL, mov: URL) -> String {
                lock.withLock {
                    savedPairs.append((still, mov))
                    let localId = "asset-live-1"
                    existingIDs.insert(localId)
                    return localId
                }
            }
            func exists(_ id: String) -> Bool {
                lock.withLock { existingIDs.contains(id) }
            }
            var pairs: [(URL, URL)] { lock.withLock { savedPairs } }
        }

        let savedStore = SavedToGalleryStore(directory: tmpDir)
        let stillURL = tmpDir.appendingPathComponent("IMG_1001.HEIC")
        let movURL = tmpDir.appendingPathComponent("IMG_1001.MOV")
        try Data("heic-bytes".utf8).write(to: stillURL)
        try Data("mov-bytes".utf8).write(to: movURL)

        let recorder = SaveRecorder()
        let media = LiveMediaLibrary(
            scopeStore: { BackupScopeStore(directory: self.tmpDir, daemonNodeId: nil, logger: NoopLogger()) },
            savedStore: { savedStore },
            livePhotoSaver: { still, mov in
                recorder.record(still: still, mov: mov)
            },
            assetExists: { recorder.exists($0) }
        )

        let hash = String(repeating: "ab", count: 32)
        let first = try await media.saveLivePhotoToGallery(stillImageURL: stillURL, pairedVideoURL: movURL, hash: hash)
        XCTAssertEqual(first, .saved)
        XCTAssertEqual(recorder.pairs.count, 1)
        XCTAssertEqual(recorder.pairs[0].0, stillURL)
        XCTAssertEqual(recorder.pairs[0].1, movURL)

        // 同一内容 hash 且系统相册中仍存在 → 去重返回 .alreadyExists，不重复写入。
        let second = try await media.saveLivePhotoToGallery(stillImageURL: stillURL, pairedVideoURL: movURL, hash: hash)
        XCTAssertEqual(second, .alreadyExists)
        XCTAssertEqual(recorder.pairs.count, 1)
    }

    func test_extract_motion_clip_slice_writes_exact_bytes_and_cleans_up() throws {
        let embedded = tmpDir.appendingPathComponent("MVIMG_001.jpg")
        let prefix = Data("JPEG_STILL_PAYLOAD".utf8)
        let clipPayload = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("CLIP".utf8))
        try (prefix + clipPayload).write(to: embedded)

        let outDir = tmpDir.appendingPathComponent("out-slice", isDirectory: true)
        let extracted = try XCTUnwrap(
            LiveTimeline.extractMotionClipSlice(
                from: embedded,
                offset: Int64(prefix.count),
                length: Int64(clipPayload.count),
                into: outDir
            )
        )
        XCTAssertEqual(try Data(contentsOf: extracted), clipPayload)
        XCTAssertEqual(extracted.pathExtension, "mov")
        LiveTimeline.discardShared(extracted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: extracted.path))
    }

    func test_embedded_motion_photo_save_preserves_still_file_and_cleans_temp_files() async throws {
        struct EchoHashTicketTransport: CtrlTransport {
            func call(method: String, paramsJSON: Data, timeoutMs: UInt64?) async throws -> Data {
                let req = try JSONDecoder().decode(BlobTicketRequest.self, from: paramsJSON)
                let result = try JSONValue.parse(Data(#"{"ticket":"\#(req.hash)"}"#.utf8))
                return try ProtoJSON.encode(Resp(id: "1", ok: true, result: result))
            }
        }

        final class StrictLivePhotoSaver: @unchecked Sendable {
            private let lock = NSLock()
            var savedPayloads: [(still: Data, mov: Data)] = []
            var existingIDs: Set<String> = []

            func save(still: URL, mov: URL) throws -> String {
                guard FileManager.default.fileExists(atPath: still.path) else {
                    throw NSError(
                        domain: "LivePhotoAndVideoTests",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "still file was deleted before save: \(still.path)"]
                    )
                }
                guard FileManager.default.fileExists(atPath: mov.path) else {
                    throw NSError(
                        domain: "LivePhotoAndVideoTests",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "paired video file missing before save: \(mov.path)"]
                    )
                }
                let stillData = try Data(contentsOf: still)
                let movData = try Data(contentsOf: mov)
                return lock.withLock {
                    savedPayloads.append((stillData, movData))
                    let id = "asset-motion-\(savedPayloads.count)"
                    existingIDs.insert(id)
                    return id
                }
            }

            func exists(_ id: String) -> Bool {
                lock.withLock { existingIDs.contains(id) }
            }

            var payloads: [(still: Data, mov: Data)] { lock.withLock { savedPayloads } }
        }

        let stillPrefix = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data("EMBEDDED_JPEG_STILL_PAYLOAD".utf8)
        let clipPayload = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("MOTION_CLIP".utf8))
        let containerBytes = stillPrefix + clipPayload

        let tl = LiveTimeline(
            client: { ProtoClient(transport: EchoHashTicketTransport()) },
            myNodeId: { nil },
            fetchBlob: { ticket, dest, _ in
                try containerBytes.write(to: dest)
                return ticket
            },
            logger: OSLogger()
        )
        let savedStore = SavedToGalleryStore(directory: tmpDir)
        let saver = StrictLivePhotoSaver()
        let media = LiveMediaLibrary(
            scopeStore: { BackupScopeStore(directory: self.tmpDir, daemonNodeId: nil, logger: NoopLogger()) },
            savedStore: { savedStore },
            livePhotoSaver: { still, mov in
                try saver.save(still: still, mov: mov)
            },
            assetExists: { saver.exists($0) }
        )

        func makeEmbeddedMotionItem(hash: String) -> TimelineItem {
            TimelineItem(
                id: hash,
                takenAt: Date(),
                isVideo: false,
                width: 4032,
                height: 3024,
                bytes: Int64(containerBytes.count),
                isMine: false,
                motionClip: LivePhotoMotionClipRef(
                    blobHash: hash,
                    offset: Int64(stillPrefix.count),
                    length: Int64(clipPayload.count),
                    kind: "motion_photo"
                )
            )
        }

        // 1. 单张保存路径（与 MediaViewer.save() 一致）：先取 original(item)，再取 motionClipFile(item)，最后保存。
        let singleItem = makeEmbeddedMotionItem(hash: String(repeating: "a1", count: 32))
        do {
            let stillURL = try await tl.original(singleItem, progress: { _ in })
            defer { LiveTimeline.discardShared(stillURL) }
            let maybeClipURL = try await tl.motionClipFile(singleItem)
            let clipURL = try XCTUnwrap(maybeClipURL)
            defer { LiveTimeline.discardShared(clipURL) }

            XCTAssertTrue(
                FileManager.default.fileExists(atPath: stillURL.path),
                "offset > 0 且 blob_hash == item.id 时，motionClipFile 绝不能误删调用方持有的静图临时文件"
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: clipURL.path))
            let outcome = try await media.saveLivePhotoToGallery(
                stillImageURL: stillURL,
                pairedVideoURL: clipURL,
                hash: singleItem.id
            )
            XCTAssertEqual(outcome, .saved)
        }

        // 2. 批量保存路径（BatchMediaActions.saveBatch）：必须成功保存且 failed == 0。
        let batchItem = makeEmbeddedMotionItem(hash: String(repeating: "b2", count: 32))
        let summary = await BatchMediaActions.saveBatch(items: [batchItem], timeline: tl, media: media)
        XCTAssertEqual(summary.saved, 1, "批量保存 offset > 0 动态照片必须成功")
        XCTAssertEqual(summary.failed, 0, "批量保存 offset > 0 动态照片不得因静图被误删而计 failed")
        XCTAssertEqual(summary.alreadyExisted, 0)

        XCTAssertEqual(saver.payloads.count, 2)
        for payload in saver.payloads {
            XCTAssertEqual(payload.still, containerBytes)
            XCTAssertEqual(payload.mov, clipPayload)
        }

        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: LiveTimeline.shareDir.path)) ?? []
        XCTAssertEqual(leftovers, [], "保存结束后 shareDir 必须全部清零，不残留宿主容器或切片临时文件")
    }

    // MARK: - 5. 停备状态下 Live Photo 回填绝不偷偷拉起（#2264 / #2265）

    func test_live_photo_backfill_does_not_start_when_user_paused_or_disabled_auto_rule() async throws {
        let store = try SQLiteOrderStore(directory: tmpDir, logger: NoopLogger())
        defer { store.close() }
        let row = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: "asset-live-1", primaryHash: "ph-1", pairingId: "pair-1")
        )

        final class SpySource: OriginalResourceSource, @unchecked Sendable {
            private let lock = NSLock()
            var resolveCalls = 0
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                lock.withLock { resolveCalls += 1 }
                return .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "IMG_0001.MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data("ftypqt  mov".utf8))
            }
        }

        final class SpyUploader: CompanionClipUploading, @unchecked Sendable {
            private let lock = NSLock()
            var uploadCalls = 0
            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                lock.withLock { uploadCalls += 1 }
                return .uploaded
            }
        }

        struct FixedHasher: ContentHasher {
            func blake3Hex(of data: Data) throws -> String { String(repeating: "11", count: 32) }
            func blake3Hex(ofFileAt url: URL) throws -> String { String(repeating: "22", count: 32) }
        }

        let source = SpySource()
        let uploader = SpyUploader()
        let tempRoot = tmpDir.appendingPathComponent("backfill-tmp", isDirectory: true)
        let fetcher = OriginalFetcher(source: source, tempRoot: tempRoot)

        // 场景 A：用户在设置/首页手动暂停备份（pausedByUser = true）
        let pausedCoordinator = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: fetcher,
            hasher: FixedHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true,
                    pausedByUser: true,
                    autoRuleEnabled: true,
                    backgroundBackupEnabled: true,
                    isForeground: fg,
                    wifiOnly: true,
                    onUnmetered: true,
                    batteryLow: false,
                    hasPhotoAccess: true
                )
            },
            logger: NoopLogger()
        )
        let pausedRes = await pausedCoordinator.runIfAllowed(isForeground: true)
        XCTAssertEqual(pausedRes, .skipped(.pausedByUser))
        XCTAssertEqual(source.resolveCalls, 0, "暂停状态不得触碰 PhotoKit 提取配对视频")
        XCTAssertEqual(uploader.uploadCalls, 0, "暂停状态不得发起上传")
        XCTAssertEqual(try store.companionOrder(row.id)?.state, .pending)

        // 场景 B：用户在设置关闭自动备份开关（autoRuleEnabled = false）
        let disabledCoordinator = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: fetcher,
            hasher: FixedHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true,
                    pausedByUser: false,
                    autoRuleEnabled: false,
                    backgroundBackupEnabled: true,
                    isForeground: fg,
                    wifiOnly: true,
                    onUnmetered: true,
                    batteryLow: false,
                    hasPhotoAccess: true
                )
            },
            logger: NoopLogger()
        )
        let disabledRes = await disabledCoordinator.runIfAllowed(isForeground: true)
        XCTAssertEqual(disabledRes, .skipped(.autoRuleDisabled))
        XCTAssertEqual(source.resolveCalls, 0)
        XCTAssertEqual(uploader.uploadCalls, 0)

        // 场景 C（对照组）：未暂停且开启自动备份时正常完成回填并清理临时 MOV（1x 占盘）。
        let activeCoordinator = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: fetcher,
            hasher: FixedHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true,
                    pausedByUser: false,
                    autoRuleEnabled: true,
                    backgroundBackupEnabled: true,
                    isForeground: fg,
                    wifiOnly: true,
                    onUnmetered: true,
                    batteryLow: false,
                    hasPhotoAccess: true
                )
            },
            logger: NoopLogger()
        )
        let activeRes = await activeCoordinator.runIfAllowed(isForeground: true)
        XCTAssertEqual(activeRes, .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0))
        XCTAssertEqual(source.resolveCalls, 1)
        XCTAssertEqual(uploader.uploadCalls, 1)
        let updated = try XCTUnwrap(store.companionOrder(row.id))
        XCTAssertEqual(updated.state, .confirmed)
        XCTAssertEqual(updated.companionHash, String(repeating: "22", count: 32))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        XCTAssertEqual(leftovers, [], "回填完成后必须立即删掉临时配对 MOV")
    }

    // MARK: - 6. #847 生产 Range FFI 接线、桶 3 登记/保护与切后台/切网自动续播

    func test_bucket_cached_video_range_reader_registers_bucket3_protects_and_reuses_segments() async throws {
        let hash = String(repeating: "a7", count: 32)
        // 构造带 QuickTime ftyp 头的 40 KiB 测试视频，分片粒度 16 KiB（3 片：16K + 16K + 8K）。
        var payload = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8))
        payload.append(Data((0..<(40 * 1024 - payload.count)).map { UInt8($0 & 0xFF) }))

        let cacheDir = tmpDir.appendingPathComponent("three-bucket-847", isDirectory: true)
        let quota = ThreeBucketQuota(totalBytes: 256 * 1024, thumb256Bytes: 64 * 1024, large1440Bytes: 64 * 1024, videoSegmentsBytes: 64 * 1024)
        let cache = ThreeBucketCache(
            cachesRoot: cacheDir,
            quota: quota,
            availableBytes: { 10 * 1024 * 1024 * 1024 }
        )
        // 先在桶 3 写入一份无关旧分片，验证低空间淘汰只删未保护分片而保留活跃视频分片。
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: "stale_000000.seg", data: Data(repeating: 0xEE, count: 16 * 1024)))

        let opener = SpyRemoteVideoRangeStreamOpener(payload: payload)
        let provider = LiveVideoRangeLoopbackProvider(opener: opener, cache: cache, segmentSize: 16 * 1024)

        let handle1 = try await opener.openStream(hash: hash, declaredSize: Int64(payload.count))
        let reader1 = BucketCachedVideoRangeReader(
            videoHash: hash,
            handle: handle1,
            cache: cache,
            contentTypeUTI: BucketCachedVideoRangeReader.sniffContentTypeUTI(header: payload.prefix(16)),
            segmentSize: 16 * 1024
        )
        XCTAssertEqual(reader1.contentTypeUTI, "com.apple.quicktime-movie")
        XCTAssertTrue(cache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 0)), "播放期间必须调用 protect(prefix:) 保护当前视频分片")

        // 首次读分片 0：触发远端读 1 次，并经 registerExternalWrite 登记进桶 3。
        let slice0 = try await reader1.readRange(offset: 0, length: 64)
        XCTAssertEqual(slice0, payload.subdata(in: 0..<64))
        XCTAssertEqual(opener.totalReadCount, 1)
        let seg0Key = VideoSegmentCacheKey.key(for: hash, segmentIndex: 0)
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: seg0Key), "远端拉回的分片必须扁平写入桶 3 并登记")
        XCTAssertEqual(cache.usedBytes(for: .large1440), 0, "长视频分片不得占用桶 2")

        // 同分片二次读：命中桶 3，0 字节远端读取。
        let slice0Again = try await reader1.readRange(offset: 128, length: 256)
        XCTAssertEqual(slice0Again, payload.subdata(in: 128..<384))
        XCTAssertEqual(opener.totalReadCount, 1, "同分片二次读取必须命中桶 3 缓存")

        // 低空间淘汰只能清理未保护的 stale_000000.seg，绝不能删受保护的活跃视频分片。
        let reclaimed = cache.evictForLowSpace(targetReclaimBytes: 32 * 1024)
        XCTAssertEqual(reclaimed, 16 * 1024)
        XCTAssertFalse(cache.contains(bucket: .videoSegments, key: "stale_000000.seg"))
        XCTAssertTrue(cache.contains(bucket: .videoSegments, key: seg0Key))

        // 关闭会话：解除活跃保护并关闭底层流句柄。
        reader1.close()
        XCTAssertFalse(cache.isProtected(key: seg0Key), "退出播放后必须 unprotect")
        XCTAssertEqual(opener.shutdownCount, 1)

        // 重建新会话（模拟切后台/切网回前台）：直接复用桶 3 已落分片 0，0 次远端分片拉取！
        let openedSession2 = try await provider.openSession(target: .video(hash: hash, totalBytes: Int64(payload.count)))
        let session2 = try XCTUnwrap(openedSession2)
        let readsBeforeReuse = opener.totalReadCount
        let handle2 = try await opener.openStream(hash: hash, declaredSize: Int64(payload.count))
        let reader2 = BucketCachedVideoRangeReader(videoHash: hash, handle: handle2, cache: cache, segmentSize: 16 * 1024)
        let reusedSlice = try await reader2.readRange(offset: 256, length: 512)
        XCTAssertEqual(reusedSlice, payload.subdata(in: 256..<768))
        XCTAssertEqual(opener.totalReadCount, readsBeforeReuse, "重建流后读取已缓存分片不得发起任何远端请求")
        reader2.close()
        session2.close()
        XCTAssertFalse(cache.isProtected(key: seg0Key))
    }

    func test_video_playback_recovers_stream_and_seeks_after_background_and_network_switch() async throws {
        let hash = String(repeating: "c8", count: 32)
        let payload = Data([0x00, 0x00, 0x00, 0x18] + Array("ftypmp42".utf8)) + Data(repeating: 0x3C, count: 32 * 1024 - 12)
        let cacheDir = tmpDir.appendingPathComponent("three-bucket-recover", isDirectory: true)
        let cache = ThreeBucketCache(cachesRoot: cacheDir, availableBytes: { 10 * 1024 * 1024 * 1024 })
        // 预落分片 0 进桶 3，验证重连全程保持 protect 不被淘汰且复用分片 0。
        let seg0Key = VideoSegmentCacheKey.key(for: hash, segmentIndex: 0)
        XCTAssertTrue(cache.write(bucket: .videoSegments, key: seg0Key, data: payload.subdata(in: 0..<(16 * 1024))))

        let opener = SpyRemoteVideoRangeStreamOpener(payload: payload)
        let provider = LiveVideoRangeLoopbackProvider(opener: opener, cache: cache, segmentSize: 16 * 1024)
        let item = TimelineItem(
            id: hash,
            takenAt: Date(),
            isVideo: true,
            width: 1920,
            height: 1080,
            bytes: Int64(payload.count),
            isMine: false
        )

        let model = VideoPlaybackModel(item: item, timeline: DummyTimelineSource(), rangeLoopback: provider)
        let playerController = InlineVideoPlayerController()

        // 1. 首次起播（确定性 await，禁止 sleep）
        await model.playAndWait()
        guard case .ready(let url1) = model.phase else {
            return XCTFail("expected ready phase, got \(model.phase)")
        }
        XCTAssertEqual(opener.openCount, 1)
        XCTAssertEqual(model.streamGeneration, 1)
        XCTAssertTrue(cache.isProtected(key: seg0Key))

        playerController.prepare(
            url: url1,
            asset: model.streamAsset,
            itemId: item.id,
            active: true,
            streamGeneration: model.streamGeneration,
            resumeAtSeconds: model.resumeAtSeconds
        )
        XCTAssertTrue(playerController.isMuted, "首次起播默认静音")
        playerController.toggleMute()
        XCTAssertFalse(playerController.isMuted)

        // 2. 切后台（记录 42.5 秒）→ 回前台自动重建流并 seek 回 42.5 秒
        model.handleDidEnterBackground(currentSeconds: 42.5)
        XCTAssertEqual(opener.cancelCount, 1, "切后台应中止在飞分片请求")

        let bgRecovered = await model.handleDidBecomeActive()
        XCTAssertTrue(bgRecovered)
        guard case .ready(let url2) = model.phase else {
            return XCTFail("expected ready after foreground recovery, got \(model.phase)")
        }
        XCTAssertEqual(opener.openCount, 2, "回前台必须重建 Range 流会话")
        XCTAssertEqual(opener.shutdownCount, 1, "旧流会话必须在切换后关闭")
        XCTAssertEqual(model.streamGeneration, 2)
        XCTAssertEqual(model.resumeAtSeconds, 42.5)
        XCTAssertTrue(cache.isProtected(key: seg0Key), "新流会话必须继续保护桶 3 分片")
        XCTAssertEqual(opener.totalReadCount, 0, "分片 0 已在桶 3 中，建流嗅探与恢复不得发起远端读取")

        playerController.prepare(
            url: url2,
            asset: model.streamAsset,
            itemId: item.id,
            active: true,
            streamGeneration: model.streamGeneration,
            resumeAtSeconds: model.resumeAtSeconds
        )
        XCTAssertEqual(playerController.lastSeekedSeconds, 42.5, "回前台恢复流必须 seek 回切后台前秒数")
        XCTAssertFalse(playerController.isMuted, "同条视频断流续播保持用户已选的开声状态")

        // 3. 前台切网（88.25 秒）→ 立即重建流并 seek 回 88.25 秒
        let netRecovered = await model.handleNetworkChanged(currentSeconds: 88.25, isForeground: true)
        XCTAssertTrue(netRecovered)
        XCTAssertEqual(opener.openCount, 3)
        XCTAssertEqual(model.streamGeneration, 3)
        XCTAssertEqual(model.resumeAtSeconds, 88.25)
        if case .ready(let url3) = model.phase {
            playerController.prepare(
                url: url3,
                asset: model.streamAsset,
                itemId: item.id,
                active: true,
                streamGeneration: model.streamGeneration,
                resumeAtSeconds: model.resumeAtSeconds
            )
        }
        XCTAssertEqual(playerController.lastSeekedSeconds, 88.25)

        // 4. 后台切网不得抢先建流；待真正回前台才恢复并 seek 回 95.0 秒
        let bgNet = await model.handleNetworkChanged(currentSeconds: 95.0, isForeground: false)
        XCTAssertFalse(bgNet, "后台态收到切网只记恢复位点，不得在后台开流")
        XCTAssertEqual(opener.openCount, 3)

        let fgAfterBgNet = await model.handleDidBecomeActive()
        XCTAssertTrue(fgAfterBgNet)
        XCTAssertEqual(opener.openCount, 4)
        XCTAssertEqual(model.resumeAtSeconds, 95.0)

        // 5. 切到另一条视频仍必须按 #156 强制复位为静音
        playerController.prepare(url: tmpDir.appendingPathComponent("other.mp4"), asset: nil, itemId: "other-video", active: true)
        XCTAssertTrue(playerController.isMuted)

        model.stop()
        XCTAssertFalse(cache.isProtected(key: seg0Key))
    }

    // MARK: - 7. #2265（决策 D1）offset > 0 远端动态照片走 Range 直拉入桶 2 与重复回放命中

    func test_embedded_motion_photo_fetches_only_range_into_bucket2_hits_cache_and_preserves_save() async throws {
        struct EchoTicketTransport: CtrlTransport {
            func call(method: String, paramsJSON: Data, timeoutMs: UInt64?) async throws -> Data {
                let req = try JSONDecoder().decode(BlobTicketRequest.self, from: paramsJSON)
                let result = try JSONValue.parse(Data(#"{"ticket":"\#(req.hash)"}"#.utf8))
                return try ProtoJSON.encode(Resp(id: "1", ok: true, result: result))
            }
        }

        let hash = String(repeating: "d9", count: 32)
        let stillPrefix = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0x41, count: 64 * 1024 - 4)
        let clipPayload = Data([0x00, 0x00, 0x00, 0x18] + Array("ftypmp42".utf8)) + Data(repeating: 0x5B, count: 4096 - 12)
        let fullHostBytes = stillPrefix + clipPayload

        let cacheDir = tmpDir.appendingPathComponent("three-bucket-2265", isDirectory: true)
        let cache = ThreeBucketCache(cachesRoot: cacheDir, availableBytes: { 10 * 1024 * 1024 * 1024 })
        let opener = SpyRemoteVideoRangeStreamOpener(payload: fullHostBytes)
        let rangeProvider = LiveVideoRangeLoopbackProvider(opener: opener, cache: cache)

        let fullDownloadCount = LockedCounter()
        let tl = LiveTimeline(
            client: { ProtoClient(transport: EchoTicketTransport()) },
            myNodeId: { nil },
            fetchBlob: { ticket, dest, _ in
                fullDownloadCount.increment()
                try fullHostBytes.write(to: dest)
                return ticket
            },
            logger: OSLogger(),
            diskCache: cache,
            fetchRange: { h, declared, offset, length in
                try await rangeProvider.fetchRangeBytes(hash: h, declaredSize: declared, offset: offset, length: length)
            }
        )

        let item = TimelineItem(
            id: hash,
            takenAt: Date(),
            isVideo: false,
            width: 4032,
            height: 3024,
            bytes: Int64(fullHostBytes.count),
            isMine: false,
            motionClip: LivePhotoMotionClipRef(
                blobHash: hash,
                offset: Int64(stillPrefix.count),
                length: Int64(clipPayload.count),
                kind: "motion_photo"
            )
        )

        // 1. 首次观看 offset > 0 动态照片：只走 Range 拉 [offset, offset + length)，绝不下载整份 original，落桶 2、不占桶 3。
        let playback = LivePhotoPlaybackModel(
            item: item,
            timeline: tl,
            rangeLoopback: rangeProvider,
            livePhotoViewing: FakeLivePhotoViewing(synthesized: nil)
        )
        await playback.playAndWait(stillImage: UIImage(), muted: true)
        guard case .playingClip(let clipURL1) = playback.phase else {
            return XCTFail("expected playingClip for offset > 0 motion photo, got \(playback.phase)")
        }
        XCTAssertEqual(fullDownloadCount.value, 0, "观看 offset > 0 动态照片绝不能触发整份 original 下载")
        XCTAssertEqual(opener.openCount, 1)
        XCTAssertEqual(opener.recordedReads.count, 1, "必须仅拉取一次 MotionClip 字节范围")
        XCTAssertEqual(opener.recordedReads.first?.0, UInt64(stillPrefix.count))
        XCTAssertEqual(opener.recordedReads.first?.1, UInt64(clipPayload.count))
        XCTAssertEqual(try Data(contentsOf: clipURL1), clipPayload)
        XCTAssertFalse(ThreeBucketCache.isManagedCacheFile(clipURL1), "交付给调用方的动图片段必须是 shareDir 独立隔离副本，避免受桶 2 淘汰影响")
        XCTAssertEqual(cache.usedBytes(for: .large1440), Int64(clipPayload.count), "桶 2 必须计量动图片段")
        XCTAssertEqual(cache.usedBytes(for: .videoSegments), 0, "动图片段绝不能抢占桶 3")

        let motionKey = VideoSegmentCacheKey.motionClipKey(
            hash: hash,
            offset: Int64(stillPrefix.count),
            length: Int64(clipPayload.count),
            ext: "mp4"
        )
        XCTAssertNotNil(cache.existingFileURL(bucket: .large1440, key: motionKey), "首次播放必须把片段写入预期桶 2 缓存键")

        // 2. 先不清空缓存，直接验证退出后重播 0 网络命中首次播放写入的桶 2 缓存键。
        playback.onPlaybackEnded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: clipURL1.path), "退出观看后 shareDir 隔离副本必须清理，不泄漏")
        XCTAssertNotNil(cache.existingFileURL(bucket: .large1440, key: motionKey), "退出观看后桶 2 缓存必须保留供重复回放")

        await playback.playAndWait(stillImage: UIImage(), muted: true)
        guard case .playingClip(let clipURL2) = playback.phase else {
            return XCTFail("expected cached playingClip on replay, got \(playback.phase)")
        }
        XCTAssertNotEqual(clipURL2, clipURL1, "每次交付均为独立隔离副本")
        XCTAssertEqual(try Data(contentsOf: clipURL2), clipPayload)
        XCTAssertEqual(opener.openCount, 1, "重复回放必须命中首播写入的桶 2 缓存，0 次远端 Range 打开")
        XCTAssertEqual(fullDownloadCount.value, 0)

        // 2.5 反证：播放进行中即便桶 2 发生低空间/LRU 淘汰或清空，调用方持有的独立隔离副本仍完整可读。
        cache.clearAll()
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipURL2.path), "桶 2 被淘汰后在播隔离副本仍必须存活")
        XCTAssertEqual(try Data(contentsOf: clipURL2), clipPayload)
        playback.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: clipURL2.path))
        // 恢复桶 2 以便下方保存测试继续验证命中桶 2 缓存（也可走 Range 拉回验证）。
        XCTAssertTrue(cache.write(bucket: .large1440, key: motionKey, data: clipPayload))

        // 3. 保存相册（单张 + 批量）：完整拿静图 + 命中桶 2 的动图，不误删静图、shareDir 清零。
        final class StrictSaver: @unchecked Sendable {
            private let lock = NSLock()
            var saved: [(still: Data, mov: Data)] = []
            var ids = Set<String>()
            func save(still: URL, mov: URL) throws -> String {
                let s = try Data(contentsOf: still)
                let m = try Data(contentsOf: mov)
                return lock.withLock {
                    saved.append((s, m))
                    let id = "saved-\(saved.count)"
                    ids.insert(id)
                    return id
                }
            }
            func exists(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
            var snapshot: [(still: Data, mov: Data)] { lock.withLock { saved } }
        }

        let saver = StrictSaver()
        let savedStore = SavedToGalleryStore(directory: tmpDir.appendingPathComponent("saved-2265", isDirectory: true))
        let media = LiveMediaLibrary(
            scopeStore: { BackupScopeStore(directory: self.tmpDir, daemonNodeId: nil, logger: NoopLogger()) },
            savedStore: { savedStore },
            livePhotoSaver: { still, mov in try saver.save(still: still, mov: mov) },
            assetExists: { saver.exists($0) }
        )

        let summary = await BatchMediaActions.saveBatch(items: [item], timeline: tl, media: media)
        XCTAssertEqual(summary.saved, 1)
        XCTAssertEqual(summary.failed, 0)
        XCTAssertEqual(saver.snapshot.count, 1)
        XCTAssertEqual(saver.snapshot[0].still, fullHostBytes)
        XCTAssertEqual(saver.snapshot[0].mov, clipPayload)
        XCTAssertEqual(opener.openCount, 1, "保存时动图片段同样复用桶 2 缓存")
        XCTAssertEqual(fullDownloadCount.value, 1, "只有真正保存到相册时才下载一次完整原图")
        let shareLeftovers = (try? FileManager.default.contentsOfDirectory(atPath: LiveTimeline.shareDir.path)) ?? []
        XCTAssertEqual(shareLeftovers, [], "保存结束后 shareDir 必须完全清零")
    }

    // MARK: - 8. #2264 iOS Live Photo 配对 MOV 上传 FFI 生产接线、能力门禁与停备反证

    func test_flow_companion_clip_uploader_wires_real_ffi_provider_pair_fields_dedup_and_capability_gate() async throws {
        let providerRoot = tmpDir.appendingPathComponent("ffi-provider-2264", isDirectory: true)
        try FileManager.default.createDirectory(at: providerRoot, withIntermediateDirectories: true)
        let nativeProvider = try NativeProvider(root: providerRoot, loopback: true)
        defer { nativeProvider.ffi.shutdown() }

        let movBytes = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("REAL_LIVE_MOV_2264".utf8))
        let movURL = tmpDir.appendingPathComponent("IMG_2264.MOV")
        try movBytes.write(to: movURL)
        let realMovHash = try FfiHasher().blake3Hex(ofFileAt: movURL)
        let primaryHash = String(repeating: "f4", count: 32)
        let order = CompanionOrder(
            id: 7,
            mediaId: "asset-live-2264",
            primaryHash: primaryHash,
            companionHash: nil,
            state: .uploading,
            attempts: 0,
            pairingId: "pair-2264",
            createdAtMs: 1_000,
            updatedAtMs: 1_000
        )

        // A. 老桌面未声明 livephoto.v1：必须延后（.networkUnavailable），零 offer 外发。
        let legacyDesktop = FakeCompanionFlowDesktop(capabilities: ["thumbnail.v1"], offerCompletesImmediately: true)
        let legacyUploader = FlowCompanionClipUploader(
            importer: FfiCompanionBlobImporter(provider: nativeProvider),
            blobProvider: FfiBlobProvider(provider: nativeProvider),
            desktop: legacyDesktop,
            currentPairingId: { "pair-2264" },
            pollIntervalMs: 1,
            sleepMs: { _ in }
        )
        let legacyOutcome = await legacyUploader.uploadCompanionClip(
            order: order,
            fileURL: movURL,
            companionHash: realMovHash,
            metadata: CompanionUploadMetadata(fileName: "IMG_2264.MOV", mimeType: "video/quicktime", sizeBytes: Int64(movBytes.count), captureAtMs: 1_700_000_000_000, sourceAlbum: "Camera")
        )
        XCTAssertEqual(legacyOutcome, .networkUnavailable)
        XCTAssertEqual(legacyDesktop.offeredRequests.count, 0, "桌面未声明 livephoto.v1 时绝不发起 flow.offer")

        // B. 现代桌面声明 livephoto.v1 + 去重快路（offer 即回 completed 回执）：
        let dedupDesktop = FakeCompanionFlowDesktop(capabilities: [Capabilities.livephoto, Capabilities.videoRange], offerCompletesImmediately: true)
        let dedupUploader = FlowCompanionClipUploader(
            importer: FfiCompanionBlobImporter(provider: nativeProvider),
            blobProvider: FfiBlobProvider(provider: nativeProvider),
            desktop: dedupDesktop,
            currentPairingId: { "pair-2264" },
            pollIntervalMs: 1,
            sleepMs: { _ in }
        )
        let dedupOutcome = await dedupUploader.uploadCompanionClip(
            order: order,
            fileURL: movURL,
            companionHash: realMovHash,
            metadata: CompanionUploadMetadata(fileName: "IMG_2264.MOV", mimeType: "video/quicktime", sizeBytes: Int64(movBytes.count), captureAtMs: 1_700_000_000_000, sourceAlbum: "Camera")
        )
        XCTAssertEqual(dedupOutcome, .uploaded)
        XCTAssertEqual(dedupDesktop.offeredRequests.count, 1)
        let req = try XCTUnwrap(dedupDesktop.offeredRequests.first)
        XCTAssertEqual(req.queueSequence, UInt64(FlowCompanionClipUploader.queueSequence(for: 7)))
        XCTAssertEqual(req.leaseToken, "companion-7")
        XCTAssertEqual(req.contentHash, realMovHash)
        XCTAssertEqual(req.fileName, "IMG_2264.MOV")
        XCTAssertEqual(req.mediaType, "video/quicktime")
        XCTAssertEqual(req.sizeBytes, Int64(movBytes.count))
        XCTAssertEqual(req.sourceAlbum, "Camera")
        XCTAssertEqual(req.pairRole, "companion")
        XCTAssertEqual(req.pairKind, "live_photo")
        XCTAssertEqual(req.pairPrimaryHash, primaryHash)
        XCTAssertFalse(req.provider.isEmpty, "必须由原生 Rust Provider FFI 生成真实 ticket")

        // C. 异步拉取路径（offer 回 active → status 回 completed 回执）同样端到端通过。
        let asyncDesktop = FakeCompanionFlowDesktop(capabilities: [Capabilities.livephoto], offerCompletesImmediately: false)
        let asyncUploader = FlowCompanionClipUploader(
            importer: FfiCompanionBlobImporter(provider: nativeProvider),
            blobProvider: FfiBlobProvider(provider: nativeProvider),
            desktop: asyncDesktop,
            currentPairingId: { "pair-2264" },
            pollIntervalMs: 1,
            sleepMs: { _ in }
        )
        let asyncOutcome = await asyncUploader.uploadCompanionClip(
            order: order,
            fileURL: movURL,
            companionHash: realMovHash,
            metadata: CompanionUploadMetadata(fileName: "IMG_2264.MOV", mimeType: "video/quicktime", sizeBytes: Int64(movBytes.count))
        )
        XCTAssertEqual(asyncOutcome, .uploaded)
        XCTAssertEqual(asyncDesktop.statusCalls, 1)
    }

    func test_live_photo_backfill_seeds_only_confirmed_primary_skips_edited_and_respects_stop_gate() async throws {
        let store = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("seed-db", isDirectory: true), logger: NoopLogger())
        defer { store.close() }
        let primaryLiveHash = String(repeating: "1a", count: 32)
        let primaryEditedHash = String(repeating: "2b", count: 32)
        let primaryStillHash = String(repeating: "3c", count: 32)
        let pendingLiveHash = String(repeating: "4d", count: 32)

        _ = try store.insert(NewOrder(mediaId: "live-confirmed", sourceVersion: "v1", bucketId: "cam", contentHash: primaryLiveHash, state: .confirmed, pairingId: "pair-1"))
        _ = try store.insert(NewOrder(mediaId: "live-edited", sourceVersion: "v1", bucketId: "cam", contentHash: primaryEditedHash, state: .confirmed, pairingId: "pair-1"))
        _ = try store.insert(NewOrder(mediaId: "still-confirmed", sourceVersion: "v1", bucketId: "cam", contentHash: primaryStillHash, state: .confirmed, pairingId: "pair-1"))
        _ = try store.insert(NewOrder(mediaId: "live-still-pending", sourceVersion: "v1", bucketId: "cam", contentHash: pendingLiveHash, state: .pending, pairingId: "pair-1"))

        final class SpyChecker: LivePhotoAssetChecking, @unchecked Sendable {
            private let lock = NSLock()
            var checkCalls = 0
            let liveIds: Set<String>
            init(liveIds: Set<String>) { self.liveIds = liveIds }
            func livePhotoMediaIds(among mediaIds: [String]) -> Set<String> {
                lock.withLock { checkCalls += 1 }
                return liveIds.intersection(mediaIds)
            }
            func captureAtMs(for mediaId: String) -> Int64 { 1_700_000_000_000 }
        }

        final class MultiAssetSource: OriginalResourceSource, @unchecked Sendable {
            private let lock = NSLock()
            var resolveCalls = 0
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                lock.withLock { resolveCalls += 1 }
                if assetId == "live-edited" {
                    return .noPairedVideo
                }
                return .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "IMG_LIVE.MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("MOV_DATA".utf8)))
            }
        }

        let providerRoot = tmpDir.appendingPathComponent("seed-provider", isDirectory: true)
        try FileManager.default.createDirectory(at: providerRoot, withIntermediateDirectories: true)
        let nativeProvider = try NativeProvider(root: providerRoot, loopback: true)
        defer { nativeProvider.ffi.shutdown() }

        let desktop = FakeCompanionFlowDesktop(capabilities: [Capabilities.livephoto], offerCompletesImmediately: true)
        let uploader = FlowCompanionClipUploader(
            importer: FfiCompanionBlobImporter(provider: nativeProvider),
            blobProvider: FfiBlobProvider(provider: nativeProvider),
            desktop: desktop,
            currentPairingId: { "pair-1" },
            pollIntervalMs: 1,
            sleepMs: { _ in }
        )
        let checker = SpyChecker(liveIds: ["live-confirmed", "live-edited", "live-still-pending"])
        let source = MultiAssetSource()
        let tempRoot = tmpDir.appendingPathComponent("seed-tmp", isDirectory: true)
        let fetcher = OriginalFetcher(source: source, tempRoot: tempRoot)

        let pausedFlag = LockedBool(true)
        let coordinator = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: fetcher,
            hasher: FfiHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true,
                    pausedByUser: pausedFlag.value,
                    autoRuleEnabled: true,
                    backgroundBackupEnabled: true,
                    isForeground: fg,
                    wifiOnly: true,
                    onUnmetered: true,
                    batteryLow: false,
                    hasPhotoAccess: true
                )
            },
            livePhotoChecker: checker,
            logger: NoopLogger()
        )

        // 反证：用户停备时 0 PhotoKit 扫描、0 字节网络外发、0 companion_orders 写入。
        let stoppedResult = await coordinator.runIfAllowed(isForeground: true)
        XCTAssertEqual(stoppedResult, .skipped(.pausedByUser))
        XCTAssertEqual(checker.checkCalls, 0)
        XCTAssertEqual(source.resolveCalls, 0)
        XCTAssertEqual(desktop.helloCalls, 0)
        XCTAssertEqual(desktop.offeredRequests.count, 0)

        // 恢复后：仅登记已确认的 Live Photo（未确认主图的 live-still-pending 绝不抢跑），
        // 完整实况确认落盘，已编辑成静图的标 skipped_edited 且不阻塞同批实况，临时 MOV 清零。
        pausedFlag.set(false)
        let activeResult = await coordinator.runIfAllowed(isForeground: true)
        XCTAssertEqual(activeResult, .processed(confirmed: 1, skippedEdited: 1, failed: 0, deferred: 0))
        XCTAssertNil(try store.companionOrder(mediaId: "live-still-pending", primaryHash: pendingLiveHash), "主静图未确认前绝不得提前登记配对 MOV")
        XCTAssertNil(try store.companionOrder(mediaId: "still-confirmed", primaryHash: primaryStillHash), "普通静图不建 companion_orders")
        XCTAssertEqual(try store.companionOrder(mediaId: "live-confirmed", primaryHash: primaryLiveHash)?.state, .confirmed)
        XCTAssertEqual(try store.companionOrder(mediaId: "live-edited", primaryHash: primaryEditedHash)?.state, .skippedEdited)
        XCTAssertEqual(desktop.offeredRequests.count, 1)
        XCTAssertEqual(desktop.offeredRequests[0].pairPrimaryHash, primaryLiveHash)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        XCTAssertEqual(leftovers, [], "上传结束后必须立即删除临时 MOV 文件")
    }

    // MARK: - 9. PR #2279 评审回归单测（16 项修复全覆盖）

    /// PRRT_kwDOTiNAK86_HjCM：传输字节持续增长时重置无进度截止时间（超过旧 120 次上限仍能成功），
    /// 真正无进展达到超时才中止并返回 .networkUnavailable。
    func test_flow_companion_clip_uploader_resets_no_progress_deadline_and_times_out_when_stalled() async throws {
        let movURL = tmpDir.appendingPathComponent("slow-live.mov")
        let movBytes = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("SLOW_LIVE_MOV".utf8))
        try movBytes.write(to: movURL)
        let movHash = try FfiHasher().blake3Hex(ofFileAt: movURL)
        let primaryHash = String(repeating: "a2", count: 32)
        let order = CompanionOrder(
            id: 19,
            mediaId: "asset-slow",
            primaryHash: primaryHash,
            companionHash: nil,
            state: .uploading,
            attempts: 0,
            pairingId: "pair-slow",
            createdAtMs: 1_000,
            updatedAtMs: 1_000
        )

        final class MockImporter: CompanionBlobImporting, @unchecked Sendable {
            let hash: String
            let size: Int64
            init(hash: String, size: Int64) { self.hash = hash; self.size = size }
            func importCompanionFile(at url: URL, ownership: ImportOwnershipToken) async throws -> (handle: ImportHandle, sizeBytes: Int64) {
                (ImportHandle(contentHash: hash, importId: 1, revokeEpoch: ownership.expectedEpoch), size)
            }
            func releaseCompanionBlob(_ handle: ImportHandle) {}
        }

        final class SteppingBlobProvider: BlobProvider, @unchecked Sendable {
            private let lock = NSLock()
            private var statusCall = 0
            private var nextGen: UInt64 = 0
            private let advanceProgress: Bool
            var pauseCount = 0
            var releaseRetentionCount = 0
            init(advanceProgress: Bool) { self.advanceProgress = advanceProgress }
            func beginServeReservation() -> UInt64 { 1 }
            func cancelServeReservation(_ reservationId: UInt64) {}
            func serve(_ lease: ProviderLease, reservationId: UInt64) async throws -> ServedProviderLease {
                let gen = lock.withLock { () -> UInt64 in nextGen += 1; return nextGen }
                return ServedProviderLease(lease: lease, ticket: "ticket-\(lease.contentHash)", leaseGen: gen)
            }
            func transferStatus(for served: ServedProviderLease) -> PPassCore.TransferStatus {
                let n = lock.withLock { () -> Int in
                    statusCall += 1
                    return statusCall
                }
                let sent: Int64 = advanceProgress ? Int64(n / 10) * 1024 : 0
                return .inProgress(connected: true, idleForMs: 0, bytesSent: sent, byteIdleForMs: 0, source: nil)
            }
            func pause(_ served: ServedProviderLease) { lock.withLock { pauseCount += 1 } }
            func releaseRetention(_ served: ServedProviderLease) { lock.withLock { releaseRetentionCount += 1 } }
        }

        final class DelayedCompleteDesktop: FlowDesktop, @unchecked Sendable {
            private let lock = NSLock()
            private var _statusCalls = 0
            let completeOnCall: Int?
            init(completeOnCall: Int?) { self.completeOnCall = completeOnCall }
            var statusCalls: Int { lock.withLock { _statusCalls } }
            func hello() async throws -> Hello {
                Hello(protoVer: ProtoVersion.current, capabilities: [Capabilities.livephoto], deviceName: "Mac", pairingId: "pair-slow")
            }
            func offer(_ request: FlowFetchRequest) async throws -> FlowStatusReply {
                FlowStatusReply(state: "active", receipt: nil, taskRunning: true)
            }
            func status(_ tuple: FlowTupleRef) async throws -> FlowStatusReply {
                let n = lock.withLock { () -> Int in
                    _statusCalls += 1
                    return _statusCalls
                }
                if let target = completeOnCall, n >= target {
                    return FlowStatusReply(
                        state: "completed",
                        receipt: FlowCompletionReceipt(
                            queueSequence: tuple.queueSequence,
                            receiptId: "rcpt-slow",
                            pairingId: tuple.pairingId,
                            leaseToken: tuple.leaseToken,
                            contentHash: ""
                        ),
                        taskRunning: false
                    )
                }
                return FlowStatusReply(state: "active", receipt: nil, taskRunning: true)
            }
            func suspendFetch(_ tuple: FlowTupleRef) async throws {}
            func cancelTuple(_ tuple: FlowTupleRef) async throws {}
            func auditSubmit(_ events: [FlowAuditEvent]) async throws -> FlowAuditAccepted { FlowAuditAccepted(eventIds: []) }
            func presence(_ query: BackupPresenceQuery) async throws -> BackupMissing { BackupMissing(hashes: []) }
        }

        // 正证：每 10 轮有字节进展，超过旧 120 轮硬上限（150 轮）后仍顺利完成。
        let clockA = LockedInt64(0)
        final class HashMatchingDesktop: FlowDesktop, @unchecked Sendable {
            let expectedHash: String
            let completeOnCall: Int
            private let lock = NSLock()
            private var _statusCalls = 0
            init(expectedHash: String, completeOnCall: Int) {
                self.expectedHash = expectedHash
                self.completeOnCall = completeOnCall
            }
            var statusCalls: Int { lock.withLock { _statusCalls } }
            func hello() async throws -> Hello {
                Hello(protoVer: ProtoVersion.current, capabilities: [Capabilities.livephoto], deviceName: "Mac", pairingId: "pair-slow")
            }
            func offer(_ request: FlowFetchRequest) async throws -> FlowStatusReply {
                FlowStatusReply(state: "active", receipt: nil, taskRunning: true)
            }
            func status(_ tuple: FlowTupleRef) async throws -> FlowStatusReply {
                let n = lock.withLock { () -> Int in
                    _statusCalls += 1
                    return _statusCalls
                }
                if n >= completeOnCall {
                    return FlowStatusReply(
                        state: "completed",
                        receipt: FlowCompletionReceipt(
                            queueSequence: tuple.queueSequence,
                            receiptId: "rcpt-slow-150",
                            pairingId: tuple.pairingId,
                            leaseToken: tuple.leaseToken,
                            contentHash: expectedHash
                        ),
                        taskRunning: false
                    )
                }
                return FlowStatusReply(state: "active", receipt: nil, taskRunning: true)
            }
            func suspendFetch(_ tuple: FlowTupleRef) async throws {}
            func cancelTuple(_ tuple: FlowTupleRef) async throws {}
            func auditSubmit(_ events: [FlowAuditEvent]) async throws -> FlowAuditAccepted { FlowAuditAccepted(eventIds: []) }
            func presence(_ query: BackupPresenceQuery) async throws -> BackupMissing { BackupMissing(hashes: []) }
        }

        let slowDesktop = HashMatchingDesktop(expectedHash: movHash, completeOnCall: 150)
        let slowProvider = SteppingBlobProvider(advanceProgress: true)
        let slowUploader = FlowCompanionClipUploader(
            importer: MockImporter(hash: movHash, size: Int64(movBytes.count)),
            blobProvider: slowProvider,
            desktop: slowDesktop,
            currentPairingId: { "pair-slow" },
            pollIntervalMs: 250,
            noProgressTimeoutMs: 5_000,
            clockMs: { clockA.value },
            sleepMs: { ms in clockA.add(ms) }
        )
        let slowOutcome = await slowUploader.uploadCompanionClip(
            order: order,
            fileURL: movURL,
            companionHash: movHash,
            metadata: CompanionUploadMetadata(fileName: "IMG_SLOW.MOV", sizeBytes: Int64(movBytes.count))
        )
        XCTAssertEqual(slowOutcome, .uploaded, "字节持续进展时不得因固定 120 轮上限提前中止")
        XCTAssertEqual(slowDesktop.statusCalls, 150)
        XCTAssertEqual(slowProvider.releaseRetentionCount, 1)

        // 反证：字节零进展达到 noProgressTimeoutMs 时中止并暂停 lease。
        let clockB = LockedInt64(0)
        let stalledDesktop = DelayedCompleteDesktop(completeOnCall: nil)
        let stalledProvider = SteppingBlobProvider(advanceProgress: false)
        let stalledUploader = FlowCompanionClipUploader(
            importer: MockImporter(hash: movHash, size: Int64(movBytes.count)),
            blobProvider: stalledProvider,
            desktop: stalledDesktop,
            currentPairingId: { "pair-slow" },
            pollIntervalMs: 250,
            noProgressTimeoutMs: 1_000,
            clockMs: { clockB.value },
            sleepMs: { ms in clockB.add(ms) }
        )
        let stalledOutcome = await stalledUploader.uploadCompanionClip(
            order: order,
            fileURL: movURL,
            companionHash: movHash,
            metadata: CompanionUploadMetadata(fileName: "IMG_STALL.MOV", sizeBytes: Int64(movBytes.count))
        )
        XCTAssertEqual(stalledOutcome, .networkUnavailable)
        XCTAssertEqual(stalledProvider.pauseCount, 1)
        XCTAssertEqual(stalledDesktop.statusCalls, 4)
    }

    /// PRRT_kwDOTiNAK86_HjCW：退后台时后台备份关闭则立即取消在途回填，后台备份开启则继续完成。
    func test_live_photo_backfill_cancels_on_background_when_disabled_and_continues_when_enabled() async throws {
        final class BlockingUploader: CompanionClipUploading, @unchecked Sendable {
            let startedStream: AsyncStream<Void>
            private let startedCont: AsyncStream<Void>.Continuation
            private let releaseStream: AsyncStream<Void>
            private let releaseCont: AsyncStream<Void>.Continuation
            private let lock = NSLock()
            var cancelled = false

            init() {
                var sCont: AsyncStream<Void>.Continuation!
                self.startedStream = AsyncStream<Void> { sCont = $0 }
                self.startedCont = sCont
                var rCont: AsyncStream<Void>.Continuation!
                self.releaseStream = AsyncStream<Void> { rCont = $0 }
                self.releaseCont = rCont
            }

            func release() { releaseCont.yield(); releaseCont.finish() }

            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                startedCont.yield()
                for await _ in releaseStream {
                    break
                }
                if Task.isCancelled {
                    lock.withLock { cancelled = true }
                    return .networkUnavailable
                }
                return .uploaded
            }
        }

        final class SingleMovSource: OriginalResourceSource, @unchecked Sendable {
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "IMG_BG.MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("BG_MOV".utf8)))
            }
        }

        // Case A: 后台备份关闭 -> 退后台必须立刻取消在途回填并恢复 .pending。
        let storeA = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("bg-off-db", isDirectory: true), logger: NoopLogger())
        defer { storeA.close() }
        let hashA = String(repeating: "e1", count: 32)
        _ = try storeA.upsertCompanionOrder(NewCompanionOrder(mediaId: "bg-off-asset", primaryHash: hashA, pairingId: "pair-bg"))
        let isForegroundA = LockedBool(true)
        let uploaderA = BlockingUploader()
        let coordA = LivePhotoBackfillCoordinator(
            store: storeA,
            fetcher: OriginalFetcher(source: SingleMovSource(), tempRoot: tmpDir.appendingPathComponent("bg-off-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: uploaderA,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: false, isForeground: fg,
                    wifiOnly: true, onUnmetered: true, batteryLow: false, hasPhotoAccess: true
                )
            },
            isForegroundProvider: { isForegroundA.value },
            logger: NoopLogger()
        )
        let runTaskA = Task { await coordA.runIfAllowed(isForeground: true) }
        try await awaitBoundedEvent(
            stream: uploaderA.startedStream,
            message: "Case A 未按时进入伴随上传",
            onTimeout: {
                runTaskA.cancel()
                uploaderA.release()
            }
        )
        isForegroundA.set(false)
        await coordA.handleAppDidEnterBackground()
        uploaderA.release()
        _ = await runTaskA.value
        XCTAssertTrue(uploaderA.cancelled, "后台备份关闭时退后台必须立即取消在途回填任务")
        XCTAssertEqual(try storeA.companionOrder(mediaId: "bg-off-asset", primaryHash: hashA)?.state, .pending)

        // Case B: 后台备份开启 -> 退后台不取消，继续完成。
        let storeB = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("bg-on-db", isDirectory: true), logger: NoopLogger())
        defer { storeB.close() }
        let hashB = String(repeating: "e2", count: 32)
        _ = try storeB.upsertCompanionOrder(NewCompanionOrder(mediaId: "bg-on-asset", primaryHash: hashB, pairingId: "pair-bg"))
        let isForegroundB = LockedBool(true)
        let uploaderB = BlockingUploader()
        let coordB = LivePhotoBackfillCoordinator(
            store: storeB,
            fetcher: OriginalFetcher(source: SingleMovSource(), tempRoot: tmpDir.appendingPathComponent("bg-on-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: uploaderB,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg,
                    wifiOnly: true, onUnmetered: true, batteryLow: false, hasPhotoAccess: true
                )
            },
            isForegroundProvider: { isForegroundB.value },
            logger: NoopLogger()
        )
        let runTaskB = Task { await coordB.runIfAllowed(isForeground: true) }
        try await awaitBoundedEvent(
            stream: uploaderB.startedStream,
            message: "Case B 未按时进入伴随上传",
            onTimeout: {
                runTaskB.cancel()
                uploaderB.release()
            }
        )
        isForegroundB.set(false)
        await coordB.handleAppDidEnterBackground()
        uploaderB.release()
        let resultB = await runTaskB.value
        XCTAssertFalse(uploaderB.cancelled, "后台备份开启时退后台不得误取消在途回填")
        XCTAssertEqual(resultB, .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0))
        XCTAssertEqual(try storeB.companionOrder(mediaId: "bg-on-asset", primaryHash: hashB)?.state, .confirmed)
    }

    /// PRRT_kwDOTiNAK86_HjCb + 本地评审 #1 & #4：
    /// 1) import 期间主 FlowEngine 变忙时在 serve 前立即让步不抢单租约 NativeProvider；
    /// 2) 同台电脑重配换新 pairingId 后仍用新 pairingId 投递旧 companion_orders；
    /// 3) 批量回填遇 .networkUnavailable 立即终止本批循环，不再拉取哈希剩余 MOV。
    func test_live_photo_backfill_engine_busy_before_serve_repaired_pairing_id_and_short_circuit_batch() async throws {
        let movURL = tmpDir.appendingPathComponent("repaired-live.mov")
        let movBytes = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("REPAIRED_MOV".utf8))
        try movBytes.write(to: movURL)
        let movHash = try FfiHasher().blake3Hex(ofFileAt: movURL)
        let primaryHash = String(repeating: "f4", count: 32)

        final class BusyFlippingImporter: CompanionBlobImporting, @unchecked Sendable {
            let hash: String
            let size: Int64
            let busyFlag: LockedBool
            init(hash: String, size: Int64, busyFlag: LockedBool) {
                self.hash = hash
                self.size = size
                self.busyFlag = busyFlag
            }
            func importCompanionFile(at url: URL, ownership: ImportOwnershipToken) async throws -> (handle: ImportHandle, sizeBytes: Int64) {
                busyFlag.set(true)
                return (ImportHandle(contentHash: hash, importId: 1, revokeEpoch: ownership.expectedEpoch), size)
            }
            func releaseCompanionBlob(_ handle: ImportHandle) {}
        }

        final class SpyServeBlobProvider: BlobProvider, @unchecked Sendable {
            private let lock = NSLock()
            var serveCalls = 0
            func beginServeReservation() -> UInt64 { 1 }
            func cancelServeReservation(_ reservationId: UInt64) {}
            func serve(_ lease: ProviderLease, reservationId: UInt64) async throws -> ServedProviderLease {
                let gen = lock.withLock { () -> UInt64 in serveCalls += 1; return UInt64(serveCalls) }
                return ServedProviderLease(lease: lease, ticket: "ticket-\(lease.contentHash)", leaseGen: gen)
            }
            func transferStatus(for served: ServedProviderLease) -> PPassCore.TransferStatus { .noLease }
            func pause(_ served: ServedProviderLease) {}
            func releaseRetention(_ served: ServedProviderLease) {}
        }

        // 1. import 期间主引擎抢占 -> serve 前重检必须直接退让，0 次 serve。
        let engineBusy = LockedBool(false)
        let spyBlob = SpyServeBlobProvider()
        let busyDesktop = FakeCompanionFlowDesktop(capabilities: [Capabilities.livephoto], offerCompletesImmediately: true)
        let busyUploader = FlowCompanionClipUploader(
            importer: BusyFlippingImporter(hash: movHash, size: Int64(movBytes.count), busyFlag: engineBusy),
            blobProvider: spyBlob,
            desktop: busyDesktop,
            currentPairingId: { "pair-new" },
            isEngineBusy: { engineBusy.value },
            pollIntervalMs: 1,
            sleepMs: { _ in }
        )
        let legacyOrder = CompanionOrder(
            id: 31, mediaId: "repaired-asset", primaryHash: primaryHash,
            companionHash: nil, state: .uploading, attempts: 0,
            pairingId: "pair-old", createdAtMs: 1_000, updatedAtMs: 1_000
        )
        let busyOutcome = await busyUploader.uploadCompanionClip(
            order: legacyOrder,
            fileURL: movURL,
            companionHash: movHash,
            metadata: CompanionUploadMetadata(fileName: "IMG_31.MOV", sizeBytes: Int64(movBytes.count))
        )
        XCTAssertEqual(busyOutcome, .networkUnavailable)
        XCTAssertEqual(spyBlob.serveCalls, 0, "import 期间主引擎变忙时 serve 绝不能被调用")

        // 2. 重配新 pairingId（"pair-new"）与旧订单（"pair-old"）对齐 FlowEngine：必须使用当前 pairingId 成功投递。
        let repairDesktop = FakeCompanionFlowDesktop(capabilities: [Capabilities.livephoto], offerCompletesImmediately: true)
        let repairUploader = FlowCompanionClipUploader(
            importer: BusyFlippingImporter(hash: movHash, size: Int64(movBytes.count), busyFlag: LockedBool(false)),
            blobProvider: spyBlob,
            desktop: repairDesktop,
            currentPairingId: { "pair-new" },
            isEngineBusy: { false },
            pollIntervalMs: 1,
            sleepMs: { _ in }
        )
        let repairOutcome = await repairUploader.uploadCompanionClip(
            order: legacyOrder,
            fileURL: movURL,
            companionHash: movHash,
            metadata: CompanionUploadMetadata(fileName: "IMG_31.MOV", sizeBytes: Int64(movBytes.count))
        )
        XCTAssertEqual(repairOutcome, .uploaded, "同台重配换新 pairingId 后存量旧 companion_order 必须照常投递")
        XCTAssertEqual(repairDesktop.offeredRequests.first?.pairingId, "pair-new")

        // 3. 批量回填遇 .networkUnavailable 必须立即 break，不再继续拉取剩余 2 条 MOV。
        final class CountingMovSource: OriginalResourceSource, @unchecked Sendable {
            private let lock = NSLock()
            var resolveCalls = 0
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                lock.withLock { resolveCalls += 1 }
                return .resource(OriginalResourceInfo(
                    assetId: assetId, originalFilename: "\(assetId).MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie", resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("BATCH_MOV".utf8)))
            }
        }

        final class OfflineUploader: CompanionClipUploading, @unchecked Sendable {
            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                .networkUnavailable
            }
        }

        let batchStore = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("short-circuit-db", isDirectory: true), logger: NoopLogger())
        defer { batchStore.close() }
        for i in 1...3 {
            _ = try batchStore.upsertCompanionOrder(NewCompanionOrder(
                mediaId: "offline-live-\(i)",
                primaryHash: String(repeating: String(format: "%02x", i), count: 32),
                pairingId: "pair-new"
            ))
        }
        let countingSource = CountingMovSource()
        let batchCoord = LivePhotoBackfillCoordinator(
            store: batchStore,
            fetcher: OriginalFetcher(source: countingSource, tempRoot: tmpDir.appendingPathComponent("short-circuit-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: OfflineUploader(),
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg,
                    wifiOnly: true, onUnmetered: true, batteryLow: false, hasPhotoAccess: true
                )
            },
            logger: NoopLogger()
        )
        let batchResult = await batchCoord.runIfAllowed(isForeground: true)
        XCTAssertEqual(batchResult, .processed(confirmed: 0, skippedEdited: 0, failed: 0, deferred: 1))
        XCTAssertEqual(countingSource.resolveCalls, 1, "首条返回 .networkUnavailable 后必须立即中断本批，绝不拉取剩余 MOV")
    }

    /// PRRT_kwDOTiNAK86_HjCn + HjDD + HjDK：防溢出范围校验 + 嵌入式动态照片含尾随元数据字节时传真实宿主总大小。
    func test_overflow_range_guards_and_motion_clip_trailing_metadata_declared_size() async throws {
        let hash = String(repeating: "c8", count: 32)
        let stillPrefix = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0x11, count: 4096 - 4)
        let mp4Payload = Data([0x00, 0x00, 0x00, 0x18] + Array("ftypmp42".utf8)) + Data(repeating: 0x22, count: 2048 - 12)
        let trailingMeta = Data(repeating: 0x99, count: 512)
        let fullHostBytes = stillPrefix + mp4Payload + trailingMeta

        let cache = ThreeBucketCache(cachesRoot: tmpDir.appendingPathComponent("overflow-cache", isDirectory: true), availableBytes: { 10 * 1024 * 1024 * 1024 })
        let opener = SpyRemoteVideoRangeStreamOpener(payload: fullHostBytes)
        let rangeProvider = LiveVideoRangeLoopbackProvider(opener: opener, cache: cache)

        // 1. Int64.max + 1 溢出范围在 LiveTimeline 与 LiveVideoRangeLoopbackProvider 两侧均须安全拒绝，不崩溃。
        XCTAssertFalse(LiveTimeline.isValidByteRange(offset: Int64.max, length: 1, totalSize: Int64.max))
        let overflowHostURL = tmpDir.appendingPathComponent("host-overflow.jpg")
        try fullHostBytes.write(to: overflowHostURL)
        XCTAssertNil(try LiveTimeline.extractMotionClipSlice(from: overflowHostURL, offset: Int64.max, length: 1, into: tmpDir))

        let overflowSession = try await rangeProvider.openSession(target: .motionClip(
            hash: hash, offset: Int64.max, length: 1, totalBytes: Int64(fullHostBytes.count), kind: "motion_photo"
        ))
        XCTAssertNil(overflowSession)

        do {
            _ = try await rangeProvider.fetchRangeBytes(hash: hash, declaredSize: Int64(fullHostBytes.count), offset: Int64.max, length: 1)
            XCTFail("expected overflow range to throw placeholder error")
        } catch LiveTimeline.Failure.placeholder {
            // expected
        }

        // 2. Android 动态照片在 MP4 后含 512B 尾随元数据：openSession(.motionClip) 必须传真实 totalBytes（而非 offset + length）。
        let session = try await rangeProvider.openSession(target: .motionClip(
            hash: hash,
            offset: Int64(stillPrefix.count),
            length: Int64(mp4Payload.count),
            totalBytes: Int64(fullHostBytes.count),
            kind: "motion_photo"
        ))
        XCTAssertNotNil(session)
        XCTAssertEqual(opener.recordedDeclaredSizes, [Int64(fullHostBytes.count)], "必须向 Rust Range 流传入宿主原图真实总大小，而非 offset + length")
        XCTAssertEqual(opener.recordedReads.first?.0, UInt64(stillPrefix.count))
        XCTAssertEqual(opener.recordedReads.first?.1, UInt64(mp4Payload.count))
        session?.close()
    }

    /// PRRT_kwDOTiNAK86_HjCv + HjC4 + HjC-：
    /// 1) 同会话并发分片读取互不抢占取消；
    /// 2) 桶 3 单会话保护窗口严格有界（超窗旧分片自动解除保护交由 LRU 淘汰）；
    /// 3) 预创建 RangeReadToken 在进入 detached read 前已取消时立刻抛 CancellationError，无竞态阻塞。
    func test_video_range_concurrent_reads_bounded_bucket3_window_and_precancel_token() async throws {
        let segSize = 16 * 1024
        let segCount = 5
        let hash = String(repeating: "7e", count: 32)
        var payload = Data()
        for idx in 0..<segCount {
            payload.append(Data(repeating: UInt8(idx + 1), count: segSize))
        }

        // 1. 并发读取：两条分片同时进入读句柄，第一条必须等待第二条进入后再共同返回，验证绝不互相抢占取消。
        final class BarrierConcurrentHandle: RemoteVideoRangeStreamHandle, @unchecked Sendable {
            let payload: Data
            var totalSize: UInt64 { UInt64(payload.count) }
            private let lock = NSLock()
            private var inFlight = 0
            private let bothEntered = DispatchSemaphore(value: 0)
            private var _maxConcurrency = 0
            var maxConcurrency: Int { lock.withLock { _maxConcurrency } }

            init(payload: Data) { self.payload = payload }

            func readRange(offset: UInt64, length: UInt64) throws -> Data {
                try readRange(offset: offset, length: length, token: RangeReadToken())
            }

            func readRange(offset: UInt64, length: UInt64, token: RangeReadToken) throws -> Data {
                if token.isCancelled { throw CancellationError() }
                let count = lock.withLock { () -> Int in
                    inFlight += 1
                    _maxConcurrency = max(_maxConcurrency, inFlight)
                    return inFlight
                }
                if count >= 2 {
                    bothEntered.signal()
                } else {
                    _ = bothEntered.wait(timeout: .now() + 2.0)
                }
                defer { lock.withLock { inFlight -= 1 } }
                if token.isCancelled { throw CancellationError() }
                let start = Int(offset)
                let end = min(start + Int(length), payload.count)
                return payload.subdata(in: start..<end)
            }
            func cancelInFlight() {}
            func shutdown() {}
        }

        let cache = ThreeBucketCache(
            cachesRoot: tmpDir.appendingPathComponent("bounded-b3", isDirectory: true),
            quota: ThreeBucketQuota(
                totalBytes: Int64(segSize * 6),
                thumb256Bytes: Int64(segSize),
                large1440Bytes: Int64(segSize),
                videoSegmentsBytes: Int64(segSize * 4)
            ),
            availableBytes: { 10 * 1024 * 1024 * 1024 }
        )
        let concurrentHandle = BarrierConcurrentHandle(payload: payload)
        // maxProtectedBytes 设为 2 片大小（32 KiB），播放 5 片后仅保留最新 2 片受保护，旧片允许 LRU 回收。
        let reader = BucketCachedVideoRangeReader(
            videoHash: hash,
            handle: concurrentHandle,
            cache: cache,
            segmentSize: segSize,
            maxProtectedBytes: Int64(segSize * 2)
        )
        defer { reader.close() }

        async let readSeg0 = reader.readRange(offset: 0, length: segSize)
        async let readSeg1 = reader.readRange(offset: Int64(segSize), length: segSize)
        let (d0, d1) = try await (readSeg0, readSeg1)
        XCTAssertEqual(d0, Data(repeating: 1, count: segSize))
        XCTAssertEqual(d1, Data(repeating: 2, count: segSize))
        XCTAssertGreaterThanOrEqual(concurrentHandle.maxConcurrency, 2, "同会话并发分片读取必须能够并行完成而互不取消")

        // 2. 顺序读 5 片（总 80 KiB > 桶 3 配额 64 KiB）：受保护窗口滑动至 [seg3, seg4]，seg0..2 解除保护且桶 3 总占盘不超过配额。
        let opener = SpyRemoteVideoRangeStreamOpener(payload: payload)
        let seqHandle = try await opener.openStream(hash: hash, declaredSize: Int64(payload.count))
        let boundedCache = ThreeBucketCache(
            cachesRoot: tmpDir.appendingPathComponent("bounded-b3-lru", isDirectory: true),
            quota: ThreeBucketQuota(
                totalBytes: Int64(segSize * 6),
                thumb256Bytes: Int64(segSize),
                large1440Bytes: Int64(segSize),
                videoSegmentsBytes: Int64(segSize * 4)
            ),
            availableBytes: { 10 * 1024 * 1024 * 1024 }
        )
        let boundedReader = BucketCachedVideoRangeReader(
            videoHash: hash,
            handle: seqHandle,
            cache: boundedCache,
            segmentSize: segSize,
            maxProtectedBytes: Int64(segSize * 2)
        )
        for idx in 0..<segCount {
            let chunk = try await boundedReader.readRange(offset: Int64(idx * segSize), length: segSize)
            XCTAssertEqual(chunk, Data(repeating: UInt8(idx + 1), count: segSize))
        }
        XCTAssertFalse(boundedCache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 0)), "滑出有界窗口的旧分片 0 必须解除保护")
        XCTAssertFalse(boundedCache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 1)), "滑出有界窗口的旧分片 1 必须解除保护")
        XCTAssertFalse(boundedCache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 2)), "滑出有界窗口的旧分片 2 必须解除保护")
        XCTAssertTrue(boundedCache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 3)))
        XCTAssertTrue(boundedCache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 4)))
        XCTAssertLessThanOrEqual(boundedCache.usedBytes(for: .videoSegments), Int64(segSize * 4), "单视频不得无限锁定桶 3 超过桶配额")
        boundedReader.close()
        XCTAssertFalse(boundedCache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 3)))
        XCTAssertFalse(boundedCache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 4)))

        // 3. 预取消窗口：RangeReadToken 在进入 readExact / bind 前已被取消时立即触发回调并抛 CancellationError。
        let preToken = RangeReadToken()
        let boundCalled = LockedBool(false)
        preToken.cancel()
        XCTAssertFalse(preToken.bind { boundCalled.set(true) })
        XCTAssertTrue(boundCalled.value, "令牌提前取消时 bind 必须同步触发底层取消回调")
        XCTAssertThrowsError(try BucketCachedVideoRangeReader.readExact(from: seqHandle, offset: 0, length: 64, token: preToken)) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    /// PRRT_kwDOTiNAK86_HjDS + HjDb：
    /// 1) 失效的 recoverStream 返回后（成功或失败）绝不污染已 stop 或更新后的新会话；
    /// 2) 恢复会话触发相同 (url, streamGeneration) 的二次 prepare 不得把用户已开的静音状态重置回静音。
    @MainActor
    func test_video_playback_stale_recovery_token_and_recovery_preserves_unmuted_state() async throws {
        enum OpenAction: Sendable {
            case succeed(FakeRangeSession)
            case fail(Error)
        }

        final class GatedLoopbackProvider: VideoRangeLoopbackProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var semaphores: [DispatchSemaphore] = []
            private var actions: [OpenAction?] = []
            private var enteredContinuations: [AsyncStream<Void>.Continuation] = []
            private var enteredStreams: [AsyncStream<Void>] = []
            private var nextIndex = 0

            func enqueueSlot() -> Int {
                var eCont: AsyncStream<Void>.Continuation!
                let eStream = AsyncStream<Void> { eCont = $0 }
                return lock.withLock {
                    let idx = semaphores.count
                    semaphores.append(DispatchSemaphore(value: 0))
                    actions.append(nil)
                    enteredStreams.append(eStream)
                    enteredContinuations.append(eCont)
                    return idx
                }
            }

            func waitEntered(slot: Int, onTimeout: @escaping @Sendable () -> Void = {}) async throws {
                let stream = lock.withLock { enteredStreams[slot] }
                try await awaitBoundedEvent(
                    stream: stream,
                    message: "openSession slot \(slot) 未按时进入",
                    onTimeout: {
                        self.resolve(slot: slot, with: .fail(CancellationError()))
                        onTimeout()
                    }
                )
            }

            func resolve(slot: Int, with action: OpenAction) {
                let sem: DispatchSemaphore = lock.withLock {
                    actions[slot] = action
                    return semaphores[slot]
                }
                sem.signal()
            }

            /// 故意使用非协作等待，模拟底层 FFI/连接恰好在 stop()/新恢复取消瞬间仍返回一个新会话的场景，
            /// 验证 recoverStream 必须靠 operationToken 兜底关闭迟到会话且不污染当前状态。
            func openSession(target: VideoRangeStreamTarget) async throws -> (any VideoRangeStreamSession)? {
                let (idx, sem, enteredCont) = lock.withLock { () -> (Int, DispatchSemaphore, AsyncStream<Void>.Continuation) in
                    let i = nextIndex
                    nextIndex += 1
                    return (i, semaphores[i], enteredContinuations[i])
                }
                enteredCont.yield()
                enteredCont.finish()
                let action: OpenAction? = await Task.detached(priority: .userInitiated) {
                    sem.wait()
                    return self.lock.withLock { self.actions[idx] }
                }.value
                switch action {
                case .succeed(let session): return session
                case .fail(let error): throw error
                case nil: return nil
                }
            }
        }

        let item = TimelineItem(
            id: String(repeating: "aa", count: 32),
            takenAt: Date(),
            isVideo: true,
            width: 1920,
            height: 1080,
            bytes: 1_000_000,
            isMine: false
        )
        let provider = GatedLoopbackProvider()
        let model = VideoPlaybackModel(item: item, timeline: DummyTimelineSource(), rangeLoopback: provider)

        // 1. 首次起播成功 -> s0
        let slot0 = provider.enqueueSlot()
        let s0 = FakeRangeSession(url: URL(string: "ppass-range://stream/s0")!)
        provider.resolve(slot: slot0, with: .succeed(s0))
        await model.playAndWait()
        XCTAssertEqual(model.phase, .ready(s0.playbackURL))

        // 2. 启动 recoverStream #1 后在挂起期间调用 stop()，随后 #1 迟到返回新会话 s1 ->
        //    必须关闭 s1 且页面保持 .cover，绝不污染已停止的页面。
        let slot1 = provider.enqueueSlot()
        let s1 = FakeRangeSession(url: URL(string: "ppass-range://stream/s1")!)
        let staleRecover = Task { await model.recoverStream(resumeAtSeconds: 15) }
        try await provider.waitEntered(slot: slot1) { staleRecover.cancel() }
        model.stop()
        XCTAssertEqual(model.phase, .cover)
        provider.resolve(slot: slot1, with: .succeed(s1))
        let staleResult = await staleRecover.value
        XCTAssertFalse(staleResult)
        XCTAssertEqual(model.phase, .cover, "失效恢复绝不能把已 stop 的页面重新置回 .ready")
        XCTAssertNil(model.streamAsset)
        XCTAssertEqual(s1.closeCount, 1, "失效恢复新开的会话必须被立即关闭，零泄漏")

        // 3. 并发恢复竞态：#2 挂起后开启 #3（先成功得到 s3），随后 #2 迟到报错 ->
        //    绝不能清理 #3 的活跃会话或把页面打成 .failed。
        let slot2 = provider.enqueueSlot()
        let slot3 = provider.enqueueSlot()
        let s3 = FakeRangeSession(url: URL(string: "ppass-range://stream/s3")!)
        let recover2 = Task { await model.recoverStream(resumeAtSeconds: 20) }
        try await provider.waitEntered(slot: slot2) { recover2.cancel() }
        let recover3 = Task { await model.recoverStream(resumeAtSeconds: 25) }
        try await provider.waitEntered(slot: slot3) {
            provider.resolve(slot: slot2, with: .fail(CancellationError()))
            recover2.cancel()
            recover3.cancel()
        }
        provider.resolve(slot: slot3, with: .succeed(s3))
        let r3 = await recover3.value
        XCTAssertTrue(r3)
        XCTAssertEqual(model.phase, .ready(s3.playbackURL))

        provider.resolve(slot: slot2, with: .fail(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        let r2 = await recover2.value
        XCTAssertFalse(r2)
        XCTAssertEqual(model.phase, .ready(s3.playbackURL), "失效恢复的失败分支绝不能污染新恢复成功的会话")
        XCTAssertEqual(s3.closeCount, 0)

        // 4. 同条视频恢复后即便 prepare 被同 (url, streamGeneration) 重入，也不得把已开声状态重置回静音。
        let controller = InlineVideoPlayerController()
        controller.prepare(url: s0.playbackURL, asset: nil, itemId: item.id, active: true, streamGeneration: 1)
        XCTAssertTrue(controller.isMuted)
        controller.toggleMute()
        XCTAssertFalse(controller.isMuted)

        controller.prepare(url: s3.playbackURL, asset: model.streamAsset, itemId: item.id, active: true, streamGeneration: model.streamGeneration, resumeAtSeconds: 25)
        XCTAssertFalse(controller.isMuted, "恢复流首次 prepare 必须保留开声")
        controller.prepare(url: s3.playbackURL, asset: model.streamAsset, itemId: item.id, active: true, streamGeneration: model.streamGeneration, resumeAtSeconds: 25)
        XCTAssertFalse(controller.isMuted, "相同 (url, streamGeneration) 重复 prepare 绝不能将已开声重置回静音")
        model.stop()
    }

    // MARK: - 10. PR #2279 第 2 轮收口回归单测（4 处追评 + activeTask 代次保护）

    /// CodeRabbit 追评 4784432144：等待 motionClipFile 返回期间任务被取消，
    /// 必须先 discardShared(clipURL) 再抛取消错误，shareDir 零残留；openSession 同样不泄漏会话。
    @MainActor
    func test_live_photo_playback_discards_motion_clip_copy_when_cancelled_before_temp_assignment() async throws {
        LiveTimeline.clearShareDir()
        try FileManager.default.createDirectory(at: LiveTimeline.shareDir, withIntermediateDirectories: true)

        final class GatedClipTimeline: TimelineSource, @unchecked Sendable {
            let clipURL: URL
            private let enteredCont: AsyncStream<Void>.Continuation
            let enteredStream: AsyncStream<Void>
            private let releaseSem = DispatchSemaphore(value: 0)

            init(clipURL: URL) {
                self.clipURL = clipURL
                var cont: AsyncStream<Void>.Continuation!
                self.enteredStream = AsyncStream<Void> { cont = $0 }
                self.enteredCont = cont
            }

            func release() { releaseSem.signal() }

            func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage { .init(items: [], nextCursor: nil) }
            func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { UIImage() }
            func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
            func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL { throw LiveTimeline.Failure.notPaired }
            func motionClipFile(_ item: TimelineItem) async throws -> URL? {
                try Data([0x00, 0x00, 0x00, 0x18] + Array("ftypmp42".utf8)).write(to: clipURL)
                enteredCont.yield()
                enteredCont.finish()
                // 非协作等待，确保取消发生在返回 clipURL 之前但调用方仍拿到该 URL。
                await Task.detached(priority: .userInitiated) { self.releaseSem.wait() }.value
                return clipURL
            }
        }

        let hash = String(repeating: "b7", count: 32)
        let leakedCandidate = LiveTimeline.shareDir.appendingPathComponent("clip-cancel-\(UUID().uuidString).mp4")
        let gatedTimeline = GatedClipTimeline(clipURL: leakedCandidate)
        let item = TimelineItem(
            id: hash, takenAt: Date(), isVideo: false, width: 1000, height: 1000, bytes: 2048, isMine: false,
            motionClip: LivePhotoMotionClipRef(blobHash: hash, offset: 512, length: 512, kind: "motion_photo")
        )
        let model = LivePhotoPlaybackModel(item: item, timeline: gatedTimeline)
        let playTask = Task { await model.playAndWait(stillImage: nil, muted: true) }
        try await awaitBoundedEvent(
            stream: gatedTimeline.enteredStream,
            message: "motionClipFile 未按时进入",
            onTimeout: {
                playTask.cancel()
                gatedTimeline.release()
            }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: leakedCandidate.path))

        model.stop()
        gatedTimeline.release()
        await playTask.value

        XCTAssertEqual(model.phase, .still)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leakedCandidate.path), "取消时必须先调用 discardShared 清理刚返回的 clipURL")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: LiveTimeline.shareDir.path)) ?? []
        XCTAssertEqual(leftovers, [], "取消后 shareDir 必须零残留")
    }

    /// CodeRabbit 追评 4784438855 + activeTask 代次保护：
    /// 1) 主引擎与伴随回填通过 ProviderLeaseCoordinator 交接：零并发 serve 重叠，且主引擎必须在回填 pause 完成后才进入 serve；
    /// 2) 旧任务异步收尾期间启动新任务时，旧任务退出不得把新 activeTask 清零。
    func test_provider_lease_handoff_prevents_concurrent_serve_and_active_task_generation_preserved() async throws {
        let movURL = tmpDir.appendingPathComponent("handoff-live.mov")
        let movBytes = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("HANDOFF_MOV".utf8))
        try movBytes.write(to: movURL)
        let movHash = try FfiHasher().blake3Hex(ofFileAt: movURL)
        let primaryHash = String(repeating: "c5", count: 32)

        final class SharedStrictBlobProvider: BlobProvider, @unchecked Sendable {
            private let lock = NSLock()
            private var activeServes = 0
            private var _maxConcurrentServes = 0
            private var _events: [String] = []
            private let backfillServeEnteredCont: AsyncStream<Void>.Continuation
            let backfillServeEntered: AsyncStream<Void>
            private let releaseBackfillServeSem = DispatchSemaphore(value: 0)

            init() {
                var cont: AsyncStream<Void>.Continuation!
                self.backfillServeEntered = AsyncStream<Void> { cont = $0 }
                self.backfillServeEnteredCont = cont
            }

            var maxConcurrentServes: Int { lock.withLock { _maxConcurrentServes } }
            var events: [String] { lock.withLock { _events } }
            func releaseBackfillServe() { releaseBackfillServeSem.signal() }

            private var nextGen: UInt64 = 0
            func beginServeReservation() -> UInt64 { 1 }
            func cancelServeReservation(_ reservationId: UInt64) {}

            func serve(_ lease: ProviderLease, reservationId: UInt64) async throws -> ServedProviderLease {
                let isBackfill = lease.leaseToken.hasPrefix("companion-")
                let gen = lock.withLock { () -> UInt64 in
                    activeServes += 1
                    _maxConcurrentServes = max(_maxConcurrentServes, activeServes)
                    _events.append(isBackfill ? "backfill_serve_enter" : "primary_serve_enter")
                    nextGen += 1
                    return nextGen
                }
                if isBackfill {
                    backfillServeEnteredCont.yield()
                    backfillServeEnteredCont.finish()
                    await Task.detached(priority: .userInitiated) {
                        self.releaseBackfillServeSem.wait()
                    }.value
                }
                lock.withLock {
                    activeServes -= 1
                    _events.append(isBackfill ? "backfill_serve_exit" : "primary_serve_exit")
                }
                return ServedProviderLease(lease: lease, ticket: "ticket-\(lease.leaseToken)", leaseGen: gen)
            }

            func transferStatus(for served: ServedProviderLease) -> PPassCore.TransferStatus { .noLease }
            func pause(_ served: ServedProviderLease) {
                let isBackfill = served.lease.leaseToken.hasPrefix("companion-")
                lock.withLock { _events.append(isBackfill ? "backfill_pause" : "primary_pause") }
            }
            func releaseRetention(_ served: ServedProviderLease) {}
        }

        final class StubImporter: CompanionBlobImporting, @unchecked Sendable {
            let hash: String
            let size: Int64
            init(hash: String, size: Int64) { self.hash = hash; self.size = size }
            func importCompanionFile(at url: URL, ownership: ImportOwnershipToken) async throws -> (handle: ImportHandle, sizeBytes: Int64) {
                (ImportHandle(contentHash: hash, importId: 1, revokeEpoch: ownership.expectedEpoch), size)
            }
            func releaseCompanionBlob(_ handle: ImportHandle) {}
        }

        let coordinator = ProviderLeaseCoordinator()
        let sharedProvider = SharedStrictBlobProvider()
        let primaryProvider = PrimaryCoordinatedBlobProvider(inner: sharedProvider, coordinator: coordinator)
        let desktop = FakeCompanionFlowDesktop(capabilities: [Capabilities.livephoto], offerCompletesImmediately: true)
        let uploader = FlowCompanionClipUploader(
            importer: StubImporter(hash: movHash, size: Int64(movBytes.count)),
            blobProvider: sharedProvider,
            desktop: desktop,
            currentPairingId: { "pair-handoff" },
            leaseCoordinator: coordinator,
            pollIntervalMs: 1,
            sleepMs: { _ in }
        )
        let order = CompanionOrder(
            id: 55, mediaId: "handoff-asset", primaryHash: primaryHash,
            companionHash: nil, state: .uploading, attempts: 0,
            pairingId: "pair-handoff", createdAtMs: 1_000, updatedAtMs: 1_000
        )

        let backfillTask = Task {
            await uploader.uploadCompanionClip(
                order: order,
                fileURL: movURL,
                companionHash: movHash,
                metadata: CompanionUploadMetadata(fileName: "IMG_55.MOV", sizeBytes: Int64(movBytes.count))
            )
        }
        let preemptTriggered = LockedBool(false)
        var preemptCont: AsyncStream<Void>.Continuation!
        let preemptStream = AsyncStream<Void> { preemptCont = $0 }
        let preemptContinuation = preemptCont!
        coordinator.setOnPrimaryPreempt {
            preemptTriggered.set(true)
            backfillTask.cancel()
            preemptContinuation.yield()
            preemptContinuation.finish()
        }

        // 等回填已通过 isEngineBusy 检查并进入 serve 后，再由主引擎抢占 serve。
        try await awaitBoundedEvent(
            stream: sharedProvider.backfillServeEntered,
            message: "回填未按时进入 serve",
            onTimeout: {
                backfillTask.cancel()
                sharedProvider.releaseBackfillServe()
            }
        )
        let primaryLease = ProviderLease(orderId: 1, leaseToken: "primary-1", contentHash: primaryHash)
        let primaryTask = Task { try await primaryProvider.serve(primaryLease, reservationId: primaryProvider.beginServeReservation()) }
        // 确定性等待主引擎进入 acquireForPrimary 并触发抢占回调，再放行回填 serve。
        try await awaitBoundedEvent(
            stream: preemptStream,
            message: "主引擎抢占未按时触发回调",
            onTimeout: {
                primaryTask.cancel()
                backfillTask.cancel()
                sharedProvider.releaseBackfillServe()
            }
        )
        sharedProvider.releaseBackfillServe()
        let backfillOutcome = await backfillTask.value
        let primaryServed = try await primaryTask.value

        XCTAssertTrue(preemptTriggered.value, "主引擎抢占必须触发回填取消回调")
        XCTAssertEqual(backfillOutcome, .networkUnavailable)
        XCTAssertEqual(primaryServed.ticket, "ticket-primary-1")
        XCTAssertEqual(sharedProvider.maxConcurrentServes, 1, "主引擎与伴随回填绝不能并发重叠 serve")
        let events = sharedProvider.events
        let backfillPauseIdx = try XCTUnwrap(events.firstIndex(of: "backfill_pause"), "events=\(events)")
        let primaryEnterIdx = try XCTUnwrap(events.firstIndex(of: "primary_serve_enter"), "events=\(events)")
        XCTAssertLessThan(backfillPauseIdx, primaryEnterIdx, "主引擎必须在回填完成 pause 后才开始 serve（events=\(events)）")
        primaryProvider.pause(primaryServed)

        // 2. activeTask 代次保护：旧任务在取消后的异步收尾期间启动新任务，旧任务退出不得把新 activeTask 抹为 nil。
        final class TwoSlotUploader: CompanionClipUploading, @unchecked Sendable {
            private let lock = NSLock()
            private var callIndex = 0
            private let entered1Cont: AsyncStream<Void>.Continuation
            let entered1: AsyncStream<Void>
            private let entered2Cont: AsyncStream<Void>.Continuation
            let entered2: AsyncStream<Void>
            private let release1Sem = DispatchSemaphore(value: 0)
            private let release2Sem = DispatchSemaphore(value: 0)

            init() {
                var c1: AsyncStream<Void>.Continuation!
                self.entered1 = AsyncStream<Void> { c1 = $0 }
                self.entered1Cont = c1
                var c2: AsyncStream<Void>.Continuation!
                self.entered2 = AsyncStream<Void> { c2 = $0 }
                self.entered2Cont = c2
            }

            func release1() { release1Sem.signal() }
            func release2() { release2Sem.signal() }

            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                let idx = lock.withLock { () -> Int in
                    callIndex += 1
                    return callIndex
                }
                if idx == 1 {
                    entered1Cont.yield(); entered1Cont.finish()
                    await Task.detached(priority: .userInitiated) { self.release1Sem.wait() }.value
                    return .networkUnavailable
                } else {
                    entered2Cont.yield(); entered2Cont.finish()
                    await Task.detached(priority: .userInitiated) { self.release2Sem.wait() }.value
                    return .uploaded
                }
            }
        }

        final class StaticMovSource: OriginalResourceSource, @unchecked Sendable {
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                .resource(OriginalResourceInfo(
                    assetId: assetId, originalFilename: "IMG_GEN.MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie", resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("GEN_MOV".utf8)))
            }
        }

        let genStore = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("gen-db", isDirectory: true), logger: NoopLogger())
        defer { genStore.close() }
        let genHash = String(repeating: "d4", count: 32)
        _ = try genStore.upsertCompanionOrder(NewCompanionOrder(mediaId: "gen-asset", primaryHash: genHash, pairingId: "pair-gen"))
        let twoSlot = TwoSlotUploader()
        let genCoord = LivePhotoBackfillCoordinator(
            store: genStore,
            fetcher: OriginalFetcher(source: StaticMovSource(), tempRoot: tmpDir.appendingPathComponent("gen-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: twoSlot,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg,
                    wifiOnly: true, onUnmetered: true, batteryLow: false, hasPhotoAccess: true
                )
            },
            logger: NoopLogger()
        )

        let run1 = Task { await genCoord.runIfAllowed(isForeground: true) }
        try await awaitBoundedEvent(
            stream: twoSlot.entered1,
            message: "第一批未按时进入 uploader 槽位 1",
            onTimeout: {
                run1.cancel()
                twoSlot.release1()
            }
        )
        await genCoord.cancelForUserStop()
        // 旧任务 #1 尚在异步收尾，此时恢复并启动新任务 #2：#2 会先等待 #1 的退出屏障，随后接手同一订单。
        let run2 = Task { await genCoord.runIfAllowed(isForeground: true) }
        // 先放行旧任务 #1：#1 退出时因代次不匹配绝不把新任务 #2 的 activeTask 抹为 nil，
        // 且新任务 #2 随后进入槽位 2 继续完成订单。
        twoSlot.release1()
        _ = await run1.value
        try await awaitBoundedEvent(
            stream: twoSlot.entered2,
            message: "第二批未按时进入 uploader 槽位 2",
            onTimeout: {
                run2.cancel()
                twoSlot.release2()
            }
        )
        let stillActive = await genCoord.hasActiveTask
        XCTAssertTrue(stillActive, "旧任务退出时因代次不匹配，绝不能把新任务的 activeTask 清零")

        twoSlot.release2()
        let res2 = await run2.value
        XCTAssertEqual(res2, .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0))
        let clearedAfterRun2 = await genCoord.hasActiveTask
        XCTAssertFalse(clearedAfterRun2)
    }

    /// CodeRabbit 追评 4784441368 & J-E6：先用门闩确认旧分片已建立缓存保护，再让滑窗读取与 close() 并发交错，
    /// 验证桶 3 保护计数严格归零且允许 LRU 淘汰。
    func test_bucket_cached_video_range_reader_concurrent_window_eviction_and_close_never_leaks_protection() async throws {
        let segSize = 16 * 1024
        let segCount = 8
        let hash = String(repeating: "8f", count: 32)
        var payload = Data()
        for idx in 0..<segCount {
            payload.append(Data(repeating: UInt8(idx + 1), count: segSize))
        }

        let cache = ThreeBucketCache(
            cachesRoot: tmpDir.appendingPathComponent("lock-race-b3", isDirectory: true),
            quota: ThreeBucketQuota(
                totalBytes: Int64(segSize * 6),
                thumb256Bytes: Int64(segSize),
                large1440Bytes: Int64(segSize),
                videoSegmentsBytes: Int64(segSize * 4)
            ),
            availableBytes: { 10 * 1024 * 1024 * 1024 }
        )
        var evictionReadEnteredCont: AsyncStream<Void>.Continuation!
        let evictionReadEntered = AsyncStream<Void> { evictionReadEnteredCont = $0 }
        let evictionReadContinuation = evictionReadEnteredCont!
        let opener = SpyRemoteVideoRangeStreamOpener(payload: payload) { offset in
            if offset >= UInt64(segSize * 2) {
                evictionReadContinuation.yield()
                evictionReadContinuation.finish()
            }
        }
        let handle = try await opener.openStream(hash: hash, declaredSize: Int64(payload.count))
        let reader = BucketCachedVideoRangeReader(
            videoHash: hash,
            handle: handle,
            cache: cache,
            segmentSize: segSize,
            maxProtectedBytes: Int64(segSize * 2)
        )

        // 先顺序读入前 2 个分片并硬断言两者均已落盘且建立缓存保护，绝不允许 close() 抢在任何读取之前使测试空转通过。
        let seg0 = try await reader.readRange(offset: 0, length: segSize)
        let seg1 = try await reader.readRange(offset: Int64(segSize), length: segSize)
        XCTAssertEqual(seg0, Data(repeating: 1, count: segSize))
        XCTAssertEqual(seg1, Data(repeating: 2, count: segSize))
        XCTAssertTrue(cache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 0)))
        XCTAssertTrue(cache.isProtected(key: VideoSegmentCacheKey.key(for: hash, segmentIndex: 1)))

        // 再启动触发滑窗淘汰的并发读取，用有界门闩先确认淘汰读取已进入底层流再交错调用 reader.close()。
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 2..<segCount {
                group.addTask {
                    _ = try? await reader.readRange(offset: Int64(idx * segSize), length: segSize)
                }
            }
            try await awaitBoundedEvent(
                stream: evictionReadEntered,
                message: "触发滑窗淘汰的分片读取未按时进入底层流",
                onTimeout: { reader.close() }
            )
            reader.close()
            try await group.waitForAll()
        }
        reader.close()

        for idx in 0..<segCount {
            let key = VideoSegmentCacheKey.key(for: hash, segmentIndex: Int64(idx))
            XCTAssertFalse(cache.isProtected(key: key), "并发出窗与 close 交错后分片 \(idx) 不得残留保护计数")
        }
        // 反证验证：写入新的无关分片填满桶 3 配额，之前视频的旧分片必须能被 LRU 顺利淘汰。
        let otherHash = String(repeating: "9a", count: 32)
        for idx in 0..<4 {
            let key = VideoSegmentCacheKey.key(for: otherHash, segmentIndex: Int64(idx))
            XCTAssertTrue(cache.write(bucket: .videoSegments, key: key, data: Data(repeating: 0xAA, count: segSize)))
        }
        XCTAssertLessThanOrEqual(cache.usedBytes(for: .videoSegments), Int64(segSize * 4))
        for idx in 0..<segCount {
            let oldKey = VideoSegmentCacheKey.key(for: hash, segmentIndex: Int64(idx))
            XCTAssertNil(cache.existingFileURL(bucket: .videoSegments, key: oldKey), "解除保护后的旧分片必须可被 LRU 淘汰")
        }
    }

    /// CodeRabbit 追评 4784446310 & 4784472937：
    /// 用忠实复刻 Rust `VideoRangeStream::read_range` 抢占语义的替身直接包裹在生产 `FfiVideoRangeStreamHandle` 中：
    /// 1) 并发读取两个未缓存分片时底层原始并发度严格 <= 1、0 抢占、两者均成功；
    /// 2) 取消排队中的读取不会中断正在执行的读取；
    /// 3) 取消正在执行的读取后，后续排队读取仍在同一条流上正常完成。
    func test_ffi_video_range_stream_handle_serializes_preemptive_raw_stream_and_isolates_queued_cancel() async throws {
        final class FaithfulPreemptiveRawStream: RawVideoRangeStream, @unchecked Sendable {
            let payload: Data
            private let lock = NSLock()
            private var activeToken: RangeReadToken?
            private var inFlight = 0
            private var _maxConcurrency = 0
            private var _preemptedCount = 0
            private var _activeCancelledCount = 0
            private var _readCount = 0
            private var gateForOffset: [UInt64: (entered: AsyncStream<Void>.Continuation, release: DispatchSemaphore)] = [:]

            init(payload: Data) { self.payload = payload }

            var maxConcurrency: Int { lock.withLock { _maxConcurrency } }
            var preemptedCount: Int { lock.withLock { _preemptedCount } }
            var activeCancelledCount: Int { lock.withLock { _activeCancelledCount } }
            var readCount: Int { lock.withLock { _readCount } }

            func armGate(forOffset offset: UInt64) -> (entered: AsyncStream<Void>, release: DispatchSemaphore) {
                var cont: AsyncStream<Void>.Continuation!
                let stream = AsyncStream<Void> { cont = $0 }
                let sem = DispatchSemaphore(value: 0)
                lock.withLock { gateForOffset[offset] = (cont, sem) }
                return (stream, sem)
            }

            func totalSize() -> UInt64 { UInt64(payload.count) }

            func readRange(offset: UInt64, len: UInt64, token: RangeReadToken) throws -> Data {
                let gate: (entered: AsyncStream<Void>.Continuation, release: DispatchSemaphore)? = lock.withLock {
                    _readCount += 1
                    // 忠实复刻 Rust crates/transport/src/video_stream.rs:456-463 抢占行为：
                    // 若存在重叠在飞读取，立即取消先发读取的 token。
                    if let prior = activeToken {
                        _preemptedCount += 1
                        prior.cancel()
                    }
                    activeToken = token
                    inFlight += 1
                    _maxConcurrency = max(_maxConcurrency, inFlight)
                    return gateForOffset.removeValue(forKey: offset)
                }
                defer {
                    token.unbind()
                    lock.withLock {
                        inFlight -= 1
                        if activeToken === token { activeToken = nil }
                    }
                }
                if let gate {
                    gate.entered.yield()
                    gate.entered.finish()
                    let cancelledEarly = !token.bind {
                        gate.release.signal()
                    }
                    if cancelledEarly {
                        lock.withLock { _activeCancelledCount += 1 }
                        throw CancellationError()
                    }
                    gate.release.wait()
                }
                if token.isCancelled {
                    lock.withLock { _activeCancelledCount += 1 }
                    throw CancellationError()
                }
                let start = Int(offset)
                let end = min(start + Int(len), payload.count)
                return payload.subdata(in: start..<end)
            }

            func shutdown() {}
        }

        let segSize = 16 * 1024
        var payload = Data()
        for idx in 0..<4 {
            payload.append(Data(repeating: UInt8(idx + 1), count: segSize))
        }
        final class EnqueuedSignalSequence: @unchecked Sendable {
            private let lock = NSLock()
            private var continuations: [AsyncStream<Void>.Continuation] = []
            let streams: [AsyncStream<Void>]
            private var cursor = 0

            init(count: Int) {
                var s: [AsyncStream<Void>] = []
                var c: [AsyncStream<Void>.Continuation] = []
                for _ in 0..<count {
                    var cont: AsyncStream<Void>.Continuation!
                    s.append(AsyncStream<Void> { cont = $0 })
                    c.append(cont)
                }
                self.streams = s
                self.continuations = c
            }

            func fireNext() {
                let cont: AsyncStream<Void>.Continuation? = lock.withLock {
                    guard cursor < continuations.count else { return nil }
                    let current = continuations[cursor]
                    cursor += 1
                    return current
                }
                cont?.yield()
                cont?.finish()
            }

            func finishAll() {
                let all = lock.withLock { continuations }
                for c in all { c.finish() }
            }
        }

        let enqueued = EnqueuedSignalSequence(count: 4)
        let raw = FaithfulPreemptiveRawStream(payload: payload)
        let handle = FfiVideoRangeStreamHandle(rawStream: raw, onEnqueued: { enqueued.fireNext() })
        defer {
            enqueued.finishAll()
            handle.shutdown()
        }

        // 1. 两个未缓存分片并发通过真实 FfiVideoRangeStreamHandle + BucketCachedVideoRangeReader 读取：
        //    底层并发度必须严格 <= 1，0 次抢占，两条均成功返回精确字节。
        let cache = ThreeBucketCache(
            cachesRoot: tmpDir.appendingPathComponent("ffi-fifo-b3", isDirectory: true),
            availableBytes: { 10 * 1024 * 1024 * 1024 }
        )
        let reader = BucketCachedVideoRangeReader(
            videoHash: String(repeating: "5c", count: 32),
            handle: handle,
            cache: cache,
            segmentSize: segSize
        )
        defer { reader.close() }

        let gate0 = raw.armGate(forOffset: 0)
        let t0 = Task { try await reader.readRange(offset: 0, length: segSize) }
        try await awaitBoundedEvent(
            stream: gate0.entered,
            message: "t0 未按时进入底层读取",
            onTimeout: {
                t0.cancel()
                gate0.release.signal()
            }
        )
        let t1 = Task { try await reader.readRange(offset: Int64(segSize), length: segSize) }
        try await awaitBoundedEvent(
            stream: enqueued.streams[0],
            message: "t1 未按时进入 FIFO 排队",
            onTimeout: {
                t0.cancel()
                t1.cancel()
                gate0.release.signal()
            }
        )
        gate0.release.signal()
        let (seg0Data, seg1Data) = try await (t0.value, t1.value)
        XCTAssertEqual(seg0Data, Data(repeating: 1, count: segSize))
        XCTAssertEqual(seg1Data, Data(repeating: 2, count: segSize))
        XCTAssertEqual(raw.maxConcurrency, 1, "FfiVideoRangeStreamHandle 必须将底层 FFI 并发度严格限制在 <= 1")
        XCTAssertEqual(raw.preemptedCount, 0, "串行调度后底层不得发生任何抢占取消")

        // 2. 取消排队中的读取不会中断正在执行的读取（验证 token.cancel 与 Task.cancel 两种路径对异步 FIFO 挂起队列均自足）。
        let gate2 = raw.armGate(forOffset: UInt64(segSize * 2))
        let tokActive = RangeReadToken()
        let tokQueued = RangeReadToken()
        let activeRead = Task {
            try await handle.readRangeAsync(offset: UInt64(segSize * 2), length: UInt64(segSize), token: tokActive)
        }
        try await awaitBoundedEvent(
            stream: gate2.entered,
            message: "activeRead 未按时进入底层读取",
            onTimeout: {
                tokActive.cancel()
                gate2.release.signal()
            }
        )
        let queuedRead = Task {
            try await handle.readRangeAsync(offset: UInt64(segSize * 3), length: UInt64(segSize), token: tokQueued)
        }
        try await awaitBoundedEvent(
            stream: enqueued.streams[1],
            message: "queuedRead 未按时进入 FIFO 排队",
            onTimeout: {
                tokActive.cancel()
                tokQueued.cancel()
                gate2.release.signal()
            }
        )
        tokQueued.cancel()
        do {
            _ = try await awaitBoundedValue(
                message: "被取消的排队请求未在期限内退出（疑似阻塞等待队首）",
                onTimeout: {
                    tokActive.cancel()
                    gate2.release.signal()
                },
                operation: { try await queuedRead.value }
            )
            XCTFail("被取消的排队请求必须抛出 CancellationError")
        } catch is CancellationError {
            // expected
        }

        // 2b. 直接取消调用方 Task（不手调 token.cancel()）：readRangeAsync 自身在排队阶段即须响应 Task 取消。
        let taskCancelToken = RangeReadToken()
        let taskCancelledQueuedRead = Task {
            try await handle.readRangeAsync(offset: UInt64(segSize * 3), length: UInt64(segSize), token: taskCancelToken)
        }
        try await awaitBoundedEvent(
            stream: enqueued.streams[2],
            message: "taskCancelledQueuedRead 未按时进入 FIFO 排队",
            onTimeout: {
                tokActive.cancel()
                taskCancelledQueuedRead.cancel()
                gate2.release.signal()
            }
        )
        taskCancelledQueuedRead.cancel()
        do {
            _ = try await awaitBoundedValue(
                message: "仅 Task.cancel() 排队请求未在期限内退出",
                onTimeout: {
                    tokActive.cancel()
                    taskCancelToken.cancel()
                    gate2.release.signal()
                },
                operation: { try await taskCancelledQueuedRead.value }
            )
            XCTFail("仅 Task.cancel() 的排队请求必须抛出 CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertTrue(taskCancelToken.isCancelled, "readRangeAsync 的 withTaskCancellationHandler 必须同步取消绑定 token")
        XCTAssertEqual(raw.activeCancelledCount, 0, "取消排队请求绝不能误杀正在执行的底层读取")
        gate2.release.signal()
        let activeBytes = try await activeRead.value
        XCTAssertEqual(activeBytes, Data(repeating: 3, count: segSize))

        // 3. 取消正在执行的读取后，后续排队读取仍在同一条流上正常完成。
        let gate3 = raw.armGate(forOffset: UInt64(segSize * 2))
        let tokRunning = RangeReadToken()
        let tokFollower = RangeReadToken()
        let runningRead = Task {
            try await handle.readRangeAsync(offset: UInt64(segSize * 2), length: UInt64(segSize), token: tokRunning)
        }
        try await awaitBoundedEvent(
            stream: gate3.entered,
            message: "runningRead 未按时进入底层读取",
            onTimeout: {
                tokRunning.cancel()
                gate3.release.signal()
            }
        )
        let followerRead = Task {
            try await handle.readRangeAsync(offset: UInt64(segSize * 3), length: UInt64(segSize), token: tokFollower)
        }
        try await awaitBoundedEvent(
            stream: enqueued.streams[3],
            message: "followerRead 未按时进入 FIFO 排队",
            onTimeout: {
                tokRunning.cancel()
                tokFollower.cancel()
                gate3.release.signal()
            }
        )
        tokRunning.cancel()
        do {
            _ = try await awaitBoundedValue(
                message: "被取消的在途请求未按时退出",
                onTimeout: { gate3.release.signal() },
                operation: { try await runningRead.value }
            )
            XCTFail("被取消的在途请求必须抛出 CancellationError")
        } catch is CancellationError {
            // expected
        }
        let followerBytes = try await followerRead.value
        XCTAssertEqual(followerBytes, Data(repeating: 4, count: segSize), "取消在途单次读取后，后续排队读取必须在同一流上正常完成")
        XCTAssertEqual(raw.maxConcurrency, 1)
        XCTAssertEqual(raw.preemptedCount, 0)
    }

    // MARK: - 11. PR #2279 终轮收口回归单测（6 项生产修复全覆盖）

    /// PRRT_kwDOTiNAK86_J-DZ & J-Dk & J-DE：
    /// 1) 回填租约唯一 token 隔离：A 取消等待 suspendFetch 期间 B 获槽，A 退出时 defer 绝不误清 B 的槽位；
    /// 2) 同一 tuple 重试必须等待旧 suspendFetch 完成后才发新 offer，不同订单与主引擎在本地 pause 后立即放行；
    /// 3) 主图在 acquireForPrimary 等待期间被取消时释放 primaryActive 且绝不调用原生 serve。
    func test_backfill_lease_token_isolation_per_tuple_suspend_barrier_and_primary_cancel_guard() async throws {
        let movURL = tmpDir.appendingPathComponent("token-suspend.mov")
        let movBytes = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("TOKEN_SUSPEND".utf8))
        try movBytes.write(to: movURL)
        let movHash = try FfiHasher().blake3Hex(ofFileAt: movURL)
        let primaryHash = String(repeating: "7a", count: 32)

        final class TokenImporter: CompanionBlobImporting, @unchecked Sendable {
            let hash: String
            let size: Int64
            init(hash: String, size: Int64) { self.hash = hash; self.size = size }
            func importCompanionFile(at url: URL, ownership: ImportOwnershipToken) async throws -> (handle: ImportHandle, sizeBytes: Int64) {
                (ImportHandle(contentHash: hash, importId: 1, revokeEpoch: ownership.expectedEpoch), size)
            }
            func releaseCompanionBlob(_ handle: ImportHandle) {}
        }

        final class SuspendBarrierDesktop: FlowDesktop, @unchecked Sendable {
            private let lock = NSLock()
            private var _events: [String] = []
            private var offerCalls = 0
            private let offer1EnteredCont: AsyncStream<Void>.Continuation
            let offer1Entered: AsyncStream<Void>
            private let suspendEnteredCont: AsyncStream<Void>.Continuation
            let suspendEntered: AsyncStream<Void>
            private let releaseSuspendCont: AsyncStream<Void>.Continuation
            private let releaseSuspendStream: AsyncStream<Void>

            init() {
                var o1: AsyncStream<Void>.Continuation!
                self.offer1Entered = AsyncStream<Void> { o1 = $0 }
                self.offer1EnteredCont = o1
                var s1: AsyncStream<Void>.Continuation!
                self.suspendEntered = AsyncStream<Void> { s1 = $0 }
                self.suspendEnteredCont = s1
                var r1: AsyncStream<Void>.Continuation!
                self.releaseSuspendStream = AsyncStream<Void> { r1 = $0 }
                self.releaseSuspendCont = r1
            }

            var events: [String] { lock.withLock { _events } }
            func releaseSuspend() {
                releaseSuspendCont.yield()
                releaseSuspendCont.finish()
            }

            func hello() async throws -> Hello {
                Hello(protoVer: ProtoVersion.current, capabilities: [Capabilities.livephoto], deviceName: "Mac", pairingId: "pair-tok")
            }

            func offer(_ request: FlowFetchRequest) async throws -> FlowStatusReply {
                let n = lock.withLock { () -> Int in
                    offerCalls += 1
                    _events.append("offer:\(request.leaseToken)")
                    return offerCalls
                }
                if n == 1 {
                    offer1EnteredCont.yield(); offer1EnteredCont.finish()
                    return FlowStatusReply(state: "active", receipt: nil, taskRunning: true)
                }
                return FlowStatusReply(
                    state: "completed",
                    receipt: FlowCompletionReceipt(
                        queueSequence: request.queueSequence,
                        receiptId: "rcpt-\(n)",
                        pairingId: request.pairingId,
                        leaseToken: request.leaseToken,
                        contentHash: request.contentHash
                    ),
                    taskRunning: false
                )
            }

            func status(_ tuple: FlowTupleRef) async throws -> FlowStatusReply {
                try Task.checkCancellation()
                return FlowStatusReply(state: "active", receipt: nil, taskRunning: true)
            }

            func suspendFetch(_ tuple: FlowTupleRef) async throws {
                lock.withLock { _events.append("suspend_start:\(tuple.leaseToken)") }
                suspendEnteredCont.yield(); suspendEnteredCont.finish()
                for await _ in releaseSuspendStream { break }
                lock.withLock { _events.append("suspend_done:\(tuple.leaseToken)") }
            }

            func cancelTuple(_ tuple: FlowTupleRef) async throws {}
            func auditSubmit(_ events: [FlowAuditEvent]) async throws -> FlowAuditAccepted { FlowAuditAccepted(eventIds: []) }
            func presence(_ query: BackupPresenceQuery) async throws -> BackupMissing { BackupMissing(hashes: []) }
        }

        final class CountingProvider: BlobProvider, @unchecked Sendable {
            private let lock = NSLock()
            var serveCalls = 0
            func beginServeReservation() -> UInt64 { 1 }
            func cancelServeReservation(_ reservationId: UInt64) {}
            func serve(_ lease: ProviderLease, reservationId: UInt64) async throws -> ServedProviderLease {
                let gen = lock.withLock { () -> UInt64 in serveCalls += 1; return UInt64(serveCalls) }
                return ServedProviderLease(lease: lease, ticket: "ticket-\(lease.leaseToken)", leaseGen: gen)
            }
            func transferStatus(for served: ServedProviderLease) -> PPassCore.TransferStatus { .noLease }
            func pause(_ served: ServedProviderLease) {}
            func releaseRetention(_ served: ServedProviderLease) {}
        }

        // A. 直接验证 ProviderLeaseCoordinator 唯一 token 隔离：旧 tokenA 重复 release 绝不释放新 holder B。
        let coord = ProviderLeaseCoordinator()
        let tokenA = try XCTUnwrap(coord.tryAcquireForBackfill())
        coord.releaseBackfill(tokenA)
        let tokenB = try XCTUnwrap(coord.tryAcquireForBackfill())
        XCTAssertNotEqual(tokenA, tokenB)
        coord.releaseBackfill(tokenA)
        XCTAssertTrue(coord.hasActiveBackfillHolder, "旧 tokenA 二次释放绝不能清除新持有者 tokenB 的槽位")
        // 同时验证主图等待期间被取消：先通过 setOnPrimaryPreempt 确认主图已进入等待状态，再取消并释放回填，
        // 确认主图绝不调用 inner.serve 且释放 primaryActive。
        let primaryInner = CountingProvider()
        let primaryCoordinated = PrimaryCoordinatedBlobProvider(inner: primaryInner, coordinator: coord)
        var primaryWaitingCont: AsyncStream<Void>.Continuation!
        let primaryWaiting = AsyncStream<Void> { primaryWaitingCont = $0 }
        let primaryWaitingContinuation = primaryWaitingCont!
        coord.setOnPrimaryPreempt {
            primaryWaitingContinuation.yield()
            primaryWaitingContinuation.finish()
        }
        let cancelledPrimary = Task {
            try await primaryCoordinated.serve(
                ProviderLease(orderId: 9, leaseToken: "p-9", contentHash: primaryHash),
                reservationId: primaryCoordinated.beginServeReservation()
            )
        }
        try await awaitBoundedEvent(
            stream: primaryWaiting,
            message: "主图 serve 未按时进入 acquireForPrimary 等待状态",
            onTimeout: {
                cancelledPrimary.cancel()
                coord.releaseBackfill(tokenB)
            }
        )
        cancelledPrimary.cancel()
        coord.releaseBackfill(tokenB)
        do {
            _ = try await cancelledPrimary.value
            XCTFail("已取消的主图 serve 必须抛 CancellationError")
        } catch is CancellationError {
            // expected
        }
        coord.setOnPrimaryPreempt {}
        XCTAssertEqual(primaryInner.serveCalls, 0, "已取消的主图请求绝不能调用原生 serve")
        XCTAssertFalse(coord.isPrimaryPreempting, "取消异常必须清理 primaryActive")

        // B. 同一订单取消后 suspendFetch 在途期间：
        //    - 不同订单（order 2）立刻可用且不被阻塞；
        //    - 同一订单（order 1）重试必须等待 suspendFetch 完成后才发新 offer。
        var awaitingSuspendCont: AsyncStream<Void>.Continuation!
        let awaitingSuspend = AsyncStream<Void> { awaitingSuspendCont = $0 }
        let awaitingSuspendContinuation = awaitingSuspendCont!
        let desktop = SuspendBarrierDesktop()
        let provider = CountingProvider()
        let uploader = FlowCompanionClipUploader(
            importer: TokenImporter(hash: movHash, size: Int64(movBytes.count)),
            blobProvider: provider,
            desktop: desktop,
            currentPairingId: { "pair-tok" },
            leaseCoordinator: coord,
            pollIntervalMs: 10,
            noProgressTimeoutMs: 60_000,
            sleepMs: { _ in try await Task.sleep(nanoseconds: 60_000_000_000) },
            onAwaitingPendingSuspend: {
                awaitingSuspendContinuation.yield()
                awaitingSuspendContinuation.finish()
            }
        )
        let order1 = CompanionOrder(
            id: 1, mediaId: "m1", primaryHash: primaryHash, companionHash: nil,
            state: .uploading, attempts: 0, pairingId: "pair-tok", createdAtMs: 1, updatedAtMs: 1
        )
        let order2 = CompanionOrder(
            id: 2, mediaId: "m2", primaryHash: primaryHash, companionHash: nil,
            state: .uploading, attempts: 0, pairingId: "pair-tok", createdAtMs: 1, updatedAtMs: 1
        )
        let meta = CompanionUploadMetadata(fileName: "IMG_1.MOV", sizeBytes: Int64(movBytes.count))

        let taskA = Task { await uploader.uploadCompanionClip(order: order1, fileURL: movURL, companionHash: movHash, metadata: meta) }
        defer {
            desktop.releaseSuspend()
            taskA.cancel()
        }
        try await awaitBoundedEvent(
            stream: desktop.offer1Entered,
            message: "order1 初次 offer 未进入",
            onTimeout: { taskA.cancel(); desktop.releaseSuspend() }
        )
        taskA.cancel()
        try await awaitBoundedEvent(
            stream: desktop.suspendEntered,
            message: "order1 suspendFetch 未进入",
            onTimeout: { desktop.releaseSuspend() }
        )

        // order1 的 suspendFetch 尚在途：order2 必须立刻成功完成而不被阻塞！
        let outcome2 = try await awaitBoundedValue(
            message: "不同订单 order2 不得被 order1 的 suspendFetch 阻塞",
            onTimeout: { desktop.releaseSuspend() },
            operation: { await uploader.uploadCompanionClip(order: order2, fileURL: movURL, companionHash: movHash, metadata: meta) }
        )
        XCTAssertEqual(outcome2, .uploaded)

        // 启动同一订单 order1 的重试：必须先确认 retryTask1 已抵达 waitForPendingSuspend 等待点且未发第二次 offer，
        // 再放行旧 suspendFetch；若去掉 waitForPendingSuspend 屏障，本门闩将必然超时/提前出现第二次 offer 而标红。
        let retryTask1 = Task { await uploader.uploadCompanionClip(order: order1, fileURL: movURL, companionHash: movHash, metadata: meta) }
        try await awaitBoundedEvent(
            stream: awaitingSuspend,
            message: "order1 重试未按时抵达 waitForPendingSuspend 等待点",
            onTimeout: {
                retryTask1.cancel()
                desktop.releaseSuspend()
            }
        )
        XCTAssertEqual(
            desktop.events.filter { $0 == "offer:companion-1" }.count,
            1,
            "放行旧 suspendFetch 前绝不能对同一 tuple 发出第二次 offer"
        )
        desktop.releaseSuspend()
        let outcomeA = await taskA.value
        let outcomeRetry1 = await retryTask1.value
        XCTAssertEqual(outcomeA, .networkUnavailable)
        XCTAssertEqual(outcomeRetry1, .uploaded)
        let ev = desktop.events
        let suspendDoneIdx = try XCTUnwrap(ev.firstIndex(of: "suspend_done:companion-1"), "events=\(ev)")
        let secondOffer1Idx = try XCTUnwrap(ev.lastIndex(of: "offer:companion-1"), "events=\(ev)")
        XCTAssertLessThan(suspendDoneIdx, secondOffer1Idx, "同一 tuple 重试 offer 必须等待旧 suspendFetch 完成（events=\(ev)）")
    }

    /// PRRT_kwDOTiNAK86_J-Dq：旧取消批次在 MOV 提取结束后退回时，绝不把新批次已重新认领并正在 .uploading 的订单抹回 .pending。
    func test2508CompanionReadErrorAndIndependentRefresh() async throws {
        let store = try SQLiteOrderStore(directory: tmpDir)
        defer { store.close() }
        let model = LiveEngineModel()
        let history = LockedArray<[CompanionOrder]>()
        await model.setRefresh {
            do { history.append(try store.companionOrders(inStates: Set(CompanionOrderState.allCases))) }
            catch { XCTFail("\(error)") }
        }
        let coordinator = makeSyncCoordinator(store: store, uploader: SyncClipUploader(), model: model)
        let bad = try syncClip("unreadable", store: store)
        let good = try syncClip("ok", store: store)
        _ = await coordinator.runIfAllowed(isForeground: true)
        let reopened = try SQLiteOrderStore(directory: tmpDir)
        defer { reopened.close() }
        XCTAssertEqual(try reopened.companionOrder(bad.id)?.lastError, .read)
        XCTAssertEqual(try reopened.companionOrder(good.id)?.state, .confirmed)
        let snapshots = history.values
        for (clip, terminal) in [(bad, CompanionOrderState.failed), (good, .confirmed)] {
            let rows = snapshots.compactMap { $0.first { $0.id == clip.id } }
            XCTAssertTrue(rows.contains { $0.state == .uploading })
            XCTAssertEqual(rows.last?.state, terminal)
        }
    }

    func test2508CompanionRetryWaitsForBatchAndRevalidatesIdentity() async throws {
        for mode in ["normal", "callerCancel", "userStop", "replaced", "duplicate"] {
            let store = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent(mode))
            defer { store.close() }
            let uploader = SyncClipUploader()
            let coordinator = makeSyncCoordinator(store: store, uploader: uploader, model: LiveEngineModel())
            _ = try syncClip("blocking", store: store)
            let running = Task { await coordinator.runIfAllowed(isForeground: true) }
            try await awaitBoundedEvent(stream: uploader.started.stream, message: "未进入首批", onTimeout: { uploader.release.continuation.finish() })
            let retry = try syncClip("retry", store: store)
            let other = try syncClip("other", store: store)
            let primaryId = try XCTUnwrap(store.currentForMedia(retry.mediaId)?.id)
            uploader.arm.set(true)
            let queued = Task { await coordinator.runIfAllowed(isForeground: true, retryOnly: retry.id, expectedPrimaryId: primaryId) }
            try await awaitBoundedEvent(stream: uploader.joined.stream, message: "单条意图未到达", onTimeout: { uploader.release.continuation.finish() })
            switch mode {
            case "callerCancel": queued.cancel()
            case "userStop": await coordinator.cancelForUserStop()
            case "replaced":
                try store.insert(NewOrder(mediaId: retry.mediaId, sourceVersion: "v2", bucketId: "cam", contentHash: retry.primaryHash,
                                          state: .confirmed, pairingId: retry.pairingId))
            case "duplicate":
                let duplicate = Task { await coordinator.runIfAllowed(isForeground: true, retryOnly: retry.id, expectedPrimaryId: primaryId) }
                try await awaitBoundedEvent(stream: uploader.joined.stream, message: "重复意图未到达", onTimeout: { uploader.release.continuation.finish() })
                uploader.release.continuation.finish()
                _ = await duplicate.value
            default: break
            }
            uploader.release.continuation.finish()
            _ = await running.value
            _ = await queued.value
            let expected = mode == "normal" || mode == "duplicate"
            XCTAssertEqual(uploader.uploads.values, expected ? ["blocking", "retry"] : ["blocking"], mode)
            XCTAssertEqual(try store.companionOrder(retry.id)?.state, expected ? .confirmed : .pending, mode)
            XCTAssertEqual(try store.companionOrder(other.id)?.state, .pending, mode)
        }
    }

    private func syncClip(_ name: String, store: SQLiteOrderStore) throws -> CompanionOrder {
        try store.insert(NewOrder(mediaId: name, sourceVersion: "v1", bucketId: "cam", contentHash: name,
                                  state: .confirmed, pairingId: "pair"))
        return try store.upsertCompanionOrder(NewCompanionOrder(mediaId: name, primaryHash: name, pairingId: "pair"))
    }

    private final class SyncClipUploader: CompanionClipUploading, @unchecked Sendable {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let joined = AsyncStream<Void>.makeStream()
        let arm = LockedBool(false)
        let uploads = LockedArray<String>()
        func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
            uploads.append(order.mediaId)
            if order.mediaId == "blocking" {
                started.continuation.yield()
                for await _ in release.stream { break }
            }
            return Task.isCancelled ? .networkUnavailable : .uploaded
        }
    }

    private func makeSyncCoordinator(store: SQLiteOrderStore, uploader: SyncClipUploader, model: LiveEngineModel) -> LivePhotoBackfillCoordinator {
        final class Source: OriginalResourceSource, @unchecked Sendable {
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                if assetId == "unreadable" { throw OriginalFetchFailure.unavailable(reason: "private details") }
                return .resource(OriginalResourceInfo(assetId: assetId, originalFilename: "test.MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie", resourceType: .pairedVideo))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void,
                            chunk: @escaping (Data) throws -> Void) async throws { try chunk(Data("ftypqt  mov".utf8)) }
        }
        return LivePhotoBackfillCoordinator(store: store,
            fetcher: OriginalFetcher(source: Source(), tempRoot: tmpDir.appendingPathComponent("sync-tmp")),
            hasher: FfiHasher(), uploader: uploader, conditions: { fg in
                if uploader.arm.value { uploader.joined.continuation.yield() }
                return LivePhotoBackfillConditions(paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg, wifiOnly: true, onUnmetered: true,
                    batteryLow: false, hasPhotoAccess: true)
            }, currentPairingId: { "pair" }, onOrdersChanged: { await model.triggerEngineRefresh() }, logger: NoopLogger())
    }

    func test_backfill_cancelled_batch_exit_barrier_never_reverts_new_batch_uploading_order() async throws {
        final class ControlledMovSource: OriginalResourceSource, @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            private let entered1Cont: AsyncStream<Void>.Continuation
            let entered1: AsyncStream<Void>
            private let release1Cont: AsyncStream<Void>.Continuation
            private let release1Stream: AsyncStream<Void>

            init() {
                var c1: AsyncStream<Void>.Continuation!
                self.entered1 = AsyncStream<Void> { c1 = $0 }
                self.entered1Cont = c1
                var r1: AsyncStream<Void>.Continuation!
                self.release1Stream = AsyncStream<Void> { r1 = $0 }
                self.release1Cont = r1
            }

            func release1() {
                release1Cont.yield()
                release1Cont.finish()
            }

            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                .resource(OriginalResourceInfo(
                    assetId: assetId, originalFilename: "IMG_BARRIER.MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie", resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                let n = lock.withLock { () -> Int in
                    callCount += 1
                    return callCount
                }
                if n == 1 {
                    entered1Cont.yield(); entered1Cont.finish()
                    for await _ in release1Stream { break }
                    throw CancellationError()
                }
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("BARRIER_MOV".utf8)))
            }
        }

        final class InstantUploader: CompanionClipUploading, @unchecked Sendable {
            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                .uploaded
            }
        }

        let store = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("barrier-db", isDirectory: true), logger: NoopLogger())
        defer { store.close() }
        let hash = String(repeating: "6b", count: 32)
        _ = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "barrier-asset", primaryHash: hash, pairingId: "pair-bar"))
        let source = ControlledMovSource()
        let coord = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: OriginalFetcher(source: source, tempRoot: tmpDir.appendingPathComponent("barrier-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: InstantUploader(),
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg,
                    wifiOnly: true, onUnmetered: true, batteryLow: false, hasPhotoAccess: true
                )
            },
            logger: NoopLogger()
        )

        let batchA = Task { await coord.runIfAllowed(isForeground: true) }
        try await awaitBoundedEvent(
            stream: source.entered1,
            message: "批次 A 未按时进入 MOV 提取",
            onTimeout: { batchA.cancel(); source.release1() }
        )
        await coord.cancelForUserStop()
        // 立刻启动批次 B：B 等待 A 的退出屏障，随后安全接手并完成订单确认。
        let batchB = Task { await coord.runIfAllowed(isForeground: true) }
        source.release1()
        _ = await batchA.value
        let resB = await batchB.value
        XCTAssertEqual(resB, .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0))
        XCTAssertEqual(try store.companionOrder(mediaId: "barrier-asset", primaryHash: hash)?.state, .confirmed)
    }

    /// PRRT_kwDOTiNAK86_J-Dw & J-D5：离线状态下本机已有宿主原图时，offset > 0 嵌入式动图优先走 localOriginals 切片并原子写入桶 2。
    func test_embedded_motion_photo_uses_local_original_when_offline_and_atomically_replaces_bucket2() async throws {
        LiveTimeline.clearShareDir()
        let hash = String(repeating: "3e", count: 32)
        let stillPrefix = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0x31, count: 4096 - 4)
        let clipPayload = Data([0x00, 0x00, 0x00, 0x18] + Array("ftypmp42".utf8)) + Data(repeating: 0x6C, count: 2048 - 12)
        let fullHostBytes = stillPrefix + clipPayload

        let cache = ThreeBucketCache(cachesRoot: tmpDir.appendingPathComponent("local-motion-b2", isDirectory: true), availableBytes: { 10 * 1024 * 1024 * 1024 })
        let localStore = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("local-motion-db", isDirectory: true), logger: NoopLogger())
        defer { localStore.close() }
        _ = try localStore.insert(NewOrder(mediaId: "local-motion-1", sourceVersion: "v1", bucketId: "cam", contentHash: hash, state: .confirmed, pairingId: "pair-local"))
        let localSource = LocalFirstOriginals(
            reader: StubLocalOriginalReader(payloadByMediaId: ["local-motion-1": fullHostBytes]),
            loadIndex: { LocalSourceIndex.read(from: localStore) }
        )
        let rangeCalled = LockedCounter()
        let tl = LiveTimeline(
            client: { nil }, // 桌面离线
            myNodeId: { nil },
            fetchBlob: { _, _, _ in throw LiveTimeline.Failure.notPaired },
            logger: OSLogger(),
            localOriginals: localSource,
            diskCache: cache,
            fetchRange: { _, _, _, _ in
                rangeCalled.increment()
                throw LiveTimeline.Failure.notPaired
            }
        )

        let item = TimelineItem(
            id: hash, takenAt: Date(), isVideo: false, width: 4032, height: 3024,
            bytes: Int64(fullHostBytes.count), isMine: true,
            motionClip: LivePhotoMotionClipRef(blobHash: hash, offset: Int64(stillPrefix.count), length: Int64(clipPayload.count), kind: "motion_photo")
        )
        let maybeClipURL = try await tl.motionClipFile(item)
        let clipURL = try XCTUnwrap(maybeClipURL)
        defer { LiveTimeline.discardShared(clipURL) }
        XCTAssertEqual(try Data(contentsOf: clipURL), clipPayload)
        XCTAssertEqual(rangeCalled.value, 0, "本机原图命中时绝不能先调远端 fetchRange 导致离线失败")
        let key = VideoSegmentCacheKey.motionClipKey(hash: hash, offset: Int64(stillPrefix.count), length: Int64(clipPayload.count), ext: "mp4")
        XCTAssertNotNil(cache.existingFileURL(bucket: .large1440, key: key), "本机切片后也应同步写入桶 2 缓存")

        // 2. 并发未命中 + replaceItemAt 原子覆盖验证：
        //    安排两个并发未命中请求同时进入 fetchRange；先放行第 1 个落盘桶 2，再在并发读者高频读桶 2 时放行第 2 个触发 replaceItemAt 覆盖，
        //    确认所有并发写/读全部成功且返回精确字节，零 ENOENT 中断。
        let hash2 = String(repeating: "3f", count: 32)
        let clipPayload2 = Data([0x00, 0x00, 0x00, 0x18] + Array("ftypmp42".utf8)) + Data(repeating: 0x7D, count: 2048 - 12)
        final class TwoMissRangeGate: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            private let firstEnteredCont: AsyncStream<Void>.Continuation
            let firstEntered: AsyncStream<Void>
            private let secondEnteredCont: AsyncStream<Void>.Continuation
            let secondEntered: AsyncStream<Void>
            private let releaseFirstSem = DispatchSemaphore(value: 0)
            private let releaseSecondSem = DispatchSemaphore(value: 0)

            init() {
                var c1: AsyncStream<Void>.Continuation!
                self.firstEntered = AsyncStream<Void> { c1 = $0 }
                self.firstEnteredCont = c1
                var c2: AsyncStream<Void>.Continuation!
                self.secondEntered = AsyncStream<Void> { c2 = $0 }
                self.secondEnteredCont = c2
            }

            var fetchCount: Int { lock.withLock { _count } }

            func enter() async {
                let idx = lock.withLock { () -> Int in
                    _count += 1
                    return _count
                }
                if idx == 1 {
                    firstEnteredCont.yield()
                    firstEnteredCont.finish()
                    await Task.detached(priority: .userInitiated) { self.releaseFirstSem.wait() }.value
                } else if idx == 2 {
                    secondEnteredCont.yield()
                    secondEnteredCont.finish()
                    await Task.detached(priority: .userInitiated) { self.releaseSecondSem.wait() }.value
                }
            }

            func releaseFirst() { releaseFirstSem.signal() }
            func releaseSecond() { releaseSecondSem.signal() }
        }

        let rangeGate = TwoMissRangeGate()
        let tlReplace = LiveTimeline(
            client: { nil },
            myNodeId: { nil },
            fetchBlob: { _, _, _ in throw LiveTimeline.Failure.notPaired },
            logger: OSLogger(),
            localOriginals: nil,
            diskCache: cache,
            fetchRange: { _, _, _, _ in
                await rangeGate.enter()
                return clipPayload2
            }
        )
        let item2 = TimelineItem(
            id: hash2, takenAt: Date(), isVideo: false, width: 4032, height: 3024,
            bytes: Int64(4096 + clipPayload2.count), isMine: false,
            motionClip: LivePhotoMotionClipRef(blobHash: hash2, offset: 4096, length: Int64(clipPayload2.count), kind: "motion_photo")
        )
        let missA = Task { try await tlReplace.motionClipFile(item2) }
        try await awaitBoundedEvent(
            stream: rangeGate.firstEntered,
            message: "第一个并发未命中请求 missA 未按时进入 fetchRange",
            onTimeout: {
                missA.cancel()
                rangeGate.releaseFirst()
            }
        )
        let missB = Task { try await tlReplace.motionClipFile(item2) }
        try await awaitBoundedEvent(
            stream: rangeGate.secondEntered,
            message: "第二个并发未命中请求 missB 未按时进入 fetchRange",
            onTimeout: {
                missA.cancel()
                missB.cancel()
                rangeGate.releaseFirst()
                rangeGate.releaseSecond()
            }
        )

        // 先放行 missA 首次落盘桶 2。
        rangeGate.releaseFirst()
        let maybeURLA = try await missA.value
        let urlA = try XCTUnwrap(maybeURLA)
        defer { LiveTimeline.discardShared(urlA) }
        XCTAssertEqual(try Data(contentsOf: urlA), clipPayload2)
        let key2 = VideoSegmentCacheKey.motionClipKey(hash: hash2, offset: 4096, length: Int64(clipPayload2.count), ext: "mp4")
        XCTAssertNotNil(cache.existingFileURL(bucket: .large1440, key: key2), "missA 完成后桶 2 必须已存在目标文件")

        // 并发读者读桶 2 的同时放行 missB，触发 writeBucket2Atomically 的 replaceItemAt 覆盖分支。
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let readURL = try await tlReplace.motionClipFile(item2)
                    let unwrapped = try XCTUnwrap(readURL)
                    defer { LiveTimeline.discardShared(unwrapped) }
                    XCTAssertEqual(try Data(contentsOf: unwrapped), clipPayload2)
                }
            }
            group.addTask {
                rangeGate.releaseSecond()
                let urlB = try await missB.value
                let unwrapped = try XCTUnwrap(urlB)
                defer { LiveTimeline.discardShared(unwrapped) }
                XCTAssertEqual(try Data(contentsOf: unwrapped), clipPayload2)
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(rangeGate.fetchCount, 2, "replaceItemAt 原子替换期间并发读者必须全部命中桶 2 缓存，零 ENOENT 回退远端")
        let cachedFinalURL = try XCTUnwrap(cache.existingFileURL(bucket: .large1440, key: key2))
        XCTAssertEqual(try Data(contentsOf: cachedFinalURL), clipPayload2)
    }

    /// 追评 4784929418 & PRRT_kwDOTiNAK86_J-EP：
    /// 1) LivePhotoPlaybackModel 取消加载期间立即重新 play()，旧任务迟到退出只清自身临时文件，绝不停掉新播放或清零新任务句柄；
    /// 2) InlineVideo.StreamPresentationSnapshot 保证切网恢复把同一会话的 url / asset / streamGeneration / resumeAtSeconds 一并传给 prepare。
    @MainActor
    func test_live_photo_playback_generation_isolation_and_inline_video_consistent_snapshot() async throws {
        LiveTimeline.clearShareDir()
        try FileManager.default.createDirectory(at: LiveTimeline.shareDir, withIntermediateDirectories: true)

        final class TwoPlayClipTimeline: TimelineSource, @unchecked Sendable {
            let url1: URL
            let url2: URL
            private let lock = NSLock()
            private var callCount = 0
            private let entered1Cont: AsyncStream<Void>.Continuation
            let entered1: AsyncStream<Void>
            private let release1Sem = DispatchSemaphore(value: 0)

            init(url1: URL, url2: URL) {
                self.url1 = url1
                self.url2 = url2
                var c1: AsyncStream<Void>.Continuation!
                self.entered1 = AsyncStream<Void> { c1 = $0 }
                self.entered1Cont = c1
            }

            func release1() { release1Sem.signal() }

            func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage { .init(items: [], nextCursor: nil) }
            func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { UIImage() }
            func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
            func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL { throw LiveTimeline.Failure.notPaired }
            func motionClipFile(_ item: TimelineItem) async throws -> URL? {
                let n = lock.withLock { () -> Int in
                    callCount += 1
                    return callCount
                }
                let data = Data([0x00, 0x00, 0x00, 0x18] + Array("ftypmp42".utf8))
                if n == 1 {
                    try data.write(to: url1)
                    entered1Cont.yield(); entered1Cont.finish()
                    await Task.detached(priority: .userInitiated) { self.release1Sem.wait() }.value
                    return url1
                } else {
                    try data.write(to: url2)
                    return url2
                }
            }
        }

        let hash = String(repeating: "4f", count: 32)
        let url1 = LiveTimeline.shareDir.appendingPathComponent("clip-gen-1.mp4")
        let url2 = LiveTimeline.shareDir.appendingPathComponent("clip-gen-2.mp4")
        let timeline = TwoPlayClipTimeline(url1: url1, url2: url2)
        let item = TimelineItem(
            id: hash, takenAt: Date(), isVideo: false, width: 1000, height: 1000, bytes: 2048, isMine: false,
            motionClip: LivePhotoMotionClipRef(blobHash: hash, offset: 512, length: 512, kind: "motion_photo")
        )
        let liveModel = LivePhotoPlaybackModel(item: item, timeline: timeline)

        // 1. 开始播放 #1 并卡在 motionClipFile，随后立即重新 play() 触发 #2 完成播放，最后放行迟到的 #1。
        let firstTask = Task { await liveModel.playAndWait(stillImage: nil, muted: true) }
        try await awaitBoundedEvent(
            stream: timeline.entered1,
            message: "首次播放未进入 motionClipFile",
            onTimeout: { firstTask.cancel(); timeline.release1() }
        )
        await liveModel.playAndWait(stillImage: nil, muted: true)
        XCTAssertEqual(liveModel.phase, .playingClip(url2), "第二次播放必须正常进入 playingClip(url2)")

        // 放行旧任务 #1：旧任务只清理自己的 url1，绝不能停掉新播放或删掉 url2。
        timeline.release1()
        await firstTask.value
        XCTAssertEqual(liveModel.phase, .playingClip(url2), "迟到旧任务绝不能调用 stop() 停掉新播放")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url1.path), "迟到旧任务必须清理自身临时副本 url1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url2.path), "新播放持有的临时副本 url2 必须完好存活")
        liveModel.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url2.path))

        // 2. InlineVideo.StreamPresentationSnapshot 一致性验证：切网恢复快照携带同一会话的新 url / asset / gen / resumeAtSeconds。
        let urlA = URL(string: "ppass-range://stream/net-a")!
        let urlB = URL(string: "ppass-range://stream/net-b")!
        let assetA = AVURLAsset(url: urlA)
        let assetB = AVURLAsset(url: urlB)
        let snap1 = InlineVideo.StreamPresentationSnapshot(
            url: urlA, asset: assetA, itemId: hash, active: true, streamGeneration: 1, resumeAtSeconds: nil
        )
        let snap2 = InlineVideo.StreamPresentationSnapshot(
            url: urlB, asset: assetB, itemId: hash, active: true, streamGeneration: 2, resumeAtSeconds: 25.0
        )
        XCTAssertNotEqual(snap1, snap2)
        let controller = InlineVideoPlayerController()
        InlineVideo.applyPresentation(snap1, to: controller)
        controller.toggleMute()
        XCTAssertFalse(controller.isMuted)

        InlineVideo.applyPresentation(snap2, to: controller)
        XCTAssertEqual(controller.lastSeekedSeconds, 25.0, "切网恢复快照必须将新会话的 resumeAtSeconds 传给 prepare")
        XCTAssertTrue((controller.player?.currentItem?.asset as? AVURLAsset) === assetB, "切网恢复快照必须将新会话的 AVURLAsset 传给播放器而非旧 asset")
        XCTAssertFalse(controller.isMuted, "同条视频切网恢复继续保留用户已开的静音状态")
    }

    /// 阻断 #1（CodeRabbit 4785448738 on 4783843618）：
    /// 真实 `offset == 0` iPhone Live Photo 通过 `LiveTimeline.original` + `LiveTimeline.motionClipFile` 合成期间快速取消并立即重播：
    /// - 每次 `LiveTimeline.original` 对非视频照片产出独立 `shareDir` 文件路径（`stillURL1 != stillURL2`）；
    /// - 旧代次取消清理只删除旧代次自己的 `localStillURL` / `localClipURL`，绝不误删新代次正在使用的静图文件；
    /// - 新代次合成与播放完整成功；最终 `stop()` 后 `shareDir` 零残留。
    @MainActor
    func test_live_photo_offset_zero_cancel_and_replay_isolates_still_files_and_cleans_share_dir() async throws {
        LiveTimeline.clearShareDir()
        let stillBytes = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0x41, count: 1024)
        let movBytes = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8)) + Data(repeating: 0x52, count: 1024)
        let stillHash = String(repeating: "8a", count: 32)
        let movHash = String(repeating: "8b", count: 32)

        struct TicketTransport: CtrlTransport {
            func call(method: String, paramsJSON: Data, timeoutMs: UInt64?) async throws -> Data {
                let req = try JSONDecoder().decode(BlobTicketRequest.self, from: paramsJSON)
                let result = try JSONValue.parse(Data(#"{"ticket":"\#(req.hash)"}"#.utf8))
                return try ProtoJSON.encode(Resp(id: "1", ok: true, result: result))
            }
        }

        final class GatedLivePhotoViewing: LivePhotoViewing, @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            private var _calls: [(still: URL, clip: URL)] = []
            private let entered1Cont: AsyncStream<Void>.Continuation
            let entered1: AsyncStream<Void>
            private let release1Sem = DispatchSemaphore(value: 0)
            let token1 = NSObject()
            let token2 = NSObject()

            init() {
                var c: AsyncStream<Void>.Continuation!
                self.entered1 = AsyncStream<Void> { c = $0 }
                self.entered1Cont = c
            }

            var calls: [(still: URL, clip: URL)] { lock.withLock { _calls } }
            func release1() { release1Sem.signal() }

            @MainActor
            func synthesizeLivePhoto(stillImageURL: URL, pairedVideoURL: URL, placeholderImage: UIImage?) async -> AnyObject? {
                let n = lock.withLock { () -> Int in
                    callCount += 1
                    _calls.append((still: stillImageURL, clip: pairedVideoURL))
                    return callCount
                }
                if n == 1 {
                    entered1Cont.yield()
                    entered1Cont.finish()
                    await Task.detached(priority: .userInitiated) { self.release1Sem.wait() }.value
                    return token1
                }
                return token2
            }

            @MainActor
            func makeLivePhotoView(livePhoto: AnyObject, muted: Bool, onEnded: @escaping () -> Void) -> AnyView {
                AnyView(Color.clear)
            }
        }

        let cache = ThreeBucketCache(
            cachesRoot: tmpDir.appendingPathComponent("offset-zero-replay-b2", isDirectory: true),
            availableBytes: { 10 * 1024 * 1024 * 1024 }
        )
        let fetchLock = NSLock()
        var stillFetchCount = 0
        let client = ProtoClient(transport: TicketTransport())
        let tl = LiveTimeline(
            client: { client },
            myNodeId: { nil },
            fetchBlob: { ticket, dest, progress in
                if ticket == stillHash {
                    fetchLock.withLock { stillFetchCount += 1 }
                }
                let data = ticket == stillHash ? stillBytes : movBytes
                try data.write(to: dest, options: .atomic)
                progress(UInt64(data.count))
                return ticket
            },
            logger: OSLogger(),
            localOriginals: nil,
            diskCache: cache
        )
        let item = TimelineItem(
            id: stillHash,
            takenAt: Date(),
            isVideo: false,
            width: 4032,
            height: 3024,
            bytes: Int64(stillBytes.count),
            isMine: false,
            motionClip: LivePhotoMotionClipRef(blobHash: movHash, offset: 0, length: Int64(movBytes.count), kind: "live_photo")
        )
        let viewing = GatedLivePhotoViewing()
        let liveModel = LivePhotoPlaybackModel(
            item: item,
            timeline: tl,
            livePhotoViewing: viewing,
            existingLocalOriginal: { target in
                try? FileManager.default.createDirectory(at: LiveTimeline.shareDir, withIntermediateDirectories: true)
                let stillCopy = LiveTimeline.shareDir.appendingPathComponent("still-\(UUID().uuidString).jpg")
                try? stillBytes.write(to: stillCopy, options: .atomic)
                return OriginalAssetLease(hash: target.id, fileURL: stillCopy, origin: .localLibrary) {
                    try? FileManager.default.removeItem(at: stillCopy)
                }
            }
        )

        // 1. 发起第 1 次真实 offset == 0 播放，卡在 synthesizeLivePhoto（已复用独立 shareDir 静图与桶 2 提取的 clipURL1，0 远端静图下载）。
        let play1 = Task { await liveModel.playAndWait(stillImage: nil, muted: true) }
        try await awaitBoundedEvent(
            stream: viewing.entered1,
            message: "第 1 次 offset == 0 Live Photo 播放未按时进入 synthesizeLivePhoto",
            onTimeout: {
                play1.cancel()
                viewing.release1()
            }
        )
        XCTAssertEqual(fetchLock.withLock { stillFetchCount }, 0, "INV-9：实况播放不得向远端下载静图")

        // 2. 取消第 1 次并立即重播第 2 次：独立静图租约 + motionClipFile + synthesizeLivePhoto。
        await liveModel.playAndWait(stillImage: nil, muted: true)
        XCTAssertEqual(liveModel.phase, .playingSynthesized, "第 2 次播放必须成功进入原生实况合成播放态")
        XCTAssertTrue(liveModel.synthesizedLivePhoto === viewing.token2)
        XCTAssertEqual(fetchLock.withLock { stillFetchCount }, 0, "INV-9：重播实况同样不得向远端下载静图")

        let recorded = viewing.calls
        XCTAssertEqual(recorded.count, 2)
        let stillURL1 = recorded[0].still
        let clipURL1 = recorded[0].clip
        let stillURL2 = recorded[1].still
        let clipURL2 = recorded[1].clip
        XCTAssertNotEqual(stillURL1, stillURL2, "LiveTimeline.original 对非视频照片每次必须产出独立 shareDir 文件名，防止跨代次互删")
        XCTAssertNotEqual(clipURL1, clipURL2)

        // 3. 放行旧代次退出触发 cleanupLocalIfUncommitted -> discardShared(stillURL1/clipURL1)：
        //    必须仅删旧代次文件，新代次静图与伴随视频文件必须完好存活且字节完整。
        viewing.release1()
        await play1.value
        XCTAssertEqual(liveModel.phase, .playingSynthesized, "旧代次退出绝不能中断新代次播放")
        XCTAssertTrue(liveModel.synthesizedLivePhoto === viewing.token2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stillURL1.path), "旧代次取消清理必须删除旧代次静图文件")
        XCTAssertFalse(FileManager.default.fileExists(atPath: clipURL1.path), "旧代次取消清理必须删除旧代次视频片段文件")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stillURL2.path), "新代次正在使用的静图文件绝不能被旧代次误删")
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipURL2.path), "新代次正在使用的视频片段文件绝不能被旧代次误删")
        XCTAssertEqual(try Data(contentsOf: stillURL2), stillBytes)
        XCTAssertEqual(try Data(contentsOf: clipURL2), movBytes)

        // 4. 最终关闭播放：shareDir 必须清理干净零残留。
        liveModel.stop()
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: LiveTimeline.shareDir.path)) ?? []
        XCTAssertEqual(leftovers, [], "关闭实况播放后 shareDir 必须完全清零无残留")
    }

    // MARK: - 6. #847 真机回归：readyToPlay 视频轨不可解码引导与静音按钮布局避让

    /// 复现 iPhone 17e（iOS 26）播放合法 MP4 容器内 VP9 / MPEG-2 视频时的真机行为：
    /// `AVPlayerItem` 进入 `.readyToPlay` 而非 `.failed`，控制器必须通过异步视频轨探测识别全部视频轨不可解码，
    /// 立即暂停播放并切入 `.unsupportedCodec` 引导态（含 `ios_video_unsupported_codec` 文案与「分享原文件」按钮）。
    @MainActor
    func test_ready_to_play_with_undecodable_video_tracks_pauses_and_enters_unsupported_codec_guidance() async throws {
        final class StaticCodecProbe: VideoTrackCodecProbing, @unchecked Sendable {
            let result: VideoTrackCodecSupport
            private let lock = NSLock()
            private var _probeCount = 0
            var probeCount: Int { lock.withLock { _probeCount } }
            init(_ result: VideoTrackCodecSupport) { self.result = result }
            func probeVideoTrackSupport(for asset: AVAsset) async throws -> VideoTrackCodecSupport {
                lock.withLock { _probeCount += 1 }
                return result
            }
        }

        let probe = StaticCodecProbe(.unsupported)
        let controller = InlineVideoPlayerController(trackCodecProbe: probe)
        let url = tmpDir.appendingPathComponent("vp9-in-mp4.mp4")
        try await Self.writeMinimalH264MP4(to: url)

        controller.prepare(url: url, asset: nil, itemId: "vp9-item", active: true)
        XCTAssertNil(controller.playbackFailure)
        let currentItem = try XCTUnwrap(controller.player?.currentItem)

        controller.handleItemStatusChange(.readyToPlay, for: currentItem)
        await controller.waitForPendingCodecProbe()

        XCTAssertEqual(probe.probeCount, 1)
        XCTAssertEqual(controller.playbackFailure, .unsupportedCodec, "视频轨全部不可解码时必须切入 unsupportedCodec 引导态")
        XCTAssertFalse(controller.isBuffering, "切入编码引导态后不得继续转圈")
        XCTAssertEqual(controller.player?.rate, 0, "检测到不可解码视频轨后必须立即暂停静音播放")
        XCTAssertEqual(controller.player?.timeControlStatus, .paused)

        let card = InlineVideoErrorCard.presentation(for: .unsupportedCodec, hasRetry: true, hasShareOriginal: true)
        XCTAssertEqual(card.message, L.s("ios_video_unsupported_codec"))
        XCTAssertEqual(card.actionTitle, L.s("ios_video_share_original"))
        XCTAssertEqual(card.actionIdentifier, "viewerVideoShareOriginalButton")
    }

    /// 正常可解码视频轨（含真实 H.264 MP4）与无视频轨素材（真实纯音频 M4A）均保持正常播放，不误触发不支持编码引导。
    @MainActor
    func test_ready_to_play_with_supported_video_or_audio_only_continues_playback_without_guidance() async throws {
        // 1. 真实 H.264 MP4 与真实纯音频 M4A 走生产 AVFoundationVideoTrackCodecProbe，验证真实轨道探测语义。
        let h264URL = tmpDir.appendingPathComponent("supported-h264.mp4")
        try await Self.writeMinimalH264MP4(to: h264URL)
        let audioOnlyURL = tmpDir.appendingPathComponent("audio-only.m4a")
        try await Self.writeMinimalAudioOnlyM4A(to: audioOnlyURL)

        let realProbe = AVFoundationVideoTrackCodecProbe()
        let h264Support = try await realProbe.probeVideoTrackSupport(for: AVURLAsset(url: h264URL))
        XCTAssertEqual(h264Support, .supported, "真实可解码 H.264 视频轨必须判为 supported")
        let audioSupport = try await realProbe.probeVideoTrackSupport(for: AVURLAsset(url: audioOnlyURL))
        XCTAssertEqual(audioSupport, .supported, "无视频轨的纯音频流不得误判为 unsupportedCodec")

        // 2. 控制器在 readyToPlay 探测返回 supported 时保持 playbackFailure == nil，且同 item 重复 readyToPlay 不重复探测。
        final class CountingSupportedProbe: VideoTrackCodecProbing, @unchecked Sendable {
            private let lock = NSLock()
            private var _probeCount = 0
            var probeCount: Int { lock.withLock { _probeCount } }
            func probeVideoTrackSupport(for asset: AVAsset) async throws -> VideoTrackCodecSupport {
                lock.withLock { _probeCount += 1 }
                return .supported
            }
        }

        let probe = CountingSupportedProbe()
        let controller = InlineVideoPlayerController(trackCodecProbe: probe)
        controller.prepare(url: h264URL, asset: nil, itemId: "h264-item", active: true)
        let item1 = try XCTUnwrap(controller.player?.currentItem)
        controller.handleItemStatusChange(.readyToPlay, for: item1)
        await controller.waitForPendingCodecProbe()

        XCTAssertNil(controller.playbackFailure, "可解码视频轨不得误触发不支持编码引导")
        XCTAssertEqual(probe.probeCount, 1)

        // 同 item 再次回调 readyToPlay 命中已核验缓存，不重复探测。
        controller.handleItemStatusChange(.readyToPlay, for: item1)
        await controller.waitForPendingCodecProbe()
        XCTAssertEqual(probe.probeCount, 1)
        XCTAssertNil(controller.playbackFailure)

        // 纯音频素材同样正常保持无失败态。
        controller.prepare(url: audioOnlyURL, asset: nil, itemId: "audio-only-item", active: true)
        let item2 = try XCTUnwrap(controller.player?.currentItem)
        controller.handleItemStatusChange(.readyToPlay, for: item2)
        await controller.waitForPendingCodecProbe()
        XCTAssertNil(controller.playbackFailure)
        XCTAssertEqual(probe.probeCount, 2)
    }

    /// 快速切图、流恢复（streamGeneration 递增）或暂停/退后台/停播导致旧视频轨探测被取消或过期时，
    /// 绝不把旧会话的 `.unsupported` 探测结果误写到新会话或已暂停会话上。
    @MainActor
    func test_stale_or_cancelled_codec_probe_never_corrupts_new_item_recovery_or_paused_session() async throws {
        final class GatedCodecProbe: VideoTrackCodecProbing, @unchecked Sendable {
            private let lock = NSLock()
            private var nextIndex = 0
            private let results: [VideoTrackCodecSupport]
            private let gatedIndices: Set<Int>
            private var gates: [Int: DispatchSemaphore] = [:]
            private var enteredStreams: [Int: AsyncStream<Void>] = [:]
            private var enteredConts: [Int: AsyncStream<Void>.Continuation] = [:]
            private var finishedStreams: [Int: AsyncStream<Void>] = [:]
            private var finishedConts: [Int: AsyncStream<Void>.Continuation] = [:]
            private var _cancelledIndices: [Int] = []
            private var _finishedCount = 0

            init(results: [VideoTrackCodecSupport], gatedIndices: Set<Int>) {
                self.results = results
                self.gatedIndices = gatedIndices
                for idx in gatedIndices {
                    gates[idx] = DispatchSemaphore(value: 0)
                    var cont: AsyncStream<Void>.Continuation!
                    enteredStreams[idx] = AsyncStream<Void> { cont = $0 }
                    enteredConts[idx] = cont
                    var fCont: AsyncStream<Void>.Continuation!
                    finishedStreams[idx] = AsyncStream<Void> { fCont = $0 }
                    finishedConts[idx] = fCont
                }
            }

            func enteredStream(for index: Int) -> AsyncStream<Void> { enteredStreams[index]! }
            func finishedStream(for index: Int) -> AsyncStream<Void> { finishedStreams[index]! }
            func release(index: Int) { gates[index]?.signal() }
            var cancelledIndices: [Int] { lock.withLock { _cancelledIndices } }
            var finishedCount: Int { lock.withLock { _finishedCount } }

            func probeVideoTrackSupport(for asset: AVAsset) async throws -> VideoTrackCodecSupport {
                let idx = lock.withLock { () -> Int in
                    let i = nextIndex
                    nextIndex += 1
                    return i
                }
                let result = idx < results.count ? results[idx] : .supported
                if gatedIndices.contains(idx) {
                    let gate = lock.withLock { gates[idx]! }
                    let cont = lock.withLock { enteredConts[idx] }
                    cont?.yield()
                    cont?.finish()
                    await withTaskCancellationHandler {
                        await Task.detached(priority: .userInitiated) {
                            gate.wait()
                        }.value
                    } onCancel: {
                        self.lock.withLock { self._cancelledIndices.append(idx) }
                    }
                    // 故意不抛 CancellationError，而是返回过时的 `.unsupported`，
                    // 用于反证控制器的 token / item 身份守卫而非仅依赖 probe 主动抛错。
                }
                let fCont = lock.withLock { () -> AsyncStream<Void>.Continuation? in
                    _finishedCount += 1
                    return finishedConts[idx]
                }
                fCont?.yield()
                fCont?.finish()
                return result
            }
        }

        let validURLA = tmpDir.appendingPathComponent("stale-a.mp4")
        let validURLB = tmpDir.appendingPathComponent("fresh-b.mp4")
        try await Self.writeMinimalH264MP4(to: validURLA)
        try FileManager.default.copyItem(at: validURLA, to: validURLB)

        // 场景 A：切到新视频条目时，旧探测被取消且迟到的 .unsupported 绝不污染新会话。
        do {
            let probe = GatedCodecProbe(results: [.unsupported, .supported], gatedIndices: [0])
            let controller = InlineVideoPlayerController(trackCodecProbe: probe)

            controller.prepare(url: validURLA, asset: nil, itemId: "item-a", active: true)
            let itemA = try XCTUnwrap(controller.player?.currentItem)
            controller.handleItemStatusChange(.readyToPlay, for: itemA)

            try await awaitBoundedEvent(
                stream: probe.enteredStream(for: 0),
                message: "旧条目探测任务未进入等待",
                onTimeout: { probe.release(index: 0) }
            )

            // 切到新条目 B。
            controller.prepare(url: validURLB, asset: nil, itemId: "item-b", active: true)
            let itemB = try XCTUnwrap(controller.player?.currentItem)
            XCTAssertTrue(probe.cancelledIndices.contains(0), "切到新条目时必须立即取消旧探测任务")

            // 放行迟到的旧探测（故意返回 .unsupported），同时推进新条目 B 的探测返回 .supported。
            probe.release(index: 0)
            try await awaitBoundedEvent(stream: probe.finishedStream(for: 0), message: "旧条目探测任务未退出")
            controller.handleItemStatusChange(.readyToPlay, for: itemB)
            await controller.waitForPendingCodecProbe()

            XCTAssertNil(controller.playbackFailure, "旧条目的过时 unsupported 探测结果绝不能污染新条目")
            XCTAssertTrue(controller.player?.currentItem === itemB)
        }

        // 场景 B：同条视频切网/回前台流恢复（gen=1 → gen=2），gen=1 迟到的 .unsupported 绝不污染 gen=2。
        do {
            let probe = GatedCodecProbe(results: [.unsupported, .supported], gatedIndices: [0])
            let controller = InlineVideoPlayerController(trackCodecProbe: probe)
            let asset1 = AVURLAsset(url: validURLA)
            let asset2 = AVURLAsset(url: validURLB)

            controller.prepare(url: validURLA, asset: asset1, itemId: "stream-1", active: true, streamGeneration: 1)
            let item1 = try XCTUnwrap(controller.player?.currentItem)
            controller.handleItemStatusChange(.readyToPlay, for: item1)

            try await awaitBoundedEvent(
                stream: probe.enteredStream(for: 0),
                message: "gen=1 探测任务未进入等待",
                onTimeout: { probe.release(index: 0) }
            )

            // 触发流恢复至 gen=2。
            controller.prepare(url: validURLB, asset: asset2, itemId: "stream-1", active: true, streamGeneration: 2, resumeAtSeconds: 42.0)
            let item2 = try XCTUnwrap(controller.player?.currentItem)
            XCTAssertTrue(probe.cancelledIndices.contains(0), "流恢复重建新代次时必须立即取消旧探测任务")

            probe.release(index: 0)
            try await awaitBoundedEvent(stream: probe.finishedStream(for: 0), message: "gen=1 探测任务未退出")
            controller.handleItemStatusChange(.readyToPlay, for: item2)
            await controller.waitForPendingCodecProbe()

            XCTAssertNil(controller.playbackFailure, "gen=1 过时探测结果绝不能误把 gen=2 恢复会话标成不支持")
            XCTAssertEqual(controller.lastSeekedSeconds, 42.0)
        }

        // 场景 C：探测期间用户暂停 / 退后台 / 滑离（active=false），旧探测被取消且迟到结果绝不写入 failure。
        for action in ["pause", "background", "inactive"] {
            let probe = GatedCodecProbe(results: [.unsupported], gatedIndices: [0])
            let controller = InlineVideoPlayerController(trackCodecProbe: probe)

            controller.prepare(url: validURLA, asset: nil, itemId: "stop-\(action)", active: true)
            let item = try XCTUnwrap(controller.player?.currentItem)
            controller.handleItemStatusChange(.readyToPlay, for: item)

            try await awaitBoundedEvent(
                stream: probe.enteredStream(for: 0),
                message: "\(action) 场景探测任务未进入等待",
                onTimeout: { probe.release(index: 0) }
            )

            switch action {
            case "pause":
                controller.pause()
            case "background":
                controller.pauseForBackground()
            default:
                controller.handleActiveChange(false)
            }

            XCTAssertTrue(probe.cancelledIndices.contains(0), "\(action) 时必须立即取消在途探测任务")
            probe.release(index: 0)
            await controller.waitForPendingCodecProbe()
            XCTAssertEqual(probe.finishedCount, 1, "\(action) 后被放行的旧探测应已完整跑完退出")
            XCTAssertNil(controller.playbackFailure, "\(action) 后过时探测结果绝不能写入 playbackFailure")
        }
    }

    /// 回归 #847 真机布局问题：`#viewerVideoMuteButton` 必须避让 `AVPlayerViewController` 顶部系统音量/静音控件
    /// （顶部约 0–56pt）与底部进度条（底部约 56pt），横竖屏均保留 `>= 44×44` 触控区、默认静音与无障碍标识。
    @MainActor
    func test_inline_video_mute_button_clears_system_controls_in_portrait_and_landscape() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let dummyURL = tmpDir.appendingPathComponent("mute-layout.mp4")
        try await Self.writeMinimalH264MP4(to: dummyURL)

        func viewTreeContainsString(_ value: Any, _ target: String) -> Bool {
            if let s = value as? String, s == target { return true }
            if let key = value as? LocalizedStringKey {
                let mirror = Mirror(reflecting: key)
                if let k = mirror.children.first(where: { $0.label == "key" })?.value as? String, k == target {
                    return true
                }
            }
            for child in Mirror(reflecting: value).children {
                if viewTreeContainsString(child.value, target) { return true }
            }
            return false
        }

        XCTAssertGreaterThanOrEqual(InlineVideo.muteButtonTopInset, 60, "顶部避让间距必须大于系统控制栏高度（约 52pt）")

        // 验证 InlineVideo.body 真实渲染出 #viewerVideoMuteButton 标识、起播默认静音文案与图标。
        let inlineBody = InlineVideo(url: dummyURL, itemId: "mute-tree", active: true).body
        XCTAssertTrue(
            viewTreeContainsString(inlineBody, "viewerVideoMuteButton"),
            "InlineVideo.body 必须保留无障碍标识 viewerVideoMuteButton"
        )
        XCTAssertTrue(
            viewTreeContainsString(inlineBody, L.s("ios_video_unmute")),
            "InlineVideo.body 默认静音态必须渲染取消静音无障碍文案"
        )
        XCTAssertTrue(
            viewTreeContainsString(inlineBody, "speaker.slash.fill"),
            "InlineVideo.body 默认静音态必须渲染静音图标"
        )
        XCTAssertEqual(InlineVideo.muteButtonAccessibilityLabel(isMuted: true), L.s("ios_video_unmute"))
        XCTAssertEqual(InlineVideo.muteButtonAccessibilityLabel(isMuted: false), L.s("ios_video_mute"))

        let viewports: [(name: String, windowSize: CGSize, playerSize: CGSize)] = [
            ("portrait", CGSize(width: 393, height: 852), CGSize(width: 393, height: 700)),
            ("landscape", CGSize(width: 852, height: 393), CGSize(width: 700, height: 260)),
        ]

        for vp in viewports {
            var containerFrame = CGRect.zero
            var muteButtonFrame = CGRect.zero
            let host = UIHostingController(
                rootView: InlineVideo(url: dummyURL, itemId: "layout-\(vp.name)", active: true)
                    .onPreferenceChange(InlineVideoMuteButtonFrameKey.self) { muteButtonFrame = $0 }
                    .background(
                        GeometryReader { geo in
                            Color.clear.onAppear { containerFrame = geo.frame(in: .global) }
                        }
                    )
                    .frame(width: vp.playerSize.width, height: vp.playerSize.height)
            )
            let win = UIWindow(windowScene: scene)
            win.frame = CGRect(origin: .zero, size: vp.windowSize)
            win.rootViewController = host
            win.makeKeyAndVisible()
            host.view.frame = win.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            host.view.layoutIfNeeded()
            defer {
                host.willMove(toParent: nil)
                win.rootViewController = nil
                win.isHidden = true
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }

            XCTAssertNotEqual(containerFrame, .zero, "\(vp.name) 播放器容器必须完成布局")
            XCTAssertNotEqual(muteButtonFrame, .zero, "\(vp.name) 视口必须渲染 #viewerVideoMuteButton")
            XCTAssertGreaterThanOrEqual(muteButtonFrame.width, 44, "\(vp.name) 静音按钮宽度不得小于 44pt 触控区")
            XCTAssertGreaterThanOrEqual(muteButtonFrame.height, 44, "\(vp.name) 静音按钮高度不得小于 44pt 触控区")

            // AVPlayerViewController 顶部原生控制栏（左上全屏/隔空播放 + 右上系统音量/静音按钮）占据顶栏内 0–56pt。
            let systemTopBarZone = CGRect(
                x: containerFrame.minX,
                y: containerFrame.minY,
                width: containerFrame.width,
                height: 56
            )
            // AVPlayerViewController 底部原生进度条与溢出菜单占据底部 56pt。
            let systemBottomBarZone = CGRect(
                x: containerFrame.minX,
                y: containerFrame.maxY - 56,
                width: containerFrame.width,
                height: 56
            )
            XCTAssertFalse(
                muteButtonFrame.intersects(systemTopBarZone),
                "\(vp.name) #viewerVideoMuteButton (\(muteButtonFrame)) 绝不能与顶部系统音量控制区 (\(systemTopBarZone)) 重叠"
            )
            XCTAssertFalse(
                muteButtonFrame.intersects(systemBottomBarZone),
                "\(vp.name) #viewerVideoMuteButton (\(muteButtonFrame)) 绝不能与底部系统进度条区 (\(systemBottomBarZone)) 重叠"
            )
            XCTAssertGreaterThanOrEqual(muteButtonFrame.minY, containerFrame.minY + 60)
            XCTAssertLessThanOrEqual(muteButtonFrame.maxX, containerFrame.maxX - PPUI.Layout.photosGutter + 1.0)
        }
    }

    private static func writeMinimalH264MP4(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64,
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pixelBuffer)
        XCTAssertTrue(adaptor.append(pb, withPresentationTime: .zero))
        XCTAssertTrue(adaptor.append(pb, withPresentationTime: CMTime(value: 1, timescale: 30)))
        input.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
        if let err = writer.error { throw err }
    }

    private static func writeMinimalAudioOnlyM4A(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 44_100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        XCTAssertEqual(fmtStatus, noErr)
        let desc = try XCTUnwrap(formatDesc)

        let frameCount = 1024
        let byteCount = frameCount * 2
        var blockBuffer: CMBlockBuffer?
        let bbStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        XCTAssertEqual(bbStatus, kCMBlockBufferNoErr)
        let bb = try XCTUnwrap(blockBuffer)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount)

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 44_100),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: desc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        XCTAssertEqual(sbStatus, noErr)
        let sb = try XCTUnwrap(sampleBuffer)
        XCTAssertTrue(input.append(sb))
        input.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
        if let err = writer.error { throw err }
    }

    // MARK: - 10. #2307 Live Photo 新拍随主流程直传、蜂窝放行、失败不回滚与存量老图仅 Wi-Fi 新→旧回填

    func test_live_photo_new_shot_inline_and_cellular_priority_over_20_backfill_orders() async throws {
        let dbDir = tmpDir.appendingPathComponent("live-2307-db", isDirectory: true)
        let store = try SQLiteOrderStore(directory: dbDir, logger: NoopLogger())
        defer { store.close() }

        // 1. 预置 25 条存量老图（origin = .backfill），验证即使存在大量历史积压，新拍也不会被堵死。
        for idx in 1...25 {
            let mediaId = String(format: "old-%02d", idx)
            let primaryHash = String(format: "a%063d", idx)
            _ = try store.insert(
                NewOrder(mediaId: mediaId, sourceVersion: "v1", bucketId: "cam", contentHash: primaryHash, state: .confirmed, pairingId: "pair-2307")
            )
            let row = try store.upsertCompanionOrder(
                NewCompanionOrder(mediaId: mediaId, primaryHash: primaryHash, pairingId: "pair-2307", origin: .backfill)
            )
            XCTAssertEqual(row.origin, .backfill)
        }

        let movURL = tmpDir.appendingPathComponent("live-inline-2307.mov")
        let movBytes = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("LIVE_2307_MOV".utf8))
        try movBytes.write(to: movURL)
        let movHash = try FfiHasher().blake3Hex(ofFileAt: movURL)

        final class StaticMovImporter: CompanionBlobImporting, @unchecked Sendable {
            let hash: String
            let size: Int64
            init(hash: String, size: Int64) { self.hash = hash; self.size = size }
            func importCompanionFile(at url: URL, ownership: ImportOwnershipToken) async throws -> (handle: ImportHandle, sizeBytes: Int64) {
                (ImportHandle(contentHash: hash, importId: 1, revokeEpoch: ownership.expectedEpoch), size)
            }
            func releaseCompanionBlob(_ handle: ImportHandle) {}
        }

        final class StrictSerializedBlobProvider: BlobProvider, @unchecked Sendable {
            private let lock = NSLock()
            private var inServe = 0
            private var _maxConcurrent = 0
            private var nextGen: UInt64 = 0
            var maxConcurrent: Int { lock.withLock { _maxConcurrent } }

            func beginServeReservation() -> UInt64 { 1 }
            func cancelServeReservation(_ reservationId: UInt64) {}
            func serve(_ lease: ProviderLease, reservationId: UInt64) async throws -> ServedProviderLease {
                let gen = lock.withLock { () -> UInt64 in
                    inServe += 1
                    _maxConcurrent = max(_maxConcurrent, inServe)
                    nextGen += 1
                    return nextGen
                }
                return ServedProviderLease(lease: lease, ticket: "ticket-\(lease.leaseToken)", leaseGen: gen)
            }
            func transferStatus(for served: ServedProviderLease) -> PPassCore.TransferStatus { .completed(hash: "done") }
            func pause(_ served: ServedProviderLease) { lock.withLock { inServe = max(inServe - 1, 0) } }
            func releaseRetention(_ served: ServedProviderLease) { lock.withLock { inServe = max(inServe - 1, 0) } }
        }

        final class ControllableCompanionDesktop: FlowDesktop, @unchecked Sendable {
            private let lock = NSLock()
            var failFirstForMedia: Set<String> = []
            var recordedOffers: [FlowFetchRequest] = []
            var onOffer: (@Sendable (FlowFetchRequest) -> Void)?
            private var failedOncePrimaryHashes: Set<String> = []

            func hello() async throws -> Hello {
                Hello(protoVer: ProtoVersion.current, capabilities: [Capabilities.livephoto], deviceName: "TestMac", pairingId: "pair-2307")
            }
            func offer(_ request: FlowFetchRequest) async throws -> FlowStatusReply {
                let shouldFailTransient = lock.withLock { () -> Bool in
                    recordedOffers.append(request)
                    onOffer?(request)
                    if let p = request.pairPrimaryHash, failFirstForMedia.contains(p), !failedOncePrimaryHashes.contains(p) {
                        failedOncePrimaryHashes.insert(p)
                        return true
                    }
                    return false
                }
                if shouldFailTransient {
                    throw URLError(.networkConnectionLost)
                }
                return FlowStatusReply(
                    state: "completed",
                    receipt: FlowCompletionReceipt(
                        queueSequence: request.queueSequence,
                        receiptId: "rcpt-\(request.queueSequence)",
                        pairingId: request.pairingId,
                        leaseToken: request.leaseToken,
                        contentHash: request.contentHash
                    ),
                    taskRunning: false
                )
            }
            func status(_ tuple: FlowTupleRef) async throws -> FlowStatusReply {
                FlowStatusReply(state: "cancelled", receipt: nil, taskRunning: false)
            }
            func suspendFetch(_ tuple: FlowTupleRef) async throws {}
            func cancelTuple(_ tuple: FlowTupleRef) async throws {}
            func auditSubmit(_ events: [FlowAuditEvent]) async throws -> FlowAuditAccepted { FlowAuditAccepted(eventIds: []) }
            func presence(_ query: BackupPresenceQuery) async throws -> BackupMissing { BackupMissing(hashes: []) }
        }

        final class FakeFlowMediaSource: MediaSource, @unchecked Sendable {
            private let lock = NSLock()
            private var snapshots: [MediaSnapshot] = []
            private var detailsById: [String: MediaDetails] = [:]

            func addPhoto(mediaId: String, seq: Int64) {
                let pos = DiscoveryPosition(raw: Data("\(seq)".utf8))
                let snap = MediaSnapshot(mediaId: mediaId, sourceVersion: "v1", bucketId: "cam", position: pos)
                let details = MediaDetails(snapshot: snap, fileName: "\(mediaId).HEIC", mimeType: "image/heic", sizeBytes: 1024, captureAtMs: 1_780_000_000_000 + seq)
                lock.withLock {
                    snapshots.append(snap)
                    detailsById[mediaId] = details
                }
            }

            func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] {
                lock.withLock {
                    let sorted = snapshots.sorted { MediaOrder.precedes($0.mediaId, $1.mediaId) }
                    let filtered = after.map { a in sorted.filter { MediaOrder.precedes(a, $0.mediaId) } } ?? sorted
                    return Array(filtered.prefix(limit))
                }
            }
            func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot] {
                let afterSeq = Int64(String(decoding: position.raw, as: UTF8.self)) ?? 0
                return lock.withLock {
                    let filtered = snapshots.filter {
                        guard let raw = $0.position?.raw, let s = Int64(String(decoding: raw, as: UTF8.self)) else { return false }
                        return s > afterSeq
                    }
                    return Array(filtered.prefix(limit))
                }
            }
            func currentPosition() async throws -> DiscoveryPosition {
                let maxSeq = lock.withLock {
                    snapshots.compactMap { $0.position.flatMap { Int64(String(decoding: $0.raw, as: UTF8.self)) } }.max() ?? 0
                }
                return DiscoveryPosition(raw: Data("\(maxSeq)".utf8))
            }
            func libraryIdentity() async throws -> String? { "lib-2307" }
            func lookup(_ mediaId: String) async throws -> MediaDetails? { lock.withLock { detailsById[mediaId] } }
            func existingIds(_ mediaIds: [String]) async throws -> Set<String>? {
                lock.withLock { Set(mediaIds.filter { detailsById[$0] != nil }) }
            }
        }

        final class DeterministicImporter: MediaImporter, @unchecked Sendable {
            let hashByMediaId: [String: String]
            init(hashByMediaId: [String: String]) { self.hashByMediaId = hashByMediaId }
            func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
                let hash = hashByMediaId[details.snapshot.mediaId] ?? String(repeating: "cc", count: 32)
                return .imported(contentHash: hash, sizeBytes: 1024, importId: 1, revokeEpoch: ownership.expectedEpoch)
            }
            func release(_ handle: ImportHandle) {}
        }

        let sharedTimeline = LockedArray<String>()
        final class RecordingPrimaryDelivery: ItemDelivery, @unchecked Sendable {
            let primaryProvider: PrimaryCoordinatedBlobProvider
            let events: LockedArray<String>
            init(primaryProvider: PrimaryCoordinatedBlobProvider, events: LockedArray<String>) {
                self.primaryProvider = primaryProvider
                self.events = events
            }
            func deliver(_ request: DeliveryRequest, onProgress: @escaping @Sendable (Int64) -> Void) async throws -> DeliveryOutcome {
                let lease = ProviderLease(orderId: request.orderId, leaseToken: request.leaseToken, handle: request.importHandle)
                let served = try await primaryProvider.serve(lease, reservationId: primaryProvider.beginServeReservation())
                events.append("still:\(request.details.snapshot.mediaId)")
                onProgress(request.details.sizeBytes)
                primaryProvider.releaseRetention(served)
                return .confirmed(CompletionReceipt(
                    queueSequence: request.orderId,
                    receiptId: "still-rcpt-\(request.orderId)",
                    pairingId: request.pairingId,
                    contentHash: request.contentHash,
                    leaseToken: request.leaseToken
                ))
            }
            func discardPartial(orderId: Int64, pairingId: String) async {}
        }

        final class StaticReachableProbe: DesktopProbe, @unchecked Sendable {
            func probe() async -> ProbeResult {
                .reachable(advertisedPairingId: "pair-2307", health: nil, capabilities: [Capabilities.livephoto])
            }
        }
        final class EmptyPresence: RemotePresence, @unchecked Sendable {
            func missing(_ hashes: [String]) async throws -> Set<String> { [] }
        }
        final class BusyTrackingLease: ExecutionLease, @unchecked Sendable {
            let held = LockedBool(false)
            func acquire() async -> Bool { held.set(true); return true }
            func isHeld() -> Bool { held.value }
            var hasExecutionTime: Bool { true }
            func renew() {}
            func update(_ status: LoopStatus) {}
            func release() { held.set(false) }
        }
        final class NoopWakeScheduler: WakeScheduler, @unchecked Sendable {
            func scheduleUnreachableProbes() {}
            func cancelUnreachableProbes() {}
            func scheduleWhenConditionsMet(_ reason: WaitReason) {}
            func setBacklog(_ hasBacklog: Bool) {}
        }
        final class MultiLiveMovSource: OriginalResourceSource, @unchecked Sendable {
            let payload: Data
            init(payload: Data) { self.payload = payload }
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "\(assetId).MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(payload)
            }
        }
        final class SetLivePhotoChecker: LivePhotoAssetChecking, @unchecked Sendable {
            let liveIds: Set<String>
            init(liveIds: Set<String>) { self.liveIds = liveIds }
            func livePhotoMediaIds(among mediaIds: [String]) -> Set<String> { liveIds.intersection(mediaIds) }
            func captureAtMs(for mediaId: String) -> Int64 { 1_780_000_000_000 }
        }

        // 门禁反证：蜂窝网络且主开关 wifiOnly = false 时，live 放行而 backfill 被 .wifiRequired 拦截。
        let cellularWifiOnlyFalse = LivePhotoBackfillConditions(
            paired: true,
            pausedByUser: false,
            autoRuleEnabled: true,
            backgroundBackupEnabled: true,
            isForeground: true,
            wifiOnly: false,
            onUnmetered: false,
            batteryLow: false,
            hasPhotoAccess: true
        )
        XCTAssertNil(LivePhotoBackfillGate.evaluate(cellularWifiOnlyFalse, origin: .live), "蜂窝 + 主开关关仅 Wi-Fi 时，新拍 live 必须放行")
        XCTAssertEqual(LivePhotoBackfillGate.evaluate(cellularWifiOnlyFalse, origin: .backfill), .wifiRequired, "蜂窝下即使主开关关仅 Wi-Fi，存量老图 backfill 也必须被 .wifiRequired 拦截")

        // 准备 10 张超过 batchSize(8) 的新拍 Live Photo，外加 1 张瞬态失败后待优先补传的新拍 Live Photo。
        let mediaSource = FakeFlowMediaSource()
        try store.saveDiscoveryState(DiscoveryState(position: DiscoveryPosition(raw: Data("0".utf8)), libraryIdentity: "lib-2307"))
        var hashMap: [String: String] = [:]
        var liveIds = Set<String>()
        for i in 1...10 {
            let id = String(format: "new-live-%02d", i)
            let h = String(format: "b%063d", i)
            hashMap[id] = h
            liveIds.insert(id)
            mediaSource.addPhoto(mediaId: id, seq: Int64(i))
        }
        let retryId = "new-live-retry"
        let retryHash = String(format: "c%063d", 99)
        hashMap[retryId] = retryHash
        liveIds.insert(retryId)

        let executionLease = BusyTrackingLease()
        let leaseCoordinator = ProviderLeaseCoordinator(isEngineBusy: { executionLease.isHeld() })
        let sharedBlobProvider = StrictSerializedBlobProvider()
        let primaryProvider = PrimaryCoordinatedBlobProvider(inner: sharedBlobProvider, coordinator: leaseCoordinator)
        let primaryDelivery = RecordingPrimaryDelivery(primaryProvider: primaryProvider, events: sharedTimeline)
        let companionDesktop = ControllableCompanionDesktop()
        companionDesktop.onOffer = { request in
            sharedTimeline.append("mov:\(request.fileName)")
        }
        companionDesktop.failFirstForMedia = [retryHash]

        let uploader = FlowCompanionClipUploader(
            importer: StaticMovImporter(hash: movHash, size: Int64(movBytes.count)),
            blobProvider: sharedBlobProvider,
            desktop: companionDesktop,
            currentPairingId: { "pair-2307" },
            isEngineBusy: { executionLease.isHeld() },
            leaseCoordinator: leaseCoordinator,
            pollIntervalMs: 1,
            sleepMs: { _ in }
        )
        let coordinator = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: OriginalFetcher(source: MultiLiveMovSource(payload: movBytes), tempRoot: tmpDir.appendingPathComponent("live-2307-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: uploader,
            conditions: { _ in cellularWifiOnlyFalse },
            isForegroundProvider: { true },
            currentPairingId: { "pair-2307" },
            livePhotoChecker: SetLivePhotoChecker(liveIds: liveIds),
            isEngineBusy: { leaseCoordinator.isPrimaryPreempting },
            logger: NoopLogger()
        )

        let flowControl = FlowControlStore(directory: tmpDir.appendingPathComponent("live-2307-ctrl", isDirectory: true))
        let engine = FlowEngine(
            store: store,
            media: mediaSource,
            importer: DeterministicImporter(hashByMediaId: hashMap),
            delivery: primaryDelivery,
            probe: StaticReachableProbe(),
            presence: EmptyPresence(),
            lease: executionLease,
            scheduler: NoopWakeScheduler(),
            control: flowControl,
            conditions: { Conditions(paired: true, autoBackupEnabled: true, wifiOnly: false, onUnmetered: false, batteryLow: false) },
            inScope: { _ in true },
            pairingId: { "pair-2307" },
            logger: NoopLogger(),
            afterCycle: {},
            onOrderConfirmed: { item in
                _ = await coordinator.handlePrimaryConfirmed(item)
            },
            onPairingIdAdvertised: { _ in }
        )

        await engine.start()
        await engine.trigger(.mediaChange)
        await engine.awaitIdle()

        // 验证：10 张新拍在蜂窝下同一轮紧跟主静图严格交错顺序直传完配对 .MOV（静图1 -> MOV1 -> 静图2 -> MOV2 ...），
        // 不受 batchSize = 8 限制，且 25 条存量老图全部 untouched。
        XCTAssertEqual(sharedBlobProvider.maxConcurrent, 1, "单租约 NativeProvider 绝不允许并发重叠 serve")
        XCTAssertEqual(companionDesktop.recordedOffers.count, 10)
        let expectedTimeline = (1...10).flatMap { i in
            [
                String(format: "still:new-live-%02d", i),
                String(format: "mov:new-live-%02d.MOV", i),
            ]
        }
        XCTAssertEqual(
            sharedTimeline.values,
            expectedTimeline,
            "每张静图确认后必须在下一张静图前发出其 MOV，绝不允许先确认全部静图再滞后发出 MOV"
        )
        for i in 1...10 {
            let id = String(format: "new-live-%02d", i)
            let h = hashMap[id]!
            XCTAssertEqual(try store.currentForMedia(id)?.state, .confirmed)
            let comp = try XCTUnwrap(store.companionOrder(mediaId: id, primaryHash: h))
            XCTAssertEqual(comp.origin, .live)
            XCTAssertEqual(comp.state, .confirmed)
            XCTAssertEqual(comp.companionHash, movHash)
        }
        // 验证同一轮中每张新拍静图确认后立刻紧跟上传其配对 .MOV。
        XCTAssertEqual(
            companionDesktop.recordedOffers.map(\.fileName),
            (1...10).map { String(format: "new-live-%02d.MOV", $0) }
        )
        for idx in 1...25 {
            let oldId = String(format: "old-%02d", idx)
            let oldHash = String(format: "a%063d", idx)
            XCTAssertEqual(try store.companionOrder(mediaId: oldId, primaryHash: oldHash)?.state, .pending)
        }

        // 2. 新拍第 11 张时 .MOV 临时上传失败：绝不回滚已确认静图，且保留在 origin = .live 高优队中，下次重连即使在蜂窝也先于全部 25 条老图秒补。
        mediaSource.addPhoto(mediaId: retryId, seq: 11)
        await engine.trigger(.mediaChange)
        await engine.awaitIdle()

        XCTAssertEqual(try store.currentForMedia(retryId)?.state, .confirmed, "伴随 MOV 上传失败绝不得回滚已确认静图")
        let pendingRetry = try XCTUnwrap(store.companionOrder(mediaId: retryId, primaryHash: retryHash))
        XCTAssertEqual(pendingRetry.origin, .live)
        XCTAssertEqual(pendingRetry.state, .pending)

        // 重连后仍处于蜂窝网络（wifiOnly = false）：协调器仅排空遗留 live 订单，随后被 .wifiRequired 拦住不碰 25 条老图。
        let retryRun = await coordinator.runIfAllowed(isForeground: true)
        XCTAssertEqual(retryRun, .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0))
        XCTAssertEqual(try store.companionOrder(mediaId: retryId, primaryHash: retryHash)?.state, .confirmed)

        let cellularBackfillOnly = await coordinator.runIfAllowed(isForeground: true)
        XCTAssertEqual(cellularBackfillOnly, .skipped(.wifiRequired))
        for idx in 1...25 {
            let oldId = String(format: "old-%02d", idx)
            let oldHash = String(format: "a%063d", idx)
            XCTAssertEqual(try store.companionOrder(mediaId: oldId, primaryHash: oldHash)?.state, .pending, "蜂窝下绝不允许偷跑存量老图回填")
        }

        // #2508：真实订单与回填器，静图重试不得顺带恢复另一张图失败的 MOV。
        let sibling = try XCTUnwrap(store.companionOrder(mediaId: "new-live-01", primaryHash: hashMap["new-live-01"]!))
        try store.transitionCompanionOrder(sibling.id, expected: [.confirmed], to: .failed)
        let single = try store.insert(NewOrder(mediaId: "single", sourceVersion: "v1", bucketId: "cam", contentHash: nil,
            state: .failed, pairingId: "pair-2307"))
        mediaSource.addPhoto(mediaId: "single", seq: 12)
        let retryEngine = FlowEngine(store: store, media: mediaSource, importer: DeterministicImporter(hashByMediaId: hashMap),
            delivery: primaryDelivery, probe: StaticReachableProbe(), presence: EmptyPresence(), lease: executionLease,
            scheduler: NoopWakeScheduler(), control: flowControl, conditions: { Conditions() }, inScope: { $0 == "cam" },
            pairingId: { "pair-2307" }, logger: NoopLogger(), afterCycle: {},
            afterRegularCycle: { _ = await coordinator.runIfAllowed(isForeground: true) },
            onPairingIdAdvertised: { _ in })
        await retryEngine.start()
        let choices = try await retryEngine.syncItems()
        let choice = try XCTUnwrap(choices.first { $0.id.orderId == single.id })
        let retry = try await retryEngine.retrySyncItem(choice.id)
        XCTAssertTrue(retry.accepted)
        await retryEngine.awaitIdle()
        XCTAssertEqual(try store.get(single.id)?.state, .confirmed)
        XCTAssertEqual(try store.companionOrder(sibling.id)?.state, .failed)
        await retryEngine.trigger(.manual)
        await retryEngine.awaitIdle()
        XCTAssertEqual(try store.companionOrder(sibling.id)?.state, .confirmed)

        let edited = try store.insert(NewOrder(mediaId: "single", sourceVersion: "old", bucketId: "cam", contentHash: nil,
            state: .failed, pairingId: "pair-2307"))
        let base = try OrderCounts.read(from: store, missingSourceAckAt: 0, nowMs: 1)
        let counts = try await retryEngine.withSyncCounts(base, refreshMedia: true)
        XCTAssertEqual(counts.byState[.failed], 0, "原图已编辑但新订单未建，摘要不得报旧版失败")
        let filtered = try await retryEngine.syncItems()
        XCTAssertFalse(filtered.contains { $0.id.orderId == edited.id })
        let mov = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: retryId, primaryHash: retryHash,
            pairingId: "pair-2307"))
        try store.transitionCompanionOrder(mov.id, expected: [.confirmed], to: .pending)
        L.apply(.zh)
        defer { L.reset() }
        for (state, expected) in [(CompanionOrderState.pending, "等待发送"), (.uploading, "发送中")] {
            try store.transitionCompanionOrder(mov.id, expected: [.pending], to: state)
            let items = try await retryEngine.syncItems()
            let item = try XCTUnwrap(items.first { $0.id.companionId == mov.id })
            XCTAssertEqual(SyncRow(item, view: nil).status, expected)
        }

    }

    func test_live_photo_backfill_consumes_newest_to_oldest_on_wifi_only_and_never_wedges_on_oldest() async throws {
        let store = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("backfill-order-2307", isDirectory: true), logger: NoopLogger())
        defer { store.close() }

        for idx in 1...25 {
            let mediaId = String(format: "old-%02d", idx)
            let primaryHash = String(format: "d%063d", idx)
            _ = try store.upsertCompanionOrder(
                NewCompanionOrder(mediaId: mediaId, primaryHash: primaryHash, pairingId: "pair-2307", origin: .backfill)
            )
        }

        let movBytes = Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("BACKFILL_2307".utf8))
        final class BatchMovSource: OriginalResourceSource, @unchecked Sendable {
            let payload: Data
            init(payload: Data) { self.payload = payload }
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "\(assetId).MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(payload)
            }
        }

        final class RecordingUploader: CompanionClipUploading, @unchecked Sendable {
            private let lock = NSLock()
            var uploadedMediaIds: [String] = []
            private var holdMediaId: String?
            private var enteredCont: AsyncStream<Void>.Continuation?
            private var releaseCont: AsyncStream<Void>.Continuation?
            private var releaseStream: AsyncStream<Void>?

            func armHold(for mediaId: String) -> AsyncStream<Void> {
                var c: AsyncStream<Void>.Continuation!
                let stream = AsyncStream<Void> { c = $0 }
                var r: AsyncStream<Void>.Continuation!
                let rStream = AsyncStream<Void> { r = $0 }
                lock.withLock {
                    holdMediaId = mediaId
                    enteredCont = c
                    releaseCont = r
                    releaseStream = rStream
                }
                return stream
            }

            func releaseHold() {
                let cont = lock.withLock { releaseCont }
                cont?.yield()
                cont?.finish()
            }

            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                let streamToWait: AsyncStream<Void>? = lock.withLock {
                    if holdMediaId == order.mediaId {
                        enteredCont?.yield()
                        enteredCont?.finish()
                        enteredCont = nil
                        holdMediaId = nil
                        return releaseStream
                    }
                    return nil
                }
                if let streamToWait {
                    for await _ in streamToWait { break }
                    if Task.isCancelled {
                        return .networkUnavailable
                    }
                }
                lock.withLock { uploadedMediaIds.append(order.mediaId) }
                return .uploaded
            }
        }

        final class InlineLiveChecker: LivePhotoAssetChecking, @unchecked Sendable {
            let liveIds: Set<String>
            init(liveIds: Set<String>) { self.liveIds = liveIds }
            func livePhotoMediaIds(among mediaIds: [String]) -> Set<String> { liveIds.intersection(mediaIds) }
            func captureAtMs(for mediaId: String) -> Int64 { 1_780_000_000_000 }
        }

        let onUnmetered = LockedBool(false)
        let uploader = RecordingUploader()
        let inlineHash = String(repeating: "e", count: 64)
        let coord = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: OriginalFetcher(source: BatchMovSource(payload: movBytes), tempRoot: tmpDir.appendingPathComponent("backfill-tmp-2307", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true,
                    pausedByUser: false,
                    autoRuleEnabled: true,
                    backgroundBackupEnabled: true,
                    isForeground: fg,
                    wifiOnly: false,
                    onUnmetered: onUnmetered.value,
                    batteryLow: false,
                    hasPhotoAccess: true
                )
            },
            isForegroundProvider: { true },
            currentPairingId: { "pair-2307" },
            livePhotoChecker: InlineLiveChecker(liveIds: ["inline-cancel-live"]),
            logger: NoopLogger()
        )

        // 1. 蜂窝下（即便 wifiOnly = false）老图回填必须被 .wifiRequired 拦住，0 上传。
        let cellularSkip = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(cellularSkip, .skipped(.wifiRequired))
        XCTAssertEqual(uploader.uploadedMediaIds, [])

        // 2. 连上 Wi-Fi：每批 8 张，严格按新→旧顺序消费（old-25..old-18，再 old-17..old-10）。
        onUnmetered.set(true)
        let batch1 = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(batch1, .processed(confirmed: 8, skippedEdited: 0, failed: 0, deferred: 0))
        XCTAssertEqual(
            uploader.uploadedMediaIds,
            (18...25).reversed().map { String(format: "old-%02d", $0) }
        )

        let batch2 = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(batch2, .processed(confirmed: 8, skippedEdited: 0, failed: 0, deferred: 0))
        XCTAssertEqual(
            Array(uploader.uploadedMediaIds.dropFirst(8)),
            (10...17).reversed().map { String(format: "old-%02d", $0) }
        )

        // 3. 存量回填途中 Wi-Fi 掉回蜂窝（onUnmetered -> false + handleConditionsChanged）：立刻中止在途老图回填并退回 pending。
        let entered = uploader.armHold(for: "old-09")
        let batch3Task = Task { await coord.runIfAllowed(isForeground: true) }
        try await awaitBoundedEvent(
            stream: entered,
            message: "old-09 未按时进入回填上传",
            onTimeout: {
                batch3Task.cancel()
                uploader.releaseHold()
            }
        )
        onUnmetered.set(false)
        await coord.handleConditionsChanged()
        uploader.releaseHold()
        _ = await batch3Task.value
        XCTAssertEqual(
            try store.companionOrder(mediaId: "old-09", primaryHash: String(format: "d%063d", 9))?.state,
            .pending,
            "回填途中 Wi-Fi 切到蜂窝时必须立即取消并把在途老图退回 pending"
        )

        // 4. 用户停备取消正在进行的当轮直传（handlePrimaryConfirmed）后，inlineLiveTask 不得泄漏，后续恢复仍可正常接手补传。
        onUnmetered.set(true)
        let inlineEntered = uploader.armHold(for: "inline-cancel-live")
        let inlineTask = Task {
            await coord.handlePrimaryConfirmed(
                ConfirmedPrimaryItem(
                    orderId: 901,
                    mediaId: "inline-cancel-live",
                    bucketId: "cam",
                    primaryHash: inlineHash,
                    captureAtMs: 1_780_000_000_901,
                    pairingId: "pair-2307"
                )
            )
        }
        try await awaitBoundedEvent(
            stream: inlineEntered,
            message: "inline-cancel-live 未按时进入直传上传",
            onTimeout: {
                inlineTask.cancel()
                uploader.releaseHold()
            }
        )
        await coord.cancelForUserStop()
        uploader.releaseHold()
        _ = await inlineTask.value
        XCTAssertEqual(
            try store.companionOrder(mediaId: "inline-cancel-live", primaryHash: inlineHash)?.state,
            .pending
        )
        let resumed = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(resumed, .processed(confirmed: 9, skippedEdited: 0, failed: 0, deferred: 0))
        XCTAssertEqual(
            try store.companionOrder(mediaId: "inline-cancel-live", primaryHash: inlineHash)?.state,
            .confirmed
        )
    }

    /// PR #2316 #1B（CodeRabbit Major #7）：桌面按哈希判重秒回（alreadyOnDesktop == true，如重建重扫历史静图）
    /// 不得误登记为 `.live`，也不能触发蜂窝/当轮直传；应仅按 `.backfill` 登记并受 Wi-Fi 门禁保护。
    func test_already_on_desktop_dedup_primary_is_recorded_as_backfill_not_live_and_respects_wifi_gate() async throws {
        let store = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("dedup-backfill-db", isDirectory: true), logger: NoopLogger())
        defer { store.close() }

        final class CountingMovSource: OriginalResourceSource, @unchecked Sendable {
            private let lock = NSLock()
            var resolveCount = 0
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                lock.withLock { resolveCount += 1 }
                return .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "\(assetId).MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("DEDUP_MOV".utf8)))
            }
        }
        final class SetChecker: LivePhotoAssetChecking, @unchecked Sendable {
            func livePhotoMediaIds(among mediaIds: [String]) -> Set<String> { Set(mediaIds) }
            func captureAtMs(for mediaId: String) -> Int64 { 1_780_000_000_000 }
        }
        final class RecordingClipUploader: CompanionClipUploading, @unchecked Sendable {
            private let lock = NSLock()
            var uploadedIds: [String] = []
            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                lock.withLock { uploadedIds.append(order.mediaId) }
                return .uploaded
            }
        }

        let onUnmetered = LockedBool(false)
        let movSource = CountingMovSource()
        let uploader = RecordingClipUploader()
        let coord = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: OriginalFetcher(source: movSource, tempRoot: tmpDir.appendingPathComponent("dedup-backfill-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg,
                    wifiOnly: false, onUnmetered: onUnmetered.value,
                    batteryLow: false, hasPhotoAccess: true
                )
            },
            isForegroundProvider: { true },
            currentPairingId: { "pair-dedup" },
            livePhotoChecker: SetChecker(),
            logger: NoopLogger()
        )

        let dedupHash = String(repeating: "7a", count: 32)
        let dedupResult = await coord.handlePrimaryConfirmed(
            ConfirmedPrimaryItem(
                orderId: 101,
                mediaId: "rescan-old-live",
                sourceVersion: "1:original",
                bucketId: "cam",
                primaryHash: dedupHash,
                captureAtMs: 1_780_000_000_101,
                pairingId: "pair-dedup",
                alreadyOnDesktop: true,
                allowsVideo: true
            )
        )
        XCTAssertEqual(dedupResult, .empty)
        XCTAssertEqual(movSource.resolveCount, 0, "桌面已有秒回的历史静图绝不能当轮提取 MOV")
        XCTAssertEqual(uploader.uploadedIds, [], "桌面已有秒回的历史静图绝不能当轮上传 MOV")

        let stored = try XCTUnwrap(store.companionOrder(mediaId: "rescan-old-live", primaryHash: dedupHash))
        XCTAssertEqual(stored.origin, .backfill, "历史重扫静图必须记为 .backfill 而非 .live")
        XCTAssertEqual(stored.state, .pending)

        // 蜂窝下（即使 wifiOnly = false）也不得拉起该历史 .backfill 订单。
        let cellularSkip = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(cellularSkip, .skipped(.wifiRequired))
        XCTAssertEqual(uploader.uploadedIds, [])

        // 连上 Wi-Fi 后由二阶段存量回填正常补齐。
        onUnmetered.set(true)
        let wifiBackfillRes = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(
            wifiBackfillRes,
            .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0)
        )
        XCTAssertEqual(uploader.uploadedIds, ["rescan-old-live"])
        XCTAssertEqual(try store.companionOrder(mediaId: "rescan-old-live", primaryHash: dedupHash)?.state, .confirmed)
    }

    /// PR #2316 #2（CodeRabbit Major #2）：仅照片短任务窗口（photosOnly == true）下，
    /// 新拍 `.live` 伴随单仍需持久化落库，但当轮直传与空闲调度均不得提取或上传 `.MOV`，恢复视频权限后再补传。
    func test_photos_only_short_window_persists_live_companion_but_defers_inline_and_idle_upload() async throws {
        let store = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("photos-only-db", isDirectory: true), logger: NoopLogger())
        defer { store.close() }

        final class MovSource: OriginalResourceSource, @unchecked Sendable {
            private let lock = NSLock()
            var resolveCount = 0
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                lock.withLock { resolveCount += 1 }
                return .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "\(assetId).MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array("SHORT_WIN_MOV".utf8)))
            }
        }
        final class SetChecker: LivePhotoAssetChecking, @unchecked Sendable {
            func livePhotoMediaIds(among mediaIds: [String]) -> Set<String> { Set(mediaIds) }
            func captureAtMs(for mediaId: String) -> Int64 { 1_780_000_000_000 }
        }
        final class RecordingUploader: CompanionClipUploading, @unchecked Sendable {
            private let lock = NSLock()
            var uploadedIds: [String] = []
            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                lock.withLock { uploadedIds.append(order.mediaId) }
                return .uploaded
            }
        }

        let allowsVideo = LockedBool(false)
        let movSource = MovSource()
        let uploader = RecordingUploader()
        let coord = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: OriginalFetcher(source: movSource, tempRoot: tmpDir.appendingPathComponent("photos-only-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg,
                    wifiOnly: false, onUnmetered: true,
                    batteryLow: false, hasPhotoAccess: true,
                    allowsVideo: allowsVideo.value
                )
            },
            isForegroundProvider: { false },
            currentPairingId: { "pair-short" },
            livePhotoChecker: SetChecker(),
            logger: NoopLogger()
        )

        let liveHash = String(repeating: "8b", count: 32)
        let inlineSkipped = await coord.handlePrimaryConfirmed(
            ConfirmedPrimaryItem(
                orderId: 201,
                mediaId: "short-win-live",
                sourceVersion: "1:original",
                bucketId: "cam",
                primaryHash: liveHash,
                captureAtMs: 1_780_000_000_201,
                pairingId: "pair-short",
                alreadyOnDesktop: false,
                allowsVideo: false
            )
        )
        XCTAssertEqual(inlineSkipped, .skipped(.photosOnlyWindow))
        XCTAssertEqual(movSource.resolveCount, 0)
        XCTAssertEqual(uploader.uploadedIds, [])

        let persisted = try XCTUnwrap(store.companionOrder(mediaId: "short-win-live", primaryHash: liveHash))
        XCTAssertEqual(persisted.origin, .live, "短任务窗口内仍应持久保留 .live 优先级记录")
        XCTAssertEqual(persisted.state, .pending)

        let idleSkipped = await coord.runIfAllowed(isForeground: false)
        XCTAssertEqual(idleSkipped, .skipped(.photosOnlyWindow))
        XCTAssertEqual(movSource.resolveCount, 0)

        // 切到允许视频的窗口后，`.live` 伴随单立即顺利补传。
        allowsVideo.set(true)
        let recoveredRes = await coord.runIfAllowed(isForeground: false)
        XCTAssertEqual(
            recoveredRes,
            .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0)
        )
        XCTAssertEqual(uploader.uploadedIds, ["short-win-live"])
        XCTAssertEqual(try store.companionOrder(mediaId: "short-win-live", primaryHash: liveHash)?.state, .confirmed)
    }

    /// PR #2316 #3（CodeRabbit #9）：验证 `handlePrimaryConfirmed` 在等待被抢占旧批次退出的窗口期并发插入 `runIfAllowed`
    /// 与直传交互时，绝不会错乱代次导致 `activeTask` 残留卡死后续排队执行。
    func test_concurrent_inline_live_during_preempt_drain_never_leaks_active_task() async throws {
        let store = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("preempt-leak-db", isDirectory: true), logger: NoopLogger())
        defer { store.close() }

        _ = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: "old-01", primaryHash: String(repeating: "11", count: 32), pairingId: "p-race", origin: .backfill)
        )
        _ = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: "old-02", primaryHash: String(repeating: "22", count: 32), pairingId: "p-race", origin: .backfill)
        )
        _ = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: "old-03", primaryHash: String(repeating: "33", count: 32), pairingId: "p-race", origin: .backfill)
        )

        final class MovSource: OriginalResourceSource, @unchecked Sendable {
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "\(assetId).MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array(resource.assetId.utf8)))
            }
        }
        final class SetChecker: LivePhotoAssetChecking, @unchecked Sendable {
            func livePhotoMediaIds(among mediaIds: [String]) -> Set<String> { Set(mediaIds) }
            func captureAtMs(for mediaId: String) -> Int64 { 1_780_000_000_000 }
        }
        final class RaceGateUploader: CompanionClipUploading, @unchecked Sendable {
            private final class HoldGate: @unchecked Sendable {
                private let lock = NSLock()
                private var released = false
                private var waiters: [CheckedContinuation<Void, Never>] = []

                func wait(onCancel: @escaping @Sendable () -> Void) async {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            let resumeNow = lock.withLock { () -> Bool in
                                if released { return true }
                                waiters.append(cont)
                                return false
                            }
                            if resumeNow {
                                cont.resume()
                            }
                        }
                    } onCancel: {
                        onCancel()
                    }
                }

                func release() {
                    let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                        released = true
                        let list = waiters
                        waiters.removeAll()
                        return list
                    }
                    for cont in toResume {
                        cont.resume()
                    }
                }
            }

            private struct HoldEntry {
                var enteredCont: AsyncStream<Void>.Continuation?
                var cancelledCont: AsyncStream<Void>.Continuation?
                var gate: HoldGate
            }
            private let lock = NSLock()
            var uploadedIds: [String] = []
            private var holds: [String: HoldEntry] = [:]

            func armHold(for mediaId: String) -> (entered: AsyncStream<Void>, cancelled: AsyncStream<Void>) {
                var eCont: AsyncStream<Void>.Continuation!
                let entered = AsyncStream<Void> { eCont = $0 }
                var cCont: AsyncStream<Void>.Continuation!
                let cancelled = AsyncStream<Void> { cCont = $0 }
                lock.withLock {
                    holds[mediaId] = HoldEntry(
                        enteredCont: eCont,
                        cancelledCont: cCont,
                        gate: HoldGate()
                    )
                }
                return (entered, cancelled)
            }

            func releaseHold(for mediaId: String) {
                let gate = lock.withLock { holds[mediaId]?.gate }
                gate?.release()
            }

            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                let matched: (HoldGate, AsyncStream<Void>.Continuation?)? = lock.withLock {
                    guard let entry = holds[order.mediaId], let eCont = entry.enteredCont else { return nil }
                    var updated = entry
                    updated.enteredCont = nil
                    updated.cancelledCont = nil
                    holds[order.mediaId] = updated
                    eCont.yield()
                    eCont.finish()
                    return (entry.gate, entry.cancelledCont)
                }
                if let (gate, cCont) = matched {
                    await gate.wait {
                        cCont?.yield()
                        cCont?.finish()
                    }
                    lock.withLock { _ = holds.removeValue(forKey: order.mediaId) }
                    if Task.isCancelled {
                        return .networkUnavailable
                    }
                }
                lock.withLock { uploadedIds.append(order.mediaId) }
                return .uploaded
            }
        }

        let uploader = RaceGateUploader()
        let coord = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: OriginalFetcher(source: MovSource(), tempRoot: tmpDir.appendingPathComponent("preempt-leak-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg,
                    wifiOnly: false, onUnmetered: true,
                    batteryLow: false, hasPhotoAccess: true
                )
            },
            isForegroundProvider: { true },
            currentPairingId: { "p-race" },
            livePhotoChecker: SetChecker(),
            logger: NoopLogger()
        )

        // 1. batch1 在 old-03（id DESC 最先取）进入上传并持锁挂起；
        //    inlineTask 抢占取消 batch1 后因 HoldGate 未放行而停在 drainingTask 等待；
        //    由于 activeTask 已置 nil，立刻并发启动 batch2 = runIfAllowed() 并捕获 live-race-01（同轮先落库 Pending）；
        //    待 batch2 真实进入 activeTask 上传后依次放行 batch1 与 batch2，确保并发交织彻底完成。
        let batch1Gates = uploader.armHold(for: "old-03")
        let batch2Gates = uploader.armHold(for: "live-race-01")
        let batch1Task = Task { await coord.runIfAllowed(isForeground: true) }
        try await awaitBoundedEvent(stream: batch1Gates.entered, message: "batch1 未按时进入 old-03") {
            batch1Task.cancel()
            uploader.releaseHold(for: "old-03")
        }

        let inlineHash = String(repeating: "9f", count: 32)
        let inlineTask = Task {
            await coord.handlePrimaryConfirmed(
                ConfirmedPrimaryItem(
                    orderId: 301,
                    mediaId: "live-race-01",
                    sourceVersion: "1:original",
                    bucketId: "cam",
                    primaryHash: inlineHash,
                    captureAtMs: 1_780_000_000_301,
                    pairingId: "p-race"
                )
            )
        }
        try await awaitBoundedEvent(stream: batch1Gates.cancelled, message: "handlePrimaryConfirmed 未按时抢占取消 batch1") {
            uploader.releaseHold(for: "old-03")
            inlineTask.cancel()
        }

        let batch2Task = Task { await coord.runIfAllowed(isForeground: true) }
        try await awaitBoundedEvent(stream: batch2Gates.entered, message: "batch2 未能在 draining 窗口期启动并进入 live-race-01") {
            uploader.releaseHold(for: "live-race-01")
            uploader.releaseHold(for: "old-03")
            batch2Task.cancel()
        }

        // 先放行 batch1（让 inlineTask 醒来并抢占取消正在上传的 batch2），再放行 batch2。
        uploader.releaseHold(for: "old-03")
        try await awaitBoundedEvent(stream: batch2Gates.cancelled, message: "inlineTask 未按时抢占取消并发启动的 batch2") {
            uploader.releaseHold(for: "live-race-01")
            batch2Task.cancel()
        }
        uploader.releaseHold(for: "live-race-01")

        let inlineRes = await inlineTask.value
        let _ = await batch1Task.value
        let _ = await batch2Task.value

        XCTAssertEqual(inlineRes, .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0))
        XCTAssertEqual(try store.companionOrder(mediaId: "live-race-01", primaryHash: inlineHash)?.state, .confirmed)
        let activeAfterDrain = await coord.hasActiveTask
        XCTAssertFalse(activeAfterDrain, "直传与并发 runIfAllowed 交织后绝不可残留已完成却未清空的 activeTask")

        // 2. 验证 inlineLiveTask 正在运行时调用 runIfAllowed() 同样不会破坏或泄漏 activeTask；
        //    完成后下一次 runIfAllowed 必须实际排空全部剩余队列。
        let inline2Hash = String(repeating: "8e", count: 32)
        let inline2Gates = uploader.armHold(for: "live-race-02")
        let inline2Task = Task {
            await coord.handlePrimaryConfirmed(
                ConfirmedPrimaryItem(
                    orderId: 302,
                    mediaId: "live-race-02",
                    sourceVersion: "1:original",
                    bucketId: "cam",
                    primaryHash: inline2Hash,
                    captureAtMs: 1_780_000_000_302,
                    pairingId: "p-race"
                )
            )
        }
        try await awaitBoundedEvent(stream: inline2Gates.entered, message: "inline2 未按时进入 live-race-02") {
            uploader.releaseHold(for: "live-race-02")
            inline2Task.cancel()
        }
        let overlapRes = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(overlapRes, .empty)
        let activeDuringInline2 = await coord.hasActiveTask
        XCTAssertFalse(activeDuringInline2)
        uploader.releaseHold(for: "live-race-02")
        let inline2Res = await inline2Task.value
        XCTAssertEqual(inline2Res, .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 0))

        let remainingDrain = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(remainingDrain, .processed(confirmed: 3, skippedEdited: 0, failed: 0, deferred: 0))
        let activeFinal = await coord.hasActiveTask
        XCTAssertFalse(activeFinal)
        XCTAssertEqual(try store.companionOrder(mediaId: "old-01", primaryHash: String(repeating: "11", count: 32))?.state, .confirmed)
        XCTAssertEqual(try store.companionOrder(mediaId: "old-02", primaryHash: String(repeating: "22", count: 32))?.state, .confirmed)
        XCTAssertEqual(try store.companionOrder(mediaId: "old-03", primaryHash: String(repeating: "33", count: 32))?.state, .confirmed)
    }

    /// PR #2316 #4（CodeRabbit Major #10）：若静图确认后照片被编辑导致当前资产 `sourceVersion` 不匹配，
    /// 绝不允许提取或将新版 `.MOV` 错配上传到旧 `primaryHash` 之下。
    func test_edited_live_photo_version_mismatch_never_uploads_new_mov_under_stale_primary_hash() async throws {
        let store = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("version-guard-db", isDirectory: true), logger: NoopLogger())
        defer { store.close() }

        let oldMedia = "edited-live-asset"
        let staleHash = String(repeating: "3a", count: 32)
        let updatedHash = String(repeating: "4b", count: 32)
        let toctouMedia = "toctou-edited-asset"
        let toctouHash = String(repeating: "5c", count: 32)
        let unreadableMedia = "unreadable-ver-asset"
        let unreadableHash = String(repeating: "6d", count: 32)
        let cleanMedia = "clean-ver-asset"
        let cleanHash = String(repeating: "7e", count: 32)

        _ = try store.insert(
            NewOrder(mediaId: oldMedia, sourceVersion: "v1-old", bucketId: "cam", contentHash: staleHash, state: .confirmed, pairingId: "p-ver")
        )
        let staleComp = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: oldMedia, primaryHash: staleHash, pairingId: "p-ver", origin: .backfill)
        )
        _ = try store.insert(
            NewOrder(mediaId: oldMedia, sourceVersion: "v2-edited", bucketId: "cam", contentHash: updatedHash, state: .confirmed, pairingId: "p-ver")
        )
        let updatedComp = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: oldMedia, primaryHash: updatedHash, pairingId: "p-ver", origin: .backfill)
        )

        final class MovSource: OriginalResourceSource, @unchecked Sendable {
            private let lock = NSLock()
            var resolvedAssets: [String] = []
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                lock.withLock { resolvedAssets.append(assetId) }
                return .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "\(assetId).MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array(resource.assetId.utf8)))
            }
        }
        final class VersionScriptChecker: LivePhotoAssetChecking, @unchecked Sendable {
            private let lock = NSLock()
            private var scripts: [String: [LivePhotoVersionCheckResult]] = [:]
            func setScript(_ mediaId: String, expectedVersion: String, results: [LivePhotoVersionCheckResult]) {
                lock.withLock { scripts["\(mediaId)|\(expectedVersion)"] = results }
            }
            func livePhotoMediaIds(among mediaIds: [String]) -> Set<String> { Set(mediaIds) }
            func captureAtMs(for mediaId: String) -> Int64 { 1_780_000_000_000 }
            func verifySourceVersion(for mediaId: String, expectedVersion: String) async -> LivePhotoVersionCheckResult {
                lock.withLock {
                    let key = "\(mediaId)|\(expectedVersion)"
                    guard var list = scripts[key], !list.isEmpty else { return .matches }
                    if list.count > 1 {
                        let first = list.removeFirst()
                        scripts[key] = list
                        return first
                    }
                    return list[0]
                }
            }
        }
        final class RecordingUploader: CompanionClipUploading, @unchecked Sendable {
            private let lock = NSLock()
            var uploadedPrimaryHashes: [String] = []
            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                lock.withLock { uploadedPrimaryHashes.append(order.primaryHash) }
                return .uploaded
            }
        }

        let checker = VersionScriptChecker()
        checker.setScript(oldMedia, expectedVersion: "v1-old", results: [.mismatched])
        checker.setScript(oldMedia, expectedVersion: "v2-edited", results: [.matches])
        // 提取前版本尚匹配，提取完 MOV 后上传前被用户编辑导致版本不再匹配（TOCTOU）。
        checker.setScript(toctouMedia, expectedVersion: "v-toctou", results: [.matches, .mismatched])
        checker.setScript(unreadableMedia, expectedVersion: "v-unreadable", results: [.unreadable])

        let movSource = MovSource()
        let uploader = RecordingUploader()
        let coord = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: OriginalFetcher(source: movSource, tempRoot: tmpDir.appendingPathComponent("version-guard-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg,
                    wifiOnly: false, onUnmetered: true,
                    batteryLow: false, hasPhotoAccess: true
                )
            },
            isForegroundProvider: { true },
            currentPairingId: { "p-ver" },
            livePhotoChecker: checker,
            logger: NoopLogger()
        )

        // 1. 提取前已不匹配的旧版 v1-old：跳过且绝不把当前新版 MOV 配给 staleHash；新版 v2-edited 正常上传。
        let batchRes = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(batchRes, .processed(confirmed: 1, skippedEdited: 1, failed: 0, deferred: 0))
        XCTAssertEqual(try store.companionOrder(staleComp.id)?.state, .skippedEdited)
        XCTAssertEqual(try store.companionOrder(updatedComp.id)?.state, .confirmed)
        XCTAssertEqual(uploader.uploadedPrimaryHashes, [updatedHash])

        // 2. 提取 MOV 过程中被编辑（TOCTOU）：虽拉了文件但上传前二次核验拦截，绝不上送桌面。
        let toctouRes = await coord.handlePrimaryConfirmed(
            ConfirmedPrimaryItem(
                orderId: 401,
                mediaId: toctouMedia,
                sourceVersion: "v-toctou",
                bucketId: "cam",
                primaryHash: toctouHash,
                captureAtMs: 1_780_000_000_401,
                pairingId: "p-ver"
            )
        )
        XCTAssertEqual(toctouRes, .processed(confirmed: 0, skippedEdited: 1, failed: 0, deferred: 0))
        XCTAssertEqual(try store.companionOrder(mediaId: toctouMedia, primaryHash: toctouHash)?.state, .skippedEdited)
        XCTAssertFalse(uploader.uploadedPrimaryHashes.contains(toctouHash))

        // 3. 版本临时不可读（.unreadable）：既不误配也不误标 skippedEdited，而是留待后续重试并继续同批后续订单。
        _ = try store.insert(
            NewOrder(mediaId: cleanMedia, sourceVersion: "v-clean", bucketId: "cam", contentHash: cleanHash, state: .confirmed, pairingId: "p-ver")
        )
        _ = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: cleanMedia, primaryHash: cleanHash, pairingId: "p-ver", origin: .backfill)
        )
        _ = try store.insert(
            NewOrder(mediaId: unreadableMedia, sourceVersion: "v-unreadable", bucketId: "cam", contentHash: unreadableHash, state: .confirmed, pairingId: "p-ver")
        )
        _ = try store.upsertCompanionOrder(
            NewCompanionOrder(mediaId: unreadableMedia, primaryHash: unreadableHash, pairingId: "p-ver", origin: .backfill)
        )

        let unreadableRes = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(unreadableRes, .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 1))
        XCTAssertEqual(try store.companionOrder(mediaId: unreadableMedia, primaryHash: unreadableHash)?.state, .pending)
        XCTAssertEqual(try store.companionOrder(mediaId: cleanMedia, primaryHash: cleanHash)?.state, .confirmed)
    }

    /// PR #2316 #5（CodeRabbit Major #11）：队首照片从 iCloud 拉取 MOV 返回 `.network` 失败时，
    /// 应仅保留该单 `.pending` 并继续完成本批后续已有本地 MOV 的订单，不因单张提取失败中止整批。
    func test_single_item_icloud_network_fetch_failure_continues_batch_for_local_items() async throws {
        let store = try SQLiteOrderStore(directory: tmpDir.appendingPathComponent("per-item-defer-db", isDirectory: true), logger: NoopLogger())
        defer { store.close() }

        // Phase 2 backfill 按 id DESC 消费：先 old-03（iCloud 网络失败），接着 old-02、old-01（均在本地）。
        let h1 = String(repeating: "a1", count: 32)
        let h2 = String(repeating: "a2", count: 32)
        let h3 = String(repeating: "a3", count: 32)
        _ = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "old-01", primaryHash: h1, pairingId: "p-def", origin: .backfill))
        _ = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "old-02", primaryHash: h2, pairingId: "p-def", origin: .backfill))
        _ = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "old-03", primaryHash: h3, pairingId: "p-def", origin: .backfill))

        final class PartialCloudMovSource: OriginalResourceSource, @unchecked Sendable {
            let networkFailIds: Set<String>
            private let lock = NSLock()
            var attemptedIds: [String] = []
            init(networkFailIds: Set<String>) { self.networkFailIds = networkFailIds }
            func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { throw OriginalFetchFailure.sourceMissing }
            func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution {
                lock.withLock { attemptedIds.append(assetId) }
                if networkFailIds.contains(assetId) {
                    throw OriginalFetchFailure.network(reason: "iCloud download offline")
                }
                return .resource(OriginalResourceInfo(
                    assetId: assetId,
                    originalFilename: "\(assetId).MOV",
                    uniformTypeIdentifier: "com.apple.quicktime-movie",
                    resourceType: .pairedVideo
                ))
            }
            func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
                try chunk(Data([0x00, 0x00, 0x00, 0x14] + Array("ftypqt  ".utf8) + Array(resource.assetId.utf8)))
            }
        }
        final class RecordingUploader: CompanionClipUploading, @unchecked Sendable {
            private let lock = NSLock()
            var uploadedIds: [String] = []
            func uploadCompanionClip(order: CompanionOrder, fileURL: URL, companionHash: String) async -> CompanionUploadOutcome {
                lock.withLock { uploadedIds.append(order.mediaId) }
                return .uploaded
            }
        }

        let source = PartialCloudMovSource(networkFailIds: ["old-03", "live-01"])
        let uploader = RecordingUploader()
        let coord = LivePhotoBackfillCoordinator(
            store: store,
            fetcher: OriginalFetcher(source: source, tempRoot: tmpDir.appendingPathComponent("per-item-defer-tmp", isDirectory: true)),
            hasher: FfiHasher(),
            uploader: uploader,
            conditions: { fg in
                LivePhotoBackfillConditions(
                    paired: true, pausedByUser: false, autoRuleEnabled: true,
                    backgroundBackupEnabled: true, isForeground: fg,
                    wifiOnly: false, onUnmetered: true,
                    batteryLow: false, hasPhotoAccess: true
                )
            },
            isForegroundProvider: { true },
            currentPairingId: { "p-def" },
            logger: NoopLogger()
        )

        let backfillResult = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(backfillResult, .processed(confirmed: 2, skippedEdited: 0, failed: 0, deferred: 1))
        XCTAssertEqual(try store.companionOrder(mediaId: "old-03", primaryHash: h3)?.state, .pending)
        XCTAssertEqual(try store.companionOrder(mediaId: "old-02", primaryHash: h2)?.state, .confirmed)
        XCTAssertEqual(try store.companionOrder(mediaId: "old-01", primaryHash: h1)?.state, .confirmed)
        XCTAssertEqual(uploader.uploadedIds, ["old-02", "old-01"])

        // Phase 1 (.live) 同理：live-01 iCloud 提取失败时不阻塞 live-02 本地上传。
        let lh1 = String(repeating: "b1", count: 32)
        let lh2 = String(repeating: "b2", count: 32)
        _ = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "live-01", primaryHash: lh1, pairingId: "p-def", origin: .live))
        _ = try store.upsertCompanionOrder(NewCompanionOrder(mediaId: "live-02", primaryHash: lh2, pairingId: "p-def", origin: .live))

        let liveResult = await coord.runIfAllowed(isForeground: true)
        XCTAssertEqual(liveResult, .processed(confirmed: 1, skippedEdited: 0, failed: 0, deferred: 1))
        XCTAssertEqual(try store.companionOrder(mediaId: "live-01", primaryHash: lh1)?.state, .pending)
        XCTAssertEqual(try store.companionOrder(mediaId: "live-02", primaryHash: lh2)?.state, .confirmed)
    }

    // MARK: - Helpers
}

private final class LockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []
    func append(_ element: Element) { lock.withLock { storage.append(element) } }
    var values: [Element] { lock.withLock { storage } }
}

private struct TestWaitTimeoutError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func awaitBoundedValue<T: Sendable>(
    seconds: Double = 15.0,
    message: String,
    onTimeout: @escaping @Sendable () -> Void = {},
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            onTimeout()
            throw TestWaitTimeoutError(message: message)
        }
        guard let first = try await group.next() else {
            throw TestWaitTimeoutError(message: message)
        }
        group.cancelAll()
        return first
    }
}

private func awaitBoundedEvent(
    seconds: Double = 15.0,
    stream: AsyncStream<Void>,
    message: String,
    onTimeout: @escaping @Sendable () -> Void = {}
) async throws {
    try await awaitBoundedValue(seconds: seconds, message: message, onTimeout: onTimeout) {
        for await _ in stream {
            return
        }
        throw TestWaitTimeoutError(message: "\(message) (stream closed without event)")
    }
}

private final class StubLocalOriginalReader: LocalOriginalReading, @unchecked Sendable {
    let payloadByMediaId: [String: Data]
    init(payloadByMediaId: [String: Data]) { self.payloadByMediaId = payloadByMediaId }
    func thumb(mediaId: String, sourceVersion: String, isVideo: Bool, maxPx: Int) async -> UIImage? { nil }
    func copy(mediaId: String, sourceVersion: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        guard let data = payloadByMediaId[mediaId] else { return false }
        do {
            try data.write(to: dest, options: .atomic)
            progress(1.0)
            return true
        } catch {
            return false
        }
    }
}

private final class LockedInt64: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Int64
    init(_ initial: Int64) { storage = initial }
    var value: Int64 { lock.withLock { storage } }
    func add(_ delta: Int64) { lock.withLock { storage += delta } }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool
    init(_ initial: Bool) { flag = initial }
    var value: Bool { lock.withLock { flag } }
    func set(_ next: Bool) { lock.withLock { flag = next } }
}

private final class SpyRemoteVideoRangeStreamOpener: RemoteVideoRangeStreamOpening, @unchecked Sendable {
    let payload: Data
    let onRead: (@Sendable (UInt64) -> Void)?
    private let lock = NSLock()
    private var _openCount = 0
    private var _readCount = 0
    private var _cancelCount = 0
    private var _shutdownCount = 0
    private var _reads: [(UInt64, UInt64)] = []
    private var _declaredSizes: [Int64] = []

    init(payload: Data, onRead: (@Sendable (UInt64) -> Void)? = nil) {
        self.payload = payload
        self.onRead = onRead
    }

    var openCount: Int { lock.withLock { _openCount } }
    var totalReadCount: Int { lock.withLock { _readCount } }
    var cancelCount: Int { lock.withLock { _cancelCount } }
    var shutdownCount: Int { lock.withLock { _shutdownCount } }
    var recordedReads: [(UInt64, UInt64)] { lock.withLock { _reads } }
    var recordedDeclaredSizes: [Int64] { lock.withLock { _declaredSizes } }

    func openStream(hash: String, declaredSize: Int64) async throws -> any RemoteVideoRangeStreamHandle {
        lock.withLock {
            _openCount += 1
            _declaredSizes.append(declaredSize)
        }
        return Handle(owner: self, payload: payload)
    }

    private final class Handle: RemoteVideoRangeStreamHandle, @unchecked Sendable {
        let owner: SpyRemoteVideoRangeStreamOpener
        let payload: Data
        var totalSize: UInt64 { UInt64(payload.count) }
        private let lock = NSLock()
        private var closed = false

        init(owner: SpyRemoteVideoRangeStreamOpener, payload: Data) {
            self.owner = owner
            self.payload = payload
        }

        func readRange(offset: UInt64, length: UInt64) throws -> Data {
            owner.onRead?(offset)
            owner.lock.withLock {
                owner._readCount += 1
                owner._reads.append((offset, length))
            }
            let start = Int(offset)
            guard start < payload.count else { return Data() }
            let end = min(start + Int(length), payload.count)
            return payload.subdata(in: start..<end)
        }

        func cancelInFlight() {
            owner.lock.withLock { owner._cancelCount += 1 }
        }

        func shutdown() {
            let shouldCount = lock.withLock { () -> Bool in
                if closed { return false }
                closed = true
                return true
            }
            if shouldCount {
                owner.lock.withLock { owner._shutdownCount += 1 }
            }
        }
    }
}

private final class FakeCompanionFlowDesktop: FlowDesktop, @unchecked Sendable {
    let capabilities: [String]
    let offerCompletesImmediately: Bool
    private let lock = NSLock()
    private var _helloCalls = 0
    private var _statusCalls = 0
    private var _offers: [FlowFetchRequest] = []
    private var _offeredBySeq: [UInt64: FlowFetchRequest] = [:]

    init(capabilities: [String], offerCompletesImmediately: Bool) {
        self.capabilities = capabilities
        self.offerCompletesImmediately = offerCompletesImmediately
    }

    var helloCalls: Int { lock.withLock { _helloCalls } }
    var statusCalls: Int { lock.withLock { _statusCalls } }
    var offeredRequests: [FlowFetchRequest] { lock.withLock { _offers } }

    func hello() async throws -> Hello {
        lock.withLock { _helloCalls += 1 }
        return Hello(protoVer: ProtoVersion.current, capabilities: capabilities, deviceName: "TestMac", pairingId: "pair-2264")
    }

    func offer(_ request: FlowFetchRequest) async throws -> FlowStatusReply {
        lock.withLock {
            _offers.append(request)
            _offeredBySeq[request.queueSequence] = request
        }
        if offerCompletesImmediately {
            return FlowStatusReply(
                state: "completed",
                receipt: FlowCompletionReceipt(
                    queueSequence: request.queueSequence,
                    receiptId: "rcpt-\(request.queueSequence)",
                    pairingId: request.pairingId,
                    leaseToken: request.leaseToken,
                    contentHash: request.contentHash
                ),
                taskRunning: false
            )
        }
        return FlowStatusReply(state: "active", receipt: nil, taskRunning: true)
    }

    func status(_ tuple: FlowTupleRef) async throws -> FlowStatusReply {
        let req = lock.withLock { () -> FlowFetchRequest? in
            _statusCalls += 1
            return _offeredBySeq[tuple.queueSequence]
        }
        return FlowStatusReply(
            state: "completed",
            receipt: FlowCompletionReceipt(
                queueSequence: tuple.queueSequence,
                receiptId: "rcpt-\(tuple.queueSequence)",
                pairingId: tuple.pairingId,
                leaseToken: tuple.leaseToken,
                contentHash: req?.contentHash ?? ""
            ),
            taskRunning: false
        )
    }

    func suspendFetch(_ tuple: FlowTupleRef) async throws {}
    func cancelTuple(_ tuple: FlowTupleRef) async throws {}
    func auditSubmit(_ events: [FlowAuditEvent]) async throws -> FlowAuditAccepted { FlowAuditAccepted(eventIds: []) }
    func presence(_ query: BackupPresenceQuery) async throws -> BackupMissing { BackupMissing(hashes: []) }
}

private final class FakeRangeSession: NSObject, VideoRangeStreamSession, @unchecked Sendable {
    let playbackURL: URL
    var resourceLoaderDelegate: (any AVAssetResourceLoaderDelegate)? { nil }
    private let lock = NSLock()
    var cancelCount = 0
    var closeCount = 0

    init(url: URL) { self.playbackURL = url }
    func cancelInFlight() { lock.withLock { cancelCount += 1 } }
    func close() { lock.withLock { closeCount += 1 } }
}

private final class FakeRangeLoopbackProvider: VideoRangeLoopbackProviding, @unchecked Sendable {
    let session: FakeRangeSession
    private let lock = NSLock()
    var openCount = 0

    init(session: FakeRangeSession) { self.session = session }
    func openSession(target: VideoRangeStreamTarget) async throws -> (any VideoRangeStreamSession)? {
        lock.withLock { openCount += 1 }
        return session
    }
}

private final class FailingRangeLoopbackProvider: VideoRangeLoopbackProviding, @unchecked Sendable {
    let error: Error
    init(error: Error) { self.error = error }
    func openSession(target: VideoRangeStreamTarget) async throws -> (any VideoRangeStreamSession)? {
        throw error
    }
}

private final class DummyTimelineSource: TimelineSource, @unchecked Sendable {
    func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage { .init(items: [], nextCursor: nil) }
    func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { UIImage() }
    func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
    func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL {
        throw LiveTimeline.Failure.notPaired
    }
}

private final class StubLiveTimeline: TimelineSource, @unchecked Sendable {
    let stillURL: URL
    let clipURL: URL
    init(stillURL: URL, clipURL: URL) {
        self.stillURL = stillURL
        self.clipURL = clipURL
    }
    func page(cursor: String?, reason: TimelinePageReason) async throws -> PPass.TimelinePage { .init(items: [], nextCursor: nil) }
    func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage { UIImage() }
    func cachedOriginal(_ item: TimelineItem) -> URL? { nil }
    func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL { stillURL }
    func motionClipFile(_ item: TimelineItem) async throws -> URL? { clipURL }
}

private final class FakeLivePhotoViewing: LivePhotoViewing, @unchecked Sendable {
    let synthesized: AnyObject?
    init(synthesized: AnyObject?) { self.synthesized = synthesized }
    @MainActor func synthesizeLivePhoto(stillImageURL: URL, pairedVideoURL: URL, placeholderImage: UIImage?) async -> AnyObject? {
        synthesized
    }
    @MainActor func makeLivePhotoView(livePhoto: AnyObject, muted: Bool, onEnded: @escaping () -> Void) -> AnyView {
        AnyView(Color.clear)
    }
}
