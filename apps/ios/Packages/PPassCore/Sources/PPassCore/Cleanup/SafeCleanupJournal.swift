import Darwin
import Foundation

/// 单槽持久日志阶段（`#2478` `INV-2478-4`）：
/// - `submittedUnknown`: 调起系统删除前写下的预登记；冷启动见到一律清槽计 `0` 成功、不重发系统删除、绝不凭 `PHAsset` 消失推断成功。
/// - `systemConfirmed`: 已收到确属本批的 `performChanges` 成功回调并原子翻态；允许幂等补写账本并清槽。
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
    /// 见到 `SYSTEM_CONFIRMED`：已完成幂等账本补写并清槽。
    case reconciledSystemConfirmed(attemptId: String, itemCount: Int)
}

/// 单槽持久日志存储边界（便于生产走磁盘原子 `fsync + rename`，单测注入耗时/故障/重启模拟）。
public protocol SafeCleanupBatchJournalStoring: Sendable {
    func load() throws -> SafeCleanupPendingBatchRecord?
    func save(_ record: SafeCleanupPendingBatchRecord) throws
    /// 仅当当前槽内记录的 `batchAttemptId` 精确匹配时才删除，绝不误清其他批次预登记。
    func clear(matchingAttemptId batchAttemptId: String) throws
}

/// 基于 App 存储根的原子落盘单槽日志（写临时文件 → `fsync(file)` → `rename` → `fsync(dir)`）。
/// 若 `SYSTEM_CONFIRMED` 翻态写盘因磁盘暂时受阻而失败，会在进程内兜底保留确认态，避免后续对账将其误当成 `SUBMITTED_UNKNOWN` 清除。
public final class FileSafeCleanupBatchJournalStore: SafeCleanupBatchJournalStoring, @unchecked Sendable {
    public static let fileName = "safe_cleanup_pending_batch.json"

    private let url: URL
    private let logger: CoreLogger
    private let lock = NSLock()
    private var inMemoryConfirmedFallback: SafeCleanupPendingBatchRecord?

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        self.url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    public func load() throws -> SafeCleanupPendingBatchRecord? {
        lock.lock()
        defer { lock.unlock() }
        if let fallback = inMemoryConfirmedFallback {
            return fallback
        }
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

    public func save(_ record: SafeCleanupPendingBatchRecord) throws {
        lock.lock()
        defer { lock.unlock() }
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
                Self.fsyncDirectory(dir)
            } catch {
                try? FileManager.default.removeItem(at: tmpURL)
                throw error
            }
            if record.phase == .systemConfirmed || inMemoryConfirmedFallback?.batchAttemptId == record.batchAttemptId {
                inMemoryConfirmedFallback = nil
            }
        } catch {
            if record.phase == .systemConfirmed {
                inMemoryConfirmedFallback = record
            }
            throw SafeCleanupError.journalWriteFailed(error.localizedDescription)
        }
    }

    public func clear(matchingAttemptId batchAttemptId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if inMemoryConfirmedFallback?.batchAttemptId == batchAttemptId {
            inMemoryConfirmedFallback = nil
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        let data = try Data(contentsOf: url)
        let current = try JSONDecoder().decode(SafeCleanupPendingBatchRecord.self, from: data)
        guard current.batchAttemptId == batchAttemptId else {
            return
        }
        try FileManager.default.removeItem(at: url)
        Self.fsyncDirectory(url.deletingLastPathComponent())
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

    private static func fsyncDirectory(_ dir: URL) {
        let fd = Darwin.open(dir.path, O_RDONLY)
        guard fd >= 0 else { return }
        _ = Darwin.fsync(fd)
        _ = Darwin.close(fd)
    }
}

/// 内存单槽实现（供无磁盘依赖的单测或可插拔行为验证使用）。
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

    public func save(_ record: SafeCleanupPendingBatchRecord) throws {
        lock.lock()
        defer { lock.unlock() }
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
