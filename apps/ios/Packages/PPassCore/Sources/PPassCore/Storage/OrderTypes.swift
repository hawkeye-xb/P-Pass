// 订单三层模型的「事实」层与跳过名单：两路归并一律按 UTF-8 字节序（= SQLite BINARY），G 游标为不透明位置。
import Foundation

/// 一条 order（一次传输）的状态。持久化存 rawValue，**不许改名**。
public enum OrderState: String, CaseIterable, Codable, Sendable {
    /// 待传输：桌面缺失的补传、在飞时相册被移出范围的行、用户点「重试」的失败行。
    case pending = "PENDING"
    /// 传输中。中断（暂停、执行时间被收回、断网、进程被杀）后保持不变，下一轮按「遗留续传」最先取。
    case transferring = "TRANSFERRING"
    case confirmed = "CONFIRMED"
    /// 单张失败。兜底对账重试到 [OrderStoreLimits.maxFailures] 次为止。
    case failed = "FAILED"
    /// 用户取消剩余时这一张正在传 / 待传。
    case skippedByUser = "SKIPPED_BY_USER"
    /// 原图没了，或这一行记的版本已经不存在（中断期间被编辑）。不计失败。
    case skippedSourceMissing = "SKIPPED_SOURCE_MISSING"

    /// 还没有结局、取消剩余可以覆盖的状态。
    public var isOpen: Bool { self == .pending || self == .transferring || self == .failed }

    /// 对同一版本的照片来说已有结局：不再是待办。
    public var isSettled: Bool { self == .confirmed || self == .skippedSourceMissing }

    public static let open: Set<OrderState> = Set(allCases.filter(\.isOpen))
}

public enum OrderStoreLimits {
    /// 同一行最多失败次数（当场重试 1 次 + 兜底对账 1 次）；之后保持失败直至用户手动重试。
    public static let maxFailures = 2
    public static let maxChangeRetries = 12
    static func changeDelayMs(_ count: Int) -> Int64 {
        [5_000, 15_000, 30_000, 60_000][min(count - 1, 3)]
    }
}

/// 媒体身份的排序：UTF-8 字节序（与 SQLite 默认的 BINARY 排序一致）。Swift 的 `String <` 按 Unicode 规范等价比较，
/// 两者在组合字符上会分歧——所有两路归并都必须走这一个函数。
public enum MediaOrder {
    public static func precedes(_ a: String, _ b: String) -> Bool {
        a.utf8.lexicographicallyPrecedes(b.utf8)
    }

    /// 字节相等（`String ==` 认为 `"é"` 与 `"e\u{0301}"` 相等，SQLite 认为是两个 id）。
    public static func same(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    /// 放进 Set / Dictionary 的键：按字节判等（同上）。
    public static func key(_ a: String) -> [UInt8] { Array(a.utf8) }
}

public enum SyncFailure: String, Sendable {
    case read, save, connection, unknown
    case waitingForStability = "waiting_for_stability"

    static func classify(_ reason: String?) -> Self {
        if reason == "invalid:ReceiptMismatch" { return .save }
        switch reason?.split(separator: ":").first {
        case "import", "provider": return .read
        case "rejected", "pushed", "receipt_mismatch": return .save
        case "network", "connection": return .connection
        default: return .unknown
        }
    }
}

func syncFileName(_ name: String?) -> String? {
    guard let leaf = name?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last,
          !leaf.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return String(leaf)
}

/// 一行 order。[id] 永不复用，填进协议的 `queue_sequence`（`lease_token` = `lease-<id>`）。
/// 同一个 [mediaId] 可以有多行；「当前」那一行是该 media_id 下 id 最大的那行。
public struct Order: Equatable, Sendable {
    public let id: Int64
    public let mediaId: String
    /// 内容版本（只随备份内容变化，如资源类型与编辑摘要）。
    public let sourceVersion: String
    public let bucketId: String
    /// BLAKE3 hex；导入之前为 nil。
    public var contentHash: String?
    public let state: OrderState
    /// 失败次数（每记一次 FAILED 加 1；当场重试那一次不单独算）。
    public let attempts: Int
    /// 建这行时的配对代号（防串配对防护列）。
    public let pairingId: String
    public let createdAtMs: Int64
    public let updatedAtMs: Int64
    /// 照片库里已经没有这张的原图；CONFIRMED 不改写，只打此标记。
    public let sourceMissing: Bool
    public var fileName: String? = nil
    public var lastError: SyncFailure? = nil
    public var confirmedAt: Int64? = nil
    public var nextRetryAtMs: Int64 = 0
    public var changeRetries: Int = 0
    /// 手动重试将变化次数归零，但保留到期时间为「现在」，仍按同一路径跟踪新版本。
    var tracksChangingSource: Bool { changeRetries > 0 || (nextRetryAtMs > 0 && nextRetryAtMs != .max) }
}

public struct NewOrder: Equatable, Sendable {
    public let mediaId: String
    public let sourceVersion: String
    public let bucketId: String
    public let contentHash: String?
    public let state: OrderState
    public let pairingId: String

