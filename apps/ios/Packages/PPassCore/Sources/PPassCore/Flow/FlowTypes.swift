// 逐张备份循环的核心类型与端口协议（纯 Swift，不触碰平台 API）。
// 模型分三层：意图（范围/跳过/暂停）/ 事实（order）/ 待办（现算）。平台依赖全部走 protocol 注入。
import Foundation

/// 全局状态。暂停是全局的，不是 order 的状态。
public enum GlobalState: String, Sendable {
    case idle = "IDLE"
    case running = "RUNNING"
    /// 只有用户能解除。
    case paused = "PAUSED"
    /// 条件不满足 / 桌面不可达或不健康，由我们自动恢复；原因见 [EngineView.waitReason]。
    case waiting = "WAITING"
}

/// 探测时桌面带回的健康状况（领域类型；线上形状是 [DesktopHealthWire]）。旧版桌面不报时为 nil（视为健康）。
public struct DesktopHealth: Equatable, Sendable {
    public var freeBytes: Int64?
    public var libraryWritable: Bool
    public var indexOk: Bool

    public init(freeBytes: Int64?, libraryWritable: Bool = true, indexOk: Bool = true) {
        self.freeBytes = freeBytes
        self.libraryWritable = libraryWritable
        self.indexOk = indexOk
    }

    public init(wire: DesktopHealthWire) {
        self.init(freeBytes: wire.freeBytes, libraryWritable: wire.libraryWritable, indexOk: wire.indexOk)
    }

    public static let lowSpaceBytes: Int64 = 5 * 1024 * 1024 * 1024
    /// 与 daemon 的 `SPACE_RESERVE_BYTES` 保持同值。
    public static let criticallyLowBytes: Int64 = 256 * 1024 * 1024

    public var lowSpace: Bool { freeBytes.map { $0 < Self.lowSpaceBytes } ?? false }
    public var criticallyLow: Bool { freeBytes.map { $0 < Self.criticallyLowBytes } ?? false }
}

/// 对端失败的具体原因：桌面自身的问题，不计入这张照片的失败次数。
public enum PeerFailureKind: String, Sendable {
    case storageFull = "STORAGE_FULL"
    case libraryUnavailable = "LIBRARY_UNAVAILABLE"
    case storageError = "STORAGE_ERROR"
    /// 电脑端内部错误。
    case desktopInternal = "DESKTOP_INTERNAL"
}

public func waitReasonOf(_ kind: PeerFailureKind) -> WaitReason {
    switch kind {
    case .storageFull: return .desktopStorageFull
    case .libraryUnavailable: return .desktopLibraryUnavailable
    case .storageError: return .desktopStorageError
    case .desktopInternal: return .desktopInternal
    }
}

/// 版本不兼容 → 等待原因。
public func waitReasonOf(_ side: OutdatedSide) -> WaitReason {
    switch side {
    case .phone: return .phoneOutdated
    case .desktop: return .desktopOutdated
    }
}

/// 探测带回的桌面健康 → 不健康时的等待原因；nil = 健康（旧桌面不报也算健康）。低空间只是预警，不挡。
public func waitReasonOf(_ health: DesktopHealth?) -> WaitReason? {
    guard let health else { return nil }
    if !health.libraryWritable && health.criticallyLow { return .desktopStorageFull }
    if !health.libraryWritable { return .desktopLibraryUnavailable }
    if !health.indexOk { return .desktopStorageError }
    return nil
}

/// 一次检查所需的全部条件事实。由平台层实时读取，这里只做判断。
public struct Conditions: Equatable, Sendable {
    public var paired: Bool
    public var autoBackupEnabled: Bool
    public var wifiOnly: Bool
    /// iOS：当前路径不是「昂贵」的（NWPath.isExpensive == false，即非蜂窝 / 非个人热点）。
    public var onUnmetered: Bool
    public var batteryLow: Bool

    public init(paired: Bool = true, autoBackupEnabled: Bool = true, wifiOnly: Bool = false, onUnmetered: Bool = true, batteryLow: Bool = false) {
        self.paired = paired
        self.autoBackupEnabled = autoBackupEnabled
        self.wifiOnly = wifiOnly
        self.onUnmetered = onUnmetered
        self.batteryLow = batteryLow
    }
}

