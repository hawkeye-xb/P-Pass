// BGProcessingTask 唤醒计划：iOS 同一 identifier 仅能挂一条请求，故将唤醒合成单一「下一条最该挂的请求」：
// 约束唤醒（Wi-Fi / 电量）> 文件冷却、探测梯当前一拍与 5 小时周期兜底中的最早一项。
// - requiresNetworkConnectivity = true：无网不唤醒；仅 Wi-Fi 由引擎入口判断（iOS 系统接口无法要求不计流量）。
// - 周期兜底/探测梯/Wi-Fi 约束 requiresExternalPower = false：避免要求插电减少窗口或延误探测；仅电量约束设 true。
import Foundation

/// 要提交给系统的一条 BGProcessingTask 请求（薄层照着它填 `BGProcessingTaskRequest`）。
public struct BackgroundTaskRequestSpec: Equatable, Sendable {
    public let identifier: String
    public let earliestBeginDate: Date?
    public let requiresNetworkConnectivity: Bool
    public let requiresExternalPower: Bool
    /// 系统叫醒时用哪个触发原因叫醒引擎。
    public let reason: TriggerReason
}

/// 唤醒计划的状态（落盘：后台启动是一个新进程，要知道上次挂的是哪一拍）。
public struct BackgroundWakePlan: Codable, Equatable, Sendable {
    /// 探测梯走到第几拍（nil = 没在走梯子）。
    public var probeRung: Int?
    /// 最近一次开始走梯子 / 走到当前一拍的时刻（秒）。
    public var probeAnchor: TimeInterval?
    /// 等着的约束（Wi‑Fi / 电量）的 rawValue。
    public var constraint: String?
    /// 是否存在未清空的待传积压：为 true 时挂载夜间插电长任务 `nightly`。
    public var hasBacklog: Bool
    public var cooldownAtMs: Int64?

    public init(probeRung: Int? = nil, probeAnchor: TimeInterval? = nil, constraint: String? = nil, hasBacklog: Bool = false) {
        self.probeRung = probeRung
        self.probeAnchor = probeAnchor
        self.constraint = constraint
        self.hasBacklog = hasBacklog
    }

    private enum CodingKeys: String, CodingKey {
        case probeRung, probeAnchor, constraint, hasBacklog, cooldownAtMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        probeRung = try container.decodeIfPresent(Int.self, forKey: .probeRung)
        probeAnchor = try container.decodeIfPresent(TimeInterval.self, forKey: .probeAnchor)
        constraint = try container.decodeIfPresent(String.self, forKey: .constraint)
        cooldownAtMs = try container.decodeIfPresent(Int64.self, forKey: .cooldownAtMs)
        hasBacklog = try container.decodeIfPresent(Bool.self, forKey: .hasBacklog) ?? false
    }
}

public enum BackgroundWakePlanner {
    /// 白天长任务（BGProcessingTask）的 identifier，需写进 Info.plist。
    public static let identifier = "com.hawkeyexb.ppass.backup"
    /// 夜间插电长任务（BGProcessingTask，requiresExternalPower = true，关闭 CPU Monitor）的 identifier，需写进 Info.plist。
    public static let nightlyIdentifier = "com.hawkeyexb.ppass.backup.nightly"
    /// 短任务（BGAppRefreshTask）的 identifier，需写进 Info.plist。
    public static let shortTaskIdentifier = "com.hawkeyexb.ppass.refresh"
    /// iOS 26+ 持续后台任务（BGContinuedProcessingTask）的动态标识前缀，需在 Info.plist 声明通配符 `com.hawkeyexb.ppass.continued.*`。
    public static let continuedIdentifierPrefix = "com.hawkeyexb.ppass.continued."
    /// Info.plist 中声明的持续后台任务通配符标识。
    public static let continuedIdentifierWildcard = "com.hawkeyexb.ppass.continued.*"
    /// 本通道全部受管后台任务标识（用于断开配对时统一撤单）。
    public static let allIdentifiers: [String] = [identifier, nightlyIdentifier, shortTaskIdentifier]

