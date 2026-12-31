// iOS 前台防自动熄屏纯函数归约与 iOS 26+ 自动静默开传「后台继续」轻条纯投影（纯 Swift，零平台依赖）。
import Foundation

/// P-1 前台活跃传输期间防自动熄屏策略。
public enum ForegroundKeepAwakePolicy: Equatable, Sendable {
    /// 选项 A（已定案）：前台有活跃传输工作时默认延后自动锁屏；系统开启低电量模式时统一恢复系统锁屏。
    case activeTransferExceptLowPower
    /// 选项 B：仅插电或本轮由用户显式动作启动的活跃传输才延后自动锁屏（低电量模式同样统一恢复系统锁屏）。
    case pluggedInOrExplicitUserTransferOnly
}

/// 传给 `IdleTimerReducer` 的单次完整状态快照。
public struct IdleTimerInput: Equatable, Sendable {
    public var isSystemForegroundActive: Bool
    public var engineState: GlobalState
    public var hasActiveTransferWork: Bool
    public var isLowPowerMode: Bool
    public var isPluggedIn: Bool
    public var initiatedByExplicitUserAction: Bool
    public var policy: ForegroundKeepAwakePolicy

    public init(
        isSystemForegroundActive: Bool = false,
        engineState: GlobalState = .idle,
        hasActiveTransferWork: Bool = false,
        isLowPowerMode: Bool = false,
        isPluggedIn: Bool = false,
        initiatedByExplicitUserAction: Bool = false,
        policy: ForegroundKeepAwakePolicy = .activeTransferExceptLowPower
    ) {
        self.isSystemForegroundActive = isSystemForegroundActive
        self.engineState = engineState
        self.hasActiveTransferWork = hasActiveTransferWork
        self.isLowPowerMode = isLowPowerMode
        self.isPluggedIn = isPluggedIn
        self.initiatedByExplicitUserAction = initiatedByExplicitUserAction
        self.policy = policy
    }

    /// 判定当前引擎视图是否存在真实待传或正在进行的传输工作（空队列扫库不算活跃传输）。
    public static func hasActiveTransferWork(view: EngineView, hasOpenPicked: Bool) -> Bool {
        view.current != nil
            || view.fetching != nil
            || view.pending > 0
            || view.processingPicked
            || hasOpenPicked
    }
}

/// 前台防熄屏唯一纯函数归约器：低电量模式与任一非活跃/空闲/暂停/等待/空队列退出边统一优先退回 `false`。
public enum IdleTimerReducer {
    public static func shouldDisableIdleTimer(_ input: IdleTimerInput) -> Bool {
        guard input.isSystemForegroundActive,
              input.engineState == .running,
              input.hasActiveTransferWork,
              !input.isLowPowerMode else {
            return false
        }
        switch input.policy {
        case .activeTransferExceptLowPower:
            return true
        case .pluggedInOrExplicitUserTransferOnly:
            return input.isPluggedIn || input.initiatedByExplicitUserAction
        }
    }

    /// 返回脱敏可读的归约原因码，供单点写入审计日志使用。
    public static func auditReason(for input: IdleTimerInput) -> String {
        if !input.isSystemForegroundActive { return "not_foreground_active" }
        if input.isLowPowerMode { return "low_power_mode" }
        if input.engineState != .running { return "engine_\(input.engineState.rawValue.lowercased())" }
        if !input.hasActiveTransferWork { return "empty_queue" }
        switch input.policy {
        case .activeTransferExceptLowPower:
            return "active_transfer"
        case .pluggedInOrExplicitUserTransferOnly:
            if input.isPluggedIn { return "active_transfer_plugged_in" }
            if input.initiatedByExplicitUserAction { return "active_transfer_explicit" }
            return "battery_auto_transfer"
        }
    }
}

/// 隔离 `UIApplication.shared.isIdleTimerDisabled` 的可注入控制端口。
@MainActor
public protocol IdleTimerControlling: AnyObject {
    func setIdleTimerDisabled(_ disabled: Bool)
}