/// 入口的条件检查（C-04 的判据本体）。暂停是更早、更硬的一道闸；桌面可达要走网络，不在这里。
public func waitReasonOf(_ c: Conditions, userPresent: Bool) -> WaitReason? {
    if !c.paired { return .notPaired }
    if !userPresent && !c.autoBackupEnabled { return .disabled }
    if c.wifiOnly && !c.onUnmetered { return .wifi }
    if !userPresent && c.batteryLow { return .battery }
    return nil
}

/// 触发原因。触发只叫醒循环（在跑就合并），只有两个维度：人在不在场、这一轮要不要对账。
public enum TriggerReason: String, CaseIterable, Sendable {
    case mediaChange = "MEDIA_CHANGE"
    case processStart = "PROCESS_START"
    case networkChange = "NETWORK_CHANGE"
    case unreachableProbe = "UNREACHABLE_PROBE"
    case constraintsMet = "CONSTRAINTS_MET"
    case periodic = "PERIODIC"
    case appForeground = "APP_FOREGROUND"
    case scopeAdded = "SCOPE_ADDED"
    case pairingRepaired = "PAIRING_REPAIRED"
    case userContinue = "USER_CONTINUE"
    case retryFailed = "RETRY_FAILED"
    case restoreSkipped = "RESTORE_SKIPPED"
    case manual = "MANUAL"
    case retrySingle = "RETRY_SINGLE"
    /// App 在前台时照片库变了：人在场，不查后台开关。
    case foregroundMediaChange = "FOREGROUND_MEDIA_CHANGE"
    /// 等待中（桌面不可达）时前台心跳又连上了桌面。
    case desktopReachable = "DESKTOP_REACHABLE"
    /// 用户通过系统选择器挑中的项：人在场，不对账。
    case pickedAdded = "PICKED_ADDED"

    /// 人在场（打开 App、改范围、点继续、手动）——不查后台开关、不查电量。仅 Wi‑Fi 对所有触发都生效。
    public var userPresent: Bool {
        switch self {
        case .appForeground, .scopeAdded, .pairingRepaired, .userContinue, .retryFailed, .restoreSkipped, .manual, .retrySingle, .foregroundMediaChange, .desktopReachable, .pickedAdded:
            return true
        default:
            return false
        }
    }

    /// 这一轮在「发现」取完之后接着做「对账」：扫 G 以下、兜底重试失败项、问桌面「这些还在吗」。
    public var reconcile: Bool {
        switch self {
        case .periodic, .appForeground, .scopeAdded, .pairingRepaired, .userContinue, .retryFailed, .restoreSkipped:
            return true
        default:
            return false
        }
    }
}

/// 进入「等待中」时登记哪种唤醒。不变式：**有没传完的、当前又没在传 ⇒ 至少登记着一个会触发的唤醒**；例外只有要用户动手的。
public enum WakePlan: Equatable, Sendable {
    case awaitsUser
    case whenConditionsMet(WaitReason)
    /// 退避探测：一条 4 拍的链（10 / 20 / 40 / 80 分钟）；一次故障只排一组（[FlowControl.retryLadderSpent]）。
    case retryProbes
}

/// 等待原因 → 唤醒种类。穷举、没有 default：新增 [WaitReason] 不写映射就编译不过。
public func wakePlanOf(_ reason: WaitReason) -> WakePlan {
    switch reason {
    case .notPaired, .disabled: return .awaitsUser
    case .wifi, .battery: return .whenConditionsMet(reason)
    // 执行租约被收回或拿不到：交给探测梯由 BGTask 尽力重排。
    case .executionBlocked: return .retryProbes
    case .desktopUnreachable, .desktopStorageFull, .desktopLibraryUnavailable, .desktopStorageError, .desktopInternal, .unexpectedError: return .retryProbes
    // 手机太旧需等用户更新 App；电脑太旧则过一阵再探测。
    case .phoneOutdated: return .awaitsUser
    case .desktopOutdated: return .retryProbes
    // iCloud 原图网络拉取失败：网络变化即触发，探测梯兜底。
    case .originalUnavailable: return .retryProbes
    // 本机空间不足：靠探测梯 + 回前台/周期兜底接住。
    case .localStorageFull: return .retryProbes
    // 来源整体不可用（如目录授权失效）：等用户回 App 重新授权，回前台即触发。
    case .sourceUnavailable: return .awaitsUser
    }
}

