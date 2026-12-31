import AVFoundation
import Foundation
import PPassCore
import SwiftUI
import UIKit

// App 与业务之间的端口：界面只认这些 protocol。

/// #2264 / #2265: 动态照片/实况照片的伴随视频片段引用（对齐 Rust `AssetMeta.motion_clip`）。
struct LivePhotoMotionClipRef: Equatable, Hashable, Codable, Sendable {
    let blobHash: String
    let offset: Int64
    let length: Int64
    let kind: String

    init?(blobHash: String, offset: Int64, length: Int64, kind: String) {
        let trimmedHash = blobHash.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKind = kind.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHash.isEmpty, !trimmedKind.isEmpty, offset >= 0, length > 0 else {
            return nil
        }
        self.blobHash = trimmedHash
        self.offset = offset
        self.length = length
        self.kind = trimmedKind
    }
}

/// 时间线里的一项。
struct TimelineItem: Identifiable, Equatable, Hashable {
    let id: String          // 内容哈希
    let takenAt: Date
    let isVideo: Bool
    let width: Int?
    let height: Int?
    let bytes: Int64?
    /// 是不是这台手机拍的；nil 表示未知，只在「全部」里出现。
    let isMine: Bool?
    /// 视频时长（毫秒），照片或未知时为 nil。
    let durationMs: Int64?
    /// Base64 编码的 ThumbHash 模糊占位。
    let thumbhash: String?
    /// 来源设备 NodeId（可选）。
    let srcDevice: String?
    /// 备份来源设备数量（含重复合并后的来源计数，nil 表示未知/按 1 处理）。
    let sourceCount: Int?
    /// 实况/动态照片关联视频片段（非视频且有效时显示 LIVE 徽标与实况播放）。
    let motionClip: LivePhotoMotionClipRef?
    /// 服务端下发的媒体类型或 MIME（如 `"photo"` / `"video"` / `"image/heic"`）。
    let mediaType: String?

    var isLivePhoto: Bool { !isVideo && motionClip != nil }

    init(id: String, takenAt: Date, isVideo: Bool, width: Int?, height: Int?, bytes: Int64?, isMine: Bool?,
         durationMs: Int64? = nil, thumbhash: String? = nil, srcDevice: String? = nil, sourceCount: Int? = nil,
         motionClip: LivePhotoMotionClipRef? = nil, mediaType: String? = nil) {
        self.id = id
        self.takenAt = takenAt
        self.isVideo = isVideo
        self.width = width
        self.height = height
        self.bytes = bytes
        self.isMine = isMine
        self.durationMs = durationMs
        self.thumbhash = thumbhash
        self.srcDevice = srcDevice
        self.sourceCount = sourceCount
        self.motionClip = isVideo ? nil : motionClip
        self.mediaType = mediaType
    }
}

/// `#2424` 本机存储位置分类（与「能否从手机相册安全清理」彻底解耦）。
enum LocalAssetStorageKind: Equatable, Sendable {
    /// 位于手机系统相册（ backedUp 系统图库或已存回系统相册 ）。
    case systemGallery
    /// 位于本机已授权文件夹（存在有效本机副本，但不经系统相册安全清理移除）。
    case authorizedFolder
    /// 仅存电脑端（无本机永久源副本，可能有临时原图缓存）。
    case computerOnly
}

/// `#2424` 从本机索引提取的非隐私展示元数据（文件名、容器格式、本机入库/归档时间与存储位置）。
struct LocalAssetMetadata: Equatable, Sendable {
    let storageKind: LocalAssetStorageKind
    let fileName: String?
    let formatLabel: String?
    let archivedAt: Date?

    static let none = LocalAssetMetadata(
        storageKind: .computerOnly,
        fileName: nil,
        formatLabel: nil,
        archivedAt: nil
    )
}

struct TimelinePage: Equatable {
    let items: [TimelineItem]
    let nextCursor: String?
}

enum TimelinePageReason: String {
    case open, pull, retry, more, signal, fallback, e2e
}

