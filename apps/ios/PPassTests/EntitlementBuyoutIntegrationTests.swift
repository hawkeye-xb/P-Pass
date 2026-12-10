import Combine
import Foundation
import Security
import StoreKit
import StoreKitTest
import XCTest
@testable import PPass
@testable import PPassCore

@MainActor
final class EntitlementBuyoutIntegrationTests: XCTestCase {
    private let dayMs = EntitlementConstants.dayMs
    private let baseNowMs: Int64 = 1_796_083_200_000 // 2026-12-01T00:00:00Z
    /// 宿主 App 测试默认 CFBundleVersion（0.13.2 -> 13_002_999），在模拟付费版本购买/退款场景时将阈值钉在 13_002_000 以防宿主收据触发早鸟豁免。
    private let paidEraThresholdBuild: Int64 = 13_002_000

    private var activeSession: SKTestSession?
    private var keychainServicesToClean: [String] = []
    private var tempDirsToClean: [URL] = []
    private var cancellables: Set<AnyCancellable> = []

    override func tearDown() async throws {
        cancellables.removeAll()
        if let skSession = activeSession {
            skSession.clearTransactions()
            skSession.resetToDefaultState()
            activeSession = nil
        }
        for service in keychainServicesToClean {
            try? TrialKeychainStore(service: service).delete()
        }
        keychainServicesToClean.removeAll()
        for dir in tempDirsToClean {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirsToClean.removeAll()
        try await super.tearDown()
    }

    // MARK: - Layer 1: Keychain、.storekit 夹具边界与确定性 StoreKit 集成测试（全环境 0 跳过）

    func testTrialKeychainStoreRoundTripAttributesAndCorruptionRejection() throws {
        let store = makeIsolatedKeychainStore()
        XCTAssertNil(try store.load())

        let initial = TrialLedgerRecord(
            firstBackupAtMs: baseNowMs,
            activeBackupDays: ["2026-12-01", "2026-12-02"],
            graceStartAtMs: nil,
            cumulativeBackedUpCount: 18,
            cumulativeFreedBytes: 4_096,
            lastObservedNowMs: baseNowMs + dayMs,
            grandfatheredEarlyAdopter: false
        )
        try store.save(initial)
        XCTAssertEqual(try store.load(), initial)

        // 验证 Keychain 属性与 KeychainIdentityStore 严格对齐：首次解锁后可读、仅本设备、不同步。
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrAccount as String: store.account,
            kSecReturnAttributes as String: true,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        var attrsRef: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &attrsRef), errSecSuccess)
        let attrs = try XCTUnwrap(attrsRef as? [String: Any])
        XCTAssertEqual(
            attrs[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
        XCTAssertEqual((attrs[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue ?? false, false)

        // 原地更新后读回校验一致
        var updated = initial
        updated.activeBackupDays.insert("2026-12-03")
        updated.cumulativeBackedUpCount = 25
        try store.save(updated)
        XCTAssertEqual(try store.load(), updated)

        // 注入损坏 JSON 数据，load() 必须真实抛错，不得静默吞错当成 nil。
        try store.delete()
        let corruptItem: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrAccount as String: store.account,
            kSecValueData as String: Data("not-valid-json".utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        XCTAssertEqual(SecItemAdd(corruptItem as CFDictionary, nil), errSecSuccess)
        XCTAssertThrowsError(try store.load()) { error in
            guard case .corruptData = error as? TrialLedgerError else {
                XCTFail("期望 TrialLedgerError.corruptData，实际为：\(error)")
                return
            }
        }
    }

    func testStoreKitConfigFixtureSchemaAndNotBundledInProductionApp() throws {
        // .storekit 只能存在测试 bundle，绝不能打进生产 PPass.app。
        XCTAssertNil(Bundle.main.url(forResource: "PPassBuyout", withExtension: "storekit"))

        let configURL = try bundledStoreKitURL()
        let parsed = try Self.loadStoreKitProducts(from: configURL)
        XCTAssertEqual(
            parsed.map(\.id),
            [EntitlementConstants.personalProductId, EntitlementConstants.familyProductId]
        )

        let rawJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        )
        let products = try XCTUnwrap(rawJSON["products"] as? [[String: Any]])
        XCTAssertEqual(products.count, 2)

        for product in products {
            XCTAssertEqual(product["type"] as? String, "NonConsumable")
            let localizations = try XCTUnwrap(product["localizations"] as? [[String: Any]])
            let locales = Set(localizations.compactMap { $0["locale"] as? String })
            XCTAssertTrue(locales.contains("en_US"))
            XCTAssertTrue(locales.contains("zh_CN"))
        }

        let personal = try XCTUnwrap(parsed.first { $0.id == EntitlementConstants.personalProductId })
        let family = try XCTUnwrap(parsed.first { $0.id == EntitlementConstants.familyProductId })
        XCTAssertFalse(personal.isFamilyShareable)
        XCTAssertTrue(family.isFamilyShareable)
        XCTAssertEqual(personal.displayPrice, "1.00")
        XCTAssertEqual(family.displayPrice, "2.00")
        XCTAssertFalse(personal.isFree)
        XCTAssertFalse(family.isFree)
    }

    func testDeterministicStoreKitFlowPurchaseFamilyPriorityRefundRollbackAndZeroPrice() async throws {
        let parsedProducts = try Self.loadStoreKitProducts(from: try bundledStoreKitURL())
        let simStoreKit = SimulatedStoreKit2Client(products: parsedProducts)
        let keychain = makeIsolatedKeychainStore()
        var now = baseNowMs

        let store = EntitlementStore(
            ledger: keychain,
            storeKit: simStoreKit,
            earlyAdopterDetector: StaticEarlyAdopterDetector(hasHistory: false),
            nowMs: { now },
            timeZone: { TimeZone(secondsFromGMT: 0)! },
            firstPaidBuildNumber: paidEraThresholdBuild
        )
        await store.start()
        defer { store.stop() }

        // 1. 商品价格完全随配置动态变化（含 "0.00" 免费展示能力）
        XCTAssertEqual(store.products.map(\.displayPrice), ["1.00", "2.00"])
        simStoreKit.setDisplayPrice("0.00", for: EntitlementConstants.personalProductId)
        let reloaded = try await store.loadProducts()
        let freePersonal = try XCTUnwrap(reloaded.first { $0.id == EntitlementConstants.personalProductId })
        XCTAssertTrue(freePersonal.isFree)
        XCTAssertEqual(freePersonal.price, 0)
        XCTAssertEqual(freePersonal.displayPrice, "0.00")

        // 2. 到期进入只读态
        try store.recordBackupSuccess(count: 1, nowMs: now, dayKey: "2026-12-01")
        try store.recordBackupSuccess(count: 1, nowMs: now + dayMs, dayKey: "2026-12-02")
        try store.recordBackupSuccess(count: 1, nowMs: now + 2 * dayMs, dayKey: "2026-12-03")
        now += 30 * dayMs
        await store.refresh()
        XCTAssertEqual(store.state, .expiredReadOnly(canExtendGrace: true))
        XCTAssertFalse(store.canWriteAndCleanup)

        // 3. 购买个人版：立即解锁 .unlocked(.personal)
        let purchaseOutcome = try await store.purchase(productId: EntitlementConstants.personalProductId)
        guard case let .purchased(personalTx) = purchaseOutcome else {
            XCTFail("期望个人版购买成功，实际为：\(purchaseOutcome)")
            return
        }
        XCTAssertEqual(store.state, .unlocked(.personal))
        XCTAssertTrue(store.canWriteAndCleanup)

        // 4. 家庭共享授权经 Transaction.updates 到达：展示优先级高于个人版
        let familyExp = expectation(description: "等待家庭共享授权经 Transaction.updates 解锁")
        let familySub = store.$state
            .sink { newState in
                if newState == .unlocked(.family) {
                    familyExp.fulfill()
                }
            }
        let familyTx = simStoreKit.deliverExternalTransaction(
            productId: EntitlementConstants.familyProductId,
            isFamilyShared: true
        )
        await fulfillment(of: [familyExp], timeout: 5.0)
        familySub.cancel()
        XCTAssertEqual(store.state, .unlocked(.family))

        // 5. 个人版退款但仍有家庭共享：维持 .unlocked(.family)
        simStoreKit.revokeTransaction(id: personalTx.transactionId)
        await store.refresh()
        XCTAssertEqual(store.state, .unlocked(.family))

        // 6. 家庭共享撤销/退款（revocationDate != nil）经 Transaction.updates 实时回退到只读态（INV-IAP-7）
        let rollbackExp = expectation(description: "等待家庭共享撤销后回退到只读态")
        let rollbackSub = store.$state
            .sink { newState in
                if newState == .expiredReadOnly(canExtendGrace: true) {
                    rollbackExp.fulfill()
                }
            }
        simStoreKit.revokeTransaction(id: familyTx.transactionId)
        await fulfillment(of: [rollbackExp], timeout: 5.0)
        rollbackSub.cancel()
        XCTAssertEqual(store.state, .expiredReadOnly(canExtendGrace: true))
        XCTAssertFalse(store.canWriteAndCleanup)

        // 7. 用户主动恢复购买：同时同步买断交易与 AppTransaction.refresh() 老用户收据
        simStoreKit.setRestoreSnapshot(
            activeProductIds: [],
            originalAppVersion: 13_002_999
        )
        let earlyKeychain = makeIsolatedKeychainStore()
        let earlyStore = EntitlementStore(
            ledger: earlyKeychain,
            storeKit: simStoreKit,
            earlyAdopterDetector: StaticEarlyAdopterDetector(hasHistory: false),
            nowMs: { now }
        )
        await earlyStore.refresh()
        XCTAssertEqual(earlyStore.state, .notStarted)
        try await earlyStore.restorePurchases()
        XCTAssertEqual(earlyStore.state, .unlocked(.earlyAdopter))
        XCTAssertEqual(try earlyKeychain.load()?.grandfatheredEarlyAdopter, true)
    }

    func testUpgradeWithHistoricalPairingOrOrderStoreGrandfathersOnceAndSurvivesDisconnect() async throws {
        // Case A: 历史 pairing.json 存在
        let pairingRoot = try makeTempDir()
        try Data("{}".utf8).write(to: pairingRoot.appendingPathComponent("pairing.json"))
        let pairingKeychain = makeIsolatedKeychainStore()

        let pairingStore = EntitlementStore(
            storageRoot: pairingRoot,
            ledger: pairingKeychain,
            storeKit: StubStoreKit2Client(),
            nowMs: { self.baseNowMs }
        )
        await pairingStore.refresh()
        XCTAssertEqual(pairingStore.state, .unlocked(.earlyAdopter))
        XCTAssertEqual(try pairingKeychain.load()?.grandfatheredEarlyAdopter, true)

        try applyDisconnectManifest(root: pairingRoot, runtime: RecordingDisconnectRuntime())
        XCTAssertFalse(FileManager.default.fileExists(atPath: pairingRoot.appendingPathComponent("pairing.json").path))
        let relaunchedPairing = EntitlementStore(
            storageRoot: pairingRoot,
            ledger: pairingKeychain,
            storeKit: StubStoreKit2Client(),
            nowMs: { self.baseNowMs + 60 * self.dayMs }
        )
        await relaunchedPairing.refresh()
        XCTAssertEqual(relaunchedPairing.state, .unlocked(.earlyAdopter))

        // Case B: 无 pairing.json（曾经断开）但 OrderStore 有历史备份订单
        let orderRoot = try makeTempDir()
        let orders = try SQLiteOrderStore(directory: orderRoot)
        try orders.insert(
            NewOrder(
                mediaId: "legacy-asset-1",
                sourceVersion: "v1",
                bucketId: "camera",
                contentHash: "hash-legacy",
                state: .confirmed,
                pairingId: "legacy-pair"
            )
        )
        orders.close()
        let orderKeychain = makeIsolatedKeychainStore()

        let orderBackedStore = EntitlementStore(
            storageRoot: orderRoot,
            ledger: orderKeychain,
            storeKit: StubStoreKit2Client(),
            nowMs: { self.baseNowMs }
        )
        await orderBackedStore.refresh()
        XCTAssertEqual(orderBackedStore.state, .unlocked(.earlyAdopter))
        XCTAssertEqual(try orderKeychain.load()?.grandfatheredEarlyAdopter, true)
    }

    func testFreshPaidUserIsNotRetroactivelyGrandfatheredAfterLaterPairing() async throws {
        let root = try makeTempDir()
        let keychain = makeIsolatedKeychainStore()

        let firstLaunch = EntitlementStore(
            storageRoot: root,
            ledger: keychain,
            storeKit: StubStoreKit2Client(),
            nowMs: { self.baseNowMs },
            timeZone: { TimeZone(secondsFromGMT: 0)! }
        )
        await firstLaunch.refresh()
        XCTAssertEqual(firstLaunch.state, .notStarted)
        XCTAssertEqual(try keychain.load()?.grandfatheredEarlyAdopter, false)

        // 后续发生配对并完成 1 次备份，重启后不能被误判成存量老用户。
        try Data("{}".utf8).write(to: root.appendingPathComponent("pairing.json"))
        try firstLaunch.recordBackupSuccess(count: 2, nowMs: baseNowMs, dayKey: "2026-12-01")
        XCTAssertEqual(firstLaunch.state, .trial(daysRemaining: 30))

        let relaunched = EntitlementStore(
            storageRoot: root,
            ledger: keychain,
            storeKit: StubStoreKit2Client(),
            nowMs: { self.baseNowMs },
            timeZone: { TimeZone(secondsFromGMT: 0)! }
        )
        await relaunched.refresh()
        XCTAssertEqual(relaunched.state, .trial(daysRemaining: 30))
        XCTAssertEqual(try keychain.load()?.grandfatheredEarlyAdopter, false)
    }

    func testKeychainSaveFailureThrowsAndLeavesEffectiveStateUnchanged() async throws {
        let failingLedger = FailingWriteTrialLedger(
            existing: TrialLedgerRecord(
                firstBackupAtMs: baseNowMs,
                activeBackupDays: ["2026-12-01", "2026-12-02", "2026-12-03"],
                lastObservedNowMs: baseNowMs + 30 * dayMs
            ),
            saveError: .keychainFailed(op: "write", status: errSecIO)
        )
        let store = EntitlementStore(
            ledger: failingLedger,
            storeKit: StubStoreKit2Client(),
            earlyAdopterDetector: StaticEarlyAdopterDetector(hasHistory: false),
            nowMs: { self.baseNowMs + 30 * self.dayMs }
        )
        await store.refresh()
        XCTAssertEqual(store.state, .expiredReadOnly(canExtendGrace: true))
        XCTAssertFalse(store.canWriteAndCleanup)

        XCTAssertThrowsError(try store.recordBackupSuccess(count: 5, nowMs: baseNowMs + 30 * dayMs, dayKey: "2026-12-31")) {
            XCTAssertEqual($0 as? TrialLedgerError, .keychainFailed(op: "write", status: errSecIO))
        }
        XCTAssertEqual(store.ledgerSnapshot.cumulativeBackedUpCount, 0)

        XCTAssertThrowsError(try store.recordFreedBytes(1_024, nowMs: baseNowMs + 30 * dayMs)) {
            XCTAssertEqual($0 as? TrialLedgerError, .keychainFailed(op: "write", status: errSecIO))
        }
        XCTAssertEqual(store.ledgerSnapshot.cumulativeFreedBytes, 0)

        XCTAssertThrowsError(try store.activateOneTimeGrace(nowMs: baseNowMs + 30 * dayMs)) {
            XCTAssertEqual($0 as? TrialLedgerError, .keychainFailed(op: "write", status: errSecIO))
        }
        XCTAssertNil(store.ledgerSnapshot.graceStartAtMs)
        XCTAssertEqual(store.state, .expiredReadOnly(canExtendGrace: true))
        XCTAssertFalse(store.canWriteAndCleanup)
    }

    func testOneTimeGraceEndToEndAndIdempotentLifecycle() async throws {
        let keychain = makeIsolatedKeychainStore()
        var now = baseNowMs
        let store = EntitlementStore(
            ledger: keychain,
            storeKit: StubStoreKit2Client(),
            earlyAdopterDetector: StaticEarlyAdopterDetector(hasHistory: false),
            nowMs: { now },
            timeZone: { TimeZone(secondsFromGMT: 0)! }
        )
        await store.start()
        await store.start()
        defer { store.stop() }

        try store.recordBackupSuccess(count: 1, nowMs: now, dayKey: "2026-12-01")
        try store.recordBackupSuccess(count: 1, nowMs: now + dayMs, dayKey: "2026-12-02")
        try store.recordBackupSuccess(count: 1, nowMs: now + 2 * dayMs, dayKey: "2026-12-03")
        now += 30 * dayMs
        await store.refresh()
        XCTAssertEqual(store.state, .expiredReadOnly(canExtendGrace: true))

        try store.activateOneTimeGrace(nowMs: now)
        XCTAssertEqual(store.state, .grace(daysRemaining: 7))
        XCTAssertTrue(store.canWriteAndCleanup)

        XCTAssertThrowsError(try store.activateOneTimeGrace(nowMs: now + dayMs)) {
            XCTAssertEqual($0 as? TrialLedgerError, .graceAlreadyUsed)
        }

        now += 7 * dayMs
        await store.refresh()
        XCTAssertEqual(store.state, .expiredReadOnly(canExtendGrace: false))
        XCTAssertFalse(store.canWriteAndCleanup)
    }

    // MARK: - Layer 2: 真实 SKTestSession 集成测试（CI xcode-27 / iOS >= 26.5 / Xcode IDE 严格硬跑；仅本机无头 iOS 26.4 FB22237318 四条件齐备时显式 XCTSkip）

    func testLiveSKTestSessionLoadProductsAndZeroFreeDisplay() async throws {
        let configURL = try bundledStoreKitURL()
        _ = try await makeLiveSKTestSessionAndVerifyProductsOrSkip(configURL: configURL)

        let client = LiveStoreKit2Client()
        let products = try await client.loadProducts()
        XCTAssertEqual(
            products.map(\.id),
            [EntitlementConstants.personalProductId, EntitlementConstants.familyProductId]
        )
        let personal = try XCTUnwrap(products.first { $0.id == EntitlementConstants.personalProductId })
        let family = try XCTUnwrap(products.first { $0.id == EntitlementConstants.familyProductId })
        XCTAssertFalse(personal.isFamilyShareable)
        XCTAssertTrue(family.isFamilyShareable)
        XCTAssertFalse(personal.isFree)
        XCTAssertGreaterThan(family.price, personal.price)

        // 构造临时 .storekit 将个人版动态置为 "0.00" 免费展示
        var rawConfig = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        )
        var rawProducts = try XCTUnwrap(rawConfig["products"] as? [[String: Any]])
        for i in rawProducts.indices where rawProducts[i]["productID"] as? String == EntitlementConstants.personalProductId {
            rawProducts[i]["displayPrice"] = "0.00"
        }
        rawConfig["products"] = rawProducts
        let freeData = try JSONSerialization.data(withJSONObject: rawConfig, options: [.prettyPrinted])
        let freeURL = try makeTempDir().appendingPathComponent("FreeOffer.storekit")
        try freeData.write(to: freeURL)

        activeSession?.clearTransactions()
        activeSession?.resetToDefaultState()
        activeSession = nil

        let freeSession = try await makeLiveSKTestSessionAndVerifyProductsOrSkip(configURL: freeURL)
        let freeProducts = try await client.loadProducts()
        let freePersonal = try XCTUnwrap(freeProducts.first { $0.id == EntitlementConstants.personalProductId })
        let paidFamily = try XCTUnwrap(freeProducts.first { $0.id == EntitlementConstants.familyProductId })
        XCTAssertTrue(freePersonal.isFree)
        XCTAssertEqual(freePersonal.price, 0)
        XCTAssertNotEqual(freePersonal.displayPrice, personal.displayPrice)
        XCTAssertFalse(paidFamily.isFree)
        freeSession.clearTransactions()
    }

    func testLiveSKTestSessionPurchaseFamilySharingAndRefundRollback() async throws {
        let skSession = try await makeLiveSKTestSessionAndVerifyProductsOrSkip(configURL: try bundledStoreKitURL())
        let keychain = makeIsolatedKeychainStore()
        var now = baseNowMs
        let store = EntitlementStore(
            ledger: keychain,
            storeKit: LiveStoreKit2Client(),
            earlyAdopterDetector: StaticEarlyAdopterDetector(hasHistory: false),
            nowMs: { now },
            timeZone: { TimeZone(secondsFromGMT: 0)! },
            firstPaidBuildNumber: paidEraThresholdBuild
        )
        await store.start()
        defer { store.stop() }

        try store.recordBackupSuccess(count: 1, nowMs: now, dayKey: "2026-12-01")
        try store.recordBackupSuccess(count: 1, nowMs: now + dayMs, dayKey: "2026-12-02")
        try store.recordBackupSuccess(count: 1, nowMs: now + 2 * dayMs, dayKey: "2026-12-03")
        now += 30 * dayMs
        await store.refresh()
        XCTAssertEqual(store.state, .expiredReadOnly(canExtendGrace: true))

        let outcome = try await store.purchase(productId: EntitlementConstants.personalProductId)
        guard case let .purchased(personalTx) = outcome else {
            XCTFail("期望个人版购买成功，实际为：\(outcome)")
            return
        }
        XCTAssertEqual(store.state, .unlocked(.personal))

        let familyExp = expectation(description: "等待真实 SKTestSession Transaction.updates 解锁家庭版")
        let familySub = store.$state
            .sink { newState in
                if newState == .unlocked(.family) {
                    familyExp.fulfill()
                }
            }
        try await triggerExternalPurchase(skSession: skSession, productId: EntitlementConstants.familyProductId)
        await fulfillment(of: [familyExp], timeout: 5.0)
        familySub.cancel()
        XCTAssertEqual(store.state, .unlocked(.family))

        try skSession.refundTransaction(identifier: UInt(personalTx.transactionId))
        let familyTx = try XCTUnwrap(
            skSession.allTransactions().first { $0.productIdentifier == EntitlementConstants.familyProductId }
        )

        let rollbackExp = expectation(description: "等待真实 SKTestSession 退款撤销回退到只读态")
        let rollbackSub = store.$state
            .sink { newState in
                if newState == .expiredReadOnly(canExtendGrace: true) {
                    rollbackExp.fulfill()
                }
            }
        try skSession.refundTransaction(identifier: UInt(familyTx.identifier))
        await fulfillment(of: [rollbackExp], timeout: 5.0)
        rollbackSub.cancel()
        XCTAssertEqual(store.state, .expiredReadOnly(canExtendGrace: true))
        XCTAssertFalse(store.canWriteAndCleanup)
    }

    func testLiveSKTestSessionRestorePurchases() async throws {
        let skSession = try await makeLiveSKTestSessionAndVerifyProductsOrSkip(configURL: try bundledStoreKitURL())
        try await triggerExternalPurchase(skSession: skSession, productId: EntitlementConstants.personalProductId)

        let keychain = makeIsolatedKeychainStore()
        let store = EntitlementStore(
            ledger: keychain,
            storeKit: LiveStoreKit2Client(),
            earlyAdopterDetector: StaticEarlyAdopterDetector(hasHistory: false),
            nowMs: { self.baseNowMs },
            firstPaidBuildNumber: paidEraThresholdBuild
        )
        try await store.restorePurchases()
        XCTAssertEqual(store.state, .unlocked(.personal))
        XCTAssertTrue(store.canWriteAndCleanup)
    }

    // MARK: - Helpers & Strict 4-Condition SKTestSession Gate

    private static var isRunningOnCI: Bool {
        let env = ProcessInfo.processInfo.environment
        return !(env["CI"] ?? "").isEmpty || !(env["GITHUB_ACTIONS"] ?? "").isEmpty
    }

    private static var isLocalIOS264OrEarlierSimulator: Bool {
        #if targetEnvironment(simulator)
        guard !isRunningOnCI else { return false }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.majorVersion == 26 && v.minorVersion <= 4
        #else
        return false
        #endif
    }

    private func makeLiveSKTestSessionAndVerifyProductsOrSkip(configURL: URL) async throws -> SKTestSession {
        #if !targetEnvironment(simulator)
        throw XCTSkip("SKTestSession 仅支持模拟器；真机 StoreKit 2 购买与恢复由 TestFlight/Sandbox 验收。")
        #else
        let skSession: SKTestSession
        do {
            let created = try SKTestSession(contentsOf: configURL)
            created.disableDialogs = true
            created.resetToDefaultState()
            created.clearTransactions()
            activeSession = created
            skSession = created
        } catch {
            if Self.isLocalIOS264OrEarlierSimulator {
                throw XCTSkip("FB22237318: 本机无头 iOS <=26.4 模拟器 SKTestSession 初始化失败（\(error)）；CI xcode-27 / iOS >=26.5 严禁跳过。")
            }
            throw error
        }

        let expectedProducts = try Self.loadStoreKitProducts(from: configURL)
        let loadedProducts: [BuyoutProduct]
        do {
            loadedProducts = try await LiveStoreKit2Client().loadProducts()
        } catch {
            if Self.isLocalIOS264OrEarlierSimulator {
                throw XCTSkip("FB22237318: 本机无头 iOS <=26.4 模拟器拉取商品失败（\(error)）；CI xcode-27 / iOS >=26.5 严禁跳过。")
            }
            throw error
        }
        let isLocalSessionBound = loadedProducts.count == expectedProducts.count
            && Dictionary(uniqueKeysWithValues: loadedProducts.map { ($0.id, $0.price) })
                == Dictionary(uniqueKeysWithValues: expectedProducts.map { ($0.id, $0.price) })

        if !isLocalSessionBound {
            if Self.isLocalIOS264OrEarlierSimulator {
                throw XCTSkip(
                    "FB22237318: 本机无头 xcodebuild 在 iOS 26.4 模拟器下 storekitd 拒绝 OctaneSaveConfigurationRequest (SKInternalErrorDomain Code=3)，导致未加载本地 .storekit 配置（返回 \(loadedProducts.count) 个商品）；CI xcode-27 与 iOS >=26.5 将硬失败。"
                )
            }
            struct SKTestSessionNotBoundError: Error {}
            XCTFail(
                "SKTestSession 未加载本地 .storekit 配置（期望 \(expectedProducts.count) 个本地配置价格，实际返回 \(loadedProducts.count) 个；非本机 iOS 26.4 环境严禁跳过）"
            )
            throw SKTestSessionNotBoundError()
        }
        return skSession
        #endif
    }

    private func bundledStoreKitURL() throws -> URL {
        try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "PPassBuyout", withExtension: "storekit"),
            "PPassTests bundle 缺少 PPassBuyout.storekit 测试配置文件"
        )
    }

