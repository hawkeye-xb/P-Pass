import Foundation

enum AppLanguage: String, CaseIterable, Hashable, Sendable {
    case system
    case zh
    case en
    case de
    case ja

    var labelKey: String {
        switch self {
        case .system: "language_system"
        case .zh: "language_zh"
        case .en: "language_en"
        case .de: "language_de"
        case .ja: "language_ja"
        }
    }

    var lprojName: String? {
        switch self {
        case .system: nil
        case .zh: "zh-Hans"
        case .en: "en"
        case .de: "de"
        case .ja: "ja"
        }
    }

    var appleLanguagesValue: [String]? {
        switch self {
        case .system: nil
        case .zh: ["zh-Hans"]
        case .en: ["en"]
        case .de: ["de"]
        case .ja: ["ja"]
        }
    }

    func resolvedLanguageCode(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        switch self {
        case .system:
            let first = preferredLanguages.first?.lowercased() ?? "en"
            return first.hasPrefix("zh") ? "zh" : "en"
        case .zh:
            return "zh"
        case .en, .de, .ja:
            return "en"
        }
    }

    func resolvedPreferredLanguages(systemPreferredLanguages: [String] = Locale.preferredLanguages) -> [String] {
        switch self {
        case .system: systemPreferredLanguages
        case .zh: ["zh-Hans"]
        case .en: ["en"]
        case .de: ["de"]
        case .ja: ["ja"]
        }
    }

    func resolvedLocale(
        systemPreferredLanguages: [String] = Locale.preferredLanguages,
        systemLocale: Locale = .autoupdatingCurrent
    ) -> Locale {
        switch self {
        case .system:
            if let first = systemPreferredLanguages.first, !first.isEmpty {
                return Locale(identifier: first)
            }
            return systemLocale
        case .zh:
            return Locale(identifier: "zh-Hans")
        case .en:
            return Locale(identifier: "en")
        case .de:
            return Locale(identifier: "de")
        case .ja:
            return Locale(identifier: "ja")
        }
    }

    func resolvedBundle(
        baseBundle: Bundle = .main,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> Bundle {
        let targetName: String?
        if let explicit = lprojName {
            targetName = explicit
        } else {
            let localizations = baseBundle.localizations.filter { $0 != "Base" }
            targetName = Bundle.preferredLocalizations(from: localizations, forPreferences: preferredLanguages).first
        }
        guard let name = targetName,
              let path = baseBundle.path(forResource: name, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return baseBundle
        }
        return bundle
    }
}

final class AppLanguageStore: @unchecked Sendable {
    static let storageKey = "ppass.app_language"
    private static let appleLanguagesKey = "AppleLanguages"

    let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func load() -> AppLanguage {
        guard let raw = userDefaults.string(forKey: Self.storageKey),
              let parsed = AppLanguage(rawValue: raw) else {
            return .system
        }
        return parsed
    }

    func save(_ language: AppLanguage) {
        switch language {
        case .system:
            userDefaults.removeObject(forKey: Self.storageKey)
            userDefaults.removeObject(forKey: Self.appleLanguagesKey)
        case .zh, .en, .de, .ja:
            userDefaults.set(language.rawValue, forKey: Self.storageKey)
            if let value = language.appleLanguagesValue {
                userDefaults.set(value, forKey: Self.appleLanguagesKey)
            }
        }
    }

    static func systemPreferredLanguages(from defaults: UserDefaults = .standard) -> [String] {
        if let argLangs = defaults.volatileDomain(forName: UserDefaults.argumentDomain)[appleLanguagesKey] as? [String],
           !argLangs.isEmpty {
            return argLangs
        }
        if let globalLangs = defaults.volatileDomain(forName: UserDefaults.globalDomain)[appleLanguagesKey] as? [String],
           !globalLangs.isEmpty {
            return globalLangs
        }
        return Locale.preferredLanguages
    }
}
