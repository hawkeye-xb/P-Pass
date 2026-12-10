import AVFoundation
import PPassCore
import SwiftUI

/// 配对引导流：手动粘贴串与二维码走同一路径，无相机权限时由扫码页切到手动输入。
struct OnboardingFlow: View {
    /// 手动输入页返回到进入它的来源页（扫码页或欢迎页）。
    enum Step: Equatable { case welcome, scan, manual(fromScan: Bool), status(PairStep) }
    enum PairStep: Equatable {
        case waiting
        case code(PairCodeShown)
        case refused(titleKey: String, note: String?, errorCode: String? = nil), needsUpdate(OutdatedSide), failed(PairFailure)
    }

    final class FlowModel: ObservableObject {
        @Published var step: Step
        @Published var showUnpairedSettings = false

        init(step: Step = .welcome) {
            self.step = step
        }

        func openScan() {
            step = OnboardingFlow.welcomeTarget(.scan)
        }

        func openManual(fromScan: Bool = false) {
            step = OnboardingFlow.welcomeTarget(.manual)
            if fromScan { step = .manual(fromScan: true) }
        }

        func openSettings() {
            showUnpairedSettings = true
        }
    }

    @EnvironmentObject var app: AppModel
    @StateObject private var flowModel: FlowModel
    @State private var pairTask: Task<Void, Never>?

    init(flowModel: FlowModel = FlowModel()) {
        _flowModel = StateObject(wrappedValue: flowModel)
    }

    private var step: Step {
        get { flowModel.step }
        nonmutating set { flowModel.step = newValue }
    }

    var body: some View {
        Group {
            switch step {
            case .welcome: welcome
            case .scan: ScanScreen(onCode: submit, onManual: { step = .manual(fromScan: true) }, onClose: { step = .welcome })
            case .manual(let fromScan): ManualPairScreen(onSubmit: submit, onBack: { step = Self.manualBackTarget(fromScan: fromScan) })
            case .status(let s): PairStatusScreen(step: s, onCancel: cancel, onRetry: { step = .scan })
            }
        }
        .onAppear(perform: applyRoute)
        .sheet(isPresented: $flowModel.showUnpairedSettings) {
            UnpairedSettingsView()
                .environmentObject(app)
        }
        .alert(L.s("pairing_lost_title"), isPresented: $app.showPairingRemovedNotice) {
            Button(L.s("missing_source_notice_dismiss")) { app.dismissPairingRemovedNotice() }
        } message: {
            Text(L.s("pairing_lost_body"))
        }
    }

    enum WelcomeAction { case scan, manual }

    static let desktopDownloadURL = URL(string: "https://p-pass.hawkeye-xb.com")!

    static func welcomeTarget(_ action: WelcomeAction) -> Step {
        switch action {
        case .scan: return .scan
        case .manual: return .manual(fromScan: false)
        }
    }

    static func manualBackTarget(fromScan: Bool) -> Step { fromScan ? .scan : .welcome }

    static func makeWelcomeScreen(flowModel: FlowModel) -> WelcomeScreen {
        WelcomeScreen(
            onScan: { flowModel.openScan() },
            onManual: { flowModel.openManual() },
            onSettings: { flowModel.openSettings() }
        )
    }

    private var welcome: some View {
        Self.makeWelcomeScreen(flowModel: flowModel)
    }

    private func submit(_ code: String) {
        step = .status(.waiting)
        let onCode: PairCodeSink = { shown in
            await MainActor.run { step = .status(.code(shown)) }
            #if DEBUG
            E2EPairCode.record(shown)
            #endif
        }
        pairTask = Task {
            let outcome = await app.backend.pairing.pair(code: code, onCode: onCode)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .joined(let firstTime, let settingSaveFailed): app.paired(firstTime: firstTime, settingSaveFailed: settingSaveFailed)
            case .refused(let note, let ownerSaidNo):
                step = .status(.refused(titleKey: PairNote.titleKey(note, ownerSaidNo: ownerSaidNo), note: note?.text, errorCode: note?.errorCode))
            case .needsUpdate(let side): step = .status(.needsUpdate(side))
            case .failed(let diagnostic, let kind):
                AppLog.log("pair: failed (\(diagnostic))")
                step = .status(.failed(kind))
            }
        }
    }

    private func cancel() {
        pairTask?.cancel()
        Task { await app.backend.pairing.cancel() }
        step = .welcome
    }

    private func applyRoute() {
        // 配对失效重连时直达扫码页，不停在欢迎页
        if app.resumeToScan {
            app.consumeResumeToScan()
            step = .scan
            return
        }
        switch LaunchRoute.current {
        case .scan: step = .scan
        case .manual: step = .manual(fromScan: false)
        case .pairWaiting: step = .status(.waiting)
        case .pairCode:
            step = .status(.code(PairCodeShown(code: "482916", desktop: PairDesktopInfo(name: "Home-Computer", fingerprint: "AB12 CD34"),
                                               phoneNode: "")))
        case .pairRefused: step = .status(.refused(titleKey: PairNote.titleKey(.denied, ownerSaidNo: true), note: nil))
        case .pairLapsed: step = .status(.refused(titleKey: PairNote.titleKey(.expired, ownerSaidNo: false), note: PairNote.expired.text))
        case .pairFailed: step = .status(.failed(.unreachable))
        default: break
        }
    }
}

