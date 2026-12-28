// P-Pass 协议：crates/proto 线上 JSON 的 Swift 镜像（对位 Android `proto/Proto.kt`）。
//
// 逐字段对位 crates/proto/src/msgs.rs / error.rs / version.rs。漂移由 GoldenContractTests 抓：它解码的就是
// Rust 侧 `cargo test -p proto` 断言的那批 insta 样本（crates/proto/tests/snapshots），并要求重新编码后与样本
// **JSON 值全等**——比 Android 的子集比对更严，所以每个类型的编码都是手写的：
//   - `#[serde(default)]`           → 缺键取 Rust 的 Default（不是 Swift 的零值，例如 min_ver=1、limit=200、role="member"）
//   - `skip_serializing_if = …`      → 对应条件下省略键
//   - 不带 skip 的 `Option<T>`        → nil 写成显式 `null`（`encodeNullable`）
//
// 帧编解码（u32 LE 长度前缀）与 BLAKE3 不在这里：它们来自 #313 的 XCFramework，见 `Transport.swift`。
import Foundation

public enum ProtoVersion {
    public static let current: UInt16 = 3
    public static let minSupported: UInt16 = 3
    /// #1070：缺 `ver` / `min_ver` 的帧来自 v2 之前的发送方。
    public static let v1: UInt16 = 1
}

// MARK: - Envelope

/// #1070：`ver` / `min_ver` = 发送方的协议版本 / 最低接受版本。新建时取本端版本；解码缺键 = v1 发送方（与 Rust 一致）。
public struct Req: Codable, Equatable, Sendable {
    public var id: String
    public var method: String
    public var params: JSONValue
    public var minVer: UInt16
    public var ver: UInt16

    public init(
        id: String = "", method: String = "", params: JSONValue = .null,
        minVer: UInt16 = ProtoVersion.minSupported, ver: UInt16 = ProtoVersion.current
    ) {
        self.id = id
        self.method = method
        self.params = params
        self.minVer = minVer
        self.ver = ver
    }

    enum CodingKeys: String, CodingKey { case id, method, params, minVer = "min_ver", ver }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: "")
        method = try c.value(.method, default: "")
        params = try c.value(.params, default: .null)
        minVer = try c.value(.minVer, default: ProtoVersion.v1)
        ver = try c.value(.ver, default: ProtoVersion.v1)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(method, forKey: .method)
        try c.encode(params, forKey: .params)
        try c.encode(ver, forKey: .ver)
        try c.encode(minVer, forKey: .minVer)
    }
}

/// #1070 协议 v2 错误：粗类别 `code` + 登记表里的 `reason`（见 `ProtoReason`）+ 可选 `params`。
/// `msgKey` 为现有调用点保留：v2 桌面从不发（恒为空串），只有它对 v1 信封的拒绝带冻结的垫片值。
/// 与 Rust 一致，缺键取默认值；未登记的 `reason` 原样保留在字符串里。
public struct RespError: Codable, Equatable, Sendable, Error {
    public var code: String
    public var msgKey: String
    public var reason: String
    public var params: JSONValue?

    public init(code: String, msgKey: String = "", reason: String = "", params: JSONValue? = nil) {
        self.code = code
        self.msgKey = msgKey
        self.reason = reason
        self.params = params
    }

    /// `reason` 映射到登记表；未登记 → `.unknown`。
    public var reasonKind: ProtoReason { ProtoReason(wire: reason) }

    enum CodingKeys: String, CodingKey { case code, msgKey = "msg_key", reason, params }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.value(.code, default: "")
        msgKey = try c.value(.msgKey, default: "")
        reason = try c.value(.reason, default: "")
        params = try c.decodeIfPresent(JSONValue.self, forKey: .params).flatMap { $0 == .null ? nil : $0 }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(code, forKey: .code)
        try c.encode(reason, forKey: .reason)
        try c.encodeIfPresent(params, forKey: .params)
        if !msgKey.isEmpty { try c.encode(msgKey, forKey: .msgKey) }
    }
}

/// #1070：`proto::Reason` 的镜像（线上字符串由 `reasons_registry` 金样钉死）。新值解码不失败，落到 `.unknown`。
public enum ProtoReason: String, CaseIterable, Sendable {
    case notPaired = "not_paired"
    case roleForbidden = "role_forbidden"
    case pairTokenInvalid = "pair_token_invalid"
    /// #1118：`pair.confirm` 的密钥确认对不上（验证码输错）——这次申请作废，要重新扫码。
    case pairCodeWrong = "pair_code_wrong"
    case phoneOutdated = "phone_outdated"
    case desktopOutdated = "desktop_outdated"
    case unsupportedMethod = "unsupported_method"
    case badRequest = "bad_request"
    case notFound = "not_found"
    case `internal` = "internal"
    case backupFailed = "backup_failed"
    case storageFull = "storage_full"
    case libraryUnavailable = "library_unavailable"
    case storageFailed = "storage_failed"
    case fetchFailed = "fetch_failed"
    case pairingMismatch = "pairing_mismatch"
    case grantNotFound = "grant_not_found"
    case grantConflict = "grant_conflict"
    case cancelled = "cancelled"
    case unknown = ""