    private static func loadStoreKitProducts(from configURL: URL) throws -> [BuyoutProduct] {
        let data = try Data(contentsOf: configURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawProducts = root["products"] as? [[String: Any]]
        else {
            throw NSError(domain: "PPassTests.StoreKitFixture", code: 1)
        }
        return try rawProducts.map { entry in
            guard let id = entry["productID"] as? String,
                  let displayPrice = entry["displayPrice"] as? String,
                  let familyShareable = entry["familyShareable"] as? Bool,
                  let price = Decimal(string: displayPrice, locale: Locale(identifier: "en_US_POSIX"))
            else {
                throw NSError(domain: "PPassTests.StoreKitFixture", code: 2)
            }
            let localizations = entry["localizations"] as? [[String: Any]] ?? []
            let en = localizations.first { ($0["locale"] as? String) == "en_US" } ?? localizations.first
            return BuyoutProduct(
                id: id,
                displayName: (en?["displayName"] as? String) ?? id,
                description: (en?["description"] as? String) ?? "",
                displayPrice: displayPrice,
                price: price,
                isFamilyShareable: familyShareable
            )
        }
    }

    private func makeIsolatedKeychainStore() -> TrialKeychainStore {
        let service = "com.hawkeyexb.ppass.entitlement.tests.\(UUID().uuidString)"
        keychainServicesToClean.append(service)
        return TrialKeychainStore(service: service)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppass-entitlement-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirsToClean.append(dir)
        return dir
    }

    private func triggerExternalPurchase(skSession: SKTestSession, productId: String) async throws {
        if #available(iOS 17.0, *) {
            _ = try await skSession.buyProduct(identifier: productId)
        } else {
            try skSession.buyProduct(productIdentifier: productId)
        }
    }
}

