// 意图与偏好的小文件 JSON store 集合；损坏或缺失时均按默认值兜底（并记录日志）。
import Foundation

// MARK: - AutoBackupPrefs

/// 自动备份开关：[enabled] 为生产者当前状态，[requested] 为用户明确意图（断开时停生产者、留意图）。
public final class AutoBackupPrefs: @unchecked Sendable {
    public static let fileName = "auto_backup_prefs.json"
    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    private struct State: Codable {
        var autoEnabled: Bool
        var userRequested: Bool?
    }

    private func load() -> State {
        guard let fields = JSONFile.readObject(url, logger: logger) else { return State(autoEnabled: false, userRequested: nil) }
        // 旧文件只有 `paused`：autoEnabled = !paused（Android 同款回退）。
        let enabled = fields.bool("autoEnabled") ?? fields.bool("paused").map { !$0 } ?? false
        return State(autoEnabled: enabled, userRequested: fields.bool("userRequested"))
    }

    public func enabled() -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return load().autoEnabled
    }

    /// 用户意图；旧文件没有这个键时退回当时的生产者状态。
    public func requested() -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        let s = load()
        return s.userRequested ?? s.autoEnabled
    }

    public func setEnabled(_ enabled: Bool) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        var s = load()
        s.autoEnabled = enabled
        try JSONFile.write(s, url)
    }

    public func setRequested(_ requested: Bool) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        var s = load()
        s.userRequested = requested
        try JSONFile.write(s, url)
    }

    /// 意图与生产者一次原子落盘。
    public func set(requested: Bool, enabled: Bool) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try JSONFile.write(State(autoEnabled: enabled, userRequested: requested), url)
    }

    /// 用户开关选择：意图与生产者同值落盘。
    public func setUserChoice(_ on: Bool) throws { try set(requested: on, enabled: on) }

    /// 断开或配对变化：停生产者、保留用户意图。
    public func suspendForPairingChange() throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try setRequested(requested())
        try setEnabled(false)
    }
}

extension AutoBackupPrefs {
    /// 配对成功后的后台意图：已知电脑按原意图恢复，新电脑重置为未请求以让用户重新选择。
    /// iOS 无法在 App 内申请系统「后台刷新」权限，故不因未开启而挂起恢复（由设置页告示提示）。
    public func applyOnPairing(knownDesktop: Bool) throws {
        guard knownDesktop else { try setRequested(false); return }
        if AutoBackupResume.decide(userRequested: requested(), backgroundAuthorized: true) == .enable { try setEnabled(true) }
    }
}

/// 快速重连后按留下的意图恢复自动备份（对位 `autoBackupResumeDecision`）。
public enum AutoBackupResume: Equatable, Sendable {
    case enable, suspend, leaveOff

    /// [backgroundAuthorized]：后台执行的前提（Android 是电池白名单；iOS 是「后台 App 刷新」）。
    public static func decide(userRequested: Bool, backgroundAuthorized: Bool) -> AutoBackupResume {
        if !userRequested { return .leaveOff }
        return backgroundAuthorized ? .enable : .suspend
    }
}

// MARK: - BackupSettings

/// 自动备份的极简设置：仅 Wi‑Fi（UX-03；MOB-10 删掉了「仅充电」，旧文件里的 chargeOnly 忽略）。
public final class BackupSettings: @unchecked Sendable {
    public static let fileName = "backup-settings.json"
    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    private struct State: Codable { var wifiOnly: Bool = true }

    public func wifiOnly() -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard let fields = JSONFile.readObject(url, logger: logger) else { return true }
        return fields.bool("wifiOnly") ?? true
    }

    public func save(wifiOnly: Bool) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try JSONFile.write(State(wifiOnly: wifiOnly), url)
    }
}

// MARK: - NotifyOnFailurePrefs

