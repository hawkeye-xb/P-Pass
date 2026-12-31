// iOS 26+ BGContinuedProcessingTask 的纯业务策略与细粒度进度计算（纯 Swift，可在 macOS host 与 iOS 模拟器单测）。
// 1. 触发策略：严格只允许当前仍在前台的用户显式动作（手选、继续/重试）提交；禁止 `.background` 切后台补提、自动备份轮次与纯后台静默唤醒提交。
// 2. 细粒度进度：每项 1000 单位，折算 iCloud 拉取（0...300）与 QUIC 分片发送（300...999 / 0...999）单调推进，防大视频被系统判 stalled。
// 3. 锁屏隐私红线：展示模型仅携带项序号、总数与百分比，结构上杜绝文件名、相册名、电脑名与节点 ID 泄露。
import Foundation

/// 持续后台任务（iOS 26+ `BGContinuedProcessingTask`）的提交来源。
public enum ContinuedBackupOrigin: Equatable, Sendable {
    /// 用户在前台手选单次传输（`picked` 入队）并启动传输。
    case foregroundPicked
    /// 用户在前台点击「继续 / 重试」启动备份。
    case foregroundUserAction
    /// 切入后台回调（`scenePhase(.background)`）：App 已离开活跃前台且不能为自动备份轮次补提，战略上禁止提交。
    case foregroundEnteringBackground
    /// 纯后台静默唤醒（`BGAppRefreshTask` / `BGProcessingTask` / `nightly`）：禁止提交持续后台任务。
    case backgroundSilentWake
}

/// 判定是否提交持续后台任务时的实时上下文快照。
public struct ContinuedBackupContext: Equatable, Sendable {
    public let isForeground: Bool
    public let isPaired: Bool
    public let phase: LoopPhase
    public let pending: Int
    public let processingPicked: Bool
    public let hasOpenPicked: Bool

    public init(
        isForeground: Bool,
        isPaired: Bool,
        phase: LoopPhase = .idle,
        pending: Int = 0,
        processingPicked: Bool = false,
        hasOpenPicked: Bool = false
    ) {
        self.isForeground = isForeground
        self.isPaired = isPaired
        self.phase = phase
        self.pending = pending
        self.processingPicked = processingPicked
        self.hasOpenPicked = hasOpenPicked
    }
}

extension PickedBatchSummary {
    /// 中断记录只用于首页提示；当前批次即使已结项，也要保留以核对新增失败。
    package var continuedBatch: Self? { interrupted ? nil : self }
}

/// 持续后台任务提交准入策略与终态归类。
public enum ContinuedBackupPolicy {
    /// 仅在已配对且严格当前前台明确用户发起路径（`.foregroundPicked` / `.foregroundUserAction`）返回 `true`；
    /// `.background` 切后台过渡（`.foregroundEnteringBackground`）、自动备份轮次、纯后台静默唤醒与非前台场景恒返回 `false`。
    public static func shouldSubmit(origin: ContinuedBackupOrigin, context: ContinuedBackupContext) -> Bool {
        guard context.isPaired, context.isForeground else { return false }
        switch origin {
        case .backgroundSilentWake, .foregroundEnteringBackground:
            return false
        case .foregroundPicked:
            return context.hasOpenPicked || context.processingPicked
        case .foregroundUserAction:
            return true
        }
    }

