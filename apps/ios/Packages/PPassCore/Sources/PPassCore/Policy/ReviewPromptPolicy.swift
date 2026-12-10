// iOS 静默评分轻提示条纯判定策略与官方写评链接（#2246）：零主动弹窗，同一用户终身最多轻触 1 次。
import Foundation

/// 评分提示条终身交互状态（任一动作发生即永久隐藏首页提示条）。
public struct ReviewPromptState: Codable, Equatable, Sendable {
    public var bannerRated: Bool
    public var bannerDismissed: Bool
    public var moreEntryTapped: Bool
    public var cleanupReviewRequested: Bool

    enum CodingKeys: String, CodingKey {
        case bannerRated
        case bannerDismissed
        case moreEntryTapped
        case cleanupReviewRequested
    }

    public init(
        bannerRated: Bool = false,
        bannerDismissed: Bool = false,
        moreEntryTapped: Bool = false,
        cleanupReviewRequested: Bool = false
    ) {
        self.bannerRated = bannerRated
        self.bannerDismissed = bannerDismissed
        self.moreEntryTapped = moreEntryTapped
        self.cleanupReviewRequested = cleanupReviewRequested
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.bannerRated = try c.decodeIfPresent(Bool.self, forKey: .bannerRated) ?? false
        self.bannerDismissed = try c.decodeIfPresent(Bool.self, forKey: .bannerDismissed) ?? false
        self.moreEntryTapped = try c.decodeIfPresent(Bool.self, forKey: .moreEntryTapped) ?? false
        self.cleanupReviewRequested = try c.decodeIfPresent(Bool.self, forKey: .cleanupReviewRequested) ?? false
    }

    /// 任一交互（首页点去评分、首页点关闭、更多页点评分、首次安全释放后好评请求）发生过，即终身共享抑制。
    public var isSuppressed: Bool {
        bannerRated || bannerDismissed || moreEntryTapped || cleanupReviewRequested
    }
}

/// 首页静默评分轻提示条的纯函数判定与 App Store 写评链接构造器。
public enum ReviewPromptPolicy {
    /// 官方正式 App Store ID（与 `site/src/consts.ts` 的 `APP_STORE_URL` 一致）。
    public static let appStoreID = "6822143047"

    /// 最短稳定配对时长：14 天（毫秒）。
    public static let minPairedDurationMs: Int64 = 14 * 86_400_000

    /// 最低成功备份总数：100 张。
    public static let minConfirmedCount: Int64 = 100

    /// 默认官方 App Store 写评页链接。
    public static let writeReviewURL: URL = makeWriteReviewURL(appID: appStoreID)

    /// 按 App Store 数字 ID 构造写评链接（可单测）。
    public static func makeWriteReviewURL(appID: String = appStoreID) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "apps.apple.com"
        components.path = "/app/id\(appID)"
        components.queryItems = [URLQueryItem(name: "action", value: "write-review")]
        return components.url!
    }

    /// 首页轻提示条展示判定所需的全部只读输入快照。
    public struct Input: Equatable, Sendable {
        public var isDemo: Bool
        public var pairedAtMs: Int64?
        public var needsRepair: Bool
        public var nowMs: Int64
        public var confirmed: Int64
        public var lastSuccessAt: Int64
        public var countsReadable: Bool
        public var failed: Int64
        public var unfinished: Int64
        public var isRunning: Bool
        public var isPaused: Bool
        public var isTrouble: Bool
        public var state: ReviewPromptState

        public init(
            isDemo: Bool,
            pairedAtMs: Int64?,
            needsRepair: Bool,
            nowMs: Int64,
            confirmed: Int64,
            lastSuccessAt: Int64,
            countsReadable: Bool,
            failed: Int64,
            unfinished: Int64,
            isRunning: Bool,
            isPaused: Bool,
            isTrouble: Bool,
            state: ReviewPromptState
        ) {
            self.isDemo = isDemo
            self.pairedAtMs = pairedAtMs
            self.needsRepair = needsRepair
            self.nowMs = nowMs
            self.confirmed = confirmed
            self.lastSuccessAt = lastSuccessAt
            self.countsReadable = countsReadable
            self.failed = failed
            self.unfinished = unfinished
            self.isRunning = isRunning
            self.isPaused = isPaused
            self.isTrouble = isTrouble
            self.state = state
        }
    }

    /// 全部条件同时满足时才在首页静默展示轻提示条；任一条件不满足一律隐藏。
    public static func shouldShowBanner(_ input: Input) -> Bool {
        guard !input.isDemo else { return false }
        guard !input.needsRepair, let pairedAtMs = input.pairedAtMs, pairedAtMs > 0 else { return false }
        guard input.nowMs >= pairedAtMs, input.nowMs - pairedAtMs >= minPairedDurationMs else { return false }
        guard input.confirmed >= minConfirmedCount else { return false }
        guard input.lastSuccessAt > 0 else { return false }
        guard input.countsReadable else { return false }
        guard input.failed == 0, input.unfinished == 0 else { return false }
        guard !input.isRunning, !input.isPaused, !input.isTrouble else { return false }
        guard !input.state.isSuppressed else { return false }
        return true
    }

    /// 首次安全释放空间完成后的原生好评延时（1.5–2.0s 窗口内，取 1.8s）。
    public static let cleanupReviewDelayMs: Int64 = 1_800

    /// 首次安全释放后触发系统原生 `AppStore.requestReview` 的门禁输入（`INV-8`）。
    public struct CleanupReviewInput: Equatable, Sendable {
        public let isDemo: Bool
        public let deletedCount: Int
        public let hadError: Bool
        public let cancelled: Bool
        public let state: ReviewPromptState

        public init(
            isDemo: Bool,
            deletedCount: Int,
            hadError: Bool,
            cancelled: Bool,
            state: ReviewPromptState
        ) {
            self.isDemo = isDemo
            self.deletedCount = deletedCount
            self.hadError = hadError
            self.cancelled = cancelled
            self.state = state
        }
    }

    /// 仅首次非 Demo 真实完成安全释放（已删 >= 1 项、无错、未中途取消，且未与既有好评终身抑制冲突）时返回 true。
    public static func shouldRequestCleanupReview(_ input: CleanupReviewInput) -> Bool {
        guard !input.isDemo else { return false }
        guard !input.hadError, !input.cancelled else { return false }
        guard input.deletedCount >= 1 else { return false }
        guard !input.state.cleanupReviewRequested, !input.state.isSuppressed else { return false }
        return true
    }
}