/// 设置页「需要处理时通知我」，默认关（仅在设置页打开时申请通知权限）。
/// 首次启动由 [initIfAbsent] 为老用户写入默认值（开），之后只认落盘文件。
public final class NotifyOnFailurePrefs: @unchecked Sendable {
    public static let fileName = "notify_on_failure_prefs.json"
    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    private struct State: Codable { var enabled: Bool }

    public func enabled() -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard let fields = JSONFile.readObject(url, logger: logger) else { return false }
        return fields.bool("enabled") ?? false
    }

    public func setEnabled(_ enabled: Bool) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try JSONFile.write(State(enabled: enabled), url)
    }

    /// 第一次运行（文件不存在）时定下初值：老用户（配对过 / 走完过 onboarding）= 开，保持升级前的默认；新装 = 关。
    /// 文件已存在什么都不做（幂等）——新用户之后配对、走完 onboarding，不会被当成老用户改成开。
    /// 必须在任何 markOnboarded 之前调用。
    public func initIfAbsent(existingUser: Bool) {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        do { try JSONFile.write(State(enabled: existingUser), url) }
        catch { logger.log("notify-prefs: init failed: \(error)") }
    }
}

// MARK: - BackgroundBackupOfferPrefs

/// 首页「开启后台备份」引导卡是否被用户手动关闭（缺失或损坏视为未关闭）。
public final class BackgroundBackupOfferPrefs: @unchecked Sendable {
    public static let fileName = "background_backup_offer.json"
    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    private struct State: Codable { var dismissed: Bool }

    public func dismissed() -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return JSONFile.readObject(url, logger: logger)?.bool("dismissed") ?? false
    }

    public func dismiss() throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try JSONFile.write(State(dismissed: true), url)
    }

    /// 卡片显示：后台备份没开、用户也没关掉过卡片。
    public static func shows(autoBackup: Bool, dismissed: Bool) -> Bool { !autoBackup && !dismissed }
}

// MARK: - PendingFullPhotoAccessPrefs

/// 部分照片权限下开启自动备份后前往系统设置改为「所有照片」的未完成接力标记（因改权限会终止进程需落盘，冷启动/回前台读取后清除）。
public final class PendingFullPhotoAccessPrefs: @unchecked Sendable {
    public static let fileName = "pending_full_photo_access.json"
    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    private struct State: Codable { var pending: Bool }

    public func pending() -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return JSONFile.readObject(url, logger: logger)?.bool("pending") ?? false
    }

    public func set(_ pending: Bool) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try JSONFile.write(State(pending: pending), url)
    }
}

// MARK: - OnboardedDesktopsStore

/// 记录已走过 onboarding 的电脑 nodeId（只增不减）；损坏视为空集，避免新电脑静默继承后台备份意图。
public final class OnboardedDesktopsStore: @unchecked Sendable {
    public static let fileName = "onboarded_desktops.json"
    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    /// initialized：是否已做过一次性历史补记（老文件缺此字段视为未做）。
    private struct State: Codable { var nodeIds: [String]; var initialized: Bool? }

    private func load() -> Set<String> {
        Set(JSONFile.read(State.self, url, logger: logger)?.nodeIds ?? [])
    }

    /// nil = 文件在、但读不出来。
    private func readState() -> State? {
        guard FileManager.default.fileExists(atPath: url.path) else { return State(nodeIds: [], initialized: nil) }
        return JSONFile.read(State.self, url, logger: logger)
    }

    /// 新写入文件一律标记 initialized，保证补记只在升级后首次启动执行。
    private func write(_ ids: Set<String>) throws {
        try JSONFile.write(State(nodeIds: ids.sorted(), initialized: true), url)
    }