/// 首次尝试的 lease_token。桌面权威失败后由交付端口换新 token，queue_sequence 不变。
public func leaseTokenFor(_ orderId: Int64) -> String { "lease-\(orderId)" }

/// 桌面给出的完成凭据（已由传输端口对过字段）。
public struct CompletionReceipt: Equatable, Sendable {
    public let queueSequence: Int64
    public let receiptId: String
    public let pairingId: String
    public let contentHash: String?
    public let leaseToken: String

    public init(queueSequence: Int64, receiptId: String, pairingId: String, contentHash: String?, leaseToken: String) {
        self.queueSequence = queueSequence
        self.receiptId = receiptId
        self.pairingId = pairingId
        self.contentHash = contentHash
        self.leaseToken = leaseToken
    }
}

/// 主图落库 `CONFIRMED` 后的只读事实（#2307：供同轮紧跟扩展如 iOS Live Photo 配对 `.MOV` 直传使用）。
public struct ConfirmedPrimaryItem: Equatable, Sendable {
    public let orderId: Int64
    public let mediaId: String
    public let sourceVersion: String
    public let bucketId: String
    public let primaryHash: String
    public let captureAtMs: Int64
    public let pairingId: String
    /// 桌面按哈希去重直接秒回已存在（零字节传输），多为重扫历史已备份照片而非新拍增量。
    public let alreadyOnDesktop: Bool
    /// 当前执行窗口是否允许传输视频（仅短任务窗口时 `photosOnly == true`，该值为 `false`）。
    public let allowsVideo: Bool
    /// 订单确认落库时刻的毫秒时间戳（用于在线热更新索引对齐冷读 `archivedAt`）。
    public let confirmedAtMs: Int64?

    public init(
        orderId: Int64,
        mediaId: String,
        sourceVersion: String = "",
        bucketId: String,
        primaryHash: String,
        captureAtMs: Int64,
        pairingId: String,
        alreadyOnDesktop: Bool = false,
        allowsVideo: Bool = true,
        confirmedAtMs: Int64? = nil
    ) {
        self.orderId = orderId
        self.mediaId = mediaId
        self.sourceVersion = sourceVersion
        self.bucketId = bucketId
        self.primaryHash = primaryHash
        self.captureAtMs = captureAtMs
        self.pairingId = pairingId
        self.alreadyOnDesktop = alreadyOnDesktop
        self.allowsVideo = allowsVideo
        self.confirmedAtMs = confirmedAtMs
    }
}

// MARK: - 媒体源

/// 照片库里的一张（只读元数据）。
public struct MediaSnapshot: Equatable, Sendable {
    public let mediaId: String
    /// 内容版本（[sourceVersionOf]）：只看内容变没变。
    public let sourceVersion: String
    /// 范围键：媒体源定义（iOS 上一张照片可以同时在多个相册里，PPassMedia 用它编码所属相册），由注入的 `inScope` 解释。
    public let bucketId: String
    /// 只在「发现」读出时有：处理完这一张之后 G 应该停在哪。
    public let position: DiscoveryPosition?

    public init(mediaId: String, sourceVersion: String, bucketId: String, position: DiscoveryPosition? = nil) {
        self.mediaId = mediaId
        self.sourceVersion = sourceVersion
        self.bucketId = bucketId
        self.position = position
    }
}

/// 只在 lookup 到打开文件之间传递；不改变持久化版本或线上协议。
public struct FolderFileIdentity: Equatable, Sendable {
    public let device: Int32
    public let inode: UInt64
    public let mtimeSeconds: Int64
    public let mtimeNanoseconds: Int64
    public let size: Int64

    public init(device: Int32, inode: UInt64, mtimeSeconds: Int64, mtimeNanoseconds: Int64, size: Int64) {
        self.device = device
        self.inode = inode
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanoseconds = mtimeNanoseconds
        self.size = size
    }
}

/// 传输一张照片需要的全部事实。
public struct MediaDetails: Equatable, Sendable {
    public let snapshot: MediaSnapshot
    public let fileName: String
    public let mimeType: String
    /// 字节数（iOS 取原图前不可知，lookup 给 0，导入后经 ``withSize(_:)`` 替换为实值）。
    public let sizeBytes: Int64
    /// 拍摄时刻（unix ms；0 = 不知道）。
    public let captureAtMs: Int64

