import Foundation

/// 0.13 M3 手机端安全释放空间协议常量与配额上限。
public enum SafeCleanupProto {
    /// 桌面端在 `Hello.capabilities` 中声明的实盘校验能力标识。
    public static let capability = "asset.verify_present.v1"
    /// 实盘校验 RPC 方法名。
    public static let method = "asset.verify_present"
    /// `asset.verify_present` 单批最大 hash 数（与服务端 `VERIFY_PRESENT_BATCH_MAX` 一致）。
    public static let verifyBatchMax = 200
    /// 单批 `asset.verify_present` 超时时间（毫秒）。
    public static let verifyTimeoutMs: UInt64 = 15_000
    /// 单批 `PHAssetChangeRequest.deleteAssets` 上限（张）。
    public static let deleteBatchMax = 5_000

    /// 校验是否为 64 位小写十六进制内容摘要（BLAKE3 / SHA-256 线格式要求）。
    public static func isValidLowerHex64(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == 64 else { return false }
        return utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }
}

/// `asset.verify_present` 请求载荷（与 `crates/proto/src/msgs.rs` 对齐）。
public struct AssetVerifyPresentRequest: Codable, Equatable, Sendable {
    public let hashes: [String]

    public init(hashes: [String]) {
        self.hashes = hashes
    }
}

/// `asset.verify_present` 响应载荷（兼容服务端 `#[serde(default)]`）。
public struct AssetVerifyPresentReply: Codable, Equatable, Sendable {
    public let verified: [String]
    public let missing: [String]

    enum CodingKeys: String, CodingKey {
        case verified
        case missing
    }

    public init(verified: [String] = [], missing: [String] = []) {
        self.verified = verified
        self.missing = missing
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.verified = try container.decodeIfPresent([String].self, forKey: .verified) ?? []
        self.missing = try container.decodeIfPresent([String].self, forKey: .missing) ?? []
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
    case transportFailed(String)
    case photoLibraryPermissionDenied
    case deletionFailed(String)
}

/// 实盘存在性校验客户端边界（便于注入 mock 做确定性/反证测试）。
public protocol SafeCleanupCapabilityVerifying: Sendable {
    /// 校验桌面端能力是否满足（`Hello.capabilities` 含 `asset.verify_present.v1`）。
    func checkDesktopCapability() async throws
    /// 发起单批（<= 200 hashes）`asset.verify_present` 实盘核验。
    func verifyPresent(hashes: [String]) async throws -> AssetVerifyPresentReply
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

    public func verifyPresent(hashes: [String]) async throws -> AssetVerifyPresentReply {
        try await checkDesktopCapability()
        guard !hashes.isEmpty else {
            return AssetVerifyPresentReply(verified: [], missing: [])
        }
        guard hashes.count <= SafeCleanupProto.verifyBatchMax else {
            throw SafeCleanupError.invalidRequest("batch size \(hashes.count) exceeds \(SafeCleanupProto.verifyBatchMax)")
        }
        for hash in hashes {
            guard SafeCleanupProto.isValidLowerHex64(hash) else {
                throw SafeCleanupError.invalidRequest("invalid hash format")
            }
        }

        let request = AssetVerifyPresentRequest(hashes: hashes)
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
            throw SafeCleanupError.disconnected
        } catch {
            throw SafeCleanupError.transportFailed(error.localizedDescription)
        }

        return try Self.validateReply(reply, expectedHashes: hashes)
    }

    /// 严格校验返回结果：`verified` 与 `missing` 必须互斥、无重复、且并集严格覆盖去重后的输入。
    public static func validateReply(
        _ reply: AssetVerifyPresentReply,
        expectedHashes: [String]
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
        return reply
    }

    private func runWithTimeout(
        timeoutMs: UInt64,
        operation: @escaping @Sendable () async throws -> AssetVerifyPresentReply
    ) async throws -> AssetVerifyPresentReply {
        let delayNs = timeoutMs.saturatingMultiply(1_000_000)
        return try await withThrowingTaskGroup(of: AssetVerifyPresentReply.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask { [sleep] in
                try await sleep(delayNs)
                throw SafeCleanupError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw SafeCleanupError.timedOut
            }
            return first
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

private extension UInt64 {
    func saturatingMultiply(_ rhs: UInt64) -> UInt64 {
        let (result, overflow) = multipliedReportingOverflow(by: rhs)
        return overflow ? UInt64.max : result
    }
}
