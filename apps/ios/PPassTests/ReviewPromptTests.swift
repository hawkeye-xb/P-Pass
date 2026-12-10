// iOS 静默评分轻提示条与「更多」页评分入口的 AppModel 集成、双语投影、真渲染与交互测试（#2246）。
@testable import PPass
@testable import PPassCore
import SwiftUI
import UIKit
import XCTest

@MainActor
final class ReviewPromptTests: XCTestCase {
    private let dayMs: Int64 = 86_400_000
    private let fixedNowMs: Int64 = 1_800_000_000_000
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        suiteName = "ppass.tests.review.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        L.reset()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppass-review-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private final class StubPairing: PairingService {
        var currentStatus: PairingStatus
        var pairedAt: Int64?

        init(status: PairingStatus, pairedAt: Int64?) {
            self.currentStatus = status
            self.pairedAt = pairedAt
        }

        func status() -> PairingStatus { currentStatus }
        func pairedAtMs() -> Int64? { pairedAt }
        func pair(code: String, onCode: @escaping PairCodeSink) async -> PairOutcome { .joined(firstTime: false) }
        func cancel() async {}
        func disconnect() async { currentStatus = .notPaired }
        func clearLocal() async { currentStatus = .notPaired }
    }

    private final class StubEngine: BackupEngine {
        var stubFacts: FlowFacts
        var rule = true
        var auto = true
        var cardDismissed = false

        init(facts: FlowFacts) {
            self.stubFacts = facts
        }

        func facts() -> FlowFacts { stubFacts }
        func observe(_ onChange: @escaping () -> Void) {}
        func pauseOrResume() async {}
        func wake() async {}
        func autoRule() -> Bool { rule }
        func setAutoRule(_ on: Bool) throws { rule = on }
        func sendAllowedPhotos() async -> Int { 0 }
        func pickedSummary() -> PickedBatchSummary? { nil }
        func addPicked(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) async -> Int { items.count }
        func retryFailed() async throws {}
        func remainingSnapshot() async throws -> RemainingSnapshot { throw FakeBackendError.demoHasNoLedger }
        func cancelRemaining(_ snapshot: RemainingSnapshot) async throws -> Int? { nil }
        func restoreSkipped() async throws {}
        func acknowledgeMissingSource() {}
        func notifyOnFailure() -> Bool { true }
        func setNotifyOnFailure(_ on: Bool) throws {}
        func notificationAuthorization() async -> NotificationAuthorization { .authorized }
        func requestNotificationAuthorization() async -> NotificationAuthorization { .authorized }
        @MainActor func openNotificationSettings() {}
        func finishOnboarding() throws {}
        func onboardedCurrent() -> Bool { true }
        func wifiOnly() -> Bool { true }
        func setWifiOnly(_ on: Bool) throws {}
        func autoBackup() -> Bool { auto }
        func setAutoBackup(_ on: Bool) throws { auto = on }
        func backgroundCardDismissed() -> Bool { cardDismissed }
        func dismissBackgroundCard() throws { cardDismissed = true }
        func pendingFullPhotoAccess() -> Bool { false }
        func setPendingFullPhotoAccess(_ pending: Bool) throws {}
        func backgroundRefresh() -> BackgroundRefreshAvailability { .available }
        func folderSourceCount() -> Int { 0 }
        func folderSources() async -> [FolderSourceInfo] { [] }
        func addFolderSource(at url: URL, displayName: String) async throws {}
        func reauthorizeFolderSource(id: String, at url: URL) async throws {}
        func removeFolderSource(id: String) throws {}
    }

    private func makeEligibleApp(
        dir: URL,
        isDemo: Bool = false,
        pairingStatus: PairingStatus = .paired(desktopName: "Home-Mac"),
        pairedDaysAgo: Int64 = 14,
        confirmed: Int64 = 128,
        failed: Int64 = 0,
        unfinished: Int64 = 0,
        engineState: GlobalState = .idle,
        autoBackup: Bool = true,
        cardDismissed: Bool = false
    ) -> AppModel {
        let media = FakeMediaLibrary(scenario: .allSafe)
        var facts = FlowFacts(
            view: EngineSnapshot(state: engineState, pending: Int(unfinished)),
            confirmed: confirmed,
            inScopeTotal: confirmed,
            failed: failed,
            unfinished: unfinished,
            lastSuccessAt: fixedNowMs - 60_000,
            lastReachableAt: fixedNowMs - 60_000,
            countsReadable: true
        )
        if engineState == .running {
            facts.view = EngineSnapshot(state: .running, pending: 1, doneThisRound: 0, currentFileName: "IMG_1.HEIC")
        }
        let engine = StubEngine(facts: facts)
        engine.auto = autoBackup
        engine.cardDismissed = cardDismissed
        let pairing = StubPairing(
            status: pairingStatus,
            pairedAt: pairingStatus == .notPaired ? nil : fixedNowMs - pairedDaysAgo * dayMs
        )
        let prefs = ReviewPromptPrefs(directory: dir, logger: NoopLogger())
        let backend = Backend(
            isDemo: isDemo,
            timeline: FakeTimeline(scenario: .allSafe),
            live: FakeTimelineLive(),
            media: media,
            pairing: pairing,
            engine: engine,
            reviewPrompt: LiveReviewPromptService(prefs: prefs, logger: NoopLogger())
        )
        let app = AppModel(backend: backend, languageStore: AppLanguageStore(userDefaults: defaults))
        app.nowMsProvider = { [fixedNowMs] in fixedNowMs }
        app.refresh()
        return app
    }

    // MARK: - AppModel Integration

    /// 反证：若 `AppModel` 漏传 `isDemo` 守卫，演示环境会把评分轻提示条渲染出来，本条红。
    func testDemoBackendNeverShowsReviewPromptBanner() throws {
        let dir = try makeTempDir()
        let demoApp = makeEligibleApp(dir: dir, isDemo: true, pairedDaysAgo: 30, confirmed: 500)
        XCTAssertFalse(demoApp.showsReviewPromptBanner, "Demo 模式必须永久屏蔽评分提示条")

        let fakeApp = AppModel(backend: FakeBackend.make(.allSafe), languageStore: AppLanguageStore(userDefaults: defaults))
        fakeApp.nowMsProvider = { [fixedNowMs] in fixedNowMs + 60 * self.dayMs }
        XCTAssertFalse(fakeApp.showsReviewPromptBanner, "FakeBackend 永不显示评分提示条")
    }

    /// 任一用户动作（首页点评分 / 首页点关闭 / 更多页点评分）落盘后跨重建 AppModel 永久隐藏横幅。
    func testEveryUserActionPersistsAndPermanentlySuppressesBanner() throws {
        // 1) 首页点「去评分」
        let dirRate = try makeTempDir()
        let appRate = makeEligibleApp(dir: dirRate)
        XCTAssertTrue(appRate.showsReviewPromptBanner)
        var opened: [URL] = []
        PhotosScreen.performReviewBannerRate(app: appRate) { opened.append($0) }
        XCTAssertEqual(opened.map(\.absoluteString), ["https://apps.apple.com/app/id6822143047?action=write-review"])
        XCTAssertFalse(appRate.showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dirRate).showsReviewPromptBanner, "冷启动重建后仍隐藏")

        // 2) 首页点「×」关闭
        let dirDismiss = try makeTempDir()
        let appDismiss = makeEligibleApp(dir: dirDismiss)
        XCTAssertTrue(appDismiss.showsReviewPromptBanner)
        appDismiss.dismissReviewPromptBanner()
        XCTAssertFalse(appDismiss.showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dirDismiss).showsReviewPromptBanner, "冷启动重建后仍隐藏")

        // 3) 更多页主动点评分入口
        let dirMore = try makeTempDir()
        let appMore = makeEligibleApp(dir: dirMore)
        XCTAssertTrue(appMore.showsReviewPromptBanner)
        var moreOpened: [URL] = []
        SettingsScreen.performRateAppTap(app: appMore) { moreOpened.append($0) }
        XCTAssertEqual(moreOpened.map(\.absoluteString), ["https://apps.apple.com/app/id6822143047?action=write-review"])
        XCTAssertFalse(appMore.showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dirMore).showsReviewPromptBanner, "点过更多页入口后首页条永不复现")
    }

    func testAppModelBlocksBannerOnUnhealthyStatesAndPairingLoss() throws {
        let dir = try makeTempDir()
        XCTAssertFalse(makeEligibleApp(dir: dir, pairedDaysAgo: 13).showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dir, confirmed: 99).showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dir, failed: 1).showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dir, unfinished: 1).showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dir, engineState: .running).showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dir, engineState: .paused).showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dir, pairingStatus: .lost(desktopName: "Home-Mac")).showsReviewPromptBanner)
        XCTAssertFalse(makeEligibleApp(dir: dir, pairingStatus: .notPaired).showsReviewPromptBanner)
        XCTAssertEqual(
            makeEligibleApp(dir: dir).reviewPromptWriteURL.absoluteString,
            "https://apps.apple.com/app/id6822143047?action=write-review"
        )
    }

    // MARK: - PhotosScreen Bilingual Copy, Mutual Exclusion & Live Render Verification

    /// 首页轻提示条双语投影 + 引导卡/配对失效互斥 + 真实 `UIWindowScene` 渲染像素变化验证（挂载 → 切语言 → 关闭移除）。
    /// 反证：若 `PhotosScreen` 漏挂载 `reviewPromptCard` 或关闭后未从视图树移除，渲染前后像素一致导致本条红。
    func testPhotosScreenBilingualBannerProjectionMutualExclusionAndLiveRender() throws {
        let dir = try makeTempDir()
        let app = makeEligibleApp(dir: dir, confirmed: 128, autoBackup: true)
        app.setLanguage(.zh)
        XCTAssertEqual(app.photosGuide, .none)

        let zhBanner = try XCTUnwrap(PhotosScreen.reviewPromptBannerModel(app: app, connection: app.connection))
        XCTAssertEqual(zhBanner.text, "已备份 128 张照片，如果帮上了忙，欢迎在 App Store 留个评价。")
        XCTAssertEqual(zhBanner.actionTitle, "去评价")
        XCTAssertEqual(zhBanner.closeLabel, "关闭评分提示")
        XCTAssertEqual(zhBanner.accessibilityID, "photosReviewPromptBanner")
        XCTAssertEqual(zhBanner.writeURL.absoluteString, "https://apps.apple.com/app/id6822143047?action=write-review")

        app.setLanguage(.en)
        let enBanner = try XCTUnwrap(PhotosScreen.reviewPromptBannerModel(app: app, connection: app.connection))
        XCTAssertEqual(enBanner.text, "128 photos backed up. If P-Pass helps, please leave a review.")
        XCTAssertEqual(enBanner.actionTitle, "Review")
        XCTAssertEqual(enBanner.closeLabel, "Dismiss rating prompt")
        XCTAssertEqual(enBanner.accessibilityID, "photosReviewPromptBanner")

        // 互斥 1：存在首页引导卡（autoBackup == false 且未关闭引导）时，绝不展示评分轻提示条。
        let dirGuide = try makeTempDir()
        let guideApp = makeEligibleApp(dir: dirGuide, confirmed: 200, autoBackup: false, cardDismissed: false)
        XCTAssertEqual(guideApp.photosGuide, .enableBackground)
        XCTAssertTrue(guideApp.showsReviewPromptBanner, "策略本身允许，但首页必须与引导卡互斥")
        XCTAssertNil(PhotosScreen.reviewPromptBannerModel(app: guideApp, connection: guideApp.connection))

        // 互斥 2：配对失效（needsRepair == true）时，绝不展示评分轻提示条。
        let dirLost = try makeTempDir()
        let lostApp = makeEligibleApp(dir: dirLost, pairingStatus: .lost(desktopName: "Home-Mac"))
        XCTAssertTrue(lostApp.connection.needsRepair)
        XCTAssertNil(PhotosScreen.reviewPromptBannerModel(app: lostApp, connection: lostApp.connection))

        // 真实宿主窗口渲染：挂载中文横幅 → 切英文 → 点关闭移除，验证实际像素变更（绝非空壳 frame 断言）。
        app.setLanguage(.zh)
        try withHostedView(PhotosScreen().environmentObject(app)) { window, pump in
            pump()
            let zhPixels = renderTopStripPNG(of: window)

            app.setLanguage(.en)
            pump()
            let enPixels = renderTopStripPNG(of: window)
            XCTAssertNotEqual(zhPixels, enPixels, "切语言后首页顶部轻提示条实际渲染内容必须更新")

            app.dismissReviewPromptBanner()
            pump()
            let dismissedPixels = renderTopStripPNG(of: window)
            XCTAssertNil(PhotosScreen.reviewPromptBannerModel(app: app, connection: app.connection))
            XCTAssertNotEqual(enPixels, dismissedPixels, "关闭评分轻提示条后顶部区域实际渲染内容必须变化（横幅已移除）")
        }
    }

    // MARK: - SettingsScreen.moreScreen Bilingual Copy & Live List Render Verification

    /// 更多页常驻评分入口：断言中英文案、写评 URL、UICollectionView 实际 6 行渲染及点击后永久抑制首页横幅。
    func testMoreScreenRendersBilingualRateAppRowAndSuppressesBannerOnTap() throws {
        let dir = try makeTempDir()
        let app = makeEligibleApp(dir: dir, confirmed: 256)
        app.setLanguage(.zh)
        app.tab = .settings
        app.settingsPath = [.more]

        XCTAssertEqual(SettingsLayout.moreRows, [.buyout, .storage, .cache, .language, .version, .about, .rateApp])
        let zhRow = SettingsScreen.rateAppRowModel(app: app)
        XCTAssertEqual(zhRow.title, "在 App Store 评价")
        XCTAssertEqual(zhRow.accessibilityID, "settingsRateAppButton")
        XCTAssertEqual(zhRow.writeURL.absoluteString, "https://apps.apple.com/app/id6822143047?action=write-review")

        try withHostedView(RootView().environmentObject(app)) { window, pump in
            pump()
            let cv = try XCTUnwrap(firstCollectionView(in: window), "更多页应渲染原生 List（UICollectionView）")
            XCTAssertEqual(cv.numberOfItems(inSection: 0), SettingsLayout.moreRows.count)

            let rateIndex = try XCTUnwrap(SettingsLayout.moreRows.firstIndex(of: .rateApp))
            let rateCell = try XCTUnwrap(
                cv.cellForItem(at: IndexPath(item: rateIndex, section: 0)),
                "更多页「在 App Store 评价」行应已实例化"
            )
            XCTAssertGreaterThanOrEqual(rateCell.frame.height, PPUI.Layout.rowMinHeight)
            XCTAssertLessThanOrEqual(rateCell.frame.maxX, 393)

            let zhNavLabels = allUILabelTexts(in: window)
            XCTAssertTrue(zhNavLabels.contains("更多"), "更多页中文标题应为「更多」，实际：\(zhNavLabels)")
            let zhCellPixels = renderPNG(of: rateCell)

            app.setLanguage(.en)
            pump()
            let enRow = SettingsScreen.rateAppRowModel(app: app)
            XCTAssertEqual(enRow.title, "Review on the App Store")
            let enNavLabels = allUILabelTexts(in: window)
            XCTAssertTrue(enNavLabels.contains("More"), "更多页英文标题应为 More，实际：\(enNavLabels)")
            let enRateCell = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: rateIndex, section: 0)))
            let enCellPixels = renderPNG(of: enRateCell)
            XCTAssertNotEqual(zhCellPixels, enCellPixels, "切英文后评分入口行实际渲染内容必须随文案更新")
        }

        var openedURLs: [URL] = []
        SettingsScreen.performRateAppTap(app: app) { openedURLs.append($0) }
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://apps.apple.com/app/id6822143047?action=write-review"])
        XCTAssertFalse(app.showsReviewPromptBanner, "主动点击更多页评分入口后应永久抑制首页提示条")
        XCTAssertTrue(ReviewPromptPrefs(directory: dir).state().moreEntryTapped)
    }

    // MARK: - 375×667 Small-Screen Render & Layout Verification

    /// 375×667 小屏（iPhone SE）双语真渲染与排版 sanity：验证 PhotosScreen 在 375pt 宽下完整渲染正文、CTA 与关闭按钮，不越界、CTA 单行不折、正文留宽充裕且多行折行高度合理。
    func testReviewPromptBannerRendersCleanlyOn375SmallScreen() throws {
        let smallSize = CGSize(width: 375, height: 667)
        let cases: [(AppLanguage, Int64, String, String, String)] = [
            (
                .zh,
                128,
                "已备份 128 张照片，如果帮上了忙，欢迎在 App Store 留个评价。",
                "去评价",
                "关闭评分提示"
            ),
            (
                .en,
                128,
                "128 photos backed up. If P-Pass helps, please leave a review.",
                "Review",
                "Dismiss rating prompt"
            ),
            (
                .zh,
                999_999,
                "已备份 999,999 张照片，如果帮上了忙，欢迎在 App Store 留个评价。",
                "去评价",
                "关闭评分提示"
            ),
            (
                .en,
                999_999,
                "999,999 photos backed up. If P-Pass helps, please leave a review.",
                "Review",
                "Dismiss rating prompt"
            ),
        ]

        var stripByLang: [AppLanguage: Data] = [:]
        for (lang, count, expectedBody, expectedAction, expectedClose) in cases {
            let dir = try makeTempDir()
            let app = makeEligibleApp(dir: dir, confirmed: count, autoBackup: true)
            app.setLanguage(lang)

            var measured = NoticeRowLayoutSnapshot()
            let hosted = PhotosScreen()
                .environmentObject(app)
                .onPreferenceChange(NoticeRowFramePreferenceKey.self) { measured = $0 }

            try withHostedView(hosted, size: smallSize) { window, pump in
                pump()

                XCTAssertEqual(measured.renderedText, expectedBody, "\(lang)@375x667 应渲染完整正文")
                XCTAssertEqual(measured.renderedActionTitle, expectedAction, "\(lang)@375x667 应渲染 CTA 按钮")
                XCTAssertEqual(measured.renderedCloseLabel, expectedClose, "\(lang)@375x667 应渲染关闭按钮读屏标签")

                let cardFrame = try XCTUnwrap(measured.card, "\(lang)@375x667 缺少横幅卡片布局框")
                let bodyFrame = try XCTUnwrap(measured.text, "\(lang)@375x667 缺少正文布局框")
                let actionFrame = try XCTUnwrap(measured.action, "\(lang)@375x667 缺少 CTA 按钮布局框")
                let closeFrame = try XCTUnwrap(measured.close, "\(lang)@375x667 缺少关闭按钮布局框")

                // 所有真实渲染元素必须落在 375×667 可见视口内且尺寸非空
                for (name, frame) in [("card", cardFrame), ("body", bodyFrame), ("action", actionFrame), ("close", closeFrame)] {
                    XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(lang) \(name) minX 越界: \(frame)")
                    XCTAssertLessThanOrEqual(frame.maxX, smallSize.width, "\(lang) \(name) maxX 超出 375pt: \(frame)")
                    XCTAssertGreaterThanOrEqual(frame.minY, 0, "\(lang) \(name) minY 越界: \(frame)")
                    XCTAssertLessThanOrEqual(frame.maxY, smallSize.height, "\(lang) \(name) maxY 超出 667pt: \(frame)")
                    XCTAssertGreaterThan(frame.width, 0, "\(lang) \(name) width 必须 > 0")
                    XCTAssertGreaterThan(frame.height, 0, "\(lang) \(name) height 必须 > 0")
                }

                // 水平排版顺序：正文 → CTA → 关闭按钮，互不重叠且都在卡片内
                XCTAssertGreaterThanOrEqual(bodyFrame.minX, cardFrame.minX, "\(lang) 正文左边界超出卡片")
                XCTAssertLessThanOrEqual(bodyFrame.maxX, actionFrame.minX + 0.5, "\(lang) 正文与 CTA 重叠: body=\(bodyFrame) action=\(actionFrame)")
                XCTAssertLessThanOrEqual(actionFrame.maxX, closeFrame.minX + 0.5, "\(lang) CTA 与关闭按钮重叠: action=\(actionFrame) close=\(closeFrame)")
                XCTAssertLessThanOrEqual(closeFrame.maxX, cardFrame.maxX + 0.5, "\(lang) 关闭按钮超出卡片右边界")
                XCTAssertFalse(bodyFrame.intersects(closeFrame), "\(lang) 正文与关闭按钮重叠")

                // 折行与可点区 sanity：正文宽度充裕且高度在 1-4 行范围；CTA 单行不折；关闭按钮 >= 44pt 触控区
                XCTAssertGreaterThanOrEqual(bodyFrame.width, 180, "\(lang)@375 正文可用宽度过窄: \(bodyFrame)")
                XCTAssertLessThanOrEqual(bodyFrame.height, 95, "\(lang)@375 正文折行过多高度异常: \(bodyFrame)")
                XCTAssertLessThanOrEqual(actionFrame.height, 32, "\(lang)@375 CTA 按钮不应折行: \(actionFrame)")
                XCTAssertGreaterThanOrEqual(closeFrame.width, 44, "\(lang)@375 关闭按钮触控宽度不足 44pt: \(closeFrame)")
                XCTAssertGreaterThanOrEqual(closeFrame.height, 44, "\(lang)@375 关闭按钮触控高度不足 44pt: \(closeFrame)")
                XCTAssertLessThanOrEqual(cardFrame.height, 115, "\(lang)@375 横幅卡片整体过高: \(cardFrame)")

                let beforePixels = try XCTUnwrap(renderTopStripPNG(of: window))
                if count == 128 {
                    stripByLang[lang] = beforePixels
                }
                app.dismissReviewPromptBanner()
                pump()
                let afterPixels = try XCTUnwrap(renderTopStripPNG(of: window))
                XCTAssertNotEqual(beforePixels, afterPixels, "\(lang)@375 关闭后顶部渲染应随之变化")
            }
        }

        XCTAssertNotEqual(stripByLang[.zh], stripByLang[.en], "375×667 下中英文横幅真实渲染像素必须不同")
    }

    // MARK: - View Hosting Helpers

    private func withHostedView<V: View>(
        _ view: V,
        size: CGSize = CGSize(width: 393, height: 852),
        body: (UIWindow, () -> Void) throws -> Void
    ) throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let host = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func pump() {
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            layoutAllCollectionViews(in: host.view)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        }

        try body(window, pump)
    }

    private func firstCollectionView(in root: UIView) -> UICollectionView? {
        if let cv = root as? UICollectionView, cv.numberOfSections > 0 { return cv }
        for sub in root.subviews {
            if let found = firstCollectionView(in: sub) { return found }
        }
        return nil
    }

    private func layoutAllCollectionViews(in root: UIView) {
        if let cv = root as? UICollectionView {
            cv.setNeedsLayout()
            cv.layoutIfNeeded()
        }
        for sub in root.subviews {
            layoutAllCollectionViews(in: sub)
        }
    }

    private func allUILabelTexts(in root: UIView) -> [String] {
        var out: [String] = []
        if let label = root as? UILabel, let text = label.text, !text.isEmpty {
            out.append(text)
        }
        for sub in root.subviews {
            out.append(contentsOf: allUILabelTexts(in: sub))
        }
        return out
    }

    private func renderTopStripPNG(of window: UIWindow) -> Data? {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: window.bounds.width, height: 220))
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return image.pngData()
    }

    private func renderPNG(of view: UIView) -> Data? {
        let renderer = UIGraphicsImageRenderer(size: view.bounds.size)
        let image = renderer.image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        return image.pngData()
    }
}