    public let folderIdentity: FolderFileIdentity?

    public init(snapshot: MediaSnapshot, fileName: String, mimeType: String, sizeBytes: Int64, captureAtMs: Int64, folderIdentity: FolderFileIdentity? = nil) {
        self.folderIdentity = folderIdentity
        self.snapshot = snapshot
        self.fileName = fileName
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.captureAtMs = captureAtMs
    }

    /// 同一张照片，字节数换成导入时读到的实际值。
    public func withSize(_ sizeBytes: Int64) -> MediaDetails {
        MediaDetails(snapshot: snapshot, fileName: fileName, mimeType: mimeType, sizeBytes: sizeBytes, captureAtMs: captureAtMs, folderIdentity: folderIdentity)
    }
}

/// 发现游标已失效（如 PHPhotosErrorPersistentChangeTokenExpired）：重置 G、对账扫描置脏。
public struct DiscoveryCursorExpired: Error, Equatable, Sendable {
    public init() {}
}

/// 来源整体不可用（目录授权失效或根不可达）：整条 Flow 等待，不推进 G/S、不写源缺失、不计失败。
/// `reason` 只进日志且不含路径。
public struct SourceUnavailable: Error, Equatable, Sendable {
    public let reason: String
    public init(reason: String) { self.reason = reason }
}

/// 媒体源（只读元数据、不读文件、不联系桌面）。
/// 长查询（几万张的 fetch）应响应 Task 取消：暂停 / 断网要尽快生效。
public protocol MediaSource: Sendable {
    /// 对账扫描 / 精确计数：**范围内**、id 按字节序大于 [after] 的照片，按 id 字节序严格升序，最多 [limit] 张。
    func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot]

    /// 发现：[position] 之后新增 / 变化的**范围内**照片，按媒体源的顺序，最多 [limit] 张。每张带 `position`：
    /// 处理完这一张之后 G 应停的位置；位置沿返回顺序单调，最后一张的位置覆盖之前的全部。下一页从上一页最后一张的位置接着读。
    /// 位置已经失效时抛 [DiscoveryCursorExpired]。
    func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot]

    /// 当前位置（G 缺失 / 失效 / 照片库换了时从这里起步）。
    func currentPosition() async throws -> DiscoveryPosition

    /// 照片库的身份（变了 = 重建 / 换了库）。nil = 说不出来（不触发重置）。
    func libraryIdentity() async throws -> String?

    /// 这张照片现在的样子；照片库里已经没有了返回 nil。
    func lookup(_ mediaId: String) async throws -> MediaDetails?

    /// [mediaIds] 里哪些此刻还在照片库里（**不看范围**）。nil = 读不出来（调用方当「不知道」，不许当「全都没了」）。
    func existingIds(_ mediaIds: [String]) async throws -> Set<String>?

    /// G 是否可信到「G 以下不会漏照片」；PHPersistentChangeToken 无法绑定图库且无可靠图库标识，故为 false，每轮对账扫范围。
    var preciseDiscovery: Bool { get }
}

extension MediaSource {
    /// 默认失败关闭：不确定时按不精确处理以免漏备份。
    public var preciseDiscovery: Bool { false }
}

// MARK: - 导入（准备这一步唯一读文件的地方）

/// #2476：原配对不可变归属令牌，由配对状态与撤配/重配统一排序处签发，在进入 I/O 或导入层前绑定并贯穿全过程。
public struct ImportOwnershipToken: Equatable, Sendable {
    public let pairingId: String
    public let expectedEpoch: UInt64

    public init(pairingId: String, expectedEpoch: UInt64) {
        self.pairingId = pairingId
        self.expectedEpoch = expectedEpoch
    }
}

/// #2476：原生导入精确句柄，按 `(contentHash, importId, revokeEpoch)` 隔离同 hash 多持有者并校验撤配代次。
public struct ImportHandle: Equatable, Hashable, Sendable {
    public let contentHash: String
    public let importId: UInt64
    public let revokeEpoch: UInt64