    public init(wire: String) {
        self = wire.isEmpty ? .unknown : (ProtoReason(rawValue: wire) ?? .unknown)
    }
}

/// #1070：`ver` / `min_ver` 解码缺键 = v1 桌面；新建时取本端版本（对位 Rust `Resp::default`）。
public struct Resp: Codable, Equatable, Sendable {
    public var id: String
    public var ok: Bool
    public var result: JSONValue?
    public var error: RespError?
    public var ver: UInt16
    public var minVer: UInt16

    public init(
        id: String = "", ok: Bool = false, result: JSONValue? = nil, error: RespError? = nil,
        ver: UInt16 = ProtoVersion.current, minVer: UInt16 = ProtoVersion.minSupported
    ) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
        self.ver = ver
        self.minVer = minVer
    }

    enum CodingKeys: String, CodingKey { case id, ok, result, error, ver, minVer = "min_ver" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, default: "")
        ok = try c.value(.ok, default: false)
        // serde 把 `"result": null` 解成 None。
        result = try c.decodeIfPresent(JSONValue.self, forKey: .result).flatMap { $0 == .null ? nil : $0 }
        error = try c.decodeIfPresent(RespError.self, forKey: .error)
        ver = try c.value(.ver, default: ProtoVersion.v1)
        minVer = try c.value(.minVer, default: ProtoVersion.v1)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(ok, forKey: .ok)
        try c.encodeIfPresent(result, forKey: .result)
        try c.encodeIfPresent(error, forKey: .error)
        try c.encode(ver, forKey: .ver)
        try c.encode(minVer, forKey: .minVer)
    }
}

// MARK: - Hello

public struct Hello: Codable, Equatable, Sendable {
    public var protoVer: UInt16
    public var capabilities: [String]
    public var deviceName: String
    /// 只有已配对成员会收到；未配对时省略。
    public var pairingId: String?
    /// #413 §7：桌面健康。旧桌面不报 → nil，手机视为健康。
    public var health: DesktopHealthWire?

    public init(protoVer: UInt16 = ProtoVersion.current, capabilities: [String] = [], deviceName: String = "", pairingId: String? = nil, health: DesktopHealthWire? = nil) {
        self.protoVer = protoVer
        self.capabilities = capabilities
        self.deviceName = deviceName
        self.pairingId = pairingId
        self.health = health
    }

    enum CodingKeys: String, CodingKey {
        case protoVer = "proto_ver", capabilities, deviceName = "device_name", pairingId = "pairing_id", health
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protoVer = try c.value(.protoVer, default: ProtoVersion.current)
        capabilities = try c.value(.capabilities, default: [])
        deviceName = try c.value(.deviceName, default: "")
        pairingId = try c.decodeIfPresent(String.self, forKey: .pairingId)
        health = try c.decodeIfPresent(DesktopHealthWire.self, forKey: .health)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(protoVer, forKey: .protoVer)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encode(deviceName, forKey: .deviceName)
        try c.encodeIfPresent(pairingId, forKey: .pairingId)
        try c.encodeIfPresent(health, forKey: .health)
    }
}

/// `hello` 回复里的 `health`（Rust `DesktopHealth`）。字段名是固定的跨端契约。
///
/// **缺键默认值跟 Android，不跟 Rust**：Rust 的 derive Default 给两个布尔 `false`，Android 的 `HelloHealth`
/// 给 `true`。解释这个字段的是手机，两台手机必须对同一帧得出同一结论，所以跟 Android（登记在 PPassCore
/// 的差异清单里）。线上 daemon 总是三个键都写，这条分歧只在「缺键」时才显形。
public struct DesktopHealthWire: Codable, Equatable, Sendable {
    /// `null` = 这个平台答不上来，不是 0。
    public var freeBytes: Int64?
    public var libraryWritable: Bool
    public var indexOk: Bool

    public init(freeBytes: Int64? = nil, libraryWritable: Bool = true, indexOk: Bool = true) {
        self.freeBytes = freeBytes
        self.libraryWritable = libraryWritable
        self.indexOk = indexOk
    }

    enum CodingKeys: String, CodingKey { case freeBytes = "free_bytes", libraryWritable = "library_writable", indexOk = "index_ok" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        freeBytes = try c.decodeIfPresent(Int64.self, forKey: .freeBytes)
        libraryWritable = try c.value(.libraryWritable, default: true)
        indexOk = try c.value(.indexOk, default: true)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeNullable(freeBytes, forKey: .freeBytes)
        try c.encode(libraryWritable, forKey: .libraryWritable)
        try c.encode(indexOk, forKey: .indexOk)
    }
}

// MARK: - Pair

