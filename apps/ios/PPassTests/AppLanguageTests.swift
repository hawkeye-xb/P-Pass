@testable import PPass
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
