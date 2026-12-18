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
