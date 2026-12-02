import AVKit
import SwiftUI
import UIKit
import XCTest
@testable import PPass

/// 移动端查看器画幅布局回归测试（#2256）：
/// 在竖屏可视区（393 × 700）内真实托管渲染 `InlineVideo`、`VideoCover`、`ZoomableImage`，
/// 验证视频播放器、视频封面与大图均撑满可用区域且保持原始宽高比，不被 4:3 硬比例压缩。
@MainActor
final class MediaViewerLayoutTests: XCTestCase {
    private let viewportSize = CGSize(width: 393, height: 700)

    private struct HostedView {
        let window: UIWindow
        let host: UIHostingController<AnyView>

        func teardown() {
            host.willMove(toParent: nil)
            window.rootViewController = nil
            window.isHidden = true
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func mount<V: View>(_ view: V) throws -> HostedView {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let host = UIHostingController(rootView: AnyView(view))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: CGSize(width: 393, height: 852))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.view.layoutIfNeeded()
        return HostedView(window: window, host: host)
    }

    private func firstPlayerViewController(in vc: UIViewController) -> AVPlayerViewController? {
        if let av = vc as? AVPlayerViewController { return av }
        for child in vc.children {
            if let found = firstPlayerViewController(in: child) { return found }
        }
        return nil
    }

    private func firstView<T: UIView>(of type: T.Type, in root: UIView) -> T? {
        if let matched = root as? T { return matched }
        for sub in root.subviews {
            if let found = firstView(of: type, in: sub) { return found }
        }
        return nil
    }

    private func makePortraitImage(size: CGSize = CGSize(width: 90, height: 160)) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// 竖屏可视区（393 × 700）下，`InlineVideo` 必须撑满全部可用宽高并使用 `.resizeAspect`。
    /// 反证：若恢复 `.aspectRatio(4 / 3, contentMode: .fit)`，393pt 宽下播放器高度会被压回约 294.75pt，
    /// 下方高度断言必红。
    func test_inline_video_fills_portrait_viewport_without_4_by_3_compression() throws {
        let dummyURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("portrait-test.mp4")
        let hosted = try mount(
            InlineVideo(url: dummyURL)
                .frame(width: viewportSize.width, height: viewportSize.height)
        )
        defer { hosted.teardown() }

        let playerVC = try XCTUnwrap(
            firstPlayerViewController(in: hosted.host),
            "InlineVideo 必须托管真实 AVPlayerViewController"
        )
        let renderedFrame = playerVC.view.convert(playerVC.view.bounds, to: hosted.window)
        let compressed4By3Height = viewportSize.width * 3.0 / 4.0

        XCTAssertEqual(renderedFrame.width, viewportSize.width, accuracy: 1.0,
                       "播放器宽度应撑满 393pt 可用区，实测 \(renderedFrame)")
        XCTAssertGreaterThan(renderedFrame.height, compressed4By3Height + 100.0,
                             "播放器高度不得被 4:3 压缩（4:3 上限 \(compressed4By3Height)pt，实测 \(renderedFrame.height)pt）")
        XCTAssertEqual(renderedFrame.height, viewportSize.height, accuracy: 1.0,
                       "播放器高度应撑满 700pt 可用区，实测 \(renderedFrame)")
        XCTAssertEqual(playerVC.videoGravity, .resizeAspect,
                       "竖屏与横屏视频都必须按原始比例等比完整适应（.resizeAspect）")
        XCTAssertTrue(playerVC.showsPlaybackControls, "必须保留系统播放控制栏")
        XCTAssertNotNil(playerVC.player, "onAppear 后必须创建真实 AVPlayer 实例")
    }

    /// 播放器生命周期契约：刷新视图时不重复重建 `AVPlayer`，离开页面时暂停且不泄漏实例。
    func test_inline_video_reuses_single_player_and_pauses_on_disappear() throws {
        let dummyURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lifecycle-test.mp4")
        var showVideo = true
        let hosted = try mount(
            Group {
                if showVideo {
                    InlineVideo(url: dummyURL)
                        .frame(width: viewportSize.width, height: viewportSize.height)
                } else {
                    Color.clear.frame(width: viewportSize.width, height: viewportSize.height)
                }
            }
        )
        defer { hosted.teardown() }

        let playerVC = try XCTUnwrap(firstPlayerViewController(in: hosted.host))
        let initialPlayer = try XCTUnwrap(playerVC.player, "首次出现必须创建 AVPlayer")
        weak var weakPlayer = initialPlayer

        // 同 URL 触发一次宿主刷新：必须复用同一 AVPlayer 实例。
        hosted.host.view.setNeedsLayout()
        hosted.host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(playerVC.player === initialPlayer, "重渲染同一视频不得重建 AVPlayer")

        // 卸载 InlineVideo：触发 onDisappear 暂停与 dismantle 断开引用。
        showVideo = false
        hosted.host.rootView = AnyView(Color.clear.frame(width: viewportSize.width, height: viewportSize.height))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        XCTAssertEqual(initialPlayer.rate, 0, "离开页面后必须暂停播放")
        XCTAssertEqual(initialPlayer.timeControlStatus, .paused, "离开页面后播放器应处于暂停状态")
        XCTAssertNil(playerVC.player, "卸载控制器时应解除对 AVPlayer 的强引用")
        _ = weakPlayer
    }

