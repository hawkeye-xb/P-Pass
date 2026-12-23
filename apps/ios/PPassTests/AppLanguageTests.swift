@testable import PPass
import PPassCore
import SwiftUI
import UIKit
import XCTest

@MainActor
final class AppLanguageTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ppass.tests.language.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        L.reset()
        super.tearDown()
    }

    func testLanguageStorePersistenceAndSystemFallback() {
        let store = AppLanguageStore(userDefaults: defaults)
        XCTAssertEqual(store.load(), .system)
        XCTAssertNil(defaults.persistentDomain(forName: suiteName)?[AppLanguageStore.storageKey])
        XCTAssertNil(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"])

        store.save(.zh)
        XCTAssertEqual(store.load(), .zh)
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?[AppLanguageStore.storageKey] as? String, "zh")
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String], ["zh-Hans"])

        store.save(.en)
        XCTAssertEqual(store.load(), .en)
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?[AppLanguageStore.storageKey] as? String, "en")
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String], ["en"])

        store.save(.de)
        XCTAssertEqual(store.load(), .de)
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?[AppLanguageStore.storageKey] as? String, "de")
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String], ["de"])

        store.save(.ja)
        XCTAssertEqual(store.load(), .ja)
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?[AppLanguageStore.storageKey] as? String, "ja")
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String], ["ja"])

        store.save(.system)
        XCTAssertEqual(store.load(), .system)
        XCTAssertNil(defaults.persistentDomain(forName: suiteName)?[AppLanguageStore.storageKey])
        XCTAssertNil(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"])

        defaults.set("fr-FR", forKey: AppLanguageStore.storageKey)
        XCTAssertEqual(store.load(), .system)
    }

    func testActiveBundleAndDiagTextFollowSelectedLanguage() {
        L.apply(.en, defaults: defaults)
        XCTAssertEqual(L.s("setting_language"), "Language")
        XCTAssertEqual(L.s("language_system"), "Follow system")
        XCTAssertEqual(L.s("language_zh"), "中文")
        XCTAssertEqual(L.s("language_en"), "English")
        XCTAssertEqual(L.p("state_pending", 2), "2 photos still to back up")
        XCTAssertEqual(
            DiagText.resolve("err.pair_expired"),
            DiagText.resolve("err.pair_expired", language: "en")
        )

        L.apply(.zh, defaults: defaults)
        XCTAssertEqual(L.s("setting_language"), "语言")
        XCTAssertEqual(L.s("language_system"), "跟随系统")
        XCTAssertEqual(L.s("language_zh"), "中文")
        XCTAssertEqual(L.s("language_en"), "English")
        XCTAssertEqual(L.p("state_pending", 2), "还有 2 张待备份")
        XCTAssertEqual(
            DiagText.resolve("err.pair_expired"),
            DiagText.resolve("err.pair_expired", language: "zh")
        )

        L.apply(.system, defaults: defaults, systemPreferredLanguages: ["en-US"])
        XCTAssertEqual(L.s("setting_language"), "Language")

        L.apply(.system, defaults: defaults, systemPreferredLanguages: ["zh-Hans-CN"])
        XCTAssertEqual(L.s("setting_language"), "语言")

        L.apply(.de, defaults: defaults)
        XCTAssertEqual(L.s("setting_language"), "Sprache")
        XCTAssertEqual(L.s("language_de"), "Deutsch")
        XCTAssertEqual(L.s("language_ja"), "日本語")
        XCTAssertEqual(L.p("state_pending", 1), "Noch 1 Foto zu sichern")
        XCTAssertEqual(L.p("state_pending", 2), "Noch 2 Fotos zu sichern")
        XCTAssertEqual(L.currentLanguageCode, "en")
        XCTAssertEqual(
            DiagText.resolve("err.pair_expired"),
            DiagText.resolve("err.pair_expired", language: "en")
        )

        L.apply(.ja, defaults: defaults)
        XCTAssertEqual(L.s("setting_language"), "言語")
        XCTAssertEqual(L.s("language_de"), "Deutsch")
        XCTAssertEqual(L.s("language_ja"), "日本語")
        XCTAssertEqual(L.p("state_pending", 2), "未バックアップの写真が 2 枚あります")
        XCTAssertEqual(L.currentLanguageCode, "en")
        XCTAssertEqual(
            DiagText.resolve("err.pair_expired"),
            DiagText.resolve("err.pair_expired", language: "en")
        )

        L.apply(.system, defaults: defaults, systemPreferredLanguages: ["de-DE"])
        XCTAssertEqual(L.s("setting_language"), "Sprache")

        L.apply(.system, defaults: defaults, systemPreferredLanguages: ["ja-JP"])
        XCTAssertEqual(L.s("setting_language"), "言語")
    }

    func testAppModelSetLanguageUpdatesStatePersistenceAndStringsImmediately() {
        let store = AppLanguageStore(userDefaults: defaults)
        let app = AppModel(backend: FakeBackend.make(.normal), languageStore: store)
        XCTAssertEqual(app.language, .system)

        app.setLanguage(.en)
        XCTAssertEqual(app.language, .en)
        XCTAssertEqual(store.load(), .en)
        XCTAssertEqual(L.s("setting_language"), "Language")
        XCTAssertEqual(app.effectiveLocale.identifier, "en")

        app.setLanguage(.zh)
        XCTAssertEqual(app.language, .zh)
        XCTAssertEqual(store.load(), .zh)
        XCTAssertEqual(L.s("setting_language"), "语言")
        XCTAssertEqual(app.effectiveLocale.identifier, "zh-Hans")

        app.setLanguage(.de)
        XCTAssertEqual(app.language, .de)
        XCTAssertEqual(store.load(), .de)
        XCTAssertEqual(L.s("setting_language"), "Sprache")
        XCTAssertEqual(app.effectiveLocale.identifier, "de")

        app.setLanguage(.ja)
        XCTAssertEqual(app.language, .ja)
        XCTAssertEqual(store.load(), .ja)
        XCTAssertEqual(L.s("setting_language"), "言語")
        XCTAssertEqual(app.effectiveLocale.identifier, "ja")
    }

    func testMoreRowsPlaceLanguageBetweenCacheAndVersion() {
        XCTAssertEqual(SettingsLayout.moreRows, [.buyout, .storage, .cache, .language, .version, .about, .rateApp])
    }

    func testMoreScreenRendersLanguageRowBetweenCacheAndVersionAndUpdatesOnLanguageSwitch() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "宿主 App 必须提供可用的 UIWindowScene"
        )
        let store = AppLanguageStore(userDefaults: defaults)
        let app = AppModel(backend: FakeBackend.make(.normal), languageStore: store)
        app.setLanguage(.zh)
        app.tab = .settings
        app.settingsPath = [.more]

        let view = RootView().environmentObject(app)
        let host = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func pumpLayout() {
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            layoutAllCollectionViews(in: host.view)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }

        pumpLayout()

        let cv = try XCTUnwrap(findCollectionView(in: host.view), "更多页应渲染原生 List (UICollectionView)")
        XCTAssertEqual(cv.numberOfItems(inSection: 0), SettingsLayout.moreRows.count)

        let labelsZh = allRenderedTexts(in: host.view)
        XCTAssertTrue(labelsZh.contains("更多"), "更多页标题应为「更多」，实际：\(labelsZh)")
        XCTAssertTrue(labelsZh.contains("图库"), "底部 Tab 应为中文「图库」，实际：\(labelsZh)")
        XCTAssertTrue(labelsZh.contains("备份"), "底部 Tab 应为中文「备份」，实际：\(labelsZh)")
        XCTAssertEqual(SettingsScreen.languageRowTexts(for: app.language).title, "语言")
        XCTAssertEqual(SettingsScreen.languageRowTexts(for: app.language).value, "中文")

        app.setLanguage(.en)
        pumpLayout()

        let labelsEn = allRenderedTexts(in: host.view)
        XCTAssertTrue(labelsEn.contains("More"), "切到英文后标题应立即刷新为 More，实际：\(labelsEn)")
        XCTAssertTrue(labelsEn.contains("Gallery"), "切到英文后底部 Tab 应立即刷新为 Gallery，实际：\(labelsEn)")
        XCTAssertTrue(labelsEn.contains("Backup"), "切到英文后底部 Tab 应立即刷新为 Backup，实际：\(labelsEn)")
        XCTAssertEqual(SettingsScreen.languageRowTexts(for: app.language).title, "Language")
        XCTAssertEqual(SettingsScreen.languageRowTexts(for: app.language).value, "English")

        app.setLanguage(.system)
        pumpLayout()
        XCTAssertEqual(SettingsScreen.languageRowTexts(for: app.language).value, L.s("language_system"))
    }

    func testCrossLanguageSwitchHasNoChineseLeaksUnderChineseSystemAndFollowsAppLanguage() throws {
        let hanPattern = "[\\u4e00-\\u9fff]"
        func assertNoHan(_ text: String, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertNil(
                text.range(of: hanPattern, options: .regularExpression),
                "\(label) 不得包含汉字，实际：\(text)",
                file: file,
                line: line
            )
        }

        let zhBundle = try XCTUnwrap(
            Bundle.main.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:))
        )
        XCTAssertEqual(L.s("bucket_save", bundle: zhBundle), "保存")
        L.apply(.system, baseBundle: .main, defaults: defaults, systemPreferredLanguages: ["zh-Hans-CN"])
        XCTAssertEqual(L.s("bucket_save"), "保存")

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = Date(timeIntervalSince1970: 1_793_259_000) // 2026-10-29 15:30 +08:00
        let midnight: Int64 = 1_793_203_200_000

        // 1. 模拟中文系统偏好 + 宿主主 Bundle，应用内切换为英文（严禁出现任何汉字）
        L.apply(.en, baseBundle: .main, defaults: defaults, systemPreferredLanguages: ["zh-Hans-CN"])
        let actionWithSummary = BucketScreen.actionButtonTitle(firstTime: false, albumCount: 2, folderCount: 1)
        XCTAssertEqual(actionWithSummary, "Save (2 albums · 1 folder)")
        assertNoHan(actionWithSummary, "BucketScreen.actionButtonTitle(withSummary)")

        let actionEmpty = BucketScreen.actionButtonTitle(firstTime: false, albumCount: 0, folderCount: 0)
        XCTAssertEqual(actionEmpty, "Save (none selected)")
        assertNoHan(actionEmpty, "BucketScreen.actionButtonTitle(empty)")

        let sinceEn = BucketScreen.sinceOptionLabel(.since(ms: midnight), now: now, calendar: cal)
        XCTAssertEqual(sinceEn, "From Oct 29 onward")
        assertNoHan(sinceEn, "BucketScreen.sinceOptionLabel")

        let scopeEn = SettingsScreen.scopeValueText(
            unreadable: false,
            albumCount: 2,
            folderCount: 1,
            since: .since(ms: midnight),
            now: now,
            calendar: cal
        )
        XCTAssertEqual(scopeEn, "2 albums · 1 folder · Oct 29+")
        assertNoHan(scopeEn, "SettingsScreen.scopeValueText")

        let zeroBytesDefault = L.byteCount(0)
        XCTAssertEqual(zeroBytesDefault, "Zero kB")
        assertNoHan(zeroBytesDefault, "L.byteCount(0)")

        let zeroBytesPosix = L.byteCount(0, locale: Locale(identifier: "en_US_POSIX"))
        XCTAssertEqual(zeroBytesPosix, "Zero kB")
        assertNoHan(zeroBytesPosix, "L.byteCount(0, en_US_POSIX)")

        let bytes512 = L.byteCount(512)
        XCTAssertEqual(bytes512, "512 bytes")
        assertNoHan(bytes512, "L.byteCount(512)")

        let buyoutEn = BuyoutProjection.summary(
            state: .trial(daysRemaining: 10),
            ledger: TrialLedgerRecord(),
            products: [],
            trigger: .manual
        )
        let freedMetric = try XCTUnwrap(buyoutEn.statMetrics.first { $0.id == "freedSpace" })
        XCTAssertEqual(freedMetric.value, "Zero kB")
        assertNoHan(freedMetric.value, "BuyoutProjection.freedSpace(0)")

        let cleanupZero = SafeCleanupFormat.bytesText(0)
        XCTAssertEqual(cleanupZero, "Zero kB")
        assertNoHan(cleanupZero, "SafeCleanupFormat.bytesText(0)")

        let playZero = VideoCover.playLabel(bytes: 0)
        XCTAssertEqual(playZero, "Play (Zero kB)")
        assertNoHan(playZero, "VideoCover.playLabel(0)")

        XCTAssertFalse(AboutLinks.isChinese())
        let aboutItemsEn = AboutLinks.items()
        XCTAssertEqual(aboutItemsEn.first?.url.absoluteString, "https://p-pass.hawkeye-xb.com/")
        for item in aboutItemsEn {
            assertNoHan(L.s(item.labelKey), "AboutLinks.label(\(item.id))")
            if let value = item.value {
                assertNoHan(value, "AboutLinks.value(\(item.id))")
            }
        }

        let storageDetailEn = storageDetailBody(
            ConnectionState(status: .connected),
            lastSuccessAt: nil,
            pairedAtMs: midnight,
            confirmedCount: 1234
        )
        assertNoHan(storageDetailEn, "storageDetailBody")

        // 2. 反向交叉矩阵：英文系统偏好 + 应用内切中文（即使 CI 模拟器默认英文也可独立捕获回归）
        L.apply(.zh, baseBundle: .main, defaults: defaults, systemPreferredLanguages: ["en-US"])
        XCTAssertEqual(
            BucketScreen.actionButtonTitle(firstTime: false, albumCount: 2, folderCount: 1),
            "保存（已选 2 相册 · 1 文件夹）"
        )
        XCTAssertEqual(
            BucketScreen.sinceOptionLabel(.since(ms: midnight), now: now, calendar: cal),
            "10月29日以后"
        )
        XCTAssertEqual(
            SettingsScreen.scopeValueText(
                unreadable: false,
                albumCount: 2,
                folderCount: 1,
                since: .since(ms: midnight),
                now: now,
                calendar: cal
            ),
            "2 相册 · 1 文件夹 · 10月29日起"
        )
        XCTAssertTrue(AboutLinks.isChinese())
        XCTAssertEqual(AboutLinks.items().first?.url.absoluteString, "https://p-pass.hawkeye-xb.com/zh/")
        XCTAssertEqual(L.byteCount(512), "512字节")
    }

    /// INV-3：在中文系统偏好下切 `.de` 零汉字泄漏；切 `.ja` 按日语 locale 渲染且零简体中文独有字样泄漏。
    func testGermanAndJapaneseUnderChineseSystemHaveNoChineseLeaks() throws {
        let hanPattern = "[\\u4e00-\\u9fff]"
        let simplifiedLeakPattern = "[节后册夹播零选已张电脑仅暂无个项确认开启关闭请试还没为这们账户连设择传删图]|重试"
        // 反证：正则必须拦截真实简体中文系统输出
        for zhSample in ["512字节", "10月29日以后", "保存（已选 2 相册 · 1 文件夹）", "播放（零 KB）"] {
            XCTAssertNotNil(
                zhSample.range(of: simplifiedLeakPattern, options: .regularExpression),
                "反证失败：simplifiedLeakPattern 未拦截简体中文样本：\(zhSample)"
            )
        }
        func assertNoHan(_ text: String, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertNil(
                text.range(of: hanPattern, options: .regularExpression),
                "\(label) 在德语下不得包含汉字，实际：\(text)",
                file: file,
                line: line
            )
        }
        func assertNoSimplifiedLeak(_ text: String, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertNil(
                text.range(of: simplifiedLeakPattern, options: .regularExpression),
                "\(label) 在日语下不得残留简体中文独有字样，实际：\(text)",
                file: file,
                line: line
            )
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = Date(timeIntervalSince1970: 1_793_259_000)
        let midnight: Int64 = 1_793_203_200_000
        let sampleLedger = TrialLedgerRecord(cumulativeBackedUpCount: 1_284, cumulativeFreedBytes: 4_831_838_208)

        // 德语（中文系统偏好）
        L.apply(.de, baseBundle: .main, defaults: defaults, systemPreferredLanguages: ["zh-Hans-CN"])
        XCTAssertEqual(L.currentLocale.identifier, "de")
        XCTAssertFalse(AboutLinks.isChinese())
        let deSamples: [(String, String)] = [
            ("BucketScreen.actionButtonTitle", BucketScreen.actionButtonTitle(firstTime: false, albumCount: 2, folderCount: 1)),
            ("BucketScreen.sinceOptionLabel", BucketScreen.sinceOptionLabel(.since(ms: midnight), now: now, calendar: cal)),
            ("SettingsScreen.scopeValueText", SettingsScreen.scopeValueText(unreadable: false, albumCount: 2, folderCount: 1, since: .since(ms: midnight), now: now, calendar: cal)),
            ("L.byteCount(0)", L.byteCount(0)),
            ("L.byteCount(512)", L.byteCount(512)),
            ("SafeCleanupFormat.bytesText(0)", SafeCleanupFormat.bytesText(0)),
            ("VideoCover.playLabel(0)", VideoCover.playLabel(bytes: 0)),
            ("storageDetailBody", storageDetailBody(ConnectionState(status: .connected), lastSuccessAt: nil, pairedAtMs: midnight, confirmedCount: 1_234)),
            ("continued.inProgress", LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .inProgress)).subtitle),
        ]
        for (label, value) in deSamples {
            assertNoHan(value, label)
        }
        let deBuyoutTrial = BuyoutProjection.summary(state: .trial(daysRemaining: 10), ledger: sampleLedger, products: [], trigger: .expiredGate)
        assertNoHan(deBuyoutTrial.navigationTitle, "deBuyoutTrial.navigationTitle")
        for metric in deBuyoutTrial.statMetrics {
            assertNoHan(metric.value, "deBuyoutTrial.metric.\(metric.id).value")
            assertNoHan(metric.label, "deBuyoutTrial.metric.\(metric.id).label")
        }
        let deBuyoutUnlocked = BuyoutProjection.summary(state: .unlocked(.family), ledger: sampleLedger, products: [], trigger: .expiredGate, includeValueAnchorsWhenUnlocked: true)
        assertNoHan(deBuyoutUnlocked.unlockedBadgeText ?? "", "deBuyoutUnlocked.badge")
        assertNoHan(deBuyoutUnlocked.unlockedDetailText ?? "", "deBuyoutUnlocked.detail")
        for anchor in deBuyoutUnlocked.valueAnchors {
            assertNoHan(anchor.title, "deBuyoutUnlocked.anchor.\(anchor.id).title")
            assertNoHan(anchor.body, "deBuyoutUnlocked.anchor.\(anchor.id).body")
        }
        for item in AboutLinks.items() {
            assertNoHan(L.s(item.labelKey), "de.AboutLinks.\(item.id)")
        }

        // 日语（中文系统偏好）
        L.apply(.ja, baseBundle: .main, defaults: defaults, systemPreferredLanguages: ["zh-Hans-CN"])
        XCTAssertEqual(L.currentLocale.identifier, "ja")
        XCTAssertFalse(AboutLinks.isChinese())
        XCTAssertEqual(AboutLinks.items().first?.url.absoluteString, "https://p-pass.hawkeye-xb.com/")
        let jaActionWithSummary = BucketScreen.actionButtonTitle(firstTime: false, albumCount: 2, folderCount: 1)
        let jaSince = BucketScreen.sinceOptionLabel(.since(ms: midnight), now: now, calendar: cal)
        let jaScope = SettingsScreen.scopeValueText(unreadable: false, albumCount: 2, folderCount: 1, since: .since(ms: midnight), now: now, calendar: cal)
        let jaZeroBytes = L.byteCount(0)
        let jaBytes512 = L.byteCount(512)
        let jaCleanupZero = SafeCleanupFormat.bytesText(0)
        let jaPlayZero = VideoCover.playLabel(bytes: 0)
        let jaStorageDetail = storageDetailBody(ConnectionState(status: .connected), lastSuccessAt: nil, pairedAtMs: midnight, confirmedCount: 1_234)
        let jaContinued = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .inProgress)).subtitle

        // 正面日语 locale 渲染断言
        XCTAssertTrue(jaBytes512.contains("バイト") && !jaBytes512.contains("字节"), "ja L.byteCount(512) 应使用日语単位，实际：\(jaBytes512)")
        XCTAssertFalse(jaZeroBytes.contains("零") || jaZeroBytes.contains("字节"), "ja L.byteCount(0) 不得泄漏中文，实际：\(jaZeroBytes)")
        XCTAssertEqual(jaSince, "10月29日以降")
        XCTAssertEqual(jaActionWithSummary, "保存（2 個のアルバム · 1 個のフォルダ）")
        XCTAssertEqual(jaScope, "2 個のアルバム · 1 個のフォルダ · 10月29日以降")
        XCTAssertTrue(jaPlayZero.contains("再生"), "ja VideoCover.playLabel(0) 应含再生，实际：\(jaPlayZero)")

        let jaSamples: [(String, String)] = [
            ("BucketScreen.actionButtonTitle", jaActionWithSummary),
            ("BucketScreen.sinceOptionLabel", jaSince),
            ("SettingsScreen.scopeValueText", jaScope),
            ("L.byteCount(0)", jaZeroBytes),
            ("L.byteCount(512)", jaBytes512),
            ("SafeCleanupFormat.bytesText(0)", jaCleanupZero),
            ("VideoCover.playLabel(0)", jaPlayZero),
            ("storageDetailBody", jaStorageDetail),
            ("continued.inProgress", jaContinued),
        ]
        for (label, value) in jaSamples {
            assertNoSimplifiedLeak(value, label)
        }
        let jaBuyoutTrial = BuyoutProjection.summary(state: .trial(daysRemaining: 10), ledger: sampleLedger, products: [], trigger: .expiredGate)
        XCTAssertEqual(jaBuyoutTrial.navigationTitle, "30日間のローカルバックアップ記録")
        XCTAssertTrue(jaBuyoutTrial.statMetrics.contains { $0.label == "パソコンに保存済み" }, "实际：\(jaBuyoutTrial.statMetrics)")
        XCTAssertTrue(jaBuyoutTrial.statMetrics.contains { $0.label == "確保した容量" }, "实际：\(jaBuyoutTrial.statMetrics)")
        assertNoSimplifiedLeak(jaBuyoutTrial.navigationTitle, "jaBuyoutTrial.navigationTitle")
        for metric in jaBuyoutTrial.statMetrics {
            assertNoSimplifiedLeak(metric.value, "jaBuyoutTrial.metric.\(metric.id).value")
            assertNoSimplifiedLeak(metric.label, "jaBuyoutTrial.metric.\(metric.id).label")
        }
        let jaBuyoutUnlocked = BuyoutProjection.summary(state: .unlocked(.family), ledger: sampleLedger, products: [], trigger: .expiredGate, includeValueAnchorsWhenUnlocked: true)
        XCTAssertEqual(jaBuyoutUnlocked.unlockedBadgeText, "有効 · ファミリー共有")
        XCTAssertEqual(
            jaBuyoutUnlocked.valueAnchors.map(\.title),
            ["一度の購入でクラウドの月額費用なし", "オリジナルをパソコンへ直接保存", "データはロックされません"]
        )
        assertNoSimplifiedLeak(jaBuyoutUnlocked.unlockedBadgeText ?? "", "jaBuyoutUnlocked.badge")
        assertNoSimplifiedLeak(jaBuyoutUnlocked.unlockedDetailText ?? "", "jaBuyoutUnlocked.detail")
        for anchor in jaBuyoutUnlocked.valueAnchors {
            assertNoSimplifiedLeak(anchor.title, "jaBuyoutUnlocked.anchor.\(anchor.id).title")
            assertNoSimplifiedLeak(anchor.body, "jaBuyoutUnlocked.anchor.\(anchor.id).body")
        }
        for item in AboutLinks.items() {
            assertNoSimplifiedLeak(L.s(item.labelKey), "ja.AboutLinks.\(item.id)")
        }
    }

    /// INV-5：DEBUG 演示路由 `cleanup` / `buyout` 仅在 DEBUG 演示模式下生效，且 `buyout` 摘要态不含币种金额。
    func testDebugCleanupAndBuyoutRoutesAreGatedAndCurrencyFree() async throws {
        // 1. 非 DEBUG 忽略 PPASS_ROUTE=cleanup / buyout
        for route in ["cleanup", "buyout"] {
            defaults.set(route, forKey: "PPASS_ROUTE")
            XCTAssertNil(DebugLaunchInput.value("PPASS_ROUTE", fromDefaults: true, enabled: false, environment: [:], defaults: defaults))
            XCTAssertNil(DebugLaunchInput.value("PPASS_ROUTE", fromDefaults: true, enabled: false, environment: ["PPASS_ROUTE": route], defaults: defaults))
        }

        // 2. 演示态触发路由
        let store = AppLanguageStore(userDefaults: defaults)
        let cleanupBackend = FakeBackend.make(.normal, route: .cleanup)
        XCTAssertEqual(cleanupBackend.safeCleanup.peerRole, .member)
        XCTAssertEqual(cleanupBackend.safeCleanup.desktopCapability, .supported)
        let pool = await cleanupBackend.safeCleanup.loadPool()
        XCTAssertEqual(pool.rawCandidates.count, 24)

        let cleanupApp = AppModel(backend: cleanupBackend, languageStore: store)
        RootView.applyLaunchRoute(.cleanup, to: cleanupApp)
        XCTAssertEqual(cleanupApp.tab, .settings)
        SettingsScreen.applyLaunchRoute(.cleanup, to: cleanupApp)
        XCTAssertEqual(cleanupApp.settingsPath, [.cleanup])

        let buyoutBackend = FakeBackend.make(.normal, route: .buyout)
        let buyoutApp = AppModel(backend: buyoutBackend, languageStore: store)
        RootView.applyLaunchRoute(.buyout, to: buyoutApp)
        XCTAssertEqual(buyoutApp.tab, .settings)
        XCTAssertEqual(buyoutApp.buyoutPresentation?.trigger, .expiredGate)

        // 3. 非演示态（正式路径）不得触发演示路由
        let media = FakeMediaLibrary(scenario: .normal)
        let nonDemoBackend = Backend(
            isDemo: false,
            timeline: FakeTimeline(scenario: .normal),
            live: FakeTimelineLive(),
            media: media,
            pairing: FakePairing(scenario: .normal),
            engine: FakeEngine(scenario: .normal, media: media)
        )
        let nonDemoApp = AppModel(backend: nonDemoBackend, languageStore: store)
        RootView.applyLaunchRoute(.cleanup, to: nonDemoApp)
        XCTAssertEqual(nonDemoApp.tab, .photos)
        SettingsScreen.applyLaunchRoute(.cleanup, to: nonDemoApp)
        XCTAssertTrue(nonDemoApp.settingsPath.isEmpty)
        RootView.applyLaunchRoute(.buyout, to: nonDemoApp)
        XCTAssertEqual(nonDemoApp.tab, .photos)
        XCTAssertNil(nonDemoApp.buyoutPresentation)

        // 默认 includeValueAnchorsWhenUnlocked == false 时，已解锁态必须隐藏价值锚点
        let defaultUnlocked = BuyoutProjection.summary(
            state: buyoutApp.entitlementState,
            ledger: buyoutApp.entitlementLedger,
            products: buyoutApp.buyoutProducts,
            trigger: .expiredGate,
            fallbackStats: buyoutApp.buyoutFallbackBackupStats
        )
        XCTAssertTrue(defaultUnlocked.valueAnchors.isEmpty)

        // 4. buyout 演示态在四语下均呈现已解锁统计摘要与三条核心承诺，且不含具体币种金额
        let currencyRegex = try NSRegularExpression(pattern: #"[$€£¥]|\bCHF\b"#)
        for lang in [AppLanguage.en, .zh, .de, .ja] {
            L.apply(lang, defaults: defaults)
            let model = BuyoutProjection.summary(
                state: buyoutApp.entitlementState,
                ledger: buyoutApp.entitlementLedger,
                products: buyoutApp.buyoutProducts,
                trigger: .expiredGate,
                fallbackStats: buyoutApp.buyoutFallbackBackupStats,
                includeValueAnchorsWhenUnlocked: true
            )
            XCTAssertTrue(model.isUnlocked, "\(lang) buyout 演示态应为已解锁")
            XCTAssertTrue(model.showsStatsCard, "\(lang) buyout 演示态应展示统计卡")
            XCTAssertFalse(model.showsPurchaseSection, "\(lang) buyout 演示态不得展示购买按钮")
            XCTAssertEqual(model.valueAnchors.count, 3, "\(lang) buyout 演示态应展示 3 条核心承诺")

            var texts: [String] = [model.navigationTitle]
            if let badge = model.unlockedBadgeText { texts.append(badge) }
            if let detail = model.unlockedDetailText { texts.append(detail) }
            for metric in model.statMetrics { texts.append(contentsOf: [metric.value, metric.label]) }
            for anchor in model.valueAnchors { texts.append(contentsOf: [anchor.title, anchor.body]) }
            for text in texts {
                let range = NSRange(text.startIndex..., in: text)
                XCTAssertNil(currencyRegex.firstMatch(in: text, range: range), "\(lang) buyout 演示态不得含货币符号：\(text)")
            }
        }
    }

    private func findCollectionView(in root: UIView) -> UICollectionView? {
        if let cv = root as? UICollectionView, cv.numberOfSections > 0 { return cv }
        for sub in root.subviews {
            if let found = findCollectionView(in: sub) { return found }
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

    private func allRenderedTexts(in root: UIView) -> [String] {
        var result: [String] = []
        var visited = Set<ObjectIdentifier>()

        func walk(_ node: AnyObject) {
            let oid = ObjectIdentifier(node)
            guard visited.insert(oid).inserted else { return }
            if let label = node as? UILabel, let text = label.text, !text.isEmpty {
                result.append(text)
            }
            if let obj = node as? NSObject {
                if let a11y = obj.accessibilityLabel, !a11y.isEmpty {
                    result.append(a11y)
                }
                if let val = obj.accessibilityValue, !val.isEmpty {
                    result.append(val)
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
            if let view = node as? UIView {
                for sub in view.subviews {
                    walk(sub)
                }
            }
        }

        walk(root)
        return result
    }
}
