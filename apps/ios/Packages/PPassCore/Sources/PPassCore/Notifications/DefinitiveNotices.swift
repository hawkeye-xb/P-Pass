// 确定性失败通知的触发判定与去重：只发「确定、不会自愈、用户能处理」的三类（配对失效、相册权限变差、后台刷新被停）。
// 单张/整体失败不发通知（易误报或自愈）。状态落盘以便后台新进程去重；未授权或关开关时照常推进状态但不补发。
import Foundation

/// 确定事件；每类一个固定通知标识（后发的替换先发的，恢复时按它撤）。
public enum NoticeEvent: String, CaseIterable, Sendable {
    case pairingLost = "pairing_lost"
    case mediaAccessRevoked = "media_access_revoked"
    case backgroundStopped = "background_stopped"
    case trialExpired = "trial_expired"

    public var notificationIdentifier: String {
        switch self {
        case .trialExpired:
            return "ppass.notice.trialExpired"
        case .pairingLost, .mediaAccessRevoked, .backgroundStopped:
            return "ppass.\(rawValue)"
        }
    }
}

/// 相册权限三档。denied / restricted / notDetermined 均归 `.none`，与首页同口径。
public enum MediaAccessTier: String, Sendable {
    case full, partial, none

    fileprivate var rank: Int {
        switch self {
        case .full: return 2
        case .partial: return 1
        case .none: return 0
        }
    }
}

/// 一条要发的通知：事件 + 文案需要的那一点事实。
public enum NoticeKind: Equatable, Sendable {
    case pairingLost
    /// [now] 是降到的那一档（部分或无）。
    case mediaAccessRevoked(now: MediaAccessTier)
    /// [restricted]：被屏幕使用时间 / 设备管理限制，用户自己打不开（文案不同）。
    case backgroundRefreshOff(restricted: Bool)
    /// 免费试用或宽限期结束进入只读态（纯状态通知，不含任何价格或促销词）。
    case trialExpired

    public var event: NoticeEvent {
        switch self {
        case .pairingLost: return .pairingLost
        case .mediaAccessRevoked: return .mediaAccessRevoked
        case .backgroundRefreshOff: return .backgroundStopped
        case .trialExpired: return .trialExpired
        }
    }
}

/// 这一次运行看到的事实（App 层查出来，纯函数只读它）。
public struct DefinitiveFacts: Equatable, Sendable {
    /// 当前配对的代号；nil = 没有配对。
    public var pairingId: String?
    /// 当前配对被桌面明确拒绝过。
    public var pairingLost: Bool
    public var mediaAccess: MediaAccessTier
    /// 用户要后台备份（意图，不是此刻排没排上）。
    public var backgroundRequested: Bool
    public var backgroundRefresh: BackgroundRefreshAvailability
    /// 「自动备份」规则开着。仅规则开着时才通知权限被收回或降档。
    public var autoRuleOn: Bool
    /// 还有可用来源（可用目录或有效已选相册）时，照片权限变差不触发通知。
    public var hasUsableSource: Bool
    /// StoreKit 已核验后若处于 `.expiredReadOnly`，为对应周期 key（如 `"base"` / `"grace"`）；否则为 `nil`。
    public var trialExpiredCycle: String?
    /// 当前是否具备写入/清理权限（开启 7 天宽限或买断解锁恢复为 `true` 时自动撤回试用到期通知）。
    public var entitlementWritable: Bool

    public init(pairingId: String?, pairingLost: Bool, mediaAccess: MediaAccessTier, backgroundRequested: Bool, backgroundRefresh: BackgroundRefreshAvailability, autoRuleOn: Bool = true, hasUsableSource: Bool = false, trialExpiredCycle: String? = nil, entitlementWritable: Bool = true) {
        self.autoRuleOn = autoRuleOn
        self.hasUsableSource = hasUsableSource
        self.trialExpiredCycle = trialExpiredCycle
        self.entitlementWritable = entitlementWritable
        self.pairingId = pairingId
        self.pairingLost = pairingLost
        self.mediaAccess = mediaAccess
        self.backgroundRequested = backgroundRequested
        self.backgroundRefresh = backgroundRefresh
    }
}

