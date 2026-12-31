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
    public static let maxSampleFileNames = 3
    public static let maxSampleFileNameLength = 40

    public var total: Int
    public var delivered: Int
    public var alreadyThere: Int
    public var failed: Int
    /// 进程被杀时这一批还没传完：下次打开读到的。
    public var interrupted: Bool
    /// 未完成/失败项的脱敏短文件名摘要（仅元数据字符串，最多 3 个，严守 1x 占盘红线）。
    public var incompleteFileNames: [String]
    /// 本批失败结果是否已通过系统本地通知送达。
    public var notifiedBySystem: Bool
    /// 用户是否已确认并永久关闭本批未完成/失败提示。
    public var noticeDismissed: Bool

    public init(
        total: Int,
        delivered: Int,
        alreadyThere: Int,
        failed: Int,
        interrupted: Bool,
        incompleteFileNames: [String] = [],
        notifiedBySystem: Bool = false,
        noticeDismissed: Bool = false
    ) {
        self.total = total
        self.delivered = delivered
        self.alreadyThere = alreadyThere
        self.failed = failed
        self.interrupted = interrupted
        self.incompleteFileNames = Self.mergedSampleFileNames(existing: [], additional: incompleteFileNames)
        self.notifiedBySystem = notifiedBySystem
        self.noticeDismissed = noticeDismissed
    }

    private enum CodingKeys: String, CodingKey {
        case total, delivered, alreadyThere, failed, interrupted
        case incompleteFileNames, notifiedBySystem, noticeDismissed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        total = try c.decode(Int.self, forKey: .total)
        delivered = try c.decode(Int.self, forKey: .delivered)
        alreadyThere = try c.decode(Int.self, forKey: .alreadyThere)
        failed = try c.decode(Int.self, forKey: .failed)
        interrupted = try c.decode(Bool.self, forKey: .interrupted)
        let rawNames = try c.decodeIfPresent([String].self, forKey: .incompleteFileNames) ?? []
        incompleteFileNames = Self.mergedSampleFileNames(existing: [], additional: rawNames)
        notifiedBySystem = try c.decodeIfPresent(Bool.self, forKey: .notifiedBySystem) ?? false
        noticeDismissed = try c.decodeIfPresent(Bool.self, forKey: .noticeDismissed) ?? false
    }

    public var settled: Int { delivered + alreadyThere + failed }
    /// 本批全部条目是否均已结项。
    public var isSettled: Bool { total > 0 && open == 0 }
    /// 持久确认成功数（仅 delivered + alreadyThere，绝不含 failed）。
    public var confirmedCount: Int { delivered + alreadyThere }
    public var open: Int { max(0, total - settled) }
    /// 「没传完」：被杀后提示里的张数 = 没送达的（含已记失败的）。
    public var notReached: Int { total - delivered - alreadyThere }
    /// 本批需要向用户交代的未完成/失败张数。
    public var incompleteCount: Int { interrupted ? notReached : failed }
    /// 是否存在需要向用户交代的未完成/失败结果。
    public var hasIncompleteNotice: Bool {
        (interrupted && notReached > 0) || (isSettled && failed > 0)
    }
    /// 未发系统通知且未被用户关闭时，需在前台弹出一次性原生提示框。
    public var needsUserAlert: Bool {
        hasIncompleteNotice && !noticeDismissed && !notifiedBySystem
    }

    /// 将原始文件名脱敏为短展示名：剥离目录路径、剔除 PHAsset localIdentifier 与裸 UUID、截断过长文件名；无可用信息返回 nil。
    public static func sanitizeFileName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // PHAsset.localIdentifier 典型形态为 "<UUID>/L0/001"，不把内部标识暴露给用户。
        if trimmed.range(of: "/L0/", options: .caseInsensitive) != nil {
            return nil
        }
        let segments = trimmed.split { $0 == "/" || $0 == "\\" }
        guard let lastSegment = segments.last else { return nil }
        let cleaned = String(lastSegment)
            .components(separatedBy: .controlCharacters)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return nil }
        let ns = cleaned as NSString
        let stem = ns.deletingPathExtension
        if UUID(uuidString: cleaned) != nil || UUID(uuidString: stem) != nil {
            return nil
        }
        guard cleaned.count > maxSampleFileNameLength else { return cleaned }
        let ext = ns.pathExtension
        if !ext.isEmpty, ext.count <= 8, cleaned.count > ext.count + 2 {
            let suffix = "." + ext
            let stemBudget = max(1, maxSampleFileNameLength - suffix.count - 1)
            return String(stem.prefix(stemBudget)) + "…" + suffix
        }
        return String(cleaned.prefix(max(1, maxSampleFileNameLength - 1))) + "…"
    }

    /// 合并脱敏短文件名摘要：按原序去重，最多保留 `maxSampleFileNames`（3）个。
    public static func mergedSampleFileNames(existing: [String], additional: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(maxSampleFileNames)
        var seen = Set<String>()
        for raw in existing + additional {
            guard result.count < maxSampleFileNames else { break }
            guard let clean = sanitizeFileName(raw), seen.insert(clean).inserted else { continue }
            result.append(clean)
        }
        return result
    }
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
        /// 当前进程仍在排队/传输中的少量脱敏短文件名预览（<= 3 个），供进程被杀重启后生成中断摘要。
        var openFileNames: [String]?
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
    private var onBatchSettled: (@Sendable (UInt64, PickedBatchSummary) -> Void)?

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
        var loaded = JSONFile.read(Ledger.self, url, logger: logger) ?? Ledger(nextId: 1, batch: nil, openFileNames: nil)
        // 新进程：上一进程没传完的批次只剩汇总（句柄随进程没了）——标成被打断并合并未传完文件名摘要。
        if var batch = loaded.batch, batch.open > 0 {
            let merged = PickedBatchSummary.mergedSampleFileNames(
                existing: batch.incompleteFileNames,
                additional: loaded.openFileNames ?? []
            )
            let needsWrite = !batch.interrupted || batch.incompleteFileNames != merged || loaded.openFileNames != nil
            batch.interrupted = true
            batch.incompleteFileNames = merged
            loaded.openFileNames = nil
            loaded.batch = batch
            if needsWrite {
                try? JSONFile.write(loaded, url)
            }
        } else if loaded.openFileNames != nil {
            loaded.openFileNames = nil
            try? JSONFile.write(loaded, url)
        }
        ledger = loaded
    }

    /// 汇总有变化时通知（UI 刷新）。
    public func setOnChange(_ handler: @escaping @Sendable () -> Void) {
        lock.lock(); changed = handler; lock.unlock()
    }

    /// 一批手选全部结项且含失败项时通知（供 App 侧在后台按授权状态决定是否发本地通知）。
    public func setOnBatchSettled(_ handler: @escaping @Sendable (UInt64, PickedBatchSummary) -> Void) {
        lock.lock(); onBatchSettled = handler; lock.unlock()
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
            batch.notifiedBySystem = false
            batch.noticeDismissed = false
            ledger.batch = batch
            updatedBatch = batch
        } else {
            let fresh = PickedBatchSummary(total: taken.count, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false)
            ledger.batch = fresh
            updatedBatch = fresh
        }
        let openNames = Self.sampleOpenFileNames(from: entries)
        ledger.openFileNames = openNames.isEmpty ? nil : openNames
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
        var settledCallback: ((UInt64, PickedBatchSummary) -> Void)?
        var settledGeneration: UInt64 = 0
        var settledSummary: PickedBatchSummary?
        if was != state, var batch = ledger.batch {
            let wasOpen = batch.open > 0
            switch state {
            case .delivered: batch.delivered += 1
            case .alreadyThere: batch.alreadyThere += 1
            case .failed:
                batch.failed += 1
                batch.incompleteFileNames = PickedBatchSummary.mergedSampleFileNames(
                    existing: batch.incompleteFileNames,
                    additional: [entries[i].item.fileName]
                )
            case .open, .transferring: break
            }
            if state != .transferring && state != .open {
                let openNames = Self.sampleOpenFileNames(from: entries)
                ledger.openFileNames = openNames.isEmpty ? nil : openNames
            }
            ledger.batch = batch
            recordBatchSummaryLocked(batch, for: batchGeneration)
            if state != .transferring && state != .open { persistLocked() }
            if wasOpen && batch.open == 0 && batch.failed > 0 && !batch.interrupted {
                settledCallback = onBatchSettled
                settledGeneration = batchGeneration
                settledSummary = batch
            }
        }
        let notify = changed
        lock.unlock()
        notify?()
        if let settledCallback, let settledSummary {
            settledCallback(settledGeneration, settledSummary)
        }
    }

    /// 标记当前批次已通过系统本地通知送达，原子落盘到 `picked_batch.json`。
    @discardableResult
    public func markNotifiedBySystem(ifBatchGeneration expectedGeneration: UInt64? = nil) -> Bool {
        lock.lock()
        if let expectedGeneration, expectedGeneration != batchGeneration {
            lock.unlock()
            return false
        }
        guard var batch = ledger.batch, !batch.notifiedBySystem, !batch.noticeDismissed else {
            lock.unlock()
            return false
        }
        batch.notifiedBySystem = true
        ledger.batch = batch
        recordBatchSummaryLocked(batch, for: batchGeneration)
        persistLocked()
        let notify = changed
        lock.unlock()
        notify?()
        return true
    }

    /// 永久关闭当前批次的未完成/失败提示，原子落盘到 `picked_batch.json`。
    public func dismissNotice() {
        lock.lock()
        guard var batch = ledger.batch, !batch.noticeDismissed else {
            lock.unlock()
            return
        }
        batch.noticeDismissed = true
        ledger.batch = batch
        recordBatchSummaryLocked(batch, for: batchGeneration)
        persistLocked()
        let notify = changed
        lock.unlock()
        notify?()
    }

    /// 断开 / 重新配对：清空队列与汇总（序号计数保留，免得下次与桌面上残留的 tuple 撞号；批次代次递增使旧代次失效）。
    public func clearAll() {
        lock.lock()
        entries = []
        ledger.batch = nil
        ledger.openFileNames = nil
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

    private static func sampleOpenFileNames(from entries: [Entry]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(PickedBatchSummary.maxSampleFileNames)
        var seen = Set<String>()
        for entry in entries where entry.state == .open || entry.state == .transferring {
            guard result.count < PickedBatchSummary.maxSampleFileNames else { break }
            guard let clean = PickedBatchSummary.sanitizeFileName(entry.item.fileName),
                  seen.insert(clean).inserted else { continue }
            result.append(clean)
        }
        return result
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
