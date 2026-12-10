@testable import PPass
@testable import PPassCore
import StoreKit
import SwiftUI
import UIKit
import XCTest

private protocol BuyoutBodyInspectable {
    func erasedChildren() -> [Any]
}

extension BuyoutBodyInspectable where Self: View {
    func erasedChildren() -> [Any] { [body] }
}

extension BuyoutStatusRowView: BuyoutBodyInspectable {}
extension BuyoutSummaryContent: BuyoutBodyInspectable {}
extension EntitlementHeroSectionView: BuyoutBodyInspectable {}
extension PPButton: BuyoutBodyInspectable {}
extension PPDivider: BuyoutBodyInspectable {}

@MainActor
final class BuyoutUIAndGatesTests: XCTestCase {
    private var defaultsSuiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "buyout-ui-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        L.apply(.en, defaults: defaults)
    }

    override func tearDown() {
        L.reset()
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        defaults = nil
        super.tearDown()
    }

    // MARK: - INV-IAP-1: Unpaired <=2-step Reachability, Dynamic Pricing & Zero Hardcoded Prices

    func testUnpairedTwoStepReachabilityAndBuyoutSummaryDynamicPricingAndComplianceRows() throws {
        let personalProduct = BuyoutProduct(
            id: EntitlementConstants.personalProductId,
            displayName: "Personal Lifetime",
            description: "One-time personal unlock",
            displayPrice: "1.00",
            price: Decimal(string: "1.00")!,
            isFamilyShareable: false
        )
        let familyProduct = BuyoutProduct(
            id: EntitlementConstants.familyProductId,
            displayName: "Family Lifetime",
            description: "One-time family unlock",
            displayPrice: "2.00",
            price: Decimal(string: "2.00")!,
            isFamilyShareable: true
        )
        let freeProduct = BuyoutProduct(
            id: EntitlementConstants.personalProductId,
            displayName: "Personal Lifetime",
            description: "Promotional free unlock",
            displayPrice: "0.00",
            price: .zero,
            isFamilyShareable: false
        )

        let fakeEnt = FakeEntitlementService(
            state: .notStarted,
            products: [personalProduct, familyProduct],
            ledgerSnapshot: TrialLedgerRecord(cumulativeBackedUpCount: 12, cumulativeFreedBytes: 1_048_576)
        )
        let app = AppModel(
            backend: FakeBackend.make(.notPaired, entitlement: fakeEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        app.setLanguage(.en)

        // 步骤 1：未配对 WelcomeScreen -> Settings 按钮打开 UnpairedSettingsView
        let flowModel = OnboardingFlow.FlowModel()
        let welcome = OnboardingFlow.makeWelcomeScreen(flowModel: flowModel)
        XCTAssertFalse(flowModel.showUnpairedSettings)
        welcome.onSettings?()
        XCTAssertTrue(flowModel.showUnpairedSettings, "未配对首页 Settings 按钮必须立即打开设置页")

        // 托管渲染 UnpairedSettingsView，验证真实 UIWindow + UICollectionView 实例化与双语视觉像素变化，并用真实 SwiftUI 视图树验证双语文案
        var enUnpairedPNG: Data?
        try withHostedView(UnpairedSettingsView().environmentObject(app)) { window, pump in
            pump()
            let cv = try XCTUnwrap(firstCollectionView(in: window))
            XCTAssertGreaterThan(cv.numberOfSections, 0)
            XCTAssertEqual(cv.numberOfItems(inSection: 0), 1)
            XCTAssertTrue(renderedTexts(in: window).contains("Settings"))
            enUnpairedPNG = renderPNG(of: window)
        }
        let enRowTexts = extractRenderedSwiftUITexts(in: BuyoutStatusRowView(state: app.entitlementState))
        XCTAssertTrue(enRowTexts.contains("Lifetime Full Access (30-day free trial)"), "实际文案: \(enRowTexts)")
        XCTAssertTrue(enRowTexts.contains("One-time purchase"), "实际文案: \(enRowTexts)")

        app.setLanguage(.zh)
        var zhUnpairedPNG: Data?
        try withHostedView(UnpairedSettingsView().environmentObject(app)) { window, pump in
            pump()
            XCTAssertTrue(renderedTexts(in: window).contains("设置"))
            zhUnpairedPNG = renderPNG(of: window)
        }
        XCTAssertNotEqual(enUnpairedPNG, zhUnpairedPNG, "切中文后未配对设置页渲染像素必须更新")
        let zhRowTexts = extractRenderedSwiftUITexts(in: BuyoutStatusRowView(state: app.entitlementState))
        XCTAssertTrue(zhRowTexts.contains("终身完整版（享 30 天免费试用）"), "实际文案: \(zhRowTexts)")
        XCTAssertTrue(zhRowTexts.contains("一次买断"), "实际文案: \(zhRowTexts)")

        // 步骤 2：在未配对设置中点开 BuyoutSummaryView（主动打开）核验动态价格、零月费、合规操作行
        app.setLanguage(.en)
        try withHostedView(NavigationStack { BuyoutSummaryView(trigger: .manual, showsCloseButton: false).environmentObject(app) }) { window, pump in
            pump()
            let cv = try XCTUnwrap(firstCollectionView(in: window))
            XCTAssertGreaterThanOrEqual(cv.numberOfSections, 3)
            XCTAssertTrue(renderedTexts(in: window).contains("One-Time Unlock. Zero Monthly Fees."))
        }
        var whyExpanded = false
        let summaryView = BuyoutSummaryContent(
            model: BuyoutProjection.summary(
                state: app.entitlementState,
                ledger: app.entitlementLedger,
                products: app.buyoutProducts,
                trigger: .manual
            ),
            showsCloseButton: false,
            busy: false,
            loadingProducts: false,
            statusMessage: nil,
            errorMessage: nil,
            showWhyOneTimePricing: Binding(get: { whyExpanded }, set: { whyExpanded = $0 }),
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let texts = extractRenderedSwiftUITexts(in: summaryView)
        XCTAssertTrue(texts.contains("Personal Lifetime — 1.00 (One-time)"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Family Lifetime — 2.00 (Apple Family Sharing, up to 6)"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("0 bytes uploaded to any cloud · $0 monthly fees"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Restore Purchases"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Redeem Code"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Why one-time pricing?"), "实际文案: \(texts)")

        // 免费 0.00 态同样忠实映射自 Product.displayPrice（无硬编码金额）
        let freeModel = BuyoutProjection.summary(
            state: .notStarted,
            ledger: TrialLedgerRecord(),
            products: [freeProduct],
            trigger: .manual
        )
        XCTAssertEqual(freeModel.personalButton?.title, "Personal Lifetime — 0.00 (One-time)")
    }

    func testBuyoutPurchaseOutcomesReloadAndRestoreStateTransitions() async throws {
        var restoreCount = 0
        var reloadCount = 0
        let fakeEnt = FakeEntitlementService(
            state: .expiredReadOnly(canExtendGrace: true),
            products: [],
            ledgerSnapshot: TrialLedgerRecord()
        )
        fakeEnt.reloadProductsHandler = {
            reloadCount += 1
            return [
                BuyoutProduct(
                    id: EntitlementConstants.personalProductId,
                    displayName: "Personal",
                    description: "Personal",
                    displayPrice: "1.00",
                    price: Decimal(string: "1.00")!,
                    isFamilyShareable: false
                ),
            ]
        }
        fakeEnt.purchaseHandler = { _ in
            return .pending
        }
        fakeEnt.restoreHandler = {
            restoreCount += 1
            fakeEnt.state = .unlocked(.personal)
        }

        let app = AppModel(
            backend: FakeBackend.make(.normal, entitlement: fakeEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        app.setLanguage(.en)
        let loaded = try await app.reloadBuyoutProducts()
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(loaded.map(\.displayPrice), ["1.00"])
        XCTAssertEqual(app.buyoutProducts.map(\.displayPrice), ["1.00"])

        let pendingOutcome = try await app.purchaseBuyout(productId: EntitlementConstants.personalProductId)
        XCTAssertEqual(pendingOutcome, .pending)
        XCTAssertEqual(app.entitlementState, .expiredReadOnly(canExtendGrace: true), "pending 状态绝不可提前解锁")

        fakeEnt.purchaseHandler = { _ in .userCancelled }
        let cancelOutcome = try await app.purchaseBuyout(productId: EntitlementConstants.personalProductId)
        XCTAssertEqual(cancelOutcome, .userCancelled)
        XCTAssertEqual(app.entitlementState, .expiredReadOnly(canExtendGrace: true))

        fakeEnt.purchaseHandler = { _ in .unverified("revoked receipt") }
        let unverifiedOutcome = try await app.purchaseBuyout(productId: EntitlementConstants.personalProductId)
        XCTAssertEqual(unverifiedOutcome, .unverified("revoked receipt"))

        try await app.restoreBuyoutPurchases()
        XCTAssertEqual(restoreCount, 1)
        XCTAssertEqual(app.entitlementState, .unlocked(.personal))
        XCTAssertEqual(BuyoutProjection.statusRow(state: app.entitlementState).trailingText, "Personal")
    }

    func testBuyoutStringsHaveZeroRealPricingLiteralsExceptZeroMonthlyCaption() throws {
        let enBundle = try XCTUnwrap(Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let zhBundle = try XCTUnwrap(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
        let enPath = try XCTUnwrap(enBundle.url(forResource: "IOS", withExtension: "strings"))
        let zhPath = try XCTUnwrap(zhBundle.url(forResource: "IOS", withExtension: "strings"))
        let enDict = try XCTUnwrap(NSDictionary(contentsOf: enPath) as? [String: String])
        let zhDict = try XCTUnwrap(NSDictionary(contentsOf: zhPath) as? [String: String])

        let currencyRegex = try NSRegularExpression(pattern: #"(?:\$|¥|€|£)\s*\d+(?:\.\d+)?|\d+\.\d{2}"#)
        for (lang, dict) in [("en", enDict), ("zh-Hans", zhDict)] {
            for (key, value) in dict where key.hasPrefix("ios_buyout_") {
                if key == "ios_buyout_stats_zero_cloud" {
                    XCTAssertEqual(
                        value,
                        lang == "en"
                            ? "0 bytes uploaded to any cloud · $0 monthly fees"
                            : "上传至任何云端：0 字节 · 每月订阅费：0"
                    )
                    continue
                }
                let range = NSRange(value.startIndex..<value.endIndex, in: value)
                XCTAssertNil(
                    currencyRegex.firstMatch(in: value, range: range),
                    "\(lang) key=\(key) 不得出现硬编码定价金额字面量: \(value)"
                )
            }
        }
    }

    // MARK: - INV-IAP-3: Real Achievement Stats Formatting & Ledger Failure Tolerance

    func testStatsCardDisplaysRealBackupCountAndFormattedFreedBytesAndFailingKeychainDoesNotCrash() throws {
        let ledger = InMemoryTrialLedger()
        let storeKit = StubStoreKit2Client()
        let store = EntitlementStore(
            ledger: ledger,
            storeKit: storeKit,
            earlyAdopterDetector: NoHistoryDetector(),
            nowMs: { 1_700_000_000_000 }
        )
        try store.recordBackupSuccess(count: 14, nowMs: 1_700_000_000_000, dayKey: "2023-11-14")
        try store.recordFreedBytes(2_097_152, nowMs: 1_700_000_010_000)

        let service = LiveEntitlementService(store: store, logger: CapturingLogger())
        let fakeEnt = FakeEntitlementService(
            state: store.state,
            products: [],
            ledgerSnapshot: service.ledgerSnapshot
        )
        let app = AppModel(
            backend: FakeBackend.make(.normal, entitlement: fakeEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        app.setLanguage(.en)
        let expectedBytes = ByteCountFormatter.string(fromByteCount: 2_097_152, countStyle: .file)

        app.setLanguage(.en)
        var enStatsPNG: Data?
        try withHostedView(BuyoutSummaryView(trigger: .expiredGate, showsCloseButton: true).environmentObject(app)) { window, pump in
            pump()
            XCTAssertTrue(renderedTexts(in: window).contains("Your 30-Day Local Backup Summary"))
            enStatsPNG = renderPNG(of: window)
        }
        let enSummaryView = BuyoutSummaryContent(
            model: BuyoutProjection.summary(
                state: app.entitlementState,
                ledger: app.entitlementLedger,
                products: app.buyoutProducts,
                trigger: .expiredGate
            ),
            showsCloseButton: true,
            busy: false,
            loadingProducts: false,
            statusMessage: nil,
            errorMessage: nil,
            showWhyOneTimePricing: .constant(false),
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let enTexts = extractRenderedSwiftUITexts(in: enSummaryView)
        XCTAssertTrue(enTexts.contains("14 original photos & videos backed up to your computer"), "实际文案: \(enTexts)")
        XCTAssertTrue(enTexts.contains("\(expectedBytes) freed up on this iPhone"), "实际文案: \(enTexts)")

        app.setLanguage(.zh)
        var zhStatsPNG: Data?
        try withHostedView(BuyoutSummaryView(trigger: .expiredGate, showsCloseButton: true).environmentObject(app)) { window, pump in
            pump()
            XCTAssertTrue(renderedTexts(in: window).contains("你的 30 天本地备份成果单"))
            zhStatsPNG = renderPNG(of: window)
        }
        XCTAssertNotEqual(enStatsPNG, zhStatsPNG)
        let zhSummaryView = BuyoutSummaryContent(
            model: BuyoutProjection.summary(
                state: app.entitlementState,
                ledger: app.entitlementLedger,
                products: app.buyoutProducts,
                trigger: .expiredGate
            ),
            showsCloseButton: true,
            busy: false,
            loadingProducts: false,
            statusMessage: nil,
            errorMessage: nil,
            showWhyOneTimePricing: .constant(false),
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let zhTexts = extractRenderedSwiftUITexts(in: zhSummaryView)
        XCTAssertTrue(zhTexts.contains("已向电脑备份原图与视频：14 项"), "实际文案: \(zhTexts)")
        XCTAssertTrue(zhTexts.contains("已为这台 iPhone 释放空间：\(expectedBytes)"), "实际文案: \(zhTexts)")

        // Keychain 落盘抛错时，recordBackupSuccessAsync / recordFreedBytesAsync 仅记录日志绝不崩溃
        ledger.throwOnSave = LedgerSaveError.diskDenied
        let serviceLogger = CapturingLogger()
        let failingService = LiveEntitlementService(store: store, logger: serviceLogger)
        failingService.recordBackupSuccessAsync(count: 1)
        failingService.recordFreedBytesAsync(512)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(serviceLogger.lines.contains { $0.contains("recordBackupSuccess failed") || $0.contains("recordFreedBytes failed") })
    }

    // MARK: - INV-IAP-4: Home HeroCard Projection + Single Pure-Status Local Notification

    func testHomeProjectionAndRenderedHeroCardForExpiredAndLedgerUnavailable() throws {
        XCTAssertNil(HomeProjection.entitlementHeroCard(.notStarted))
        XCTAssertNil(HomeProjection.entitlementHeroCard(.trial(daysRemaining: 10)))
        XCTAssertNil(HomeProjection.entitlementHeroCard(.grace(daysRemaining: 5)))
        XCTAssertNil(HomeProjection.entitlementHeroCard(.unlocked(.personal)))

        let fakeEnt = FakeEntitlementService(state: .expiredReadOnly(canExtendGrace: true))
        let app = AppModel(
            backend: FakeBackend.make(.allSafe, entitlement: fakeEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        XCTAssertTrue(app.settingsAlert, "到期只读态必须拉起设置提示红点")
        XCTAssertFalse(app.showsReviewPromptBanner, "只读态禁止弹出评分引导横幅")

        app.setLanguage(.zh)
        var zhHeroPNG: Data?
        try withHostedView(List { HeroCard().environmentObject(app) }) { window, pump in
            pump()
            let cv = try XCTUnwrap(firstCollectionView(in: window))
            XCTAssertEqual(cv.numberOfItems(inSection: 0), 1)
            zhHeroPNG = renderPNG(of: window)
        }
        let zhHeroCard = try XCTUnwrap(HomeProjection.entitlementHeroCard(app.entitlementState))
        var unlockTapped = 0
        var extendTapped = 0
        let zhHeroView = EntitlementHeroSectionView(
            card: zhHeroCard,
            onRefreshEntitlement: {},
            onPresentBuyout: { unlockTapped += 1 },
            onExtendGrace: { extendTapped += 1 }
        )
        let zhTexts = extractRenderedSwiftUITexts(in: zhHeroView)
        XCTAssertTrue(zhTexts.contains("免费试用已结束，自动备份已暂停"), "实际文案: \(zhTexts)")
        XCTAssertTrue(zhTexts.contains("解锁终身完整版"), "实际文案: \(zhTexts)")
        XCTAssertTrue(zhTexts.contains("免费延长 7 天"), "实际文案: \(zhTexts)")
        let zhButtons = extractButtonActions(in: zhHeroView)
        zhButtons.first { $0.texts.contains("解锁终身完整版") }?.action()
        zhButtons.first { $0.texts.contains("免费延长 7 天") }?.action()
        XCTAssertEqual(unlockTapped, 1)
        XCTAssertEqual(extendTapped, 1)

        fakeEnt.state = .expiredReadOnly(canExtendGrace: false)
        app.setLanguage(.en)
        var enHeroPNG: Data?
        try withHostedView(List { HeroCard().environmentObject(app) }) { window, pump in
            pump()
            let cv = try XCTUnwrap(firstCollectionView(in: window))
            XCTAssertEqual(cv.numberOfItems(inSection: 0), 1)
            enHeroPNG = renderPNG(of: window)
        }
        XCTAssertNotEqual(zhHeroPNG, enHeroPNG, "切换语言与移除宽限按钮后首页卡片像素必须发生变化")
        let enHeroCard = try XCTUnwrap(HomeProjection.entitlementHeroCard(app.entitlementState))
        let enHeroView = EntitlementHeroSectionView(
            card: enHeroCard,
            onRefreshEntitlement: {},
            onPresentBuyout: {},
            onExtendGrace: {}
        )
        let enTexts = extractRenderedSwiftUITexts(in: enHeroView)
        XCTAssertTrue(enTexts.contains("Free trial ended · Auto backup paused"), "实际文案: \(enTexts)")
        XCTAssertTrue(enTexts.contains("Unlock Lifetime Full Access"), "实际文案: \(enTexts)")
        XCTAssertFalse(enTexts.contains("Extend trial by 7 days for free"), "用过宽限后首页不得再出现延长按钮")

        fakeEnt.state = .ledgerUnavailable
        let ledgerCard = try XCTUnwrap(HomeProjection.entitlementHeroCard(app.entitlementState))
        var retryTapped = 0
        let ledgerView = EntitlementHeroSectionView(
            card: ledgerCard,
            onRefreshEntitlement: { retryTapped += 1 },
            onPresentBuyout: {},
            onExtendGrace: {}
        )
        let unavailableTexts = extractRenderedSwiftUITexts(in: ledgerView)
        XCTAssertTrue(unavailableTexts.contains("License ledger unavailable · Auto backup paused"), "实际文案: \(unavailableTexts)")
        XCTAssertTrue(unavailableTexts.contains("Retry Verification"), "实际文案: \(unavailableTexts)")
        extractButtonActions(in: ledgerView).first { $0.texts.contains("Retry Verification") }?.action()
        XCTAssertEqual(retryTapped, 1)
    }

    func testTrialExpiredLocalNotificationDeliversOnceWithZeroPriceWordingAndWithdrawsOnGraceOrUnlock() async throws {
        let dir = try makeTempDir()
        let noticeStore = DefinitiveNoticeStore(directory: dir)
        let center = MockNotificationCenter(auth: .authorized)

        func expiredFacts(cycle: String?) -> DefinitiveFacts {
            DefinitiveFacts(
                pairingId: "pair-1",
                pairingLost: false,
                mediaAccess: .full,
                backgroundRequested: true,
                backgroundRefresh: .available,
                autoRuleOn: true,
                hasUsableSource: true,
                trialExpiredCycle: cycle,
                entitlementWritable: cycle == nil
            )
        }

        // 1. 首次进入到期只读态且已授权通知：投递 1 条纯状态本地通知，绝不含价格/币种/促销词
        L.apply(.zh, defaults: defaults)
        await FailureNotifier.evaluate(
            facts: expiredFacts(cycle: "base"),
            notifyEnabled: true,
            store: noticeStore,
            logger: CapturingLogger(),
            center: center
        )
        L.apply(.en, defaults: defaults)
        let enText = FailureNotifier.text(for: .trialExpired)

        XCTAssertEqual(center.added.count, 1)
        let posted = try XCTUnwrap(center.added.first)
        XCTAssertEqual(posted.identifier, "ppass.notice.trialExpired")
        XCTAssertEqual(posted.title, "自动备份已暂停")
        XCTAssertEqual(enText.title, "Auto Backup Paused")
        XCTAssertEqual(enText.body, "Your 30-day free trial has ended. Backed-up photos remain free to browse and download anytime.")
        for copy in [posted.title, posted.body, enText.title, enText.body] {
            for forbidden in ["$", "¥", "€", "£", "买断", "解锁", "购买", "优惠", "Unlock", "Buy", "Price", "Discount"] {
                XCTAssertFalse(copy.localizedCaseInsensitiveContains(forbidden), "Apple 4.5.4 禁止通知含价格或促销词: \(copy)")
            }
        }

        // 2. 前后台反复刷新：同一周期绝不重发
        await FailureNotifier.evaluate(
            facts: expiredFacts(cycle: "base"),
            notifyEnabled: true,
            store: noticeStore,
            logger: CapturingLogger(),
            center: center
        )
        XCTAssertEqual(center.added.count, 1)

        // 3. 激活 7 天宽限或买断解锁恢复可写：立即撤回通知
        await FailureNotifier.evaluate(
            facts: expiredFacts(cycle: nil),
            notifyEnabled: true,
            store: noticeStore,
            logger: CapturingLogger(),
            center: center
        )
        XCTAssertEqual(center.withdrawn, [["ppass.notice.trialExpired"]])

        // 4. 系统未授权（notDetermined/denied）或用户开关关闭时：绝不弹窗、不投递，且之后开启也不补发
        let gatedDir = try makeTempDir()
        let gatedStore = DefinitiveNoticeStore(directory: gatedDir)
        let unauthCenter = MockNotificationCenter(auth: .notDetermined)
        await FailureNotifier.evaluate(
            facts: expiredFacts(cycle: "base"),
            notifyEnabled: true,
            store: gatedStore,
            logger: CapturingLogger(),
            center: unauthCenter
        )
        XCTAssertEqual(unauthCenter.added.count, 0)
        unauthCenter.auth = .authorized
        await FailureNotifier.evaluate(
            facts: expiredFacts(cycle: "base"),
            notifyEnabled: true,
            store: gatedStore,
            logger: CapturingLogger(),
            center: unauthCenter
        )
        XCTAssertEqual(unauthCenter.added.count, 0, "未授权期间错过的周期后开权限不得补发")
    }

    // MARK: - INV-IAP-5: All 4 Write/Cleanup Gates vs Read-Only Freedom

    func testAllFourWriteAndCleanupCategoriesBlockedWhileReadOnlyOperationsAllowed() async throws {
        let cleanupSpy = NoopSafeCleanupService()
        for blockedState in [
            EntitlementState.expiredReadOnly(canExtendGrace: true),
            EntitlementState.expiredReadOnly(canExtendGrace: false),
            EntitlementState.ledgerUnavailable,
        ] {
            let engineSpy = SpyBackupEngine(autoBackupOn: false, autoRuleOn: false, isPaused: true)
            let fakeEnt = FakeEntitlementService(state: blockedState)
            let backend = Backend(
                isDemo: false,
                timeline: FakeBackend.make(.normal).timeline,
                live: FakeBackend.make(.normal).live,
                media: FakeBackend.make(.normal).media,
                pairing: FakeBackend.make(.normal).pairing,
                engine: engineSpy,
                pairingRemovedNotice: FakePairingRemovedNotice(),
                reviewPrompt: FakeReviewPromptService(),
                safeCleanup: cleanupSpy,
                entitlement: fakeEnt
            )
            let app = AppModel(backend: backend, languageStore: AppLanguageStore(userDefaults: defaults))

            // 1. 开启自动备份 / 自动规则：拦截并弹出买断页，偏好绝不被改写
            app.buyoutPresentation = nil
            app.setAutoRule(true)
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertFalse(app.autoRule)
            XCTAssertEqual(engineSpy.setAutoRuleTrueCalls, 0)

            app.buyoutPresentation = nil
            app.setAutoBackup(true)
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertFalse(app.autoBackup)
            XCTAssertEqual(engineSpy.setAutoBackupTrueCalls, 0)

            // 2. 立即备份 / 恢复 / 重试 / 恢复已跳过
            app.buyoutPresentation = nil
            app.pauseOrResume()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertEqual(engineSpy.pauseOrResumeCalls, 0)

            app.buyoutPresentation = nil
            app.retry()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertEqual(engineSpy.retryFailedCalls, 0)

            app.buyoutPresentation = nil
            app.restoreSkipped()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertEqual(engineSpy.restoreSkippedCalls, 0)

            // 3. 挑几张传 / 从文件导入（含决策页 & 完成回调）
            app.phase = .decision
            app.buyoutPresentation = nil
            app.decisionPickPhotos()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertFalse(app.pickerRequested)

            app.buyoutPresentation = nil
            app.decisionPickFiles()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertFalse(app.filePickerRequested)

            app.buyoutPresentation = nil
            app.decisionChooseScope()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)

            app.phase = .main
            app.buyoutPresentation = nil
            app.requestPickPhotos()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertFalse(app.pickerRequested)

            app.buyoutPresentation = nil
            app.requestPickFiles()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertFalse(app.filePickerRequested)

            app.buyoutPresentation = nil
            app.pickedChosen([(fileName: "test.jpg", mimeType: "image/jpeg", payload: TestPickedPayload())])
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertEqual(engineSpy.addPickedCalls, 0)

            // 4. 安全释放手机空间入口
            app.buyoutPresentation = nil
            XCTAssertFalse(app.requireWriteOrPresentBuyout())
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)

            // 只读与取回操作 100% 放行（零买断弹窗）
            engineSpy.setAutoBackupValue = true
            engineSpy.setAutoRuleValue = true
            app.refresh()
            app.buyoutPresentation = nil
            app.setAutoBackup(false)
            app.setAutoRule(false)
            XCTAssertNil(app.buyoutPresentation, "关闭自动备份/规则属只读停用，绝不拦截")
            XCTAssertEqual(engineSpy.setAutoBackupFalseCalls, 1)
            XCTAssertEqual(engineSpy.setAutoRuleFalseCalls, 1)

            app.setLanguage(.zh)
            XCTAssertNil(app.buyoutPresentation)
            app.clearCache()
            XCTAssertNil(app.buyoutPresentation)
            app.acknowledgeMissingSource()
            XCTAssertNil(app.buyoutPresentation)
            let listedTimeline = try await backend.timeline.page(cursor: nil, reason: .open)
            XCTAssertGreaterThanOrEqual(listedTimeline.items.count, 0)
            await app.disconnect()
            XCTAssertNil(app.buyoutPresentation)
        }

        // 后端实装 SafeCleanup 服务层同样直接抛出 readOnlyBlocked
        let scopeDir = try makeTempDir()
        let folderDir = try makeTempDir()
        let cleanupLogger = CapturingLogger()
        let cleanupService = LiveSafeCleanupService(
            clientProvider: { nil },
            pairingStore: PairingStore(root: try makeTempDir()),
            pairingLoss: PairingLoss(),
            orders: try SQLiteOrderStore(directory: try makeTempDir(), logger: CapturingLogger()),
            savedToGalleryStore: SavedToGalleryStore(directory: try makeTempDir()),
            offlineIndex: try OfflineMetadataIndex(directory: try makeTempDir()),
            localLibrary: LocalFirstOriginals(reader: StubOriginalReading(), loadIndex: { .empty }),
            media: LiveMediaLibrary(scopeStore: { BackupScopeStore(directory: scopeDir, daemonNodeId: nil, logger: cleanupLogger) }, savedStore: { nil }),
            folders: FolderRegistry(directory: folderDir, logger: cleanupLogger),
            logger: cleanupLogger,
            canWriteAndCleanup: { false }
        )
        do {
            _ = try await cleanupService.verify(candidates: [])
            XCTFail("只读态 verify 必须被门禁拦截")
        } catch EntitlementGateError.readOnlyBlocked {}
        do {
            _ = try await cleanupService.executeDeletion(
                plan: SafeCleanupVerifiedPlan(verifiedCandidates: [], skippedMissingCount: 0),
                onProgress: { _ in }
            )
            XCTFail("只读态 executeDeletion 必须被门禁拦截")
        } catch EntitlementGateError.readOnlyBlocked {}
    }

    // MARK: - INV-IAP-6: One-time 7-Day Grace Strict Visibility & Single Use

    func testOneTimeGraceButtonShowsOnlyWhenCanExtendGraceTrueAndHidesPermanentlyOnceUsed() throws {
        let baseExpired = EntitlementState.expiredReadOnly(canExtendGrace: true)
        XCTAssertTrue(BuyoutProjection.summary(state: baseExpired, ledger: TrialLedgerRecord(), products: [], trigger: .manual).showsOneTimeGraceButton)

        for nonEligible in [
            EntitlementState.notStarted,
            .trial(daysRemaining: 12),
            .grace(daysRemaining: 7),
            .expiredReadOnly(canExtendGrace: false),
            .unlocked(.personal),
            .ledgerUnavailable,
        ] {
            XCTAssertFalse(
                BuyoutProjection.summary(state: nonEligible, ledger: TrialLedgerRecord(), products: [], trigger: .manual).showsOneTimeGraceButton,
                "\(nonEligible) 下绝不得渲染一次性 7 天宽限按钮"
            )
        }

        let fakeEnt = FakeEntitlementService(state: .expiredReadOnly(canExtendGrace: true))
        let app = AppModel(
            backend: FakeBackend.make(.normal, entitlement: fakeEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        app.setLanguage(.en)
        app.setLanguage(.en)

        let beforeGraceView = BuyoutSummaryContent(
            model: BuyoutProjection.summary(
                state: app.entitlementState,
                ledger: app.entitlementLedger,
                products: app.buyoutProducts,
                trigger: .expiredGate
            ),
            showsCloseButton: true,
            busy: false,
            loadingProducts: false,
            statusMessage: nil,
            errorMessage: nil,
            showWhyOneTimePricing: .constant(false),
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: { try? app.activateOneTimeGrace() },
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        XCTAssertTrue(extractRenderedSwiftUITexts(in: beforeGraceView).contains("Need a bit more time? Extend trial by 7 days (once)"))
        var beforeGracePNG: Data?
        try withHostedView(BuyoutSummaryView(trigger: .expiredGate, showsCloseButton: true).environmentObject(app)) { window, pump in
            pump()
            beforeGracePNG = renderPNG(of: window)
        }

        extractButtonActions(in: beforeGraceView)
            .first { $0.texts.contains("Need a bit more time? Extend trial by 7 days (once)") }?
            .action()
        XCTAssertEqual(app.entitlementState, .grace(daysRemaining: 7))
        XCTAssertTrue(app.requireWriteOrPresentBuyout(), "激活宽限后应立即恢复写/删权限")

        let afterGraceView = BuyoutSummaryContent(
            model: BuyoutProjection.summary(
                state: app.entitlementState,
                ledger: app.entitlementLedger,
                products: app.buyoutProducts,
                trigger: .expiredGate
            ),
            showsCloseButton: true,
            busy: false,
            loadingProducts: false,
            statusMessage: nil,
            errorMessage: nil,
            showWhyOneTimePricing: .constant(false),
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        XCTAssertFalse(extractRenderedSwiftUITexts(in: afterGraceView).contains("Need a bit more time? Extend trial by 7 days (once)"))
        var afterGracePNG: Data?
        try withHostedView(BuyoutSummaryView(trigger: .expiredGate, showsCloseButton: true).environmentObject(app)) { window, pump in
            pump()
            afterGracePNG = renderPNG(of: window)
        }
        XCTAssertNotEqual(beforeGracePNG, afterGracePNG, "激活宽限后买断页渲染像素必须更新且宽限按钮永久消失")

        XCTAssertThrowsError(try app.activateOneTimeGrace(), "已使用过宽限不可重入")
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("buyout-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func withHostedView<V: View>(_ root: V, _ body: (UIWindow, () -> Void) throws -> Void) throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let host = UIHostingController(rootView: root)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 1200)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.willMove(toParent: nil)
            window.rootViewController = nil
            window.isHidden = true
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        try body(window) {
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            layoutAllCollectionViews(in: window)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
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

    private func renderedTexts(in view: UIView) -> [String] {
        var result: [String] = []
        var visited = Set<ObjectIdentifier>()

        func walk(_ node: AnyObject) {
            let oid = ObjectIdentifier(node)
            guard visited.insert(oid).inserted else { return }
            if let label = node as? UILabel, let text = label.text, !text.isEmpty {
                result.append(text)
            }
            if let button = node as? UIButton, let text = button.currentTitle, !text.isEmpty {
                result.append(text)
            }
            if let obj = node as? NSObject {
                if let a11y = obj.accessibilityLabel, !a11y.isEmpty {
                    result.append(a11y)
                }
                if let val = obj.accessibilityValue, !val.isEmpty {
                    result.append(val)
                }
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        walk(child as AnyObject)
                    }
                }
                let count = obj.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for i in 0 ..< count {
                        if let child = obj.accessibilityElement(at: i) {
                            walk(child as AnyObject)
                        }
                    }
                }
            }
            if let uiView = node as? UIView {
                for subview in uiView.subviews {
                    walk(subview)
                }
            }
        }

        walk(view)
        return result
    }

    private func firstCollectionView(in root: UIView) -> UICollectionView? {
        if let cv = root as? UICollectionView, cv.numberOfSections > 0 { return cv }
        for sub in root.subviews {
            if let found = firstCollectionView(in: sub) { return found }
        }
        return nil
    }

    private func renderPNG(of view: UIView) -> Data? {
        let renderer = UIGraphicsImageRenderer(size: view.bounds.size)
        let image = renderer.image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        return image.pngData()
    }

    private func extractRenderedSwiftUITexts(in root: Any) -> [String] {
        var result: [String] = []
        var visitedObjects: Set<ObjectIdentifier> = []

        func extractTextString(_ text: Text) -> String? {
            func findString(_ value: Any, depth: Int) -> String? {
                guard depth < 12 else { return nil }
                if let str = value as? String { return str }
                if let sub = value as? Substring { return String(sub) }
                if let key = value as? LocalizedStringKey {
                    let keyMirror = Mirror(reflecting: key)
                    if let raw = keyMirror.children.first(where: { $0.label == "key" })?.value as? String {
                        return raw
                    }
                }
                for child in Mirror(reflecting: value).children {
                    if let found = findString(child.value, depth: depth + 1) {
                        return found
                    }
                }
                return nil
            }
            return findString(text, depth: 0)
        }

        func walk(_ value: Any, depth: Int) {
            guard depth < 100 else { return }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .class {
                let obj = value as AnyObject
                let id = ObjectIdentifier(obj)
                if visitedObjects.contains(id) { return }
                visitedObjects.insert(id)
            }
            if value is String || value is Substring || value is Int || value is Int64 || value is Double || value is Float || value is Bool || value is CGFloat || value is CGRect || value is CGSize || value is Font || value is Color || value is Image || value is UIImage {
                return
            }
            if let text = value as? Text {
                if let str = extractTextString(text), !str.isEmpty {
                    result.append(str)
                }
                return
            }
            if let inspectable = value as? BuyoutBodyInspectable {
                for child in inspectable.erasedChildren() {
                    walk(child, depth: depth + 1)
                }
                return
            }
            if let opt = mirror.displayStyle, opt == .optional {
                if let unwrapped = mirror.children.first?.value {
                    walk(unwrapped, depth: depth + 1)
                }
                return
            }
            for child in mirror.children {
                walk(child.value, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return result
    }

    private func extractButtonActions(in root: Any) -> [(texts: [String], action: () -> Void)] {
        var found: [(texts: [String], action: () -> Void)] = []
        var visited: Set<ObjectIdentifier> = []

        func walk(_ value: Any, depth: Int) {
            guard depth < 100 else { return }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .class {
                let id = ObjectIdentifier(value as AnyObject)
                if visited.contains(id) { return }
                visited.insert(id)
            }
            if value is String || value is Int || value is Double || value is Bool || value is Font || value is Color || value is Image {
                return
            }
            let typeName = String(describing: type(of: value))
            if typeName.hasPrefix("Button<"),
               let actionObj = mirror.children.first(where: { $0.label == "action" })?.value {
                let closureVal = Mirror(reflecting: actionObj).children.first(where: { $0.label == "closure" })?.value
                let texts = extractRenderedSwiftUITexts(in: value)
                if let fn = closureVal as? (() -> Void) {
                    found.append((texts, fn))
                } else if let fn = closureVal as? (@MainActor () -> Void) {
                    found.append((texts, { MainActor.assumeIsolated { fn() } }))
                }
                return
            }
            if let inspectable = value as? BuyoutBodyInspectable {
                for child in inspectable.erasedChildren() {
                    walk(child, depth: depth + 1)
                }
                return
            }
            for child in mirror.children {
                walk(child.value, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return found
    }
}

private final class CapturingLogger: CoreLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var lines: [String] { lock.withLock { entries } }
    func log(_ message: String) { lock.withLock { entries.append(message) } }
}

private struct NoHistoryDetector: EarlyAdopterLocalHistoryDetecting {
    func hasPreExistingLocalHistory() throws -> Bool { false }
}

private enum LedgerSaveError: Error {
    case diskDenied
}

private final class InMemoryTrialLedger: TrialKeychainLedger, @unchecked Sendable {
    var record: TrialLedgerRecord?
    var throwOnSave: Error?
    func load() throws -> TrialLedgerRecord? { record }
    func save(_ record: TrialLedgerRecord) throws {
        if let throwOnSave { throw throwOnSave }
        self.record = record
    }
    func delete() throws {
        record = nil
    }
}

private struct StubStoreKit2Client: StoreKit2Client {
    func loadProducts() async throws -> [BuyoutProduct] { [] }
    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome { .userCancelled }
    func currentVerifiedEntitlements() async -> Set<String> { [] }
    func transactionUpdates() -> AsyncStream<VerifiedBuyoutTransaction> {
        AsyncStream { $0.finish() }
    }
    func cachedOriginalAppVersion() async -> Int64? { nil }
    func restorePurchases() async throws -> VerifiedPurchaseSnapshot { VerifiedPurchaseSnapshot() }
}

private final class MockNotificationCenter: LocalNotificationCenterPort, @unchecked Sendable {
    private let lock = NSLock()
    private var _auth: NotificationAuthorization
    private var _added: [LocalNotificationPayload] = []
    private var _withdrawn: [[String]] = []

    init(auth: NotificationAuthorization) {
        self._auth = auth
    }

    var auth: NotificationAuthorization {
        get { lock.withLock { _auth } }
        set { lock.withLock { _auth = newValue } }
    }
    var added: [LocalNotificationPayload] { lock.withLock { _added } }
    var withdrawn: [[String]] { lock.withLock { _withdrawn } }

    func authorizationStatus() async -> NotificationAuthorization { auth }

    func add(_ payload: LocalNotificationPayload, completion: @escaping @Sendable (Error?) -> Void) {
        lock.withLock { _added.append(payload) }
        completion(nil)
    }

    func removeDeliveredAndPending(identifiers: [String]) {
        lock.withLock { _withdrawn.append(identifiers) }
    }
}

private struct TestPickedPayload: PickedPayload {}

private final class SpyBackupEngine: BackupEngine, @unchecked Sendable {
    var setAutoBackupValue = false
    var setAutoRuleValue = false
    var pausedFlag: Bool

    var setAutoBackupTrueCalls = 0
    var setAutoBackupFalseCalls = 0
    var setAutoRuleTrueCalls = 0
    var setAutoRuleFalseCalls = 0
    var pauseOrResumeCalls = 0
    var retryFailedCalls = 0
    var restoreSkippedCalls = 0
    var addPickedCalls = 0

    init(autoBackupOn: Bool, autoRuleOn: Bool, isPaused: Bool) {
        self.setAutoBackupValue = autoBackupOn
        self.setAutoRuleValue = autoRuleOn
        self.pausedFlag = isPaused
    }

    func facts() -> FlowFacts {
        FlowFacts(view: pausedFlag ? EngineSnapshot(state: .paused, pending: 1) : nil, confirmed: 5, countsReadable: true)
    }
    func observe(_ onChange: @escaping () -> Void) {}
    func pauseOrResume() async { pauseOrResumeCalls += 1 }
    func autoBackup() -> Bool { setAutoBackupValue }
    func setAutoBackup(_ on: Bool) throws {
        if on { setAutoBackupTrueCalls += 1 } else { setAutoBackupFalseCalls += 1 }
        setAutoBackupValue = on
    }
    func backgroundCardDismissed() -> Bool { false }
    func dismissBackgroundCard() throws {}
    func pendingFullPhotoAccess() -> Bool { false }
    func setPendingFullPhotoAccess(_ pending: Bool) throws {}
    func wifiOnly() -> Bool { true }
    func setWifiOnly(_ on: Bool) throws {}
    func wake() async {}
    func autoRule() -> Bool { setAutoRuleValue }
    func setAutoRule(_ on: Bool) throws {
        if on { setAutoRuleTrueCalls += 1 } else { setAutoRuleFalseCalls += 1 }
        setAutoRuleValue = on
    }
    func sendAllowedPhotos() async -> Int { 0 }
    func pickedSummary() -> PickedBatchSummary? { nil }
    func addPicked(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) async -> Int {
        addPickedCalls += 1
        return items.count
    }
    func retryFailed() async throws { retryFailedCalls += 1 }
    func remainingSnapshot() async throws -> RemainingSnapshot { throw FakeBackendError.demoHasNoLedger }
    func cancelRemaining(_ snapshot: RemainingSnapshot) async throws -> Int? { nil }
    func restoreSkipped() async throws { restoreSkippedCalls += 1 }
    func acknowledgeMissingSource() {}
    func notifyOnFailure() -> Bool { true }
    func setNotifyOnFailure(_ on: Bool) throws {}
    func notificationAuthorization() async -> NotificationAuthorization { .authorized }
    func requestNotificationAuthorization() async -> NotificationAuthorization { .authorized }
    @MainActor func openNotificationSettings() {}
    func finishOnboarding() throws {}
    func onboardedCurrent() -> Bool { true }
    func backgroundRefresh() -> BackgroundRefreshAvailability { .available }
    func folderSourceCount() -> Int { 0 }
    func folderSources() async -> [FolderSourceInfo] { [] }
    func addFolderSource(at url: URL, displayName: String) async throws {}
    func reauthorizeFolderSource(id: String, at url: URL) async throws {}
    func removeFolderSource(id: String) throws {}
}

private struct StubOriginalReading: LocalOriginalReading {
    func thumb(mediaId: String, sourceVersion: String, isVideo: Bool, maxPx: Int) async -> UIImage? { nil }
    func copy(mediaId: String, sourceVersion: String, isVideo: Bool, dest: URL, progress: @escaping @Sendable (Double) -> Void) async -> Bool { false }
}