public struct PairRequest: Codable, Equatable, Sendable {
    public var token: String
    public var deviceName: String
    public var role: String
    /// NET-10：true = 排队即答、之后轮询 `pair.status`。false 时省略（旧帧逐字节不变）。
    public var ackThenPoll: Bool
    /// #1118：手机的 SPAKE2 消息（hex，66 个字符）。电脑据此在业主输入验证码后回 `pake_b`；空 = 旧手机，电脑回 `phone_outdated`。
    /// 空串时省略（旧样本逐字节不变）。
    public var pakeA: String

    public init(token: String = "", deviceName: String = "", role: String = "member", ackThenPoll: Bool = false, pakeA: String = "") {
        self.token = token
        self.deviceName = deviceName
        self.role = role
        self.ackThenPoll = ackThenPoll
        self.pakeA = pakeA
    }

    enum CodingKeys: String, CodingKey { case token, deviceName = "device_name", role, ackThenPoll = "ack_then_poll", pakeA = "pake_a" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.value(.token, default: "")
        deviceName = try c.value(.deviceName, default: "")
        role = try c.value(.role, default: "member")
        ackThenPoll = try c.value(.ackThenPoll, default: false)
        pakeA = try c.value(.pakeA, default: "")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(token, forKey: .token)
        try c.encode(deviceName, forKey: .deviceName)
        try c.encode(role, forKey: .role)
        if ackThenPoll { try c.encode(true, forKey: .ackThenPoll) }
        if !pakeA.isEmpty { try c.encode(pakeA, forKey: .pakeA) }
    }
}

public struct PairSubmitted: Codable, Equatable, Sendable {
    public var accepted: Bool
    public var requestId: String
    public var ttlMs: Int64

    public init(accepted: Bool = false, requestId: String = "", ttlMs: Int64 = 0) {
        self.accepted = accepted
        self.requestId = requestId
        self.ttlMs = ttlMs
    }

    enum CodingKeys: String, CodingKey { case accepted, requestId = "request_id", ttlMs = "ttl_ms" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accepted = try c.value(.accepted, default: false)
        requestId = try c.value(.requestId, default: "")
        ttlMs = try c.value(.ttlMs, default: 0)
    }
}

public struct PairStatusRequest: Codable, Equatable, Sendable {
    public var requestId: String

    public init(requestId: String = "") { self.requestId = requestId }

    enum CodingKeys: String, CodingKey { case requestId = "request_id" }

    public init(from decoder: Decoder) throws {
        requestId = try decoder.container(keyedBy: CodingKeys.self).value(.requestId, default: "")
    }
}

public struct PairStatusReply: Codable, Equatable, Sendable {
    /// pending / accepted / denied / expired / not_found / failed（#1118：验证码对不上，这次申请作废）
    public var state: String
    public var accepted: PairAccepted?
    public var msgKey: String?
    /// #1118：电脑的 SPAKE2 回应（hex）。`pending` 且业主输完验证码后出现；手机据此算 `confirm_a` 发 `pair.confirm`。
    public var pakeB: String?
    /// #1118：电脑的密钥确认（hex）。`accepted` 时必带；手机 `verify` 通过才保存配对。
    public var confirmB: String?

    public init(state: String = "", accepted: PairAccepted? = nil, msgKey: String? = nil, pakeB: String? = nil, confirmB: String? = nil) {
        self.state = state
        self.accepted = accepted
        self.msgKey = msgKey
        self.pakeB = pakeB
        self.confirmB = confirmB
    }

    enum CodingKeys: String, CodingKey { case state, accepted, msgKey = "msg_key", pakeB = "pake_b", confirmB = "confirm_b" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.value(.state, default: "")
        accepted = try c.decodeIfPresent(PairAccepted.self, forKey: .accepted)
        msgKey = try c.decodeIfPresent(String.self, forKey: .msgKey)
        pakeB = try c.decodeIfPresent(String.self, forKey: .pakeB)
        confirmB = try c.decodeIfPresent(String.self, forKey: .confirmB)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(accepted, forKey: .accepted)
        try c.encodeIfPresent(msgKey, forKey: .msgKey)
        try c.encodeIfPresent(pakeB, forKey: .pakeB)
        try c.encodeIfPresent(confirmB, forKey: .confirmB)
    }
}

/// #1118：`pair.confirm` 的参数——手机对这一次申请的密钥确认（`confirm_a`，hex）。同一个值重发是幂等的。
public struct PairConfirmRequest: Codable, Equatable, Sendable {
    public var requestId: String
    public var confirmA: String

    public init(requestId: String = "", confirmA: String = "") {
        self.requestId = requestId
        self.confirmA = confirmA
    }

    enum CodingKeys: String, CodingKey { case requestId = "request_id", confirmA = "confirm_a" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.value(.requestId, default: "")
        confirmA = try c.value(.confirmA, default: "")
    }
}

public struct PairAccepted: Codable, Equatable, Sendable {
    public var storageDeviceName: String
    public var pairingId: String

    public init(storageDeviceName: String = "", pairingId: String = "") {
        self.storageDeviceName = storageDeviceName
        self.pairingId = pairingId
    }

