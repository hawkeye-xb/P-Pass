import SwiftUI
import UIKit
import XCTest
@testable import PPass

/// 界面资源的契约：字体按 PostScript 名都能取到；源码里用到的每个文案 key 四语都在；复数与英文回退可用。
final class UIResourceTests: XCTestCase {
    private static let supportedLocalizations = ["en", "zh-Hans", "de", "ja"]

    /// 6 个字体都注册上了（prepare-fonts.py 改名后不再撞名；撞名时只会剩一个）。
    func testBrandFacesResolveByPostScriptName() {
        for face in PPFont.faces {
            XCTAssertNotNil(UIFont(name: face, size: 17), "字体 \(face) 没注册上（UIAppFonts / 文件名 / PostScript 名）")
        }
    }

    /// 扫 App 源码里所有 `L.s("…")` / `L.f("…"` / `L.p("…"` 的字面 key，四语必须都有（缺了界面会回退或显示 key）。
    func testEveryKeyUsedInSourcesExistsInBothLanguages() throws {
        let src = RepoPaths.root.appendingPathComponent("apps/ios/PPass")
        let files = FileManager.default.enumerator(at: src, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        let pattern = try NSRegularExpression(pattern: #"L\.[sfp]\("([a-z0-9_]+)""#)
        var keys = Set<String>()
        for f in files {
            let text = try String(contentsOf: f, encoding: .utf8)
            for m in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                keys.insert(String(text[Range(m.range(at: 1), in: text)!]))
            }
        }
        XCTAssertGreaterThan(keys.count, 50)
        for lang in Self.supportedLocalizations {
            let bundle = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj").flatMap(Bundle.init(path:)))
            for key in keys.sorted() {
                let ios = bundle.localizedString(forKey: key, value: "\u{1}", table: "IOS")
                let shared = bundle.localizedString(forKey: key, value: "\u{1}", table: nil)
                XCTAssertTrue(ios != "\u{1}" || shared != "\u{1}", "\(lang) 缺文案 \(key)")
            }
        }
    }

    /// INV-1：四语的 InfoPlist / IOS / Localizable / stringsdict 键集与占位符完全一致，de 含 one/other，ja 含 other。
    func testAllFourLanguagesHaveAlignedResourceKeysAndFormatSpecifiers() throws {
        let fmtRegex = try NSRegularExpression(pattern: #"%%|%(?:\d+\$)?(?:ld|d|@)"#)
        let currencyRegex = try NSRegularExpression(pattern: #"[$€£¥]|\bCHF\b"#)

        func formatTokens(_ value: String) -> [String] {
            let range = NSRange(value.startIndex..., in: value)
            return fmtRegex.matches(in: value, range: range).compactMap { match in
                Range(match.range, in: value).map { String(value[$0]) }
            }.sorted()
        }

        func loadStrings(lang: String, table: String) throws -> [String: String] {
            let bundle = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj").flatMap(Bundle.init(path:)))
            let url = try XCTUnwrap(bundle.url(forResource: table, withExtension: "strings"))
            return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
        }

        for (table, expectedCount) in [("InfoPlist", 4), ("Localizable", 293), ("IOS", 244)] {
            let en = try loadStrings(lang: "en", table: table)
            XCTAssertEqual(en.count, expectedCount, "en \(table).strings 词条数不符")
            for key in en.keys.sorted() where key.hasPrefix("ios_buyout_") {
                let enVal = en[key]!
                let range = NSRange(enVal.startIndex..., in: enVal)
                let stripped = fmtRegex.stringByReplacingMatches(in: enVal, range: range, withTemplate: "")
                let strippedRange = NSRange(stripped.startIndex..., in: stripped)
                XCTAssertNil(currencyRegex.firstMatch(in: stripped, range: strippedRange), "en [\(key)] 不得含币种符号：\(enVal)")
            }
            for lang in Self.supportedLocalizations.dropFirst() {
                let localized = try loadStrings(lang: lang, table: table)
                XCTAssertEqual(Set(localized.keys), Set(en.keys), "\(lang) \(table).strings 键集与 en 不一致")
                for key in en.keys.sorted() {
                    let enVal = en[key]!
                    let locVal = localized[key]!
                    XCTAssertEqual(formatTokens(locVal), formatTokens(enVal), "\(lang) \(table).strings [\(key)] 占位符不一致")
                    if key.hasPrefix("ios_buyout_") {
                        let range = NSRange(locVal.startIndex..., in: locVal)
                        let stripped = fmtRegex.stringByReplacingMatches(in: locVal, range: range, withTemplate: "")
                        let strippedRange = NSRange(stripped.startIndex..., in: stripped)
                        XCTAssertNil(currencyRegex.firstMatch(in: stripped, range: strippedRange), "\(lang) [\(key)] 不得含币种符号：\(locVal)")
                    }
                }
            }
        }

        func loadPlurals(lang: String) throws -> [String: [String: Any]] {
            let bundle = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj").flatMap(Bundle.init(path:)))
            let url = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "stringsdict"))
            return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: [String: Any]])
        }