    public let fileName: String?

    public init(mediaId: String, sourceVersion: String, bucketId: String, contentHash: String?, state: OrderState, pairingId: String, fileName: String? = nil) {
        self.fileName = syncFileName(fileName)
        precondition(!mediaId.isEmpty, "mediaId must not be empty")
        precondition(!sourceVersion.isBlank, "sourceVersion must not be blank")
        precondition(contentHash == nil || !contentHash!.isBlank, "contentHash must be nil or non-blank")
        self.mediaId = mediaId
        self.sourceVersion = sourceVersion
        self.bucketId = bucketId
        self.contentHash = contentHash
        self.state = state
        self.pairingId = pairingId
    }
}

/// 「取消剩余」边界里的一张：弹窗那一刻它还是待办。
public struct SkipTarget: Equatable, Hashable, Sendable {
    public let mediaId: String
    public let sourceVersion: String
    public let bucketId: String

    public init(mediaId: String, sourceVersion: String, bucketId: String) {
        precondition(!sourceVersion.isBlank, "sourceVersion must not be blank")
        self.mediaId = mediaId
        self.sourceVersion = sourceVersion
        self.bucketId = bucketId
    }
}

/// 写进跳过名单几张、其中几张的在途 order 改成用户跳过、几张弹窗之后已有结局（未动）。
public struct SkipResult: Equatable, Sendable {
    public let written: Int
    public let ordersSkipped: Int
    public let untouched: Int
}

/// 发现游标 G：媒体源的不透明位置（PPassMedia 编码），核心只存与判等，不解析字节。
public struct DiscoveryPosition: Equatable, Hashable, Codable, Sendable {
    public let raw: Data

    public init(raw: Data) { self.raw = raw }
}

/// 照片库的游标状态（单照片库）。
public struct DiscoveryState: Equatable, Sendable {
    /// 已处理到的位置：之后的变化才是「新照片」。
    public let position: DiscoveryPosition
    /// 上次看到的照片库身份（媒体源给出；变了 = 库被重建 / 换了，G 重置、扫描置脏）。
    public let libraryIdentity: String?

    public init(position: DiscoveryPosition, libraryIdentity: String?) {
        self.position = position
        self.libraryIdentity = libraryIdentity
    }
}

/// 对账扫描游标 S（按媒体 id 字节序升序）。[dirty] 时扫描才是取件来源；[cursor] 为 nil = 从头。
public struct ScanState: Equatable, Sendable {
    public let dirty: Bool
    public let cursor: String?

    public init(dirty: Bool, cursor: String?) {
        self.dirty = dirty
        self.cursor = cursor
    }
}

/// AUDIT-01 的持久 outbox 事件：与它描述的事实**同一个事务**落库。
public struct AuditRecord: Equatable, Sendable {
    public let eventId: String
    public let kind: String
    public let roundId: String?
    public let occurredAtMs: Int64
    public let payload: [String: String]

    public init(eventId: String, kind: String, roundId: String?, occurredAtMs: Int64, payload: [String: String]) {
        self.eventId = eventId
        self.kind = kind
        self.roundId = roundId
        self.occurredAtMs = occurredAtMs
        self.payload = payload
    }