/// 落盘的上一次通知去重状态。
public struct DefinitiveNoticeState: Codable, Equatable, Sendable {
    /// 已为哪个配对代号发过「配对失效」。
    public var notifiedLostPairingId: String?
    /// 上次看到的相册权限档位（`MediaAccessTier.rawValue`）；nil = 从没记过。
    public var lastMediaAccess: String?
    /// 上次看到的「后台 App 刷新」是否可用；nil = 从没记过。
    public var lastBackgroundRefreshAvailable: Bool?
    /// 已发过试用到期通知的周期键集合（防前后台或重复 refresh 轰炸）。
    public var notifiedTrialExpiredCycles: [String]
    /// 当前是否曾实际投递过未撤回的试用到期通知。
    public var trialExpiredNoticeActive: Bool

    public init(
        notifiedLostPairingId: String? = nil,
        lastMediaAccess: String? = nil,
        lastBackgroundRefreshAvailable: Bool? = nil,
        notifiedTrialExpiredCycles: [String] = [],
        trialExpiredNoticeActive: Bool = false
    ) {
        self.notifiedLostPairingId = notifiedLostPairingId
        self.lastMediaAccess = lastMediaAccess
        self.lastBackgroundRefreshAvailable = lastBackgroundRefreshAvailable
        self.notifiedTrialExpiredCycles = notifiedTrialExpiredCycles
        self.trialExpiredNoticeActive = trialExpiredNoticeActive
    }

    private enum CodingKeys: String, CodingKey {
        case notifiedLostPairingId
        case lastMediaAccess
        case lastBackgroundRefreshAvailable
        case notifiedTrialExpiredCycles
        case trialExpiredNoticeActive
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        notifiedLostPairingId = try container.decodeIfPresent(String.self, forKey: .notifiedLostPairingId)
        lastMediaAccess = try container.decodeIfPresent(String.self, forKey: .lastMediaAccess)
        lastBackgroundRefreshAvailable = try container.decodeIfPresent(Bool.self, forKey: .lastBackgroundRefreshAvailable)
        notifiedTrialExpiredCycles = try container.decodeIfPresent([String].self, forKey: .notifiedTrialExpiredCycles) ?? []
        trialExpiredNoticeActive = try container.decodeIfPresent(Bool.self, forKey: .trialExpiredNoticeActive) ?? false
    }
}

public struct DefinitiveDecision: Equatable, Sendable {
    public var next: DefinitiveNoticeState
    public var post: [NoticeKind]
    /// 已恢复的事件：撤掉还挂着的旧通知。
    public var cancel: Set<NoticeEvent>
    /// 该发但此刻发不出去（开关关 / 系统未授权）的事件：不在 [post] 里（状态仍已推进）。App 层据此记日志。
    public var undeliverable: [NoticeEvent]
}