    enum CodingKeys: String, CodingKey { case storageDeviceName = "storage_device_name", pairingId = "pairing_id" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        storageDeviceName = try c.value(.storageDeviceName, default: "")
        pairingId = try c.value(.pairingId, default: "")
    }
}

// MARK: - Timeline

public struct TimelineQuery: Codable, Equatable, Sendable {
    /// 不带 skip：nil 写成 `null`。
    public var cursor: String?
    public var limit: UInt32

    public init(cursor: String? = nil, limit: UInt32 = 200) {
        self.cursor = cursor
        self.limit = limit
    }

    enum CodingKeys: String, CodingKey { case cursor, limit }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cursor = try c.decodeIfPresent(String.self, forKey: .cursor)
        limit = try c.value(.limit, default: 200)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeNullable(cursor, forKey: .cursor)
        try c.encode(limit, forKey: .limit)
    }
}

public struct TimelinePage: Codable, Equatable, Sendable {
    public var items: [AssetMeta]
    /// 不带 skip：nil 写成 `null`。
    public var next: String?

    public init(items: [AssetMeta] = [], next: String? = nil) {
        self.items = items
        self.next = next
    }

    enum CodingKeys: String, CodingKey { case items, next }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.value(.items, default: [])
        next = try c.decodeIfPresent(String.self, forKey: .next)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items)
        try c.encodeNullable(next, forKey: .next)
    }
}

public struct MotionClip: Codable, Equatable, Sendable {
    public var blobHash: String
    public var offset: UInt64
    public var length: UInt64
    public var kind: String

    public init(blobHash: String = "", offset: UInt64 = 0, length: UInt64 = 0, kind: String = "") {
        self.blobHash = blobHash
        self.offset = offset
        self.length = length
        self.kind = kind
    }

    enum CodingKeys: String, CodingKey {
        case blobHash = "blob_hash", offset, length, kind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        blobHash = try c.value(.blobHash, default: "")
        offset = try c.value(.offset, default: 0)
        length = try c.value(.length, default: 0)
        kind = try c.value(.kind, default: "")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(blobHash, forKey: .blobHash)
        try c.encode(offset, forKey: .offset)
        try c.encode(length, forKey: .length)
        try c.encode(kind, forKey: .kind)
    }
}

public struct AssetMeta: Codable, Equatable, Sendable {
    public var hash: String
    public var takenAt: Int64
    public var mediaType: String
    public var width: UInt32
    public var height: UInt32
    public var bytes: UInt64
    public var srcDevice: String?
    public var durationMs: UInt64?
    public var thumbhash: String?
    public var sourceCount: UInt32?
    public var pairId: String?
    public var pairRole: String?
    public var motionClip: MotionClip?

    public init(
        hash: String = "",
        takenAt: Int64 = 0,
        mediaType: String = "",
        width: UInt32 = 0,
        height: UInt32 = 0,
        bytes: UInt64 = 0,
        srcDevice: String? = nil,
        durationMs: UInt64? = nil,
        thumbhash: String? = nil,
        sourceCount: UInt32? = nil,
        pairId: String? = nil,
        pairRole: String? = nil,
        motionClip: MotionClip? = nil
    ) {
        self.hash = hash
        self.takenAt = takenAt
        self.mediaType = mediaType
        self.width = width
        self.height = height
        self.bytes = bytes
        self.srcDevice = srcDevice
        self.durationMs = durationMs
        self.thumbhash = thumbhash
        self.sourceCount = sourceCount
        self.pairId = pairId
        self.pairRole = pairRole
        self.motionClip = motionClip
    }

    enum CodingKeys: String, CodingKey {
        case hash, takenAt = "taken_at", mediaType = "media_type", width, height, bytes, srcDevice = "src_device"
        case durationMs = "duration_ms", thumbhash, sourceCount = "source_count"
        case pairId = "pair_id", pairRole = "pair_role", motionClip = "motion_clip"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hash = try c.value(.hash, default: "")
        takenAt = try c.value(.takenAt, default: 0)
        mediaType = try c.value(.mediaType, default: "")
        width = try c.value(.width, default: 0)
        height = try c.value(.height, default: 0)
        bytes = try c.value(.bytes, default: 0)
        srcDevice = try c.decodeIfPresent(String.self, forKey: .srcDevice)
        durationMs = try c.decodeIfPresent(UInt64.self, forKey: .durationMs)
        thumbhash = try c.decodeIfPresent(String.self, forKey: .thumbhash)
        sourceCount = try c.decodeIfPresent(UInt32.self, forKey: .sourceCount)
        pairId = try c.decodeIfPresent(String.self, forKey: .pairId)
        pairRole = try c.decodeIfPresent(String.self, forKey: .pairRole)
        motionClip = try c.decodeIfPresent(MotionClip.self, forKey: .motionClip)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hash, forKey: .hash)
        try c.encode(takenAt, forKey: .takenAt)
        try c.encode(mediaType, forKey: .mediaType)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode(bytes, forKey: .bytes)
        try c.encodeIfPresent(srcDevice, forKey: .srcDevice)
        try c.encodeIfPresent(durationMs, forKey: .durationMs)
        try c.encodeIfPresent(thumbhash, forKey: .thumbhash)
        try c.encodeIfPresent(sourceCount, forKey: .sourceCount)
        try c.encodeIfPresent(pairId, forKey: .pairId)
        try c.encodeIfPresent(pairRole, forKey: .pairRole)
        try c.encodeIfPresent(motionClip, forKey: .motionClip)
    }
}

