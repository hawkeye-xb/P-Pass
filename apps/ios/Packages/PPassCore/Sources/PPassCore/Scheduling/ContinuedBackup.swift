// iOS 26+ BGContinuedProcessingTask 的纯业务策略与细粒度进度计算（纯 Swift，可在 macOS host 与 iOS 模拟器单测）。
// 1. 触发策略：严格只允许前台用户发起或前台传输中切后台瞬间提交；禁止纯后台静默唤醒提交。
// 2. 细粒度进度：每项 1000 单位，折算 iCloud 拉取（0...300）与 QUIC 分片发送（300...999 / 0...999）单调推进，防大视频被系统判 stalled。
// 3. 锁屏隐私红线：展示模型仅携带项序号、总数与百分比，结构上杜绝文件名、相册名、电脑名与节点 ID 泄露。
import Foundation

/// 持续后台任务（iOS 26+ `BGContinuedProcessingTask`）的提交来源。
public enum ContinuedBackupOrigin: Equatable, Sendable {
    /// 用户在前台手选单次传输（`picked` 入队）并启动传输。
    case foregroundPicked
    /// 用户在前台点击「继续 / 重试」启动备份。
    case foregroundUserAction
    /// App 处于前台正在传输（`status.phase == .running` 且 `pending > 0` 或 `processingPicked`）切入后台瞬间。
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

/// 持续后台任务提交准入策略。
public enum ContinuedBackupPolicy {
    /// 仅在已配对且严格前台用户发起路径返回 `true`；纯后台静默唤醒与非前台场景恒返回 `false`。
    public static func shouldSubmit(origin: ContinuedBackupOrigin, context: ContinuedBackupContext) -> Bool {
        guard context.isPaired, context.isForeground else { return false }
        switch origin {
        case .backgroundSilentWake:
            return false
        case .foregroundPicked:
            return context.hasOpenPicked || context.processingPicked
        case .foregroundUserAction:
            return true
        case .foregroundEnteringBackground:
            return context.phase == .running && (context.pending > 0 || context.processingPicked)
        }
    }
}

/// 锁屏与灵动岛展示的脱敏进度数据：类型上不携带原图文件名、相册名、电脑名或节点 ID。
public struct ContinuedBackupDisplay: Equatable, Sendable {
    /// 当前正在备份第几项（1...totalItems）。
    public let currentItemIndex: Int
    /// 总项数（至少为 1）。
    public let totalItems: Int
    /// 总体完成百分比（0...100）。
    public let percent: Int

    public init(currentItemIndex: Int, totalItems: Int, percent: Int) {
        let safeTotal = max(totalItems, 1)
        self.totalItems = safeTotal
        self.currentItemIndex = min(max(currentItemIndex, 1), safeTotal)
        self.percent = min(max(percent, 0), 100)
    }
}

/// 默认脱敏文案格式化器（无宿主本地化资源时的安全回退；宿主 App 注入 `L.s` / `L.f` 本地化闭包）。
public enum ContinuedBackupCopy {
    public static func defaultFormat(_ display: ContinuedBackupDisplay) -> (title: String, subtitle: String) {
        (
            title: "Backing up photos",
            subtitle: "Backing up item \(display.currentItemIndex) of \(display.totalItems) · \(display.percent)%"
        )
    }
}

/// 一次进度计算所需的纯输入快照。
public struct ContinuedBackupSnapshot: Equatable, Sendable {
    public let completedItems: Int
    public let totalItems: Int
    public let fetching: FetchingItem?
    public let current: CurrentItem?

    public init(completedItems: Int, totalItems: Int, fetching: FetchingItem? = nil, current: CurrentItem? = nil) {
        self.completedItems = max(0, completedItems)
        self.totalItems = max(1, totalItems)
        self.fetching = fetching
        self.current = current
    }