private final class SimulatedStoreKit2Client: StoreKit2Client, @unchecked Sendable {
    private let lock = NSLock()
    private var products: [BuyoutProduct]
    private var transactions: [VerifiedBuyoutTransaction] = []
    private var nextTxId: UInt64 = 100
    private var continuations: [UUID: AsyncStream<VerifiedBuyoutTransaction>.Continuation] = [:]
    private var restoreSnapshotOverride: VerifiedPurchaseSnapshot?

    init(products: [BuyoutProduct]) {
        self.products = products
    }

    func setDisplayPrice(_ displayPrice: String, for productId: String) {
        lock.withLock {
            products = products.map { p in
                guard p.id == productId else { return p }
                return BuyoutProduct(
                    id: p.id,
                    displayName: p.displayName,
                    description: p.description,
                    displayPrice: displayPrice,
                    price: Decimal(string: displayPrice, locale: Locale(identifier: "en_US_POSIX")) ?? .zero,
                    isFamilyShareable: p.isFamilyShareable
                )
            }
        }
    }

    func setRestoreSnapshot(activeProductIds: Set<String>, originalAppVersion: Int64?) {
        lock.withLock {
            restoreSnapshotOverride = VerifiedPurchaseSnapshot(
                activeProductIds: activeProductIds,
                originalAppVersion: originalAppVersion
            )
        }
    }

