import Foundation

/// 调试启动入口：仅 DEBUG 生效，防止 Release 通过环境变量或 UserDefaults 被外部注入状态。
/// 单测门禁要求本文件与 PPass/Debug 之外不得出现 "PPASS_…" 字面量，所有键均须登记在 gatedKeys。
enum DebugLaunchInput {
    /// 当前是不是 DEBUG 构建。测试用 `enabled:` 参数覆盖，不靠编译开关。
    static let isDebugBuild: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()

    /// 环境变量优先，其次（`fromDefaults`）UserDefaults；非 DEBUG 一律 nil。空串当没传。
    static func value(_ key: String, fromDefaults: Bool = false, enabled: Bool = isDebugBuild,
                      environment: [String: String] = ProcessInfo.processInfo.environment,
                      defaults: UserDefaults = .standard) -> String? {
        guard enabled else { return nil }
        let raw = environment[key] ?? (fromDefaults ? defaults.string(forKey: key) : nil)
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    /// 经本文件门控的全部键（DebugLaunchInputTests 逐项核对）。
    static let gatedKeys = [
        "PPASS_ROUTE", "PPASS_PAIR_CODE", "PPASS_SCENARIO", "PPASS_DEMO_FLIP_MINE", "PPASS_DEMO_PHOTOS",
        "PPASS_VIEWER_ITEM", "PPASS_E2E_RESET", "PPASS_DEBUG_DROP_IDENTITY", "PPASS_DEBUG_IDENTITY_FAIL",
    ]

    static var route: String? { value("PPASS_ROUTE", fromDefaults: true) }
    static var pairCode: String? { value("PPASS_PAIR_CODE") }
    static var scenario: String? { value("PPASS_SCENARIO", fromDefaults: true) }
    static var demoFlipMine: Bool { value("PPASS_DEMO_FLIP_MINE") == "1" }
    static var demoPhotosDir: String? { value("PPASS_DEMO_PHOTOS") }
    static var viewerItem: Int? { value("PPASS_VIEWER_ITEM").flatMap { Int($0) } }
    static var e2eReset: Bool { value("PPASS_E2E_RESET") == "1" }
    static var dropIdentity: Bool { value("PPASS_DEBUG_DROP_IDENTITY") == "1" }
    static var identityFail: Bool { value("PPASS_DEBUG_IDENTITY_FAIL") == "1" }
}
