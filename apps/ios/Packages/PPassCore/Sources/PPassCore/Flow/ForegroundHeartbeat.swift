// 前台轻心跳：进前台立即发一次 hello，之后每 30 秒一次；退后台/锁屏即停。
// 应答成功记可达并唤醒引擎；not_paired/not_authorized 触发配对失效；其余错误记不可达（版本不兼容单独记录）。
import Foundation

/// 可达性账本写口（「失联 N 天」哨兵口径）。
public protocol ReachabilityLedger: Sendable {
    func recordReachable(now: Int64) throws
    func recordUnreachable() throws
}

extension SentinelStore: ReachabilityLedger {}

/// start / stop / onNetworkChanged 是同步的（App 层在 scenePhase 与网络路径回调里直接调，调用顺序即生效顺序，不会被异步调度打乱）。
public final class ForegroundHeartbeat: @unchecked Sendable {
    /// 30 秒：桌面侧 2 分钟窗口能容 4 拍，锁屏瞬间不误判离线。
    public static let intervalMs: Int64 = 30_000
    /// 5 秒：前台处于桌面不可达等待态时加密探活，缩短恢复等待窗口。
    public static let waitingIntervalMs: Int64 = 5_000
    /// 切网后短补拍序列（1.5s，若仍不可达再 4s），避开 Wi-Fi 刚开 0ms 抢跑 DHCP/路由未就绪。
    public static let networkRecoveryDelaysMs: [Int64] = [1_500, 4_000]

    private enum BeatOutcome {
        case reachable
        case unreachable
        case stopRecovery
        case skipped
    }

    private let desktop: FlowDesktop
    private let currentPairingId: @Sendable () -> String?
    private let ledger: ReachabilityLedger
    private let now: @Sendable () -> Int64
    private let onReachable: @Sendable () async -> Void
    private let onPairingLost: @Sendable (_ pairingId: String, _ failure: DesktopRejected) async -> Void
    private let logger: CoreLogger
    private let intervalMs: Int64
    private let waitingIntervalMs: Int64
    private let networkRecoveryDelaysMs: [Int64]
    private let isWaitingForDesktop: @Sendable () -> Bool
    private let helloTimeoutMs: Int64
    private let sleep: @Sendable (Int64) async throws -> Void
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    /// 上一拍是否可达（nil = 这次前台还没拍过）。只用来让日志在状态变化时说一句，不每 30 秒刷一行。
    private var lastReachable: Bool?

    /// [currentPairingId] 为 nil = 没有有效配对（未配对 / 已记失效），这一拍直接跳过。
    public init(desktop: FlowDesktop,
                currentPairingId: @escaping @Sendable () -> String?,
                ledger: ReachabilityLedger,
                now: @escaping @Sendable () -> Int64,
                onReachable: @escaping @Sendable () async -> Void,
                onPairingLost: @escaping @Sendable (_ pairingId: String, _ failure: DesktopRejected) async -> Void,
                logger: CoreLogger,
                intervalMs: Int64 = ForegroundHeartbeat.intervalMs,
                waitingIntervalMs: Int64 = ForegroundHeartbeat.waitingIntervalMs,
                networkRecoveryDelaysMs: [Int64] = ForegroundHeartbeat.networkRecoveryDelaysMs,
                isWaitingForDesktop: @escaping @Sendable () -> Bool = { false },
                helloTimeoutMs: Int64 = 20_000,
                sleep: (@Sendable (Int64) async throws -> Void)? = nil) {
        self.desktop = desktop
        self.currentPairingId = currentPairingId
        self.ledger = ledger
        self.now = now
        self.onReachable = onReachable
        self.onPairingLost = onPairingLost
        self.logger = logger
        self.intervalMs = intervalMs
        self.waitingIntervalMs = waitingIntervalMs
        self.networkRecoveryDelaysMs = networkRecoveryDelaysMs
        self.isWaitingForDesktop = isWaitingForDesktop
        self.helloTimeoutMs = helloTimeoutMs
        self.sleep = sleep ?? { try await taskSleepMs($0) }
    }