struct WelcomeMeasuredFrames: Equatable {
    var scan: CGRect?
    var manual: CGRect?
    var desktop: CGRect?
}

struct WelcomeFramePreferenceKey: PreferenceKey {
    static var defaultValue = WelcomeMeasuredFrames()
    static func reduce(value: inout WelcomeMeasuredFrames, nextValue: () -> WelcomeMeasuredFrames) {
        let next = nextValue()
        value = WelcomeMeasuredFrames(
            scan: next.scan ?? value.scan,
            manual: next.manual ?? value.manual,
            desktop: next.desktop ?? value.desktop
        )
    }
}

struct WelcomeScreen: View {
    static let manualLinkTopPadding: CGFloat = 6
    static let manualLinkWeight: Font.Weight = .bold
    static let manualLinkColor = PPColor.ink60
    static let desktopLinkMinSpacer: CGFloat = 28
    static let desktopLinkWeight: Font.Weight = .regular
    static let desktopLinkColor = PPColor.ink40

    var bundle: Bundle = L.currentBundle
    let onScan: () -> Void
    let onManual: () -> Void
    var onSettings: (() -> Void)? = nil

    private func captureFrame(_ assign: @escaping (CGRect) -> WelcomeMeasuredFrames) -> some View {
        GeometryReader { g in
            Color.clear.preference(key: WelcomeFramePreferenceKey.self, value: assign(g.frame(in: .named("welcomeContent"))))
        }
    }

    func welcomeContent(minHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text(verbatim: "P-PASS").font(PPFont.sans(14, .bold, relativeTo: .subheadline)).kerning(2.5)
                    .foregroundStyle(PPColor.ink60).accessibilityHidden(true)
                Spacer()
                if let onSettings {
                    Button(action: onSettings) {
                        Label(L.s("ios_buyout_unpaired_settings_title", bundle: bundle), systemImage: "gearshape")
                            .font(PPFont.subheadline)
                            .foregroundStyle(PPColor.ink60)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("welcomeSettingsButton")
                }
            }
            Spacer(minLength: 32)
            Text(L.s("welcome_headline", bundle: bundle)).font(PPFont.serif(36, .regular, relativeTo: .largeTitle))
                .lineSpacing(6).fixedSize(horizontal: false, vertical: true)
            Text(L.s("welcome_sub", bundle: bundle)).font(PPFont.body).foregroundStyle(PPColor.ink60).lineSpacing(6).padding(.top, 12)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(["welcome_step1", "welcome_step2", "welcome_step3"], id: \.self) { key in
                    Text(L.s(key, bundle: bundle)).font(PPFont.sans(15, relativeTo: .subheadline)).foregroundStyle(PPColor.ink40).lineSpacing(5)
                }
            }
            .padding(.top, 20)
            PPButton(title: L.s("welcome_scan", bundle: bundle), height: 64, fontSize: 19, action: onScan)
                .background(captureFrame { WelcomeMeasuredFrames(scan: $0) })
                .padding(.top, 40)
                .accessibilityIdentifier("welcomeScanButton")
            Button(action: onManual) {
                Text(L.s("scan_manual_link", bundle: bundle))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .font(PPFont.sans(14, Self.manualLinkWeight, relativeTo: .subheadline))
            .foregroundStyle(Self.manualLinkColor)
            .background(captureFrame { WelcomeMeasuredFrames(manual: $0) })
            .padding(.top, Self.manualLinkTopPadding)
            .accessibilityIdentifier("welcomeManualLink")
            Spacer(minLength: Self.desktopLinkMinSpacer)
            ShareLink(item: OnboardingFlow.desktopDownloadURL) {
                Text(L.s("welcome_desktop_link", bundle: bundle))
                    .font(PPFont.sans(14, Self.desktopLinkWeight, relativeTo: .subheadline))
                    .foregroundStyle(Self.desktopLinkColor)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .font(PPFont.sans(14, Self.desktopLinkWeight, relativeTo: .subheadline))
            .foregroundStyle(Self.desktopLinkColor)
            .background(captureFrame { WelcomeMeasuredFrames(desktop: $0) })
            .accessibilityIdentifier("welcomeDesktopLink")
        }
        .padding(32)
        .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
        .coordinateSpace(name: "welcomeContent")
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                welcomeContent(minHeight: geo.size.height)
            }
        }
        .ppScreen()
    }
}

