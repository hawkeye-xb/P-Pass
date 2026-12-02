import Foundation

/// 解析跨端诊断 key（`assets/i18n/{en,zh}.json` 的逐字节副本）。
/// 改动源文件须同步：crates/diag/src/keys.rs、apps/desktop/src/lib/i18n.js、Android 副本与本 iOS 副本（just ios-sync-i18n）。
enum DiagText {
    /// 未知 key 返回 nil，由调用方退回通用文案，避免服务端新 key 引起异常。
    static func resolve(dictJSON: Data, key: String, vars: [String: String] = [:]) -> String? {
        guard let dict = try? JSONSerialization.jsonObject(with: dictJSON) as? [String: Any],
              let raw = dict[key] as? String, !raw.isEmpty else { return nil }
        var s = raw
        for (k, v) in vars { s = s.replacingOccurrences(of: "{\(k)}", with: v) }
        return s
    }

    static func bundledDictionary(language: String, bundle: Bundle = .main) -> Data? {
        let name = language.hasPrefix("zh") ? "zh" : "en"
        guard let url = bundle.url(forResource: name, withExtension: "json", subdirectory: "i18n") else { return nil }
        return try? Data(contentsOf: url)
    }

    static func resolve(_ key: String, vars: [String: String] = [:],
                        language: String? = nil) -> String? {
        let resolvedLanguage = language ?? L.currentLanguageCode
        guard let data = bundledDictionary(language: resolvedLanguage) else { return nil }
        return resolve(dictJSON: data, key: key, vars: vars)
    }
}