    /// 引擎结束或进入等待态时判定持续后台任务的收口语义：
    /// - 只读/无写权限受限（`!canWrite` / `.entitlementBlocked`）或断连（`.disconnected`）：严禁报 `.completed`，统一按 `.failed(nil)` 收口；
    /// - `.idle`：若本次追踪的手选批次存在新增失败项（`picked.failed > baselinePickedFailed`）或仍有未结项（`picked.open > 0`），必须按 `.failed(nil)` 报失败，严禁虚报 100% 完成；否则正常传完（`success: true`）；
    /// - `.paused`：用户主动暂停，干净收口不亮红叹号（`success: true`）；
    /// - `.waiting`：`.wifi` / `.battery` / `.desktopUnreachable` / `.disabled` 等非故障或瞬时网络等待干净收口（`success: true`），
    ///   避免关 Wi-Fi 或桌面暂时不可达在灵动岛留下假性黄色叹号；
    ///   仅真正不可恢复故障（如电脑满盘、权限丢失、断开配对、协议不兼容与存储/错误态）报 `false`。
    public static func outcome(
        for view: EngineView,
        trackedPicked: PickedBatchSummary? = nil,
        baselinePickedFailed: Int = 0,
        settleReason: FlowEngine.CycleSettleReason = .none,
        canWrite: Bool = true,
        hasOpenPicked: Bool = false
    ) -> ContinuedBackupOutcome {
        if !canWrite || settleReason == .entitlementBlocked || settleReason == .disconnected {
            return .failed(nil)
        }
        switch view.state {
        case .idle:
            if let picked = trackedPicked?.continuedBatch, picked.failed > baselinePickedFailed || picked.open > 0 {
                return .failed(nil)
            }
            return .completed
        case .paused:
            return .pausedByUser
        case .waiting:
            guard let reason = view.waitReason else {
                return .failed(nil)
            }
            switch reason {
            case .wifi, .battery, .desktopUnreachable:
                if (trackedPicked?.continuedBatch?.open ?? 0) > 0 || hasOpenPicked {
                    return .waitingRequiresForeground(reason)
                }
                return .waitingNonFault(reason)
            case .disabled:
                return .waitingNonFault(reason)
            case .executionBlocked, .notPaired,
                 .desktopStorageFull, .desktopLibraryUnavailable, .desktopStorageError,
                 .desktopInternal, .phoneOutdated, .desktopOutdated,
                 .unexpectedError, .originalUnavailable, .localStorageFull, .sourceUnavailable:
                return .failed(reason)
            }
        case .running:
            return .failed(view.waitReason)
        }
    }

    /// 当持续任务请求尚处于未启动的 `pending` 阶段时，判断是否应立即撤销。
    /// - 只读受限（`!canWrite` / `.entitlementBlocked`）：立即撤单并记为 `.failed(nil)`，严禁借手选未传完继续接力；
    /// - `.idle` 且无合法手选接力、`paused`、除 `.executionBlocked` 外的 `.waiting`：立即撤销（若本次手选存在失败/未结项则返回 `.failed(nil)`）；
    /// - `.idle` 且明确允许手选接力（`hasOpenPicked && allowsPickedBackgroundHandoff`）或 `.waiting(.executionBlocked)`：保留等待接力。
    public static func shouldCancelPending(
        view: EngineView,
        hasOpenPicked: Bool,
        trackedPicked: PickedBatchSummary? = nil,
        baselinePickedFailed: Int = 0,
        settleReason: FlowEngine.CycleSettleReason = .none,
        canWrite: Bool = true,
        allowsPickedBackgroundHandoff: Bool = true,
        hasOpenPickedForWaiting: Bool = false
    ) -> ContinuedBackupOutcome? {
        if !canWrite || settleReason == .entitlementBlocked {
            return .failed(nil)
        }
        switch view.state {
        case .running:
            return nil
        case .idle:
            if hasOpenPicked && allowsPickedBackgroundHandoff { return nil }
            return outcome(
                for: view,
                trackedPicked: trackedPicked,
                baselinePickedFailed: baselinePickedFailed,
                settleReason: settleReason,
                canWrite: canWrite
            )
        case .paused:
            return .pausedByUser
        case .waiting:
            if view.waitReason == .executionBlocked {
                return nil
            }
            return outcome(
                for: view,
                trackedPicked: trackedPicked,
                baselinePickedFailed: baselinePickedFailed,
                settleReason: settleReason,
                canWrite: canWrite,
                hasOpenPicked: hasOpenPickedForWaiting
            )
        }
    }
}

/// 持续后台任务的展示阶段（仅控制脱敏标题/副标题语义，不暴露敏感明细）。
public enum ContinuedBackupDisplayPhase: Equatable, Sendable {
    case inProgress
    case completed
    case paused
    case waiting
    case waitingRequiresForeground
}

/// 持续后台任务终态分类。
public enum ContinuedBackupOutcome: Equatable, Sendable {
    case completed
    case pausedByUser
    case waitingNonFault(WaitReason)
    case waitingRequiresForeground(WaitReason)
    case failed(WaitReason?)

    /// 上报给 `BGTask.setTaskCompleted(success:)` 的布尔值：仅真实故障或被系统打断报 `false`。
    public var taskSucceeded: Bool {
        switch self {
        case .completed, .pausedByUser, .waitingNonFault, .waitingRequiresForeground:
            return true
        case .failed:
            return false
        }
    }
}