protocol TimelineSource: AnyObject {
    func page(cursor: String?, reason: TimelinePageReason) async throws -> TimelinePage
    func cachedOfflineItems() -> [TimelineItem]
    func cachedOfflineAlbums() -> [OfflineAlbumSnapshot]
    func thumbnail(_ item: TimelineItem, large: Bool) async throws -> UIImage
    /// 命中本地视频缓存（已校字节数）返回 URL，否则 nil；照片不缓存。
    func cachedOriginal(_ item: TimelineItem) -> URL?
    func original(_ item: TimelineItem, progress: @escaping (Double) -> Void) async throws -> URL
    /// 提取实况/动态照片的伴随视频临时文件（用完由调用方清理）。
    func motionClipFile(_ item: TimelineItem) async throws -> URL?
    /// 判断指定内容 hash 是否仍在本机备份索引中存在原图（供大图详情三态落脚点展示）。
    func hasLocalOriginal(hash: String) -> Bool
    /// O(1) 读取本机备份索引的存储位置分类（系统相册 / 手机文件夹 / 仅电脑端）。
    func localStorageKind(hash: String) -> LocalAssetStorageKind
    /// 读取本机原图展示元数据（真实文件名、格式、入库时间与存储位置，仅查本地索引不产生网络请求）。
    func localAssetMetadata(hash: String) -> LocalAssetMetadata
    /// 当前手机设备 NodeId（用于公共相册权限与我的相册归属过滤）。
    func localNodeId() -> String?
}

extension TimelineSource {
    func cachedOfflineItems() -> [TimelineItem] { [] }
    func cachedOfflineAlbums() -> [OfflineAlbumSnapshot] { [] }
    func motionClipFile(_ item: TimelineItem) async throws -> URL? { nil }
    func hasLocalOriginal(hash: String) -> Bool { false }
    func localStorageKind(hash: String) -> LocalAssetStorageKind {
        hasLocalOriginal(hash: hash) ? .systemGallery : .computerOnly
    }
    func localAssetMetadata(hash: String) -> LocalAssetMetadata {
        LocalAssetMetadata(
            storageKind: localStorageKind(hash: hash),
            fileName: nil,
            formatLabel: nil,
            archivedAt: nil
        )
    }
    func localNodeId() -> String? { nil }
}

/// 虚拟相册条目（附带 `addedBy` / `addedAt`，用于公共相册成员移出鉴权）。
struct AlbumEntry: Identifiable, Equatable {
    let item: TimelineItem
    let addedBy: String?
    let addedAt: Int64
    var id: String { item.id }
}

struct AlbumItemsPage: Equatable {
    let albumId: String
    let albumsRev: Int64
    let entries: [AlbumEntry]
    let nextCursor: String?
}

/// 虚拟相册操作端口（`album.*` RPC + 离线快照读 + 本地已选备份范围镜像）。
protocol AlbumService: AnyObject {
    func cachedAlbums() -> [AlbumSummaryV2]
    func listAlbums() async throws -> [AlbumSummaryV2]
    func localScopeMirrors() async -> [LocalScopeAlbumMirror]
    func localMirrorItems(sourceId: String) async -> [AlbumEntry]
    func items(albumId: String, cursor: String?) async throws -> AlbumItemsPage
    func createSharedAlbum(name: String) async throws -> AlbumSummaryV2
    func renameSharedAlbum(albumId: String, name: String) async throws -> AlbumSummaryV2
    func deleteSharedAlbum(albumId: String) async throws
    func addItems(albumId: String, hashes: [String]) async throws -> Int
    func removeItems(albumId: String, hashes: [String]) async throws -> Int
}

extension AlbumService {
    func localScopeMirrors() async -> [LocalScopeAlbumMirror] { [] }
    func localMirrorItems(sourceId: String) async -> [AlbumEntry] { [] }
}

final class NoopAlbumService: AlbumService {
    func cachedAlbums() -> [AlbumSummaryV2] { [] }
    func listAlbums() async throws -> [AlbumSummaryV2] { [] }
    func items(albumId: String, cursor: String?) async throws -> AlbumItemsPage {
        AlbumItemsPage(albumId: albumId, albumsRev: 0, entries: [], nextCursor: nil)
    }
    func createSharedAlbum(name: String) async throws -> AlbumSummaryV2 {
        AlbumSummaryV2(albumId: UUID().uuidString, kind: AlbumKind.shared, name: name)
    }
    func renameSharedAlbum(albumId: String, name: String) async throws -> AlbumSummaryV2 {
        AlbumSummaryV2(albumId: albumId, kind: AlbumKind.shared, name: name)
    }
    func deleteSharedAlbum(albumId: String) async throws {}
    func addItems(albumId: String, hashes: [String]) async throws -> Int { hashes.count }
    func removeItems(albumId: String, hashes: [String]) async throws -> Int { hashes.count }
}

/// 三桶磁盘缓存管理端口（设置页只读占用与清理缓存，绝不动离线索引与备份账本）。
protocol CacheStorageService: AnyObject {
    func totalCacheBytes() -> Int64
    func clearCache()
}

final class NoopCacheStorage: CacheStorageService {
    func totalCacheBytes() -> Int64 { 0 }
    func clearCache() {}
}