// MARK: - Thumbnail

/// 线上是裸 u32（256 / 1024），不是字符串。其它值解码失败，与 Rust 一致。
public enum ThumbSize: UInt32, Codable, Equatable, Sendable {
    case s256 = 256
    case s1024 = 1024

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(UInt32.self)
        guard let size = ThumbSize(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown ThumbSize: \(raw) (expected 256 or 1024)"))
        }
        self = size
    }
}

public struct ThumbGet: Codable, Equatable, Sendable {
    public var hash: String
    public var size: ThumbSize

    public init(hash: String = "", size: ThumbSize = .s256) {
        self.hash = hash
        self.size = size
    }

    enum CodingKeys: String, CodingKey { case hash, size }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hash = try c.value(.hash, default: "")
        size = try c.value(.size, default: .s256)
    }
}

public struct ThumbData: Codable, Equatable, Sendable {
    public var jpegBase64: String
    /// false 时省略。
    public var placeholder: Bool
    /// 0 时省略。
    public var retryAfterMs: UInt64

    public init(jpegBase64: String = "", placeholder: Bool = false, retryAfterMs: UInt64 = 0) {
        self.jpegBase64 = jpegBase64
        self.placeholder = placeholder
        self.retryAfterMs = retryAfterMs
    }

    enum CodingKeys: String, CodingKey { case jpegBase64 = "jpeg_base64", placeholder, retryAfterMs = "retry_after_ms" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jpegBase64 = try c.value(.jpegBase64, default: "")
        placeholder = try c.value(.placeholder, default: false)
        retryAfterMs = try c.value(.retryAfterMs, default: 0)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(jpegBase64, forKey: .jpegBase64)
        if placeholder { try c.encode(true, forKey: .placeholder) }
        if retryAfterMs != 0 { try c.encode(retryAfterMs, forKey: .retryAfterMs) }
    }
}

// MARK: - Blob ticket

public struct BlobTicketRequest: Codable, Equatable, Sendable {
    public var hash: String

    public init(hash: String = "") { self.hash = hash }

    public init(from decoder: Decoder) throws {
        hash = try decoder.container(keyedBy: CodingKeys.self).value(.hash, default: "")
    }
}

public struct BlobTicketResponse: Codable, Equatable, Sendable {
    public var ticket: String

    public init(ticket: String = "") { self.ticket = ticket }

    public init(from decoder: Decoder) throws {
        ticket = try decoder.container(keyedBy: CodingKeys.self).value(.ticket, default: "")
    }
}

// MARK: - Flow 逐张交付

/// `flow.offer` 的参数。queue_sequence = order 行 id，初始 lease_token = `lease-<id>`，失败重提后携带新 token。
public struct FlowFetchRequest: Codable, Equatable, Sendable {
    public var queueSequence: UInt64
    public var pairingId: String
    public var leaseToken: String
    public var contentHash: String
    public var fileName: String
    public var mediaType: String
    /// 这份内容的 iroh-blobs ticket。
    public var provider: String
    /// 拍摄时刻（unix ms；0 = 不知道）。
    public var captureAtMs: Int64
    /// 字节数（0 = 不知道）；桌面 offer 时按它预检空间。
    public var sizeBytes: Int64
    /// #1272：这张照片的来源。`"picked"` = 用户在系统选择器里手选；nil = 自动备份（缺省，不上线，老电脑也认得）。
    public var source: String?
    public var sourceAlbum: String?
    public var sourceKind: String?
    public var pairGroupId: String?
    public var pairRole: String?
    public var pairKind: String?
    public var pairPrimaryHash: String?

    public init(
        queueSequence: UInt64 = 0,
        pairingId: String = "",
        leaseToken: String = "",
        contentHash: String = "",
        fileName: String = "",
        mediaType: String = "",
        provider: String = "",
        captureAtMs: Int64 = 0,
        sizeBytes: Int64 = 0,
        source: String? = nil,
        sourceAlbum: String? = nil,
        sourceKind: String? = nil,
        pairGroupId: String? = nil,
        pairRole: String? = nil,
        pairKind: String? = nil,
        pairPrimaryHash: String? = nil
    ) {
        self.queueSequence = queueSequence
        self.pairingId = pairingId
        self.leaseToken = leaseToken
        self.contentHash = contentHash
        self.fileName = fileName
        self.mediaType = mediaType
        self.provider = provider
        self.captureAtMs = captureAtMs
        self.sizeBytes = sizeBytes
        self.source = source
        self.sourceAlbum = sourceAlbum
        self.sourceKind = sourceKind
        self.pairGroupId = pairGroupId
        self.pairRole = pairRole
        self.pairKind = pairKind
        self.pairPrimaryHash = pairPrimaryHash
    }