/// 持续后台任务的进行中子阶段（通用脱敏阶段词，不含文件名或路径）。
public enum ContinuedBackupDisplaySubstage: Equatable, Sendable {
    case preparing
    case sending
    case verifyingOnDesktop
}

/// 锁屏与灵动岛展示的脱敏进度数据：类型上不携带原图文件名、相册名、电脑名或节点 ID。
public struct ContinuedBackupDisplay: Equatable, Sendable {
    /// 当前正在备份第几项（1...totalItems）。
    public let currentItemIndex: Int
    /// 总项数（至少为 1）。
    public let totalItems: Int
    /// 总体完成百分比（0...100）。
    public let percent: Int
    /// 当前展示阶段。
    public let phase: ContinuedBackupDisplayPhase
    /// 进行中子阶段（仅 `.inProgress` 时有意义，默认 `.sending`）。
    public let substage: ContinuedBackupDisplaySubstage

    public init(
        currentItemIndex: Int,
        totalItems: Int,
        percent: Int,
        phase: ContinuedBackupDisplayPhase = .inProgress,
        substage: ContinuedBackupDisplaySubstage = .sending
    ) {
        let safeTotal = max(totalItems, 1)
        self.totalItems = safeTotal
        self.currentItemIndex = min(max(currentItemIndex, 1), safeTotal)
        self.percent = min(max(percent, 0), 100)
        self.phase = phase
        self.substage = substage
    }

    /// 构造终态脱敏展示数据（故障沿用暂停文案，成功与否仍按 outcome 上报）。
    public static func terminal(
        for outcome: ContinuedBackupOutcome,
        totalItems: Int,
        currentItemIndex: Int,
        percent: Int
    ) -> ContinuedBackupDisplay? {
        switch outcome {
        case .completed:
            return ContinuedBackupDisplay(currentItemIndex: totalItems, totalItems: totalItems, percent: 100, phase: .completed)
        case .pausedByUser, .failed:
            return ContinuedBackupDisplay(currentItemIndex: currentItemIndex, totalItems: totalItems, percent: percent, phase: .paused)
        case .waitingNonFault(let reason):
            let phase: ContinuedBackupDisplayPhase = reason == .disabled ? .paused : .waiting
            return ContinuedBackupDisplay(currentItemIndex: currentItemIndex, totalItems: totalItems, percent: percent, phase: phase)
        case .waitingRequiresForeground:
            return ContinuedBackupDisplay(currentItemIndex: currentItemIndex, totalItems: totalItems, percent: percent, phase: .waitingRequiresForeground)
        }
    }
}

/// 持续后台任务当前会话的工作范围：纯手选轮次绝不计入自动备份待办。
public enum ContinuedBackupWorkScope: Equatable, Sendable {
    case pickedOnly
    case includesAuto
}

/// 默认脱敏文案格式化器（无宿主本地化资源时的安全回退；宿主 App 注入 `L.s` / `L.f` 本地化闭包）。
public enum ContinuedBackupCopy {
    public static func defaultFormat(_ display: ContinuedBackupDisplay) -> (title: String, subtitle: String) {
        switch display.phase {
        case .inProgress:
            let subtitle: String
            switch display.substage {
            case .preparing:
                subtitle = "Preparing item \(display.currentItemIndex) of \(display.totalItems) · \(display.percent)%"
            case .sending:
                subtitle = "Backing up item \(display.currentItemIndex) of \(display.totalItems) · \(display.percent)%"
            case .verifyingOnDesktop:
                subtitle = "Waiting for computer to confirm \(display.currentItemIndex) of \(display.totalItems) · \(display.percent)%"
            }
            return (
                title: "Backing up photos",
                subtitle: subtitle
            )
        case .completed:
            return (
                title: "Backup complete",
                subtitle: "Completed \(display.totalItems) of \(display.totalItems) · 100%"
            )
        case .paused:
            return (
                title: "Backup paused",
                subtitle: "Resume anytime in P-Pass"
            )
        case .waiting:
            return (
                title: "Backup paused",
                subtitle: "Will resume automatically when ready"
            )
        case .waitingRequiresForeground:
            return (
                title: "Backup paused",
                subtitle: "Return to P-Pass to resume"
            )
        }
    }
}

