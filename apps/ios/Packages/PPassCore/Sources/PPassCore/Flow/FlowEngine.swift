// 逐张备份引擎（actor 单写者）：只通过协议接口取件、导入、传输与提交。
// 取消语义：Swift 不会在挂起点自动抛取消，故每个端口 await 后均显式 `try Task.checkCancellation()`；
// 取消后的收尾放进不继承取消的非结构化 Task 中等待完成。
import Foundation

public actor FlowEngine {
    // MARK: 注入

    private let store: OrderStore
    private let media: MediaSource
    private let importer: MediaImporter
    private let delivery: ItemDelivery
    private let probe: DesktopProbe
    private let presence: RemotePresence
    private let lease: ExecutionLease
    private let scheduler: WakeScheduler
    private let control: FlowControl
    private let conditions: @Sendable () -> Conditions
    private let inScope: @Sendable (String) -> Bool
    /// 当前配对代号；nil = 未配对。
    private let pairingId: @Sendable () -> String?
    /// #2476：由配对状态与撤配/重配统一排序处签发原配对不可变 `(pairingId, expectedEpoch)` 令牌。
    private let importOwnership: @Sendable (String) -> ImportOwnershipToken?
    private let logger: CoreLogger
    /// 墙钟（审计时间戳）。
    private let clock: @Sendable () -> Int64
    /// 单调时钟（ms），只给进度节流用。
    private let monotonic: @Sendable () -> Int64
    /// 每轮结束后（审计 outbox 冲刷等）。
    private let afterCycle: @Sendable () async -> Void
    private let afterRegularCycle: @Sendable () async -> Void
    /// 单张主图落库 `CONFIRMED` 后的同轮紧跟钩子（#2307：如 iOS Live Photo 配对 `.MOV` 随主流程直传；为 nil 时不触发）。
    private let onOrderConfirmed: (@Sendable (ConfirmedPrimaryItem) async -> Void)?
    /// 桌面宣布了新的配对代号（同一台桌面重新配对）：持久化它。
    private let onPairingIdAdvertised: @Sendable (String) -> Void
    /// 视图变化的出口（UI 投影订阅它）。
    private let onView: @Sendable (EngineView) -> Void
    /// 手选队列（nil 表示未启用）；取件优先于自动备份，不入对账与计数。
    private let picked: PickedStore?
    /// App 当前在前台；手选 itemProvider 仅在进程存活时有效，只在此时传输。
    private let cooldownSleep: @Sendable (Int64) async throws -> Void
    private var cooldownTask: Task<Void, Never>?
    private var cooldownAtMs: Int64?
    private let backgroundRemainingMs: @Sendable () async -> Int64
    private let isForeground: @Sendable () -> Bool
    /// 「自动备份」规则开关；关时只跑手选队列。
    private let autoRuleEnabled: @Sendable () -> Bool
    /// 买断/试用权限门禁；false 时中止并抑制全部写入传输，同时保留用户的开关与备份范围偏好。
    private let writeAllowed: @Sendable () -> Bool
    /// 手选传输收到桌面确认时的回调（参数 `newlyTransferred` 为 true 表示本次真传而非桌面判重已有）。
    private let onPickedConfirmed: (@Sendable (Bool) async -> Void)?
    /// 可注入退避等待（默认走 `taskSleepMs`，单测注入虚拟时间/闸门）。
    private let sleep: @Sendable (Int64) async throws -> Void

    // MARK: 状态（只在 actor 上读写）

    private var status = LoopStatus()
    private var paused: Bool
    private var waitReason: WaitReason?
    private var pending = 0
    private var doneThisRound = 0
    private var desktopHealth: DesktopHealth?
    /// 第一次精确计数已经出来了（在这之前别让 UI 说「照片都存好了」）。
    public private(set) var pendingKnown = false
    /// 每次 order / 意图写入后 +1：UI 投影据此重读账目。
    public private(set) var revision: Int64 = 0

    /// 引擎当前轮次（cycle）的结算原因：与 `generation` / `settledGeneration` 同锁绑定，
    /// 供持续后台任务准确区分切后台打断、只读受限中止、用户暂停与正常完成。
    public enum CycleSettleReason: Equatable, Sendable {
        case none
        case completed
        case backgroundInterrupted
        case entitlementBlocked
        case userPaused
        case disconnected
        case waiting(WaitReason)
    }

    /// 单调递增的引擎轮次状态快照：供持续后台任务准入与撤单原子校验当前轮次是否已提前终态收口。
    public struct CycleSnapshot: Equatable, Sendable {
        public let generation: UInt64
        public let settledGeneration: UInt64
        public let isActive: Bool
        public let settledReason: CycleSettleReason
        /// 当前连续活跃循环（单次 `drain()` 生命周期）的起始代次；
        /// `coalesceTrigger()` 合并触发时仅递增 `generation`，保持 `activeCycleGeneration` 不变。
        public let activeCycleGeneration: UInt64

        /// 供配额归属、显式标记与轻条防抖锁稳识别当前活跃轮次的稳定键。
        public var activeCycleKey: UInt64 {
            if isActive, activeCycleGeneration > 0 { return activeCycleGeneration }
            return generation
        }

        public init(
            generation: UInt64 = 0,
            settledGeneration: UInt64 = 0,
            isActive: Bool = false,
            settledReason: CycleSettleReason = .none,
            activeCycleGeneration: UInt64 = 0
        ) {
            self.generation = generation
            self.settledGeneration = settledGeneration
            self.isActive = isActive
            self.settledReason = settledReason
            self.activeCycleGeneration = activeCycleGeneration
        }
    }

    private final class CycleStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0
        private var activeCycleGeneration: UInt64 = 0
        private var settledGeneration: UInt64 = 0
        private var settledReason: CycleSettleReason = .none
        private var explicitCancelReason: CycleSettleReason?
        private var isActive = false

        func snapshot() -> CycleSnapshot {
            lock.lock(); defer { lock.unlock() }
            return CycleSnapshot(
                generation: generation,
                settledGeneration: settledGeneration,
                isActive: isActive,
                settledReason: settledReason,
                activeCycleGeneration: activeCycleGeneration
            )
        }

        var currentGeneration: UInt64 {
            lock.lock(); defer { lock.unlock() }
            return generation
        }

        func beginCycle() -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            explicitCancelReason = nil
            generation &+= 1
            activeCycleGeneration = generation
            isActive = true
            return generation
        }

        func coalesceTrigger() -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            generation &+= 1
            if activeCycleGeneration == 0 {
                activeCycleGeneration = generation
            }
            isActive = true
            return generation
        }

        func beginCancel(reason: CycleSettleReason) {
            lock.lock(); defer { lock.unlock() }
            explicitCancelReason = reason
            settledReason = reason
            if generation > settledGeneration {
                settledGeneration = generation
            }
        }

        func setExplicitCancelReason(_ reason: CycleSettleReason) {
            lock.lock(); defer { lock.unlock() }
            explicitCancelReason = reason
        }

        func markSettled(upTo gen: UInt64, reason: CycleSettleReason) {
            lock.lock(); defer { lock.unlock() }
            if gen > settledGeneration {
                settledGeneration = gen
                settledReason = reason
            } else if gen == settledGeneration && settledReason == .none {
                settledReason = reason
            }
        }

        func markSettledCurrent(reason: CycleSettleReason, forceOverwrite: Bool = false) {
            lock.lock(); defer { lock.unlock() }
            if generation > settledGeneration {
                settledGeneration = generation
                settledReason = reason
            } else if forceOverwrite || settledReason == .none {
                settledReason = reason
            }
        }

        func markSettledFromCancellation(upTo gen: UInt64) {
            lock.lock(); defer { lock.unlock() }
            let reason = explicitCancelReason ?? .completed
            if gen > settledGeneration {
                settledGeneration = gen
                settledReason = reason
            } else if settledReason == .none || explicitCancelReason != nil {
                settledReason = reason
            }
        }

        func markSettledCurrentFromCancellation() {
            lock.lock(); defer { lock.unlock() }
            let reason = explicitCancelReason ?? .completed
            if generation > settledGeneration {
                settledGeneration = generation
                settledReason = reason
            } else if settledReason == .none || explicitCancelReason != nil {
                settledReason = reason
            }
        }

        func endCycle() {
            lock.lock(); defer { lock.unlock() }
            isActive = false
            activeCycleGeneration = 0
            if generation > settledGeneration {
                settledGeneration = generation
                settledReason = explicitCancelReason ?? .completed
            } else if settledReason == .none {
                settledReason = explicitCancelReason ?? .completed
            }
            explicitCancelReason = nil
        }
    }

    private let cycleBox = CycleStateBox()
    private var activeRunGeneration: UInt64 = 0

    /// 线程安全的当前轮次代次与终态快照（叶锁，不与引擎 actor 互锁）。
    nonisolated public var cycleSnapshot: CycleSnapshot { cycleBox.snapshot() }
    /// 当前是否具备可写执行资格（供持续后台任务原子门控，不与引擎 actor 互锁）。
    nonisolated public var isWriteAllowed: Bool { writeAllowed() }

    private var cycleTask: Task<Void, Never>?
    private var cycleActive = false
    /// 仅在 `probe.probe()` 阶段记录可取消的在途探活任务；进入 `lease.acquire()` 与传输循环后必为 nil。
    private var inFlightProbe: (id: UUID, task: Task<ProbeResult, Never>, interruptedByNetworkChange: Bool)?
    private var pendingTriggers: [TriggerReason] = []
    private var pendingHandoffPickedBatches: Set<UInt64> = []
    private var pendingHasUnconstrainedTrigger = false

    private func clearPendingTriggers() {
        pendingTriggers.removeAll()
        pendingHandoffPickedBatches.removeAll()
        pendingHasUnconstrainedTrigger = false
    }
    /// `stopCycle(_:)` 取消并等待当前循环收敛期间登记的目标等待原因：
    /// 由 `drain()` 退出前原子落地 `enterWait`，消除 `drain()` 与 `stopCycle` 之间的瞬时 `.idle` 窗口，
    /// 并保证并发 `awaitIdle()` 返回时 `view.waitReason` 已经就位。
    private var pendingStopReason: WaitReason?
    private var started = false
    /// 当前正在传的是手选照片（退后台时据此打断本轮）。
    private var processingPicked = false
    /// 单调递增的取原图代次；每次开始取原图（含 importWithRetry 重试）+1，拦截上一轮或上一次尝试迟到的 onFetch Task。
    private var fetchGeneration: UInt64 = 0
    private var activeFetchGeneration: UInt64?
    /// 已在 actor 上处理完毕的 fetchUpdated 回调次数（含被拦截/去重的回调），供并发回归测试做确定性等待。
    internal private(set) var fetchUpdatesProcessed: UInt64 = 0
    /// 本轮已发出逐张事实计数（键同桌面 `audit_item_evidence.outcome`）。
    private var roundOutcomes: [String: Int] = [:]
    /// 本轮因「只传照片」跳过的视频，按 mediaId 去重。
    private var roundVideosDeferred = Set<String>()
    private var lastPublished: EngineView?
    private var lastPublishedAt: Int64 = .min

    static let sourceBatch = 64
    static let retryBatch = 32
    static let countPage = 256
    static let presencePage = 500
    static let progressRefreshMs: Int64 = 1_000
    /// 同轮 `pathFailure` 短退避等待序列（2s / 4s，总额外退避封顶 6s）。
    static let pathFailureRetryDelaysMs: [Int64] = [2_000, 4_000]
    /// 在跑时合并进来的这些触发意味着待办可能变了：当场重算（只读元数据），不等这一轮结束。
    static let recountWhileRunning: Set<TriggerReason> = [.mediaChange, .foregroundMediaChange, .scopeAdded, .appForeground]

    public init(
        store: OrderStore,
        media: MediaSource,
        importer: MediaImporter,
        delivery: ItemDelivery,
        probe: DesktopProbe,
        presence: RemotePresence,
        lease: ExecutionLease,
        scheduler: WakeScheduler,
        control: FlowControl,
        conditions: @escaping @Sendable () -> Conditions,
        inScope: @escaping @Sendable (String) -> Bool,
        pairingId: @escaping @Sendable () -> String?,
        importOwnership: (@Sendable (String) -> ImportOwnershipToken?)? = nil,
        logger: CoreLogger,
        clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        monotonic: @escaping @Sendable () -> Int64 = { Int64(ProcessInfo.processInfo.systemUptime * 1000) },
        afterCycle: @escaping @Sendable () async -> Void,
        afterRegularCycle: @escaping @Sendable () async -> Void = {},
        onOrderConfirmed: (@Sendable (ConfirmedPrimaryItem) async -> Void)? = nil,
        onPairingIdAdvertised: @escaping @Sendable (String) -> Void,
        onView: @escaping @Sendable (EngineView) -> Void = { _ in },
        picked: PickedStore? = nil,
        isForeground: @escaping @Sendable () -> Bool = { true },
        autoRuleEnabled: @escaping @Sendable () -> Bool = { true },
        writeAllowed: @escaping @Sendable () -> Bool = { true },
        onPickedConfirmed: (@Sendable (Bool) async -> Void)? = nil,
        backgroundRemainingMs: @escaping @Sendable () async -> Int64 = { 0 },
        cooldownSleep: (@Sendable (Int64) async throws -> Void)? = nil,
        sleep: (@Sendable (Int64) async throws -> Void)? = nil
    ) {
        self.store = store
        self.media = media
        self.importer = importer
        self.delivery = delivery
        self.probe = probe
        self.presence = presence
        self.lease = lease
        self.scheduler = scheduler
        self.control = control
        self.conditions = conditions
        self.inScope = inScope
        self.pairingId = pairingId
        self.importOwnership = importOwnership ?? { pid in ImportOwnershipToken(pairingId: pid, expectedEpoch: 0) }
        self.logger = logger
        self.clock = clock
        self.monotonic = monotonic
        self.afterCycle = afterCycle
        self.afterRegularCycle = afterRegularCycle
        self.onOrderConfirmed = onOrderConfirmed
        self.onPairingIdAdvertised = onPairingIdAdvertised
        self.onView = onView
        self.picked = picked
        self.isForeground = isForeground
        self.autoRuleEnabled = autoRuleEnabled
        self.writeAllowed = writeAllowed
        self.onPickedConfirmed = onPickedConfirmed
        self.cooldownSleep = cooldownSleep ?? { try await taskSleepMs($0) }
        self.backgroundRemainingMs = backgroundRemainingMs
        self.sleep = sleep ?? taskSleepMs
        paused = control.paused()
        waitReason = control.waitReason()
    }

    private func log(_ message: String) { logger.log(message) }

    // MARK: 视图

    /// UI 与执行租约通知读的唯一视图。暂停压过一切；在跑（含检查阶段）是 RUNNING；有等待原因是 WAITING；否则 IDLE。
    public var view: EngineView {
        let state: GlobalState
        if paused {
            state = .paused
        } else if status.phase != .idle {
            state = .running
        } else if waitReason != nil {
            state = .waiting
        } else {
            state = .idle
        }
        return EngineView(
            state: state,
            waitReason: state == .waiting ? waitReason : nil,
            pending: pending,
            doneThisRound: doneThisRound,
            current: state == .running && status.phase == .running ? status.current : nil,
            fetching: state == .running && status.phase == .running ? status.fetching : nil,
            desktopHealth: desktopHealth,
            processingPicked: state == .running && status.phase == .running && processingPicked
        )
    }

    /// 值变了才发；只有字节进度变了的，每秒最多一次。
    private func publish() {
        let v = view
        guard v != lastPublished else { return }
        let now = monotonic()
        if let last = lastPublished, onlyProgressDiffers(last, v), now - lastPublishedAt < Self.progressRefreshMs { return }
        lastPublished = v
        lastPublishedAt = now
        lease.update(status)
        onView(v)
    }

    private func onlyProgressDiffers(_ a: EngineView, _ b: EngineView) -> Bool {
        if a.current?.bytesSent == 0, (b.current?.bytesSent ?? 0) > 0 { return false }
        if let current = b.current, current.totalBytes > 0, current.bytesSent >= current.totalBytes,
           (a.current?.bytesSent ?? 0) < current.totalBytes { return false }
        var a2 = a, b2 = b
        a2.current?.bytesSent = 0
        b2.current?.bytesSent = 0
        a2.fetching?.fraction = nil
        b2.fetching?.fraction = nil
        return a2 == b2 && (a.current?.bytesSent != b.current?.bytesSent || a.fetching?.fraction != b.fetching?.fraction)
    }

    private func setStatus(_ s: LoopStatus) {
        status = s
        publish()
    }

    private func bump() {
        revision += 1
    }

    private func setWait(_ reason: WaitReason?) {
        control.setWaitReason(reason)
        waitReason = reason
        paused = control.paused()
        publish()
    }

    private func setPausedFlag(_ value: Bool) {
        control.setPaused(value)
        paused = value
        if pendingKnown { syncBacklog() }
        publish()
    }

    private func setPending(_ n: Int, publishNow: Bool = true) {
        pending = max(0, n)
        pendingKnown = true
        syncBacklog()
        if publishNow { publish() }
    }

    private func syncBacklog() {
        scheduler.setBacklog(pending > 0 && !paused)
    }

    deinit { cooldownTask?.cancel() }

    private func clearCooldownWake() {
        cooldownTask?.cancel()
        cooldownTask = nil
        cooldownAtMs = nil
        scheduler.setCooldownWake(nil)
    }

    /// 订单是唯一真值；唤醒计划只记最近一拍。已到期却没传走的订单交给原有条件/故障唤醒，不立即自触发。
    public func syncCooldownWake() {
        guard !control.paused(), writeAllowed(), autoRuleEnabled(), let owner = pairingId() else {
            return clearCooldownWake()
        }
        let now = clock()
        let next: Int64?
        do {
            next = try store.currentInStates([.pending]).lazy.filter {
                $0.tracksChangingSource && $0.nextRetryAtMs > now && self.inScope($0.bucketId)
            }.map(\.nextRetryAtMs).min()
        } catch {
            log("cooldown: failed to read pending deadlines (\(type(of: error)))")
            return
        }
        guard let next else { return clearCooldownWake() }
        scheduler.setCooldownWake(next)
        if cooldownAtMs == next && (cooldownTask != nil) == isForeground() { return }
        cooldownTask?.cancel()
        cooldownAtMs = next
        cooldownTask = nil
        guard isForeground() else { return }
        cooldownTask = Task { [weak self, cooldownSleep] in
            do { try await cooldownSleep(next - now) } catch { return }
            await self?.cooldownElapsed(next, owner: owner)
        }
    }

    private func cooldownElapsed(_ deadline: Int64, owner: String) async {
        guard !Task.isCancelled, cooldownAtMs == deadline else { return }
        cooldownTask = nil
        guard isForeground(), pairingId() == owner, autoRuleEnabled(), writeAllowed(), !control.paused(), clock() >= deadline else {
            return syncCooldownWake()
        }
        await trigger(.foregroundMediaChange)
    }

    private func globalState() -> GlobalState {
        if control.paused() { return .paused }
        if cycleActive { return .running }
        if control.waitReason() != nil { return .waiting }
        return .idle
    }

    // MARK: 审计

    /// 一条审计事实。`round_id` 取当前未闭合轮次（不在轮次内则为 nil）。
    private func audit(_ kind: String, _ payload: [String: String], roundId: String?? = .none) -> AuditRecord {
        let rid: String?
        switch roundId {
        case .none: rid = (try? store.openRoundId()) ?? nil
        case let .some(explicit): rid = explicit
        }
        return AuditRecord(eventId: UUID().uuidString.lowercased(), kind: kind, roundId: rid, occurredAtMs: clock(), payload: payload)
    }

    /// 逐张审计附带 `itemRef`（`media:<id>`）。
    private func itemAudit(_ kind: String, _ mediaId: String, _ payload: [String: String]) -> AuditRecord {
        audit(kind, payload.merging(["itemRef": "media:\(mediaId)"]) { a, _ in a })
    }

    /// 写入 outbox 后再计入本轮自报计数，避免转换失败时多算。
    private func countOutcome(_ record: AuditRecord) {
        let outcome: String?
        switch record.kind {
        case AuditKinds.itemConfirmed: outcome = "confirmed"
        case AuditKinds.itemSourceMissing: outcome = "source_missing"
        case AuditKinds.itemAttention: outcome = "failed"
        case AuditKinds.reconciliationResolved: outcome = record.payload["disposition"] == "UNRECOVERABLE" ? nil : "remote_missing"
        default: outcome = nil
        }
        if let outcome { roundOutcomes[outcome, default: 0] += 1 }
    }

    private func finishedAudit(_ roundId: String, _ counts: [String: String]) -> AuditRecord {
        AuditRecord(eventId: UUID().uuidString.lowercased(), kind: AuditKinds.roundFinished, roundId: roundId, occurredAtMs: clock(), payload: counts)
    }

    // MARK: 命令

    /// 进程启动：中断的那张保持「传输中」（下一轮遗留续传），这里只算一次待办。只跑一次。
    public func start() async {
        if started { return }
        started = true
        syncCooldownWake()
        // 替被杀进程留下的未闭合轮补记终态（不带计数，由桌面按证据重算）。
        if let abandoned = (try? store.openRoundId()) ?? nil {
            log("round \(abandoned): closing the round a killed process left open")
            do { try store.closeRound(finishedAudit(abandoned, [:])) } catch { log("round \(abandoned): close failed (\(error))") }
        }
        await refreshPending()
        bump()
    }

    /// 触发唯一入口（在跑时合并）；暂停中只记意图并重算待办。返回 true 表示新起了循环。
    @discardableResult
    public func trigger(_ reason: TriggerReason) async -> Bool {
        await triggerAndCaptureGeneration(reason).started
    }

    /// 触发并同步捕获对应轮次代次；阻塞/暂停未入队时返回 nil，供持续后台任务原子准入校验。
    public func triggerCapturingCycle(_ reason: TriggerReason) async -> UInt64? {
        await triggerAndCaptureGeneration(reason).generation
    }

    private func triggerAndCaptureGeneration(_ reason: TriggerReason) async -> (started: Bool, generation: UInt64?) {
        if reason == .scopeAdded {
            do { try markScanDirty() } catch { log("trigger \(reason): mark scan dirty failed (\(error))") }
        }
        guard writeAllowed() else {
            log("trigger \(reason.rawValue): blocked by entitlement read-only mode (prefs preserved)")
            await suspendForReadOnlyEntitlement()
            return (false, nil)
        }
        if control.paused() {
            log("trigger \(reason.rawValue): paused by user, only intent recorded")
            await refreshPending()
            return (false, nil)
        }
        if !pendingTriggers.contains(reason) { pendingTriggers.append(reason) }
        pendingHasUnconstrainedTrigger = true
        pendingHandoffPickedBatches.removeAll()
        if cycleActive {
            let gen = cycleBox.coalesceTrigger()
            log("trigger \(reason.rawValue) coalesced into the running cycle")
            if Self.recountWhileRunning.contains(reason) { await refreshPending() }
            return (false, gen)
        }
        let gen = startCycle()
        return (true, gen)
    }

    /// 仅针对明确归属的手选批次代次补发接力触发；进入 actor 后复核任务未取消、有效窗口与所属轮次/批次仍匹配，否则直接拒绝。
    @discardableResult
    public func triggerPickedHandoff(
        forBatchGeneration expectedBatchGeneration: UInt64,
        expectedSettledCycleGeneration: UInt64? = nil,
        isHandoffStillValid: (@Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard !Task.isCancelled else {
            log("trigger picked handoff: ignored cancelled handoff task (batch=\(expectedBatchGeneration))")
            return false
        }
        if let isHandoffStillValid, !isHandoffStillValid() {
            log("trigger picked handoff: ignored closed handoff session (batch=\(expectedBatchGeneration))")
            return false
        }
        guard lease.hasExecutionTime, isForeground() || lease.allowsPickedInBackground else {
            log("trigger picked handoff: ignored without active execution window (batch=\(expectedBatchGeneration))")
            return false
        }
        if let expectedSettledCycleGeneration {
            let snap = cycleBox.snapshot()
            guard snap.generation == expectedSettledCycleGeneration,
                  snap.settledGeneration == expectedSettledCycleGeneration,
                  snap.settledReason == .backgroundInterrupted || snap.settledReason == .waiting(.executionBlocked) else {
                log("trigger picked handoff: ignored superseded settled cycle (expected=\(expectedSettledCycleGeneration) current=\(snap.generation) settled=\(snap.settledGeneration) reason=\(snap.settledReason))")
                return false
            }
        }
        guard expectedBatchGeneration > 0,
              let picked,
              picked.hasOpen(inBatchGeneration: expectedBatchGeneration) else {
            log("trigger picked handoff: ignored for superseded or closed batch (\(expectedBatchGeneration))")
            return false
        }
        guard writeAllowed() else {
            log("trigger picked handoff: blocked by entitlement read-only mode (prefs preserved)")
            await suspendForReadOnlyEntitlement()
            return false
        }
        if control.paused() {
            log("trigger picked handoff: paused by user, only intent recorded")
            await refreshPending()
            return false
        }
        if !pendingTriggers.contains(.pickedAdded) { pendingTriggers.append(.pickedAdded) }
        if !pendingHasUnconstrainedTrigger {
            pendingHandoffPickedBatches.insert(expectedBatchGeneration)
        }
        if cycleActive {
            _ = cycleBox.coalesceTrigger()
            log("trigger pickedAdded (batch=\(expectedBatchGeneration)) coalesced into the running cycle")
            return true
        }
        _ = startCycle()
        return true
    }

    /// 持续后台任务从 `.waiting(.executionBlocked)` 接力继续自动轮次：在 actor 内复核未取消、执行窗与等待原因仍匹配再登记。
    @discardableResult
    public func triggerContinuedHandoff(
        expectedSettledCycleGeneration: UInt64? = nil,
        isHandoffStillValid: (@Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard !Task.isCancelled else {
            log("trigger continued handoff: ignored cancelled handoff task")
            return false
        }
        if let isHandoffStillValid, !isHandoffStillValid() {
            log("trigger continued handoff: ignored closed handoff session")
            return false
        }
        guard lease.hasExecutionTime else {
            log("trigger continued handoff: ignored without active execution window")
            return false
        }
        guard waitReason == .executionBlocked else {
            log("trigger continued handoff: ignored when not waiting on executionBlocked")
            return false
        }
        if let expectedSettledCycleGeneration {
            let snap = cycleBox.snapshot()
            guard snap.generation == expectedSettledCycleGeneration,
                  snap.settledGeneration == expectedSettledCycleGeneration,
                  snap.settledReason == .waiting(.executionBlocked) else {
                log("trigger continued handoff: ignored superseded settled cycle (expected=\(expectedSettledCycleGeneration) current=\(snap.generation) settled=\(snap.settledGeneration) reason=\(snap.settledReason))")
                return false
            }
        }
        return await triggerAndCaptureGeneration(.userContinue).generation != nil
    }

    @discardableResult
    private func startCycle() -> UInt64 {
        pendingStopReason = nil
        cycleActive = true
        let gen = cycleBox.beginCycle()
        cycleTask = Task { await self.drain() }
        return gen
    }

    private func cancelAndJoinCycle() async {
        guard let task = cycleTask else { return }
        task.cancel()
        await task.value
    }

    /// 测试与关停用：等当前这一轮（含合并进来的触发）跑完。
    public func awaitIdle() async {
        while let task = cycleTask {
            await task.value
            if cycleTask == nil || !cycleActive { break }
        }
    }

    /// 暂停在备份中或已登记冷却唤醒时有效：写暂停标志 → 退出循环（传输端口同步发 `flow.suspend`）→ 释放租约。
    @discardableResult
    public func pause() async -> Bool {
        guard globalState() == .running || (cooldownAtMs != nil && !control.paused()) else {
            log("pause ignored: not running (\(globalState().rawValue))")
            return false
        }
        // 先记下被打断的轮次以便挂入暂停决策审计。
        let interrupted = (try? store.openRoundId()) ?? nil
        cycleBox.beginCancel(reason: .userPaused)
        setPausedFlag(true)
        clearCooldownWake()
        clearPendingTriggers()
        pendingStopReason = nil
        await cancelAndJoinCycle()
        do { try store.appendAudit(audit(AuditKinds.roundControlled, ["action": "pause"], roundId: .some(interrupted))) } catch { log("pause: audit failed (\(error))") }
        setStatus(LoopStatus(phase: .idle))
        bump()
        return true
    }

    /// 断开：停掉当前这一轮并清空待触发，回到空闲。不动暂停意图（flowControl 在断开清单里是 keep）。
    public func stopForDisconnect() async {
        clearCooldownWake()
        defer { clearCooldownWake() }
        cycleBox.beginCancel(reason: .disconnected)
        clearPendingTriggers()
        pendingStopReason = nil
        await cancelAndJoinCycle()
        control.setWaitReason(nil)
        waitReason = nil
        paused = control.paused()
        status = LoopStatus(phase: .idle)
        publish()
        bump()
    }

    /// 试用到期 / 账本只读时中止当前轮次并抑制后台唤醒，但绝不改写用户的自动备份、暂停偏好或 `hasBacklog` 磁盘事实；
    /// 若暂停 join 期间已恢复可写（如用户激活 7 天宽限）且收到新触发，立即续起新循环避免触发遗留在空转队列。
    public func suspendForReadOnlyEntitlement() async {
        clearCooldownWake()
        cycleBox.beginCancel(reason: .entitlementBlocked)
        clearPendingTriggers()
        pendingStopReason = nil
        await cancelAndJoinCycle()
        // 若 await 期间已有新循环被 trigger() 拉起，保持新循环状态不予覆盖。
        guard !cycleActive else { return }
        control.setWaitReason(nil)
        waitReason = nil
        paused = control.paused()
        status = LoopStatus(phase: .idle)
        if writeAllowed() {
            if !control.paused() && !pendingTriggers.isEmpty {
                log("suspendForReadOnlyEntitlement: entitlement restored while stopping; resuming pending triggers \(pendingTriggers.map(\.rawValue))")
                startCycle()
            }
        } else {
            clearPendingTriggers()
            cycleBox.markSettledCurrent(reason: .entitlementBlocked, forceOverwrite: true)
        }
        publish()
        bump()
    }

    /// 继续只在「已暂停」有效；回到入口（续传 + 对账：暂停期间只改了意图，待办现算）。
    @discardableResult
    public func resume() async -> Bool {
        await resumeCapturingCycle() != nil
    }

    /// 继续并在同一 actor 轮次捕获本轮分配的代次；未处于暂停态或受只读门禁拦截时返回 nil。
    public func resumeCapturingCycle() async -> UInt64? {
        guard writeAllowed() else {
            log("resume ignored: entitlement read-only")
            return nil
        }
        guard control.paused() else {
            log("resume ignored: not paused")
            return nil
        }
        setPausedFlag(false)
        setWait(nil)
        do { try store.appendAudit(audit(AuditKinds.roundControlled, ["action": "continue"])) } catch { log("resume: audit failed (\(error))") }
        bump()
        return await triggerAndCaptureGeneration(.userContinue).generation
    }

    /// 「取消剩余 N 张」弹窗那一刻的边界 + 张数：与计数是**同一个差集**。
    public func remainingSnapshot() async throws -> RemainingSnapshot {
        let targets = try await todoTargets()
        setPending(targets.count)
        return RemainingSnapshot(count: targets.count, takenAtMs: clock(), targets: targets)
    }

    /// X-01：「取消剩余 N 张」，只在「已暂停」与「等待中」有效（X-10：等待中也可用，跟 Android 现行实现）。
    /// 一个事务把 [snapshot] 里的照片写进跳过名单、在途 order 改用户跳过；在飞的那张请桌面丢掉半截；清除暂停 → 空闲。
    /// 返回写进跳过名单的张数；不在允许的状态时返回 nil。
    public func cancelRemaining(_ snapshot: RemainingSnapshot) async throws -> Int? {
        let state = globalState()
        guard state == .paused || state == .waiting else {
            log("cancel ignored: state is \(state.rawValue)")
            return nil
        }
        clearPendingTriggers()
        pendingStopReason = nil
        cycleBox.beginCancel(reason: .completed)
        await cancelAndJoinCycle()
        let boundary = Set(snapshot.targets.map { MediaOrder.key($0.mediaId) })
        let inFlight = try store.currentInStates([.transferring]).filter { boundary.contains(MediaOrder.key($0.mediaId)) }
        defer { syncCooldownWake() }
        let result = try store.cancelRemaining(snapshot.targets, audit: audit(AuditKinds.roundControlled, ["action": "cancel", "skipped": "\(snapshot.count)"]))
        for order in inFlight { await delivery.discardPartial(orderId: order.id, pairingId: order.pairingId) }
        log("cancel: \(result.written) photos skipped (\(result.ordersSkipped) orders, \(result.untouched) settled since the dialog)")
        setPausedFlag(false)
        setWait(nil)
        setStatus(LoopStatus(phase: .idle))
        await refreshPending()
        bump()
        await afterCycle()
        await afterRegularCycle()
        return result.written
    }

    /// 「已跳过的照片 · 点击恢复」：清空跳过名单并把扫描置脏；暂停中只改意图，继续之后接上。返回恢复了几张。
    @discardableResult
    public func restoreSkipped() async throws -> Int {
        let restored = try store.restoreSkipped(audit: audit(AuditKinds.roundControlled, ["action": "restore"]))
        log("restore: \(restored) photos removed from the skip list; the reconcile scan will pick them up")
        bump()
        if restored > 0 && !control.paused() { await trigger(.restoreSkipped) } else { await refreshPending() }
        return restored
    }

    /// 用户点「重试」：当前 FAILED 改回待传输（不受兜底次数上限），然后叫醒循环。
    @discardableResult
    public func retryFailed() async throws -> Int {
        try await retryFailedCapturingCycle().retried
    }

    private struct OpenLedger: Equatable {
        let pair: String
        struct Entry: Equatable {
            let order: Order
            let clip: CompanionOrder?
        }
        var entries: [Entry] = []
    }
    private var syncCache: (ledger: OpenLedger, items: [SyncItem])?
    private var syncRevision: UInt64 = 0

    /// 首页和明细共用过滤结果。媒体/范围变更主动失效；纯进度不重新查询相册。
    public func withSyncCounts(_ base: OrderCounts, refreshMedia: Bool) async throws -> OrderCounts {
        let items = try await syncItems(refreshMedia: refreshMedia)
        var states = base.byState
        for state in OrderState.open { states[state] = 0 }
        for item in items {
            let state: OrderState = item.failed ? .failed : (item.uploadingCompanion ? .transferring : .pending)
            states[state, default: 0] += 1
        }
        var result = OrderCounts(byState: states, confirmed: base.confirmed, lastSuccessAt: base.lastSuccessAt,
                                 missingSourceUnacknowledged: base.missingSourceUnacknowledged,
                                 missingSourceAcknowledged: base.missingSourceAcknowledged,
                                 waitingForStability: Int64(items.filter { $0.failed && $0.lastError == .waitingForStability }.count))
        result.syncSnapshot = items
        return result
    }

    public func syncItems(refreshMedia: Bool = true) async throws -> [SyncItem] {
        try Task.checkCancellation()
        // 自动规则关闭时执行轮只处理手选，自动订单及其伴随视频均不应暴露可重试入口。
        guard autoRuleEnabled(), let pair = pairingId() else {
            syncRevision &+= 1
            syncCache = nil
            return []
        }
        var ledger = OpenLedger(pair: pair)
        for order in try store.currentInStates(OrderState.open) where order.pairingId == pair && inScope(order.bucketId) {
            ledger.entries.append(.init(order: order, clip: nil))
        }
        for clip in try store.companionOrders(inStates: CompanionOrderState.open) where clip.pairingId == pair {
            guard let order = try store.currentForMedia(clip.mediaId), order.pairingId == pair,
                  order.state == .confirmed, order.contentHash == clip.primaryHash, inScope(order.bucketId) else { continue }
            ledger.entries.append(.init(order: order, clip: clip))
        }
        if !refreshMedia, let cache = syncCache, cache.ledger == ledger { return cache.items }
        syncRevision &+= 1
        let revision = syncRevision
        syncCache = nil
        var items: [SyncItem] = []
        for entry in ledger.entries {
            if let item = try await syncItem(entry.order, clip: entry.clip) { items.append(item) }
        }
        guard autoRuleEnabled(), pairingId() == pair else { return [] }
        if revision == syncRevision { syncCache = (ledger, items) }
        return items
    }

    private func syncItem(_ order: Order, clip: CompanionOrder?) async throws -> SyncItem? {
        try Task.checkCancellation()
        // 读取元数据会打开目录授权；已从范围移除的来源绝不访问。只隔离来源失效，其他错误原样抛出。
        guard inScope(order.bucketId) else { return nil }
        let details: MediaDetails?
        do {
            guard let actual = try await media.lookup(order.mediaId), inScope(actual.snapshot.bucketId),
                  MediaOrder.same(actual.snapshot.sourceVersion, order.sourceVersion) || (clip == nil && order.tracksChangingSource) else { return nil }
            details = actual
        } catch is SourceUnavailable {
            details = nil
        }
        try Task.checkCancellation()
        guard inScope(order.bucketId), let current = try store.currentForMedia(order.mediaId), current.id == order.id,
              current.state == order.state else { return nil }
        if let clip, try store.companionOrder(clip.id)?.state != clip.state { return nil }
        // 正在封片的同一订单跟踪内容变化。按钮绑定展示时的真实版本，旧按钮不跟随变化。
        let id = SyncItem.ID(orderId: order.id, companionId: clip?.id, pairingId: order.pairingId,
                             version: details?.snapshot.sourceVersion ?? order.sourceVersion)
        guard let details else {
            // 无法复核当前版本：明确标成暂不可用，不把旧版失败算成可重试的新失败。
            return SyncItem(id: id, mediaId: order.mediaId, fileName: clip == nil ? order.fileName : clip?.fileName,
                            sizeBytes: nil, failed: false, lastError: nil, sourceUnavailable: true)
        }
        if let clip {
            // 配对视频与静图不是同一文件；没有视频元数据时绝不用静图尺寸。
            return SyncItem(id: id, mediaId: order.mediaId, fileName: clip.fileName, sizeBytes: nil,
                            failed: clip.state == .failed, lastError: clip.lastError, uploadingCompanion: clip.state == .uploading)
        }
        return SyncItem(id: id, mediaId: order.mediaId, fileName: order.fileName ?? syncFileName(details.fileName),
                        sizeBytes: details.sizeBytes > 0 ? details.sizeBytes : nil,
                        failed: order.state == .failed, lastError: order.lastError)
    }

    public func retrySyncItem(_ id: SyncItem.ID) async throws -> (accepted: Bool, generation: UInt64?) {
        try Task.checkCancellation()
        guard autoRuleEnabled(), pairingId() == id.pairingId, let order = try store.get(id.orderId), order.pairingId == id.pairingId,
              inScope(order.bucketId) else { return (false, nil) }
        guard MediaOrder.same(order.sourceVersion, id.version) || (id.companionId == nil && order.tracksChangingSource) else {
            return (false, nil)
        }
        let details = try await media.lookup(order.mediaId)
        try Task.checkCancellation()
        // 写入仍精确匹配读取前的账本版本；受理后由 processExisting 沿主线刷新变化中的来源。
        let ledgerID = SyncItem.ID(orderId: order.id, companionId: id.companionId, pairingId: order.pairingId, version: order.sourceVersion)
        guard let details, inScope(order.bucketId), inScope(details.snapshot.bucketId),
              MediaOrder.same(details.snapshot.sourceVersion, id.version),
              writeAllowed(), autoRuleEnabled(), pairingId() == id.pairingId,
              try store.retrySyncItem(ledgerID, audit: audit(AuditKinds.roundControlled, ["action": "retry"])) else {
            return (false, nil)
        }
        bump()
        guard id.companionId == nil else { return (true, nil) }
        // .retryFailed 会启动整轮兜底对账，把其他未到上限的失败项也重试。
        return (true, await triggerAndCaptureGeneration(.retrySingle).generation)
    }

    /// 用户点「重试」并同步捕获对应触发代次，供持续后台任务原子校验短轮次是否已提前结束。
    public func retryFailedCapturingCycle() async throws -> (retried: Int, cycleGeneration: UInt64?) {
        let n = try store.retryFailed(audit: audit(AuditKinds.roundControlled, ["action": "retry"]))
        bump()
        let gen = await triggerAndCaptureGeneration(.retryFailed).generation
        return (n, gen)
    }

    /// 执行窗口到期通知：因 iOS 租约是多窗口并集且信号异步到达，在此按实时租约决定停不停；
    /// 停循环期间若执行时间恢复且仍有待办触发，立即重启。
    public func onLeaseExpired() async {
        guard !lease.hasExecutionTime else {
            log("execution window closed, another one is still open: the loop keeps running")
            return
        }
        control.recordLeaseBlock(.expired)
        log("execution lease expired: stopping the loop; the next trigger may request it again")
        await stopCycle(.executionBlocked)
        if lease.hasExecutionTime, !pendingTriggers.isEmpty, !cycleActive {
            log("execution time came back while stopping: running \(pendingTriggers.map(\.rawValue)) again")
            startCycle()
        }
    }

    /// App 回到前台：一次触发（含对账）。
    public func onAppForeground() async {
        await trigger(.appForeground)
    }

    /// 前台心跳确认桌面可达时，仅在等待桌面不可达/不健康或版本不兼容时唤醒循环。
    public func onDesktopReachable() async {
        guard let waiting = control.waitReason() else { return }
        let wake: Bool
        switch waiting {
        case .desktopUnreachable: wake = true
        case .desktopStorageFull, .desktopLibraryUnavailable, .desktopStorageError: wake = waitReasonOf(desktopHealth) != nil
        // iCloud 拉取依赖互联网而非桌面；版本兼容由心跳校验通过放行。
        case .phoneOutdated, .desktopOutdated: wake = true
        // 健康探针无法反映 internal 错误，交由退避探测处理。
        case .notPaired, .disabled, .wifi, .battery, .executionBlocked, .unexpectedError, .originalUnavailable, .localStorageFull,
             .desktopInternal: wake = false
        // 桌面可达无法恢复目录授权，等用户回前台重新授权。
        case .sourceUnavailable: wake = false
        }
        guard wake else { return }
        log("desktop reachable (foreground heartbeat) while waiting for \(waiting.rawValue): waking the loop")
        await trigger(.desktopReachable)
    }

    /// 网络变化：正在跑且仅 Wi‑Fi 已不满足 → 停循环、登记约束唤醒；否则当作一次触发。
    /// 若当前正阻塞在旧连接的 `probe.probe()` 上，入队 `.networkChange` 并立即取消在途探活以在新网络重探。
    public func onNetworkChanged() async {
        if cycleActive, waitReasonOf(conditions(), userPresent: false) == .wifi {
            log("network changed: WIFI no longer satisfied, stopping the loop")
            await stopCycle(.wifi)
            return
        }
        let started = await trigger(.networkChange)
        if !started, var activeProbe = inFlightProbe {
            log("network changed while probe is in flight: cancelling stale probe to re-probe on the new path")
            activeProbe.interruptedByNetworkChange = true
            inFlightProbe = activeProbe
            activeProbe.task.cancel()
        }
    }

    /// 无任何可用网络时立即将当前在飞项判为路径失败并停循环。
    public func onNetworkLost() async {
        guard cycleActive else { return }
        log("network lost: path failure for the in-flight item; waiting for the network to come back")
        await stopCycle(.desktopUnreachable)
    }

    public func acknowledgeAudit(_ eventIds: Set<String>) {
        do { try store.acknowledgeAudit(eventIds) } catch { log("acknowledge audit failed (\(error))") }
    }

    public func acknowledgeMissingSource() {
        control.setMissingSourceAckAt(clock())
        bump()
    }

    private func stopCycle(_ reason: WaitReason) async {
        clearPendingTriggers()
        guard cycleTask != nil else {
            pendingStopReason = nil
            enterWait(reason)
            return
        }
        pendingStopReason = reason
        cycleBox.setExplicitCancelReason(.waiting(reason))
        await cancelAndJoinCycle()
        if let remaining = pendingStopReason {
            pendingStopReason = nil
            enterWait(remaining)
        }
    }

    // MARK: 等待与唤醒

    /// 进入「等待中」后登记唤醒——所有进入等待的路径都只经过这里，唤醒种类只由 [wakePlanOf] 决定。
    private func registerWake(_ reason: WaitReason) {
        switch wakePlanOf(reason) {
        case .awaitsUser:
            log("waiting for \(reason.rawValue): needs the user, no wake registered")
        case let .whenConditionsMet(r):
            scheduler.scheduleWhenConditionsMet(r)
        case .retryProbes:
            if control.retryLadderSpent() {
                // 这次故障已排过一组探测，避免开始传输后出错导致无界重排。
                log("waiting for \(reason.rawValue): retry probes already used for this outage")
            } else {
                scheduler.scheduleUnreachableProbes()
                control.setRetryLadderSpent(true)
                log("waiting for \(reason.rawValue): retry probes registered (4 probes after 10/20/40/80 min)")
            }
        }
    }

    /// 本次故障结束：清除退避已用标记并取消未跑探测。
    private func recovered(_ why: String) {
        guard control.retryLadderSpent() else { return }
        control.setRetryLadderSpent(false)
        scheduler.cancelUnreachableProbes()
        log("recovered (\(why)): retry probes reset and the remaining ones cancelled")
    }

    private func enterWait(_ reason: WaitReason) {
        control.setWaitReason(reason)
        waitReason = reason
        paused = control.paused()
        status = LoopStatus(phase: .idle, waitReason: reason)
        cycleBox.markSettled(upTo: activeRunGeneration, reason: .waiting(reason))
        publish()
        registerWake(reason)
    }

    /// 一轮的检查 / 传输结束。[wait] 非 nil = 进「等待中」。
    private func settle(_ wait: WaitReason?) {
        if pendingStopReason != nil { return }
        if let wait {
            enterWait(wait)
        } else {
            control.setWaitReason(nil)
            waitReason = nil
            paused = control.paused()
            let reason: CycleSettleReason
            if !writeAllowed() {
                reason = .entitlementBlocked
            } else if paused {
                reason = .userPaused
            } else if !isForeground() && !lease.allowsPickedInBackground && picked?.hasOpen() == true {
                reason = .backgroundInterrupted
            } else {
                reason = .completed
            }
            status = LoopStatus(phase: .idle)
            cycleBox.markSettled(upTo: activeRunGeneration, reason: reason)
            publish()
        }
    }

    // MARK: 一轮

    private func drain() async {
        while true {
            var regular = false
            while !pendingTriggers.isEmpty && !Task.isCancelled {
                let reasons = pendingTriggers
                // 合并触发时只要有正常轮次，仍照常补传；纯单条重试只做必要收尾。
                regular = regular || reasons.contains { $0 != .retrySingle }
                let restrictedPickedBatches: Set<UInt64>? =
                    (!pendingHasUnconstrainedTrigger && !pendingHandoffPickedBatches.isEmpty)
                    ? pendingHandoffPickedBatches
                    : nil
                clearPendingTriggers()
                activeRunGeneration = cycleBox.currentGeneration
                do {
                    try await runCycle(reasons, restrictedPickedBatches: restrictedPickedBatches)
                } catch is CancellationError {
                    cycleBox.markSettledFromCancellation(upTo: activeRunGeneration)
                    break
                } catch {
                    if Task.isCancelled {
                        cycleBox.markSettledFromCancellation(upTo: activeRunGeneration)
                        break
                    }
                    // 一轮失败（例如本地数据库写入抛错）不能让引擎死掉：进「等待中」（原因可见）并按退避登记唤醒。
                    log("cycle \(reasons.map(\.rawValue)) failed: \(type(of: error)): \(error)")
                    settle(.unexpectedError)
                }
            }
            if status.phase != .idle && pendingStopReason == nil {
                if Task.isCancelled {
                    cycleBox.markSettledCurrentFromCancellation()
                } else {
                    let idleReason: CycleSettleReason = !writeAllowed() ? .entitlementBlocked : .completed
                    cycleBox.markSettled(upTo: activeRunGeneration, reason: idleReason)
                }
                setStatus(LoopStatus(phase: .idle, waitReason: status.waitReason))
            }
            // 非结构化 Task 不继承取消，保证收尾完成；再检查期间新到达的触发以免丢失。
            await Task { [regular] in
                await self.refreshPending()
                await self.afterCycle()
                if regular { await self.afterRegularCycle() }
            }.value
            if pendingTriggers.isEmpty || Task.isCancelled { break }
            log("triggers \(pendingTriggers.map(\.rawValue)) arrived while the cycle was finishing; running again")
        }
        if let stopReason = pendingStopReason {
            cycleBox.markSettledCurrent(reason: .waiting(stopReason), forceOverwrite: true)
            pendingStopReason = nil
            enterWait(stopReason)
        }
        cycleActive = false
        cycleTask = nil
        cycleBox.endCycle()
    }

    private func runCycle(_ reasons: [TriggerReason], restrictedPickedBatches: Set<UInt64>? = nil) async throws {
        defer {
            media.invalidateFolderScan()
            syncCooldownWake()
        }
        let userPresent = reasons.contains { $0.userPresent }
            || (reasons.contains(.networkChange) && (isForeground() || lease.allowsPickedInBackground))
        let reconcile = reasons.contains { $0.reconcile }
        let names = reasons.map(\.rawValue)
        setStatus(LoopStatus(phase: .checking))
        if control.paused() { return settle(nil) }
        guard writeAllowed() else {
            log("cycle \(names): stopped by entitlement read-only mode")
            return settle(nil)
        }
        guard pairingId() != nil else { return settle(.notPaired) }

        // ---- 入口：不持有执行租约，只读元数据 ----
        // 手选不依赖照片权限：仅因手选触发或照片库不可用时跳过 PhotoKit 准备，只传手选。
        let isRestrictedPickedHandoff = (restrictedPickedBatches?.isEmpty == false)
        let pickedReady = hasPickedReady(restrictedBatches: restrictedPickedBatches)
        if isRestrictedPickedHandoff && !pickedReady {
            log("cycle \(names): restricted picked handoff batches \(restrictedPickedBatches!.sorted()) no longer open; exiting without auto scan")
            return settle(nil)
        }
        var autoSkipped = !autoRuleEnabled() || isRestrictedPickedHandoff || (pickedReady && reasons.allSatisfy { $0 == .pickedAdded })
        var sourcePresenceTrusted = false
        if !autoSkipped {
            do {
                sourcePresenceTrusted = try await prepareAuto(reconcile: reconcile, names: names)
            } catch is CancellationError {
                throw CancellationError()
            } catch let e as SourceUnavailable {
                guard pickedReady else {
                    log("cycle \(names): media source unavailable at entry; waiting, nothing counted")
                    return settle(.sourceUnavailable)
                }
                log("cycle \(names): media source unavailable (\(e.reason)); transferring picked photos only")
                autoSkipped = true
            } catch {
                guard pickedReady else { throw error }
                log("cycle \(names): photo library side unavailable (\(error)); transferring picked photos only")
                autoSkipped = true
            }
        }
        if let reason = waitReasonOf(conditions(), userPresent: userPresent) {
            log("cycle \(names): waiting for \(reason.rawValue) (no lease requested)")
            return settle(reason)
        }
        var transferWork = pickedReady
        if !transferWork && !autoSkipped {
            do {
                transferWork = try await hasWork(reconcile: reconcile, askPresence: reasons.contains(.periodic))
            } catch is SourceUnavailable {
                log("cycle \(names): media source unavailable while counting; waiting, nothing counted")
                return settle(.sourceUnavailable)
            }
        }
        guard transferWork else {
            log("cycle \(names): nothing to transfer")
            if !hasFutureCooldown { recovered("nothing left to transfer") }
            return settle(nil)
        }
        guard let reach = try await runProbe() else {
            log("cycle \(names): probe interrupted by network change; re-running with queued trigger")
            return
        }
        switch reach {
        case .unreachable:
            log("cycle \(names): desktop unreachable, scheduling probes; no lease, no attempt counted")
            return settle(.desktopUnreachable)
        case .pairingLost:
            return settle(.notPaired)
        case let .versionMismatch(side):
            log("cycle \(names): protocol version mismatch (\(side.rawValue) outdated); no lease, no attempt counted")
            return settle(waitReasonOf(side))
        case let .reachable(advertised, health, _):
            if let advertised, !advertised.isBlank, advertised != pairingId() { onPairingIdAdvertised(advertised) }
            desktopHealth = health
            publish()
            // 桌面不健康时不申请租约，直接进入对应等待原因。
            if let unhealthy = waitReasonOf(health) {
                log("cycle \(names): desktop unhealthy; waiting for \(unhealthy.rawValue)")
                return settle(unhealthy)
            }
        }

        // ---- 申请执行租约（整轮申请一次）----
        guard await lease.acquire() else {
            control.recordLeaseBlock(.refused)
            log("cycle \(names): execution lease refused: waiting; the next trigger requests it again")
            return settle(.executionBlocked)
        }
        control.clearLeaseBlock()
        try Task.checkCancellation()
        setStatus(LoopStatus(phase: .running))
        setWait(nil)
        doneThisRound = 0
        // 租约到手即落库开启新轮次。
        let roundId = UUID().uuidString.lowercased()
        try store.openRound(roundId)
        roundOutcomes = [:]
        roundVideosDeferred = []
        log("cycle \(names): round \(roundId) open (desktop reachable\(lease.photosOnly ? "; photos only" : ""))")
        let round = Round(
            reconcile: reconcile && !autoSkipped,
            userPresent: userPresent,
            pickedOnly: autoSkipped,
            restrictedPickedBatches: restrictedPickedBatches,
            sourcePresenceTrusted: sourcePresenceTrusted
        )
        let result: Result<WaitReason?, Error>
        do {
            result = .success(try await delivery.session { try await self.loop(round) })
        } catch {
            result = .failure(error)
        }
        // ---- 收尾（不论正常结束、被取消还是抛错）----
        lease.release()
        if !roundVideosDeferred.isEmpty { log("round \(roundId): \(roundVideosDeferred.count) video(s) left for another window (photos only)") }
        closeRound(roundId)
        bump()
        let exit: WaitReason?
        do {
            exit = try result.get()
        } catch let e as SourceUnavailable {
            log("cycle \(names): media source unavailable (\(e.reason)); waiting, nothing counted")
            exit = .sourceUnavailable
        } catch {
            throw error
        }
        if !control.paused() { settle(exit) } else {
            cycleBox.markSettled(upTo: activeRunGeneration, reason: .userPaused)
            setStatus(LoopStatus(phase: .idle))
        }
        if exit == nil && !control.paused() && pendingStopReason == nil { recovered("round finished") }
    }

    /// 仅包装 `probe.probe()` 阶段：供 `onNetworkChanged()` 及时打断卡在旧死连接上的 20s 探活，绝不触碰租约与传输循环。
    private func runProbe() async throws -> ProbeResult? {
        try Task.checkCancellation()
        let id = UUID()
        let probePort = self.probe
        let task = Task<ProbeResult, Never> {
            await probePort.probe()
        }
        inFlightProbe = (id: id, task: task, interruptedByNetworkChange: false)
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        let interrupted: Bool
        if let current = inFlightProbe, current.id == id {
            interrupted = current.interruptedByNetworkChange
            inFlightProbe = nil
        } else {
            interrupted = false
        }
        try Task.checkCancellation()
        if interrupted { return nil }
        return result
    }

    /// 关闭轮次；若本轮一张未碰则不发送终态。
    private func prepareAuto(reconcile: Bool, names: [String]) async throws -> Bool {
        try await prepareCursors(reconcile: reconcile)
        let sourcePresenceTrusted = reconcile ? await reconcileSourcePresence() : false
        let todo = try await countTodo()
        try Task.checkCancellation()
        setPending(todo)
        if todo == 0, try store.scanState().dirty {
            // 扫描脏时计数就是全量差集：一张待办都没有 = 扫描也取不到东西，在入口就收掉，不为它申请租约。
            try finishScan()
            log("cycle \(names): reconcile scan has nothing to do (full diff is empty); cleared before the lease")
        }
        return sourcePresenceTrusted
    }

    /// 有手选待传且 App 在前台或持有持续后台任务窗口。
    private func hasPickedReady(restrictedBatches: Set<UInt64>? = nil) -> Bool {
        guard isForeground() || lease.allowsPickedInBackground else { return false }
        if let restrictedBatches {
            return picked?.hasOpen(inBatchGenerations: restrictedBatches) == true
        }
        return picked?.hasOpen() == true
    }

    /// 退到后台：正在传的是手选的一张且未持有持续后台窗口时打断本轮（不写暂停标志：回前台由 appForeground 接着传）。
    public func onAppBackground() async {
        cooldownTask?.cancel()
        cooldownTask = nil
        guard processingPicked else { return }
        guard !lease.allowsPickedInBackground else {
            log("app left the foreground while a picked photo was in flight, but continued background task is active: keeping the loop running")
            return
        }
        log("app left the foreground while a picked photo was in flight: stopping the loop; it resumes on the next foreground")
        let reason: CycleSettleReason = writeAllowed() ? .backgroundInterrupted : .entitlementBlocked
        cycleBox.beginCancel(reason: reason)
        clearPendingTriggers()
        pendingStopReason = nil
        await cancelAndJoinCycle()
        if (lease.allowsPickedInBackground || isForeground()), !pendingTriggers.isEmpty, !cycleActive, !control.paused(), writeAllowed() {
            log("foreground or continued task arrived while stopping picked round; starting \(pendingTriggers.map(\.rawValue))")
            startCycle()
            bump()
            return
        }
        setStatus(LoopStatus(phase: .idle))
        bump()
    }

    private func closeRound(_ roundId: String) {
        let counts = roundOutcomes.mapValues { "\($0)" }
        roundOutcomes = [:]
        do { try store.closeRound(counts.isEmpty ? nil : finishedAudit(roundId, counts)) } catch { log("round \(roundId): close failed (\(error))") }
    }

    private func markScanDirty() throws {
        media.invalidateFolderScan()
        try store.markScanDirty()
    }

    private func finishScan() throws {
        media.invalidateFolderScan()
        try store.finishScan()
    }

    /// 入口游标就位：G 缺失或照片库身份变化时从当前位置起步并置脏扫描（仅读元数据）。
    /// 当媒体源的 G 不精确时，每个对账轮均将扫描置脏以便按 id 兜底找回漏项。
    private func prepareCursors(reconcile: Bool) async throws {
        let identity = try await media.libraryIdentity()
        try Task.checkCancellation()
        let state = try store.discoveryState()
        if state == nil || (identity != nil && state?.libraryIdentity != identity) {
            try await resetDiscovery(state == nil ? "no cursor yet" : "photo library identity changed", identity: identity)
        }
        if reconcile && !media.preciseDiscovery {
            try markScanDirty()
            log("discovery: G may be misplaced (not precise); reconcile round marks the scan dirty")
        }
    }

    /// G 重置到当前位置、扫描置脏：已有的照片交给扫描（按 id），新照片仍然按 G。
    private func resetDiscovery(_ why: String, identity: String?? = .none) async throws {
        let position = try await media.currentPosition()
        try Task.checkCancellation()
        let id: String?
        switch identity {
        case .none: id = try store.discoveryState()?.libraryIdentity
        case let .some(explicit): id = explicit
        }
        try store.saveDiscoveryState(DiscoveryState(position: position, libraryIdentity: id))
        try markScanDirty()
        log("discovery: \(why); G reset to the current position, reconcile scan marked dirty")
    }

    private var hasFutureCooldown: Bool { cooldownAtMs.map { $0 > clock() } ?? false }

    /// 入口只查元数据，不导入文件、不走网络。只有周期兜底才会单为桌面对账申请租约。
    private func hasWork(reconcile: Bool, askPresence: Bool) async throws -> Bool {
        // 传输中不看范围（在飞时相册被移出范围的那一行还要改待传输 + 丢弃半截）；待传输只算范围内的。
        if try !store.currentInStates([.transferring], afterId: 0, limit: 1).isEmpty { return true }
        // 不精确的 G 每次回前台都会置脏。只有扫描确实找到新素材才需要网络；
        // 扫描也会刷新封片后的范围键，所以在扫描之后重新查询就绪订单。
        if try store.scanState().dirty, try await scanStep() != nil { return true }
        if try store.readyOrders([.pending], afterId: 0, limit: .max, now: clock()).contains(where: { inScope($0.bucketId) }) { return true }
        switch try await discoveryStep() {
        case .item: return true
        case .reset: return true
        case .none: break
        }
        if !reconcile { return false }
        if try store.currentInStates([.failed]).contains(where: { $0.nextRetryAtMs <= clock() && $0.attempts < OrderStoreLimits.maxFailures && inScope($0.bucketId) }) { return true }
        return try askPresence && !store.confirmedWithHashAfter(0, limit: 1).isEmpty
    }

    /// 一轮之内的取件状态。
    private final class Round: @unchecked Sendable {
        let reconcile: Bool
        let userPresent: Bool
        var legacyAfter: Int64 = 0
        var retryAfter: Int64 = 0
        var presenceDone: Bool
        var handled = Set<Int64>()
        /// 只传手选，不碰照片库。
        let pickedOnly: Bool
        /// 若本轮仅由限定手选批次接力触发，限定只取集合内批次，绝不代跑其他批次或回退自动扫描。
        let restrictedPickedBatches: Set<UInt64>?

        init(reconcile: Bool, userPresent: Bool, pickedOnly: Bool = false, restrictedPickedBatches: Set<UInt64>? = nil, sourcePresenceTrusted: Bool) {
            self.reconcile = reconcile
            self.userPresent = userPresent
            self.pickedOnly = pickedOnly
            self.restrictedPickedBatches = restrictedPickedBatches
            // 缺席不可信 ≠ 原图还在：这一轮不能让桌面缺失触发 REUPLOAD / UNRECOVERABLE。
            presenceDone = !reconcile || !sourcePresenceTrusted
        }
    }

    /// 逐张循环本体。返回退出原因（nil = 取不到下一张，正常结束）。
    private func loop(_ round: Round) async throws -> WaitReason? {
        let deadline = monotonic() + 90_000
        var waitBudget: Int64 = 90_000
        while true {
            try Task.checkCancellation()
            // 每张开始前重检条件与租约状态。
            if control.paused() { return nil }
            if let reason = waitReasonOf(conditions(), userPresent: round.userPresent) { return reason }
            if !lease.isHeld() { return .executionBlocked }
            guard let pairingId = pairingId() else { return .notPaired }
            guard let item = try await pickNext(round) else {
                // 已处理完所有就绪素材。只回看冷却项，不重跑本轮的普通失败和已延期视频。
                guard !round.pickedOnly, let next = try store.currentInStates([.pending])
                    .filter({ $0.tracksChangingSource && inScope($0.bucketId) && !round.handled.contains($0.id) })
                    .map(\.nextRetryAtMs).min() else { return nil }
                let delay = max(0, next - clock())
                if delay > 0 {
                    guard delay <= min(waitBudget, deadline - monotonic()) else { return nil }
                    if !isForeground() {
                        let remaining = await backgroundRemainingMs()
                        guard delay < remaining, lease.isHeld() else { return nil }
                    }
                    if status.current != nil || status.fetching != nil {
                        setStatus(LoopStatus(phase: .running, processingPicked: status.processingPicked))
                    }
                    waitBudget -= delay
                    try await sleep(delay)
                    guard clock() >= next else { return nil }
                }
                round.retryAfter = 0
                continue
            }
            if case let .existing(order, _) = item, !round.handled.insert(order.id).inserted {
                log("order \(order.id) picked twice in one round; stopping to avoid a spin")
                return nil
            }
            switch try await process(item, round: round, pairingId: pairingId) {
            case .next: break
            case let .exit(reason): return reason
            }
            lease.renew()
        }
    }

    // MARK: 取件

    /// 这一张从哪个来源取的：决定提交时推进哪个游标。
    private enum Origin { case legacy, scan, discovery, retry }

    private enum WorkItem {
        case existing(Order, Origin)
        case fresh(MediaSnapshot, Origin)
        /// 用户手选的一张（不进备份范围）。
        case picked(PickedItem)
    }

    private enum StepResult {
        case next
        case exit(WaitReason?)
    }

    private enum DeliveryAttemptResult {
        case outcome(DeliveryOutcome)
        case stop(WaitReason?)
    }

    private enum RetryDecision {
        case retry
        case abortRetry
        case stop(WaitReason?)
    }

    private enum DiscoveryStep {
        case item(WorkItem)
        /// 游标失效、已重置并把扫描置脏：回到取件开头让扫描来取。
        case reset
        case none
    }

    /// 取件固定优先级：遗留续传 → 对账扫描 → 新照片 → 对账补传（待传输 / 失败重试 / 桌面缺失）。
    private func pickNext(_ round: Round) async throws -> WorkItem? {
        // 手选优先于自动备份（仅在项间切换，不打断在飞）；仅在前台或持有持续后台任务窗口时取件。
        if isForeground() || lease.allowsPickedInBackground {
            let next: PickedItem?
            if let restrictedBatches = round.restrictedPickedBatches {
                next = picked?.nextOpen(inBatchGenerations: restrictedBatches)
            } else {
                next = picked?.nextOpen()
            }
            if let next { return .picked(next) }
        }
        if round.pickedOnly { return nil }
        while true {
            if let order = try store.currentInStates([.transferring], afterId: round.legacyAfter, limit: 1).first {
                round.legacyAfter = order.id
                return .existing(order, .legacy)
            }
            if let item = try await scanStep() { return item }
            switch try await discoveryStep() {
            case let .item(item): return item
            case .reset: continue
            case .none: break
            }
            let states: Set<OrderState> = round.reconcile ? [.pending, .failed] : [.pending]
            let batch = try store.readyOrders(states, afterId: round.retryAfter, limit: Self.retryBatch, now: clock())
            for order in batch {
                round.retryAfter = order.id
                if round.handled.contains(order.id) { continue }
                if order.state == .failed && order.attempts >= OrderStoreLimits.maxFailures { continue }
                // 范围是查询条件：相册被移出范围的待传输 / 失败行不取（相册加回来再取）。
                if !inScope(order.bucketId) { continue }
                return .existing(order, .retry)
            }
            if !batch.isEmpty { continue }
            if !round.presenceDone {
                round.presenceDone = true
                if try await runRemotePresence() > 0 { continue }
            }
            return nil
        }
    }

    /// 这张照片要不要由扫描 / 发现来源建一行新 order：不在跳过名单里，且当前行不是同版本的「已有结局」或「还在路上」。
    private func needsNewOrder(_ s: MediaSnapshot) throws -> Bool {
        if try store.isSkipped(s.mediaId) { return false }
        guard let current = try store.currentForMedia(s.mediaId) else { return true }
        if current.state.isOpen && current.tracksChangingSource {
            // 封片可能改变拍摄日期与范围键，必须在待传查询按范围过滤之前刷新。
            if current.bucketId != s.bucketId || current.sourceVersion != s.sourceVersion {
                _ = try store.refreshSource(current, snapshot: s)
            }
            return false
        }
        if current.sourceVersion != s.sourceVersion { return true }
        return current.state == .skippedByUser
    }

    /// 对账扫描（脏时才是来源）：按 id 从 S 往后，跳过的照片批量推进 S；扫到末尾清脏。
    private func scanStep() async throws -> WorkItem? {
        while true {
            let scan = try store.scanState()
            guard scan.dirty else { return nil }
            let batch = try await media.inScope(after: scan.cursor, limit: Self.sourceBatch)
            try Task.checkCancellation()
            if batch.isEmpty {
                try finishScan()
                log("reconcile scan finished")
                return nil
            }
            var skippedTo: String?
            for s in batch {
                if try needsNewOrder(s) {
                    if let k = skippedTo { try store.advanceScan(k) }
                    return .fresh(s, .scan)
                }
                skippedTo = s.mediaId
            }
            if let k = skippedTo { try store.advanceScan(k) }
        }
    }

    /// 发现：按媒体源返回顺序推进 G（G 为不透明位置，需在此覆盖写以维持单调性）。
    private func discoveryStep() async throws -> DiscoveryStep {
        guard var after = try store.discoveryState()?.position else { return .none }
        while true {
            let batch: [MediaSnapshot]
            do {
                batch = try await media.changes(after: after, limit: Self.sourceBatch)
            } catch is DiscoveryCursorExpired {
                try await resetDiscovery("discovery cursor expired (3105)")
                return .reset
            }
            try Task.checkCancellation()
            if batch.isEmpty { return .none }
            var skippedTo: DiscoveryPosition?
            for s in batch {
                if try needsNewOrder(s) {
                    if let p = skippedTo { try store.advanceDiscovery(p) }
                    return .item(.fresh(s, .discovery))
                }
                skippedTo = s.position
            }
            guard let p = skippedTo, p != after else { return .none }
            try store.advanceDiscovery(p)
            after = p
        }
    }

    // MARK: 准备 → 传输 → 提交

    /// 提交时推进哪个游标：只有新照片推进 G，扫描只推进 S，已有 order 什么都不推进。
    private struct Progress {
        var advance: DiscoveryPosition?
        var scanTo: String?
    }

    private func progressOf(_ s: MediaSnapshot, _ origin: Origin) -> Progress {
        switch origin {
        case .discovery: return Progress(advance: s.position, scanTo: nil)
        case .scan: return Progress(advance: nil, scanTo: s.mediaId)
        case .legacy, .retry: return Progress()
        }
    }

    private func write(_ p: Progress) throws {
        if let a = p.advance { try store.advanceDiscovery(a) }
        if let s = p.scanTo { try store.advanceScan(s) }
    }

    private func process(_ item: WorkItem, round: Round, pairingId: String) async throws -> StepResult {
        switch item {
        case let .existing(order, _): return try await processExisting(order, round: round, pairingId: pairingId)
        case let .fresh(snapshot, origin): return try await processFresh(snapshot, origin, round: round, pairingId: pairingId)
        case let .picked(item): return try await processPicked(item, round: round, pairingId: pairingId)
        }
    }

    /// 传输手选照片：复用传输链路，但不查照片库、不建 order、不推进游标、不对账。
    private func processPicked(_ item: PickedItem, round: Round, pairingId pid: String) async throws -> StepResult {
        guard let picked else { return .next }
        processingPicked = true
        var startStatus = status
        startStatus.processingPicked = true
        setStatus(startStatus)
        defer {
            processingPicked = false
            if status.processingPicked {
                var endStatus = status
                endStatus.processingPicked = false
                setStatus(endStatus)
            }
        }
        func settle(_ state: PickedState) -> StepResult {
            picked.mark(item.id, state)
            bump()
            return .next
        }
        guard let ownership = ownershipForImport(pairingId: pid) else {
            return .exit(pairingId() == nil ? .notPaired : .desktopUnreachable)
        }
        picked.mark(item.id, .transferring)
        let resolvedMeta = await item.resolvedMetadata()
        try Task.checkCancellation()
        let resolvedItem = item.withMetadata(fileName: resolvedMeta.fileName, mimeType: resolvedMeta.mimeType)
        let pickedMediaId = "picked-\(resolvedItem.id)"
        let generation = beginFetch(mediaId: pickedMediaId, fileName: resolvedItem.fileName, processingPicked: true)
        let imported: ImportResult
        do {
            defer { fetchEnded(pickedMediaId, generation: generation) }
            imported = try await importer.importPicked(resolvedItem, ownership: ownership) { [weak self] update in
                Task { await self?.fetchUpdated(pickedMediaId, generation: generation, update) }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            log("picked \(resolvedItem.id): import failed (\(type(of: error)))")
            return settle(.failed)
        }
        if case .revokedEpoch = imported {
            if Task.isCancelled { throw CancellationError() }
            return .exit(pairingId() == nil ? .notPaired : .desktopUnreachable)
        }
        // 取不到原图（临时文件没了 / 空间不足 / 不可得）：这张记没传成，让用户重新挑；不当整体等待。
        guard case let .imported(handle, size) = imported else { return settle(.failed) }
        let hash = handle.contentHash
        let details = MediaDetails(
            snapshot: MediaSnapshot(mediaId: "picked-\(resolvedItem.id)", sourceVersion: "", bucketId: ""),
            fileName: resolvedItem.fileName, mimeType: resolvedItem.mimeType, sizeBytes: size, captureAtMs: 0)
        let request = DeliveryRequest(orderId: resolvedItem.queueSequence, pairingId: pid, importHandle: handle, details: details, source: "picked")
        let sent = SentBytes()
        return try await withHeldImport(handle) {
            let attempt = try await self.deliverWithRetries(request, round: round, isPicked: true, observed: sent)
            let outcome: DeliveryOutcome
            switch attempt {
            case let .outcome(value): outcome = value
            case let .stop(wait):
                return .exit(wait)
            }
            switch outcome {
            case let .confirmed(receipt):
                let valid = receipt.queueSequence == request.orderId && receipt.pairingId == pid && (receipt.contentHash == nil || receipt.contentHash == hash)
                if !valid {
                    return settle(.failed)
                }
                // 桌面按哈希判重已有：offer 直接给完成，没有任何字节进度；真传过的完成时必有进度回报。
                let newlyTransferred = sent.max > 0
                if let onPickedConfirmed {
                    await onPickedConfirmed(newlyTransferred)
                }
                return settle(newlyTransferred ? .delivered : .alreadyThere)
            case .sourceUnavailable:
                return .exit(.sourceUnavailable)
            case .sourceMissing, .sourceChanged:
                await self.delivery.discardPartial(orderId: request.orderId, pairingId: pid)
                return settle(.failed)
            case .itemFailure:
                return settle(.failed)
            // 路径 / 对端 / 配对 / 版本：这张还没结，留在「传输中」，退出循环，下一次用户在场时续传。
            case .pathFailure:
                return .exit(.desktopUnreachable)
            case let .peerFailure(kind, _):
                return .exit(waitReasonOf(kind))
            case .pairingLost:
                return .exit(.notPaired)
            case let .versionMismatch(side):
                return .exit(waitReasonOf(side))
            }
        }
    }

    /// #2476：进入 I/O 或导入层前先向配对状态所有者获取不可变 `(pairingId, expectedEpoch)`。
    private func ownershipForImport(pairingId pid: String) -> ImportOwnershipToken? {
        guard let token = importOwnership(pid), token.pairingId == pid else { return nil }
        return token
    }

    /// 导入（准备这一步唯一读文件的地方），单张失败当场重试 1 次。结果 nil 表示两次都抛了，第二项是原因。
    /// 收到 `.revokedEpoch` 立即原样返回，绝不重领代次、绝不重试、绝不计单张失败。
    private func importWithRetry(_ details: MediaDetails, ownership: ImportOwnershipToken) async throws -> (ImportResult?, String) {
        // 取原图期间单独展示 fetching（避免旧 current 滞留触发误判停滞）。
        let mediaId = details.snapshot.mediaId
        var currentGeneration = beginFetch(mediaId: mediaId, fileName: details.fileName)
        defer { fetchEnded(mediaId, generation: currentGeneration) }
        var reason = "import"
        for attempt in 0..<2 {
            if attempt > 0 {
                currentGeneration = beginFetch(mediaId: mediaId, fileName: details.fileName)
            }
            let generation = currentGeneration
            do {
                let result = try await importer.importMedia(details, ownership: ownership) { [weak self] update in
                    Task { await self?.fetchUpdated(mediaId, generation: generation, update) }
                }
                if Task.isCancelled {
                    // 导入完成时这一轮已被取消：这份导入不会再被用到，当场按精确句柄放掉。
                    if case let .imported(handle, _) = result { importer.release(handle) }
                    throw CancellationError()
                }
                return (result, reason)
            } catch is CancellationError {
                throw CancellationError()
            } catch let e as SourceUnavailable {
                // 来源整体不可用不是单张问题，原样上抛使整条 Flow 等待。
                throw e
            } catch {
                if Task.isCancelled { throw CancellationError() }
                reason = "import:\(type(of: error))"
                log("media \(LogRedact.id(details.snapshot.mediaId)): import failed (\(error))\(attempt == 0 ? "; retrying once" : "")")
            }
        }
        return (nil, reason)
    }

    private func processFresh(_ snapshot: MediaSnapshot, _ origin: Origin, round: Round, pairingId: String) async throws -> StepResult {
        // 进入 I/O 或导入层前先绑定原配对不可变 `(pairingId, expectedEpoch)`。
        guard let ownership = ownershipForImport(pairingId: pairingId) else {
            return .exit(self.pairingId() == nil ? .notPaired : .desktopUnreachable)
        }
        let progress = progressOf(snapshot, origin)
        let details: MediaDetails?
        do {
            details = try await media.lookup(snapshot.mediaId)
        } catch is SourceUnavailable {
            // 来源整体不可用：不写游标或行，整条 Flow 等待。
            log("media \(LogRedact.id(snapshot.mediaId)): source unavailable; waiting, nothing counted")
            return .exit(.sourceUnavailable)
        }
        try Task.checkCancellation()
        guard let details, inScope(details.snapshot.bucketId) else {
            try write(progress)
            return .next
        }
        let version = details.snapshot.sourceVersion
        let bucket = details.snapshot.bucketId
        if lease.photosOnly, Self.isVideo(details) {
            // 仅短任务窗口时视频留给长窗口：建待传输行并推进游标以免阻塞后续照片。
            try store.insert(
                NewOrder(mediaId: snapshot.mediaId, sourceVersion: version, bucketId: bucket, contentHash: nil, state: .pending, pairingId: pairingId, fileName: details.fileName),
                advance: progress.advance, scanTo: progress.scanTo, audit: nil
            )
            roundVideosDeferred.insert(snapshot.mediaId)
            bump()
            return .next
        }
        let imported: ImportResult?
        let failure: String
        do {
            (imported, failure) = try await importWithRetry(details, ownership: ownership)
        } catch is SourceUnavailable {
            // 来源整体不可用：未建行未推进游标，整条 Flow 等待。
            log("media \(LogRedact.id(snapshot.mediaId)): source unavailable; waiting, nothing counted")
            return .exit(.sourceUnavailable)
        }
        switch imported {
        case nil:
            // 读不出来（两次）：记一次失败（有上限），游标照常推进，不在这张上打转。
            let row = try store.insert(NewOrder(mediaId: snapshot.mediaId, sourceVersion: version, bucketId: bucket, contentHash: nil, state: .transferring, pairingId: pairingId, fileName: details.fileName))
            try fail(row, progress, failure)
            return .next
        case .revokedEpoch:
            // 原配对撤配代次过期：不建行、不推进游标、不计失败，退出本轮。
            return .exit(self.pairingId() == nil ? .notPaired : .desktopUnreachable)
        case .sourceChanged, .referenceRejected:
            let row = try store.insert(NewOrder(mediaId: snapshot.mediaId, sourceVersion: version, bucketId: bucket, contentHash: nil, state: .pending, pairingId: pairingId, fileName: details.fileName))
            return try await deferImport(row, version: version, rejected: imported == .referenceRejected, progress: progress, round: round)
        case .sourceMissing:
            // 照片库还列着、文件读不到：记「源已删」（同版本即结局，不再算待办），游标推进。
            let record = itemAudit(AuditKinds.itemSourceMissing, snapshot.mediaId, ["mediaId": snapshot.mediaId])
            try store.insert(
                NewOrder(mediaId: snapshot.mediaId, sourceVersion: version, bucketId: bucket, contentHash: nil, state: .skippedSourceMissing, pairingId: pairingId, fileName: details.fileName),
                advance: progress.advance, scanTo: progress.scanTo, audit: record
            )
            countOutcome(record)
            onSettled()
            bump()
            return .next
        case let .originalUnavailable(reason):
            // iCloud 原图网络拉取失败：不建行、不推进游标、不计失败，退出等网络。
            log("media \(LogRedact.id(snapshot.mediaId)): original not available (\(reason)); waiting, nothing counted")
            return .exit(.originalUnavailable)
        case let .localStorageFull(reason):
            // 手机空间不足：不建行、不推进游标、不计失败，整体等待。
            log("media \(LogRedact.id(snapshot.mediaId)): phone storage full (\(reason)); waiting, nothing counted")
            return .exit(.localStorageFull)
        case let .imported(handle, size):
            // 导入得精确句柄后全退出路径由 withHeldImport 的 defer 精确释放；字节数以导入实值为准。
            let details = details.withSize(size)
            let hash = handle.contentHash
            return try await withHeldImport(handle) {
                let row = try self.store.insert(NewOrder(mediaId: snapshot.mediaId, sourceVersion: version, bucketId: bucket, contentHash: hash, state: .transferring, pairingId: pairingId, fileName: details.fileName))
                self.bump()
                return try await self.deliverAndCommit(row, handle: handle, details: details, progress: progress, round: round, pairingId: pairingId)
            }
        }
    }

    /// 已有 order（遗留续传 / 对账补传）：开始前按原图、版本、范围重检；重新导入拿 hash 与行里记的比对，
    /// 通过后置为传输中。已有 order 提交时**不推进任何游标**。
    private func processExisting(_ order: Order, round: Round, pairingId: String) async throws -> StepResult {
        // 进入 I/O 或导入层前先绑定原配对不可变 `(pairingId, expectedEpoch)`。
        guard let ownership = ownershipForImport(pairingId: pairingId) else {
            return .exit(self.pairingId() == nil ? .notPaired : .desktopUnreachable)
        }
        let transferring = order.state == .transferring
        let details: MediaDetails?
        do {
            details = try await media.lookup(order.mediaId)
        } catch is SourceUnavailable {
            // 来源整体不可用：在途 order 原样不动，整条 Flow 等待。
            log("order \(order.id): source unavailable; waiting, nothing counted")
            return .exit(.sourceUnavailable)
        }
        try Task.checkCancellation()
        guard let details, details.snapshot.sourceVersion == order.sourceVersion || order.tracksChangingSource else {
            // 原图没了；或中断期间被编辑成了新版本——这一行描述的版本已不存在，新版本由扫描 / 发现另起一行。
            try await settleSourceMissing(order, reason: details == nil ? "gone" : "version_changed", discard: transferring)
            return .next
        }
        if order.tracksChangingSource && (details.snapshot.sourceVersion != order.sourceVersion || details.snapshot.bucketId != order.bucketId) {
            guard try store.refreshSource(order, snapshot: details.snapshot) else { return .next }
        }
        if !inScope(details.snapshot.bucketId) {
            // 在途的这张所在相册被移出范围：不续传，丢弃半截；它从待办里消失（范围是查询条件）。
            if transferring, try store.transition(order.id, expected: [.transferring], to: .pending) {
                await delivery.discardPartial(orderId: order.id, pairingId: pairingId)
                bump()
            }
            return .next
        }
        if lease.photosOnly, Self.isVideo(details) {
            // 仅短任务窗口：状态原样不动，本轮继续下一张。
            roundVideosDeferred.insert(order.mediaId)
            return .next
        }
        let imported: ImportResult?
        let failure: String
        do {
            (imported, failure) = try await importWithRetry(details, ownership: ownership)
        } catch is SourceUnavailable {
            // 来源整体不可用：行原样不动、不加次数，整条 Flow 等待。
            log("order \(order.id): source unavailable; waiting, nothing counted")
            return .exit(.sourceUnavailable)
        }
        switch imported {
        case nil:
            if try store.transition(order.id, expected: OrderState.open, to: .transferring) { try fail(order, Progress(), failure) }
            return .next
        case .revokedEpoch:
            return .exit(self.pairingId() == nil ? .notPaired : .desktopUnreachable)
        case .sourceChanged, .referenceRejected:
            return try await deferImport(order, version: details.snapshot.sourceVersion, rejected: imported == .referenceRejected, progress: Progress(), round: round)
        case .sourceMissing:
            try await settleSourceMissing(order, reason: "gone", discard: transferring)
            return .next
        case let .originalUnavailable(reason):
            log("order \(order.id): original not available (\(reason)); leaving the row as it is, nothing counted")
            return .exit(.originalUnavailable)
        case let .localStorageFull(reason):
            log("order \(order.id): phone storage full (\(reason)); leaving the row as it is, nothing counted")
            return .exit(.localStorageFull)
        case let .imported(handle, size):
            let details = details.withSize(size)
            let hash = handle.contentHash
            return try await withHeldImport(handle) {
                if let recorded = order.contentHash, recorded != hash {
                    if order.tracksChangingSource {
                        return try await self.deferImport(order, version: details.snapshot.sourceVersion, rejected: false, progress: Progress(), round: round)
                    }
                    // 同一版本读出了另一份字节（中断期间被原地改写、版本没跟上）：这一行的 lease 描述的那份内容已不存在——
                    // 源已删 + cancel_tuple；**现在的字节另起一行传**（不另起的话版本没变，扫描不再建行，这张就漏传了）。
                    guard try await self.settleSourceMissing(order, reason: "content_changed", discard: true) else {
                        return .next
                    }
                    let row = try self.store.insert(NewOrder(mediaId: order.mediaId, sourceVersion: order.sourceVersion, bucketId: order.bucketId, contentHash: hash, state: .transferring, pairingId: pairingId, fileName: details.fileName))
                    self.bump()
                    return try await self.deliverAndCommit(row, handle: handle, details: details, progress: Progress(), round: round, pairingId: pairingId)
                }
                guard try self.store.transition(order.id, expected: OrderState.open, to: .transferring, contentHash: hash), var row = try self.store.get(order.id) else {
                    return .next
                }
                row.contentHash = hash
                return try await self.deliverAndCommit(row, handle: handle, details: details, progress: Progress(), round: round, pairingId: pairingId)
            }
        }
    }

    private func deferImport(_ order: Order, version: String, rejected: Bool, progress: Progress, round: Round) async throws -> StepResult {
        let attention = rejected || order.changeRetries + 1 >= OrderStoreLimits.maxChangeRetries
        let audit = attention ? itemAudit(AuditKinds.itemAttention, order.mediaId, [
            "reason": rejected ? "reference_rejected" : "waiting_for_stability", "queueSequence": String(order.id),
        ]) : nil
        if try store.deferImport(order, version: version, rejected: rejected, advance: progress.advance, scanTo: progress.scanTo, audit: audit) {
            if let audit { countOutcome(audit) }
            if !attention { round.handled.remove(order.id) }
            if order.state == .transferring { await delivery.discardPartial(orderId: order.id, pairingId: order.pairingId) }
            bump()
        }
        return .next
    }

    /// #2476：单件导入句柄全退出作用域守卫——无论正常返回任一业务分支或异常/取消退出，离开作用域时一律按精确句柄释放（幂等）。
    private func withHeldImport<T>(_ handle: ImportHandle, _ body: () async throws -> T) async throws -> T {
        defer { importer.release(handle) }
        return try await body()
    }

    /// 返回这一行是否由本次结掉（不在 OPEN 状态里的行不动）。
    @discardableResult
    private func settleSourceMissing(_ order: Order, reason: String, discard: Bool) async throws -> Bool {
        let record = itemAudit(AuditKinds.itemSourceMissing, order.mediaId, ["queueSequence": "\(order.id)", "reason": reason])
        let settled = try store.transition(order.id, expected: OrderState.open, to: .skippedSourceMissing, countAttempt: false, contentHash: nil, advance: nil, scanTo: nil, audit: record)
        if settled {
            countOutcome(record)
            if discard { await delivery.discardPartial(orderId: order.id, pairingId: order.pairingId) }
            bump()
        }
        return settled
    }

    static func isVideo(_ details: MediaDetails) -> Bool { details.mimeType.lowercased().hasPrefix("video/") }

    /// 本张传输期间已回报的最大字节数（在进度回调里同步更新，不经 actor）。
    private final class SentBytes: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        private var active: UInt64?
        func setAttempt(_ generation: UInt64?) { lock.lock(); active = generation; lock.unlock() }
        func record(_ bytes: Int64, generation: UInt64) {
            lock.lock(); defer { lock.unlock() }
            if active == generation { value = Swift.max(value, bytes) }
        }
        var max: Int64 { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// 每张开始/结束各打一行日志（仅 hash 前缀、字节数、耗时，不含文件名）。
    private func deliverAndCommit(_ order: Order, handle: ImportHandle, details: MediaDetails, progress: Progress, round: Round, pairingId: String) async throws -> StepResult {
        let hash = handle.contentHash
        let started = monotonic()
        let tag = "order \(order.id) hash=\(hash.prefix(8)) bytes=\(details.sizeBytes)"
        log("item start: \(tag)")
        do {
            let result = try await deliverAndCommitBody(order, handle: handle, details: details, progress: progress, round: round, pairingId: pairingId)
            let ended: String
            switch result {
            case .next: ended = "next"
            case let .exit(reason): ended = "exit(\(reason?.rawValue ?? "stopped"))"
            }
            log("item end: \(tag) result=\(ended) elapsedMs=\(monotonic() - started)")
            return result
        } catch {
            log("item end: \(tag) result=aborted elapsedMs=\(monotonic() - started)")
            throw error
        }
    }

    private func deliverAndCommitBody(_ order: Order, handle: ImportHandle, details: MediaDetails, progress: Progress, round: Round, pairingId: String) async throws -> StepResult {
        let hash = handle.contentHash
        let request = DeliveryRequest(orderId: order.id, pairingId: pairingId, importHandle: handle, details: details)
        let sent = SentBytes()
        let attempt = try await deliverWithRetries(request, round: round, observed: sent)
        let outcome: DeliveryOutcome
        switch attempt {
        case let .outcome(value): outcome = value
        case let .stop(wait):
            return .exit(wait)
        }
        switch outcome {
        case let .confirmed(receipt):
            let valid = receipt.queueSequence == order.id && receipt.pairingId == pairingId && (receipt.contentHash == nil || receipt.contentHash == hash)
            if !valid {
                log("order \(order.id): receipt does not match the request; treating as item failure")
                try fail(order, progress, "receipt_mismatch")
            } else {
                // 同一事务内落库 CONFIRMED、hash 映射、游标推进与确认审计。
                let record = itemAudit(AuditKinds.itemConfirmed, order.mediaId, [
                    "queueSequence": "\(order.id)", "sourceVersion": order.sourceVersion, "contentHash": hash, "receiptRef": receipt.receiptId,
                ])
                if try store.transition(order.id, expected: [.transferring], to: .confirmed, countAttempt: false, contentHash: nil, advance: progress.advance, scanTo: progress.scanTo, audit: record) {
                    countOutcome(record)
                    doneThisRound += 1
                    onSettled()
                    recovered("a photo was confirmed")
                    bump()
                    if let onOrderConfirmed {
                        let confirmedAtMs = record.occurredAtMs
                        await onOrderConfirmed(
                            ConfirmedPrimaryItem(
                                orderId: order.id,
                                mediaId: order.mediaId,
                                sourceVersion: order.sourceVersion,
                                bucketId: order.bucketId,
                                primaryHash: hash,
                                captureAtMs: details.captureAtMs,
                                pairingId: pairingId,
                                alreadyOnDesktop: sent.max == 0,
                                allowsVideo: !lease.photosOnly,
                                confirmedAtMs: confirmedAtMs
                            )
                        )
                    }
                } else {
                    bump()
                }
            }
            return .next
        case .sourceUnavailable:
            return .exit(.sourceUnavailable)
        case .sourceChanged:
            return try await deferImport(order, version: details.snapshot.sourceVersion, rejected: false, progress: progress, round: round)
        case .sourceMissing:
            // 原图在供数期间被删：源已删，不计失败；丢弃桌面半截（句柄由外层 withHeldImport 释放）。
            let record = itemAudit(AuditKinds.itemSourceMissing, order.mediaId, ["queueSequence": "\(order.id)"])
            if try store.transition(order.id, expected: [.transferring], to: .skippedSourceMissing, countAttempt: false, contentHash: nil, advance: progress.advance, scanTo: progress.scanTo, audit: record) {
                countOutcome(record)
                await delivery.discardPartial(orderId: order.id, pairingId: pairingId)
                onSettled()
            }
            bump()
            return .next
        case let .itemFailure(reason, _):
            try fail(order, progress, reason)
            return .next
        case let .pathFailure(reason):
            // 路径失败：order 保持传输中以便续传，不计失败次数，退出循环并登记探测（句柄由外层 withHeldImport 释放）。
            log("order \(order.id): path failure (\(reason)); leaving it resumable")
            return .exit(.desktopUnreachable)
        case let .peerFailure(kind, code):
            // 契约 §5：对端失败——退出循环，不计次数，原因带回手机显示。
            log("order \(order.id): desktop cannot store it (\(kind.rawValue)/\(code)); waiting for the next wake")
            return .exit(waitReasonOf(kind))
        case .pairingLost:
            return .exit(.notPaired)
        case let .versionMismatch(side):
            // 握手之后才收到版本拒绝（兜底）：同样不计次数、不动配对，order 保持可续传。
            log("order \(order.id): protocol version mismatch (\(side.rawValue) outdated); leaving it resumable")
            return .exit(waitReasonOf(side))
        }
    }

    private func retryDecision(round: Round, requestPairingId: String, isPicked: Bool) -> RetryDecision {
        if control.paused() { return .stop(nil) }
        if let reason = waitReasonOf(conditions(), userPresent: round.userPresent) { return .stop(reason) }
        if !lease.isHeld() { return .stop(.executionBlocked) }
        guard let currentPairingId = pairingId() else { return .stop(.notPaired) }
        if currentPairingId != requestPairingId { return .abortRetry }
        if isPicked && !(isForeground() || lease.allowsPickedInBackground) { return .abortRetry }
        return .retry
    }

    /// 传输单张并根据结果执行有限重试：
    /// - `itemFailure`：维持既有语义，立即重试 1 次（独立计数，不占用 `pathFailure` 预算）；
    /// - `pathFailure`（非 `pairing_changed`）：仅在网络条件、执行租约与未暂停均满足时，同轮最多短退避重试 2 次（2s / 4s）。
    private func deliverWithRetries(
        _ request: DeliveryRequest,
        round: Round,
        isPicked: Bool = false,
        observed: SentBytes? = nil
    ) async throws -> DeliveryAttemptResult {
        var itemRetries = 0
        var pathRetries = 0
        while true {
            let outcome = try await deliverOnce(request, observed: observed)
            switch outcome {
            case let .itemFailure(reason, retryable) where retryable && itemRetries == 0:
                itemRetries += 1
                if !isPicked {
                    log("order \(request.orderId): item failure (\(reason)); retrying once")
                }
                clearCurrentForRetry()
                continue
            case let .pathFailure(reason)
                where reason != "pairing_changed" && pathRetries < Self.pathFailureRetryDelaysMs.count:
                try Task.checkCancellation()
                switch retryDecision(round: round, requestPairingId: request.pairingId, isPicked: isPicked) {
                case .retry: break
                case .abortRetry: return .outcome(outcome)
                case let .stop(wait): return .stop(wait)
                }
                let backoffMs = Self.pathFailureRetryDelaysMs[pathRetries]
                pathRetries += 1
                log("flow path_failure retry: orderId=\(request.orderId) attempt=\(pathRetries)/\(Self.pathFailureRetryDelaysMs.count) reason=\(reason) backoffMs=\(backoffMs)")
                clearCurrentForRetry()
                try await sleep(backoffMs)
                try Task.checkCancellation()
                switch retryDecision(round: round, requestPairingId: request.pairingId, isPicked: isPicked) {
                case .retry: break
                case .abortRetry: return .outcome(outcome)
                case let .stop(wait): return .stop(wait)
                }
                continue
            default:
                return .outcome(outcome)
            }
        }
    }

    private func clearCurrentForRetry() {
        guard status.current != nil else { return }
        var next = status
        next.current = nil
        setStatus(next)
    }

    private var attemptGeneration: UInt64 = 0

    private func deliverOnce(_ request: DeliveryRequest, observed: SentBytes? = nil) async throws -> DeliveryOutcome {
        attemptGeneration &+= 1
        let generation = attemptGeneration
        observed?.setAttempt(generation)
        let current = CurrentItem(orderId: request.orderId, fileName: request.details.fileName,
                                  bytesSent: 0, totalBytes: request.details.sizeBytes)
        setStatus(LoopStatus(phase: .running, current: current, processingPicked: request.source == "picked"))
        defer {
            observed?.setAttempt(nil)
            attemptGeneration &+= 1
        }
        do {
            let outcome = try await delivery.deliver(request) { [weak self] bytes in
                observed?.record(bytes, generation: generation)
                Task { await self?.progressed(generation, bytes) }
            }
            try Task.checkCancellation()
            return outcome
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // 端口没分类的异常：保守地当作这一张的问题（计次数、有上限），不当路径失败（那会无限续）。
            return .itemFailure("unclassified: \(type(of: error))")
        }
    }

    private func beginFetch(mediaId: String, fileName: String, processingPicked: Bool = false) -> UInt64 {
        fetchGeneration &+= 1
        let generation = fetchGeneration
        activeFetchGeneration = generation
        var s = status
        s.current = nil
        s.fetching = FetchingItem(mediaId: mediaId, fileName: fileName, fromICloud: false, fraction: nil)
        if processingPicked { s.processingPicked = true }
        setStatus(s)
        return generation
    }

    private func fetchUpdated(_ mediaId: String, generation: UInt64, _ update: OriginalFetchUpdate) {
        fetchUpdatesProcessed &+= 1
        guard activeFetchGeneration == generation, var fetching = status.fetching, fetching.mediaId == mediaId else { return }
        fetching.fromICloud = fetching.fromICloud || update.fromICloud
        if let f = update.fraction, f.isFinite {
            let clamped = min(max(f, 0), 1)
            fetching.fraction = max(fetching.fraction ?? 0, clamped)
        }
        guard fetching != status.fetching else { return }
        var s = status
        s.fetching = fetching
        setStatus(s)
    }

    private func fetchEnded(_ mediaId: String, generation: UInt64) {
        guard activeFetchGeneration == generation else { return }
        activeFetchGeneration = nil
    }

    private func progressed(_ generation: UInt64, _ bytes: Int64) {
        guard attemptGeneration == generation, var current = status.current else { return }
        lease.renew()
        guard bytes > current.bytesSent else { return }
        current.bytesSent = bytes
        var s = status
        s.current = current
        setStatus(s)
    }

    private func fail(_ order: Order, _ progress: Progress, _ reason: String) throws {
        // 记为 FAILED 的唯一调用点；不在此发通知（多半为可自愈问题）。
        let record = itemAudit(AuditKinds.itemAttention, order.mediaId, ["reason": reason, "queueSequence": "\(order.id)"])
        if try store.transition(order.id, expected: [.transferring], to: .failed, countAttempt: true, contentHash: nil, advance: progress.advance, scanTo: progress.scanTo, audit: record) {
            countOutcome(record)
        }
        bump()
    }

    /// 这张照片有了结局、离开待办；不在项间额外发一帧（下一张 beginFetch 或整轮 settle 会原子发布最新计数，避免旧 current 与新序号错配）。
    private func onSettled() {
        setPending(pending - 1, publishNow: false)
    }

    // MARK: 对账补传：桌面缺失

    /// O-08：分页问桌面「已确认的这些还在吗」。缺的且原图还在、在范围内 → **新建一行**待传输（不复用原 id）；
    /// 原图也没了 → 只记审计 `UNRECOVERABLE`（同一行同一配对代号只记一次）。返回新建了几行。
    private func runRemotePresence() async throws -> Int {
        var after: Int64 = 0
        var requeued = 0
        while true {
            let page = try store.confirmedWithHashAfter(after, limit: Self.presencePage)
            guard let last = page.last else { break }
            let hashes = Array(Set(page.compactMap(\.contentHash))).sorted()
            let missing: Set<String>
            do {
                missing = try await presence.missing(hashes)
                try Task.checkCancellation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                log("presence probe failed (\(type(of: error))); retrying next reconcile round")
                break
            }
            for order in page {
                guard let hash = order.contentHash, missing.contains(hash), inScope(order.bucketId) else { continue }
                if order.sourceMissing {
                    let pairingIdKey = pairingId() ?? order.pairingId
                    try store.appendAuditOnce("unrecoverable:\(order.id):\(pairingIdKey)", audit(AuditKinds.reconciliationResolved, ["disposition": "UNRECOVERABLE", "contentHash": hash]))
                    continue
                }
                let record = audit(AuditKinds.reconciliationResolved, ["disposition": "REUPLOAD", "contentHash": hash])
                try store.insert(NewOrder(mediaId: order.mediaId, sourceVersion: order.sourceVersion, bucketId: order.bucketId, contentHash: hash, state: .pending, pairingId: order.pairingId, fileName: order.fileName), advance: nil, scanTo: nil, audit: record)
                countOutcome(record)
                requeued += 1
            }
            after = last.id
        }
        if requeued > 0 {
            log("presence: desktop is missing \(requeued) confirmed photos; re-uploading")
            setPending(pending + requeued)
        }
        bump()
        return requeued
    }

    // MARK: 对账：原图还在吗

    private struct SourcePresencePlan {
        let mark: [Int64]
        let clear: [Int64]
        var missingChanges: [Order] = []
    }

    /// 对账轮入口（只读元数据、不持有租约）：仅当相关来源全部可信时按差集写 `source_missing`。
    private func reconcileSourcePresence() async -> Bool {
        guard control.waitReason() != .sourceUnavailable else {
            // 来源不可用等待中，缺席无法证明源丢失，跳过本轮写源缺失。
            log("source_missing: a source is unavailable; absence proves nothing, skipped")
            return false
        }
        let plan: SourcePresencePlan?
        do {
            plan = try await sourcePresencePlan()
        } catch {
            log("source_missing: source read failed (\(error)); nothing written")
            return false
        }
        guard let plan else {
            log("source_missing: a source could not confirm which items are gone; nothing written")
            return false
        }
        guard !Task.isCancelled else { return false }
        do {
            for order in plan.missingChanges {
                try Task.checkCancellation()
                try await settleSourceMissing(order, reason: "gone", discard: false)
            }
        } catch {
            log("source_missing: change reconciliation interrupted (\(type(of: error)))")
            return false
        }
        var marked = 0, cleared = 0
        for id in plan.mark where (try? store.setSourceMissing(id, missing: true, audit: nil)) == true { marked += 1 }
        for id in plan.clear where (try? store.setSourceMissing(id, missing: false, audit: nil)) == true { cleared += 1 }
        log("source_missing: marked \(marked) cleared \(cleared)")
        if marked + cleared > 0 { bump() }
        return true
    }

    /// 两路归并：范围内照片（按 id 字节序）× 当前行（按 media_id）；列表里没有的再按 id 回查一次。nil = 读不出来。
    private func sourcePresencePlan() async throws -> SourcePresencePlan? {
        var clear: [Int64] = []
        var unlisted: [Order] = []
        let snapshots = ScopeCursor(media: media, page: Self.countPage)
        let orders = try store.currentOrders().cursor()
        var snap = try await snapshots.next()
        while let order = try orders.next() {
            guard order.state == .confirmed || (order.tracksChangingSource && (order.state == .pending || order.state == .failed)) else { continue }
            while let s = snap, MediaOrder.precedes(s.mediaId, order.mediaId) { snap = try await snapshots.next() }
            if let s = snap, MediaOrder.same(s.mediaId, order.mediaId) {
                if order.sourceMissing { clear.append(order.id) }
                continue
            }
            if !inScope(order.bucketId) { continue }
            unlisted.append(order)
        }
        if unlisted.isEmpty { return SourcePresencePlan(mark: [], clear: clear) }
        guard let existing = try await media.existingIds(unlisted.map(\.mediaId)) else { return nil }
        let present = Set(existing.map(MediaOrder.key))
        var mark: [Int64] = []
        var missingChanges: [Order] = []
        for order in unlisted {
            let isPresent = present.contains(MediaOrder.key(order.mediaId))
            if order.tracksChangingSource {
                if !isPresent { missingChanges.append(order) }
                continue
            }
            if !isPresent && !order.sourceMissing { mark.append(order.id) }
            if isPresent && order.sourceMissing { clear.append(order.id) }
        }
        return SourcePresencePlan(mark: mark, clear: clear, missingChanges: missingChanges)
    }

    // MARK: 待办（现算）

    private func refreshPending() async {
        do {
            setPending(try await countTodo())
        } catch {
            log("pending: count failed (\(error))")
        }
    }

    /// 这张（这个版本）是不是待办：不在跳过名单里，且当前行不是同版本的结局。
    private func isTodo(_ s: MediaSnapshot, _ current: Order?, skipped: Bool) -> Bool {
        if skipped { return false }
        if let c = current, c.sourceVersion == s.sourceVersion, c.state.isSettled { return false }
        return true
    }

    /// 精确的待办张数（只读元数据，**不触发任何 iCloud 下载**）。
    /// - 扫描脏时：全量差集，与 [todoTargets] 同一个函数。
    /// - 不脏时：G 以下没有漏网的，待办只可能是「新照片（G 之后）」或「当前行还在路上」——两部分按 media_id 去重。
    private func countTodo() async throws -> Int {
        if try store.scanState().dirty { return try await todoTargets().count }
        var todo = Set<[UInt8]>()
        if var after = try store.discoveryState()?.position {
            while true {
                let page: [MediaSnapshot]
                do {
                    page = try await media.changes(after: after, limit: Self.countPage)
                } catch is DiscoveryCursorExpired {
                    // 计数不写 G：它会在一轮挂起时被重入（trigger → refreshPending），这里写了，那一轮醒来会用旧位置覆盖回去。
                    // 全量差集本来就精确；重置交给这一轮的 prepareCursors / discoveryStep。
                    return try await todoTargets().count
                }
                for s in page where try isTodo(s, store.currentForMedia(s.mediaId), skipped: store.isSkipped(s.mediaId)) {
                    todo.insert(MediaOrder.key(s.mediaId))
                }
                guard page.count == Self.countPage, let next = page.last?.position, next != after else { break }
                after = next
            }
        }
        for order in try store.currentInStates(OrderState.open) {
            let key = MediaOrder.key(order.mediaId)
            if todo.contains(key) || !inScope(order.bucketId) { continue }
            if try store.isSkipped(order.mediaId) { continue }
            todo.insert(key)
        }
        return todo.count
    }

    /// 全量差集：范围内照片（按 id）× 当前行（按 media_id）× 跳过名单（按 media_id），三路归并，只读元数据。
    private func todoTargets() async throws -> [SkipTarget] {
        var out: [SkipTarget] = []
        let snapshots = ScopeCursor(media: media, page: Self.countPage)
        let orders = try store.currentOrders().cursor()
        let skips = try store.skipList().cursor()
        var order = try orders.next()
        var skip = try skips.next()
        var last: String?
        while let s = try await snapshots.next() {
            // 按 id 升序；万一媒体源给出重复 / 回退的行，跳过而不是抛。
            if let l = last, !MediaOrder.precedes(l, s.mediaId) { continue }
            last = s.mediaId
            while let o = order, MediaOrder.precedes(o.mediaId, s.mediaId) { order = try orders.next() }
            while let k = skip, MediaOrder.precedes(k, s.mediaId) { skip = try skips.next() }
            let current = order.flatMap { MediaOrder.same($0.mediaId, s.mediaId) ? $0 : nil }
            let skipped = skip.map { MediaOrder.same($0, s.mediaId) } ?? false
            if isTodo(s, current, skipped: skipped) {
                out.append(SkipTarget(mediaId: s.mediaId, sourceVersion: s.sourceVersion, bucketId: s.bucketId))
            }
        }
        return out
    }
}

/// 范围内照片的分页游标（按 id 字节序）。
private final class ScopeCursor {
    private let media: MediaSource
    private let pageSize: Int
    private var page: [MediaSnapshot] = []
    private var index = 0
    private var after: String?
    private var exhausted = false

    init(media: MediaSource, page: Int) {
        self.media = media
        pageSize = page
    }

    func next() async throws -> MediaSnapshot? {
        if index >= page.count {
            if exhausted { return nil }
            page = try await media.inScope(after: after, limit: pageSize)
            index = 0
            if page.count < pageSize { exhausted = true }
            guard let tail = page.last else { return nil }
            after = tail.mediaId
        }
        let s = page[index]
        index += 1
        return s
    }
}
