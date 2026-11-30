// iOS 唯一真实的系统级后台开关「后台 App 刷新」状态，供设置页告示与失败通知判定。
import Foundation

/// `UIApplication.backgroundRefreshStatus` 的对位（App 层读系统值传进来）。
public enum BackgroundRefreshAvailability: Equatable, Sendable {
    case available
    /// 用户在「设置 › 通用 › 后台 App 刷新」里关了（可以自己打开）。
    case denied
    /// 被屏幕使用时间 / 设备管理限制（用户自己打不开）。
    case restricted
}