// MARK: - iOS 26+ 首页「后台继续」轻条纯投影与本轮实测速率估算

/// 首页主卡片 `HeroCard` 进度行下方的非阻断持续后台提示态（零弹窗）。
public enum ContinuedBackupBannerState: Equatable, Sendable {
    /// 不展示（iOS < 26、非传输中、未达门槛，或自动轮次未触发条件）。
    case hidden
    /// 自动静默开传达到门槛且尚未持有系统后台配额：展示强调底条 +「后台继续」按钮。
    case prompt
    /// 本轮已获得系统后台持续传输配额（无论显式顺手申请还是点击按钮）：安静的已生效态。
    case granted
    /// 本轮向系统申请被拒授：原地温和提示保持当前页面。
    case refused
}

/// `ContinuedBackupBannerProjection` 的纯输入快照。
public struct ContinuedBackupBannerInput: Equatable, Sendable {
    public var isSupportedOS: Bool
    public var isPaired: Bool
    public var canWrite: Bool
    public var engineState: GlobalState
    public var hasActiveTransferWork: Bool
    public var initiatedByExplicitUserAction: Bool
    public var hasContinuedTaskQuota: Bool
    public var systemRefusedThisRound: Bool
    public var remainingItems: Int
    public var currentFileBytes: Int64
    public var estimatedRemainingSeconds: TimeInterval?

    public init(
        isSupportedOS: Bool,
        isPaired: Bool = true,
        canWrite: Bool = true,
        engineState: GlobalState,
        hasActiveTransferWork: Bool,
        initiatedByExplicitUserAction: Bool = false,
        hasContinuedTaskQuota: Bool = false,
        systemRefusedThisRound: Bool = false,
        remainingItems: Int = 0,
        currentFileBytes: Int64 = 0,
        estimatedRemainingSeconds: TimeInterval? = nil
    ) {
        self.isSupportedOS = isSupportedOS
        self.isPaired = isPaired
        self.canWrite = canWrite
        self.engineState = engineState
        self.hasActiveTransferWork = hasActiveTransferWork
        self.initiatedByExplicitUserAction = initiatedByExplicitUserAction
        self.hasContinuedTaskQuota = hasContinuedTaskQuota
        self.systemRefusedThisRound = systemRefusedThisRound
        self.remainingItems = max(0, remainingItems)
        self.currentFileBytes = max(0, currentFileBytes)
        self.estimatedRemainingSeconds = estimatedRemainingSeconds
    }
}

/// 方案 1 首页非阻断引导纯投影：
/// - 仅在 iOS 26+ 且当前确实处于活跃传输轮次中生效；
/// - 一旦本轮已拿到系统后台配额，立即收成安静的 `.granted`；
/// - 若本轮系统拒授，原地展示温和的 `.refused`；
/// - 仅当本轮为自动静默开传、未持有配额且满足任一门槛（剩余 >= 50 项、单文件 >= 50 MiB、实测预计剩余 > 20 秒）时展示 `.prompt`。
public enum ContinuedBackupBannerProjection {
    public static let remainingItemsThreshold: Int = 50
    public static let singleFileBytesThreshold: Int64 = 50 * 1024 * 1024
    public static let estimatedRemainingSecondsThreshold: TimeInterval = 20.0
    /// 自动轮次触发 `.prompt` 前必须持续存在活跃传输工作的最短时长（秒），用于过滤秒过扫描与短哈希去重脉冲。
    public static let promptSustainedActiveSeconds: TimeInterval = 3.0

    public static func meetsPromptThreshold(
        remainingItems: Int,
        currentFileBytes: Int64,
        estimatedRemainingSeconds: TimeInterval?
    ) -> Bool {
        if remainingItems >= remainingItemsThreshold { return true }
        if currentFileBytes >= singleFileBytesThreshold { return true }
        if let eta = estimatedRemainingSeconds, eta.isFinite, eta > estimatedRemainingSecondsThreshold {
            return true
        }
        return false
    }

