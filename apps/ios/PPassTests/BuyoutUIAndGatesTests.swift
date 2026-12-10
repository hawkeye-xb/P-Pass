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

        // 托管渲染 UnpairedSettingsView，验证真实 UIWindow + UICollectionView 实例化与双语视觉像素变化，
        // 并真正触发第 1 行（unpairedBuyoutRow）完成第二步导航推入 BuyoutSummaryView（CodeRabbit #8）。
        var enUnpairedPNG: Data?
        try withHostedView(UnpairedSettingsView().environmentObject(app)) { window, pump in
            pump()
            let rootVC = try XCTUnwrap(window.rootViewController)
            let nav = try XCTUnwrap(findNavigationController(in: rootVC))
            XCTAssertEqual(nav.viewControllers.count, 1)
            let cv = try XCTUnwrap(firstCollectionView(in: window))
            XCTAssertGreaterThan(cv.numberOfSections, 0)
            XCTAssertEqual(cv.numberOfItems(inSection: 0), 1)
            XCTAssertTrue(renderedTexts(in: window).contains("Settings"))
            enUnpairedPNG = renderPNG(of: window)

            // 步骤 2：在托管的 UnpairedSettingsView 上真实选中 unpairedBuyoutRow 触发第二步 push。
            let indexPath = IndexPath(item: 0, section: 0)
            cv.selectItem(at: indexPath, animated: false, scrollPosition: .top)
            cv.delegate?.collectionView?(cv, didSelectItemAt: indexPath)
            RunLoop.main.run(until: Date().addingTimeInterval(0.7))
            layoutAllCollectionViews(in: window)
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))

            XCTAssertEqual(
                nav.viewControllers.count,
                2,
                "选中 unpairedBuyoutRow 后必须真实通过 NavigationLink push 到第二页 BuyoutSummaryView"
            )
            let pushedTopView = try XCTUnwrap(nav.topViewController?.view)
            let pushedCV = try XCTUnwrap(firstCollectionView(in: pushedTopView))
            XCTAssertGreaterThanOrEqual(pushedCV.numberOfSections, 3)
            XCTAssertTrue(
                renderedTexts(in: window).contains("One-Time Unlock. Zero Monthly Fees."),
                "第二步 push 落地后导航栏与视图必须显示买断页标题，实际文案: \(renderedTexts(in: window))"
            )
            XCTAssertNotEqual(enUnpairedPNG, renderPNG(of: window), "导航至第二步买断页后画面像素必须变化")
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

        app.setLanguage(.en)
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

    /// CodeRabbit #5：兑换 Offer Code 确认解锁后必须清除此前购买失败残留的 `errorMessage`；取消静默，失败如实报错。
    func testBuyoutOfferCodeRedemptionClearsPriorErrorWhenUnlockedAndPreservesFailures() async throws {
        let fakeEnt = FakeEntitlementService(state: .expiredReadOnly(canExtendGrace: true))
        fakeEnt.purchaseHandler = { _ in .unverified("receipt signature invalid") }
        fakeEnt.refreshHandler = {
            fakeEnt.state = .unlocked(.personal)
        }
        let app = AppModel(
            backend: FakeBackend.make(.normal, entitlement: fakeEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        app.setLanguage(.en)

        let viewModel = BuyoutViewModel()
        await viewModel.purchase(productId: EntitlementConstants.personalProductId, app: app)
        XCTAssertNotNil(viewModel.errorMessage)

        await viewModel.handleOfferCodeRedemption(.success(()), app: app)?.value
        XCTAssertEqual(app.entitlementState, .unlocked(.personal))
        XCTAssertNil(viewModel.errorMessage, "兑换解锁后必须清除此前遗留的 errorMessage")
        XCTAssertEqual(viewModel.statusMessage, L.s("ios_buyout_purchase_unlocked_toast"))

        let unlockedView = BuyoutSummaryContent(
            model: BuyoutProjection.summary(
                state: app.entitlementState,
                ledger: app.entitlementLedger,
                products: app.buyoutProducts,
                trigger: .expiredGate
            ),
            showsCloseButton: true,
            busy: viewModel.busy,
            loadingProducts: viewModel.loadingProducts,
            statusMessage: viewModel.statusMessage,
            errorMessage: viewModel.errorMessage,
            showWhyOneTimePricing: .constant(false),
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let texts = extractRenderedSwiftUITexts(in: unlockedView)
        XCTAssertTrue(texts.contains("Unlocked · Personal"))
        XCTAssertFalse(texts.contains { $0.contains("receipt signature invalid") })

        // 取消静默、真实失败保留错误展示
        viewModel.errorMessage = nil
        _ = viewModel.handleOfferCodeRedemption(.failure(CancellationError()), app: app)
        XCTAssertNil(viewModel.errorMessage)
        _ = viewModel.handleOfferCodeRedemption(.failure(StoreKitError.userCancelled), app: app)
        XCTAssertNil(viewModel.errorMessage)
        _ = viewModel.handleOfferCodeRedemption(.failure(LedgerSaveError.diskDenied), app: app)
        XCTAssertNotNil(viewModel.errorMessage)
    }

    /// CodeRabbit #6：仅加载到部分商品（例如只有个人版、缺家庭版）时保留重载入口并允许非强制重试补齐全部商品。
    func testBuyoutSummaryRetainsReloadActionWhenOnlyOneProductIsLoadedAndRefetchesMissing() async throws {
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

        var reloadCalls = 0
        let fakeEnt = FakeEntitlementService(
            state: .expiredReadOnly(canExtendGrace: true),
            products: [personalProduct]
        )
        fakeEnt.reloadProductsHandler = {
            reloadCalls += 1
            return [personalProduct, familyProduct]
        }

        let app = AppModel(
            backend: FakeBackend.make(.normal, entitlement: fakeEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        app.setLanguage(.en)

        XCTAssertTrue(BuyoutProjection.hasMissingProducts(app.buyoutProducts))
        let partialModel = BuyoutProjection.summary(
            state: app.entitlementState,
            ledger: app.entitlementLedger,
            products: app.buyoutProducts,
            trigger: .manual
        )
        XCTAssertTrue(partialModel.hasMissingProducts)
        XCTAssertNotNil(partialModel.personalButton)
        XCTAssertNil(partialModel.familyButton)

        let partialView = BuyoutSummaryContent(
            model: partialModel,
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
        let partialTexts = extractRenderedSwiftUITexts(in: partialView)
        XCTAssertTrue(partialTexts.contains("Personal Lifetime — 1.00 (One-time)"), "已加载商品必须可购: \(partialTexts)")
        XCTAssertTrue(partialTexts.contains("Reload Purchase Options"), "缺家庭版时必须保留重载按钮: \(partialTexts)")

        let viewModel = BuyoutViewModel()
        await viewModel.reloadProductsIfNeeded(app: app)
        XCTAssertEqual(reloadCalls, 1, "缺失任一商品时重开/回前台非强制刷新必须允许重拉")
        XCTAssertFalse(BuyoutProjection.hasMissingProducts(app.buyoutProducts))

        let fullView = BuyoutSummaryContent(
            model: BuyoutProjection.summary(
                state: app.entitlementState,
                ledger: app.entitlementLedger,
                products: app.buyoutProducts,
                trigger: .manual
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
        let fullTexts = extractRenderedSwiftUITexts(in: fullView)
        XCTAssertTrue(fullTexts.contains("Personal Lifetime — 1.00 (One-time)"))
        XCTAssertTrue(fullTexts.contains("Family Lifetime — 2.00 (Apple Family Sharing, up to 6)"))
        XCTAssertFalse(fullTexts.contains("Reload Purchase Options"), "全部商品就绪后应隐藏重载按钮")

        await viewModel.reloadProductsIfNeeded(app: app)
        XCTAssertEqual(reloadCalls, 1, "全部商品就绪后非强制刷新不再重复请求")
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

    /// `claude` R1 建议 #2：主图回执若带有 `alreadyOnDesktop: true` 必须跳过备份统计累加，仅对真实新增传输与 `newlyTransferred: true` 手选计数。
    func testConfirmedOrderExcludesAlreadyOnDesktopAndCountsNewPickedTransfers() async throws {
        let ledger = InMemoryTrialLedger()
        let store = EntitlementStore(
            ledger: ledger,
            storeKit: StubStoreKit2Client(),
            earlyAdopterDetector: NoHistoryDetector(),
            nowMs: { 1_700_000_000_000 }
        )
        let service = LiveEntitlementService(store: store, logger: CapturingLogger())

        await service.recordConfirmedOrder(
            ConfirmedPrimaryItem(
                orderId: 1,
                mediaId: "m-dup",
                sourceVersion: "v1",
                bucketId: "b1",
                primaryHash: "h-dup",
                captureAtMs: 1_700_000_000_000,
                pairingId: "pair-1",
                alreadyOnDesktop: true
            )
        )
        XCTAssertEqual(service.ledgerSnapshot.cumulativeBackedUpCount, 0)
        XCTAssertEqual(service.state, .notStarted)

        await service.recordConfirmedOrder(
            ConfirmedPrimaryItem(
                orderId: 2,
                mediaId: "m-new",
                sourceVersion: "v1",
                bucketId: "b1",
                primaryHash: "h-new",
                captureAtMs: 1_700_000_001_000,
                pairingId: "pair-1",
                alreadyOnDesktop: false
            )
        )
        XCTAssertEqual(service.ledgerSnapshot.cumulativeBackedUpCount, 1)
        XCTAssertEqual(service.state, .trial(daysRemaining: 30))

        await service.recordPickedConfirmed(newlyTransferred: false)
        XCTAssertEqual(service.ledgerSnapshot.cumulativeBackedUpCount, 1)

        await service.recordPickedConfirmed(newlyTransferred: true)
        XCTAssertEqual(service.ledgerSnapshot.cumulativeBackedUpCount, 2)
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

    /// CodeRabbit #7：当只读到期评估正异步等待系统授权查询时，若期间激活 7 天宽限或买断使权益代次推进为可写，
    /// 陈旧只读评估恢复后必须立即丢弃，绝不倒挂写入到期周期或投递“自动备份已暂停”。
    func testStaleReadOnlyNoticeEvaluationDroppedWhenEntitlementBecomesWritable() async throws {
        let dir = try makeTempDir()
        let noticeStore = DefinitiveNoticeStore(directory: dir)
        let accessBox = EntitlementAccessBox()

        let readOnlyVersion = accessBox.update(
            state: .expiredReadOnly(canExtendGrace: true),
            hasCompletedStoreKitCheck: true
        )

        let staleFacts = DefinitiveFacts(
            pairingId: "pair-1",
            pairingLost: false,
            mediaAccess: .full,
            backgroundRequested: true,
            backgroundRefresh: .available,
            autoRuleOn: true,
            hasUsableSource: true,
            trialExpiredCycle: "base",
            entitlementWritable: false
        )
        let writableFacts = DefinitiveFacts(
            pairingId: "pair-1",
            pairingLost: false,
            mediaAccess: .full,
            backgroundRequested: true,
            backgroundRefresh: .available,
            autoRuleOn: true,
            hasUsableSource: true,
            trialExpiredCycle: nil,
            entitlementWritable: true
        )

        let gatedCenter = GatedMockNotificationCenter(auth: .authorized)
        let logger = CapturingLogger()
        let staleTask = Task {
            await FailureNotifier.evaluate(
                facts: staleFacts,
                notifyEnabled: true,
                store: noticeStore,
                logger: logger,
                center: gatedCenter,
                entitlementVersion: readOnlyVersion,
                currentEntitlementVersion: { accessBox.noticeVersion }
            )
        }

        await gatedCenter.firstAuthGate.waitUntilEntered()

        // 期间激活 7 天宽限并完成新代次可写评估
        let writableVersion = accessBox.update(
            state: .grace(daysRemaining: 7),
            hasCompletedStoreKitCheck: true
        )
        XCTAssertGreaterThan(writableVersion, readOnlyVersion)

        await FailureNotifier.evaluate(
            facts: writableFacts,
            notifyEnabled: true,
            store: noticeStore,
            logger: logger,
            center: gatedCenter,
            entitlementVersion: writableVersion,
            currentEntitlementVersion: { accessBox.noticeVersion }
        )

        gatedCenter.firstAuthGate.release()
        await staleTask.value

        XCTAssertTrue(gatedCenter.added.isEmpty, "过期只读评估在恢复可写后恢复时绝不得补发“自动备份已暂停”")
        XCTAssertTrue(noticeStore.load().notifiedTrialExpiredCycles.isEmpty, "过期评估不得落盘污染到期周期表")
        XCTAssertFalse(noticeStore.load().trialExpiredNoticeActive)

        // 确认新版本再次到期（如宽限结束）时仍可正常投递一次
        let nextExpiredVersion = accessBox.update(
            state: .expiredReadOnly(canExtendGrace: false),
            hasCompletedStoreKitCheck: true
        )
        let nextExpiredFacts = DefinitiveFacts(
            pairingId: "pair-1",
            pairingLost: false,
            mediaAccess: .full,
            backgroundRequested: true,
            backgroundRefresh: .available,
            autoRuleOn: true,
            hasUsableSource: true,
            trialExpiredCycle: "grace",
            entitlementWritable: false
        )
        await FailureNotifier.evaluate(
            facts: nextExpiredFacts,
            notifyEnabled: true,
            store: noticeStore,
            logger: logger,
            center: gatedCenter,
            entitlementVersion: nextExpiredVersion,
            currentEntitlementVersion: { accessBox.noticeVersion }
        )
        XCTAssertEqual(gatedCenter.added.count, 1)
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
            await app.waitForPendingCommands()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertFalse(app.autoRule)
            XCTAssertEqual(engineSpy.setAutoRuleTrueCalls, 0)

            app.buyoutPresentation = nil
            app.setAutoBackup(true)
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertFalse(app.autoBackup)
            XCTAssertEqual(engineSpy.setAutoBackupTrueCalls, 0)

            // 2. 立即备份 / 恢复 / 重试 / 恢复已跳过（CodeRabbit #9：等待异步命令任务完成后再断言后端调用计数仍为 0）
            app.buyoutPresentation = nil
            app.pauseOrResume()
            await app.waitForPendingCommands()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertEqual(engineSpy.pauseOrResumeCalls, 0)

            app.buyoutPresentation = nil
            app.retry()
            await app.waitForPendingCommands()
            XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
            XCTAssertEqual(engineSpy.retryFailedCalls, 0)

            app.buyoutPresentation = nil
            app.restoreSkipped()
            await app.waitForPendingCommands()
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
            await app.waitForPendingCommands()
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
            await app.waitForPendingCommands()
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

        // 正例对照：可写状态下 waitForPendingCommands() 确能等待 4 类异步命令真正执行到计数 +1（证明非同步错位假绿）
        let writableEngine = SpyBackupEngine(autoBackupOn: false, autoRuleOn: false, isPaused: true)
        let writableEnt = FakeEntitlementService(state: .grace(daysRemaining: 7))
        let writableBackend = Backend(
            isDemo: false,
            timeline: FakeBackend.make(.normal).timeline,
            live: FakeBackend.make(.normal).live,
            media: FakeBackend.make(.normal).media,
            pairing: FakeBackend.make(.normal).pairing,
            engine: writableEngine,
            pairingRemovedNotice: FakePairingRemovedNotice(),
            reviewPrompt: FakeReviewPromptService(),
            safeCleanup: cleanupSpy,
            entitlement: writableEnt
        )
        let writableApp = AppModel(backend: writableBackend, languageStore: AppLanguageStore(userDefaults: defaults))
        writableApp.pauseOrResume()
        await writableApp.waitForPendingCommands()
        XCTAssertEqual(writableEngine.pauseOrResumeCalls, 1)

        writableApp.retry()
        await writableApp.waitForPendingCommands()
        XCTAssertEqual(writableEngine.retryFailedCalls, 1)

        writableApp.restoreSkipped()
        await writableApp.waitForPendingCommands()
        XCTAssertEqual(writableEngine.restoreSkippedCalls, 1)

        writableApp.pickedChosen([(fileName: "ok.jpg", mimeType: "image/jpeg", payload: TestPickedPayload())])
        await writableApp.waitForPendingCommands()
        XCTAssertEqual(writableEngine.addPickedCalls, 1)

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

    /// `claude` R1 建议 #1：在试用到期只读态下点击引导条（含后台刷新未开时），被只读门禁拦截并弹出买断页后立即返回，绝不打开系统设置页或范围页。
    func testGuideActionRespectsReadOnlyGateWithoutOpeningSystemSettings() async throws {
        let engineSpy = SpyBackupEngine(autoBackupOn: false, autoRuleOn: true, isPaused: false)
        engineSpy.backgroundRefreshValue = .denied
        let fakeEnt = FakeEntitlementService(state: .expiredReadOnly(canExtendGrace: true))
        let backend = Backend(
            isDemo: false,
            timeline: FakeBackend.make(.normal).timeline,
            live: FakeBackend.make(.normal).live,
            media: FakeBackend.make(.normal).media,
            pairing: FakeBackend.make(.normal).pairing,
            engine: engineSpy,
            pairingRemovedNotice: FakePairingRemovedNotice(),
            reviewPrompt: FakeReviewPromptService(),
            entitlement: fakeEnt
        )
        let app = AppModel(backend: backend, languageStore: AppLanguageStore(userDefaults: defaults))
        var openSettingsCalls = 0
        app.settingsOpener = { openSettingsCalls += 1 }

        app.guideAction(.enableBackground)
        XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
        XCTAssertEqual(openSettingsCalls, 0, "被只读门禁拦截后绝不能再调 openAppSettings()")
        XCTAssertEqual(engineSpy.setAutoBackupTrueCalls, 0)

        // 即使本地自动备份意图早已开启，点击开启后台刷新引导也应先拦截去买断而不是直接跳系统设置
        engineSpy.setAutoBackupValue = true
        app.refresh()
        app.buyoutPresentation = nil
        app.guideAction(.enableBackground)
        XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
        XCTAssertEqual(openSettingsCalls, 0)

        app.buyoutPresentation = nil
        app.wantsScopeEditor = false
        app.guideAction(.enableScope)
        XCTAssertEqual(app.buyoutPresentation?.trigger, .expiredGate)
        XCTAssertFalse(app.wantsScopeEditor)

        // 解锁恢复可写后引导动作恢复正常打开系统设置
        fakeEnt.state = .unlocked(.personal)
        app.syncEntitlement()
        app.guideAction(.enableBackground)
        XCTAssertEqual(openSettingsCalls, 1)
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

    private func findNavigationController(in vc: UIViewController) -> UINavigationController? {
        if let nav = vc as? UINavigationController { return nav }
        for child in vc.children {
            if let found = findNavigationController(in: child) { return found }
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

private final class TestLockedAsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        let shouldWait: Bool = lock.withLock {
            entered = true
            let waiters = enterWaiters
            enterWaiters.removeAll()
            waiters.forEach { $0.resume() }
            return !released
        }
        guard shouldWait else { return }
        await withCheckedContinuation { cont in
            let resumeNow: Bool = lock.withLock {
                if released { return true }
                releaseWaiters.append(cont)
                return false
            }
            if resumeNow { cont.resume() }
        }
    }

    func waitUntilEntered() async {
        let alreadyEntered: Bool = lock.withLock { entered }
        if alreadyEntered { return }
        await withCheckedContinuation { cont in
            let resumeNow: Bool = lock.withLock {
                if entered { return true }
                enterWaiters.append(cont)
                return false
            }
            if resumeNow { cont.resume() }
        }
    }

    func release() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            released = true
            let w = releaseWaiters
            releaseWaiters.removeAll()
            return w
        }
        waiters.forEach { $0.resume() }
    }
}

private final class GatedMockNotificationCenter: LocalNotificationCenterPort, @unchecked Sendable {
    private let lock = NSLock()
    private let _auth: NotificationAuthorization
    private var authCalls = 0
    private var _added: [LocalNotificationPayload] = []
    private var _withdrawn: [[String]] = []
    let firstAuthGate = TestLockedAsyncGate()

    init(auth: NotificationAuthorization) {
        self._auth = auth
    }

    var added: [LocalNotificationPayload] { lock.withLock { _added } }
    var withdrawn: [[String]] { lock.withLock { _withdrawn } }

    func authorizationStatus() async -> NotificationAuthorization {
        let isFirst: Bool = lock.withLock {
            authCalls += 1
            return authCalls == 1
        }
        if isFirst {
            await firstAuthGate.enterAndWait()
        }
        return _auth
    }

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
    var backgroundRefreshValue: BackgroundRefreshAvailability = .available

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
    func backgroundRefresh() -> BackgroundRefreshAvailability { backgroundRefreshValue }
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