    /// 从引擎视图与手选批次汇总提取进度快照。
    public static func from(
        view: EngineView,
        picked: PickedBatchSummary? = nil,
        includeSettledPicked: Bool = false
    ) -> ContinuedBackupSnapshot {
        let autoDone = max(0, view.doneThisRound)
        let autoPending = max(0, view.pending)
        let pickedDone: Int
        let pickedOpen: Int
        if let p = picked, p.open > 0 || view.processingPicked || includeSettledPicked {
            pickedDone = max(0, p.settled)
            pickedOpen = max(0, p.open)
        } else {
            pickedDone = 0
            pickedOpen = 0
        }
        let completed = autoDone + pickedDone
        let remaining = autoPending + pickedOpen
        let total = max(completed + remaining, 1)
        return ContinuedBackupSnapshot(
            completedItems: completed,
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

/// 细粒度进度跟踪器：
/// - `totalUnitCount = Int64(max(totalItems, 1)) * 1000`
/// - iCloud 原图拉取阶段占当前项 `0...300` 单位，QUIC 分片发送阶段占 `300...999`（本地原图直接占 `0...999`）
/// - 单调递增不倒退，防止大视频传输中因 `completedUnitCount` 停滞被系统判 stalled 强杀。
public final class ContinuedBackupProgressTracker: @unchecked Sendable {
    public static let unitsPerItem: Int64 = 1_000
    public static let iCloudFetchWeight: Double = 300.0
    public static let sendWeightAfterICloud: Double = 700.0
    public static let defaultTitleThrottleInterval: TimeInterval = 1.0

    private let lock = NSLock()
    private let titleThrottleInterval: TimeInterval
    private var maxTotalItems: Int
    private var maxCompletedUnits: Int64 = 0
    private var lastCompletedItems: Int = 0
    private var lastFetchingMediaId: String?
    private var currentItemUsedICloud = false
    private var sessionHadPicked = false
    private var lastDisplay: ContinuedBackupDisplay?
    private var lastTitleUpdateAt: Date?

    public init(initialTotalItems: Int = 1, titleThrottleInterval: TimeInterval = defaultTitleThrottleInterval) {
        self.maxTotalItems = max(initialTotalItems, 1)
        self.titleThrottleInterval = titleThrottleInterval
    }

    public func update(view: EngineView, picked: PickedBatchSummary? = nil, now: Date = Date()) -> ContinuedBackupProgressUpdate {
        lock.lock()
        if let p = picked, p.open > 0 || view.processingPicked {
            sessionHadPicked = true
        }
        let hadPicked = sessionHadPicked
        lock.unlock()
        let snapshot = ContinuedBackupSnapshot.from(view: view, picked: picked, includeSettledPicked: hadPicked)
        return update(snapshot: snapshot, now: now)
    }

    public func update(snapshot: ContinuedBackupSnapshot, now: Date = Date()) -> ContinuedBackupProgressUpdate {
        lock.lock()
        defer { lock.unlock() }

        let totalItems = max(maxTotalItems, snapshot.totalItems, snapshot.completedItems, 1)
        maxTotalItems = totalItems
        let totalUnits = Int64(totalItems) * Self.unitsPerItem

        if snapshot.completedItems != lastCompletedItems {
            lastCompletedItems = snapshot.completedItems
            lastFetchingMediaId = nil
            currentItemUsedICloud = false
        } else if let fetching = snapshot.fetching, let prevId = lastFetchingMediaId, prevId != fetching.mediaId {
            // 同一 completedItems 下切换到另一项（如前一项失败/跳过），重置单条 iCloud 阶段标记。
            lastFetchingMediaId = fetching.mediaId
            currentItemUsedICloud = false
        }

        let subUnits: Int64
        if let fetching = snapshot.fetching {
            lastFetchingMediaId = fetching.mediaId
            if fetching.fromICloud {
                currentItemUsedICloud = true
                if let fraction = fetching.fraction {
                    let clamped = min(max(fraction, 0.0), 1.0)
                    subUnits = Int64((clamped * Self.iCloudFetchWeight).rounded())
                } else {
                    subUnits = 10
                }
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
                    raw = Int64((fraction * Double(Self.unitsPerItem)).rounded())
                }
                subUnits = min(raw, Self.unitsPerItem - 1)
            } else {
                subUnits = currentItemUsedICloud ? Int64(Self.iCloudFetchWeight) : 0
            }
        } else {
            subUnits = 0
        }

        let rawUnits = Int64(snapshot.completedItems) * Self.unitsPerItem + subUnits
        let clampedUnits = min(totalUnits, max(maxCompletedUnits, rawUnits))
        maxCompletedUnits = clampedUnits

        let currentItemIndex = min(snapshot.completedItems + 1, totalItems)
        let percent = Int((Double(clampedUnits) * 100.0 / Double(totalUnits)).rounded(.down))
        let display = ContinuedBackupDisplay(currentItemIndex: currentItemIndex, totalItems: totalItems, percent: percent)

        let shouldUpdateTitle: Bool
        if lastDisplay == nil {
            shouldUpdateTitle = true
        } else if display == lastDisplay {
            shouldUpdateTitle = false
        } else if display.currentItemIndex != lastDisplay?.currentItemIndex || display.totalItems != lastDisplay?.totalItems {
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

    /// 正常收尾时推进到 100%。
    public func completeAll() -> (totalUnitCount: Int64, completedUnitCount: Int64) {
        lock.lock()
        defer { lock.unlock() }
        let totalUnits = Int64(maxTotalItems) * Self.unitsPerItem
        maxCompletedUnits = totalUnits
        return (totalUnits, totalUnits)
    }
}
