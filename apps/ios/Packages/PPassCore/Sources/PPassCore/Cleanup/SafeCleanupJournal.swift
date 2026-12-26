import Darwin
import Foundation

/// 单槽持久日志阶段（`#2478` `INV-2478-4`）：
/// - `submittedUnknown`: 调起系统删除前写下的预登记；冷启动见到一律清槽计 `0` 成功、不重发系统删除、绝不凭 `PHAsset` 消失推断成功。
/// - `systemConfirmed`: 已收到确属本批的 `performChanges` 成功回调并经原子 CAS 翻态；仅配对匹配时允许幂等补写账本并清槽。
public enum SafeCleanupJournalPhase: String, Codable, Equatable, Sendable {
    case submittedUnknown = "SUBMITTED_UNKNOWN"
    case systemConfirmed = "SYSTEM_CONFIRMED"
}

/// 单槽预登记中的精确待落账条目（冻结精确版本与解绑哈希，确保跨重启幂等补账不误标新版本）。
public struct SafeCleanupJournalItem: Codable, Equatable, Sendable {
    public let localIdentifier: String
    public let orderIds: [Int64]
    public let source: SafeCleanupCandidateSource
    public let primaryHash: String
    public let hashesToUnbind: [String]
    public let isLivePhoto: Bool
    public let companionHash: String?
    public let expectedSourceVersion: String?
    public let requiresUneditedAsset: Bool
    public let locallyAvailable: Bool
    public let estimatedBytes: Int64

    public init(from candidate: SafeCleanupCandidate) {
        self.localIdentifier = candidate.localIdentifier
        self.orderIds = candidate.orderIds
        self.source = candidate.source
        self.primaryHash = candidate.primaryHash
        self.hashesToUnbind = candidate.hashesToUnbind.sorted()
        self.isLivePhoto = candidate.isLivePhoto
        self.companionHash = candidate.companionHash
        self.expectedSourceVersion = candidate.expectedSourceVersion
        self.requiresUneditedAsset = candidate.requiresUneditedAsset
        self.locallyAvailable = candidate.locallyAvailable
        self.estimatedBytes = candidate.estimatedBytes
    }

    public func toCandidate() -> SafeCleanupCandidate {
        SafeCleanupCandidate(
            localIdentifier: localIdentifier,
            orderIds: orderIds,
            source: source,
            primaryHash: primaryHash,
            hashesToUnbind: Set(hashesToUnbind),
            isLivePhoto: isLivePhoto,
            companionHash: companionHash,
            locallyAvailable: locallyAvailable,
            estimatedBytes: estimatedBytes,
            expectedSourceVersion: expectedSourceVersion,
            requiresUneditedAsset: requiresUneditedAsset
        )
    }
}

/// 单槽安全释放预登记记录（`#2478` 统一 5 步提交顺序第 3 / 第 5 步持久化载荷）。
public struct SafeCleanupPendingBatchRecord: Codable, Equatable, Sendable {
    public let phase: SafeCleanupJournalPhase
    public let batchAttemptId: String
    public let pairingId: String
    public let submittedIds: [String]
    public let items: [SafeCleanupJournalItem]
    public let createdAtMs: Int64

    public init(
        phase: SafeCleanupJournalPhase,
        batchAttemptId: String,
        pairingId: String,
        submittedIds: [String],
        items: [SafeCleanupJournalItem],
        createdAtMs: Int64
    ) {
        self.phase = phase
        self.batchAttemptId = batchAttemptId
        self.pairingId = pairingId
        self.submittedIds = submittedIds
        self.items = items
        self.createdAtMs = createdAtMs
    }

    public func markedSystemConfirmed(
        submittedIds: [String]? = nil,
        items: [SafeCleanupJournalItem]? = nil
    ) -> SafeCleanupPendingBatchRecord {
        SafeCleanupPendingBatchRecord(
            phase: .systemConfirmed,
            batchAttemptId: batchAttemptId,
            pairingId: pairingId,
            submittedIds: submittedIds ?? self.submittedIds,
            items: items ?? self.items,
            createdAtMs: createdAtMs
        )
    }
}

