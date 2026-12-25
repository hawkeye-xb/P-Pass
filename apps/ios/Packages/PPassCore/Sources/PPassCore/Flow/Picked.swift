// 手选几张传：独立队列，不进 order 表 / 范围 / 对账。
// PHPicker 的 itemProvider 仅在当前进程存活，只在盘上落「批次汇总」以便进程被杀后下次打开提示未传完张数。
import Foundation

/// 手选一张的来源句柄（App 侧是 NSItemProvider 的包装）。PPassCore 不认识它的内容，只原样交给导入器。
public protocol PickedPayload: Sendable {
    func resolveMetadata(fallbackFileName: String, fallbackMimeType: String) async -> (fileName: String, mimeType: String)
}

public extension PickedPayload {
    func resolveMetadata(fallbackFileName: String, fallbackMimeType: String) async -> (fileName: String, mimeType: String) {
        (fallbackFileName, fallbackMimeType)
    }
}

/// 能逐项取原文件的手选句柄。`nil` 数量上限只用于系统文件选择；系统相册选择器仍由 `maxPick` 限制。
public protocol PickedFilePayload: PickedPayload {
    var selectionLimit: Int? { get }
    func copy(into directory: URL, fileName: String) async throws -> URL
}

public extension PickedFilePayload {
    var selectionLimit: Int? { PickedQueue.maxPick }
}

public enum PickedState: String, Codable, Sendable {
    case open, transferring, delivered, alreadyThere, failed
}

public struct PickedItem: Sendable {
    public let id: Int64
    public let fileName: String
    public let mimeType: String
    public let payload: PickedPayload

    /// 交给传输层的 queue_sequence，与 order 行 id 隔离。
    public var queueSequence: Int64 { PickedQueue.sequenceBase + id }

    public func resolvedMetadata() async -> (fileName: String, mimeType: String) {
        await payload.resolveMetadata(fallbackFileName: fileName, fallbackMimeType: mimeType)
    }

    public func withMetadata(fileName: String, mimeType: String) -> PickedItem {
        PickedItem(id: id, fileName: fileName, mimeType: mimeType, payload: payload)
    }
}

/// 一批手选的汇总：结果句、进度行、「被杀后提示」都读它。
public struct PickedBatchSummary: Codable, Equatable, Sendable {
    public var total: Int
    public var delivered: Int
    public var alreadyThere: Int
    public var failed: Int
    /// 进程被杀时这一批还没传完：下次打开读到的。
    public var interrupted: Bool

    public init(total: Int, delivered: Int, alreadyThere: Int, failed: Int, interrupted: Bool) {
        self.total = total
        self.delivered = delivered
        self.alreadyThere = alreadyThere
        self.failed = failed
        self.interrupted = interrupted
    }

    public var settled: Int { delivered + alreadyThere + failed }
    /// 持久确认成功数（仅 delivered + alreadyThere，绝不含 failed）。
    public var confirmedCount: Int { delivered + alreadyThere }
    public var open: Int { max(0, total - settled) }
    /// 「没传完」：被杀后提示里的张数 = 没送达的（含已记失败的）。
    public var notReached: Int { total - delivered - alreadyThere }
}

/// 手选入队时原子捕获的批次回执（含入队前既有失败基线，防首项快失败在请求提交前被吞掉）。
public struct PickedBatchReceipt: Equatable, Sendable {
    public let batchGeneration: UInt64
    public let added: Int
    public let total: Int
    public let baselineFailed: Int

    public init(batchGeneration: UInt64, added: Int, total: Int, baselineFailed: Int = 0) {
        self.batchGeneration = batchGeneration
        self.added = added
        self.total = total
        self.baselineFailed = max(0, baselineFailed)
    }
}

/// 手选队列的原子化快照，绑定批次代次以隔离新旧手选批次。
public struct PickedQueueState: Equatable, Sendable {
    public let batchGeneration: UInt64
    public let hasOpen: Bool
    public let summary: PickedBatchSummary?
    public let batchSummaries: [UInt64: PickedBatchSummary]