    public init(contentHash: String, importId: UInt64 = 0, revokeEpoch: UInt64 = 0) {
        self.contentHash = contentHash
        self.importId = importId
        self.revokeEpoch = revokeEpoch
    }
}

public enum ImportResult: Equatable, Sendable {
    /// 流式读一次原图，得到 BLAKE3 与唯一导入句柄。
    case imported(handle: ImportHandle, sizeBytes: Int64)
    /// 照片库还列着、原图读不到（被删）。
    case sourceMissing
    case sourceChanged
    case referenceRejected
    /// iCloud 优化存储下原图不在本机且网络拉取失败（暂态，不计失败预算）；非网络错误应抛错。
    case originalUnavailable(reason: String)
    /// 本机空间不足导致临时文件写不下，不计失败预算、整体等待。
    case localStorageFull(reason: String)
    /// #2476：原配对撤配代次已过期（跨断开或同电脑重配），按取消/配对变化退出，绝不重领代次、绝不计单张失败。
    case revokedEpoch

    /// 便捷构造（兼容仅关心内容哈希与大小的纯核心测试）。
    public static func imported(
        contentHash: String,
        sizeBytes: Int64,
        importId: UInt64 = 0,
        revokeEpoch: UInt64 = 0
    ) -> ImportResult {
        .imported(handle: ImportHandle(contentHash: contentHash, importId: importId, revokeEpoch: revokeEpoch), sizeBytes: sizeBytes)
    }
}

/// 原图 → 手机侧 iroh store。导入与供数分两步：先取 hash 建 order，再凭 lease 供数。
public protocol MediaImporter: Sendable {
    /// 拉取原始字节导入；必须以调用方前置绑定的 [ownership] 校验撤配代次并响应 Task 取消；
    /// 仅明确的网络错误才返回 `.originalUnavailable`；从 iCloud 下载时经 [onFetch] 回报进度。
    func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult

    /// 导入手选图片（system picker itemProvider / PHAsset），仅轮到该项时读取并负责清理临时文件；
    /// 从 iCloud 拉取原图时经 [onFetch] 回报下载进度，供持续后台任务推进 0...300 阶段防 stalled。
    func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult

    /// 导入手选图片（无进度回调兼容重载）。
    func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken) async throws -> ImportResult

    /// 精确释放本次导入句柄（仅摘除自身 `importId`，绝不误清同 hash 其他持有者）。幂等、不许抛。
    func release(_ handle: ImportHandle)
}

public struct PickedImportUnsupported: Error { public init() {} }

extension MediaImporter {
    public func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken) async throws -> ImportResult { throw PickedImportUnsupported() }
    public func importPicked(_ item: PickedItem, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
        try await importPicked(item, ownership: ownership)
    }
}

// MARK: - 传输

/// 传一张的请求。queue_sequence = [orderId]，初始 lease_token = [leaseTokenFor]。
public struct DeliveryRequest: Equatable, Sendable {
    public let orderId: Int64
    public let pairingId: String
    public let importHandle: ImportHandle
    public let details: MediaDetails
    /// `"picked"` = 手选；nil = 自动备份。
    public let source: String?

    public var contentHash: String { importHandle.contentHash }

    public init(orderId: Int64, pairingId: String, importHandle: ImportHandle, details: MediaDetails, source: String? = nil) {
        self.orderId = orderId
        self.pairingId = pairingId
        self.importHandle = importHandle
        self.details = details
        self.source = source
    }

    public init(orderId: Int64, pairingId: String, contentHash: String, details: MediaDetails, source: String? = nil) {
        self.init(orderId: orderId, pairingId: pairingId, importHandle: ImportHandle(contentHash: contentHash), details: details, source: source)
    }

    public var leaseToken: String { leaseTokenFor(orderId) }
}

/// 一次传输的结局。
public enum DeliveryOutcome: Equatable, Sendable {
    case confirmed(CompletionReceipt)
    case sourceUnavailable
    case sourceChanged
    case sourceMissing
    /// 这一张的问题：除桌面明确的永久失败外立即重试 1 次，仍失败记 FAILED、计次数。
    case itemFailure(String, retryable: Bool = true)
    /// 路走不通：order 保持「传输中」可续传，退出循环，不计次数。
    case pathFailure(String)
    /// 桌面自身的问题：退出循环，不计次数，原因带回手机显示。
    case peerFailure(PeerFailureKind, code: String)
    case pairingLost
    /// 协议版本不兼容：退出循环，不计次数，不动配对，提示更新。
    case versionMismatch(OutdatedSide)
}