    /// 线上形状（`flow.audit.submit` 的一项）。
    public var wire: FlowAuditEvent {
        FlowAuditEvent(eventId: eventId, kind: kind, roundId: roundId, occurredAtMs: occurredAtMs, payload: payload)
    }
}

public struct SequencedAudit: Equatable, Sendable {
    public let seq: Int64
    public let record: AuditRecord
}

/// 一张照片的版本由内容是否变化决定。
public func sourceVersionOf(modifiedAtMs: Int64, size: Int64) -> String { "\(modifiedAtMs):\(size)" }

// MARK: - Live Photo 配对视频补传（companion_orders）

/// Live Photo 配对视频（MOV）补传订单状态。持久化存 rawValue。
public enum CompanionOrderState: String, CaseIterable, Codable, Sendable {
    /// 待提取/补传配对 MOV。
    case pending = "pending"
    /// 正在提取/算哈希/上传配对 MOV。
    case uploading = "uploading"
    /// 已取得真实 `.pairedVideo` 字节并经桌面确认落盘。
    case confirmed = "confirmed"
    /// 资产已被编辑成非实况静图（不再含 `.pairedVideo`），跳过以免阻塞队列。
    case skippedEdited = "skipped_edited"
    /// 单次提取或上传失败，保留尝试次数待重试。
    case failed = "failed"

    /// 仍可被调度或转换的开放态。
    public var isOpen: Bool { self == .pending || self == .uploading || self == .failed }

    /// 已有终局（不再继续补传）。
    public var isSettled: Bool { self == .confirmed || self == .skippedEdited }

    public static let open: Set<CompanionOrderState> = Set(allCases.filter(\.isOpen))
}

/// Live Photo 配对视频（MOV）补传订单来源（#2307）：
/// - `live`：主流程新拍增量，高优紧跟主图直传，不受 `batchSize = 8` 与老图强制仅 Wi-Fi 约束；
/// - `backfill`：存量历史老图低扰回填，仅在主流程与 `live` 队列均空闲时按新→旧、每批 8 张、强制仅 Wi-Fi 执行。
public enum CompanionOrderOrigin: String, CaseIterable, Codable, Sendable {
    case live = "live"
    case backfill = "backfill"
}

/// 一条 Live Photo 配对视频补传订单。按 `(mediaId, primaryHash)` 唯一标识一次主图快照的伴随补传。
public struct CompanionOrder: Equatable, Sendable {
    public let id: Int64
    public let mediaId: String
    public let primaryHash: String
    /// 配对 MOV 的 BLAKE3 hex；未提取前为 nil，进入 `confirmed` 时必须非空。
    public var companionHash: String?
    public let state: CompanionOrderState
    public let attempts: Int
    public let pairingId: String
    public let createdAtMs: Int64
    public let updatedAtMs: Int64
    public let origin: CompanionOrderOrigin
    public let fileName: String?

    public let lastError: SyncFailure?
    public let confirmedAt: Int64?

    public init(
        id: Int64,
        mediaId: String,
        primaryHash: String,
        companionHash: String?,
        state: CompanionOrderState,
        attempts: Int,
        pairingId: String,
        createdAtMs: Int64,
        updatedAtMs: Int64,
        origin: CompanionOrderOrigin = .backfill,
        fileName: String? = nil,
        lastError: SyncFailure? = nil,
        confirmedAt: Int64? = nil
    ) {
        self.lastError = lastError
        self.confirmedAt = confirmedAt
        self.id = id
        self.mediaId = mediaId
        self.primaryHash = primaryHash
        self.companionHash = companionHash
        self.state = state
        self.attempts = attempts
        self.pairingId = pairingId
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.origin = origin
        self.fileName = syncFileName(fileName)
    }
}

/// 建/登记一条 Live Photo 配对视频补传记录的入参。
public struct NewCompanionOrder: Equatable, Sendable {
    public let mediaId: String
    public let primaryHash: String
    public let companionHash: String?
    public let state: CompanionOrderState
    public let pairingId: String
    public let origin: CompanionOrderOrigin
    public let fileName: String?

    public init(
        mediaId: String,
        primaryHash: String,
        companionHash: String? = nil,
        state: CompanionOrderState = .pending,
        pairingId: String = "",
        origin: CompanionOrderOrigin = .backfill,
        fileName: String? = nil
    ) {
        precondition(!mediaId.isEmpty, "mediaId must not be empty")
        precondition(!primaryHash.isBlank, "primaryHash must not be blank")
        precondition(companionHash == nil || !companionHash!.isBlank, "companionHash must not be nil or non-blank")
        self.mediaId = mediaId
        self.primaryHash = primaryHash
        self.companionHash = companionHash
        self.state = state
        self.pairingId = pairingId
        self.origin = origin
        self.fileName = syncFileName(fileName)
    }
}