    enum CodingKeys: String, CodingKey {
        case queueSequence = "queue_sequence", pairingId = "pairing_id", leaseToken = "lease_token"
        case contentHash = "content_hash", fileName = "file_name", mediaType = "media_type", provider
        case captureAtMs = "capture_at_ms", sizeBytes = "size_bytes", source
        case sourceAlbum = "source_album", sourceKind = "source_kind"
        case pairGroupId = "pair_group_id", pairRole = "pair_role"
        case pairKind = "pair_kind", pairPrimaryHash = "pair_primary_hash"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queueSequence = try c.value(.queueSequence, default: 0)
        pairingId = try c.value(.pairingId, default: "")
        leaseToken = try c.value(.leaseToken, default: "")
        contentHash = try c.value(.contentHash, default: "")
        fileName = try c.value(.fileName, default: "")
        mediaType = try c.value(.mediaType, default: "")
        provider = try c.value(.provider, default: "")
        captureAtMs = try c.value(.captureAtMs, default: 0)
        sizeBytes = try c.value(.sizeBytes, default: 0)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        sourceAlbum = try c.decodeIfPresent(String.self, forKey: .sourceAlbum)
        sourceKind = try c.decodeIfPresent(String.self, forKey: .sourceKind)
        pairGroupId = try c.decodeIfPresent(String.self, forKey: .pairGroupId)
        pairRole = try c.decodeIfPresent(String.self, forKey: .pairRole)
        pairKind = try c.decodeIfPresent(String.self, forKey: .pairKind)
        pairPrimaryHash = try c.decodeIfPresent(String.self, forKey: .pairPrimaryHash)
    }
}

/// #851：用原图原地替换桌面上抹过地点的旧副本。iOS 不发它（见变体登记），只做线上镜像。
public struct FlowSupersedeRequest: Codable, Equatable, Sendable {
    public var pairingId: String
    public var oldHash: String
    public var newHash: String
    public var provider: String

    public init(pairingId: String = "", oldHash: String = "", newHash: String = "", provider: String = "") {
        self.pairingId = pairingId
        self.oldHash = oldHash
        self.newHash = newHash
        self.provider = provider
    }

    enum CodingKeys: String, CodingKey { case pairingId = "pairing_id", oldHash = "old_hash", newHash = "new_hash", provider }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pairingId = try c.value(.pairingId, default: "")
        oldHash = try c.value(.oldHash, default: "")
        newHash = try c.value(.newHash, default: "")
        provider = try c.value(.provider, default: "")
    }
}

/// #1070：`flow.failed` 推送载荷（`reason` 取代了 `code`）。对位 Rust `proto::FlowFailedPush`。
public struct FlowFailedPush: Codable, Equatable, Sendable {
    public var nodeId: String
    public var queueSequence: Int64
    public var pairingId: String
    public var leaseToken: String
    public var reason: String

    public init(nodeId: String = "", queueSequence: Int64 = 0, pairingId: String = "", leaseToken: String = "", reason: String = "") {
        self.nodeId = nodeId
        self.queueSequence = queueSequence
        self.pairingId = pairingId
        self.leaseToken = leaseToken
        self.reason = reason
    }

    enum CodingKeys: String, CodingKey {
        case nodeId = "node_id", queueSequence = "queue_sequence", pairingId = "pairing_id"
        case leaseToken = "lease_token", reason
    }
}

public struct FlowSupersedeReply: Codable, Equatable, Sendable {
    /// replaced / refused
    public var outcome: String
    /// 空串时省略。
    public var reason: String

    public init(outcome: String = "", reason: String = "") {
        self.outcome = outcome
        self.reason = reason
    }

    enum CodingKeys: String, CodingKey { case outcome, reason }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        outcome = try c.value(.outcome, default: "")
        reason = try c.value(.reason, default: "")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(outcome, forKey: .outcome)
        if !reason.isEmpty { try c.encode(reason, forKey: .reason) }
    }
}

/// 桌面给出的完成凭据：只在内容可靠落盘之后才有。
public struct FlowCompletionReceipt: Codable, Equatable, Sendable {
    public var queueSequence: UInt64
    public var receiptId: String
    public var pairingId: String
    public var leaseToken: String
    public var contentHash: String

    public init(queueSequence: UInt64 = 0, receiptId: String = "", pairingId: String = "", leaseToken: String = "", contentHash: String = "") {
        self.queueSequence = queueSequence
        self.receiptId = receiptId
        self.pairingId = pairingId
        self.leaseToken = leaseToken
        self.contentHash = contentHash
    }