/// 纯判定：上一次的状态 + 这一次的事实 → 新状态、要发的、要撤的。
public func decideDefinitiveNotices(prev: DefinitiveNoticeState, facts: DefinitiveFacts, deliverable: Bool) -> DefinitiveDecision {
    var post: [NoticeKind] = []
    var cancel: Set<NoticeEvent> = []
    let paired = facts.pairingId != nil

    // 1. 配对失效：键是 pairingId；被拒即清理会删配对记录，因此「没有配对」不能复位也不能撤通知。
    var notifiedLostPairingId = prev.notifiedLostPairingId
    if let notified = notifiedLostPairingId, let current = facts.pairingId, notified != current {
        notifiedLostPairingId = nil
        cancel.insert(.pairingLost)
    }
    if paired, facts.pairingLost, notifiedLostPairingId != facts.pairingId {
        post.append(.pairingLost)
        notifiedLostPairingId = facts.pairingId
        cancel.remove(.pairingLost)
    }

    // 2. 相册权限：变差才发，回到完整复位；还有可用来源时不发。
    let lastAccess = prev.lastMediaAccess.flatMap(MediaAccessTier.init(rawValue:))
    if let last = lastAccess, facts.mediaAccess.rank < last.rank, paired, facts.autoRuleOn, !facts.hasUsableSource {
        post.append(.mediaAccessRevoked(now: facts.mediaAccess))
    }
    if let last = lastAccess, last != .full, facts.mediaAccess == .full {
        cancel.insert(.mediaAccessRevoked)
    }

    // 3. 后台被停：「后台 App 刷新」只在 可用 → 不可用 且用户要后台备份时发；没有基线只记不发。
    let available = facts.backgroundRefresh == .available
    if paired, prev.lastBackgroundRefreshAvailable == true, !available, facts.backgroundRequested {
        post.append(.backgroundRefreshOff(restricted: facts.backgroundRefresh == .restricted))
    }
    let wasStopped = prev.lastBackgroundRefreshAvailable == false
    let isStopped = !available && facts.backgroundRequested
    if wasStopped, !isStopped { cancel.insert(.backgroundStopped) }

    // 4. 试用到期 / 宽限到期：每轮最多投递 1 次；恢复可写（7 天宽限或买断解锁）立即撤回。
    var notifiedTrialExpiredCycles = prev.notifiedTrialExpiredCycles
    var trialExpiredNoticeActive = prev.trialExpiredNoticeActive
    if facts.entitlementWritable {
        if trialExpiredNoticeActive {
            cancel.insert(.trialExpired)
            trialExpiredNoticeActive = false
        }
    } else if let cycle = facts.trialExpiredCycle, !notifiedTrialExpiredCycles.contains(cycle) {
        post.append(.trialExpired)
        notifiedTrialExpiredCycles.append(cycle)
        if deliverable {
            trialExpiredNoticeActive = true
        }
        cancel.remove(.trialExpired)
    }

    let next = DefinitiveNoticeState(
        notifiedLostPairingId: notifiedLostPairingId,
        lastMediaAccess: facts.mediaAccess.rawValue,
        lastBackgroundRefreshAvailable: available,
        notifiedTrialExpiredCycles: notifiedTrialExpiredCycles,
        trialExpiredNoticeActive: trialExpiredNoticeActive
    )

    // 发不出去（开关关 / 系统未授权）：只是不发，状态照常推进，之后打开也不补发。
    var undeliverable: [NoticeEvent] = []
    if !deliverable {
        undeliverable = post.map(\.event)
        post = []
    }
    return DefinitiveDecision(next: next, post: post, cancel: cancel, undeliverable: undeliverable)
}

/// 落盘（`JSONFile`：整文件原子替换）。
public final class DefinitiveNoticeStore: @unchecked Sendable {
    public static let fileName = "definitive_notices.json"
    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    /// 缺失 = 全新基线（不记日志）；损坏 = 同样回到基线（Android 同），但要留一行日志。
    public func load() -> DefinitiveNoticeState {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard FileManager.default.fileExists(atPath: url.path) else { return DefinitiveNoticeState() }
        return JSONFile.read(DefinitiveNoticeState.self, url, logger: logger) ?? DefinitiveNoticeState()
    }

    public func save(_ state: DefinitiveNoticeState) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try JSONFile.write(state, url)
    }
}

public enum DefinitiveEventMonitor {
    /// 评估入口：读状态 → 判定 → **先落盘**（失败抛出，不吞）→ 由调用方发 / 撤。进程内串行。
    public static func evaluate(store: DefinitiveNoticeStore, facts: DefinitiveFacts, deliverable: Bool) throws -> DefinitiveDecision {
        lock.lock(); defer { lock.unlock() }
        let decision = decideDefinitiveNotices(prev: store.load(), facts: facts, deliverable: deliverable)
        try store.save(decision.next)
        return decision
    }

    /// 进程内串行校验快照是否仍为最新（[isCurrent]），未过期再判定并落盘；已过期返回 nil 且不改写磁盘。
    public static func evaluateIfCurrent(
        store: DefinitiveNoticeStore,
        facts: DefinitiveFacts,
        deliverable: Bool,
        isCurrent: () -> Bool
    ) throws -> DefinitiveDecision? {
        lock.lock(); defer { lock.unlock() }
        guard isCurrent() else { return nil }
        let decision = decideDefinitiveNotices(prev: store.load(), facts: facts, deliverable: deliverable)
        try store.save(decision.next)
        return decision
    }

    private static let lock = NSLock()
}