    public func wasOnboarded(_ daemonNodeId: String) -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return !daemonNodeId.isBlank && load().contains(daemonNodeId)
    }

    /// 这台手机是否走完过任何一次 onboarding。
    public func anyOnboarded() -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return !load().isEmpty
    }

    public func markOnboarded(_ daemonNodeId: String) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard !daemonNodeId.isBlank else { return }
        var ids = load()
        guard ids.insert(daemonNodeId).inserted else { return }
        try write(ids)
    }

    /// 升级后首次启动一次性补记当前已配对且非空范围的桌面；文件损坏时按已初始化处理，不补记。
    /// [scopeNonEmpty] 惰性求值，不需补记时不读取范围（以免触发全局范围一次性认领）。
    @discardableResult
    public func initIfAbsent(daemonNodeId: String?, scopeNonEmpty: () -> Bool) throws -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        guard let state = readState(), state.initialized != true else { return false }
        var ids = Set(state.nodeIds)
        var backfill = false
        if let id = daemonNodeId, !id.isBlank, !ids.contains(id), scopeNonEmpty() {
            ids.insert(id)
            backfill = true
        }
        try write(ids)
        return backfill
    }
}

/// 判断是否为已知桌面：走过 onboarding 且该桌面的备份范围仍在。
/// [scopeNonEmpty] 惰性求值，未走过 onboarding 时不读范围以免触发一次性认领。
public func isKnownDesktop(_ store: OnboardedDesktopsStore, daemonNodeId: String, scopeNonEmpty: () -> Bool) -> Bool {
    store.wasOnboarded(daemonNodeId) && scopeNonEmpty()
}

// MARK: - SentinelStore

/// SENT-01：「3 天没连上电脑」哨兵——搭现有任务便车记可达性，不是后台心跳。
public struct SentinelState: Codable, Equatable, Sendable {
    public var lastReachableAt: Int64 = 0
    public var failedAttempts: Int = 0
    public var lastNotifiedAt: Int64 = 0

    public init(lastReachableAt: Int64 = 0, failedAttempts: Int = 0, lastNotifiedAt: Int64 = 0) {
        self.lastReachableAt = lastReachableAt
        self.failedAttempts = failedAttempts
        self.lastNotifiedAt = lastNotifiedAt
    }

    enum CodingKeys: String, CodingKey { case lastReachableAt, failedAttempts, lastNotifiedAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lastReachableAt = try c.value(.lastReachableAt, default: 0)
        failedAttempts = try c.value(.failedAttempts, default: 0)
        lastNotifiedAt = try c.value(.lastNotifiedAt, default: 0)
    }
}

public enum Sentinel {
    public static let thresholdMs: Int64 = 72 * 60 * 60 * 1000
    public static let cooldownMs: Int64 = 72 * 60 * 60 * 1000

    /// 四条全满足才提醒：确认可达过；距今超过 72h；期间有失败尝试；距上次提醒超过 72h。
    public static func shouldNotify(_ s: SentinelState, now: Int64, thresholdMs: Int64 = thresholdMs, cooldownMs: Int64 = cooldownMs) -> Bool {
        guard s.lastReachableAt > 0 else { return false }
        guard now - s.lastReachableAt > thresholdMs else { return false }
        guard s.failedAttempts >= 1 else { return false }
        return now - s.lastNotifiedAt > cooldownMs
    }
}

public final class SentinelStore: @unchecked Sendable {
    public static let fileName = "sentinel.json"
    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    public func load() -> SentinelState {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return JSONFile.read(SentinelState.self, url, logger: logger) ?? SentinelState()
    }

    private func update(_ change: (inout SentinelState) -> Void) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        var s = load()
        change(&s)
        try JSONFile.write(s, url)
    }

    /// 确认可达：记时间、失败计数清零。
    public func recordReachable(now: Int64) throws { try update { $0.lastReachableAt = now; $0.failedAttempts = 0 } }

    /// 一次失败尝试（可达时间不动）。
    public func recordUnreachable() throws { try update { $0.failedAttempts += 1 } }

    public func markNotified(now: Int64) throws { try update { $0.lastNotifiedAt = now } }
}

// MARK: - BackupScopeStore