/// 一次进度计算所需的纯输入快照。
/// `completedItems` 仅计持久确认成功数（绝不含失败项）；`failedItems` 单独保留以防止末条失败被算成 100% 完成。
public struct ContinuedBackupSnapshot: Equatable, Sendable {
    public let completedItems: Int
    public let failedItems: Int
    public let totalItems: Int
    public let fetching: FetchingItem?
    public let current: CurrentItem?

    public var settledItems: Int { completedItems + failedItems }

    public init(
        completedItems: Int,
        failedItems: Int = 0,
        totalItems: Int,
        fetching: FetchingItem? = nil,
        current: CurrentItem? = nil
    ) {
        self.completedItems = max(0, completedItems)
        self.failedItems = max(0, failedItems)
        self.totalItems = max(1, totalItems)
        self.fetching = fetching
        self.current = current
    }

    /// 从引擎视图与手选批次汇总提取进度快照（`scope == .pickedOnly` 时严格屏蔽自动待办，绝不叠加自动总数/完成数；
    /// 手选已完成数仅计 `confirmedCount = delivered + alreadyThere`，将 `failed` 与持久确认严格分离）。
    public static func from(
        view: EngineView,
        picked: PickedBatchSummary? = nil,
        includeSettledPicked: Bool = false,
        scope: ContinuedBackupWorkScope = .includesAuto
    ) -> ContinuedBackupSnapshot {
        let autoDone: Int
        let autoPending: Int
        switch scope {
        case .pickedOnly:
            autoDone = 0
            autoPending = 0
        case .includesAuto:
            autoDone = max(0, view.doneThisRound)
            autoPending = max(0, view.pending)
        }
        let pickedConfirmed: Int
        let pickedFailed: Int
        let pickedOpen: Int
        if let p = picked?.continuedBatch, scope == .pickedOnly || p.open > 0 || view.processingPicked || includeSettledPicked {
            pickedConfirmed = max(0, p.confirmedCount)
            pickedFailed = max(0, p.failed)
            pickedOpen = max(0, p.open)
        } else {
            pickedConfirmed = 0
            pickedFailed = 0
            pickedOpen = 0
        }
        let completed = autoDone + pickedConfirmed
        let remaining = autoPending + pickedOpen
        let total = max(completed + pickedFailed + remaining, 1)
        return ContinuedBackupSnapshot(
            completedItems: completed,
            failedItems: pickedFailed,
            totalItems: total,
            fetching: view.fetching,
            current: view.current
        )
    }
}

/// 细粒度进度换算结果。
public struct ContinuedBackupProgressUpdate: Equatable, Sendable {
    public let totalUnitCount: Int64
    public let completedUnitCount: Int64
    public let display: ContinuedBackupDisplay
    /// 经过文案变化判重与时间节流后，本次是否需要调用 `task.updateTitle(_:subtitle:)`。
    public let shouldUpdateTitle: Bool
}

/// 细粒度进度跟踪器（基于真实本机边界，零假时钟自增）：
/// - `totalUnitCount = Int64(max(totalItems, 1)) * 1000`
/// - 本地准备占 `0...150`，iCloud 原图拉取占 `0...300`；
/// - QUIC 分片发送按真实 `bytesSent / totalBytes` 封顶 `920`（本地发完进入等待电脑确认段固定停在 `920`）；
/// - 仅在四字段持久回执校验通过且手机账本确认（`completedItems` 增加）后才推进至 `1000`；
/// - 单调递增不倒退，防止大视频传输中因 `completedUnitCount` 回卷误触系统异常判定。
public final class ContinuedBackupProgressTracker: @unchecked Sendable {
    public static let unitsPerItem: Int64 = 1_000
    public static let localPrepareCap: Int64 = 150
    public static let iCloudFetchWeight: Double = 300.0
    public static let sendCapUnits: Int64 = 920
    public static let sendWeightAfterICloud: Double = 620.0
    public static let defaultTitleThrottleInterval: TimeInterval = 1.0

    private let lock = NSLock()
    private let titleThrottleInterval: TimeInterval
    private var maxTotalItems: Int
    private var maxCompletedUnits: Int64 = 0
    private var lastCompletedItems: Int = 0
    private var lastSettledItems: Int = 0
    private var lastFetchingMediaId: String?
    private var currentItemUsedICloud = false
    private var sessionHadPicked = false
    private var workScope: ContinuedBackupWorkScope
    private var lastDisplay: ContinuedBackupDisplay?
    private var lastTitleUpdateAt: Date?