    /// 前台开始：立即拍一拍，然后按等待加密（5s）或常规周期（30s）循环。已在跑则什么都不做。
    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        lastReachable = nil
        task = makeLoopTask(recoveryDelays: nil)
    }

    /// 网络路径变化：仅在前台心跳已启动时，打断旧睡眠或卡在旧死连接上的 20s hello，按短补拍序列快速探活后回归正常循环。
    public func onNetworkChanged() {
        lock.lock(); defer { lock.unlock() }
        guard let existing = task else { return }
        existing.cancel()
        task = makeLoopTask(recoveryDelays: networkRecoveryDelaysMs)
    }

    /// 退后台 / 锁屏：停循环，取消挂起中的等待与在途 hello。
    public func stop() {
        lock.lock(); defer { lock.unlock() }
        task?.cancel()
        task = nil
    }

    private func makeLoopTask(recoveryDelays: [Int64]?) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            if let recoveryDelays {
                for delay in recoveryDelays {
                    if Task.isCancelled { return }
                    if delay > 0 {
                        do { try await self.sleep(delay) } catch { return }
                    }
                    if Task.isCancelled { return }
                    let outcome = await self.beat()
                    if outcome != .unreachable { break }
                }
            } else {
                _ = await self.beat()
            }
            while !Task.isCancelled {
                let delay = self.isWaitingForDesktop() ? self.waitingIntervalMs : self.intervalMs
                do { try await self.sleep(delay) } catch { return }
                if Task.isCancelled { return }
                _ = await self.beat()
            }
        }
    }

    private func beat() async -> BeatOutcome {
        guard let pairingId = currentPairingId() else { return .skipped }
        let outcome = await boundedWait(helloTimeoutMs, sleep: sleep, cancelOnTaskCancellation: true) { [desktop] in try await desktop.hello() }
        // 已退后台或被切网取消：这一拍的结果不再有意义（不叫醒引擎、不写账）。
        if Task.isCancelled { return .skipped }
        switch outcome {
        case .success?:
            await markReachable()
            return .reachable
        case let .failure(rejected as DesktopRejected)?:
            if case let .versionMismatch(side) = rejected.reasonClass {
                // 版本不兼容：既非配对失效也不唤醒引擎，由下次握手展示原因。
                logger.log("Heartbeat hello rejected: \(rejected.reason) → \(side.rawValue) outdated; not waking the engine")
                return .stopRecovery
            } else if rejected.isPairingLost {
                logger.log("Heartbeat hello rejected: \(rejected.reason) → pairing lost")
                await onPairingLost(pairingId, rejected)
                return .stopRecovery
            } else {
                // 对端在答话，只是拒了别的：算可达（与 Android 同）。
                logger.log("Heartbeat hello rejected: \(rejected.reason) (desktop reachable)")
                await markReachable()
                return .reachable
            }
        case let .failure(error)?:
            logger.log("Heartbeat hello failed: \(error)")
            markUnreachable()
            return .unreachable
        case nil:
            logger.log("Heartbeat hello timed out (\(helloTimeoutMs)ms)")
            markUnreachable()
            return .unreachable
        }
    }

    private func noteReachability(_ reachable: Bool) {
        lock.lock(); defer { lock.unlock() }
        if lastReachable != reachable { logger.log("Heartbeat desktop \(reachable ? "reachable" : "unreachable") (was \(lastReachable.map { $0 ? "reachable" : "unreachable" } ?? "unknown"))") }
        lastReachable = reachable
    }

    private func markReachable() async {
        noteReachability(true)
        do { try ledger.recordReachable(now: now()) } catch { logger.log("Heartbeat recordReachable failed: \(error)") }
        await onReachable()
    }

    private func markUnreachable() {
        noteReachability(false)
        do { try ledger.recordUnreachable() } catch { logger.log("Heartbeat recordUnreachable failed: \(error)") }
    }
}
