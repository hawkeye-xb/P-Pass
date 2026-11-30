import SwiftUI

/// 首次配对后进照片页前的决策页：二选一（范围备份 / 单张备份），不可跳过或返回。
struct SingleTransferSelectionRow: View {
    let title: String
    var horizontalPadding: CGFloat = 16
    var minHeight: CGFloat? = PPUI.Layout.rowMinHeight
    let action: () -> Void

    var minimumHeight: CGFloat { minHeight ?? PPUI.Layout.rowMinHeight }
    var disclosureSymbol: String { "chevron.right" }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(PPFont.sans(PPUI.TextSize.rowLabel))
                    .foregroundStyle(PPColor.ink)
                Spacer(minLength: 8)
                Image(systemName: disclosureSymbol)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PPColor.ink40)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, horizontalPadding)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
    }
}

struct DecisionScreen: View {
    @EnvironmentObject var app: AppModel

    /// 没有电脑名时退回默认叫法，不出现「传到 。」。
    private var computerName: String {
        if let name = app.desktopName, !name.isEmpty { return name }
        return L.s("storage_device_default")
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(L.f("decision_connected", computerName))
                        .font(PPFont.sans(15, relativeTo: .subheadline)).foregroundStyle(PPColor.ink60).lineSpacing(5)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 32)
                    Text(L.s("decision_title")).font(PPFont.serif(32, .regular, relativeTo: .largeTitle))
                        .foregroundStyle(PPColor.ink).lineSpacing(6).fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text(L.f("decision_destination", computerName))
                        .font(PPFont.sans(15, relativeTo: .subheadline)).foregroundStyle(PPColor.ink60).lineSpacing(5)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 12)
                    PPButton(title: L.s("decision_choose_scope"), enabled: !app.decisionBusy, height: 64, fontSize: 19) { app.decisionChooseScope() }
                        .accessibilityIdentifier("decisionChooseScope")
                        .padding(.top, 40)
                    Text(L.s("decision_single_transfer_prompt"))
                        .font(PPFont.footnote)
                        .foregroundStyle(PPColor.ink40)
                        .padding(.top, 28)
                    VStack(spacing: 0) {
                        SingleTransferSelectionRow(title: L.s("pick_from_photos_label"), action: app.decisionPickPhotos)
                            .accessibilityIdentifier("decisionPickPhotos")
                        PPDivider().padding(.leading, 16)
                        SingleTransferSelectionRow(title: L.s("pick_from_files_label"), action: app.decisionPickFiles)
                            .accessibilityIdentifier("decisionPickFiles")
                    }
                    .buttonStyle(.plain)
                    .background(PPUI.Surface.settingsCard, in: RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: PPRadius.card, style: .continuous)
                            .strokeBorder(PPColor.border, lineWidth: 1)
                    )
                    .opacity(app.decisionBusy ? 0.5 : 1)
                    .disabled(app.decisionBusy)
                    .padding(.top, 8)
                }
                .padding(32)
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .leading)
            }
        }
        .ppScreen()
        .onAppear { app.decisionShown() }
    }
}