/// 启动 / 开新批前单槽对账结果。
public enum SafeCleanupJournalRecoverySummary: Equatable, Sendable {
    case none
    /// 冷启动见到未获系统确认的 `SUBMITTED_UNKNOWN`：直接清槽计 `0` 成功，绝不重发系统删除或凭相册消失补账。
    case clearedUnknown(attemptId: String, itemCount: Int)
    /// 见到属于其他配对或当前无有效配对的 `SYSTEM_CONFIRMED`：严禁误写新配对账本，按断开/重配隔离清槽。
    case clearedStalePairing(attemptId: String, pairingId: String, itemCount: Int)
    /// 见到归属当前配对的 `SYSTEM_CONFIRMED`：已完成幂等账本补写并清槽。
    case reconciledSystemConfirmed(attemptId: String, itemCount: Int)
}

/// 跨入口串行互斥门（actor 隔离）：保证同一时刻至多 1 个安全释放执行流持有单槽对账→提交→结算所有权，
/// 等待者在队列中可被取消且绝不阻塞当前在途批次落账。
public actor SafeCleanupExecutionGate {
    private var locked = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var cancelledWaiterIds: Set<UUID> = []

    public init() {}

    public func withExclusiveAccess<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !locked {
            locked = true
            return
        }
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelledWaiterIds.remove(waiterId) != nil {
                    continuation.resume(throwing: CancellationError())
                } else if !locked {
                    locked = true
                    continuation.resume()
                } else {
                    waiters.append((id: waiterId, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterId) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: idx)
            entry.continuation.resume(throwing: CancellationError())
        } else {
            cancelledWaiterIds.insert(id)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            locked = false
        }
    }
}

/// 单槽持久日志存储边界（严格 CAS 所有权语义：拒绝覆写活跃/未结算槽，显式 CAS 翻态 `SYSTEM_CONFIRMED`）。
public protocol SafeCleanupBatchJournalStoring: Sendable {
    func load() throws -> SafeCleanupPendingBatchRecord?
    /// 原子 CAS 抢占空槽写 `SUBMITTED_UNKNOWN`：若槽内已有未结算 `SYSTEM_CONFIRMED` 或其他活跃在途记录，拒绝覆写并抛错。
    func claimSubmittedUnknown(_ record: SafeCleanupPendingBatchRecord) throws
    /// 原子 CAS 翻态为 `SYSTEM_CONFIRMED`：仅当当前槽仍属于同一 `batchAttemptId` + `pairingId` 时才原子落盘，失配或写盘失败即 Fail-Closed 抛错。
    func promoteToSystemConfirmed(_ record: SafeCleanupPendingBatchRecord) throws
    /// 仅当当前槽内记录的 `batchAttemptId` 精确匹配时才删除，绝不误清其他批次预登记。
    func clear(matchingAttemptId batchAttemptId: String) throws
}

/// 基于 App 存储根的原子落盘单槽日志（写临时文件 → `fsync(file)` → `rename` → `fsync(dir)`），全部读写与 CAS 在同一把锁下串行执行。
public final class FileSafeCleanupBatchJournalStore: SafeCleanupBatchJournalStoring, @unchecked Sendable {
    public static let fileName = "safe_cleanup_pending_batch.json"

    private let url: URL
    private let logger: CoreLogger
    private let lock = NSLock()

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        self.url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    public func load() throws -> SafeCleanupPendingBatchRecord? {
        lock.lock()
        defer { lock.unlock() }
        return try loadLocked()
    }

    public func claimSubmittedUnknown(_ record: SafeCleanupPendingBatchRecord) throws {
        guard record.phase == .submittedUnknown else {
            throw SafeCleanupError.journalWriteFailed("claimSubmittedUnknown requires SUBMITTED_UNKNOWN phase")
        }
        lock.lock()
        defer { lock.unlock() }
        if let existing = try loadLocked() {
            throw SafeCleanupError.journalWriteFailed(
                "journal slot occupied by \(existing.phase.rawValue) (\(existing.batchAttemptId))"
            )
        }
        try writeAtomicallyLocked(record)
    }

    public func promoteToSystemConfirmed(_ record: SafeCleanupPendingBatchRecord) throws {
        guard record.phase == .systemConfirmed else {
            throw SafeCleanupError.journalWriteFailed("promoteToSystemConfirmed requires SYSTEM_CONFIRMED phase")
        }
        lock.lock()
        defer { lock.unlock() }
        guard let existing = try loadLocked() else {
            throw SafeCleanupError.journalWriteFailed(
                "journal slot empty; cannot promote \(record.batchAttemptId) to SYSTEM_CONFIRMED"
            )
        }
        guard existing.batchAttemptId == record.batchAttemptId,
              existing.pairingId == record.pairingId else {
            throw SafeCleanupError.journalWriteFailed(
                "journal slot ownership mismatch: expected (\(record.batchAttemptId), \(record.pairingId)), found (\(existing.batchAttemptId), \(existing.pairingId))"
            )
        }
        try writeAtomicallyLocked(record)
    }

