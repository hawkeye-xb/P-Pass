import Darwin
import Foundation

/// 手机端安全释放空间协议常量与配额上限（`#1732` / `#2478`）。
public enum SafeCleanupProto {
    /// 桌面端在 `Hello.capabilities` 中声明的强绑定实盘校验能力标识（`#2478` 必需能力，缺失则 Fail-Closed 禁用释放）。
    public static let capability = "asset.verify_present.bound.v1"
    /// 兼容旧版能力常量（仅用于诊断或单测对照，新手机严禁以此降级放行）。
    public static let legacyCapability = "asset.verify_present.v1"
    /// 实盘校验 RPC 方法名。
    public static let method = "asset.verify_present"
    /// `asset.verify_present` 单批最大 hash 数（与服务端 `VERIFY_PRESENT_BATCH_MAX` 一致）。
    public static let verifyBatchMax = 200
    /// 单批 `asset.verify_present` 超时时间（毫秒）。
    public static let verifyTimeoutMs: UInt64 = 15_000
    /// 单批 `PHAssetChangeRequest.deleteAssets` 上限（张）。
    public static let deleteBatchMax = 5_000
    /// 每批远端强绑定复核证据至系统删除交接点的最大允许时长（单调时钟毫秒）。
    public static let maxEvidenceAgeMs: UInt64 = 30_000
    /// 仅因证据超龄触发折半缩批重验的每批最大重试次数。
    public static let maxReverifyRetriesPerBatch = 2

    /// 进程单调时钟毫秒读数（`CLOCK_MONOTONIC_RAW`，跨休眠单调递增且不受墙钟回拨影响）。
    public static func defaultMonotonicNowMs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
    }

    /// 校验是否为 64 位小写十六进制内容摘要（BLAKE3 / SHA-256 线格式要求）。
    public static func isValidLowerHex64(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == 64 else { return false }
        return utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }

    /// 校验是否为 32 位小写十六进制标识（128-bit `library_id` / `daemon_instance_id`）。
    public static func isValidLowerHex32(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == 32 else { return false }
        return utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }
}

/// 服务端实盘验真强绑定四元组（与 `crates/proto/src/msgs.rs` `VerifyBinding` 逐字段对齐）。
public struct VerifyBinding: Codable, Equatable, Sendable {
    public let pairingId: String
    public let libraryId: String
    public let daemonInstanceId: String
    public let rootFingerprint: String

    enum CodingKeys: String, CodingKey {
        case pairingId = "pairing_id"
        case libraryId = "library_id"
        case daemonInstanceId = "daemon_instance_id"
        case rootFingerprint = "root_fingerprint"
    }

    public init(
        pairingId: String,
        libraryId: String,
        daemonInstanceId: String,
        rootFingerprint: String
    ) {
        self.pairingId = pairingId
        self.libraryId = libraryId
        self.daemonInstanceId = daemonInstanceId
        self.rootFingerprint = rootFingerprint
    }

    /// 四个绑定字段均须满足协议契约：`pairing_id` 非空无首尾空白、`library_id`/`daemon_instance_id` 为 32 位小写十六进制、`root_fingerprint` 为 64 位小写十六进制。
    public var isValid: Bool {
        Self.isNonEmptyToken(pairingId)
            && SafeCleanupProto.isValidLowerHex32(libraryId)
            && SafeCleanupProto.isValidLowerHex32(daemonInstanceId)
            && SafeCleanupProto.isValidLowerHex64(rootFingerprint)
    }

    private static func isNonEmptyToken(_ value: String) -> Bool {
        !value.isEmpty && value.trimmingCharacters(in: .whitespacesAndNewlines) == value
    }
}

/// `asset.verify_present` 请求载荷（与 `crates/proto/src/msgs.rs` 对齐；`expectedBinding == nil` 时省略字段）。
public struct AssetVerifyPresentRequest: Codable, Equatable, Sendable {
    public let hashes: [String]
    public let expectedBinding: VerifyBinding?