    @discardableResult
    func deliverExternalTransaction(productId: String, isFamilyShared: Bool) -> VerifiedBuyoutTransaction {
        let (tx, listeners) = lock.withLock { () -> (VerifiedBuyoutTransaction, [AsyncStream<VerifiedBuyoutTransaction>.Continuation]) in
            nextTxId += 1
            let tx = VerifiedBuyoutTransaction(
                transactionId: nextTxId,
                productId: productId,
                isFamilyShared: isFamilyShared,
                revocationDate: nil
            )
            transactions.append(tx)
            return (tx, Array(continuations.values))
        }
        for c in listeners {
            c.yield(tx)
        }
        return tx
    }

    func revokeTransaction(id: UInt64) {
        let (revokedTx, listeners) = lock.withLock { () -> (VerifiedBuyoutTransaction?, [AsyncStream<VerifiedBuyoutTransaction>.Continuation]) in
            guard let index = transactions.firstIndex(where: { $0.transactionId == id }) else {
                return (nil, [])
            }
            let current = transactions[index]
            let updated = VerifiedBuyoutTransaction(
                transactionId: current.transactionId,
                productId: current.productId,
                isFamilyShared: current.isFamilyShared,
                revocationDate: Date()
            )
            transactions[index] = updated
            return (updated, Array(continuations.values))
        }
        if let revokedTx {
            for c in listeners {
                c.yield(revokedTx)
            }
        }
    }