    public init(
        batchGeneration: UInt64 = 0,
        hasOpen: Bool = false,
        summary: PickedBatchSummary? = nil,
        batchSummaries: [UInt64: PickedBatchSummary]? = nil
    ) {
        self.batchGeneration = batchGeneration
        self.hasOpen = hasOpen
        self.summary = summary
        if let batchSummaries {
            self.batchSummaries = batchSummaries
        } else if let summary, batchGeneration > 0 {
            self.batchSummaries = [batchGeneration: summary]
        } else {
            self.batchSummaries = [:]
        }
    }

    public func summary(forBatchGeneration generation: UInt64) -> PickedBatchSummary? {
        if generation == batchGeneration {
            return batchSummaries[generation] ?? summary
        }
        return batchSummaries[generation]
    }
}

/// 引擎看到的手选存取（取件 / 记结局）。
public protocol PickedStore: Sendable {
    func hasOpen() -> Bool
    /// 下一张要传的（open 或被打断留在 transferring 的），没有 = nil。
    func nextOpen() -> PickedItem?
    func hasOpen(inBatchGeneration expectedGeneration: UInt64) -> Bool
    func nextOpen(inBatchGeneration expectedGeneration: UInt64) -> PickedItem?
    func hasOpen(inBatchGenerations expectedGenerations: Set<UInt64>) -> Bool
    func nextOpen(inBatchGenerations expectedGenerations: Set<UInt64>) -> PickedItem?
    func mark(_ id: Int64, _ state: PickedState)
}

public extension PickedStore {
    func hasOpen(inBatchGeneration expectedGeneration: UInt64) -> Bool { false }
    func nextOpen(inBatchGeneration expectedGeneration: UInt64) -> PickedItem? { nil }
    func hasOpen(inBatchGenerations expectedGenerations: Set<UInt64>) -> Bool {
        expectedGenerations.contains { hasOpen(inBatchGeneration: $0) }
    }
    func nextOpen(inBatchGenerations expectedGenerations: Set<UInt64>) -> PickedItem? {
        for gen in expectedGenerations {
            if let item = nextOpen(inBatchGeneration: gen) { return item }
        }
        return nil
    }
}

/// 进程内的手选队列 + 落盘的批次汇总。线程安全。
public final class PickedQueue: PickedStore, @unchecked Sendable {
    public static let fileName = "picked_batch.json"
    /// queue_sequence 起点（1<<40）：与 order 行 id 不相撞。
    public static let sequenceBase: Int64 = 1 << 40
    public static let maxPick = 100

    private struct Ledger: Codable {
        var nextId: Int64
        var batch: PickedBatchSummary?
    }

    private struct Entry {
        var item: PickedItem
        var state: PickedState
    }