    enum CodingKeys: String, CodingKey {
        case hashes
        case expectedBinding = "expected_binding"
    }

    public init(hashes: [String], expectedBinding: VerifyBinding? = nil) {
        self.hashes = hashes
        self.expectedBinding = expectedBinding
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hashes, forKey: .hashes)
        try container.encodeIfPresent(expectedBinding, forKey: .expectedBinding)
    }
}

/// `asset.verify_present` 响应载荷（兼容服务端 `#[serde(default)]` 并解析 `binding` 四元组）。
public struct AssetVerifyPresentReply: Codable, Equatable, Sendable {
    public let verified: [String]
    public let missing: [String]
    public let binding: VerifyBinding?

    enum CodingKeys: String, CodingKey {
        case verified
        case missing
        case binding
    }

    public init(
        verified: [String] = [],
        missing: [String] = [],
        binding: VerifyBinding? = nil
    ) {
        self.verified = verified
        self.missing = missing
        self.binding = binding
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.verified = try container.decodeIfPresent([String].self, forKey: .verified) ?? []
        self.missing = try container.decodeIfPresent([String].self, forKey: .missing) ?? []
        self.binding = try container.decodeIfPresent(VerifyBinding.self, forKey: .binding)
    }
}

/// 安全释放空间执行期间的可区分失败原因（Fail-Closed，不允许静默降级）。
public enum SafeCleanupError: Error, Equatable, Sendable {
    case desktopLacksCapability
    case notPaired
    case roleForbidden
    case libraryUnavailable
    case desktopOutdated
    case phoneOutdated
    case disconnected
    case timedOut
    case invalidRequest(String)
    case invalidReply(String)
    case bindingMismatch(String)
    case reverificationFailed(missingCount: Int)
    case evidenceExpired
    case localStateChanged
    case journalWriteFailed(String)
    case transportFailed(String)
    case photoLibraryPermissionDenied
    case deletionFailed(String)
    case partialDeletionFailed(completed: SafeCleanupExecutionResult, reason: String)
}

/// 实盘存在性校验客户端边界（便于注入 mock 做确定性/反证测试）。
public protocol SafeCleanupCapabilityVerifying: Sendable {
    /// 校验桌面端能力是否满足（`Hello.capabilities` 含 `asset.verify_present.bound.v1`）。
    func checkDesktopCapability() async throws
    /// 发起单批（<= 200 hashes）强绑定 `asset.verify_present` 实盘核验。
    /// - Parameter expectedBinding: 初验首块传 `nil` 锁定非空 `planBinding`；后续分块与每批提交前必传 `planBinding`。
    func verifyPresent(hashes: [String], expectedBinding: VerifyBinding?) async throws -> AssetVerifyPresentReply
}

public extension SafeCleanupCapabilityVerifying {
    func verifyPresent(hashes: [String]) async throws -> AssetVerifyPresentReply {
        try await verifyPresent(hashes: hashes, expectedBinding: nil)
    }
}

/// 基于既有 `ProtoClient.call` 的非核心 `asset.verify_present` 校验器。
public final class ProtoSafeCleanupVerifier: SafeCleanupCapabilityVerifying, @unchecked Sendable {
    public typealias RPCInvoker = @Sendable (AssetVerifyPresentRequest, UInt64) async throws -> AssetVerifyPresentReply
    public typealias CapabilitiesProvider = @Sendable () -> [String]?
    public typealias SleepFn = @Sendable (UInt64) async throws -> Void
    public typealias PairingRejectedHandler = @Sendable (SafeCleanupError) -> Void

    private let invokeRPC: RPCInvoker
    private let capabilitiesProvider: CapabilitiesProvider
    private let timeoutMs: UInt64
    private let sleep: SleepFn
    private let onPairingRejected: PairingRejectedHandler?

