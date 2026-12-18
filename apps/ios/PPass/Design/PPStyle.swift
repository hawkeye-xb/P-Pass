import SwiftUI
import UIKit

/// 品牌语义层：颜色只用 `PPColor`（禁止系统语义色与色值字面量，由 check-no-color-literals.sh 守门），
/// 字体用 Manrope + Newsreader，全局浅色，仅扫码/看图使用深色面。

/// 品牌字体，全部随 Dynamic Type 缩放。
enum PPFont {
    /// PostScript 名（与 Info.plist UIAppFonts 注册一致）。
    static let faces = [
        "Newsreader-Regular", "Newsreader-Medium", "Newsreader-SemiBold",
        "Manrope-Regular", "Manrope-Medium", "Manrope-Bold",
    ]

    static func sansFace(_ weight: Font.Weight) -> String {
        "\(PPFontFamily.sans)-" + (weight == .bold || weight == .semibold || weight == .heavy ? "Bold" : (weight == .medium ? "Medium" : "Regular"))
    }

    static func serifFace(_ weight: Font.Weight) -> String {
        "\(PPFontFamily.serif)-" + (weight == .bold || weight == .semibold || weight == .heavy ? "SemiBold" : (weight == .medium ? "Medium" : "Regular"))
    }

    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom(sansFace(weight), size: size, relativeTo: style)
    }

    static func serif(_ size: CGFloat, _ weight: Font.Weight = .semibold, relativeTo style: Font.TextStyle = .title) -> Font {
        .custom(serifFace(weight), size: size, relativeTo: style)
    }

    // 语义字号（手机正文 ≥17，tokens.json rules）。标题 / 结论句走衬线，其余走无衬线。
    static var body: Font { sans(PPSize.bodyMin) }
    static var bodyMedium: Font { sans(PPSize.bodyMin, .medium) }
    static var bodyBold: Font { sans(PPSize.bodyMin, .bold) }
    static var subheadline: Font { sans(15, relativeTo: .subheadline) }
    static var subheadlineBold: Font { sans(15, .bold, relativeTo: .subheadline) }
    static var footnote: Font { sans(13, relativeTo: .footnote) }
    static var caption: Font { sans(12, relativeTo: .caption) }
    static var captionBold: Font { sans(12, .bold, relativeTo: .caption) }
    static var mono: Font { .system(.body, design: .monospaced) }
    static var monoSmall: Font { .system(.footnote, design: .monospaced) }
    static var pairCode: Font { .system(.largeTitle, design: .monospaced).weight(.bold) }
    static var headline: Font { serif(18, relativeTo: .headline) }
    static var title3: Font { serif(24, relativeTo: .title3) }
    static var title2: Font { serif(30, relativeTo: .title2) }
    static var largeTitle: Font { serif(36, relativeTo: .largeTitle) }
    static var heroNumber: Font { serif(PPUI.TextSize.heroNumber, .regular, relativeTo: .largeTitle) }
    static var heroOfN: Font { serif(PPUI.TextSize.heroOfN, .regular, relativeTo: .headline) }
    static var cardTitle: Font { sans(PPUI.TextSize.cardTitle, .bold, relativeTo: .headline) }
    static var cardBody: Font { sans(PPUI.TextSize.cardBody) }
    static var statusLine: Font { sans(PPUI.TextSize.statusLine, relativeTo: .footnote) }
    static func brand(_ size: CGFloat, relativeTo style: Font.TextStyle = .largeTitle) -> Font { serif(size, relativeTo: style) }

    /// 固定容器内的装饰图标字号 token，不随 Dynamic Type 放大；业务视图禁止传裸点值（M.4 门禁拦截）。
    static let iconPlay: Font = icon(10, .bold)
    static let iconCheckSmall: Font = icon(11, .bold)
    static let iconBadge: Font = icon(13, .semibold)
    static let iconAction: Font = icon(15, .semibold)
    static let iconNav: Font = icon(20, .medium)
    static let iconPlaceholderPlus: Font = icon(36, .medium)
    static let iconPlaceholderFolder: Font = icon(40)

    private static func icon(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }
}

/// 深色面上的次级文字（paper 62%）。
extension PPColor {
    static let paperDim = PPColor.paper.opacity(0.62)
}

extension PPUI.Layout {
    static let heroProgressRowMinHeight: CGFloat = 50
}

