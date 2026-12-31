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
final class ForegroundNotificationPresenter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = ForegroundNotificationPresenter()

    typealias TapHandler = @MainActor @Sendable (_ identifier: String, _ userInfo: [String: String]) -> Void

    private let lock = NSLock()
    private var onTap: TapHandler?
    private var pendingTaps: [(identifier: String, userInfo: [String: String])] = []

    static func install() { UNUserNotificationCenter.current().delegate = shared }

    /// 注册通知点击处理回调；若启动早期已收到挂起的点击事件，立即在主线程消费，防止冷启动竞态丢事件。
    func setOnTap(_ handler: TapHandler?) {
        lock.lock()
        onTap = handler
        let drained: [(identifier: String, userInfo: [String: String])]
        if handler != nil {
            drained = pendingTaps
            pendingTaps.removeAll()
        } else {
            drained = []
        }
        lock.unlock()

        guard let handler, !drained.isEmpty else { return }
        for tap in drained {
            if Thread.isMainThread {
                MainActor.assumeIsolated { handler(tap.identifier, tap.userInfo) }
            } else {
                Task { @MainActor in handler(tap.identifier, tap.userInfo) }
            }
        }
    }

    /// 收到通知点击时立即回调或暂存待消费（供系统 delegate 与单测共用）。
    func handleNotificationTap(identifier: String, userInfo: [AnyHashable: Any] = [:]) {
        var stringInfo: [String: String] = [:]
        for (key, value) in userInfo {
            if let ks = key as? String, let vs = value as? String {
                stringInfo[ks] = vs
            }
        }
        lock.lock()
        let handler = onTap
        if handler == nil {
            pendingTaps.append((identifier: identifier, userInfo: stringInfo))
        }
        lock.unlock()

        guard let handler else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { handler(identifier, stringInfo) }
        } else {
            Task { @MainActor in handler(identifier, stringInfo) }
        }
    }

    func resetForTesting() {
        lock.lock()
        onTap = nil
        pendingTaps.removeAll()
        lock.unlock()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let id = notification.request.identifier
        completionHandler([.banner, .list, .sound])
        center.getNotificationSettings { st in
            AppLog.log("notify: \(id) presented in foreground (alert=\(st.alertSetting.rawValue) style=\(st.alertStyle.rawValue) center=\(st.notificationCenterSetting.rawValue) appState=\(UIApplication.sharedApplicationStateName))")
        }
    }

    /// 仅在默认点击动作（打开 App）时消费通知点击，避免未来新增自定义 action 误标已读。
    func handleNotificationResponse(identifier: String, actionIdentifier: String, userInfo: [AnyHashable: Any] = [:]) {
        guard actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        handleNotificationTap(identifier: identifier, userInfo: userInfo)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let request = response.notification.request
        AppLog.log("notify: \(request.identifier) action=\(response.actionIdentifier)")
        handleNotificationResponse(
            identifier: request.identifier,
            actionIdentifier: response.actionIdentifier,
            userInfo: request.content.userInfo
        )
        completionHandler()
    }
}

/// 单次投递的纯文本本地通知载荷（抽象于 `UNNotificationRequest`，便于确定性单测）。
struct LocalNotificationPayload: Equatable, Sendable {
    let identifier: String
    let title: String
    let body: String
    let userInfo: [String: String]

    init(identifier: String, title: String, body: String, userInfo: [String: String] = [:]) {
        self.identifier = identifier
        self.title = title
        self.body = body
        self.userInfo = userInfo
    }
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
        if !payload.userInfo.isEmpty {
            content.userInfo = payload.userInfo
        }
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
    static let pickedIncompleteIdentifier = "ppass.picked.incomplete"
    static let pickedIncompleteKindKey = "ppass_notice_kind"
    static let pickedIncompleteKindValue = "picked_incomplete"

    private static let lock = NSLock()
    private static let dispatchLock = NSLock()
    nonisolated(unsafe) private static var loggedUndeliverable: Set<NoticeEvent> = []
    nonisolated(unsafe) private static var loggedFacts: DefinitiveFacts?

