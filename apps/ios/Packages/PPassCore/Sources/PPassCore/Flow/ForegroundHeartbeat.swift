// 前台轻心跳：进前台立即发一次 hello，之后每 30 秒一次；退后台/锁屏即停。
// 应答成功记可达并唤醒引擎；not_paired/not_authorized 触发配对失效；其余错误记不可达（版本不兼容单独记录）。
import Foundation

/// 可达性账本写口（「失联 N 天」哨兵口径）。
public protocol ReachabilityLedger: Sendable {
    func recordReachable(now: Int64) throws
    func recordUnreachable() throws
}

extension SentinelStore: ReachabilityLedger {}

/// start / stop 是同步的（App 层在 scenePhase 回调里直接调，调用顺序即生效顺序，不会被异步调度打乱）。
public final class ForegroundHeartbeat: @unchecked Sendable {
    /// 30 秒：桌面侧 2 分钟窗口能容 4 拍，锁屏瞬间不误判离线。
    public static let intervalMs: Int64 = 30_000

    private let desktop: FlowDesktop
    private let currentPairingId: @Sendable () -> String?
    private let ledger: ReachabilityLedger
    private let now: @Sendable () -> Int64
    private let onReachable: @Sendable () async -> Void
    private let onPairingLost: @Sendable (_ pairingId: String, _ failure: DesktopRejected) async -> Void
    private let logger: CoreLogger
    private let intervalMs: Int64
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
        self.helloTimeoutMs = helloTimeoutMs
        self.sleep = sleep ?? { try await taskSleepMs($0) }
    }

    /// 前台开始：立即拍一拍，然后每 [intervalMs] 一拍。已在跑则什么都不做。
    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        lastReachable = nil
        task = Task { [weak self] in
            await self?.beat()
            while !Task.isCancelled {
                guard let self else { return }
                do { try await self.sleep(self.intervalMs) } catch { return }
                if Task.isCancelled { return }
                await self.beat()
            }
        }
    }

    /// 退后台 / 锁屏：停循环，取消挂起中的等待。
    public func stop() {
        lock.lock(); defer { lock.unlock() }
        task?.cancel()
        task = nil
    }

    private func beat() async {
        guard let pairingId = currentPairingId() else { return }
        let outcome = await boundedWait(helloTimeoutMs, sleep: sleep) { [desktop] in try await desktop.hello() }
        // 已退后台：这一拍的结果不再有意义（不叫醒引擎、不写账）。
        if Task.isCancelled { return }
        switch outcome {
        case .success?:
            await markReachable()
        case let .failure(rejected as DesktopRejected)?:
            if case let .versionMismatch(side) = rejected.reasonClass {
                // 版本不兼容：既非配对失效也不唤醒引擎，由下次握手展示原因。
                logger.log("Heartbeat hello rejected: \(rejected.reason) → \(side.rawValue) outdated; not waking the engine")
            } else if rejected.isPairingLost {
                logger.log("Heartbeat hello rejected: \(rejected.reason) → pairing lost")
                await onPairingLost(pairingId, rejected)
            } else {
                // 对端在答话，只是拒了别的：算可达（与 Android 同）。
                logger.log("Heartbeat hello rejected: \(rejected.reason) (desktop reachable)")
                await markReachable()
            }
        case let .failure(error)?:
            logger.log("Heartbeat hello failed: \(error)")
            markUnreachable()
        case nil:
            logger.log("Heartbeat hello timed out (\(helloTimeoutMs)ms)")
            markUnreachable()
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