/// 照片页的实时更新通道：订阅属于 App 前台，页面仅观察不管理连接。
enum TimelineLiveEvent: Equatable {
    case invalidated
    case albumsChanged
    case fallbackTick
    case state(TimelineLiveState)
}

protocol TimelineLiveFeed: AnyObject {
    @MainActor func observe(_ handler: @escaping @MainActor (TimelineLiveEvent) -> Void) -> UUID
    @MainActor func remove(_ token: UUID)
    @MainActor func retry()
}

struct AlbumBucket: Identifiable, Equatable, Sendable {
    let id: String
    /// nil 时界面显示未命名占位。
    let name: String?
    let count: Int
    /// 「最近项目」（整个图库）：iOS 相机照片只在这里，首次选范围默认勾选。
    var isCameraAlbum = false
    /// 相册内最新一项 `PHAsset.localIdentifier`，枚举时一次性携带以避免重复扫描。
    var coverAssetId: String? = nil
}

enum SaveToGalleryOutcome: Equatable, Sendable {
    case saved
    case alreadyExists
    /// 相册资源已创建且保留了 `PHAsset.localIdentifier`，但本地索引写盘失败，等待无感补写索引（绝不再建重复相册资源）。
    case savedPendingIndex(localIdentifier: String)
}

/// 时间线取回的视频原件句柄：区分需由协调器用后即删的临时导出与持久复用的视频缓存。
struct FetchedVideoFile: Equatable, Sendable {
    let url: URL
    let isTemporary: Bool
}

/// 手机相册：授权、列表、范围与写回。
protocol MediaLibrary: AnyObject {
    func access() -> MediaAccess
    func requestAccess() async -> MediaAccess
    func albums() async throws -> [AlbumBucket]
    func albumNames() async -> [String: String]
    func cover(_ album: AlbumBucket, side: CGFloat) async -> UIImage?
    func savedScope() throws -> Set<String>?
    func savedSince() throws -> BackupSince?
    func knownAlbums() -> Set<String>
    func existingAlbumIds() async -> Set<String>?
    func saveScope(_ selected: Set<String>, known: Set<String>, since: BackupSince) async throws
    func saveToGallery(fileURL: URL, isVideo: Bool, hash: String) async throws -> SaveToGalleryOutcome
    func saveLivePhotoToGallery(stillImageURL: URL, pairedVideoURL: URL, hash: String) async throws -> SaveToGalleryOutcome
    func retryPendingSavedIndex(hash: String) -> SaveToGalleryOutcome?
    func clearPendingSavedIndices()
}

extension MediaLibrary {
    func albumNames() async -> [String: String] {
        guard let list = try? await albums() else { return [:] }
        var map: [String: String] = [:]
        for album in list {
            if let name = album.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                map[album.id] = name
            }
        }
        return map
    }

    func saveLivePhotoToGallery(stillImageURL: URL, pairedVideoURL: URL, hash: String) async throws -> SaveToGalleryOutcome {
        try await saveToGallery(fileURL: stillImageURL, isVideo: false, hash: hash)
    }

    func retryPendingSavedIndex(hash: String) -> SaveToGalleryOutcome? { nil }
    func clearPendingSavedIndices() {}
}

/// #847: 视频 / 动图片段回环流式播放目标。
enum VideoRangeStreamTarget: Equatable, Sendable {
    case video(hash: String, totalBytes: Int64)
    case motionClip(hash: String, offset: Int64, length: Int64, totalBytes: Int64, kind: String)
}

/// #847: 一次回环流式读取会话。
protocol VideoRangeStreamSession: AnyObject, Sendable {
    var playbackURL: URL { get }
    /// 若走 Rust HTTP 回环地址（`http://127.0.0.1:...`）则为 nil；纯 Swift 分片流桥接时提供 delegate。
    var resourceLoaderDelegate: (any AVAssetResourceLoaderDelegate)? { get }
    /// 立即取消在飞的范围读取请求（seek / 切图 / 关闭时调用）。
    func cancelInFlight()
    /// 关闭流式会话并释放资源。
    func close()
}

/// #847: 视频 Range 回环流式播放端口（待 Rust `LoopbackRangeServer` FFI 合入后一行接线）。
protocol VideoRangeLoopbackProviding: AnyObject, Sendable {
    func openSession(target: VideoRangeStreamTarget) async throws -> (any VideoRangeStreamSession)?
}

final class NoopVideoRangeLoopbackProvider: VideoRangeLoopbackProviding, @unchecked Sendable {
    func openSession(target: VideoRangeStreamTarget) async throws -> (any VideoRangeStreamSession)? { nil }
}

