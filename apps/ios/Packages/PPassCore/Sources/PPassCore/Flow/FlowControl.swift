// 意图层暂停标志、持久化等待原因及最近一次执行租约受阻原因。
import Foundation

/// 全局等待原因（由引擎自动恢复并持久化，rawValue 不可改名）。
public enum WaitReason: String, CaseIterable, Codable, Sendable {
    case notPaired = "NOT_PAIRED"
    case disabled = "DISABLED"
    case wifi = "WIFI"
    case battery = "BATTERY"
    /// 拿不到或被收回执行租约，下次触发再申请。
    case executionBlocked = "EXECUTION_BLOCKED"
    case desktopUnreachable = "DESKTOP_UNREACHABLE"
    case desktopStorageFull = "DESKTOP_STORAGE_FULL"
    case desktopLibraryUnavailable = "DESKTOP_LIBRARY_UNAVAILABLE"
    case desktopStorageError = "DESKTOP_STORAGE_ERROR"
    /// 桌面端内部错误，退避探测重试。
    case desktopInternal = "DESKTOP_INTERNAL"
    /// 手机端版本过旧被桌面拒收，不计失败、不动配对，等用户更新 App。
    case phoneOutdated = "PHONE_OUTDATED"
    /// 桌面端版本过旧，等桌面更新并退避探测。
    case desktopOutdated = "DESKTOP_OUTDATED"
    /// 本轮发生未分类异常，按偶发处理并退避探测重试。
    case unexpectedError = "UNEXPECTED_ERROR"
    /// iCloud 优化存储下原图不在本机且网络拉取失败，不计失败预算，等网络恢复。
    case originalUnavailable = "ORIGINAL_UNAVAILABLE"
    /// 本机空间不足导致临时文件写不下，不计失败预算，整体等待空间释放。
    case localStorageFull = "LOCAL_STORAGE_FULL"
    /// 来源整体不可用（如目录授权失效），整条 Flow 等待重新授权，不推进游标也不写源缺失。
    case sourceUnavailable = "SOURCE_UNAVAILABLE"
}

/// 执行租约受阻的原因（只给 UI 说人话，**不是闸门**）。
public enum LeaseBlockReason: String, Codable, Sendable {
    /// 在跑时被系统收回（后台时间到期）。
    case expired = "EXPIRED"
    /// 这一轮没拿到（App 不在前台、系统不给后台时间）。
    case refused = "REFUSED"
}

/// 意图（暂停标志）与等待原因的持久存储。
public protocol FlowControl: AnyObject, Sendable {
    func paused() -> Bool
    func setPaused(_ paused: Bool)
    func waitReason() -> WaitReason?
    func setWaitReason(_ reason: WaitReason?)
    func leaseBlock() -> LeaseBlockReason?
    func recordLeaseBlock(_ reason: LeaseBlockReason)
    func clearLeaseBlock()
    /// 当前故障的退避探测梯是否已排过（落盘，成功时清除）。
    func retryLadderSpent() -> Bool
    func setRetryLadderSpent(_ spent: Bool)
    /// 「已跳过 N 张…」横幅的确认水位（ms）。
    func missingSourceAckAt() -> Int64
    func setMissingSourceAckAt(_ atMs: Int64)
}

/// [FlowControl] 的文件实现：单个小 JSON，读一次缓存；写盘失败只记日志不崩溃，内存状态照常生效。
public final class FlowControlStore: FlowControl, @unchecked Sendable {
    public static let fileName = "flow-control.json"
    private let url: URL
    private let logger: CoreLogger
    private let clock: @Sendable () -> Int64
    private let lock = NSLock()
    private var cached: State?

    struct State: Codable, Equatable {
        var paused = false
        /// [WaitReason] 的 rawValue；空 = 没在等。
        var waitReason = ""
        /// [LeaseBlockReason] 的 rawValue；空 = 没有受阻。
        var leaseBlocked = ""
        var leaseBlockedAtMs: Int64 = 0
        var missingSourceAckAtMs: Int64 = 0
        var retryLadderSpent = false
        fileprivate var retries: [FlowRetryLeases.Entry]?

        init() {}