/// 全局 UIKit 外观（SwiftUI 的 toolbarBackground 不管字体与分段控件，需启动时设一次）。
enum PPAppearance {
    static func install() {
        let paper = UIColor(PPColor.paper), ink = UIColor(PPColor.ink)
        let hairline = UIColor(PPColor.hairline), ink40 = UIColor(PPColor.ink40)
        func ui(_ name: String, _ size: CGFloat) -> UIFont { UIFont(name: name, size: size) ?? .systemFont(ofSize: size) }

        let nav = UINavigationBarAppearance()
        nav.configureWithOpaqueBackground()
        nav.backgroundColor = paper
        nav.shadowColor = hairline
        nav.titleTextAttributes = [.foregroundColor: ink, .font: ui(PPFont.sansFace(.bold), 17)]
        nav.largeTitleTextAttributes = [.foregroundColor: ink, .font: ui(PPFont.serifFace(.semibold), 34)]
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
        UINavigationBar.appearance().compactAppearance = nav

        let tab = UITabBarAppearance()
        tab.configureWithOpaqueBackground()
        tab.backgroundColor = paper
        tab.shadowColor = hairline
        for item in [tab.stackedLayoutAppearance, tab.inlineLayoutAppearance, tab.compactInlineLayoutAppearance] {
            item.normal.iconColor = ink40
            item.normal.titleTextAttributes = [.foregroundColor: ink40, .font: ui(PPFont.sansFace(.medium), 11)]
            item.selected.iconColor = ink
            item.selected.titleTextAttributes = [.foregroundColor: ink, .font: ui(PPFont.sansFace(.bold), 11)]
        }
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab

        let seg = UISegmentedControl.appearance()
        seg.backgroundColor = UIColor(PPColor.linen)
        seg.selectedSegmentTintColor = ink
        seg.setTitleTextAttributes([.foregroundColor: UIColor(PPColor.ink60), .font: ui(PPFont.sansFace(.medium), 15)], for: .normal)
        seg.setTitleTextAttributes([.foregroundColor: paper, .font: ui(PPFont.sansFace(.bold), 15)], for: .selected)
    }
}

/// 触感反馈：使用 UIKit 生成器以兼容 iOS 16（`sensoryFeedback` 需 iOS 17+）。
enum Haptics {
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func failure() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}

struct PPButton: View {
    enum Kind { case main, quiet, danger, upgrade }
    let title: String
    var kind: Kind = .main
    var enabled = true
    var height: CGFloat = PPSize.tapMin
    var fontSize: CGFloat = PPSize.bodyMin
    var systemImage: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage {
                    HStack(spacing: 8) {
                        Image(systemName: systemImage)
                            .foregroundStyle(kind == .quiet ? PPColor.ink60 : PPColor.paper)
                        Text(title)
                    }
                } else {
                    Text(title)
                }
            }
            .font(PPFont.sans(fontSize, .bold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, PPUI.Layout.chipPaddingX)
            .frame(maxWidth: .infinity, minHeight: height)
        }
        .buttonStyle(PPButtonStyle(kind: kind))
        .disabled(!enabled)
    }
}