    enum CodingKeys: String, CodingKey {
        case queueSequence = "queue_sequence", receiptId = "receipt_id", pairingId = "pairing_id"
        case leaseToken = "lease_token", contentHash = "content_hash"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queueSequence = try c.value(.queueSequence, default: 0)
        receiptId = try c.value(.receiptId, default: "")
        pairingId = try c.value(.pairingId, default: "")
        leaseToken = try c.value(.leaseToken, default: "")
        contentHash = try c.value(.contentHash, default: "")
    }
}

/// `flow.status` / `flow.suspend` / `flow.cancel_tuple` 的参数：只按 tuple 身份定位，不带 hash / provider。
public struct FlowTupleRef: Codable, Hashable, Sendable {
    public var queueSequence: UInt64
    public var pairingId: String
    public var leaseToken: String

    public init(queueSequence: UInt64 = 0, pairingId: String = "", leaseToken: String = "") {
        self.queueSequence = queueSequence
        self.pairingId = pairingId
        self.leaseToken = leaseToken
    }

    enum CodingKeys: String, CodingKey { case queueSequence = "queue_sequence", pairingId = "pairing_id", leaseToken = "lease_token" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queueSequence = try c.value(.queueSequence, default: 0)
        pairingId = try c.value(.pairingId, default: "")
        leaseToken = try c.value(.leaseToken, default: "")
    }
}

public struct FlowStatusReply: Codable, Equatable, Sendable {
    /// active / completed / cancelled / not_found
    public var state: String
    public var receipt: FlowCompletionReceipt?
    public var taskRunning: Bool
    public var failureReason: String?
    public var failureClass: String?
    public var retryAfterMs: UInt64?

    public init(state: String = "", receipt: FlowCompletionReceipt? = nil, taskRunning: Bool = false,
                failureReason: String? = nil, failureClass: String? = nil, retryAfterMs: UInt64? = nil) {
        self.state = state
        self.receipt = receipt
        self.taskRunning = taskRunning
        self.failureReason = failureReason
        self.failureClass = failureClass
        self.retryAfterMs = retryAfterMs
    }

    enum CodingKeys: String, CodingKey {
        case state, receipt, taskRunning = "task_running"
        case failureReason = "failure_reason", failureClass = "failure_class", retryAfterMs = "retry_after_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.value(.state, default: "")
        receipt = try c.decodeIfPresent(FlowCompletionReceipt.self, forKey: .receipt)
        taskRunning = try c.value(.taskRunning, default: false)
        failureReason = try c.decodeIfPresent(String.self, forKey: .failureReason)
        failureClass = try c.decodeIfPresent(String.self, forKey: .failureClass)
        retryAfterMs = try c.decodeIfPresent(UInt64.self, forKey: .retryAfterMs)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(receipt, forKey: .receipt)
        try c.encode(taskRunning, forKey: .taskRunning)
        try c.encodeIfPresent(failureReason, forKey: .failureReason)
        try c.encodeIfPresent(failureClass, forKey: .failureClass)
        try c.encodeIfPresent(retryAfterMs, forKey: .retryAfterMs)
    }
}

// MARK: - Flow 审计 outbox（AUDIT-01）

public struct FlowAuditEvent: Codable, Equatable, Sendable {
    public var eventId: String
    public var kind: String
    public var roundId: String?
    public var occurredAtMs: Int64
    public var payload: [String: String]

    public init(eventId: String = "", kind: String = "", roundId: String? = nil, occurredAtMs: Int64 = 0, payload: [String: String] = [:]) {
        self.eventId = eventId
        self.kind = kind
        self.roundId = roundId
        self.occurredAtMs = occurredAtMs
        self.payload = payload
    }

    enum CodingKeys: String, CodingKey { case eventId = "event_id", kind, roundId = "round_id", occurredAtMs = "occurred_at_ms", payload }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eventId = try c.value(.eventId, default: "")
        kind = try c.value(.kind, default: "")
        roundId = try c.decodeIfPresent(String.self, forKey: .roundId)
        occurredAtMs = try c.value(.occurredAtMs, default: 0)
        payload = try c.value(.payload, default: [:])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(eventId, forKey: .eventId)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(roundId, forKey: .roundId)
        try c.encode(occurredAtMs, forKey: .occurredAtMs)
        try c.encode(payload, forKey: .payload)
    }
}

public struct FlowAuditSubmit: Codable, Equatable, Sendable {
    public var events: [FlowAuditEvent]

    public init(events: [FlowAuditEvent] = []) { self.events = events }

    public init(from decoder: Decoder) throws {
        events = try decoder.container(keyedBy: CodingKeys.self).value(.events, default: [])
    }
}

public struct FlowAuditAccepted: Codable, Equatable, Sendable {
    public var eventIds: [String]

    public init(eventIds: [String] = []) { self.eventIds = eventIds }

    enum CodingKeys: String, CodingKey { case eventIds = "event_ids" }

    public init(from decoder: Decoder) throws {
        eventIds = try decoder.container(keyedBy: CodingKeys.self).value(.eventIds, default: [])
    }
}

