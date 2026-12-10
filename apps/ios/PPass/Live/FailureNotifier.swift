import Foundation
import PPassCore
import UIKit
import UserNotifications

extension NotificationAuthorization {
    /// provisional / ephemeral 能把通知交付出来（静默 / 限时），按已授权；其余未知值保守按 denied。
    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .notDetermined
        case .authorized, .provisional, .ephemeral: self = .authorized
        default: self = .denied
        }
    }
}

/// 系统通知中心的薄封装：授权状态只在这里读，别处不缓存成「真值」。
enum SystemNotifications {
    static func authorization() async -> NotificationAuthorization {
        NotificationAuthorization(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
    }

    /// 弹系统授权框（只在 notDetermined 时有界面）；返回用户是否点了允许。
    static func request() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    @MainActor static func openSettings() {
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

extension UIApplication {
    /// 日志用：通知回调可能不在主线程，读 applicationState 要回主线程。
    static var sharedApplicationStateName: String {
        let read = { () -> String in
            switch UIApplication.shared.applicationState {
            case .active: return "active"
            case .inactive: return "inactive"
            case .background: return "background"
            @unknown default: return "unknown"
            }
        }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }
}

/// 必须尽早安装到 UNUserNotificationCenter，否则前台发出的通知不会展示；弱引用故用单例。
final class ForegroundNotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ForegroundNotificationPresenter()

    static func install() { UNUserNotificationCenter.current().delegate = shared }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let id = notification.request.identifier
        completionHandler([.banner, .list, .sound])
        center.getNotificationSettings { st in
            AppLog.log("notify: \(id) presented in foreground (alert=\(st.alertSetting.rawValue) style=\(st.alertStyle.rawValue) center=\(st.notificationCenterSetting.rawValue) appState=\(UIApplication.sharedApplicationStateName))")
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        AppLog.log("notify: \(response.notification.request.identifier) tapped")
        completionHandler()
    }
}

/// 单次投递的纯文本本地通知载荷（抽象于 `UNNotificationRequest`，便于确定性单测）。
struct LocalNotificationPayload: Equatable, Sendable {
    let identifier: String
    let title: String
    let body: String
}

/// 本地通知中心抽象端口（生产走 `UNUserNotificationCenter.current()`，测试可注入确定性假中心）。
protocol LocalNotificationCenterPort: Sendable {
    func authorizationStatus() async -> NotificationAuthorization
    func add(_ payload: LocalNotificationPayload, completion: @escaping @Sendable (Error?) -> Void)
    func removeDeliveredAndPending(identifiers: [String])
}

struct LiveLocalNotificationCenter: LocalNotificationCenterPort {
    func authorizationStatus() async -> NotificationAuthorization {
        await SystemNotifications.authorization()
    }

    func add(_ payload: LocalNotificationPayload, completion: @escaping @Sendable (Error?) -> Void) {
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        let request = UNNotificationRequest(identifier: payload.identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
    }

    func removeDeliveredAndPending(identifiers: [String]) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}

/// 失败本地通知：只发配对失效、相册权限变差、后台刷新被关及试用到期只读状态通知（发前校验真实授权）。
/// iOS 上通知只能在 App 有执行时间时发出（前台，或后台任务拉起的那一轮），这是平台限制，不是遗漏。
enum FailureNotifier {
    private static let lock = NSLock()
    private static let dispatchLock = NSLock()
    nonisolated(unsafe) private static var loggedUndeliverable: Set<NoticeEvent> = []
    nonisolated(unsafe) private static var loggedFacts: DefinitiveFacts?

    /// 评估并先落盘再去重发/撤；落盘失败只记日志，不发通知。
    /// 若异步读取系统通知授权期间权益代次已推进，直接丢弃本次陈旧评估，绝不在解锁/宽限后倒挂投递只读通知。
    static func evaluate(
        facts: DefinitiveFacts,
        notifyEnabled: Bool,
        store: DefinitiveNoticeStore,
        logger: CoreLogger,
        center: LocalNotificationCenterPort = LiveLocalNotificationCenter(),
        entitlementVersion: UInt64? = nil,
        currentEntitlementVersion: (@Sendable () -> UInt64)? = nil
    ) async {
        let auth = await center.authorizationStatus()
        let deliverable = notifyEnabled && NotifyToggle.canDeliver(auth)
        applyEvaluation(
            facts: facts,
            notifyEnabled: notifyEnabled,
            auth: auth,
            deliverable: deliverable,
            store: store,
            logger: logger,
            center: center,
            entitlementVersion: entitlementVersion,
            currentEntitlementVersion: currentEntitlementVersion
        )
    }

    private static func applyEvaluation(
        facts: DefinitiveFacts,
        notifyEnabled: Bool,
        auth: NotificationAuthorization,
        deliverable: Bool,
        store: DefinitiveNoticeStore,
        logger: CoreLogger,
        center: LocalNotificationCenterPort,
        entitlementVersion: UInt64?,
        currentEntitlementVersion: (@Sendable () -> UInt64)?
    ) {
        // 串行协调版本校验、DefinitiveNotices 状态落盘与通知投递/撤回，消除异步等待后的先撤后发倒挂窗口。
        dispatchLock.lock()
        defer { dispatchLock.unlock() }

        let decisionOpt: DefinitiveDecision?
        do {
            if let capturedVersion = entitlementVersion, let readCurrent = currentEntitlementVersion {
                decisionOpt = try DefinitiveEventMonitor.evaluateIfCurrent(
                    store: store,
                    facts: facts,
                    deliverable: deliverable,
                    isCurrent: { readCurrent() == capturedVersion }
                )
            } else {
                decisionOpt = try DefinitiveEventMonitor.evaluate(store: store, facts: facts, deliverable: deliverable)
            }
        } catch {
            logger.log("notify: cannot persist definitive_notices.json (\(error)); not posting")
            return
        }

        guard let decision = decisionOpt else {
            let latest = currentEntitlementVersion?()
            logger.log("notify: dropped stale evaluation (capturedVersion=\(entitlementVersion.map(String.init) ?? "none"), currentVersion=\(latest.map(String.init) ?? "none"))")
            return
        }

        lock.lock()
        // 判定输入变化时记录一次，配对代号不落日志
        if loggedFacts != facts {
            loggedFacts = facts
            logger.log("notify: facts mediaAccess=\(facts.mediaAccess) autoRuleOn=\(facts.autoRuleOn) hasUsableSource=\(facts.hasUsableSource) backgroundRequested=\(facts.backgroundRequested) backgroundRefresh=\(facts.backgroundRefresh) paired=\(facts.pairingId != nil) pairingLost=\(facts.pairingLost) trialExpiredCycle=\(facts.trialExpiredCycle ?? "none") writable=\(facts.entitlementWritable)")
        }
        for event in decision.undeliverable where loggedUndeliverable.insert(event).inserted {
            logger.log("notify: \(event.rawValue) not delivered, enabled=\(notifyEnabled) system authorization=\(auth)")
        }
        loggedUndeliverable.subtract(decision.post.map(\.event))
        loggedUndeliverable.subtract(decision.cancel)
        lock.unlock()

        let cancelIds = decision.cancel.map(\.notificationIdentifier)
        if !cancelIds.isEmpty {
            center.removeDeliveredAndPending(identifiers: cancelIds)
            logger.log("notify: withdrawn \(cancelIds.joined(separator: ","))")
        }
        for notice in decision.post {
            let (title, body) = text(for: notice)
            let id = notice.event.notificationIdentifier
            center.add(LocalNotificationPayload(identifier: id, title: title, body: body)) { error in
                guard let error else { logger.log("notify: \(id) posted"); return }
                logger.log("notify: \(id) add failed: \(error)")
            }
        }
    }

    internal static func text(for notice: NoticeKind) -> (title: String, body: String) {
        switch notice {
        case .pairingLost:
            return (L.s("pairing_lost_title"), L.s("notif_pairing_lost_body"))
        case .mediaAccessRevoked(let now):
            return now == .none
                ? (L.s("no_media_access_title"), L.s("notif_media_none_body"))
                : (L.s("partial_access_title"), L.s("notif_media_partial_body"))
        case .backgroundRefreshOff(let restricted):
            return (L.s("notif_background_refresh_off_title"),
                    L.s(restricted ? "notif_background_refresh_restricted_body" : "notif_background_refresh_off_body"))
        case .trialExpired:
            return (L.s("ios_buyout_notice_expired_title"), L.s("ios_buyout_notice_expired_body"))
        }
    }
}