/// #2265: 将 `PHLivePhoto` / `PHLivePhotoView` 隔离在 `Live/` 层，UI 目录绝不直接 `import Photos`（M.1）。
protocol LivePhotoViewing: AnyObject, Sendable {
    @MainActor func synthesizeLivePhoto(stillImageURL: URL, pairedVideoURL: URL, placeholderImage: UIImage?) async -> AnyObject?
    @MainActor func makeLivePhotoView(livePhoto: AnyObject, muted: Bool, onEnded: @escaping () -> Void) -> AnyView
}

final class NoopLivePhotoViewing: LivePhotoViewing, @unchecked Sendable {
    @MainActor func synthesizeLivePhoto(stillImageURL: URL, pairedVideoURL: URL, placeholderImage: UIImage?) async -> AnyObject? { nil }
    @MainActor func makeLivePhotoView(livePhoto: AnyObject, muted: Bool, onEnded: @escaping () -> Void) -> AnyView {
        AnyView(Color.clear)
    }
}

enum PairingStatus: Equatable {
    case notPaired
    case paired(desktopName: String)
    case lost(desktopName: String)
}

enum PairOutcome: Equatable {
    /// settingSaveFailed：换新电脑时清旧后台备份意图写盘失败，不拦配对，仅提示用户。
    case joined(firstTime: Bool, settingSaveFailed: Bool = false)
    case refused(note: PairNote?, ownerSaidNo: Bool)
    case needsUpdate(OutdatedSide)
    /// diagnostic 仅写日志不上屏，kind 决定失败页。
    case failed(diagnostic: String, kind: PairFailure = .unreachable)
}

enum PairFailure: Equatable {
    case unreachable
    case notACode
    case saveFailed
}

enum PairNote: Equatable, CaseIterable {
    case tokenInvalid, denied, expired, desktopRestarted, generic
    case qrExpired
    case codeWrong
    case desktopProofFailed

    var key: String? {
        switch self {
        case .tokenInvalid: return "pair_refused_detail_token_invalid"
        case .denied: return nil
        case .expired: return "pair_refused_detail_expired"
        case .desktopRestarted: return "pair_refused_detail_restarted"
        case .generic: return "error_generic"
        case .codeWrong: return "pair_refused_detail_code_wrong"
        case .desktopProofFailed: return "pair_desktop_proof_failed"
        case .qrExpired: return "pair_qr_expired_body"
        }
    }

    var text: String? { key.map { L.s($0) } }

    static func titleKey(_ note: PairNote?, ownerSaidNo: Bool) -> String {
        if ownerSaidNo { return "pair_refused_title" }
        return note == .qrExpired ? "pair_qr_expired_title" : "pair_lapsed_title"
    }

    var errorCode: String? { self == .generic ? "generic" : nil }

    init(rejection reason: DesktopReason) {
        self = reason == .registered(.pairTokenInvalid) ? .tokenInvalid : .generic
    }
}

struct PairDesktopInfo: Equatable, Sendable {
    let name: String
    let fingerprint: String
}

/// 提交成功后才生成的验证码信息（扫码后直接进入等待确认）。
struct PairCodeShown: Equatable, Sendable {
    let code: String
    let desktop: PairDesktopInfo
    let phoneNode: String
}

typealias PairCodeSink = @Sendable (PairCodeShown) async -> Void

protocol PairingService: AnyObject {
    func status() -> PairingStatus
    func pairedAtMs() -> Int64?
    func pair(code: String, onCode: @escaping PairCodeSink) async -> PairOutcome
    func cancel() async
    /// 主动断开：先尽力通知电脑撤销本机，再按断开清单清本地。
    func disconnect() async
    /// 仅清本地不通知电脑（配对失效重连时使用）。
    func clearLocal() async
}

/// 电脑端移除配对并本地清理后的一次性提示（独立端口以避开核心路径 LivePairing）。
protocol PairingRemovedNoticeService {
    func pending() -> Bool
    func dismiss()
}

struct NoPairingRemovedNotice: PairingRemovedNoticeService {
    func pending() -> Bool { false }
    func dismiss() {}
}

/// 首页静默评分轻提示条、「更多」页评分入口与安全释放首次好评状态的终身交互状态端口（#2246、#2355）。
protocol ReviewPromptService: AnyObject {
    func state() -> ReviewPromptState
    func recordBannerRated() throws
    func recordBannerDismissed() throws
    func recordMoreEntryTapped() throws
    func recordCleanupReviewRequested() throws
}

final class NoopReviewPromptService: ReviewPromptService {
    func state() -> ReviewPromptState { ReviewPromptState() }
    func recordBannerRated() throws {}
    func recordBannerDismissed() throws {}
    func recordMoreEntryTapped() throws {}
    func recordCleanupReviewRequested() throws {}
}

