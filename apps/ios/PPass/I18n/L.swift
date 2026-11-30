import Foundation

/// 界面文案查表：优先 `IOS.strings`（iOS 独有说法），其次 `Localizable.strings`（从 Android 生成）。
enum L {
    private static let missing = "\u{1}__missing__"

    static func s(_ key: String, bundle: Bundle = .main) -> String {
        let ios = bundle.localizedString(forKey: key, value: missing, table: "IOS")
        if ios != missing { return ios }
        let shared = bundle.localizedString(forKey: key, value: missing, table: nil)
        if shared != missing { return shared }
        assertionFailure("缺文案 key：\(key)")
        return key
    }

    /// 带参数：`%1$@` / `%1$ld`（生成器已把 Android 的 %1$s / %1$d 换成 iOS 写法）。
    static func f(_ key: String, _ args: CVarArg...) -> String {
        String(format: s(key), locale: Locale.current, arguments: args)
    }

    /// 复数（stringsdict）：第一个参数是数量。
    static func p(_ key: String, _ count: Int, _ more: CVarArg...) -> String {
        String(format: s(key), locale: Locale.current, arguments: [count] + more)
    }
}
