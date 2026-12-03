import Foundation
import PPassCore
import UIKit

// App 与业务之间的端口：界面只认这些 protocol。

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

    init(id: String, takenAt: Date, isVideo: Bool, width: Int?, height: Int?, bytes: Int64?, isMine: Bool?,
         durationMs: Int64? = nil, thumbhash: String? = nil, srcDevice: String? = nil, sourceCount: Int? = nil) {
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
    }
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
    /// 判断指定内容 hash 是否仍在本机备份索引中存在原图（供大图详情三态落脚点展示）。
    func hasLocalOriginal(hash: String) -> Bool
    /// 当前手机设备 NodeId（用于公共相册权限与我的相册归属过滤）。
    func localNodeId() -> String?
}

extension TimelineSource {
    func cachedOfflineItems() -> [TimelineItem] { [] }
    func cachedOfflineAlbums() -> [OfflineAlbumSnapshot] { [] }
    func hasLocalOriginal(hash: String) -> Bool { false }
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
}

/// 手机相册：授权、列表、范围与写回。
protocol MediaLibrary: AnyObject {
    func access() -> MediaAccess
    func requestAccess() async -> MediaAccess
    func albums() async throws -> [AlbumBucket]
    func cover(_ album: AlbumBucket, side: CGFloat) async -> UIImage?
    func savedScope() throws -> Set<String>?
    func savedSince() throws -> BackupSince?
    func knownAlbums() -> Set<String>
    func existingAlbumIds() async -> Set<String>?
    func saveScope(_ selected: Set<String>, known: Set<String>, since: BackupSince) async throws
    func saveToGallery(fileURL: URL, isVideo: Bool, hash: String) async throws -> SaveToGalleryOutcome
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

/// 首页静默评分轻提示条与「更多」页评分入口的终身交互状态端口（#2246）。
protocol ReviewPromptService: AnyObject {
    func state() -> ReviewPromptState
    func recordBannerRated() throws
    func recordBannerDismissed() throws
    func recordMoreEntryTapped() throws
}

final class NoopReviewPromptService: ReviewPromptService {
    func state() -> ReviewPromptState { ReviewPromptState() }
    func recordBannerRated() throws {}
    func recordBannerDismissed() throws {}
    func recordMoreEntryTapped() throws {}
}

extension PairingService {
    func pair(code: String) async -> PairOutcome { await pair(code: code, onCode: { _ in }) }
}

protocol BackupEngine: AnyObject {
    func facts() -> FlowFacts
    func observe(_ onChange: @escaping () -> Void)
    func pauseOrResume() async
    func wake() async
    func autoRule() -> Bool
    func setAutoRule(_ on: Bool) throws
    /// 有限访问下按手选链路传一次允许的照片，返回实际登记张数。
    func sendAllowedPhotos() async -> Int
    func pickedSummary() -> PickedBatchSummary?
    /// 返回实际登记张数（0 表示未登记，决定页据此判断决定是否完成）。
    @discardableResult
    func addPicked(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) async -> Int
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
}

enum PairCode {
    static let prefix = "ppf://pair"

    static func normalized(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.hasPrefix(prefix) ? s : nil
    }
}
