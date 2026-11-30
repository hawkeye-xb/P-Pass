import Foundation

/// 由构建阶段（tools/ios/stamp-version.sh）写入 Info.plist 的版本信息。
struct AppVersion: Equatable {
    let short: String
    let build: String
    let full: String
    let source: String
    /// 本地开发包的构建时间（正式/CI 构建为空串）。
    let buildStamp: String

    static func from(_ info: [String: Any]) -> AppVersion {
        AppVersion(
            short: info["CFBundleShortVersionString"] as? String ?? "",
            build: info["CFBundleVersion"] as? String ?? "",
            full: info["PPassFullVersion"] as? String ?? "",
            source: info["PPassVersionSource"] as? String ?? "",
            buildStamp: info["PPassBuildStamp"] as? String ?? ""
        )
    }

    static var current: AppVersion { from(Bundle.main.infoDictionary ?? [:]) }

    /// 诊断页版本行：完整串 + 构建号，本地开发包追加构建时间。
    var displayLine: String {
        let base = "\(full.isEmpty ? short : full) (\(build))"
        let stamp = buildStamp.trimmingCharacters(in: .whitespaces)
        return stamp.isEmpty ? base : "\(base) \(stamp)"
    }
}
