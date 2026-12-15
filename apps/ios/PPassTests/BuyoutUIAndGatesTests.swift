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
extension BuyoutStatMetricColumn: BuyoutBodyInspectable {}
extension BuyoutValueAnchorRow: BuyoutBodyInspectable {}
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
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let texts = extractRenderedSwiftUITexts(in: summaryView)
        XCTAssertTrue(texts.contains("Personal Lifetime · 1.00"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Family Lifetime · 2.00"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("One-time purchase, no subscription. Family Lifetime shares with up to 6 people via Apple Family Sharing."), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("12"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Saved to computer"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("1 MB"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Phone space freed"), "实际文案: \(texts)")
        XCTAssertFalse(texts.contains { $0.contains("0 bytes uploaded to any cloud") }, "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Restore Purchases"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Redeem Code"), "实际文案: \(texts)")
        XCTAssertFalse(texts.contains("Why one-time pricing?"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("One-time purchase, no cloud rent"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Originals go straight to your computer"), "实际文案: \(texts)")
        XCTAssertTrue(texts.contains("Your data is never locked"), "实际文案: \(texts)")

        // 免费 0.00 态同样忠实映射自 Product.displayPrice（无硬编码金额）
        let freeModel = BuyoutProjection.summary(
            state: .notStarted,
            ledger: TrialLedgerRecord(),
            products: [freeProduct],
            trigger: .manual
        )
        XCTAssertEqual(freeModel.personalButton?.title, "Personal Lifetime · 0.00")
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
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let partialTexts = extractRenderedSwiftUITexts(in: partialView)
        XCTAssertTrue(partialTexts.contains("Personal Lifetime · 1.00"), "已加载商品必须可购: \(partialTexts)")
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
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let fullTexts = extractRenderedSwiftUITexts(in: fullView)
        XCTAssertTrue(fullTexts.contains("Personal Lifetime · 1.00"))
        XCTAssertTrue(fullTexts.contains("Family Lifetime · 2.00"))
        XCTAssertFalse(fullTexts.contains("Reload Purchase Options"), "全部商品就绪后应隐藏重载按钮")

        await viewModel.reloadProductsIfNeeded(app: app)
        XCTAssertEqual(reloadCalls, 1, "全部商品就绪后非强制刷新不再重复请求")
    }

    func testBuyoutStringsHaveZeroRealPricingLiterals() throws {
        let enBundle = try XCTUnwrap(Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let zhBundle = try XCTUnwrap(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
        let enPath = try XCTUnwrap(enBundle.url(forResource: "IOS", withExtension: "strings"))
        let zhPath = try XCTUnwrap(zhBundle.url(forResource: "IOS", withExtension: "strings"))
        let enDict = try XCTUnwrap(NSDictionary(contentsOf: enPath) as? [String: String])
        let zhDict = try XCTUnwrap(NSDictionary(contentsOf: zhPath) as? [String: String])

        let currencyRegex = try NSRegularExpression(pattern: #"(?:\$|¥|€|£)\s*\d+(?:\.\d+)?|\d+\.\d{2}"#)
        for (lang, dict) in [("en", enDict), ("zh-Hans", zhDict)] {
            XCTAssertNil(dict["ios_buyout_stats_zero_cloud"], "\(lang) 不应再保留冗余云端 0 字节统计行")
            for (key, value) in dict where key.hasPrefix("ios_buyout_") {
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
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let enTexts = extractRenderedSwiftUITexts(in: enSummaryView)
        XCTAssertTrue(enTexts.contains("14"), "实际文案: \(enTexts)")
        XCTAssertTrue(enTexts.contains("Saved to computer"), "实际文案: \(enTexts)")
        XCTAssertTrue(enTexts.contains(expectedBytes), "实际文案: \(enTexts)")
        XCTAssertTrue(enTexts.contains("Phone space freed"), "实际文案: \(enTexts)")
        XCTAssertFalse(enTexts.contains { $0.contains("0 bytes uploaded to any cloud") })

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
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let zhTexts = extractRenderedSwiftUITexts(in: zhSummaryView)
        XCTAssertTrue(zhTexts.contains("14"), "实际文案: \(zhTexts)")
        XCTAssertTrue(zhTexts.contains("已存到电脑"), "实际文案: \(zhTexts)")
        XCTAssertTrue(zhTexts.contains(expectedBytes), "实际文案: \(zhTexts)")
        XCTAssertTrue(zhTexts.contains("已腾出空间"), "实际文案: \(zhTexts)")
        XCTAssertFalse(zhTexts.contains { $0.contains("上传至任何云端") })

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
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: { try? app.activateOneTimeGrace() },
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let beforeGraceTexts = extractRenderedSwiftUITexts(in: beforeGraceView)
        XCTAssertTrue(beforeGraceTexts.contains("Extend trial by 7 days"))
        XCTAssertTrue(beforeGraceTexts.contains("Available once"))
        XCTAssertEqual(beforeGraceView.model.oneTimeGraceFootnote, "Available once")
        let enabledGraceRowPNG: Data
        let enabledGraceRowSize: CGSize
        do {
            var captured: Data?
            var capturedSize: CGSize?
            try withHostedView(beforeGraceView) { window, pump in
                pump()
                let hit = try XCTUnwrap(
                    findListRowCell(containingAccessibilityIdentifier: "buyoutOneTimeGraceButton", in: window),
                    "宽限行必须渲染在真实 UICollectionViewCell 列表行容器且带 buyoutOneTimeGraceButton 标识；\(listRowDiagnostics(in: window))"
                )
                XCTAssertGreaterThan(hit.cellFrameInWindow.width, 0)
                XCTAssertGreaterThanOrEqual(
                    hit.cellFrameInWindow.height,
                    PPUI.Layout.rowMinHeight,
                    "宽限列表行真实高度必须满足 PPUI.Layout.rowMinHeight (\(PPUI.Layout.rowMinHeight))"
                )
                XCTAssertGreaterThan(hit.node.frame.width, 0)
                XCTAssertGreaterThan(hit.node.frame.height, 0)
                XCTAssertFalse(hit.node.traits.contains(.notEnabled), "busy=false 时宽限行必须可交互")
                XCTAssertTrue(hit.node.isEnabled)
                let png = try XCTUnwrap(
                    renderCroppedPNG(of: window, cropRect: hit.cellFrameInWindow),
                    "busy=false 宽限行裁切 PNG 不能为空"
                )
                let img = try XCTUnwrap(UIImage(data: png))
                XCTAssertGreaterThan(img.size.width, 0)
                XCTAssertGreaterThan(img.size.height, 0)
                captured = png
                capturedSize = img.size
            }
            enabledGraceRowPNG = try XCTUnwrap(captured)
            enabledGraceRowSize = try XCTUnwrap(capturedSize)
        }

        let busyGraceView = BuyoutSummaryContent(
            model: beforeGraceView.model,
            showsCloseButton: true,
            busy: true,
            loadingProducts: false,
            statusMessage: nil,
            errorMessage: nil,
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: { try? app.activateOneTimeGrace() },
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        try withHostedView(busyGraceView) { window, pump in
            pump()
            let hit = try XCTUnwrap(
                findListRowCell(containingAccessibilityIdentifier: "buyoutOneTimeGraceButton", in: window),
                "busy=true 时宽限行列表容器仍应存在且处于禁用态；\(listRowDiagnostics(in: window))"
            )
            XCTAssertGreaterThan(hit.cellFrameInWindow.width, 0)
            XCTAssertGreaterThanOrEqual(hit.cellFrameInWindow.height, PPUI.Layout.rowMinHeight)
            XCTAssertGreaterThan(hit.node.frame.width, 0)
            XCTAssertGreaterThan(hit.node.frame.height, 0)
            XCTAssertTrue(hit.node.traits.contains(.notEnabled), "busy=true 时宽限行必须进入 .notEnabled 禁用态")
            XCTAssertFalse(hit.node.isEnabled)
            let busyGraceRowPNG = try XCTUnwrap(
                renderCroppedPNG(of: window, cropRect: hit.cellFrameInWindow),
                "busy=true 宽限行裁切 PNG 不能为空"
            )
            let img = try XCTUnwrap(UIImage(data: busyGraceRowPNG))
            XCTAssertGreaterThan(img.size.width, 0)
            XCTAssertGreaterThan(img.size.height, 0)
            XCTAssertEqual(enabledGraceRowSize, img.size, "1200pt 下 busy=false 与 busy=true 裁切图尺寸必须一致")
            XCTAssertNotEqual(enabledGraceRowPNG, busyGraceRowPNG, "busy=true 时宽限行自身裁切区域必须产生真实视觉禁用变化")
        }
        // 矮屏（667pt）虚拟化列表场景下，滚入居中实例化后同样必须稳定命中并可裁切对比
        let shortEnabledPNG: Data
        let shortEnabledSize: CGSize
        do {
            var captured: Data?
            var capturedSize: CGSize?
            try withHostedView(beforeGraceView, windowHeight: 667) { window, pump in
                pump()
                let hit = try XCTUnwrap(
                    findListRowCell(containingAccessibilityIdentifier: "buyoutOneTimeGraceButton", in: window),
                    "667pt 矮屏下宽限行必须滚入实例化；\(listRowDiagnostics(in: window))"
                )
                XCTAssertTrue(window.bounds.contains(hit.cellFrameInWindow), "667pt 矮屏滚入居中后 cellFrameInWindow 必须完整落在 window.bounds 内")
                XCTAssertGreaterThanOrEqual(hit.cellFrameInWindow.height, PPUI.Layout.rowMinHeight)
                XCTAssertFalse(hit.node.traits.contains(.notEnabled))
                XCTAssertTrue(hit.node.isEnabled)
                let png = try XCTUnwrap(renderCroppedPNG(of: window, cropRect: hit.cellFrameInWindow))
                let img = try XCTUnwrap(UIImage(data: png))
                XCTAssertGreaterThan(img.size.width, 0)
                XCTAssertGreaterThan(img.size.height, 0)
                captured = png
                capturedSize = img.size
            }
            shortEnabledPNG = try XCTUnwrap(captured)
            shortEnabledSize = try XCTUnwrap(capturedSize)
        }
        try withHostedView(busyGraceView, windowHeight: 667) { window, pump in
            pump()
            let hit = try XCTUnwrap(
                findListRowCell(containingAccessibilityIdentifier: "buyoutOneTimeGraceButton", in: window),
                "667pt 矮屏 busy=true 下宽限行必须滚入实例化；\(listRowDiagnostics(in: window))"
            )
            XCTAssertTrue(window.bounds.contains(hit.cellFrameInWindow))
            XCTAssertGreaterThanOrEqual(hit.cellFrameInWindow.height, PPUI.Layout.rowMinHeight)
            XCTAssertTrue(hit.node.traits.contains(.notEnabled))
            XCTAssertFalse(hit.node.isEnabled)
            let shortBusyPNG = try XCTUnwrap(renderCroppedPNG(of: window, cropRect: hit.cellFrameInWindow))
            let shortBusyImg = try XCTUnwrap(UIImage(data: shortBusyPNG))
            XCTAssertGreaterThan(shortBusyImg.size.width, 0)
            XCTAssertGreaterThan(shortBusyImg.size.height, 0)
            XCTAssertEqual(shortEnabledSize, shortBusyImg.size, "667pt 下 busy=false 与 busy=true 裁切图尺寸必须一致")
            XCTAssertNotEqual(shortEnabledPNG, shortBusyPNG, "667pt 矮屏下 busy=true 宽限行自身裁切区域必须产生真实视觉禁用变化")
        }
        var beforeGracePNG: Data?
        try withHostedView(BuyoutSummaryView(trigger: .expiredGate, showsCloseButton: true).environmentObject(app)) { window, pump in
            pump()
            beforeGracePNG = renderPNG(of: window)
        }

        extractButtonActions(in: beforeGraceView)
            .first { $0.texts.contains("Extend trial by 7 days") }?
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
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        XCTAssertFalse(extractRenderedSwiftUITexts(in: afterGraceView).contains("Extend trial by 7 days"))
        var afterGracePNG: Data?
        try withHostedView(BuyoutSummaryView(trigger: .expiredGate, showsCloseButton: true).environmentObject(app)) { window, pump in
            pump()
            afterGracePNG = renderPNG(of: window)
        }
        XCTAssertNotEqual(beforeGracePNG, afterGracePNG, "激活宽限后买断页渲染像素必须更新且宽限按钮永久消失")

        XCTAssertThrowsError(try app.activateOneTimeGrace(), "已使用过宽限不可重入")
    }

    // MARK: - Issue #2368 INV-1..4 Regression Tests

    /// INV-1：兑换代码空返回（交易快照与权益等级无变化）绝不误报成功；新增交易或由早期支持者/个人升级家庭版时正确提示成功。
    func testOfferCodeRedemptionEmptyDismissalIsSilentAndUpgradeOrNewTransactionReportsSuccess() async throws {
        // 1. 早期支持者直接关弹窗（.success(()) 但无新增交易、无等级升级）-> 静默不误报
        let earlyEnt = FakeEntitlementService(state: .unlocked(.earlyAdopter), verifiedTransactionIds: [])
        let earlyApp = AppModel(
            backend: FakeBackend.make(.normal, entitlement: earlyEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        earlyApp.setLanguage(.en)
        let earlyVM = BuyoutViewModel()
        earlyVM.prepareOfferCodeRedemption(app: earlyApp)
        await earlyVM.handleOfferCodeRedemption(.success(()), app: earlyApp)?.value
        XCTAssertNil(earlyVM.statusMessage, "早期支持者空返回不得提示成功")
        XCTAssertNil(earlyApp.buyoutToast, "早期支持者空返回不得弹出成功 toast")

        // 未先调 prepareOfferCodeRedemption 的直接回调路径同样静默
        await earlyVM.handleOfferCodeRedemption(.success(()), app: earlyApp)?.value
        XCTAssertNil(earlyVM.statusMessage)
        XCTAssertNil(earlyApp.buyoutToast)

        // 2. 已购个人版（含既有交易 101）空返回 -> 静默不误报
        let personalEnt = FakeEntitlementService(state: .unlocked(.personal), verifiedTransactionIds: [101])
        let personalApp = AppModel(
            backend: FakeBackend.make(.normal, entitlement: personalEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        personalApp.setLanguage(.en)
        let personalVM = BuyoutViewModel()
        personalVM.prepareOfferCodeRedemption(app: personalApp)
        await personalVM.handleOfferCodeRedemption(.success(()), app: personalApp)?.value
        XCTAssertNil(personalVM.statusMessage)
        XCTAssertNil(personalApp.buyoutToast)

        // 3. 已购家庭版（含既有交易 201）空返回 -> 静默；收到新增已验签交易 303 -> 正确提示成功
        let familyEnt = FakeEntitlementService(state: .unlocked(.family), verifiedTransactionIds: [201])
        let familyApp = AppModel(
            backend: FakeBackend.make(.normal, entitlement: familyEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        familyApp.setLanguage(.en)
        let familyVM = BuyoutViewModel()
        familyVM.prepareOfferCodeRedemption(app: familyApp)
        await familyVM.handleOfferCodeRedemption(.success(()), app: familyApp)?.value
        XCTAssertNil(familyVM.statusMessage)
        XCTAssertNil(familyApp.buyoutToast)

        familyVM.prepareOfferCodeRedemption(app: familyApp)
        familyEnt.refreshHandler = {
            familyEnt.verifiedTransactionIds = [201, 303]
        }
        await familyVM.handleOfferCodeRedemption(.success(()), app: familyApp)?.value
        XCTAssertEqual(familyVM.statusMessage, L.s("ios_buyout_purchase_unlocked_toast"))
        XCTAssertEqual(familyApp.buyoutToast, L.s("ios_buyout_purchase_unlocked_toast"))

        // 4. 未解锁态空返回 -> 静默；若刷新仅检出早期支持者（非 StoreKit 交易）-> 仍不误报为兑换码成功
        let unpaidEnt = FakeEntitlementService(state: .notStarted, verifiedTransactionIds: [])
        let unpaidApp = AppModel(
            backend: FakeBackend.make(.normal, entitlement: unpaidEnt),
            languageStore: AppLanguageStore(userDefaults: defaults)
        )
        unpaidApp.setLanguage(.en)
        let unpaidVM = BuyoutViewModel()
        unpaidVM.prepareOfferCodeRedemption(app: unpaidApp)
        unpaidEnt.refreshHandler = {
            unpaidEnt.state = .unlocked(.earlyAdopter)
        }
        await unpaidVM.handleOfferCodeRedemption(.success(()), app: unpaidApp)?.value
        XCTAssertNil(unpaidVM.statusMessage, "无 StoreKit 交易的早期支持者识别不得误报兑换码成功")
        XCTAssertNil(unpaidApp.buyoutToast)

        // 5. 早期支持者通过兑换码升级家庭共享版（含面板尚未关闭时 Transaction.updates 已先推进状态的竞态）-> 正确报成功并清除旧错误
        earlyVM.errorMessage = "previous error"
        earlyVM.prepareOfferCodeRedemption(app: earlyApp)
        earlyEnt.state = .unlocked(.family)
        earlyEnt.verifiedTransactionIds = [505]
        earlyApp.syncEntitlement()
        await earlyVM.handleOfferCodeRedemption(.success(()), app: earlyApp)?.value
        XCTAssertNil(earlyVM.errorMessage)
        XCTAssertEqual(earlyVM.statusMessage, L.s("ios_buyout_purchase_unlocked_toast"))
        XCTAssertEqual(earlyApp.buyoutToast, L.s("ios_buyout_purchase_unlocked_toast"))

        // 6. 个人终身版升级家庭共享版 -> 正确报成功
        personalVM.prepareOfferCodeRedemption(app: personalApp)
        personalEnt.refreshHandler = {
            personalEnt.state = .unlocked(.family)
            personalEnt.verifiedTransactionIds = [101, 202]
        }
        await personalVM.handleOfferCodeRedemption(.success(()), app: personalApp)?.value
        XCTAssertEqual(personalVM.statusMessage, L.s("ios_buyout_purchase_unlocked_toast"))
        XCTAssertEqual(personalApp.buyoutToast, L.s("ios_buyout_purchase_unlocked_toast"))
    }

    /// INV-2：早期支持者明确本人永久免费解锁；早期支持者与个人版保留克制升级家庭共享版入口，仅家庭版隐藏购买区；设置行去掉重复文字。
    func testEarlyAdopterAndPersonalRetainFamilyUpgradeEntryAndRemoveDuplicateStatusRowText() throws {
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
        let promoFamilyProduct = BuyoutProduct(
            id: EntitlementConstants.familyProductId,
            displayName: "Family Lifetime",
            description: "Promo family unlock",
            displayPrice: "0.00",
            price: .zero,
            isFamilyShareable: true
        )

        // 1. 设置行去重（中英文全覆盖）
        for (lang, expectedEarly, expectedPersonal, expectedFamily) in [
            (AppLanguage.zh, "早期支持者", "个人版", "家庭共享"),
            (AppLanguage.en, "Early Supporter", "Personal", "Family Sharing"),
        ] {
            L.apply(lang, defaults: defaults)
            for (source, expectedLabel) in [
                (EntitlementUnlockSource.earlyAdopter, expectedEarly),
                (.personal, expectedPersonal),
                (.family, expectedFamily),
            ] {
                let row = BuyoutProjection.statusRow(state: .unlocked(source))
                XCTAssertNil(row.subtitle, "\(lang) \(source) 设置行副标题不得与右侧标签重复")
                XCTAssertEqual(row.trailingText, expectedLabel)
                let rowTexts = extractRenderedSwiftUITexts(in: BuyoutStatusRowView(state: .unlocked(source)))
                XCTAssertEqual(
                    rowTexts.filter { $0 == expectedLabel }.count,
                    1,
                    "\(lang) \(source) 设置行标签只能出现 1 次，实际: \(rowTexts)"
                )
            }
        }

        // 2. 早期支持者（中英）：明确单人永久免费口径 + 保留家庭升级按钮 + 仅需加载家庭商品
        L.apply(.zh, defaults: defaults)
        let zhEarlyModel = BuyoutProjection.summary(
            state: .unlocked(.earlyAdopter),
            ledger: TrialLedgerRecord(),
            products: [personalProduct, familyProduct],
            trigger: .manual
        )
        XCTAssertTrue(zhEarlyModel.unlockedDetailText?.contains("当前账号本人已永久免费解锁") == true)
        XCTAssertTrue(zhEarlyModel.showsPurchaseSection)
        XCTAssertNil(zhEarlyModel.personalButton)
        XCTAssertEqual(zhEarlyModel.familyButton?.title, "升级 · 2.00")
        XCTAssertFalse(BuyoutProjection.hasMissingProducts([familyProduct], for: .unlocked(.earlyAdopter)))
        XCTAssertTrue(BuyoutProjection.hasMissingProducts([personalProduct], for: .unlocked(.earlyAdopter)))

        L.apply(.en, defaults: defaults)
        let enEarlyModel = BuyoutProjection.summary(
            state: .unlocked(.earlyAdopter),
            ledger: TrialLedgerRecord(),
            products: [personalProduct, familyProduct],
            trigger: .manual
        )
        XCTAssertTrue(enEarlyModel.unlockedDetailText?.contains("permanently unlocked free for your personal account") == true)
        XCTAssertTrue(enEarlyModel.showsPurchaseSection)
        XCTAssertNil(enEarlyModel.personalButton)
        XCTAssertEqual(enEarlyModel.familyButton?.title, "Upgrade · 2.00")

        // 价格 100% 动态取自 Product.displayPrice（含 0.00）
        let promoEarlyModel = BuyoutProjection.summary(
            state: .unlocked(.earlyAdopter),
            ledger: TrialLedgerRecord(),
            products: [promoFamilyProduct],
            trigger: .manual
        )
        XCTAssertEqual(promoEarlyModel.familyButton?.title, "Upgrade · 0.00")

        // 点击早期支持者页的家庭升级按钮直达家庭终身版购买
        var purchasedIds: [String] = []
        let earlyView = BuyoutSummaryContent(
            model: enEarlyModel,
            showsCloseButton: true,
            busy: false,
            loadingProducts: false,
            statusMessage: nil,
            errorMessage: nil,
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { purchasedIds.append($0) },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let earlyTexts = extractRenderedSwiftUITexts(in: earlyView)
        XCTAssertTrue(earlyTexts.contains("Upgrade · 2.00"), "实际文案: \(earlyTexts)")
        XCTAssertFalse(earlyTexts.contains { $0.contains("Personal Lifetime") })
        extractButtonActions(in: earlyView)
            .first { $0.texts.contains("Upgrade · 2.00") }?
            .action()
        XCTAssertEqual(purchasedIds, [EntitlementConstants.familyProductId])

        // 3. 个人终身版：同样保留家庭升级入口，不展示个人版按钮
        let personalModel = BuyoutProjection.summary(
            state: .unlocked(.personal),
            ledger: TrialLedgerRecord(),
            products: [personalProduct, familyProduct],
            trigger: .manual
        )
        XCTAssertTrue(personalModel.showsPurchaseSection)
        XCTAssertNil(personalModel.personalButton)
        XCTAssertEqual(personalModel.familyButton?.id, EntitlementConstants.familyProductId)

        // 4. 家庭终身版：彻底隐藏购买区
        let familyModel = BuyoutProjection.summary(
            state: .unlocked(.family),
            ledger: TrialLedgerRecord(),
            products: [personalProduct, familyProduct],
            trigger: .manual
        )
        XCTAssertFalse(familyModel.showsPurchaseSection)
        XCTAssertNil(familyModel.personalButton)
        XCTAssertNil(familyModel.familyButton)
        XCTAssertFalse(familyModel.hasMissingProducts)
        XCTAssertFalse(BuyoutProjection.hasMissingProducts([], for: .unlocked(.family)))

        let familyView = BuyoutSummaryContent(
            model: familyModel,
            showsCloseButton: true,
            busy: false,
            loadingProducts: false,
            statusMessage: nil,
            errorMessage: nil,
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let familyTexts = extractRenderedSwiftUITexts(in: familyView)
        XCTAssertFalse(familyTexts.contains { $0.contains("Upgrade to Family Sharing") || $0.contains("Upgrade · ") })
        XCTAssertFalse(familyTexts.contains { $0.contains("Personal Lifetime") })
        XCTAssertFalse(familyTexts.contains("Reload Purchase Options"))
    }

    /// INV-3：已解锁老用户优先用 OrderStore（及 OfflineMetadataIndex）已确认备份记录兜底展示非零统计；仍为 0 且已解锁时隐藏空统计卡；试用/到期态照常展示。
    func testUnlockedStatsCardFallsBackToOrderStoreRecordsAndHidesWhenZero() async throws {
        let dir = try makeTempDir()
        let orders = try SQLiteOrderStore(directory: dir, logger: CapturingLogger())
        let offlineIndex = try OfflineMetadataIndex(directory: dir, logger: CapturingLogger())

        // 1. 空库读取返回 0
        XCTAssertEqual(BuyoutLocalBackupStatsReader.read(orders: orders, offlineIndex: offlineIndex), .zero)

        // 2. 写入 2 条已确认订单（1 条由 offlineIndex 提供字节，1 条由文件夹 sourceVersion 提供字节）+ 1 条待传 + 1 条失败
        let photoHash = String(repeating: "ab", count: 32)
        _ = try orders.insert(NewOrder(
            mediaId: "ph-confirmed-1",
            sourceVersion: "1:original",
            bucketId: "cam",
            contentHash: photoHash,
            state: .confirmed,
            pairingId: "pair-1"
        ))
        try offlineIndex.upsertAssets([
            OfflineAssetRecord(
                hash: photoHash,
                takenAt: 1_700_000_000_000,
                mediaType: "image",
                width: 4032,
                height: 3024,
                bytes: 3_000_000,
                durationMs: nil,
                thumbhash: nil,
                srcDevice: "iphone"
            ),
        ])
        _ = try orders.insert(NewOrder(
            mediaId: "folder:s1:doc1",
            sourceVersion: "1700000000:1500000",
            bucketId: "folder:s1",
            contentHash: String(repeating: "cd", count: 32),
            state: .confirmed,
            pairingId: "pair-1"
        ))
        _ = try orders.insert(NewOrder(
            mediaId: "ph-pending",
            sourceVersion: "1:original",
            bucketId: "cam",
            contentHash: nil,
            state: .pending,
            pairingId: "pair-1"
        ))
        _ = try orders.insert(NewOrder(
            mediaId: "ph-failed",
            sourceVersion: "1:original",
            bucketId: "cam",
            contentHash: nil,
            state: .failed,
            pairingId: "pair-1"
        ))

        let readStats = BuyoutLocalBackupStatsReader.read(orders: orders, offlineIndex: offlineIndex)
        XCTAssertEqual(readStats.confirmedCount, 2)
        XCTAssertEqual(readStats.confirmedBytes, 4_500_000)

        // LiveEntitlementService 异步刷新兜底统计并通知观察者
        let store = EntitlementStore(
            ledger: InMemoryTrialLedger(),
            storeKit: StubStoreKit2Client(),
            earlyAdopterDetector: NoHistoryDetector(),
            nowMs: { 1_700_000_000_000 }
        )
        var observerNotified = 0
        let liveService = LiveEntitlementService(
            store: store,
            localBackupStatsProvider: {
                BuyoutLocalBackupStatsReader.read(orders: orders, offlineIndex: offlineIndex)
            },
            logger: CapturingLogger()
        )
        liveService.observe { observerNotified += 1 }
        await liveService.refreshFallbackBackupStats()
        XCTAssertEqual(liveService.fallbackBackupStats, readStats)
        XCTAssertGreaterThanOrEqual(observerNotified, 1)

        // 3. 已解锁且无记录 -> 隐藏空统计卡（中英文均不展示 0 项 / Zero KB）
        L.apply(.en, defaults: defaults)
        let zeroUnlockedModel = BuyoutProjection.summary(
            state: .unlocked(.earlyAdopter),
            ledger: TrialLedgerRecord(),
            products: [],
            trigger: .manual,
            fallbackStats: .zero
        )
        XCTAssertFalse(zeroUnlockedModel.showsStatsCard)
        let zeroUnlockedView = BuyoutSummaryContent(
            model: zeroUnlockedModel,
            showsCloseButton: true,
            busy: false,
            loadingProducts: false,
            statusMessage: nil,
            errorMessage: nil,
            onRetryVerification: {},
            onReloadProducts: {},
            onPurchase: { _ in },
            onActivateGrace: {},
            onRestore: {},
            onRedeem: {},
            onClose: {}
        )
        let zeroTexts = extractRenderedSwiftUITexts(in: zeroUnlockedView)
        XCTAssertTrue(zeroUnlockedModel.statMetrics.isEmpty)
        XCTAssertFalse(zeroTexts.contains("Saved to computer") || zeroTexts.contains("Phone space freed") || zeroTexts.contains("Originals backed up"), "实际文案: \(zeroTexts)")
        XCTAssertFalse(zeroTexts.contains { $0.contains("0 bytes uploaded") }, "实际文案: \(zeroTexts)")

        // 4. 已解锁有 OrderStore 兜底记录（含字节）-> 展示非零张数与总字节，绝不显示 Zero KB
        let fallbackModel = BuyoutProjection.summary(
            state: .unlocked(.earlyAdopter),
            ledger: TrialLedgerRecord(),
            products: [],
            trigger: .manual,
            fallbackStats: readStats
        )
        XCTAssertTrue(fallbackModel.showsStatsCard)
        let expectedTotalBytes = ByteCountFormatter.string(fromByteCount: 4_500_000, countStyle: .file)
        XCTAssertEqual(fallbackModel.statMetrics.map(\.value), ["2", expectedTotalBytes])
        XCTAssertEqual(fallbackModel.statMetrics.map(\.label), ["Saved to computer", "Originals backed up"])

        L.apply(.zh, defaults: defaults)
        let zhFallbackModel = BuyoutProjection.summary(
            state: .unlocked(.earlyAdopter),
            ledger: TrialLedgerRecord(),
            products: [],
            trigger: .manual,
            fallbackStats: readStats
        )
        XCTAssertTrue(zhFallbackModel.showsStatsCard)
        XCTAssertEqual(zhFallbackModel.statMetrics.map(\.value), ["2", expectedTotalBytes])
        XCTAssertEqual(zhFallbackModel.statMetrics.map(\.label), ["已存到电脑", "原图总大小"])

        // 5. 已解锁有兜底张数但字节为 0 -> 仅展示张数指标，省略空洞的 0 KB 指标
        let countOnlyModel = BuyoutProjection.summary(
            state: .unlocked(.earlyAdopter),
            ledger: TrialLedgerRecord(),
            products: [],
            trigger: .manual,
            fallbackStats: BuyoutLocalBackupStats(confirmedCount: 15, confirmedBytes: 0)
        )
        XCTAssertTrue(countOnlyModel.showsStatsCard)
        XCTAssertEqual(countOnlyModel.statMetrics.map(\.id), ["backedUp"])

        // 6. 试用/到期成果单态即使为 0 仍照常展示双栏指标卡
        for nonUnlocked in [EntitlementState.trial(daysRemaining: 10), .expiredReadOnly(canExtendGrace: true)] {
            let trialModel = BuyoutProjection.summary(
                state: nonUnlocked,
                ledger: TrialLedgerRecord(),
                products: [],
                trigger: .expiredGate,
                fallbackStats: .zero
            )
            XCTAssertTrue(trialModel.showsStatsCard, "\(nonUnlocked) 下应照常展示成果统计卡")
            XCTAssertEqual(trialModel.statMetrics.map(\.id), ["backedUp", "freedSpace"])
        }
    }

    /// INV-4：已解锁态完全隐藏原问号折叠说明；未付费/试用态移除问号自证折叠，改为直接展示 3 条中英双语正向价值锚点。
    func testValueAnchorsReplaceWhyDisclosureOnUnpaidStatesAndHideWhenUnlocked() throws {
        // 1. 未付费/试用态（中文与英文）
        for unpaidState in [
            EntitlementState.notStarted,
            .trial(daysRemaining: 20),
            .grace(daysRemaining: 5),
            .expiredReadOnly(canExtendGrace: true),
            .ledgerUnavailable,
        ] {
            L.apply(.zh, defaults: defaults)
            let zhModel = BuyoutProjection.summary(
                state: unpaidState,
                ledger: TrialLedgerRecord(),
                products: [],
                trigger: .manual
            )
            XCTAssertEqual(zhModel.valueAnchors.count, 3)
            let zhView = BuyoutSummaryContent(
                model: zhModel,
                showsCloseButton: true,
                busy: false,
                loadingProducts: false,
                statusMessage: nil,
                errorMessage: nil,
                onRetryVerification: {},
                onReloadProducts: {},
                onPurchase: { _ in },
                onActivateGrace: {},
                onRestore: {},
                onRedeem: {},
                onClose: {}
            )
            let zhTexts = extractRenderedSwiftUITexts(in: zhView)
            XCTAssertTrue(zhTexts.contains("一次买断，省掉云盘月租"), "实际文案: \(zhTexts)")
            XCTAssertTrue(zhTexts.contains("无自动续费、无隐形月费。"), "实际文案: \(zhTexts)")
            XCTAssertTrue(zhTexts.contains("原图直存你自己的电脑"), "实际文案: \(zhTexts)")
            XCTAssertTrue(zhTexts.contains("不上传任何云盘，隐私完全归你。"), "实际文案: \(zhTexts)")
            XCTAssertTrue(zhTexts.contains("永不锁死数据"), "实际文案: \(zhTexts)")
            XCTAssertTrue(zhTexts.contains("即使不买断，已备份的照片也永久可看、可存回。"), "实际文案: \(zhTexts)")
            XCTAssertFalse(zhTexts.contains("为什么是一次性买断？"))
            XCTAssertFalse(zhTexts.contains { $0.contains("没有任何云端服务器") })

            L.apply(.en, defaults: defaults)
            let enModel = BuyoutProjection.summary(
                state: unpaidState,
                ledger: TrialLedgerRecord(),
                products: [],
                trigger: .manual
            )
            XCTAssertEqual(enModel.valueAnchors.count, 3)
            let enView = BuyoutSummaryContent(
                model: enModel,
                showsCloseButton: true,
                busy: false,
                loadingProducts: false,
                statusMessage: nil,
                errorMessage: nil,
                onRetryVerification: {},
                onReloadProducts: {},
                onPurchase: { _ in },
                onActivateGrace: {},
                onRestore: {},
                onRedeem: {},
                onClose: {}
            )
            let enTexts = extractRenderedSwiftUITexts(in: enView)
            XCTAssertTrue(enTexts.contains("One-time purchase, no cloud rent"), "实际文案: \(enTexts)")
            XCTAssertTrue(enTexts.contains("No auto-renewals and no hidden monthly fees."), "实际文案: \(enTexts)")
            XCTAssertTrue(enTexts.contains("Originals go straight to your computer"), "实际文案: \(enTexts)")
            XCTAssertTrue(enTexts.contains("Nothing is uploaded to any cloud drive—your privacy stays yours."), "实际文案: \(enTexts)")
            XCTAssertTrue(enTexts.contains("Your data is never locked"), "实际文案: \(enTexts)")
            XCTAssertTrue(enTexts.contains("Even without buying, backed-up photos stay free to view and save forever."), "实际文案: \(enTexts)")
            XCTAssertFalse(enTexts.contains("Why one-time pricing?"))
            XCTAssertFalse(enTexts.contains { $0.contains("zero cloud servers") })
        }

        // 2. 已解锁态完全隐藏正向价值锚点与原问号折叠说明
        for unlockedSource in [EntitlementUnlockSource.earlyAdopter, .personal, .family] {
            L.apply(.zh, defaults: defaults)
            let model = BuyoutProjection.summary(
                state: .unlocked(unlockedSource),
                ledger: TrialLedgerRecord(),
                products: [],
                trigger: .manual
            )
            XCTAssertTrue(model.valueAnchors.isEmpty)
            let view = BuyoutSummaryContent(
                model: model,
                showsCloseButton: true,
                busy: false,
                loadingProducts: false,
                statusMessage: nil,
                errorMessage: nil,
                onRetryVerification: {},
                onReloadProducts: {},
                onPurchase: { _ in },
                onActivateGrace: {},
                onRestore: {},
                onRedeem: {},
                onClose: {}
            )
            let texts = extractRenderedSwiftUITexts(in: view)
            XCTAssertFalse(texts.contains("为什么是一次性买断？"))
            XCTAssertFalse(texts.contains("一次买断，省掉云盘月租"))
        }
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("buyout-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func withHostedView<V: View>(_ root: V, windowHeight: CGFloat = 1200, _ body: (UIWindow, () -> Void) throws -> Void) throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let host = UIHostingController(rootView: root)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: windowHeight)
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

    private func accessibilityIdentifier(of node: AnyObject) -> String? {
        if let ident = node as? UIAccessibilityIdentification {
            return ident.accessibilityIdentifier
        }
        if let obj = node as? NSObject {
            let sel = NSSelectorFromString("accessibilityIdentifier")
            if obj.responds(to: sel) {
                return obj.perform(sel)?.takeUnretainedValue() as? String
            }
        }
        return nil
    }

    private func findAccessibilityNode(
        identifier: String,
        in root: UIView
    ) -> (frame: CGRect, traits: UIAccessibilityTraits, isEnabled: Bool)? {
        var visited = Set<ObjectIdentifier>()

        func walk(_ node: AnyObject) -> (frame: CGRect, traits: UIAccessibilityTraits, isEnabled: Bool)? {
            let oid = ObjectIdentifier(node)
            guard visited.insert(oid).inserted else { return nil }
            if accessibilityIdentifier(of: node) == identifier,
               let obj = node as? NSObject
            {
                let frame: CGRect
                if let uiView = node as? UIView {
                    let a11yFrame = uiView.accessibilityFrame
                    frame = a11yFrame.isEmpty ? uiView.convert(uiView.bounds, to: root) : a11yFrame
                } else {
                    frame = obj.accessibilityFrame
                }
                let traits = obj.accessibilityTraits
                let controlEnabled = (node as? UIControl)?.isEnabled ?? true
                return (frame: frame, traits: traits, isEnabled: controlEnabled && !traits.contains(.notEnabled))
            }
            if let obj = node as? NSObject {
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        if let hit = walk(child as AnyObject) { return hit }
                    }
                }
                let count = obj.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for i in 0 ..< count {
                        if let child = obj.accessibilityElement(at: i),
                           let hit = walk(child as AnyObject) { return hit }
                    }
                }
            }
            if let uiView = node as? UIView {
                for subview in uiView.subviews {
                    if let hit = walk(subview) { return hit }
                }
            }
            return nil
        }

        return walk(root)
    }

    private func matchListRowCell(
        _ cell: UICollectionViewCell,
        identifier: String,
        in root: UIView,
        collectionView: UICollectionView?
    ) -> (cell: UICollectionViewCell, cellFrameInWindow: CGRect, node: (frame: CGRect, traits: UIAccessibilityTraits, isEnabled: Bool))? {
        let expectedWindow = (root as? UIWindow) ?? root.window
        guard cell.window != nil,
              cell.window === expectedWindow,
              cell.isDescendant(of: root),
              !cell.isHidden,
              cell.alpha > 0
        else { return nil }
        if let cv = collectionView {
            guard cv.visibleCells.contains(where: { $0 === cell }) else { return nil }
        }
        let frameInRoot = cell.convert(cell.bounds, to: root)
        guard !frameInRoot.isEmpty, root.bounds.intersects(frameInRoot) else { return nil }
        if accessibilityIdentifier(of: cell) == identifier {
            let traits = cell.accessibilityTraits
            return (cell: cell, cellFrameInWindow: frameInRoot, node: (frame: frameInRoot, traits: traits, isEnabled: !traits.contains(.notEnabled)))
        }
        if let node = findAccessibilityNode(identifier: identifier, in: cell) {
            return (cell: cell, cellFrameInWindow: frameInRoot, node: node)
        }
        return nil
    }

    private func findListRowCell(
        containingAccessibilityIdentifier identifier: String,
        in root: UIView
    ) -> (cell: UICollectionViewCell, cellFrameInWindow: CGRect, node: (frame: CGRect, traits: UIAccessibilityTraits, isEnabled: Bool))? {
        let collectionView = firstCollectionView(in: root)

        func searchSubviews(of view: UIView) -> (cell: UICollectionViewCell, cellFrameInWindow: CGRect, node: (frame: CGRect, traits: UIAccessibilityTraits, isEnabled: Bool))? {
            if let cell = view as? UICollectionViewCell,
               let hit = matchListRowCell(cell, identifier: identifier, in: root, collectionView: nil)
            {
                return hit
            }
            for sub in view.subviews {
                if let hit = searchSubviews(of: sub) { return hit }
            }
            return nil
        }

        func searchVisibleCells() -> (cell: UICollectionViewCell, cellFrameInWindow: CGRect, node: (frame: CGRect, traits: UIAccessibilityTraits, isEnabled: Bool))? {
            if let cv = collectionView {
                for cell in cv.visibleCells {
                    if let hit = matchListRowCell(cell, identifier: identifier, in: root, collectionView: cv) {
                        return hit
                    }
                }
                return nil
            }
            return searchSubviews(of: root)
        }

        func finalizeHit(
            _ hit: (cell: UICollectionViewCell, cellFrameInWindow: CGRect, node: (frame: CGRect, traits: UIAccessibilityTraits, isEnabled: Bool)),
            preferredIndexPath: IndexPath? = nil
        ) -> (cell: UICollectionViewCell, cellFrameInWindow: CGRect, node: (frame: CGRect, traits: UIAccessibilityTraits, isEnabled: Bool))? {
            if !root.bounds.contains(hit.cellFrameInWindow),
               let cv = collectionView,
               let targetPath = preferredIndexPath ?? cv.indexPath(for: hit.cell)
            {
                cv.scrollToItem(at: targetPath, at: .centeredVertically, animated: false)
            }
            root.setNeedsLayout()
            root.layoutIfNeeded()
            collectionView?.setNeedsLayout()
            collectionView?.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            guard let refreshed = searchVisibleCells(),
                  root.bounds.contains(refreshed.cellFrameInWindow)
            else { return nil }
            return refreshed
        }

        if let hit = searchVisibleCells(), let finalized = finalizeHit(hit) {
            return finalized
        }

        guard let cv = collectionView else { return nil }
        for section in 0 ..< cv.numberOfSections {
            let itemCount = cv.numberOfItems(inSection: section)
            for item in 0 ..< itemCount {
                let indexPath = IndexPath(item: item, section: section)
                cv.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
                root.setNeedsLayout()
                root.layoutIfNeeded()
                cv.setNeedsLayout()
                cv.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                if let hit = searchVisibleCells(),
                   let finalized = finalizeHit(hit, preferredIndexPath: cv.indexPath(for: hit.cell) ?? indexPath)
                {
                    return finalized
                }
            }
        }
        return nil
    }

    private func listRowDiagnostics(in root: UIView) -> String {
        var visibleIds: [String] = []
        var visited = Set<ObjectIdentifier>()

        func collectIds(_ node: AnyObject) {
            let oid = ObjectIdentifier(node)
            guard visited.insert(oid).inserted else { return }
            if let id = accessibilityIdentifier(of: node), !id.isEmpty {
                visibleIds.append(id)
            }
            if let obj = node as? NSObject {
                if let elements = obj.accessibilityElements {
                    for child in elements { collectIds(child as AnyObject) }
                }
                let count = obj.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for i in 0 ..< count {
                        if let child = obj.accessibilityElement(at: i) { collectIds(child as AnyObject) }
                    }
                }
            }
            if let uiView = node as? UIView {
                for sub in uiView.subviews { collectIds(sub) }
            }
        }

        collectIds(root)
        if let cv = firstCollectionView(in: root) {
            let sectionCounts = (0 ..< cv.numberOfSections).map { cv.numberOfItems(inSection: $0) }
            return "windowBounds=\(root.bounds), sections=\(cv.numberOfSections), itemsPerSection=\(sectionCounts), visibleIds=\(visibleIds)"
        }
        return "windowBounds=\(root.bounds), collectionView=nil, visibleIds=\(visibleIds)"
    }

    private func renderCroppedPNG(of view: UIView, cropRect: CGRect) -> Data? {
        let clamped = cropRect.intersection(view.bounds)
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: clamped.size, format: format)
        let image = renderer.image { ctx in
            ctx.cgContext.translateBy(x: -clamped.origin.x, y: -clamped.origin.y)
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        return image.pngData()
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
            if let forEach = value as? ForEach<[BuyoutValueAnchorModel], String, BuyoutValueAnchorRow> {
                for item in forEach.data {
                    walk(forEach.content(item), depth: depth + 1)
                }
                return
            }
            if let forEach = value as? ForEach<[BuyoutStatMetricModel], String, BuyoutStatMetricColumn> {
                for item in forEach.data {
                    walk(forEach.content(item), depth: depth + 1)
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

    func testFormatDisplayPriceInsertsSpaceBetweenLetterPrefixAndDollarOnly() {
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("US$1.23"), "US $1.23")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("HK$12.34"), "HK $12.34")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("CA$12.34"), "CA $12.34")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("A$1"), "A $1")
    }

    func testFormatDisplayPricePreservesNativeSymbolsEdgeCasesAndSpaces() {
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice(""), "")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("$"), "$")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("US"), "US")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("US$"), "US$")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("$1.23"), "$1.23")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("£12.34"), "£12.34")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("€12.34"), "€12.34")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("¥12"), "¥12")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("￥12"), "￥12")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("US $1.23"), "US $1.23")
        XCTAssertEqual(BuyoutProjection.formatDisplayPrice("US\u{00A0}$1.23"), "US\u{00A0}$1.23")
    }

    func testFamilyOnlyProductOnUnpaidStateDoesNotTriggerUpgradeCTA() {
        let familyOnly = BuyoutProduct(
            id: EntitlementConstants.familyProductId,
            displayName: "Family Lifetime",
            description: "One-time family unlock",
            displayPrice: "2.00",
            price: Decimal(string: "2.00")!,
            isFamilyShareable: true
        )
        for unpaidState in [EntitlementState.notStarted, .trial(daysRemaining: 12), .expiredReadOnly(canExtendGrace: true)] {
            let model = BuyoutProjection.summary(
                state: unpaidState,
                ledger: TrialLedgerRecord(),
                products: [familyOnly],
                trigger: .manual
            )
            XCTAssertNil(model.personalButton)
            XCTAssertEqual(model.familyButton?.isUpgrade, false, "\(unpaidState) 仅加载出家庭商品时绝不能误判为升级 CTA")
        }
        for upgradeState in [EntitlementState.unlocked(.earlyAdopter), .unlocked(.personal)] {
            let model = BuyoutProjection.summary(
                state: upgradeState,
                ledger: TrialLedgerRecord(),
                products: [familyOnly],
                trigger: .manual
            )
            XCTAssertNil(model.personalButton)
            XCTAssertEqual(model.familyButton?.isUpgrade, true, "\(upgradeState) 应显式标记为升级 CTA")
        }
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
