// 传输端口纯判定：失败码分类、回执核对、推送匹配、等待循环步进与轮询退避。
import Foundation

/// 桌面错误应答的 `reason`；未知值原样留作 `.unknown` 只记日志，控制流与文案一律走兜底。
public enum DesktopReason: Equatable, Sendable, CustomStringConvertible {
    case registered(ProtoReason)
    case unknown(String)

    public init(wire: String) {
        let known = ProtoReason(wire: wire)
        self = known == .unknown ? .unknown(wire) : .registered(known)
    }

    public init(_ error: RespError?) { self.init(wire: error?.reason ?? "") }

    public var description: String {
        switch self {
        case let .registered(r): return r.rawValue
        case let .unknown(raw): return raw.isEmpty ? "unknown" : "unknown:\(raw)"
        }
    }
}

/// 版本不兼容时太旧的一端。
public enum OutdatedSide: String, Equatable, Sendable {
    case phone
    case desktop
}

/// `reason` 控制流归类。
public enum ReasonClass: Equatable, Sendable {
    /// 明确的「未配对」（`not_paired` / `pairing_mismatch`）：触发被拒即清理（`role_forbidden` 不在此列）。
    case pairingLost
    /// 协议版本不兼容：停备份、不计失败、不动配对，提示更新 [OutdatedSide] 那一端。
    case versionMismatch(OutdatedSide)
    /// 电脑端的问题：退出本轮，不计次数，原因带回手机显示。
    case peerFailure(PeerFailureKind)
    /// 网络：路走不通，可续传，不计次数。
    case pathFailure
    /// 不该发生的错误或未知 reason：走单张失败并计次数、记日志。
    case itemFailure
}

/// 原因归类表（应答与 `flow.failed` 推送共用；穷举 switch 强制显式归类）。
public func reasonClass(_ reason: DesktopReason) -> ReasonClass {
    guard case let .registered(r) = reason else { return .itemFailure }
    switch r {
    case .notPaired, .pairingMismatch: return .pairingLost
    case .phoneOutdated: return .versionMismatch(.phone)
    // 电脑不认识手机调用的方法：电脑那边的 P-Pass 太旧。
    case .desktopOutdated, .unsupportedMethod: return .versionMismatch(.desktop)
    case .storageFull: return .peerFailure(.storageFull)
    case .libraryUnavailable: return .peerFailure(.libraryUnavailable)
    case .storageFailed: return .peerFailure(.storageError)
    case .internal: return .peerFailure(.desktopInternal)
    case .fetchFailed: return .pathFailure
    // role_forbidden：已配对但角色无权限，不触发清理，按单张失败处理。
    case .badRequest, .notFound, .backupFailed, .cancelled, .pairTokenInvalid, .pairCodeWrong, .grantNotFound, .grantConflict, .roleForbidden, .unknown:
        return .itemFailure
    }
}

/// 桌面对一条请求回了 `ok=false`：对端**可达**、明确拒绝——不是路径问题。
public struct DesktopRejected: Error, Equatable, Sendable {
    public let reason: DesktopReason
    public let method: String

    public init(reason: DesktopReason, method: String) {
        self.reason = reason
        self.method = method
    }

    public init(_ error: RespError?, method: String) { self.init(reason: DesktopReason(error), method: method) }

    public var reasonClass: ReasonClass { PPassCore.reasonClass(reason) }
    public var isPairingLost: Bool { reasonClass == .pairingLost }
}

/// 归类 → 传输结局；单张失败由调用方带上自己的说明（`rejected:` / `pushed:` 前缀，日志里看得出来源）。
func deliveryOutcome(_ reason: DesktopReason, _ cls: ReasonClass) -> DeliveryOutcome? {
    switch cls {
    case .pairingLost: return .pairingLost
    case let .versionMismatch(side): return .versionMismatch(side)
    case let .peerFailure(kind): return .peerFailure(kind, code: reason.description)
    case .pathFailure: return .pathFailure(reason.description)
    case .itemFailure: return nil
    }
}