    /// 使用正式 `ProtoClient` 构造校验器。
    public convenience init(
        client: ProtoClient,
        capabilitiesProvider: @escaping CapabilitiesProvider,
        timeoutMs: UInt64 = SafeCleanupProto.verifyTimeoutMs,
        sleep: SleepFn? = nil,
        onPairingRejected: PairingRejectedHandler? = nil
    ) {
        self.init(
            invokeRPC: { request, requestTimeoutMs in
                try await client.call(
                    SafeCleanupProto.method,
                    request,
                    as: AssetVerifyPresentReply.self,
                    timeoutMs: requestTimeoutMs
                )
            },
            capabilitiesProvider: capabilitiesProvider,
            timeoutMs: timeoutMs,
            sleep: sleep,
            onPairingRejected: onPairingRejected
        )
    }

    /// 供单元测试注入自定义 RPC 与时钟的构造器（避免 Swift 6.3.3 async 默认闭包参数限制）。
    public init(
        invokeRPC: @escaping RPCInvoker,
        capabilitiesProvider: @escaping CapabilitiesProvider,
        timeoutMs: UInt64 = SafeCleanupProto.verifyTimeoutMs,
        sleep: SleepFn? = nil,
        onPairingRejected: PairingRejectedHandler? = nil
    ) {
        self.invokeRPC = invokeRPC
        self.capabilitiesProvider = capabilitiesProvider
        self.timeoutMs = timeoutMs
        self.sleep = sleep ?? { ns in try await Task.sleep(nanoseconds: ns) }
        self.onPairingRejected = onPairingRejected
    }

    public func checkDesktopCapability() async throws {
        guard let caps = capabilitiesProvider() else {
            throw SafeCleanupError.disconnected
        }
        guard caps.contains(SafeCleanupProto.capability) else {
            throw SafeCleanupError.desktopLacksCapability
        }
    }

    public func verifyPresent(
        hashes: [String],
        expectedBinding: VerifyBinding?
    ) async throws -> AssetVerifyPresentReply {
        try await checkDesktopCapability()
        guard !hashes.isEmpty else {
            return AssetVerifyPresentReply(verified: [], missing: [], binding: expectedBinding)
        }
        guard hashes.count <= SafeCleanupProto.verifyBatchMax else {
            throw SafeCleanupError.invalidRequest("batch size \(hashes.count) exceeds \(SafeCleanupProto.verifyBatchMax)")
        }
        for hash in hashes {
            guard SafeCleanupProto.isValidLowerHex64(hash) else {
                throw SafeCleanupError.invalidRequest("invalid hash format")
            }
        }
        if let expectedBinding, !expectedBinding.isValid {
            throw SafeCleanupError.invalidRequest("invalid expected_binding")
        }

        let request = AssetVerifyPresentRequest(hashes: hashes, expectedBinding: expectedBinding)
        let reply: AssetVerifyPresentReply
        do {
            reply = try await runWithTimeout(timeoutMs: timeoutMs) { [invokeRPC] in
                try await invokeRPC(request, self.timeoutMs)
            }
        } catch let error as SafeCleanupError {
            if error == .notPaired {
                onPairingRejected?(error)
            }
            throw error
        } catch let rejection as ProtoRejection {
            let mapped = mapRejection(rejection)
            if mapped == .notPaired {
                onPairingRejected?(mapped)
            }
            throw mapped
        } catch let malformed as ProtoMalformed {
            throw SafeCleanupError.invalidReply(malformed.detail)
        } catch is CancellationError {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw SafeCleanupError.disconnected
        } catch {
            throw SafeCleanupError.transportFailed(error.localizedDescription)
        }

        return try Self.validateReply(reply, expectedHashes: hashes, expectedBinding: expectedBinding)
    }