    static func isPickedIncompleteNotification(identifier: String, userInfo: [String: String] = [:]) -> Bool {
        identifier == pickedIncompleteIdentifier || userInfo[pickedIncompleteKindKey] == pickedIncompleteKindValue
    }

    /// 统一生成手选未完成/失败的标题与正文（通知与一次性原生弹窗共用，严格走四语本地化与脱敏文件名摘要）。
    static func pickedIncompleteCopy(for summary: PickedBatchSummary) -> (title: String, body: String) {
        let names = PickedBatchSummary.mergedSampleFileNames(existing: [], additional: summary.incompleteFileNames)
        let separator = L.s("picked_incomplete_name_separator")
        let joinedNames = names.joined(separator: separator)
        if summary.interrupted {
            let title = L.s("picked_incomplete_interrupted_title")
            let notReached = max(0, summary.notReached)
            let extra = max(0, notReached - names.count)
            let body: String
            if names.isEmpty {
                body = L.f("picked_incomplete_interrupted_body_count", summary.total, notReached)
            } else if extra > 0 {
                body = L.f("picked_incomplete_interrupted_body_names_more", summary.total, notReached, joinedNames, extra)
            } else {
                body = L.f("picked_incomplete_interrupted_body_names", summary.total, notReached, joinedNames)
            }
            return (title, body)
        } else {
            let title = L.s("picked_incomplete_failed_title")
            let failed = max(0, summary.failed)
            let extra = max(0, failed - names.count)
            let body: String
            if names.isEmpty {
                body = L.f("picked_incomplete_failed_body_count", failed)
            } else if extra > 0 {
                body = L.f("picked_incomplete_failed_body_names_more", failed, joinedNames, extra)
            } else {
                body = L.f("picked_incomplete_failed_body_names", failed, joinedNames)
            }
            return (title, body)
        }
    }

    /// 手选批次在非前台活跃态结项且有失败项时，仅被动读取通知权限（绝不主动申请授权），
    /// 若系统已授权且 App 内开关开启则发送带脱敏文件名摘要的本地通知并标记 `notifiedBySystem`。
    @discardableResult
    static func notifyPickedIncompleteIfNeeded(
        generation: UInt64,
        summary: PickedBatchSummary,
        isForegroundActive: @escaping @Sendable () async -> Bool,
        notifyEnabled: @escaping @Sendable () -> Bool,
        markNotified: @escaping @Sendable (UInt64) -> Bool,
        logger: CoreLogger,
        center: LocalNotificationCenterPort = LiveLocalNotificationCenter()
    ) async -> Bool {
        guard summary.isSettled,
              !summary.interrupted,
              summary.failed > 0,
              !summary.notifiedBySystem,
              !summary.noticeDismissed else {
            return false
        }
        guard await !isForegroundActive() else {
            return false
        }
        guard notifyEnabled() else {
            logger.log("notify: picked incomplete skipped, notify toggle disabled")
            return false
        }
        let auth = await center.authorizationStatus()
        guard NotifyToggle.canDeliver(auth) else {
            logger.log("notify: picked incomplete not delivered, system authorization=\(auth)")
            return false
        }
        guard await !isForegroundActive(), notifyEnabled() else {
            return false
        }
        // 先按代次原子落盘 notifiedBySystem 再投递，防止回前台竞态触发重复弹窗或二次投递；
        // 若系统 add 异步报错仅记日志不回滚，以保「绝不双发」不变量（与 DefinitiveEventMonitor 口径一致）。
        guard markNotified(generation) else {
            return false
        }
        let (title, body) = pickedIncompleteCopy(for: summary)
        let payload = LocalNotificationPayload(
            identifier: pickedIncompleteIdentifier,
            title: title,
            body: body,
            userInfo: [pickedIncompleteKindKey: pickedIncompleteKindValue]
        )
        center.add(payload) { error in
            guard let error else {
                logger.log("notify: \(pickedIncompleteIdentifier) posted (failed=\(summary.failed))")
                return
            }
            logger.log("notify: \(pickedIncompleteIdentifier) add failed: \(error)")
        }
        return true
    }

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