/// 推送的 `flow.failed`。
public func classifyPushedFailure(_ reason: DesktopReason) -> DeliveryOutcome {
    deliveryOutcome(reason, reasonClass(reason)) ?? .itemFailure("pushed:\(reason)")
}

/// 回执与请求不符（四个字段任何一个对不上）：不许确认这张 order。
public struct ReceiptMismatch: Error, Equatable, Sendable {
    public let field: String
}

/// 回包不自洽（`completed` 却没有回执、桌面说找不到我们自己的 grant 等）。
public struct InconsistentReply: Error, Equatable, Sendable {
    public let detail: String
}

/// 传输过程中抛出的错误的分类。桌面可达且明确拒绝不是路径问题（否则一条坏请求每次都把循环停下、且永不计次）。
public func classifyDeliveryFailure(_ error: Error) -> DeliveryOutcome {
    if let rejected = error as? DesktopRejected {
        return deliveryOutcome(rejected.reason, rejected.reasonClass) ?? .itemFailure("rejected:\(rejected.reason)")
    }
    if error is ReceiptMismatch || error is InconsistentReply || error is DecodingError || error is ProtoMalformed {
        return .itemFailure("invalid:\(type(of: error))")
    }
    return .pathFailure("network:\(type(of: error))")
}

/// 原生 provider 供数失败。
public enum ProviderFailure: Error, Equatable, Sendable {
    /// 原图没了（引用导入的文件被删）。
    case sourceMissing
    /// 导入之后原文件被改 / 截断：内容与导入时的 hash 对不上。
    case sourceChanged
    case sourceUnavailable
    /// provider 端点在限时内没上线（`wait_online` 超时）——网络问题，不是这张照片的问题。
    case offline(String)
    /// #2476：导入/供数所属的撤配代次已过期（跨断开或重配），按配对变化退出，绝不计单张失败。
    case revokedEpoch
    /// #2476：预领供数预约已取消或被同配对新请求取代，绝不计单张失败。
    case reservationStale
}

/// 供数失败的分类：源已删与变化冷却分开（均不计失败）；provider 上线超时 / 代次过期 / 预约失效 → 路径失败；其它（含 NotImported）→ 单张失败。
public func classifyProviderFailure(_ error: Error) -> DeliveryOutcome {
    switch error as? ProviderFailure {
    case .sourceMissing?: return .sourceMissing
    case .sourceChanged?: return .sourceChanged
    case .sourceUnavailable?: return .sourceUnavailable
    case .offline?: return .pathFailure("provider_offline")
    case .revokedEpoch?: return .pathFailure("pairing_changed")
    case .reservationStale?: return .pathFailure("serve_reservation_stale")
    case nil:
        let text = "\(error)"
        if text.contains("does not match its declared content hash") { return .sourceChanged }
        if text.contains("did not become online") { return .pathFailure("provider_offline") }
        return .itemFailure("provider:\(type(of: error))")
    }
}

/// 四字段核对全部通过才允许确认 order。
public func relayFlowCompletion(_ receipt: FlowCompletionReceipt, _ request: FlowFetchRequest) throws -> CompletionReceipt {
    guard receipt.queueSequence == request.queueSequence else { throw ReceiptMismatch(field: "queue_sequence") }
    guard receipt.pairingId == request.pairingId else { throw ReceiptMismatch(field: "pairing_id") }
    guard receipt.leaseToken == request.leaseToken else { throw ReceiptMismatch(field: "lease_token") }
    guard receipt.contentHash == request.contentHash else { throw ReceiptMismatch(field: "content_hash") }
    return CompletionReceipt(
        queueSequence: Int64(receipt.queueSequence), receiptId: receipt.receiptId, pairingId: receipt.pairingId,
        contentHash: receipt.contentHash, leaseToken: receipt.leaseToken
    )
}