/// 传输端口；取消时先停原生传输再发 `flow.suspend`（绝不发 `flow.cancel`）后抛 `CancellationError`。
public protocol ItemDelivery: Sendable {
    /// 一轮传输的会话：持有执行租约期间整轮共用一条推送订阅，[body] 返回（或被取消）时关掉。
    func session<T>(_ body: () async throws -> T) async throws -> T

    func deliver(_ request: DeliveryRequest, onProgress: @escaping @Sendable (Int64) -> Void) async throws -> DeliveryOutcome

    /// 通知桌面丢掉这一张已传的部分（`flow.cancel_tuple`）。有界等待，不许抛。
    func discardPartial(orderId: Int64, pairingId: String) async
}

extension ItemDelivery {
    public func session<T>(_ body: () async throws -> T) async throws -> T { try await body() }
}

/// 桌面可达探测（`hello`，有超时）。
public enum ProbeResult: Equatable, Sendable {
    case reachable(advertisedPairingId: String?, health: DesktopHealth?, capabilities: Set<String>)
    case unreachable
    case pairingLost
    /// 握手发现版本不兼容，不申请租约也不发起传输。
    case versionMismatch(OutdatedSide)
}

/// 实现自己带超时；被取消时应尽快返回（引擎在返回后检查取消）。
public protocol DesktopProbe: Sendable {
    func probe() async -> ProbeResult
}

/// 对账：分页问桌面「这些 hash 你还在吗」，返回缺的那些。不可达时抛。
public protocol RemotePresence: Sendable {
    func missing(_ hashes: [String]) async throws -> Set<String>
}

// MARK: - 执行租约与唤醒

/// 执行租约 = 循环的生命周期（前台，或 `beginBackgroundTask` / 后台任务时间）。
/// [acquire] 每轮只调一次；拿不到返回 false，引擎进「等待中」，下一次触发照常再申请。
public protocol ExecutionLease: AnyObject, Sendable {
    func acquire() async -> Bool
    /// 租约仍有效（没被系统收回）。每张开始前检查。
    func isHeld() -> Bool
    /// 此刻有没有执行时间（现在 [acquire] 会不会成功），与这一轮持没持有无关。
    /// iOS 的租约是多个窗口的并集，「某个窗口到期」只说明一个来源关了，信号送达引擎时用它重读。
    var hasExecutionTime: Bool { get }
    /// 有进度就续期。
    func renew()
    func update(_ status: LoopStatus)
    func release()
    /// 当前仅短任务窗口开启时只处理照片、跳过视频（避免 20 秒内读不完被迫重来）。
    var photosOnly: Bool { get }
    /// 是否允许非前台继续传输手选条目（仅前台或持有 iOS 26+ 持续后台任务窗口时为 true；普通 30 秒宽限期与纯后台静默唤醒为 false）。
    var allowsPickedInBackground: Bool { get }
}

extension ExecutionLease {
    public var photosOnly: Bool { false }
    public var allowsPickedInBackground: Bool { false }
}

/// 条件不满足时登记的唤醒，引擎按 [wakePlanOf] 决策。
public protocol WakeScheduler: AnyObject, Sendable {
    /// 探测梯（10 / 20 / 40 / 80 分钟一次性唤醒）。
    func scheduleUnreachableProbes()
    func cancelUnreachableProbes()
    /// 条件不满足：带对应约束（Wi‑Fi / 电量）的一次性唤醒。
    func scheduleWhenConditionsMet(_ reason: WaitReason)
    /// 同步待传积压状态：有积压时挂载夜间插电长任务，清零后取消多余夜间唤醒。
    func setBacklog(_ hasBacklog: Bool)
    /// 当前范围内最近的变化冷却到期时刻；nil 仅撤掉此唤醒。
    func setCooldownWake(_ atMs: Int64?)
}

public extension WakeScheduler {
    func setCooldownWake(_ atMs: Int64?) {}
}

// MARK: - 视图

public struct CurrentItem: Equatable, Sendable {
    public let orderId: Int64
    public let fileName: String
    public var bytesSent: Int64
    public let totalBytes: Int64

