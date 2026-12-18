import PPassCore
import SwiftUI
import UIKit

/// `#2424` 浮岛按钮与容器真实渲染坐标偏好键（供单测验证 ≥44pt 触控热区，不传任何文案字符串）。
struct ViewerDockFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, rhs in rhs })
    }
}

private extension View {
    func measureDockFrame(_ id: String) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ViewerDockFramePreferenceKey.self,
                    value: [id: proxy.frame(in: .global)]
                )
            }
        )
    }
}

/// `#2424` 布局 C 单层浮岛胶囊专用的深色磨砂背景，封装 UIVisualEffectView 以保持颜色来自官方 token。
struct ViewerFrostedGlassBackdrop: UIViewRepresentable {
    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: UIBlurEffect.Style.dark))
        view.isUserInteractionEnabled = false
        view.isOpaque = false
        return view
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {}
}

/// 浮岛内部段落按钮样式：纯透明底色与零圆角，按下时仅做轻按压透明反馈（严禁嵌套第二层胶囊）。
struct ViewerDockSegmentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// `#2424` 布局 C：单层居中半透明毛玻璃浮岛胶囊 + 贴底居中精简元信息行。
struct ViewerBottomInfoBar: View {
    static let dockHeight: CGFloat = 44
    static let dockToMetaSpacing: CGFloat = 8
    static let metaRowHeight: CGFloat = 20
    static let topPadding: CGFloat = 8
    static let bottomPadding: CGFloat = 10
    static let barHeight: CGFloat = dockHeight + dockToMetaSpacing + metaRowHeight + topPadding + bottomPadding

    let item: TimelineItem
    let onLocalDevice: Bool
    let releasableBytes: Int64
    let hasOriginalsCoordinator: Bool
    let pageState: PageAssetState
    let isOnline: Bool
    var hasSafeCleanup: Bool = false
    var eligibility: SafeCleanupAssetEligibility = SafeCleanupAssetEligibility(
        hash: "",
        isEligible: false,
        candidate: nil,
        releasableBytes: 0,
        ineligibleReason: nil
    )
    var storageKind: LocalAssetStorageKind? = nil
    var actionsDisabled: Bool = false
    var onShowInfo: () -> Void = {}
    var onRequestRemove: () -> Void = {}
    let onRequestOriginal: () -> Void