    public static func evaluate(_ input: ContinuedBackupBannerInput) -> ContinuedBackupBannerState {
        guard input.isSupportedOS,
              input.isPaired,
              input.canWrite,
              input.engineState == .running,
              input.hasActiveTransferWork else {
            return .hidden
        }
        if input.hasContinuedTaskQuota {
            return .granted
        }
        if input.systemRefusedThisRound {
            return .refused
        }
        guard !input.initiatedByExplicitUserAction else {
            return .hidden
        }
        if meetsPromptThreshold(
            remainingItems: input.remainingItems,
            currentFileBytes: input.currentFileBytes,
            estimatedRemainingSeconds: input.estimatedRemainingSeconds
        ) {
            return .prompt
        }
        return .hidden
    }
}

/// 首页持续后台轻条的 3 秒持续防抖 + 本轮单调锁稳状态机（纯值类型、可注入时钟）：
/// - 自动触发的非显式轮次必须持续存在活跃传输工作满 `3.0` 秒才允许发出 `.prompt`；
/// - 一旦当前活跃轮次发出任意非 `.hidden` 状态（`.prompt` / `.refused` / `.granted`），
///   在本轮运行期内锁稳保持，仅允许单向升级（`.prompt` -> `.refused` / `.granted`，`.refused` -> `.granted`）；
/// - 仅当离开 `.running`（进入 `.idle` / `.paused` / `.waiting`）或失去资格（断连/只读/不支持）或切换新活跃轮次时重置。
public struct ContinuedBackupBannerTracker: Equatable, Sendable {
    private var trackedCycleKey: UInt64 = 0
    private var activeWorkStartedAt: Date?
    private var latchedState: ContinuedBackupBannerState = .hidden

    public init() {}

    public mutating func reset() {
        trackedCycleKey = 0
        activeWorkStartedAt = nil
        latchedState = .hidden
    }

    public mutating func evaluate(
        _ input: ContinuedBackupBannerInput,
        cycleGeneration: UInt64,
        now: Date
    ) -> ContinuedBackupBannerState {
        guard input.isSupportedOS,
              input.isPaired,
              input.canWrite,
              input.engineState == .running else {
            reset()
            return .hidden
        }

        if cycleGeneration != trackedCycleKey {
            trackedCycleKey = cycleGeneration
            activeWorkStartedAt = nil
            latchedState = .hidden
        }

        if input.hasActiveTransferWork {
            if let started = activeWorkStartedAt {
                if now < started {
                    activeWorkStartedAt = now
                }
            } else {
                activeWorkStartedAt = now
            }
        } else {
            activeWorkStartedAt = nil
        }

        let candidate: ContinuedBackupBannerState
        if input.hasContinuedTaskQuota, input.hasActiveTransferWork || latchedState != .hidden {
            candidate = .granted
        } else if input.systemRefusedThisRound, input.hasActiveTransferWork || latchedState != .hidden {
            candidate = .refused
        } else if !input.initiatedByExplicitUserAction,
                  input.hasActiveTransferWork,
                  ContinuedBackupBannerProjection.meetsPromptThreshold(
                    remainingItems: input.remainingItems,
                    currentFileBytes: input.currentFileBytes,
                    estimatedRemainingSeconds: input.estimatedRemainingSeconds
                  ) {
            let elapsed = activeWorkStartedAt.map { now.timeIntervalSince($0) } ?? 0
            candidate = elapsed >= ContinuedBackupBannerProjection.promptSustainedActiveSeconds ? .prompt : .hidden
        } else {
            candidate = .hidden
        }

        if Self.rank(candidate) > Self.rank(latchedState) {
            latchedState = candidate
        }
        return latchedState
    }