        enum CodingKeys: String, CodingKey { case paused, waitReason, leaseBlocked, leaseBlockedAtMs, missingSourceAckAtMs, retryLadderSpent, retries }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            paused = try c.value(.paused, default: false)
            waitReason = try c.value(.waitReason, default: "")
            leaseBlocked = try c.value(.leaseBlocked, default: "")
            leaseBlockedAtMs = try c.value(.leaseBlockedAtMs, default: 0)
            missingSourceAckAtMs = try c.value(.missingSourceAckAtMs, default: 0)
            retries = try c.decodeIfPresent([FlowRetryLeases.Entry].self, forKey: .retries)
            retryLadderSpent = try c.value(.retryLadderSpent, default: false)
        }
    }

    public init(directory: URL, logger: CoreLogger = NoopLogger(), clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
        self.clock = clock
    }

    private func load() -> State {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let s = JSONFile.read(State.self, url, logger: logger) ?? State()
        cached = s
        return s
    }

    private func update(_ change: (inout State) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var next = cached ?? JSONFile.read(State.self, url, logger: logger) ?? State()
        change(&next)
        cached = next
        do {
            try JSONFile.write(next, url)
        } catch {
            logger.log("flow-control: write failed (\(error.localizedDescription)); keeping the in-memory value")
        }
    }

    public func paused() -> Bool { load().paused }

    public func setPaused(_ paused: Bool) { update { $0.paused = paused } }

    public func waitReason() -> WaitReason? { WaitReason(rawValue: load().waitReason) }

    public func setWaitReason(_ reason: WaitReason?) {
        let raw = reason?.rawValue ?? ""
        if load().waitReason != raw { update { $0.waitReason = raw } }
    }

    public func leaseBlock() -> LeaseBlockReason? { LeaseBlockReason(rawValue: load().leaseBlocked) }

    public func recordLeaseBlock(_ reason: LeaseBlockReason) {
        let now = clock()
        // 已经受阻时不覆盖：能说清原因的那条不被随后说不清的冲掉（UI-19 的教训）。
        update { if $0.leaseBlocked.isEmpty { $0.leaseBlocked = reason.rawValue; $0.leaseBlockedAtMs = now } }
    }

    public func clearLeaseBlock() {
        if !load().leaseBlocked.isEmpty { update { $0.leaseBlocked = ""; $0.leaseBlockedAtMs = 0 } }
    }

    public func retryLadderSpent() -> Bool { load().retryLadderSpent }

    public func setRetryLadderSpent(_ spent: Bool) {
        if load().retryLadderSpent != spent { update { $0.retryLadderSpent = spent } }
    }

    public func missingSourceAckAt() -> Int64 { load().missingSourceAckAtMs }

    public func setMissingSourceAckAt(_ atMs: Int64) { update { $0.missingSourceAckAtMs = atMs } }

    fileprivate var retries: [FlowRetryLeases.Entry] {
        get { load().retries ?? [] }
        set { update { $0.retries = newValue.isEmpty ? nil : newValue } }
    }
}

/// 只有桌面明确宣告本次尝试失败时才换 token。暂停、普通网络中断和重启继续用原 token。
/// 复用控制文件，成功或丢弃即移除，断配时只清重提记录，长期遗留的失败记录有界。
public final class FlowRetryLeases: @unchecked Sendable {
    fileprivate struct Entry: Codable, Equatable {
        let pairingId: String
        let sequence: UInt64
        let token: String
        let notBeforeMs: Int64
    }

    private let lock = NSLock()
    private let store: FlowControlStore?
    private var entries: [Entry]
    private let now: @Sendable () -> Int64

    public init(store: FlowControlStore? = nil, now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.store = store
        entries = store?.retries ?? []
        self.now = now
    }

    public func current(pairingId: String, sequence: UInt64, original: String) -> (token: String, delayMs: Int64) {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries.first(where: { $0.pairingId == pairingId && $0.sequence == sequence }) else { return (original, 0) }
        return (entry.token, max(0, entry.notBeforeMs - now()))
    }

    public func failed(_ fetch: FlowFetchRequest, retryAfterMs: Int64?) {
        lock.lock(); defer { lock.unlock() }
        if let index = entries.firstIndex(where: { $0.pairingId == fetch.pairingId && $0.sequence == fetch.queueSequence }) {
            guard entries[index].token == fetch.leaseToken else { return }
            entries.remove(at: index)
        }
        entries.append(Entry(pairingId: fetch.pairingId, sequence: fetch.queueSequence, token: UUID().uuidString,
                             notBeforeMs: now() + (retryAfterMs ?? 0)))
        if entries.count > 1024 { entries.removeFirst() }
        store?.retries = entries
    }

    public func clearAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        store?.retries = []
    }

    public func clear(pairingId: String, sequence: UInt64, token: String) {
        lock.lock(); defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.pairingId == pairingId && $0.sequence == sequence && $0.token == token }) else { return }
        entries.remove(at: index)
        store?.retries = entries
    }
}