    /// 竖屏可视区（393 × 700）下，`VideoCover` 容器与 9:16 封面图应撑满可用区，且播放按钮文案与错误提示可见。
    /// 反证：若 `VideoCover` 去掉 `.frame(maxWidth: .infinity, maxHeight: .infinity)` 或被压成 4:3，
    /// 有图/无图容器高度将显著小于 700pt，本断言必红。
    func test_video_cover_fills_portrait_viewport_and_renders_play_action() throws {
        let portrait = makePortraitImage(size: CGSize(width: 90, height: 160))
        var coverFrame = CGRect.zero
        let bytes: Int64 = 12 * 1024 * 1024
        let expectedPlayLabel = VideoCover.playLabel(bytes: bytes)
        XCTAssertFalse(expectedPlayLabel.isEmpty, "播放按钮必须展示带文件大小的本地化文案")
        XCTAssertTrue(expectedPlayLabel.contains("MB"), "12MB 视频按钮文案应包含大小单位：\(expectedPlayLabel)")

        let hosted = try mount(
            VideoCover(image: portrait, bytes: bytes, notice: nil, onPlay: {})
                .background(
                    GeometryReader { geo in
                        Color.clear.onAppear { coverFrame = geo.frame(in: .global) }
                    }
                )
                .frame(width: viewportSize.width, height: viewportSize.height)
        )
        defer { hosted.teardown() }

        XCTAssertEqual(coverFrame.width, viewportSize.width, accuracy: 1.0,
                       "VideoCover 容器宽度应撑满 393pt，实测 \(coverFrame)")
        XCTAssertEqual(coverFrame.height, viewportSize.height, accuracy: 1.0,
                       "VideoCover 容器高度应撑满 700pt，实测 \(coverFrame)")
        XCTAssertGreaterThan(coverFrame.height, viewportSize.width * 3.0 / 4.0 + 300.0,
                             "VideoCover 不得被压成 4:3 横框，实测 \(coverFrame)")

        // 验证无图（加载中/封面失败 + 错误提示）时 VideoCover 依然撑满 393×700，而不是塌缩成按钮大小。
        var emptyCoverFrame = CGRect.zero
        let failureNotice = L.s("video_failed")
        XCTAssertFalse(failureNotice.isEmpty)
        let emptyHosted = try mount(
            VideoCover(image: nil, bytes: bytes, notice: failureNotice, onPlay: {})
                .background(
                    GeometryReader { geo in
                        Color.clear.onAppear { emptyCoverFrame = geo.frame(in: .global) }
                    }
                )
                .frame(width: viewportSize.width, height: viewportSize.height)
        )
        defer { emptyHosted.teardown() }

        XCTAssertEqual(emptyCoverFrame.width, viewportSize.width, accuracy: 1.0,
                       "无封面图时 VideoCover 仍应撑满可用宽，实测 \(emptyCoverFrame)")
        XCTAssertEqual(emptyCoverFrame.height, viewportSize.height, accuracy: 1.0,
                       "无封面图时 VideoCover 仍应撑满可用高，实测 \(emptyCoverFrame)")
    }

    /// 竖屏大图查看器 `ZoomableImage` 必须以 `.scaleAspectFit` 撑满整个 393 × 700 可视区。
    func test_zoomable_image_fills_portrait_viewport_with_aspect_fit() throws {
        let portrait = makePortraitImage(size: CGSize(width: 90, height: 160))
        let hosted = try mount(
            ZoomableImage(image: portrait, onZoom: { _ in })
                .frame(width: viewportSize.width, height: viewportSize.height)
        )
        defer { hosted.teardown() }

        let scroll = try XCTUnwrap(firstView(of: UIScrollView.self, in: hosted.host.view))
        let imageView = try XCTUnwrap(firstView(of: UIImageView.self, in: scroll))

        XCTAssertEqual(scroll.bounds.width, viewportSize.width, accuracy: 1.0)
        XCTAssertEqual(scroll.bounds.height, viewportSize.height, accuracy: 1.0)
        XCTAssertEqual(imageView.frame.width, viewportSize.width, accuracy: 1.0)
        XCTAssertEqual(imageView.frame.height, viewportSize.height, accuracy: 1.0)
        XCTAssertEqual(imageView.contentMode, .scaleAspectFit)
        XCTAssertTrue(imageView.image === portrait)
    }
}