    public func clear(matchingAttemptId batchAttemptId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let current = try loadLocked() else {
            return
        }
        guard current.batchAttemptId == batchAttemptId else {
            return
        }
        try FileManager.default.removeItem(at: url)
        try Self.fsyncDirectory(url.deletingLastPathComponent())
    }

    private func loadLocked() throws -> SafeCleanupPendingBatchRecord? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(SafeCleanupPendingBatchRecord.self, from: data)
        } catch {
            logger.log("safe-cleanup-journal: unreadable pending batch file: \(error.localizedDescription)")
            throw SafeCleanupError.journalWriteFailed("unreadable pending batch journal: \(error.localizedDescription)")
        }
    }

    private func writeAtomicallyLocked(_ record: SafeCleanupPendingBatchRecord) throws {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let payload = try encoder.encode(record)

            let tmpURL = dir.appendingPathComponent("\(Self.fileName).tmp.\(UUID().uuidString)")
            do {
                try Self.writeAndFsync(data: payload, to: tmpURL)
                if Darwin.rename(tmpURL.path, url.path) != 0 {
                    let code = errno
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
                try Self.fsyncDirectory(dir)
            } catch {
                try? FileManager.default.removeItem(at: tmpURL)
                throw error
            }
        } catch let cleanupError as SafeCleanupError {
            throw cleanupError
        } catch {
            throw SafeCleanupError.journalWriteFailed(error.localizedDescription)
        }
    }

    private static func writeAndFsync(data: Data, to tmpURL: URL) throws {
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.close(fd) }

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
                remaining -= written
            }
        }
        if Darwin.fsync(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func fsyncDirectory(_ dir: URL) throws {
        let fd = Darwin.open(dir.path, O_RDONLY)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.close(fd) }
        if Darwin.fsync(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

/// 内存单槽实现（遵循与磁盘存储完全一致的严格 CAS 所有权语义，供无磁盘依赖单测使用）。
public final class InMemorySafeCleanupBatchJournalStore: SafeCleanupBatchJournalStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var slot: SafeCleanupPendingBatchRecord?
    private var history: [SafeCleanupPendingBatchRecord] = []

    public init(initial: SafeCleanupPendingBatchRecord? = nil) {
        self.slot = initial
    }

    public func load() throws -> SafeCleanupPendingBatchRecord? {
        lock.lock()
        defer { lock.unlock() }
        return slot
    }

    public func claimSubmittedUnknown(_ record: SafeCleanupPendingBatchRecord) throws {
        guard record.phase == .submittedUnknown else {
            throw SafeCleanupError.journalWriteFailed("claimSubmittedUnknown requires SUBMITTED_UNKNOWN phase")
        }
        lock.lock()
        defer { lock.unlock() }
        if let existing = slot {
            throw SafeCleanupError.journalWriteFailed(
                "journal slot occupied by \(existing.phase.rawValue) (\(existing.batchAttemptId))"
            )
        }
        slot = record
        history.append(record)
    }

    public func promoteToSystemConfirmed(_ record: SafeCleanupPendingBatchRecord) throws {
        guard record.phase == .systemConfirmed else {
            throw SafeCleanupError.journalWriteFailed("promoteToSystemConfirmed requires SYSTEM_CONFIRMED phase")
        }
        lock.lock()
        defer { lock.unlock() }
        guard let existing = slot else {
            throw SafeCleanupError.journalWriteFailed(
                "journal slot empty; cannot promote \(record.batchAttemptId) to SYSTEM_CONFIRMED"
            )
        }
        guard existing.batchAttemptId == record.batchAttemptId,
              existing.pairingId == record.pairingId else {
            throw SafeCleanupError.journalWriteFailed(
                "journal slot ownership mismatch: expected (\(record.batchAttemptId), \(record.pairingId)), found (\(existing.batchAttemptId), \(existing.pairingId))"
            )
        }
        slot = record
        history.append(record)
    }

    public func clear(matchingAttemptId batchAttemptId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if slot?.batchAttemptId == batchAttemptId {
            slot = nil
        }
    }

    public func snapshotHistory() -> [SafeCleanupPendingBatchRecord] {
        lock.lock()
        defer { lock.unlock() }
        return history
    }
}