    public init(orderId: Int64, fileName: String, bytesSent: Int64, totalBytes: Int64) {
        self.orderId = orderId
        self.fileName = fileName
        self.bytesSent = bytesSent
        self.totalBytes = totalBytes
    }
}

/// 取原图阶段视图项：建 order 之前使用，不触发停滞计时（iCloud 拉取期间无字节外发属正常）。
public struct FetchingItem: Equatable, Sendable {
    public let mediaId: String
    public let fileName: String
    /// 原图不在本机、正从 iCloud 下载（导入端判定后回报）。
    public var fromICloud: Bool
    /// iCloud 下载进度 0...1；还不知道时为 nil。
    public var fraction: Double?
}

/// 导入端回报的取原图进度（iOS：PhotoKit）。
public struct OriginalFetchUpdate: Equatable, Sendable {
    public let fromICloud: Bool
    public let fraction: Double?

    public init(fromICloud: Bool, fraction: Double?) {
        self.fromICloud = fromICloud
        self.fraction = fraction
    }
}

public enum LoopPhase: Sendable { case idle, checking, running }

/// 循环的运行态（内存，不持久化）。
public struct LoopStatus: Equatable, Sendable {
    public var phase: LoopPhase = .idle
    public var current: CurrentItem?
    public var fetching: FetchingItem?
    public var waitReason: WaitReason?
    /// 当前是否正在处理手选队列（用于前台切后台申请持续任务时判断是否处于手选传输中）。
    public var processingPicked: Bool = false

    public init(phase: LoopPhase = .idle, current: CurrentItem? = nil, fetching: FetchingItem? = nil, waitReason: WaitReason? = nil, processingPicked: Bool = false) {
        self.phase = phase
        self.current = current
        self.fetching = fetching
        self.waitReason = waitReason
        self.processingPicked = processingPicked
    }
}

/// UI 与执行租约通知读的唯一视图。[pending] 是现算的待办张数。
public struct EngineView: Equatable, Sendable {
    public var state: GlobalState = .idle
    /// 仅 [GlobalState.waiting] 时非空。
    public var waitReason: WaitReason?
    public var pending: Int = 0
    public var doneThisRound: Int = 0
    public var current: CurrentItem?
    /// 正在取原图的项，与 [current] 互斥。
    public var fetching: FetchingItem?
    public var desktopHealth: DesktopHealth?
    /// 当前是否正在处理手选队列。
    public var processingPicked: Bool = false

    public init(
        state: GlobalState = .idle,
        waitReason: WaitReason? = nil,
        pending: Int = 0,
        doneThisRound: Int = 0,
        current: CurrentItem? = nil,
        fetching: FetchingItem? = nil,
        desktopHealth: DesktopHealth? = nil,
        processingPicked: Bool = false
    ) {
        self.state = state
        self.waitReason = waitReason
        self.pending = pending
        self.doneThisRound = doneThisRound
        self.current = current
        self.fetching = fetching
        self.desktopHealth = desktopHealth
        self.processingPicked = processingPicked
    }
}

/// 「取消剩余 N 张」弹窗那一刻的边界：确认时只把这份边界里的照片写进跳过名单——弹窗之后新拍的不在里面。
public struct RemainingSnapshot: Sendable {
    public let count: Int
    public let takenAtMs: Int64
    let targets: [SkipTarget]
}

/// 长期审计事件种类。
public enum AuditKinds {
    public static let roundFinished = "flow.round.finished"
    public static let roundControlled = "flow.round.controlled"
    public static let itemConfirmed = "flow.item.confirmed"
    public static let itemAttention = "flow.item.attention"
    public static let itemSourceMissing = "flow.item.source_missing"
    public static let reconciliationResolved = "flow.reconciliation.resolved"
}

/// 身份由账本产生，界面只能原样回传，不按文件名匹配。
public struct SyncItem: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable {
        public let orderId: Int64
        public let companionId: Int64?
        let pairingId: String
        let version: String
    }
    public let id: ID
    public let mediaId: String
    public let fileName: String?
    public let sizeBytes: Int64?
    public let failed: Bool
    public let lastError: SyncFailure?
    public var uploadingCompanion = false
    public var sourceUnavailable = false
}
