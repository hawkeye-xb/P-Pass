import PhotosUI
import SwiftUI

enum LaunchRoute: String {
    case photos, albums, family, settings, viewer, video, bucket, cleanup, buyout, storage, diagnostics, about
    case decision
    case welcome, scan, manual, pairWaiting, pairCode, pairRefused, pairLapsed, pairFailed

    static let current: LaunchRoute? = {
        DebugLaunchInput.route.flatMap(LaunchRoute.init(rawValue:))
    }()
}

struct RootView: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        Group {
            switch app.phase {
            case .onboarding:
                OnboardingFlow()
            case .decision:
                DecisionScreen()
            case .chooseAlbums:
                NavigationStack {
                    BucketScreen(firstTime: true) { selected, known, wantsAll in
                        app.albumsChosen(selected, known: known, wantsAll: wantsAll, firstTime: true)
                    }
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button { app.leaveFirstScope() } label: { Label(L.s("back"), systemImage: "chevron.backward") }
                                .accessibilityIdentifier("firstScopeBack")
                        }
                    }
                }
            case .main:
                MainTabs()
            }
        }
        .tint(PPColor.ink)
        .font(PPFont.body)
        .ppScreen()
        .onAppear(perform: applyLaunchRoute)
        .sheet(isPresented: $app.pickerRequested) {
            PhotoPickerSheet { results in
                app.pickedChosen(results.enumerated().compactMap { i, r in
                    PHPickedPayload.describe(r.itemProvider, index: i).map { (fileName: $0.name, mimeType: $0.mime, payload: $0.payload) }
                })
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $app.filePickerRequested) {
            SingleTransferFilePicker { items in app.pickedChosen(items) }
        }
        .sheet(item: $app.buyoutPresentation) { presentation in
            BuyoutSummaryView(trigger: presentation.trigger, showsCloseButton: true)
        }
        .ppToast($app.buyoutToast)
        .alert(
            app.notice?.title ?? L.s("notice_title"),
            isPresented: Self.noticePresentedBinding(for: app)
        ) {
            Button(L.s("ok_got_it")) {}
        } message: { Text(app.notice?.message ?? "") }
        .environment(\.locale, app.effectiveLocale)
        .id(app.language)
    }

    /// 预捕获当前正在展示的弹窗 ID，避免迟到的 `set(false)` 误读并清除已切换的新弹窗。
    @MainActor
    static func noticePresentedBinding(for app: AppModel) -> Binding<Bool> {
        let presentedNoticeID = app.notice?.id
        return Binding(
            get: { app.notice != nil },
            set: { presented in
                if !presented, let presentedNoticeID {
                    app.dismissNotice(id: presentedNoticeID)
                }
            }
        )
    }

    private func applyLaunchRoute() {
        Self.applyLaunchRoute(LaunchRoute.current, to: app)
    }

    static func applyLaunchRoute(_ route: LaunchRoute?, to app: AppModel) {
        switch route {
        case .albums: app.tab = .albums
        case .settings, .bucket, .storage, .diagnostics, .about: app.tab = .settings
        case .cleanup:
            if app.backend.isDemo {
                app.tab = .settings
            }
        case .buyout:
            if app.backend.isDemo {
                app.tab = .settings
                app.presentBuyout(trigger: .expiredGate)
            }
        case .welcome, .scan, .manual, .pairWaiting, .pairCode, .pairRefused, .pairLapsed, .pairFailed: app.phase = .onboarding
        case .decision: app.phase = .decision
        default: break
        }
    }
}

struct MainTabs: View {
    @EnvironmentObject var app: AppModel

    static let galleryTabSymbol = "photo.on.rectangle"
    static let albumsTabSymbol = "rectangle.stack"
    static let backupTabSymbol = "arrow.triangle.2.circlepath"

    var body: some View {
        TabView(selection: $app.tab) {
            PhotosScreen()
                .toolbarBackground(PPColor.paper, for: .tabBar).toolbarBackground(.visible, for: .tabBar)
                .tabItem { Label(L.s("tab_gallery"), systemImage: Self.galleryTabSymbol) }
                .tag(AppModel.Tab.photos)
            AlbumsScreen()
                .toolbarBackground(PPColor.paper, for: .tabBar).toolbarBackground(.visible, for: .tabBar)
                .tabItem { Label(L.s("tab_albums"), systemImage: Self.albumsTabSymbol) }
                .tag(AppModel.Tab.albums)
            SettingsScreen()
                .toolbarBackground(PPColor.paper, for: .tabBar).toolbarBackground(.visible, for: .tabBar)
                .tabItem { Label(L.s("tab_settings"), systemImage: Self.backupTabSymbol) }
                .badge(app.settingsAlert ? "!" : nil)
                .tag(AppModel.Tab.settings)
        }
    }
}