    /// 为一次持续后台任务生成唯一 identifier（避免重复注册同一 identifier 被系统强杀）。
    public static func makeContinuedIdentifier(uuid: UUID = UUID()) -> String {
        "\(continuedIdentifierPrefix)\(uuid.uuidString)"
    }
    /// 短任务最早 5 分钟后再被叫醒（系统实际时机自己定）。
    public static let shortTaskEarliest: TimeInterval = 5 * 60
    /// 探测梯间隔（10 / 20 / 40 / 80 分钟）。
    public static let probeDelays: [TimeInterval] = [10, 20, 40, 80].map { $0 * 60 }
    /// 周期兜底间隔（5 小时）。
    public static let periodicFallback: TimeInterval = 5 * 60 * 60

    /// 白天通道当前最该挂的那一条请求。永远有一条（至少是周期兜底）。
    public static func next(_ plan: BackgroundWakePlan, now: Date) -> BackgroundTaskRequestSpec {
        let other = nextWithoutCooldown(plan, now: now)
        guard let ms = plan.cooldownAtMs, let otherDate = other.earliestBeginDate else { return other }
        let due = Date(timeIntervalSince1970: Double(ms) / 1000)
        guard due < otherDate else { return other }
        // 与增量触发同样只取到期待传，不消费探测梯，也不因等待封片触发整库对账。
        return BackgroundTaskRequestSpec(identifier: identifier, earliestBeginDate: due,
                                         requiresNetworkConnectivity: true, requiresExternalPower: false, reason: .mediaChange)
    }

    private static func nextWithoutCooldown(_ plan: BackgroundWakePlan, now: Date) -> BackgroundTaskRequestSpec {
        if let raw = plan.constraint, let reason = WaitReason(rawValue: raw) {
            return BackgroundTaskRequestSpec(
                identifier: identifier, earliestBeginDate: nil, requiresNetworkConnectivity: true,
                requiresExternalPower: reason == .battery, reason: .constraintsMet
            )
        }
        if let rung = plan.probeRung, rung < probeDelays.count {
            let anchor = Date(timeIntervalSince1970: plan.probeAnchor ?? now.timeIntervalSince1970)
            return BackgroundTaskRequestSpec(
                identifier: identifier, earliestBeginDate: anchor.addingTimeInterval(probeDelays[rung]),
                requiresNetworkConnectivity: true, requiresExternalPower: false, reason: .unreachableProbe
            )
        }
        return BackgroundTaskRequestSpec(
            identifier: identifier, earliestBeginDate: now.addingTimeInterval(periodicFallback),
            requiresNetworkConnectivity: true, requiresExternalPower: false, reason: .periodic
        )
    }

    /// 夜间插电通道请求：仅在有未清积压（`hasBacklog == true`）时挂载，恒要求外部供电与联网以关闭系统 CPU Monitor。
    public static func nightlySpec(_ plan: BackgroundWakePlan, now: Date) -> BackgroundTaskRequestSpec? {
        guard plan.hasBacklog else { return nil }
        return BackgroundTaskRequestSpec(
            identifier: nightlyIdentifier, earliestBeginDate: nil,
            requiresNetworkConnectivity: true, requiresExternalPower: true, reason: .periodic
        )
    }

    /// 系统按某条请求叫醒并跑完一轮之后，计划怎么往前走：约束唤醒用掉即清；探测走下一拍（4 拍走完就停，回到周期兜底）。
    /// 引擎在这一轮里若成功（`cancelUnreachableProbes`）或又登记了新的唤醒，会经 [PlannedWakeScheduler] 再改计划。
    public static func afterRun(_ plan: BackgroundWakePlan, ran reason: TriggerReason, now: Date) -> BackgroundWakePlan {
        var p = plan
        if let due = p.cooldownAtMs, Double(due) <= now.timeIntervalSince1970 * 1000 {
            p.cooldownAtMs = nil
        }
        switch reason {
        case .constraintsMet:
            p.constraint = nil
        case .unreachableProbe:
            if let rung = p.probeRung {
                p.probeRung = rung + 1 < probeDelays.count ? rung + 1 : nil
                p.probeAnchor = p.probeRung == nil ? nil : now.timeIntervalSince1970
            }
        default:
            break
        }
        return p
    }
}