/// 备份范围（已选相册 + 时间档），按桌面 nodeId 隔离存储。
/// 未配对时读写全局文件 `backup_scope.json`；首台配对桌面会复制认领一次并盖章，后续新桌面不再继承。
public final class BackupScopeStore: @unchecked Sendable {
    public static let legacyName = "backup_scope"
    private let directory: URL
    private let nodeId: String?
    private let logger: CoreLogger

    public init(directory: URL, daemonNodeId: String?, logger: CoreLogger = NoopLogger()) {
        self.directory = directory
        self.nodeId = daemonNodeId.flatMap { $0.isBlank ? nil : $0 }
        self.logger = logger
    }

    public static func fileName(nodeId: String?) -> String {
        guard let id = nodeId, !id.isBlank else { return "\(legacyName).json" }
        return "\(legacyName)-\(id).json"
    }

    public enum Adoption: Equatable, Sendable { case alreadyClaimed, copyThenStamp, stampOnly }

    /// 全局那一份该不该归给当前这台。纯函数。
    public static func decideAdoption(alreadyAdoptedBy: String?, legacyBuckets: [String]?) -> Adoption {
        if let by = alreadyAdoptedBy, !by.isBlank { return .alreadyClaimed }
        guard let buckets = legacyBuckets else { return .stampOnly }
        return buckets.isEmpty ? .stampOnly : .copyThenStamp
    }

    private struct State: Codable {
        var bucketIds: [String]?
        var knownBucketIds: [String]?
        var adoptedBy: String?
        /// 「从今天起」的起点（unix ms）；nil = 全部。
        var sinceMs: Int64?

        enum CodingKeys: String, CodingKey {
            case bucketIds = "bucket_ids", knownBucketIds = "known_bucket_ids", adoptedBy = "adopted_by", sinceMs = "since_ms"
        }
    }

    private var url: URL { directory.appendingPathComponent(Self.fileName(nodeId: nodeId)) }

    private func load(_ url: URL) -> State {
        JSONFile.read(State.self, url, logger: logger) ?? State()
    }

    private func adoptLegacyOnce() throws {
        guard let id = nodeId else { return }
        let legacyURL = directory.appendingPathComponent(Self.fileName(nodeId: nil))
        var legacy = load(legacyURL)
        switch Self.decideAdoption(alreadyAdoptedBy: legacy.adoptedBy, legacyBuckets: legacy.bucketIds) {
        case .alreadyClaimed:
            return
        case .stampOnly:
            break
        case .copyThenStamp:
            // 复制不是移动：全局那份原样留着，判断错了还能追溯。
            try JSONFile.write(State(bucketIds: legacy.bucketIds, knownBucketIds: legacy.knownBucketIds, sinceMs: legacy.sinceMs), url)
        }
        legacy.adoptedBy = id
        try JSONFile.write(legacy, legacyURL)
    }

    private func current() throws -> State {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try adoptLegacyOnce()
        return load(url)
    }

    /// 选中的相册；nil 表示从未保存过范围（引擎将 nil 与空集均视为无范围）。
    public func selectedBucketIds() throws -> Set<String>? {
        try current().bucketIds.map(Set.init)
    }

    /// 最近一次保存范围时可见的全部相册，用于识别新相册（默认不勾）。
    public func knownBucketIds() throws -> Set<String>? {
        try current().knownBucketIds.map(Set.init)
    }

    /// 时间档；nil = 从未保存过范围。保存过但没有 `since_ms` 字段 = 全部。
    public func since() throws -> BackupSince? {
        let s = try current()
        guard s.bucketIds != nil else { return nil }
        return s.sinceMs.map { .since(ms: $0) } ?? .all
    }

    public func saveScope(selected: Set<String>, allCurrent: Set<String>, since: BackupSince = .all) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try adoptLegacyOnce()
        var s = load(url)
        s.bucketIds = selected.sorted()
        s.knownBucketIds = allCurrent.sorted()
        if case .since(let ms) = since { s.sinceMs = ms } else { s.sinceMs = nil }
        try JSONFile.write(s, url)
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