    var body: some View {
        let resolvedStorageKind = storageKind ?? ViewerPresentationProjection.resolveLocalStorageKind(
            pageState: pageState,
            eligibility: eligibility,
            indexedStorageKind: onLocalDevice ? .systemGallery : .computerOnly
        )
        let infoLine = ViewerPresentationProjection.bottomInfoText(
            item: item,
            onLocalDevice: resolvedStorageKind != .computerOnly,
            releasableBytes: releasableBytes,
            storageKind: resolvedStorageKind
        )
        let secondaryAction = ViewerPresentationProjection.dockSecondaryAction(
            onLocalDevice: resolvedStorageKind != .computerOnly,
            eligibility: eligibility,
            hasSafeCleanup: hasSafeCleanup,
            hasOriginalsCoordinator: hasOriginalsCoordinator,
            pageState: pageState,
            isOnline: isOnline,
            storageKind: resolvedStorageKind
        )
        VStack(spacing: Self.dockToMetaSpacing) {
            dockCapsule(secondaryAction: secondaryAction)

            Text(infoLine)
                .font(PPFont.caption)
                .foregroundStyle(PPColor.paperDim)
                .lineLimit(1)
                .truncationMode(.tail)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: Self.metaRowHeight, maxHeight: Self.metaRowHeight, alignment: .center)
                .measureDockFrame("viewerBottomInfoText")
                .accessibilityIdentifier("viewerBottomInfoText")
        }
        .padding(.horizontal, PPUI.Layout.photosGutter)
        .padding(.top, Self.topPadding)
        .padding(.bottom, Self.bottomPadding)
        .frame(maxWidth: .infinity)
        .frame(height: Self.barHeight)
        .background(
            LinearGradient(
                colors: [PPColor.surfaceDark.opacity(0), PPColor.surfaceDark.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("viewerBottomInfoBar")
    }

    @ViewBuilder
    private func dockCapsule(secondaryAction: ViewerDockSecondaryAction) -> some View {
        let isSingleButton = secondaryAction == .none
        HStack(spacing: 0) {
            Button(action: onShowInfo) {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(PPFont.iconAction)
                    Text(L.s("ios_viewer_dock_info"))
                        .font(PPFont.subheadlineBold)
                        .lineLimit(1)
                }
                .foregroundStyle(PPColor.paper)
                .padding(.horizontal, isSingleButton ? 20 : 16)
                .frame(minWidth: 44, minHeight: Self.dockHeight)
                .contentShape(Rectangle())
                .measureDockFrame("viewerDockInfoButton")
            }
            .buttonStyle(ViewerDockSegmentButtonStyle())
            .accessibilityIdentifier("viewerDockInfoButton")

            switch secondaryAction {
            case .removeFromPhone(let isOfflineDimmed):
                dockDivider
                Button(action: onRequestRemove) {
                    HStack(spacing: 6) {
                        Image(systemName: "trash")
                            .font(PPFont.iconAction)
                        Text(L.s("ios_viewer_dock_remove"))
                            .font(PPFont.subheadlineBold)
                            .lineLimit(1)
                    }
                    .foregroundStyle(PPColor.actBg)
                    .opacity(isOfflineDimmed ? 0.65 : 1.0)
                    .padding(.horizontal, 16)
                    .frame(minWidth: 44, minHeight: Self.dockHeight)
                    .contentShape(Rectangle())
                    .measureDockFrame("viewerDockRemoveButton")
                }
                .buttonStyle(ViewerDockSegmentButtonStyle())
                .disabled(actionsDisabled)
                .accessibilityIdentifier("viewerDockRemoveButton")

            case .loadOriginal(let label, let isLoading, _, let isOfflineDimmed):
                dockDivider
                Button(action: onRequestOriginal) {
                    HStack(spacing: 6) {
                        if isLoading {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(PPColor.paper)
                        } else {
                            Image(systemName: "arrow.down.circle")
                                .font(PPFont.iconAction)
                        }
                        Text(label)
                            .font(PPFont.subheadlineBold)
                            .lineLimit(1)
                    }
                    .foregroundStyle(PPColor.paper)
                    .opacity(isOfflineDimmed ? 0.65 : 1.0)
                    .padding(.horizontal, 16)
                    .frame(minWidth: 44, minHeight: Self.dockHeight)
                    .contentShape(Rectangle())
                    .measureDockFrame("viewerCompactOriginalButton")
                }
                .buttonStyle(ViewerDockSegmentButtonStyle())
                .disabled(actionsDisabled)
                .accessibilityLabel(pageState.viewOriginalButtonLabel)
                .accessibilityIdentifier("viewerCompactOriginalButton")

            case .none:
                EmptyView()
            }
        }
        .frame(height: Self.dockHeight)
        .background {
            ZStack {
                ViewerFrostedGlassBackdrop()
                PPColor.surfaceDark.opacity(0.56)
            }
            .clipShape(Capsule())
        }
        .overlay(
            Capsule().stroke(PPColor.paper.opacity(0.22), lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.18), value: secondaryAction)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("viewerFloatingDock")
    }

    private var dockDivider: some View {
        Rectangle()
            .fill(PPColor.paper.opacity(0.22))
            .frame(width: 1, height: 18)
    }
}

/// `#2424` 轻量「照片详情」Sheet：展示真实文件名（若有）、格式、拍摄与入库时间、大小、分辨率/时长、来源设备、备份状态与存储位置。
struct ViewerPhotoDetailSheet: View {
    let snapshot: ViewerPhotoDetailSnapshot
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let fileName = snapshot.fileName {
                        detailRow(title: L.s("ios_viewer_detail_filename"), value: fileName)
                    }
                    detailRow(title: L.s("ios_viewer_detail_format"), value: snapshot.formatText)
                    detailRow(title: L.s("ios_viewer_detail_taken_at"), value: snapshot.takenAtText)
                    detailRow(title: L.s("ios_viewer_detail_archived_at"), value: snapshot.archivedAtText)
                    detailRow(title: L.s("ios_viewer_detail_size"), value: snapshot.fileSizeText)
                    if let dimensionsText = snapshot.dimensionsText {
                        detailRow(title: L.s("ios_viewer_detail_dimensions"), value: dimensionsText)
                    }
                    if let durationText = snapshot.durationText {
                        detailRow(title: L.s("ios_viewer_detail_duration"), value: durationText)
                    }
                    detailRow(title: L.s("ios_viewer_detail_source"), value: snapshot.sourceDeviceText)
                    detailRow(title: L.s("ios_viewer_detail_backup_status"), value: snapshot.backupStatusText)
                    detailRow(title: L.s("ios_viewer_detail_storage"), value: snapshot.storageLocationText)
                }
            }
            .listStyle(.insetGrouped)
            .ppList()
            .navigationTitle(L.s("ios_viewer_detail_title"))
            .navigationBarTitleDisplayMode(.inline)
            .ppNavBar()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L.s("ios_cleanup_done_button")) {
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.light)
        .accessibilityIdentifier("viewerPhotoDetailSheet")
    }

    private func detailRow(title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(PPFont.subheadline)
                .foregroundStyle(PPColor.ink60)
            Spacer(minLength: 8)
            Text(value)
                .font(PPFont.subheadline)
                .foregroundStyle(PPColor.ink)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .ppTinted(PPColor.linen)
    }
}