/// 安全释放空间本地扫描快照（用于入口估算体积与预览页面展示）。
struct SafeCleanupScanSnapshot: Equatable, Sendable {
    let filterResult: SafeCleanupFilterResult
    let photoAccessDenied: Bool
    let folderSummary: FolderCleanupSummary?

    static let empty = SafeCleanupScanSnapshot(
        filterResult: SafeCleanupFilterResult(
            eligible: [],
            totalEstimatedBytes: 0,
            cloudOptimizedCount: 0,
            favoriteIncludedCount: 0,
            excludedByTimeWindowCount: 0,
            excludedByFavoriteCount: 0,
            excludedByCannotDeleteCount: 0,
            excludedByIncompleteLivePhotoCount: 0,
            excludedByUnconfirmedOrMissingCount: 0,
            excludedByFolderSourceCount: 0
        ),
        photoAccessDenied: false,
        folderSummary: nil
    )

    static func project(
        from projection: SafeCleanupProjection,
        scope: SafeCleanupScope,
        options: CleanupFilterOptions,
        nowMs: Int64? = nil
    ) -> SafeCleanupScanSnapshot {
        SafeCleanupScanSnapshot(
            filterResult: projection.projectBatch(scope: scope, options: options, nowMs: nowMs),
            photoAccessDenied: projection.photoAccessDenied,
            folderSummary: projection.folderSummary
        )
    }

    var eligibleCount: Int { filterResult.eligible.count }
    var estimatedBytes: Int64 { filterResult.totalEstimatedBytes }
    var hasCloudOptimizedItems: Bool { filterResult.hasCloudOptimizedItems }
}

/// 手机端安全释放空间服务端口（#2355 / #2367 L0-L3 分层，供 #2367 与 #2370 共用）。
protocol SafeCleanupService: AnyObject {
    var peerRole: CleanupPeerRole { get }
    var desktopCapability: CleanupDesktopCapability { get }
    func refreshDesktopCapability() async
    /// L0+L1 一次批读全量本地快照（严禁发 `hello` 网络握手或串行 `requestData` 读流）。
    func loadPool() async -> SafeCleanupSnapshotPool
    /// 通知缓存快照失效（系统图库变更或删除落账后调用）。
    func invalidatePool()
    /// 最终提交前对已选子集做有界、可取消的 iCloud 优化存储检测（仅当 > 0 时触发提交前确认提醒）。
    func detectCloudOptimizedCount(for candidates: [SafeCleanupCandidate]) async -> Int
    func scan(scope: SafeCleanupScope, options: CleanupFilterOptions) async -> SafeCleanupScanSnapshot
    func thumbnail(for candidate: SafeCleanupCandidate, targetPx: Int) async -> UIImage?
    func verify(candidates: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome
    func executeDeletion(
        plan: SafeCleanupVerifiedPlan,
        onProgress: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
    ) async throws -> SafeCleanupExecutionResult
    /// L3 统一提交入口（供 `#2367` 与 `#2370` 共同复用）。
    func submit(
        candidates: [SafeCleanupCandidate],
        onProgress: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
    ) async throws -> SafeCleanupSubmissionOutcome
}

extension SafeCleanupService {
    func loadPool() async -> SafeCleanupSnapshotPool { .empty }
    func invalidatePool() {}

    func detectCloudOptimizedCount(for candidates: [SafeCleanupCandidate]) async -> Int {
        candidates.filter { !$0.locallyAvailable }.count
    }

    func submit(
        candidates: [SafeCleanupCandidate],
        onProgress: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
    ) async throws -> SafeCleanupSubmissionOutcome {
        let outcome = try await verify(candidates: candidates)
        switch outcome {
        case .nothingToDelete(let skipped):
            return .nothingToDelete(skippedMissingCount: skipped)
        case .needsPartialConfirmation(let plan):
            return .needsPartialConfirmation(plan)
        case .readyToDelete(let plan):
            let result = try await executeDeletion(plan: plan, onProgress: onProgress)
            return .completed(result)
        }
    }
}

final class NoopSafeCleanupService: SafeCleanupService {
    var peerRole: CleanupPeerRole { .unknown }
    var desktopCapability: CleanupDesktopCapability { .unknown }

    func refreshDesktopCapability() async {}

    func loadPool() async -> SafeCleanupSnapshotPool { .empty }

    func scan(scope _: SafeCleanupScope, options _: CleanupFilterOptions) async -> SafeCleanupScanSnapshot {
        .empty
    }

    func thumbnail(for _: SafeCleanupCandidate, targetPx _: Int) async -> UIImage? {
        nil
    }