        let enPlurals = try loadPlurals(lang: "en")
        XCTAssertEqual(enPlurals.count, 7)
        for lang in Self.supportedLocalizations.dropFirst() {
            let locPlurals = try loadPlurals(lang: lang)
            XCTAssertEqual(Set(locPlurals.keys), Set(enPlurals.keys), "\(lang) Localizable.stringsdict 键集与 en 不一致")
            for key in enPlurals.keys.sorted() {
                let enRule = try XCTUnwrap(enPlurals[key]?["n"] as? [String: String])
                let locRule = try XCTUnwrap(locPlurals[key]?["n"] as? [String: String])
                let enOther = try XCTUnwrap(enRule["other"])
                if lang == "de" {
                    XCTAssertNotNil(locRule["one"], "de [\(key)] 缺 one 复数")
                    XCTAssertNotNil(locRule["other"], "de [\(key)] 缺 other 复数")
                    XCTAssertEqual(formatTokens(locRule["one"] ?? ""), formatTokens(enOther), "de [\(key)/one] 占位符不一致")
                    XCTAssertEqual(formatTokens(locRule["other"] ?? ""), formatTokens(enOther), "de [\(key)/other] 占位符不一致")
                } else {
                    XCTAssertNotNil(locRule["other"], "\(lang) [\(key)] 缺 other 复数")
                    XCTAssertEqual(formatTokens(locRule["other"] ?? ""), formatTokens(enOther), "\(lang) [\(key)/other] 占位符不一致")
                }
            }
        }
    }

    /// 走 App 真用的那条路（L.p → Bundle + stringsdict），校验四语复数。
    func testPluralsFromStringsdict() throws {
        switch Bundle.main.preferredLocalizations.first {
        case "en":
            XCTAssertEqual(L.p("state_pending", 1), "1 photo still to back up")
            XCTAssertEqual(L.p("state_pending", 54), "54 photos still to back up")
        case "zh-Hans":
            XCTAssertEqual(L.p("state_pending", 1), "还有 1 张待备份")
            XCTAssertEqual(L.p("state_pending", 54), "还有 54 张待备份")
        case "de":
            XCTAssertEqual(L.p("state_pending", 1), "Noch 1 Foto zu sichern")
            XCTAssertEqual(L.p("state_pending", 54), "Noch 54 Fotos zu sichern")
        case "ja":
            XCTAssertEqual(L.p("state_pending", 1), "未バックアップの写真が 1 枚あります")
            XCTAssertEqual(L.p("state_pending", 54), "未バックアップの写真が 54 枚あります")
        case let other:
            XCTFail("App 仅支持 en / zh-Hans / de / ja 四种界面语言，实际选了 \(other ?? "nil")")
        }

        let suiteName = "UIResourceTests.plurals.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            L.reset()
            defaults.removePersistentDomain(forName: suiteName)
        }
        L.apply(.de, defaults: defaults)
        XCTAssertEqual(L.p("state_pending", 1), "Noch 1 Foto zu sichern")
        XCTAssertEqual(L.p("state_pending", 54), "Noch 54 Fotos zu sichern")
        L.apply(.ja, defaults: defaults)
        XCTAssertEqual(L.p("state_pending", 1), "未バックアップの写真が 1 枚あります")
        XCTAssertEqual(L.p("state_pending", 54), "未バックアップの写真が 54 枚あります")
    }

    /// INV-2 反证：非英文子包缺键时，`L.s` 必须自动回退至 `en.lproj` 返回英文文案而非裸 key。
    func testMissingKeyInSubBundleFallsBackToEnglish() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ppass-fallback-\(UUID().uuidString)", isDirectory: true)
        let deDir = root.appendingPathComponent("de.lproj", isDirectory: true)
        let enDir = root.appendingPathComponent("en.lproj", isDirectory: true)
        try fm.createDirectory(at: deDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: enDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try "\"ok_got_it\" = \"SubsetOK\";\n".write(to: deDir.appendingPathComponent("IOS.strings"), atomically: true, encoding: .utf8)
        let mainEn = try XCTUnwrap(Bundle.main.url(forResource: "en", withExtension: "lproj"))
        for file in ["IOS.strings", "Localizable.strings"] {
            try fm.copyItem(at: mainEn.appendingPathComponent(file), to: enDir.appendingPathComponent(file))
        }

        let subsetDe = try XCTUnwrap(Bundle(path: deDir.path))
        let enBundle = try XCTUnwrap(Bundle(path: enDir.path))
        XCTAssertEqual(L.s("ok_got_it", bundle: subsetDe, fallbackBundle: enBundle), "SubsetOK")
        XCTAssertEqual(L.s("tab_gallery", bundle: subsetDe, fallbackBundle: enBundle), "Gallery")
        XCTAssertEqual(L.s("setting_language", bundle: subsetDe, fallbackBundle: enBundle), "Language")

        let baseBundle = try XCTUnwrap(Bundle(path: root.path))
        let suiteName = "UIResourceTests.fallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            L.reset()
            defaults.removePersistentDomain(forName: suiteName)
        }
        L.apply(.de, baseBundle: baseBundle, defaults: defaults)
        XCTAssertEqual(L.s("ok_got_it"), "SubsetOK")
        XCTAssertEqual(L.s("tab_gallery"), "Gallery")
        XCTAssertEqual(L.s("setting_language"), "Language")
    }

    /// iOS 覆盖层真的盖住了 Android 说法（iOS 点通知只打开 App，指路要写 iOS 设置项的名字，不能说「点开后在系统设置中允许」；设置页后台开关也盖掉 Android 的「App 关着也传」）。
    func testIOSOverlayWinsOverAndroidWording() throws {
        let zh = try XCTUnwrap(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:)))
        let en = try XCTUnwrap(Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let de = try XCTUnwrap(Bundle.main.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let ja = try XCTUnwrap(Bundle.main.path(forResource: "ja", ofType: "lproj").flatMap(Bundle.init(path:)))
        XCTAssertEqual(zh.localizedString(forKey: "notif_media_none_body", value: nil, table: "IOS"),
                       "照片权限已关闭，自动备份已停止。可随时在「设置 › 隐私与安全性 › 照片 › P-Pass」改为「完全访问」。")
        XCTAssertEqual(zh.localizedString(forKey: "notif_media_none_body", value: nil, table: nil),
                       "照片权限已关闭，自动备份已停止。点开后在系统设置中允许访问。")

        XCTAssertEqual(zh.localizedString(forKey: "auto_backup_pause", value: nil, table: "IOS"),
                       "后台继续传输")
        XCTAssertEqual(zh.localizedString(forKey: "auto_backup_pause", value: nil, table: nil),
                       "App 关着也传")
        XCTAssertEqual(en.localizedString(forKey: "auto_backup_pause", value: nil, table: "IOS"),
                       "Send in the background")
        XCTAssertEqual(de.localizedString(forKey: "auto_backup_pause", value: nil, table: "IOS"),
                       "Im Hintergrund senden")
        XCTAssertEqual(ja.localizedString(forKey: "auto_backup_pause", value: nil, table: "IOS"),
                       "バックグラウンドで送信")

        let suiteName = "UIResourceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            L.reset()
            defaults.removePersistentDomain(forName: suiteName)
        }
        L.apply(.zh, defaults: defaults)
        XCTAssertEqual(L.s("auto_backup_pause"), "后台继续传输")
        L.apply(.en, defaults: defaults)
        XCTAssertEqual(L.s("auto_backup_pause"), "Send in the background")
        L.apply(.de, defaults: defaults)
        XCTAssertEqual(L.s("auto_backup_pause"), "Im Hintergrund senden")
        L.apply(.ja, defaults: defaults)
        XCTAssertEqual(L.s("auto_backup_pause"), "バックグラウンドで送信")
    }

    /// iOS 首页不再有 idle_auto_hint 状态行，覆盖层里也不留这两条（留着会让人以为还在用）。
    func testIdleAutoHintIsNotOverriddenOnIOS() throws {
        for lang in Self.supportedLocalizations {
            let b = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj").flatMap(Bundle.init(path:)))
            for key in ["idle_auto_hint", "idle_auto_hint_any_network"] {
                XCTAssertEqual(b.localizedString(forKey: key, value: "\u{1}", table: "IOS"), "\u{1}", "\(lang) / \(key)")
            }
        }
    }
}
