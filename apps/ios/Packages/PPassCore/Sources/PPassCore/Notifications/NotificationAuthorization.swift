// 失败通知授权语义：PPassCore 不 import UserNotifications，系统状态由 App 层映射。
// 开关显示值 = 偏好 && 系统已授权；denied 之后再次开启只能跳系统设置（iOS 授权框只弹一次）。
import Foundation

public enum NotificationAuthorization: Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
}

public enum NotifyToggle {
    public enum TurnOnAction: Equatable, Sendable {
        case enable
        case requestAuthorization
        case openSystemSettings
    }

    public static func displayValue(preference: Bool, authorization: NotificationAuthorization) -> Bool {
        preference && authorization == .authorized
    }

    public static func turnOnAction(authorization: NotificationAuthorization) -> TurnOnAction {
        switch authorization {
        case .authorized: return .enable
        case .notDetermined: return .requestAuthorization
        case .denied: return .openSystemSettings
        }
    }

    /// 此刻系统会不会真的把通知展示出来。
    public static func canDeliver(_ authorization: NotificationAuthorization) -> Bool { authorization == .authorized }
}