    func verify(candidates _: [SafeCleanupCandidate]) async throws -> SafeCleanupVerificationOutcome {
        .nothingToDelete(skippedMissingCount: 0)
    }

    func executeDeletion(
        plan _: SafeCleanupVerifiedPlan,
        onProgress _: @escaping @Sendable (SafeCleanupBatchProgress) -> Void
    ) async throws -> SafeCleanupExecutionResult {
        SafeCleanupExecutionResult(
            deletedCount: 0,
            freedBytes: 0,
            committedBatches: 0,
            totalBatches: 0,
            skippedMissingCount: 0,
            skippedCannotDeleteCount: 0,
            cancelledMidWay: false,
            includesCloudOptimizedItems: false
        )
    }
}

extension PairingService {
    func pair(code: String) async -> PairOutcome { await pair(code: code, onCode: { _ in }) }
}

protocol BackupEngine: AnyObject {
    func facts() -> FlowFacts
    func observe(_ onChange: @escaping () -> Void)
    func pauseOrResume() async
    func wake() async
    func wakeForUserAction() async
    func continuedBackupBanner() -> ContinuedBackupBannerState
    @discardableResult
    func requestContinuedBackupForCurrentRound() async -> Bool
    func autoRule() -> Bool
    func setAutoRule(_ on: Bool) throws
    /// 有限访问下按手选链路传一次允许的照片，返回实际登记张数。
    func sendAllowedPhotos() async -> Int
    func pickedSummary() -> PickedBatchSummary?
    /// 永久关闭当前手选批次未完成/失败提示并清除对应系统通知。
    func dismissPickedNotice()
    /// 返回实际登记张数（0 表示未登记，决定页据此判断决定是否完成）。
    @discardableResult
    func addPicked(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) async -> Int
    var syncPairingId: String? { get }
    func syncItems() async throws -> [SyncItem]
    func retrySyncItem(_ id: SyncItem.ID) async throws -> Bool
    func retryFailed() async throws
    func remainingSnapshot() async throws -> RemainingSnapshot
    /// nil = 当前状态不允许取消；抛出 = 执行出错。
    func cancelRemaining(_ snapshot: RemainingSnapshot) async throws -> Int?
    func restoreSkipped() async throws
    func acknowledgeMissingSource()
    func notifyOnFailure() -> Bool
    func setNotifyOnFailure(_ on: Bool) throws
    func notificationAuthorization() async -> NotificationAuthorization
    func requestNotificationAuthorization() async -> NotificationAuthorization
    @MainActor func openNotificationSettings()
    /// 决定页选择完成后才落盘「已连过这台电脑」（避免配对成功即被杀导致跳过决定页）。
    func finishOnboarding() throws
    /// 冷启动只看记录不看范围，避免单张备份用户每次打开被拦进决定页。
    func onboardedCurrent() -> Bool
    func wifiOnly() -> Bool
    func setWifiOnly(_ on: Bool) throws
    func autoBackup() -> Bool
    func setAutoBackup(_ on: Bool) throws
    func backgroundCardDismissed() -> Bool
    func dismissBackgroundCard() throws
    /// 记录从部分权限去系统设置改权限的未完流程（iOS 改权限会结束进程）。
    func pendingFullPhotoAccess() -> Bool
    func setPendingFullPhotoAccess(_ pending: Bool) throws
    func backgroundRefresh() -> BackgroundRefreshAvailability

    // MARK: 素材文件夹

    /// 同步返回已登记目录数（不探测可达性）。
    func folderSourceCount() -> Int
    /// 注册表记录 + 此刻可达性（探测失败一律按不可用显示）。
    func folderSources() async -> [FolderSourceInfo]
    func addFolderSource(at url: URL, displayName: String) async throws
    func reauthorizeFolderSource(id: String, at url: URL) async throws
    func removeFolderSource(id: String) throws
}

extension BackupEngine {
    var syncPairingId: String? { nil }
    func syncItems() async throws -> [SyncItem] { throw CocoaError(.featureUnsupported) }
    func retrySyncItem(_ id: SyncItem.ID) async throws -> Bool { throw CocoaError(.featureUnsupported) }
    func wakeForUserAction() async { await wake() }
    func continuedBackupBanner() -> ContinuedBackupBannerState { .hidden }
    @discardableResult
    func requestContinuedBackupForCurrentRound() async -> Bool { false }
    func dismissPickedNotice() {}
}

/// 素材文件夹投影：不携带安全作用域书签数据。
struct FolderSourceInfo: Equatable, Identifiable {
    let id: String
    let displayName: String
    let available: Bool
    let count: Int