struct ManualPairScreen: View {
    let onSubmit: (String) -> Void
    let onBack: () -> Void
    @State private var text = ""
    @State private var invalid = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("", text: $text, prompt: Text(L.s("scan_manual_placeholder")).foregroundColor(PPColor.ink40), axis: .vertical)
                        .font(PPFont.mono)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .lineLimit(3...8)
                        .accessibilityIdentifier("pairCodeField")
                } header: {
                    Text(L.s("scan_manual_body")).font(PPFont.subheadline).textCase(nil).foregroundStyle(PPColor.ink60)
                        .padding(.bottom, 4)
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if invalid {
                            Label(L.s("scan_manual_invalid"), systemImage: "exclamationmark.circle.fill").font(PPFont.footnote).foregroundStyle(PPColor.act)
                        }
                        Text(L.s("scan_manual_note")).font(PPFont.footnote).foregroundStyle(PPColor.ink40)
                    }
                }
            }
            .ppList()
            .navigationTitle(L.s("scan_manual_title"))
            .ppNavBar()
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: onBack) { Label(L.s("back"), systemImage: "chevron.left") }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack(spacing: 12) {
                    PPButton(title: L.s("scan_manual_paste"), kind: .quiet) {
                        if let s = UIPasteboard.general.string { text = s }
                    }
                    PPButton(title: L.s("scan_manual_submit")) {
                        if let code = PairCode.normalized(text) { onSubmit(code) } else { invalid = true; Haptics.failure() }
                    }
                    .accessibilityIdentifier("pairSubmit")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(PPColor.paper.ignoresSafeArea(edges: .bottom))
                .overlay(alignment: .top) { PPDivider() }
            }
        }
        .onAppear {
            // 仅 DEBUG：端到端注入配对串
            if let code = DebugLaunchInput.pairCode {
                text = code
                if let c = PairCode.normalized(code) { onSubmit(c) }
            }
        }
    }
}

struct PairStatusScreen: View {
    let step: OnboardingFlow.PairStep
    let onCancel: () -> Void
    let onRetry: () -> Void

    var body: some View {
        // `minHeight: geo.size.height` 让内容矮时垂直居中、大字号超高时仍可滚动
        GeometryReader { geo in
            ScrollView {
                content
                    .padding(34)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
        }
        .ppScreen()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Group {
                if step.isWaiting {
                    PPButton(title: L.s("cancel"), kind: .quiet, height: 58, fontSize: 18, action: onCancel)
                } else {
                    PPButton(title: L.s("scan_again"), kind: .quiet, height: 58, fontSize: 18, action: onRetry)
                }
            }
            .padding(.horizontal, 34).padding(.bottom, 24)
        }
    }

    @ViewBuilder private var content: some View {
        VStack(spacing: 14) {
            switch step {
            case .waiting:
                ProgressView().controlSize(.large).padding(.bottom, 6)
                message(title: L.s("pair_waiting_title"))
            case .code(let shown):
                PairCodeView(shown: shown)
            case .refused(let titleKey, let note, let errorCode):
                message(title: L.s(titleKey), body: note,
                        footnote: errorCode.map { L.f("error_code_line", $0) })
            case .needsUpdate(let side):
                message(title: L.s("pair_needs_update_title"),
                        body: L.s(side == .phone ? "state_waiting_phone_outdated" : "state_waiting_desktop_outdated"))
            case .failed(let kind):
                // 诊断原文不上屏，只写日志
                switch kind {
                case .unreachable: message(title: L.s("pair_failed_title"), body: L.s("pair_failed_body"))
                case .notACode: message(title: L.s("not_a_code"))
                case .saveFailed: message(title: L.s("pair_lapsed_title"), body: L.s("pair_save_failed"))
                }
            }
        }
    }

