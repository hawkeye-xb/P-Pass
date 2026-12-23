import Foundation

/// 界面文案查表：优先 `IOS.strings`（iOS 独有说法），其次 `Localizable.strings`（从 Android 生成）。
enum L {
    private static let missing = "\u{1}__missing__"
    private static let lock = NSLock()
    private static var state: ActiveState = makeState(
        for: AppLanguageStore().load(),
        baseBundle: .main,
        defaults: .standard,
        systemPreferredLanguages: nil
    )

    private struct ActiveState {
        let language: AppLanguage
        let bundle: Bundle
        let fallbackBundle: Bundle
        let locale: Locale
        let languageCode: String
        let preferredLanguages: [String]
    }

    private static func makeState(
        for language: AppLanguage,
        baseBundle: Bundle,
        defaults: UserDefaults,
        systemPreferredLanguages: [String]?
    ) -> ActiveState {
        let sysLangs = systemPreferredLanguages ?? AppLanguageStore.systemPreferredLanguages(from: defaults)
        let bundle = language.resolvedBundle(baseBundle: baseBundle, preferredLanguages: sysLangs)
        let fallbackBundle = AppLanguage.en.resolvedBundle(baseBundle: baseBundle, preferredLanguages: ["en"])
        let locale = language.resolvedLocale(systemPreferredLanguages: sysLangs)
        let code = language.resolvedLanguageCode(preferredLanguages: sysLangs)
        let preferred = language.resolvedPreferredLanguages(systemPreferredLanguages: sysLangs)
        return ActiveState(
            language: language,
            bundle: bundle,
            fallbackBundle: fallbackBundle,
            locale: locale,
            languageCode: code,
            preferredLanguages: preferred
        )
    }

    static func apply(
        _ language: AppLanguage,
        baseBundle: Bundle = .main,
        defaults: UserDefaults = .standard,
        systemPreferredLanguages: [String]? = nil
    ) {
        let next = makeState(
            for: language,
            baseBundle: baseBundle,
            defaults: defaults,
            systemPreferredLanguages: systemPreferredLanguages
        )
        lock.lock()
        state = next
        lock.unlock()
    }

    static func reset() {
        apply(AppLanguageStore().load())
    }

    static var currentBundle: Bundle {
        lock.lock(); defer { lock.unlock() }
        return state.bundle
    }

    static var currentFallbackBundle: Bundle {
        lock.lock(); defer { lock.unlock() }
        return state.fallbackBundle
    }

    static var currentLocale: Locale {
        lock.lock(); defer { lock.unlock() }
        return state.locale
    }

    static var currentLanguageCode: String {
        lock.lock(); defer { lock.unlock() }
        return state.languageCode
    }

    static var currentPreferredLanguages: [String] {
        lock.lock(); defer { lock.unlock() }
        return state.preferredLanguages
    }

    static var currentDiagnosticLanguage: String {
        lock.lock(); defer { lock.unlock() }
        return state.preferredLanguages.first ?? "—"
    }

    private static func currentBundles() -> (bundle: Bundle, fallbackBundle: Bundle) {
        lock.lock(); defer { lock.unlock() }
        return (state.bundle, state.fallbackBundle)
    }

    private static func lookup(_ key: String, in bundle: Bundle) -> String? {
        let ios = bundle.localizedString(forKey: key, value: missing, table: "IOS")
        if ios != missing { return ios }
        let shared = bundle.localizedString(forKey: key, value: missing, table: nil)
        if shared != missing { return shared }
        return nil
    }

    static func s(_ key: String, bundle: Bundle? = nil, fallbackBundle: Bundle? = nil) -> String {
        let active = currentBundles()
        let resolvedBundle = bundle ?? active.bundle
        if let hit = lookup(key, in: resolvedBundle) { return hit }
        // 显式指定单语 bundle 且未显式传入 fallbackBundle 时，不做全局回退，避免掩盖单测缺键检测。
        let resolvedFallback: Bundle?
        if let fallbackBundle {
            resolvedFallback = fallbackBundle
        } else if bundle == nil {
            resolvedFallback = active.fallbackBundle
        } else {
            resolvedFallback = nil
        }
        if let resolvedFallback,
           resolvedFallback.bundleURL.standardizedFileURL != resolvedBundle.bundleURL.standardizedFileURL,
           let enHit = lookup(key, in: resolvedFallback) {
            return enHit
        }
        assertionFailure("缺文案 key：\(key)")
        return key
    }

    /// 带参数：`%1$@` / `%1$ld`（生成器已把 Android 的 %1$s / %1$d 换成 iOS 写法）。
    static func f(_ key: String, _ args: CVarArg...) -> String {
        String(format: s(key), locale: currentLocale, arguments: args)
    }

    /// 复数（stringsdict）：第一个参数是数量。
    static func p(_ key: String, _ count: Int, _ more: CVarArg...) -> String {
        String(format: s(key), locale: currentLocale, arguments: [count] + more)
    }

    /// 按应用内语言格式化字节大小（避免 `ByteCountFormatter` 绕过 `L.currentLocale` 在中文系统切英文下输出汉字）。
    static func byteCount(_ bytes: Int64, locale: Locale = L.currentLocale) -> String {
        max(0, bytes).formatted(.byteCount(style: .file).locale(locale))
    }
}