/// `FlowStatusReply` 状态判定；`not_found` 为协议不一致错误。
public enum FlowStatusPollOutcome: Equatable, Sendable {
    case completed(FlowCompletionReceipt)
    case cancelled
    case failed(DesktopReason, retryAfterMs: Int64?)
    case keepPolling
}

public func flowStatusPollOutcome(_ reply: FlowStatusReply) throws -> FlowStatusPollOutcome {
    switch reply.state {
    case "completed":
        guard let receipt = reply.receipt else { throw InconsistentReply(detail: "flow.status: completed with no receipt") }
        return .completed(receipt)
    case "cancelled":
        guard let reason = reply.failureReason else { return .cancelled }
        // 有退避时间表示可重提；未给建议时采用引擎的首档退避，防止零间隔重提。
        let delay = reply.failureClass == "transient" ? Int64(min(max(reply.retryAfterMs ?? 2_000, 1_000), UInt64.max / 1_000_000)) : nil
        return .failed(DesktopReason(wire: reason), retryAfterMs: delay)
    case "not_found": throw InconsistentReply(detail: "flow.status: daemon has no record of our own grant")
    default: return .keepPolling
    }
}

/// 与当前 tuple 匹配的 `flow.delivered` / `flow.failed` 推送。
public enum FlowPushOutcome: Equatable, Sendable {
    case delivered(FlowCompletionReceipt)
    case failed(DesktopReason)
}

public func parseFlowPushOutcome(kind: String, data: JSONValue, tuple: FlowTupleRef) -> FlowPushOutcome? {
    guard case let .object(fields) = data else { return nil }
    let seq: UInt64?
    switch fields["queue_sequence"] {
    case let .int(v)?: seq = v >= 0 ? UInt64(v) : nil
    case let .uint(v)?: seq = v
    case let .string(s)?: seq = UInt64(s)
    default: seq = nil
    }
    guard let seq, case let .string(pairingId)? = fields["pairing_id"], case let .string(lease)? = fields["lease_token"] else { return nil }
    guard seq == tuple.queueSequence, pairingId == tuple.pairingId, lease == tuple.leaseToken else { return nil }
    switch kind {
    case "flow.delivered":
        guard let element = fields["receipt"], let receipt = try? element.decode(FlowCompletionReceipt.self) else { return nil }
        return .delivered(receipt)
    case "flow.failed":
        if case let .string(reason)? = fields["reason"] { return .failed(DesktopReason(wire: reason)) }
        return .failed(.unknown(""))
    default:
        return nil
    }
}

/// 引用导入的原图在供数期间出了问题（每次查询状态时现场 stat 得出）。
public enum SourceFault: String, Sendable {
    case missing
    case changed
    case unavailable

    var outcome: DeliveryOutcome {
        switch self {
        case .missing: return .sourceMissing
        case .changed: return .sourceChanged
        case .unavailable: return .sourceUnavailable
        }
    }
}

/// 原生 provider 作为 iroh-blobs 发送端能观察到的本地传输状态。
public enum TransferStatus: Equatable, Sendable {
    case noLease
    case completed(hash: String)
    case aborted(hash: String, source: SourceFault?)
    /// [bytesSent] / [byteIdleForMs]：对端已拉走的文件字节数与它上一次前进至今多久；旧版原生库不带 → nil。
    case inProgress(connected: Bool, idleForMs: Int64?, bytesSent: Int64?, byteIdleForMs: Int64?, source: SourceFault?)