    public init(
        initialTotalItems: Int = 1,
        initialSessionHadPicked: Bool = false,
        workScope: ContinuedBackupWorkScope = .includesAuto,
        titleThrottleInterval: TimeInterval = defaultTitleThrottleInterval
    ) {
        self.maxTotalItems = max(initialTotalItems, 1)
        self.sessionHadPicked = initialSessionHadPicked
        self.workScope = workScope
        self.titleThrottleInterval = titleThrottleInterval
    }

    /// 同一持续任务会话中途收到用户手动「继续/重试」等含自动备份请求或开始传输自动项时升级工作范围。
    public func upgradeToIncludesAuto() {
        lock.lock()
        workScope = .includesAuto
        lock.unlock()
    }

    /// 混合继续请求因切后台缩窄为仅传原手选批次接力时，切换工作范围并按该手选批次重算进度总数与持久确认基线，防止将未传输的自动待办或失败项标成 100%。
    @discardableResult
    public func narrowToPickedOnly(picked: PickedBatchSummary?, now: Date = Date()) -> ContinuedBackupProgressUpdate {
        lock.lock()
        workScope = .pickedOnly
        sessionHadPicked = true
        let picked = picked?.continuedBatch
        let total = max(picked?.total ?? 1, 1)
        let confirmed = min(max(picked?.confirmedCount ?? 0, 0), total)
        let settled = min(max(picked?.settled ?? 0, 0), total)
        maxTotalItems = total
        lastCompletedItems = confirmed
        lastSettledItems = settled
        lastFetchingMediaId = nil
        currentItemUsedICloud = false
        let totalUnits = Int64(total) * Self.unitsPerItem
        let units = min(totalUnits, Int64(confirmed) * Self.unitsPerItem)
        maxCompletedUnits = units
        let currentItemIndex = min(settled + 1, total)
        let percent = Int((Double(units) * 100.0 / Double(totalUnits)).rounded(.down))
        let display = ContinuedBackupDisplay(currentItemIndex: currentItemIndex, totalItems: total, percent: percent)
        lastDisplay = display
        lastTitleUpdateAt = now
        lock.unlock()
        return ContinuedBackupProgressUpdate(
            totalUnitCount: totalUnits,
            completedUnitCount: units,
            display: display,
            shouldUpdateTitle: true
        )
    }

    public func update(view: EngineView, picked: PickedBatchSummary? = nil, now: Date = Date()) -> ContinuedBackupProgressUpdate {
        let isAutoTransferActive: Bool = {
            guard view.state == .running, !view.processingPicked else { return false }
            if let current = view.current, current.orderId < PickedQueue.sequenceBase {
                return true
            }
            if let fetching = view.fetching, !fetching.mediaId.hasPrefix("picked-") {
                return true
            }
            return false
        }()
        lock.lock()
        if let p = picked, p.open > 0 || view.processingPicked {
            sessionHadPicked = true
        }
        if workScope == .pickedOnly && isAutoTransferActive {
            workScope = .includesAuto
        }
        let hadPicked = sessionHadPicked
        let scope = workScope
        lock.unlock()
        let snapshot = ContinuedBackupSnapshot.from(view: view, picked: picked, includeSettledPicked: hadPicked, scope: scope)
        return update(snapshot: snapshot, now: now)
    }