    init(id: String, displayName: String, available: Bool, count: Int = 0) {
        self.id = id
        self.displayName = displayName
        self.available = available
        self.count = count
    }
}

/// 原图本地文件的物理来源。
enum OriginalFileOrigin: Equatable, Sendable {
    case localLibrary
    case localFolder
    case cacheBucket4
    case sessionBypass
}

/// 详情页当前展示的静态数据源（§2.1 `inSystemGallery × displaySource` 第二正交轴）。
enum OriginalDisplaySource: Equatable, Sendable {
    case preview1440
    case original(OriginalFileOrigin)
}

/// 原图查看 / 保存 / 分享统一错误分类（保留 1440 预览底图，不误清缓存）。
enum OriginalAssetFailure: Error, Equatable, Sendable {
    case computerOffline
    case originalUnavailable
    case storageLowForView
    case storageLowForSave
    case invalidContent
    case networkFailed(String)

    func userMessage(forSave: Bool) -> String {
        switch self {
        case .computerOffline:
            return L.s("viewer_original_computer_offline")
        case .originalUnavailable:
            return L.s("viewer_original_unavailable")
        case .storageLowForView:
            return L.s(forSave ? "save_storage_low" : "viewer_original_storage_low")
        case .storageLowForSave:
            return L.s("save_storage_low")
        case .invalidContent:
            return L.s("viewer_original_unavailable")
        case .networkFailed:
            return L.s(forSave ? "share_download_failed" : "viewer_original_unavailable")
        }
    }
}

/// 单张原图加载阶段（§3.1 单行道状态机）。
enum OriginalLoadPhase: Equatable, Sendable {
    case idle
    case loading(progress: Double)
    case ready(OriginalFileOrigin)
    case failed(OriginalAssetFailure)
}

/// UI 纯状态投影条目（第 2 层交付给第 3 层 `MediaViewer` 唯一事实源）。
struct PageAssetState: Equatable, Sendable {
    let hash: String
    let inSystemGallery: Bool
    let displaySource: OriginalDisplaySource
    let loadPhase: OriginalLoadPhase
    let localFileURL: URL?
    let declaredBytes: Int64?
    let isVideo: Bool

    var isShowingOriginal: Bool {
        if case .original = displaySource { return true }
        return false
    }

    var showsViewOriginalButton: Bool {
        !isVideo && !inSystemGallery && displaySource == .preview1440
    }

    var isLoadingOriginal: Bool {
        if case .loading = loadPhase { return true }
        return false
    }

    var viewOriginalButtonLabel: String {
        if isLoadingOriginal {
            return L.s("viewer_loading_original")
        }
        if let bytes = declaredBytes, bytes > 0 {
            let sizeText = L.byteCount(bytes)
            return L.f("viewer_view_original", sizeText)
        }
        return L.s("viewer_view_original_plain")
    }
}

/// 原图缓存租约绑定的精准物理标识（用于解码失败时仅作废自身那一代磁盘文件或会话槽，绝不误伤后续安装的新好副本）。
enum OriginalCacheToken: Equatable, Sendable {
    case bucket4(key: String, generation: UInt64)
    case sessionBypass(slotId: UUID)
}

/// 原图句柄租约：持有期间保护桶 4（`protect`）或超桶会话临时槽，退出页面/关闭分享即一次性释放。
final class OriginalAssetLease: @unchecked Sendable {
    let hash: String
    let fileURL: URL
    let origin: OriginalFileOrigin
    let cacheToken: OriginalCacheToken?
    private let lock = NSLock()
    private var released = false
    private var onRelease: (@Sendable () -> Void)?

    init(
        hash: String,
        fileURL: URL,
        origin: OriginalFileOrigin,
        cacheToken: OriginalCacheToken? = nil,
        onRelease: (@Sendable () -> Void)? = nil
    ) {
        self.hash = hash
        self.fileURL = fileURL
        self.origin = origin
        self.cacheToken = cacheToken
        self.onRelease = onRelease
    }

    func release() {
        let cleanup: (@Sendable () -> Void)? = lock.withLock {
            guard !released else { return nil }
            released = true
            let action = onRelease
            onRelease = nil
            return action
        }
        cleanup?()
    }

    deinit {
        release()
    }
}

/// 批量分享会话产物（独立会话临时目录 + 受保护租约）。
struct BatchSharePreparedPayload: @unchecked Sendable {
    let urls: [URL]
    let leases: [OriginalAssetLease]
    let sessionDirectory: URL?