    private func message(title: String, body: String? = nil, footnote: String? = nil) -> some View {
        VStack(spacing: 14) {
            Text(title).font(PPFont.serif(30, .regular, relativeTo: .title)).multilineTextAlignment(.center)
            if let body {
                Text(body).font(PPFont.body).foregroundStyle(PPColor.ink40).lineSpacing(5).multilineTextAlignment(.center)
            }
            if let footnote { Text(footnote).font(PPFont.footnote).foregroundStyle(PPColor.ink40).multilineTextAlignment(.center) }
        }
    }
}

extension OnboardingFlow.PairStep {
    var isWaiting: Bool {
        switch self {
        case .waiting, .code: return true
        default: return false
        }
    }
}

/// 验证码页：电脑名封顶在 AX4（title3 随系统字号增长比 largeTitle 快，防止 AX5 下反超验证码）。
struct PairCodeView: View {
    let shown: PairCodeShown
    static let nameCap = DynamicTypeSize.accessibility4

    var body: some View {
        VStack(spacing: 10) {
            Text(L.s("pair_connecting_label")).font(PPFont.captionBold).foregroundStyle(PPColor.ink40)
            Text(shown.desktop.name).font(PPFont.title3).dynamicTypeSize(...Self.nameCap).foregroundStyle(PPColor.ink).multilineTextAlignment(.center)
                .accessibilityIdentifier("pairDesktopName")
            Text(PairCodeFormat.grouped(shown.code))
                .font(PPFont.pairCode).foregroundStyle(PPColor.ink)
                .minimumScaleFactor(0.6).lineLimit(1)
                .padding(.vertical, 12)
                .accessibilityLabel(shown.code.map(String.init).joined(separator: " "))
                .accessibilityIdentifier("pairCodeValue")
            Text(L.s("pair_code_body")).font(PPFont.body).foregroundStyle(PPColor.ink60).lineSpacing(5).multilineTextAlignment(.center)
            Text(L.f("pair_desktop_identity", shown.desktop.fingerprint)).font(PPFont.monoSmall).foregroundStyle(PPColor.ink40)
                .padding(.top, 6)
                .accessibilityIdentifier("pairFingerprint")
        }
    }
}

/// 未配对时的两步设置入口（App Review 2.1：无需配对电脑即可直达买断、恢复购买与兑换代码）。
struct UnpairedSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var app: AppModel
    @State private var askingLanguage = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        BuyoutSummaryView(trigger: .manual, showsCloseButton: false)
                    } label: {
                        BuyoutStatusRowView(state: app.entitlementState)
                    }
                    .accessibilityIdentifier("unpairedBuyoutRow")
                }
                .ppTinted(PPUI.Surface.settingsCard)

                Section {
                    languageRow
                    aboutRow
                }
                .ppTinted(PPUI.Surface.settingsCard)
            }
            .listStyle(.insetGrouped)
            .ppList()
            .ppCardSpacing()
            .ppNavBar()
            .navigationTitle(L.s("ios_buyout_unpaired_settings_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L.s("ios_buyout_unpaired_close")) {
                        dismiss()
                    }
                    .accessibilityIdentifier("unpairedSettingsCloseButton")
                }
            }
            .confirmationDialog(L.s("setting_language"), isPresented: $askingLanguage, titleVisibility: .visible) {
                ForEach(AppLanguage.allCases, id: \.self) { option in
                    Button(languageOptionLabel(option)) {
                        app.setLanguage(option)
                    }
                }
                Button(L.s("cancel"), role: .cancel) {}
            }
        }
    }

    private var languageRow: some View {
        let rowText = SettingsScreen.languageRowTexts(for: app.language)
        return Button {
            askingLanguage = true
        } label: {
            LabeledContent {
                Text(rowText.value)
                    .font(PPFont.sans(PPUI.TextSize.rowValue, relativeTo: .subheadline))
                    .foregroundStyle(PPColor.ink40)
            } label: {
                Text(rowText.title)
                    .font(PPFont.sans(PPUI.TextSize.rowLabel))
                    .foregroundStyle(PPColor.ink)
            }
        }
        .accessibilityIdentifier("unpairedLanguageButton")
    }

    private var aboutRow: some View {
        NavigationLink {
            AboutScreen()
        } label: {
            Text(L.s("about_label"))
                .font(PPFont.sans(PPUI.TextSize.rowLabel))
                .foregroundStyle(PPColor.ink)
        }
        .accessibilityIdentifier("unpairedAboutRow")
    }

    private func languageOptionLabel(_ option: AppLanguage) -> String {
        let title = L.s(option.labelKey)
        return option == app.language ? "✓ \(title)" : title
    }
}