    /// 原生库给出的 JSON（与 Android 同一形状）。不认识的 state 降级为 noLease：这是本地便利信号，不是持久契约。
    public static func parse(_ json: Data) -> TransferStatus {
        guard case let .object(f)? = try? JSONValue.parse(json) else { return .noLease }
        func str(_ k: String) -> String? { if case let .string(s)? = f[k] { return s }; return nil }
        func int(_ k: String) -> Int64? {
            switch f[k] {
            case let .int(v)?: return v
            case let .uint(v)?: return Int64(clamping: v)
            default: return nil
            }
        }
        let source = str("source").flatMap(SourceFault.init(rawValue:))
        switch str("state") {
        case "completed": return str("hash").map { .completed(hash: $0) } ?? .noLease
        case "aborted": return str("hash").map { .aborted(hash: $0, source: source) } ?? .noLease
        case "in_progress":
            var connected = false
            if case let .bool(b)? = f["connected"] { connected = b }
            return .inProgress(connected: connected, idleForMs: int("idle_for_ms"), bytesSent: int("bytes_sent"), byteIdleForMs: int("byte_idle_for_ms"), source: source)
        default: return .noLease
        }
    }
}

/// 一次 offer 的观测窗口。只决定何时查询，不能结束尝试或释放供数。
struct FlowReconciliation {
    enum Phase: Equatable {
        case unsupported, awaitingFirstByte, transferring, awaitingDesktopCommit
    }

    private(set) var phase: Phase = .unsupported
    private var highWater: Int64 = 0
    private var lastTick: Int64?
    private var idleMs: Int64 = 0
    private var reconciling = false

    mutating func shouldPoll(_ local: TransferStatus, now: Int64, timings: DeliveryTimings) -> Bool {
        if phase == .awaitingDesktopCommit { return true }
        let delta = now - (lastTick ?? now)
        lastTick = now
        // 前台恢复、后台冻结或一次阻塞跨过多个采样周期：从当前样本重新观察完整窗口。
        if delta < 0 || delta > max(2_000, timings.localStatusRecheckMs * 4) { idleMs = 0 }
        else { idleMs += delta }
        switch local {
        case .completed:
            phase = .awaitingDesktopCommit
            return true
        case .aborted, .noLease:
            return true
        case let .inProgress(_, _, sent, idle, _):
            if let sent, sent > highWater {
                highWater = sent
                reconciling = false
                phase = .transferring
                idleMs = 0
            } else if phase == .unsupported {
                guard sent != nil || idle != nil else { return true }
                phase = .awaitingFirstByte
                idleMs = 0
            }
            let threshold = phase == .awaitingFirstByte ? timings.firstByteReconcileThresholdMs : timings.transferStallReconcileThresholdMs
            if idleMs >= threshold { reconciling = true }
            return reconciling
        }
    }
}

/// 状态轮询退避（起步快、封顶）。
public func nextStatusPollDelayMs(_ index: Int) -> Int64 {
    let delays: [Int64] = [1_000, 2_000, 3_000, 5_000, 8_000]
    return delays[min(max(index, 0), delays.count - 1)]
}

/// 传输端口时间参数。
public struct DeliveryTimings: Sendable {
    /// 已知支持采样但还没有首字节时的对账阈值。
    public var firstByteReconcileThresholdMs: Int64 = 15_000
    /// 高水位停止前进时的对账阈值。
    public var transferStallReconcileThresholdMs: Int64 = 180_000
    /// 推送订阅断开后的重建退避（封顶 10 s）。
    public var subscriptionRetryDelaysMs: [Int64] = [1_000, 2_000, 5_000, 10_000]
    /// 等待循环多久重读一次本地信号。
    public var localStatusRecheckMs: Int64 = 500
    /// 每轮首张 offer 之前最多等订阅就绪多久（超时照样 offer，status 兜底）。
    public var subscriptionReadyTimeoutMs: Int64 = 2_000
    /// `flow.suspend` / `flow.cancel_tuple` 最多等多久（暂停不能被一次 15 秒的连接超时卡住）。
    public var controlCallTimeoutMs: Int64 = 3_000
    /// 连着这么多次状态往返失败就放弃这次尝试（路径失败）。
    public var statusPollMaxConsecutiveFailures = 5
    /// 状态轮询退避（测试里可以缩小）。
    public var statusPollDelayScale: Double = 1

    public init() {}
}