    /// 若当前正处于未锁稳的自动轮次 3 秒防抖窗口内，返回还需等待的剩余秒数；否则返回 `nil`。
    public func remainingPromptDebounceSeconds(now: Date) -> TimeInterval? {
        guard latchedState == .hidden, let started = activeWorkStartedAt else { return nil }
        let remaining = ContinuedBackupBannerProjection.promptSustainedActiveSeconds - max(0, now.timeIntervalSince(started))
        return remaining > 0 ? remaining : nil
    }

    private static func rank(_ state: ContinuedBackupBannerState) -> Int {
        switch state {
        case .hidden: return 0
        case .prompt: return 1
        case .refused: return 2
        case .granted: return 3
        }
    }
}

/// 按本轮真实字节与完成项速率估算剩余时间（秒），仅在拥有真实测量样本后产出有效 ETA。
public struct RoundTransferRateTracker: Equatable, Sendable {
    public static let minSampleElapsedSeconds: TimeInterval = 1.0

    private var trackedCycleGeneration: UInt64 = 0
    private var roundStartedAt: Date?
    private var baselineDoneInRound: Int = 0
    private var trackedOrderId: Int64?
    private var fileSampleStartBytes: Int64 = 0
    private var fileSampleStartedAt: Date?

    public init() {}

    public mutating func reset() {
        trackedCycleGeneration = 0
        roundStartedAt = nil
        baselineDoneInRound = 0
        trackedOrderId = nil
        fileSampleStartBytes = 0
        fileSampleStartedAt = nil
    }

    /// 喂入最新引擎视图与时钟样本，返回按本轮实测速率估算的剩余秒数（尚无有效实测速率时返回 `nil`）。
    public mutating func update(
        cycleGeneration: UInt64,
        view: EngineView,
        pickedOpen: Int = 0,
        now: Date
    ) -> TimeInterval? {
        guard view.state == .running else {
            reset()
            return nil
        }
        if cycleGeneration != trackedCycleGeneration || roundStartedAt == nil {
            trackedCycleGeneration = cycleGeneration
            roundStartedAt = now
            baselineDoneInRound = max(0, view.doneThisRound)
            trackedOrderId = nil
            fileSampleStartBytes = 0
            fileSampleStartedAt = nil
        }

        var currentFileEta: TimeInterval?
        if let current = view.current, current.totalBytes > 0 {
            if trackedOrderId != current.orderId {
                trackedOrderId = current.orderId
                fileSampleStartBytes = max(0, current.bytesSent)
                fileSampleStartedAt = now
            } else if let startAt = fileSampleStartedAt {
                let elapsed = now.timeIntervalSince(startAt)
                let deltaBytes = current.bytesSent - fileSampleStartBytes
                let remainingBytes = max(0, current.totalBytes - current.bytesSent)
                if elapsed >= Self.minSampleElapsedSeconds, deltaBytes > 0, remainingBytes > 0 {
                    let bytesPerSecond = Double(deltaBytes) / elapsed
                    currentFileEta = Double(remainingBytes) / bytesPerSecond
                }
            }
        } else {
            trackedOrderId = nil
            fileSampleStartBytes = 0
            fileSampleStartedAt = nil
        }

        var batchEta: TimeInterval?
        if let roundStart = roundStartedAt {
            let elapsed = now.timeIntervalSince(roundStart)
            let completedDelta = max(0, view.doneThisRound - baselineDoneInRound)
            let remainingItems = max(0, view.pending) + max(0, pickedOpen)
            if elapsed >= Self.minSampleElapsedSeconds, completedDelta >= 1, remainingItems > 0 {
                let itemsPerSecond = Double(completedDelta) / elapsed
                batchEta = Double(remainingItems) / itemsPerSecond
            }
        }

        switch (currentFileEta, batchEta) {
        case let (a?, b?):
            return max(a, b)
        case let (a?, nil):
            return a
        case let (nil, b?):
            return b
        case (nil, nil):
            return nil
        }
    }
}