struct PPButtonStyle: ButtonStyle {
    let kind: PPButton.Kind
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(kind == .quiet ? PPColor.ink60 : PPColor.paper)
            .background {
                background(configuration.isPressed)
                    .clipShape(RoundedRectangle(cornerRadius: PPRadius.controlMobile, style: .continuous))
            }
            .overlay(borderOverlay)
            .shadow(
                color: kind == .upgrade ? PPColor.ink.opacity(configuration.isPressed ? 0.04 : 0.16) : PPColor.ink.opacity(0),
                radius: configuration.isPressed ? 2 : 6,
                x: 0,
                y: configuration.isPressed ? 1 : 3
            )
            .opacity(isEnabled ? 1 : 0.5)
    }

    @ViewBuilder
    private func background(_ pressed: Bool) -> some View {
        switch kind {
        case .main:
            pressed ? PPColor.inkHover : PPColor.ink
        case .danger:
            PPColor.act
        case .quiet:
            PPColor.paper
        case .upgrade:
            ZStack {
                pressed ? PPColor.inkHover : PPColor.ink
                if !pressed {
                    LinearGradient(
                        colors: [PPColor.paper.opacity(0.14), PPColor.paper.opacity(0)],
                        startPoint: .top,
                        endPoint: .center
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var borderOverlay: some View {
        switch kind {
        case .quiet:
            RoundedRectangle(cornerRadius: PPRadius.controlMobile, style: .continuous)
                .stroke(PPColor.borderStrong, lineWidth: 1.5)
        case .main, .danger, .upgrade:
            EmptyView()
        }
    }
}

struct PPChipButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(PPFont.sans(15, .bold, relativeTo: .subheadline))
            .foregroundStyle(PPColor.ink)
            .padding(.horizontal, PPUI.Layout.chipPaddingX).frame(minHeight: 44)
            .background(PPColor.paper, in: RoundedRectangle(cornerRadius: PPRadius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: PPRadius.control, style: .continuous).stroke(PPColor.borderStrong, lineWidth: 1))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.5)
    }
}

struct PPStateMessage: View {
    let text: String
    var symbol: String?
    var loading = false
    var actionTitle: String?
    var action: (() -> Void)?
    var onDark = false

    var body: some View {
        VStack(spacing: 14) {
            if loading {
                ProgressView().tint(onDark ? PPColor.paperDim : PPColor.ink60)
            } else if let symbol {
                Image(systemName: symbol).font(.largeTitle).foregroundStyle(onDark ? PPColor.paperDim : PPColor.ink40)
            }
            Text(text).font(PPFont.body).foregroundStyle(onDark ? PPColor.paperDim : PPColor.ink40).multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(PPChipButtonStyle())
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PPToast: ViewModifier {
    @Binding var text: String?
    var bottomPadding: CGFloat = 72

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let text {
                Text(text)
                    .font(PPFont.sans(15, .medium, relativeTo: .subheadline))
                    .foregroundStyle(PPColor.paper)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(PPColor.ink, in: Capsule())
                    .overlay(Capsule().stroke(PPColor.paper.opacity(0.3), lineWidth: 1))
                    .padding(.bottom, bottomPadding)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .task(id: text) {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        withAnimation { self.text = nil }
                    }
            }
        }
        .animation(.default, value: text)
    }
}

struct PPProgressBar: View {
    let value: Double
    let total: Double
    var tint: Color = PPColor.waiting
    var track: Color = PPColor.hairline

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(tint).frame(width: geo.size.width * CGFloat(min(max(value / max(total, 1), 0), 1)))
            }
        }
        .frame(height: 6)
        .accessibilityElement()
        .accessibilityValue("\(Int(min(max(value / max(total, 1), 0), 1) * 100))%")
    }
}

struct PPDivider: View {
    var body: some View { Rectangle().fill(PPColor.divider).frame(height: 1) }
}

extension View {
    func ppToast(_ text: Binding<String?>, bottomPadding: CGFloat = 72) -> some View {
        modifier(PPToast(text: text, bottomPadding: bottomPadding))
    }

    /// 原生 `List` 套品牌：行底色须用 `ppTinted(_:)` 挂在 Section 或行上，挂在 List 上不会下传（iOS 26 实测）。
    func ppList() -> some View {
        self.font(PPFont.body)
            .scrollContentBackground(.hidden)
            .background(PPColor.paper.ignoresSafeArea())
            .listRowSeparatorTint(PPColor.hairline)
            .foregroundStyle(PPColor.ink)
            .tint(PPColor.ink)
    }

    func ppNavBar() -> some View {
        self.toolbarBackground(PPColor.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
    }

    func ppScreen(_ fill: Color = PPColor.paper) -> some View {
        self.foregroundStyle(PPColor.ink)
            .background(fill.ignoresSafeArea())
    }

    func ppTinted(_ bg: Color?) -> some View { listRowBackground(bg ?? PPColor.linen) }

    /// 卡片间距对齐品牌布局（`listSectionSpacing` / `contentMargins` 需 iOS 17+，iOS 16 退回默认间距）。
    @ViewBuilder func ppCardSpacing() -> some View {
        if #available(iOS 17, *) {
            self.listSectionSpacing(PPUI.Layout.cardGap)
                .contentMargins(.top, PPUI.Layout.pageTop, for: .scrollContent)
                .environment(\.defaultMinListRowHeight, PPUI.Layout.rowMinHeight)
        } else {
            self.environment(\.defaultMinListRowHeight, PPUI.Layout.rowMinHeight)
        }
    }
}