    func loadProducts() async throws -> [BuyoutProduct] {
        lock.withLock { products }
    }

    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome {
        let exists = lock.withLock { products.contains { $0.id == productId } }
        guard exists else {
            throw StoreKit2ClientError.productNotFound(productId)
        }
        let tx = deliverExternalTransaction(productId: productId, isFamilyShared: false)
        return .purchased(tx)
    }

    func currentVerifiedEntitlements() async -> Set<String> {
        let snapshot = lock.withLock { transactions }
        return LiveStoreKit2Client.activeEntitlementProductIds(from: snapshot)
    }

    func transactionUpdates() -> AsyncStream<VerifiedBuyoutTransaction> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.withLock {
                continuations[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    self?.continuations.removeValue(forKey: id)
                }
            }
        }
    }

    func cachedOriginalAppVersion() async -> Int64? { nil }

    func restorePurchases() async throws -> VerifiedPurchaseSnapshot {
        if let override = lock.withLock({ restoreSnapshotOverride }) {
            return override
        }
        return VerifiedPurchaseSnapshot(
            activeProductIds: await currentVerifiedEntitlements(),
            originalAppVersion: nil
        )
    }
}

private struct StubStoreKit2Client: StoreKit2Client {
    var cachedOriginalVersion: Int64? = nil
    var refreshedSnapshot = VerifiedPurchaseSnapshot()

    func loadProducts() async throws -> [BuyoutProduct] { [] }
    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome { .userCancelled }
    func currentVerifiedEntitlements() async -> Set<String> { refreshedSnapshot.activeProductIds }
    func transactionUpdates() -> AsyncStream<VerifiedBuyoutTransaction> {
        AsyncStream { $0.finish() }
    }
    func cachedOriginalAppVersion() async -> Int64? { cachedOriginalVersion }
    func restorePurchases() async throws -> VerifiedPurchaseSnapshot { refreshedSnapshot }
}

private final class FailingWriteTrialLedger: TrialKeychainLedger, @unchecked Sendable {
    var existing: TrialLedgerRecord?
    let saveError: TrialLedgerError

    init(existing: TrialLedgerRecord?, saveError: TrialLedgerError) {
        self.existing = existing
        self.saveError = saveError
    }

    func load() throws -> TrialLedgerRecord? { existing }
    func save(_ record: TrialLedgerRecord) throws { throw saveError }
    func delete() throws { existing = nil }
}

private final class RecordingDisconnectRuntime: DisconnectRuntime {
    func stopFlowRuntime() {}
    func cancelScheduledWakes() {}
    func stopMediaChangeObserver() {}
    func clearThumbnailMemoryCache() {}
}