    public func update(snapshot: ContinuedBackupSnapshot, now: Date = Date()) -> ContinuedBackupProgressUpdate {
        lock.lock()
        defer { lock.unlock() }

        let totalItems = max(maxTotalItems, snapshot.totalItems, snapshot.settledItems, 1)
        maxTotalItems = totalItems
        let totalUnits = Int64(totalItems) * Self.unitsPerItem

        if snapshot.completedItems != lastCompletedItems || snapshot.settledItems != lastSettledItems {
            lastCompletedItems = snapshot.completedItems
            lastSettledItems = snapshot.settledItems
            lastFetchingMediaId = nil
            currentItemUsedICloud = false
        } else if let fetching = snapshot.fetching, let prevId = lastFetchingMediaId, prevId != fetching.mediaId {
            // 同一 completedItems 下切换到另一项（如前一项失败/跳过），重置单条 iCloud 阶段标记。
            lastFetchingMediaId = fetching.mediaId
            currentItemUsedICloud = false
        }

        let subUnits: Int64
        let substage: ContinuedBackupDisplaySubstage
        if let fetching = snapshot.fetching {
            lastFetchingMediaId = fetching.mediaId
            substage = .preparing
            if fetching.fromICloud {
                currentItemUsedICloud = true
                if let fraction = fetching.fraction {
                    let clamped = min(max(fraction, 0.0), 1.0)
                    subUnits = Int64((clamped * Self.iCloudFetchWeight).rounded())
                } else {
                    subUnits = 10
                }
            } else if let fraction = fetching.fraction {
                let clamped = min(max(fraction, 0.0), 1.0)
                subUnits = min(Int64((clamped * Double(Self.localPrepareCap)).rounded()), Self.localPrepareCap)
            } else {
                subUnits = 10
            }
        } else if let current = snapshot.current {
            if current.totalBytes > 0 {
                let fraction = min(max(Double(current.bytesSent) / Double(current.totalBytes), 0.0), 1.0)
                let raw: Int64
                if currentItemUsedICloud {
                    raw = Int64(Self.iCloudFetchWeight) + Int64((fraction * Self.sendWeightAfterICloud).rounded())
                } else {
                    raw = Int64((fraction * Double(Self.sendCapUnits)).rounded())
                }
                subUnits = min(raw, Self.sendCapUnits)
                substage = current.bytesSent >= current.totalBytes ? .verifyingOnDesktop : .sending
            } else {
                subUnits = currentItemUsedICloud ? Int64(Self.iCloudFetchWeight) : 0
                substage = .sending
            }
        } else {
            subUnits = 0
            substage = .sending
        }

        let rawUnits = Int64(snapshot.completedItems) * Self.unitsPerItem + subUnits
        let clampedUnits = min(totalUnits, max(maxCompletedUnits, rawUnits))
        maxCompletedUnits = clampedUnits

        let currentItemIndex = min(snapshot.settledItems + 1, totalItems)
        let percent = Int((Double(clampedUnits) * 100.0 / Double(totalUnits)).rounded(.down))
        let display = ContinuedBackupDisplay(
            currentItemIndex: currentItemIndex,
            totalItems: totalItems,
            percent: percent,
            phase: .inProgress,
            substage: substage
        )

        let shouldUpdateTitle: Bool
        if lastDisplay == nil {
            shouldUpdateTitle = true
        } else if display == lastDisplay {
            shouldUpdateTitle = false
        } else if display.currentItemIndex != lastDisplay?.currentItemIndex
            || display.totalItems != lastDisplay?.totalItems
            || display.substage != lastDisplay?.substage {
            shouldUpdateTitle = true
        } else if let lastAt = lastTitleUpdateAt {
            shouldUpdateTitle = now.timeIntervalSince(lastAt) >= titleThrottleInterval
        } else {
            shouldUpdateTitle = true
        }
        if shouldUpdateTitle {
            lastDisplay = display
            lastTitleUpdateAt = now
        }

        return ContinuedBackupProgressUpdate(
            totalUnitCount: totalUnits,
            completedUnitCount: clampedUnits,
            display: display,
            shouldUpdateTitle: shouldUpdateTitle
        )
    }

    /// 正常收尾时推进到 100% 并返回完成态脱敏展示模型。
    public func completeAll() -> (totalUnitCount: Int64, completedUnitCount: Int64, display: ContinuedBackupDisplay) {
        lock.lock()
        defer { lock.unlock() }
        let totalUnits = Int64(maxTotalItems) * Self.unitsPerItem
        maxCompletedUnits = totalUnits
        let display = ContinuedBackupDisplay(
            currentItemIndex: maxTotalItems,
            totalItems: maxTotalItems,
            percent: 100,
            phase: .completed
        )
        lastDisplay = display
        return (totalUnits, totalUnits, display)
    }

    /// 根据引擎终态构造绕过节流的收口展示模型；故障沿用暂停文案，成功与否仍按 outcome 上报。
    public func terminalDisplay(for outcome: ContinuedBackupOutcome) -> ContinuedBackupDisplay? {
        lock.lock()
        defer { lock.unlock() }
        let totalItems = max(maxTotalItems, 1)
        let totalUnits = Int64(totalItems) * Self.unitsPerItem
        let currentItemIndex = min(lastSettledItems + 1, totalItems)
        let percent = Int((Double(maxCompletedUnits) * 100.0 / Double(totalUnits)).rounded(.down))
        return ContinuedBackupDisplay.terminal(
            for: outcome,
            totalItems: totalItems,
            currentItemIndex: currentItemIndex,
            percent: percent
        )
    }
}