// MARK: - Backup（冻结的批量协议；Flow 只用 presence 做对账）

public struct BackupBegin: Codable, Equatable, Sendable {
    public init() {}
}

public struct BackupItem: Codable, Equatable, Sendable {
    public var hash: String
    public var fileName: String
    public var mediaType: String

    public init(hash: String = "", fileName: String = "", mediaType: String = "") {
        self.hash = hash
        self.fileName = fileName
        self.mediaType = mediaType
    }

    enum CodingKeys: String, CodingKey { case hash, fileName = "file_name", mediaType = "media_type" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hash = try c.value(.hash, default: "")
        fileName = try c.value(.fileName, default: "")
        mediaType = try c.value(.mediaType, default: "")
    }
}

public struct BackupManifest: Codable, Equatable, Sendable {
    public var hashes: [String]
    /// 空时省略。
    public var items: [BackupItem]
    public var provider: String?

    public init(hashes: [String] = [], items: [BackupItem] = [], provider: String? = nil) {
        self.hashes = hashes
        self.items = items
        self.provider = provider
    }

    enum CodingKeys: String, CodingKey { case hashes, items, provider }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hashes = try c.value(.hashes, default: [])
        items = try c.value(.items, default: [])
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hashes, forKey: .hashes)
        if !items.isEmpty { try c.encode(items, forKey: .items) }
        try c.encodeIfPresent(provider, forKey: .provider)
    }
}

/// 对账：分页问桌面「这些 hash 你还在吗」（`backup.presence`）。
public struct BackupPresenceQuery: Codable, Equatable, Sendable {
    public var hashes: [String]

    public init(hashes: [String] = []) { self.hashes = hashes }

    public init(from decoder: Decoder) throws {
        hashes = try decoder.container(keyedBy: CodingKeys.self).value(.hashes, default: [])
    }
}

public struct BackupMissing: Codable, Equatable, Sendable {
    public var hashes: [String]

    public init(hashes: [String] = []) { self.hashes = hashes }

    public init(from decoder: Decoder) throws {
        hashes = try decoder.container(keyedBy: CodingKeys.self).value(.hashes, default: [])
    }
}

public struct BackupCommit: Codable, Equatable, Sendable {
    public var generation: Int64?

    public init(generation: Int64? = nil) { self.generation = generation }

    public init(from decoder: Decoder) throws {
        generation = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Int64.self, forKey: .generation)
    }
}

// MARK: - Diagnostics

public struct DiagStatusQuery: Codable, Equatable, Sendable {
    public init() {}
}

public struct DiagStatus: Codable, Equatable, Sendable {
    public var state: String
    /// 不带 skip：nil 写成 `null`。
    public var detail: String?

    public init(state: String = "", detail: String? = nil) {
        self.state = state
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey { case state, detail }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.value(.state, default: "")
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(state, forKey: .state)
        try c.encodeNullable(detail, forKey: .detail)
    }
}

// MARK: - 常量

public enum Methods {
    public static let hello = "hello"
    public static let pairRequest = "pair.request"
    public static let pairStatus = "pair.status"
    public static let pairCancel = "pair.cancel"
    /// #1118：手机的密钥确认（`PairConfirmRequest` → `PairStatusReply`）。
    public static let pairConfirm = "pair.confirm"
    public static let timelinePage = "timeline.page"
    public static let assetMeta = "asset.meta"
    public static let thumbGet = "thumb.get"
    public static let assetBlobTicket = "asset.blob_ticket"
    public static let flowOffer = "flow.offer"
    public static let flowStatus = "flow.status"
    public static let flowSuspend = "flow.suspend"
    public static let flowCancelTuple = "flow.cancel_tuple"
    public static let flowAuditSubmit = "flow.audit.submit"
    public static let flowSupersede = "flow.supersede"
    public static let backupBegin = "backup.begin"
    public static let backupManifest = "backup.manifest"
    public static let backupPresence = "backup.presence"
    public static let backupCommit = "backup.commit"
    public static let diagStatus = "diag.status"
    public static let deviceUnpair = "device.unpair"
    public static let timelineSubscribe = "timeline.subscribe"
}

public enum Capabilities {
    /// #851：桌面支持 `flow.supersede`。
    public static let flowSupersede = "flow.supersede.v1"
    public static let thumb1440 = "thumb.1440.v1"
    public static let albums = "albums.v1"
    public static let videoRange = "video.range.v1"
    public static let livephoto = "livephoto.v1"
}

public enum Codes {
    public static let notAuthorized = "NOT_AUTHORIZED"
    public static let invalidRequest = "INVALID_REQUEST"
    public static let notFound = "NOT_FOUND"
    public static let storageFull = "STORAGE_FULL"
    public static let versionMismatch = "VERSION_MISMATCH"
    public static let `internal` = "INTERNAL"
    /// #1070 新类别。
    public static let desktopStorage = "DESKTOP_STORAGE"
    public static let pathFailed = "PATH_FAILED"
    public static let flowRejected = "FLOW_REJECTED"
}