    private let url: URL
    private let logger: CoreLogger
    private let lock = NSLock()
    private var ledger: Ledger
    private var entries: [Entry] = []
    private var batchGeneration: UInt64 = 0
    private var batchSummaries: [UInt64: PickedBatchSummary] = [:]
    private var batchSummaryOrder: [UInt64] = []
    private var retainedBatchCounts: [UInt64: Int] = [:]
    private static let maxUnretainedBatchSummaries = 16
    private var changed: (@Sendable () -> Void)?

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
        var loaded = JSONFile.read(Ledger.self, url, logger: logger) ?? Ledger(nextId: 1, batch: nil)
        // 新进程：上一进程没传完的批次只剩汇总（句柄随进程没了）——标成被打断。
        if var batch = loaded.batch, batch.open > 0 {
            batch.interrupted = true
            loaded.batch = batch
            try? JSONFile.write(loaded, url)
        }
        ledger = loaded
    }

    /// 汇总有变化时通知（UI 刷新）。
    public func setOnChange(_ handler: @escaping @Sendable () -> Void) {
        lock.lock(); changed = handler; lock.unlock()
    }

    /// 有未结束项时按顺序追加；全部结束后才开始新的一批。系统文件句柄可声明不受相册的 100 张限制。
    @discardableResult
    public func addBatch(_ payloads: [(fileName: String, mimeType: String, payload: PickedPayload)]) -> Int {
        addBatchCapturingGeneration(payloads).added
    }

    /// 添加手选批次并原子捕获该批次所属单调代次（仅在同一活跃批次内追加时沿用原代次；新开批次时递增）。
    @discardableResult
    public func addBatchCapturingGeneration(
        _ payloads: [(fileName: String, mimeType: String, payload: PickedPayload)]
    ) -> (added: Int, batchGeneration: UInt64) {
        let receipt = addBatchCapturingReceipt(payloads)
        return (receipt.added, receipt.batchGeneration)
    }

    /// 添加手选批次并原子捕获批次代次与入队前失败基线，确保首项快失败不会被后续基线吞掉。
    @discardableResult
    public func addBatchCapturingReceipt(
        _ payloads: [(fileName: String, mimeType: String, payload: PickedPayload)]
    ) -> PickedBatchReceipt {
        let unlimited = payloads.allSatisfy {
            guard let file = $0.payload as? PickedFilePayload else { return false }
            return file.selectionLimit == nil
        }
        let taken = unlimited ? payloads : Array(payloads.prefix(Self.maxPick))
        lock.lock()
        guard !taken.isEmpty else {
            let receipt = PickedBatchReceipt(
                batchGeneration: batchGeneration,
                added: 0,
                total: ledger.batch?.total ?? 0,
                baselineFailed: ledger.batch?.failed ?? 0
            )
            lock.unlock()
            return receipt
        }
        let appending = entries.contains { $0.state == .open || $0.state == .transferring }
        let baselineFailed = appending ? (ledger.batch?.failed ?? 0) : 0
        if !appending {
            entries = []
            batchGeneration &+= 1
            if batchGeneration == 0 { batchGeneration = 1 }
        }
        let assignedGeneration = batchGeneration
        for p in taken {
            let id = ledger.nextId
            ledger.nextId += 1
            entries.append(Entry(item: PickedItem(id: id, fileName: p.fileName, mimeType: p.mimeType, payload: p.payload), state: .open))
        }
        let updatedBatch: PickedBatchSummary
        if appending, var batch = ledger.batch {
            batch.total += taken.count
            batch.interrupted = false
            ledger.batch = batch
            updatedBatch = batch
        } else {
            let fresh = PickedBatchSummary(total: taken.count, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false)
            ledger.batch = fresh
            updatedBatch = fresh
        }
        recordBatchSummaryLocked(updatedBatch, for: assignedGeneration)
        persistLocked()
        let notify = changed
        lock.unlock()
        notify?()
        return PickedBatchReceipt(
            batchGeneration: assignedGeneration,
            added: taken.count,
            total: updatedBatch.total,
            baselineFailed: baselineFailed
        )
    }

    public func currentState() -> PickedQueueState {
        withLockedState { $0 }
    }

    /// 在持有 `PickedQueue.lock` 期间同步提供当前 `PickedQueueState`，供外部状态转换与入队/替换严格线性化；
    /// `body` 内严禁重入 `PickedQueue` 方法或触发外部 `changed` 回调，以保持锁序严格单向无环。
    public func withLockedState<T>(_ body: (PickedQueueState) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        let open = entries.contains { $0.state == .open || $0.state == .transferring }
        let state = PickedQueueState(
            batchGeneration: batchGeneration,
            hasOpen: open,
            summary: ledger.batch,
            batchSummaries: batchSummaries
        )
        return body(state)
    }

    func tryAcquireLockForTesting() -> Bool {
        guard lock.try() else { return false }
        lock.unlock()
        return true
    }

    public func retainBatchResult(_ generation: UInt64) {
        guard generation > 0 else { return }
        lock.lock()
        retainedBatchCounts[generation, default: 0] += 1
        lock.unlock()
    }

    public func releaseBatchResult(_ generation: UInt64) {
        guard generation > 0 else { return }
        lock.lock()
        if let count = retainedBatchCounts[generation] {
            if count <= 1 {
                retainedBatchCounts.removeValue(forKey: generation)
                if generation != batchGeneration {
                    batchSummaries.removeValue(forKey: generation)
                    batchSummaryOrder.removeAll { $0 == generation }
                }
            } else {
                retainedBatchCounts[generation] = count - 1
            }
        }
        lock.unlock()
    }

    public func summary(forBatchGeneration generation: UInt64) -> PickedBatchSummary? {
        lock.lock(); defer { lock.unlock() }
        if generation == batchGeneration {
            return batchSummaries[generation] ?? ledger.batch
        }
        return batchSummaries[generation]
    }

    public func summary() -> PickedBatchSummary? {
        lock.lock(); defer { lock.unlock() }
        return ledger.batch
    }

    public func hasOpen() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries.contains { $0.state == .open || $0.state == .transferring }
    }

    public func nextOpen() -> PickedItem? {
        lock.lock(); defer { lock.unlock() }
        return entries.first { $0.state == .open || $0.state == .transferring }?.item
    }

    public func hasOpen(inBatchGeneration expectedGeneration: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard expectedGeneration > 0, batchGeneration == expectedGeneration else { return false }
        return entries.contains { $0.state == .open || $0.state == .transferring }
    }

    public func nextOpen(inBatchGeneration expectedGeneration: UInt64) -> PickedItem? {
        lock.lock(); defer { lock.unlock() }
        guard expectedGeneration > 0, batchGeneration == expectedGeneration else { return nil }
        return entries.first { $0.state == .open || $0.state == .transferring }?.item
    }

    public func hasOpen(inBatchGenerations expectedGenerations: Set<UInt64>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard batchGeneration > 0, expectedGenerations.contains(batchGeneration) else { return false }
        return entries.contains { $0.state == .open || $0.state == .transferring }
    }

    public func nextOpen(inBatchGenerations expectedGenerations: Set<UInt64>) -> PickedItem? {
        lock.lock(); defer { lock.unlock() }
        guard batchGeneration > 0, expectedGenerations.contains(batchGeneration) else { return nil }
        return entries.first { $0.state == .open || $0.state == .transferring }?.item
    }

    public func mark(_ id: Int64, _ state: PickedState) {
        lock.lock()
        guard let i = entries.firstIndex(where: { $0.item.id == id }) else { lock.unlock(); return }
        let was = entries[i].state
        entries[i].state = state
        if was != state, var batch = ledger.batch {
            switch state {
            case .delivered: batch.delivered += 1
            case .alreadyThere: batch.alreadyThere += 1
            case .failed: batch.failed += 1
            case .open, .transferring: break
            }
            ledger.batch = batch
            recordBatchSummaryLocked(batch, for: batchGeneration)
            if state != .transferring && state != .open { persistLocked() }
        }
        let notify = changed
        lock.unlock()
        notify?()
    }

    /// 断开 / 重新配对：清空队列与汇总（序号计数保留，免得下次与桌面上残留的 tuple 撞号；批次代次递增使旧代次失效）。
    public func clearAll() {
        lock.lock()
        entries = []
        ledger.batch = nil
        batchGeneration &+= 1
        if batchGeneration == 0 { batchGeneration = 1 }
        batchSummaries = batchSummaries.filter { (retainedBatchCounts[$0.key] ?? 0) > 0 }
        batchSummaryOrder.removeAll { (retainedBatchCounts[$0] ?? 0) == 0 }
        pruneBatchSummariesLocked()
        persistLocked()
        let notify = changed
        lock.unlock()
        notify?()
    }

    private func recordBatchSummaryLocked(_ summary: PickedBatchSummary, for generation: UInt64) {
        guard generation > 0 else { return }
        batchSummaries[generation] = summary
        if !batchSummaryOrder.contains(generation) {
            batchSummaryOrder.append(generation)
        }
        pruneBatchSummariesLocked()
    }

    private func pruneBatchSummariesLocked() {
        var unretainedCount = batchSummaryOrder.count {
            $0 != batchGeneration && (retainedBatchCounts[$0] ?? 0) == 0
        }
        guard unretainedCount > Self.maxUnretainedBatchSummaries else { return }
        var idx = 0
        while unretainedCount > Self.maxUnretainedBatchSummaries, idx < batchSummaryOrder.count {
            let gen = batchSummaryOrder[idx]
            if gen != batchGeneration && (retainedBatchCounts[gen] ?? 0) == 0 {
                batchSummaryOrder.remove(at: idx)
                batchSummaries.removeValue(forKey: gen)
                unretainedCount -= 1
            } else {
                idx += 1
            }
        }
    }

    private func persistLocked() {
        do { try JSONFile.write(ledger, url) } catch { logger.log("picked: ledger write failed (\(error))") }
    }
}