    /// 严格校验返回结果：
    /// 1) `verified` 与 `missing` 必须互斥、无重复、且并集严格覆盖去重后的输入；
    /// 2) `reply.binding` 必须非空且合法；若调用方携带了 `expectedBinding`，必须精确相等。
    public static func validateReply(
        _ reply: AssetVerifyPresentReply,
        expectedHashes: [String],
        expectedBinding: VerifyBinding? = nil
    ) throws -> AssetVerifyPresentReply {
        let expectedSet = Set(expectedHashes)
        let verifiedSet = Set(reply.verified)
        let missingSet = Set(reply.missing)

        guard verifiedSet.count == reply.verified.count,
              missingSet.count == reply.missing.count else {
            throw SafeCleanupError.invalidReply("duplicate hash in verify_present reply")
        }
        guard verifiedSet.isDisjoint(with: missingSet) else {
            throw SafeCleanupError.invalidReply("overlapping verified and missing hashes")
        }
        guard verifiedSet.union(missingSet) == expectedSet else {
            throw SafeCleanupError.invalidReply("reply hashes do not match requested hashes")
        }
        guard let binding = reply.binding, binding.isValid else {
            throw SafeCleanupError.invalidReply("missing or invalid verify binding")
        }
        if let expectedBinding, binding != expectedBinding {
            throw SafeCleanupError.bindingMismatch("verify binding mismatch")
        }
        return reply
    }

    private func runWithTimeout(
        timeoutMs: UInt64,
        operation: @escaping @Sendable () async throws -> AssetVerifyPresentReply
    ) async throws -> AssetVerifyPresentReply {
        try await Self.runBounded(timeoutMs: timeoutMs, sleep: sleep, operation: operation)
    }

    /// 非阻塞总截止时间控制器：统一覆盖前置连接/绑定等待与 RPC 执行；
    /// 定时器触发或外层取消时立即恢复调用方并向底层发取消信号，不等待不响应取消的分离任务退出，迟到返回安全丢弃。
    public static func runBounded<T: Sendable>(
        timeoutMs: UInt64,
        sleep: SleepFn? = nil,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let sleepFn = sleep ?? { ns in try await Task.sleep(nanoseconds: ns) }
        let delayNs = timeoutMs.saturatingMultiply(1_000_000)
        let race = BoundedRaceState<T>()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let worker = Task {
                    do {
                        let value = try await operation()
                        race.finish(.success(value))
                    } catch {
                        race.finish(.failure(error))
                    }
                }
                let timer = Task {
                    do {
                        try await sleepFn(delayNs)
                        race.finish(.failure(SafeCleanupError.timedOut))
                    } catch {
                        // 被主结果/外层取消时静默退出
                    }
                }
                race.start(continuation: continuation, worker: worker, timer: timer)
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    private func mapRejection(_ rejection: ProtoRejection) -> SafeCleanupError {
        guard let error = rejection.error else {
            return .transportFailed("rejected without error payload")
        }
        switch error.reasonKind {
        case .notPaired:
            return .notPaired
        case .roleForbidden:
            return .roleForbidden
        case .libraryUnavailable:
            return .libraryUnavailable
        case .badRequest:
            return .invalidRequest(error.reason)
        case .desktopOutdated, .unsupportedMethod:
            return .desktopOutdated
        case .phoneOutdated:
            return .phoneOutdated
        default:
            return .transportFailed("\(error.code):\(error.reason)")
        }
    }
}

private final class BoundedRaceState<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pendingResult: Result<T, Error>?
    private var completed = false
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    func start(
        continuation: CheckedContinuation<T, Error>,
        worker: Task<Void, Never>,
        timer: Task<Void, Never>
    ) {
        lock.lock()
        if completed, let pending = pendingResult {
            pendingResult = nil
            lock.unlock()
            worker.cancel()
            timer.cancel()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        self.worker = worker
        self.timer = timer
        lock.unlock()
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let cont = continuation
        continuation = nil
        if cont == nil {
            pendingResult = result
        }
        let w = worker
        let t = timer
        worker = nil
        timer = nil
        lock.unlock()

        w?.cancel()
        t?.cancel()
        if let cont {
            cont.resume(with: result)
        }
    }
}

private extension UInt64 {
    func saturatingMultiply(_ rhs: UInt64) -> UInt64 {
        let (result, overflow) = multipliedReportingOverflow(by: rhs)
        return overflow ? UInt64.max : result
    }
}