    func cleanup() {
        for lease in leases {
            lease.release()
        }
        if let sessionDirectory {
            try? FileManager.default.removeItem(at: sessionDirectory)
        }
    }
}

struct CoordinatorBatchSaveResult: Equatable, Sendable {
    var saved: Int = 0
    var alreadyExisted: Int = 0
    var failed: Int = 0
    var firstFailure: OriginalAssetFailure?
}

/// 第 2 层 · 统一原图协调器端口（唯一编排 L1 本机图库 → L2 桶 4 磁盘缓存 → L3 远端传输）。
protocol OriginalAssetCoordinating: AnyObject, Sendable {
    func initialState(for item: TimelineItem) -> PageAssetState
    func preparePage(for item: TimelineItem) async -> (PageAssetState, OriginalAssetLease?)
    func existingLocalOriginal(for item: TimelineItem) async -> OriginalAssetLease?
    func viewOriginal(
        for item: TimelineItem,
        isOnline: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease
    func saveToGallery(
        item: TimelineItem,
        isOnline: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> SaveToGalleryOutcome
    func prepareSingleShare(
        item: TimelineItem,
        isOnline: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> OriginalAssetLease
    func saveBatch(
        items: [TimelineItem],
        isOnline: Bool,
        maxConcurrency: Int,
        onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) -> Void
    ) async -> CoordinatorBatchSaveResult
    func prepareBatchShare(
        items: [TimelineItem],
        isOnline: Bool,
        maxConcurrency: Int,
        onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) -> Void
    ) async throws -> BatchSharePreparedPayload
    @discardableResult
    func observeStateChanges(_ handler: @escaping @Sendable (Set<String>) -> Void) -> UUID
    func removeStateObserver(_ token: UUID)
    func discardCachedOriginal(for lease: OriginalAssetLease)
    func cancelAllForDisconnect()
    func shutdownAndDrainForDisconnect(cleanup: @escaping @Sendable () async -> Void) async
}

extension OriginalAssetCoordinating {
    func discardCachedOriginal(for _: OriginalAssetLease) {}

    func shutdownAndDrainForDisconnect(cleanup: @escaping @Sendable () async -> Void) async {
        cancelAllForDisconnect()
        await cleanup()
    }
}

@MainActor
protocol EntitlementService: AnyObject {
    var state: EntitlementState { get }
    var products: [BuyoutProduct] { get }
    var ledgerSnapshot: TrialLedgerRecord { get }
    var verifiedTransactionIds: Set<UInt64> { get }
    var fallbackBackupStats: BuyoutLocalBackupStats { get }
    var lastError: String? { get }
    var hasCompletedStoreKitCheck: Bool { get }
    func observe(_ onChange: @escaping @MainActor () -> Void)
    func start() async
    func refresh() async
    func refreshFallbackBackupStats() async
    func reloadProducts() async throws -> [BuyoutProduct]
    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome
    func restorePurchases() async throws
    func activateOneTimeGrace() throws
}

@MainActor
final class NoopEntitlementService: EntitlementService {
    var state: EntitlementState = .notStarted
    var products: [BuyoutProduct] = []
    var ledgerSnapshot = TrialLedgerRecord()
    var verifiedTransactionIds: Set<UInt64> = []
    var fallbackBackupStats: BuyoutLocalBackupStats = .zero
    var lastError: String? = nil
    var hasCompletedStoreKitCheck = false

    nonisolated init() {}

    func observe(_ onChange: @escaping @MainActor () -> Void) {}
    func start() async {}
    func refresh() async {}
    func refreshFallbackBackupStats() async {}
    func reloadProducts() async throws -> [BuyoutProduct] { [] }
    func purchase(productId: String) async throws -> BuyoutPurchaseOutcome { .userCancelled }
    func restorePurchases() async throws {}
    func activateOneTimeGrace() throws { throw TrialLedgerError.graceNotEligible }
}

struct Backend {
    let isDemo: Bool
    let timeline: TimelineSource
    let live: TimelineLiveFeed
    let media: MediaLibrary
    let pairing: PairingService
    let engine: BackupEngine
    var pairingRemovedNotice: PairingRemovedNoticeService = NoPairingRemovedNotice()
    var cacheStorage: CacheStorageService = NoopCacheStorage()
    var albums: AlbumService = NoopAlbumService()
    var reviewPrompt: ReviewPromptService = NoopReviewPromptService()
    var safeCleanup: SafeCleanupService = NoopSafeCleanupService()
    var rangeLoopback: any VideoRangeLoopbackProviding = NoopVideoRangeLoopbackProvider()
    var livePhotoViewing: any LivePhotoViewing = NoopLivePhotoViewing()
    var originals: (any OriginalAssetCoordinating)? = nil
    var entitlement: (any EntitlementService)? = nil
}

enum PairCode {
    static let prefix = "ppf://pair"

    static func normalized(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.hasPrefix(prefix) ? s : nil
    }
}
