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

        let model = LivePhotoPlaybackModel(item: item, timeline: timeline, livePhotoViewing: bridge)
        XCTAssertEqual(model.phase, .still)

        model.play(stillImage: UIImage(), muted: true)
        let deadline = Date().addingTimeInterval(3)
        while model.phase != .playingSynthesized, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.phase, .playingSynthesized)
        XCTAssertNotNil(model.synthesizedLivePhoto)

        // 播完立即退回清晰静图，不留假 LIVE 空白帧。
        model.onPlaybackEnded()
        XCTAssertEqual(model.phase, .still)
        XCTAssertNil(model.synthesizedLivePhoto)

        // 若无法合成 PHLivePhoto（如嵌入式 Motion Photo），退回静音片段回放，失败时退回静图并给轻提示。
        let fallbackBridge = FakeLivePhotoViewing(synthesized: nil)
        let fallbackModel = LivePhotoPlaybackModel(item: item, timeline: timeline, livePhotoViewing: fallbackBridge)
        fallbackModel.play(stillImage: UIImage(), muted: true)
        let clipDeadline = Date().addingTimeInterval(3)
        while Date() < clipDeadline {
            if case .playingClip = fallbackModel.phase { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard case .playingClip(let playedURL) = fallbackModel.phase else {
            return XCTFail("无法合成 PHLivePhoto 时应退回片段回放，实测 \(fallbackModel.phase)")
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

        func renderThumbPNG(_ item: TimelineItem) -> Data? {
            let renderer = ImageRenderer(
                content: Thumb(item: item, timeline: DummyTimelineSource())
                    .frame(width: 120, height: 120)
            )
            renderer.scale = 1
            return renderer.uiImage?.pngData()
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
        XCTAssertTrue(ThreeBucketCache.isManagedCacheFile(clipURL1), "动图片段必须落盘入三桶缓存桶 2")
        XCTAssertEqual(cache.usedBytes(for: .large1440), Int64(clipPayload.count), "桶 2 必须计量动图片段")
        XCTAssertEqual(cache.usedBytes(for: .videoSegments), 0, "动图片段绝不能抢占桶 3")

        // 2. 播完/停止后桶 2 缓存保留，重复回放 0 网络命中桶 2。
        playback.onPlaybackEnded()
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipURL1.path), "退出观看后桶 2 动图片段必须保留供重复回放")

        await playback.playAndWait(stillImage: UIImage(), muted: true)
        guard case .playingClip(let clipURL2) = playback.phase else {
            return XCTFail("expected cached playingClip on replay, got \(playback.phase)")
        }
        XCTAssertEqual(clipURL2, clipURL1)
        XCTAssertEqual(opener.openCount, 1, "重复回放必须命中桶 2 缓存，0 次远端 Range 打开")
        XCTAssertEqual(fullDownloadCount.value, 0)
        playback.stop()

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
        let nativeProvider = try NativeProvider(root: providerRoot)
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
        let nativeProvider = try NativeProvider(root: providerRoot)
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

    // MARK: - Helpers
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
    private let lock = NSLock()
    private var _openCount = 0
    private var _readCount = 0
    private var _cancelCount = 0
    private var _shutdownCount = 0
    private var _reads: [(UInt64, UInt64)] = []

    init(payload: Data) { self.payload = payload }

    var openCount: Int { lock.withLock { _openCount } }
    var totalReadCount: Int { lock.withLock { _readCount } }
    var cancelCount: Int { lock.withLock { _cancelCount } }
    var shutdownCount: Int { lock.withLock { _shutdownCount } }
    var recordedReads: [(UInt64, UInt64)] { lock.withLock { _reads } }

    func openStream(hash: String, declaredSize: Int64) async throws -> any RemoteVideoRangeStreamHandle {
        lock.withLock { _openCount += 1 }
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
