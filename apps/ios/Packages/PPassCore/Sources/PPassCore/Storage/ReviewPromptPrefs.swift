// 评分提示条终身交互记录持久化（#2246）：遵循 Prefs.swift + JSONFile.lock 风格；
// 文件不存在视为未触达；文件已存在但损坏时按安全默认（已抑制）兜底，避免重复打扰用户。
import Foundation

public final class ReviewPromptPrefs: @unchecked Sendable {
    public static let fileName = "review_prompt_prefs.json"

    private let url: URL
    private let logger: CoreLogger

    public init(directory: URL, logger: CoreLogger = NoopLogger()) {
        url = directory.appendingPathComponent(Self.fileName)
        self.logger = logger
    }

    /// 读取当前状态。
    /// - 文件不存在：返回全 false（未触达）。
    /// - 文件存在但不可解析（损坏）：记日志并回退安全默认（`bannerDismissed = true`，不再重复打扰）。
    public func state() -> ReviewPromptState {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return loadLocked().state
    }

    public func isSuppressed() -> Bool {
        state().isSuppressed
    }

    public func markBannerRated() throws {
        try update { $0.bannerRated = true }
    }

    public func markBannerDismissed() throws {
        try update { $0.bannerDismissed = true }
    }

    public func markMoreEntryTapped() throws {
        try update { $0.moreEntryTapped = true }
    }

    public func markCleanupReviewRequested() throws {
        try update { $0.cleanupReviewRequested = true }
    }

    private func update(_ change: (inout ReviewPromptState) -> Void) throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        let loaded = loadLocked()
        var next = loaded.corrupt ? ReviewPromptState() : loaded.state
        change(&next)
        try JSONFile.write(next, url)
    }

    private func loadLocked() -> (state: ReviewPromptState, corrupt: Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return (ReviewPromptState(), false)
        }
        guard let fields = JSONFile.readObject(url, logger: logger) else {
            // 文件已存在（说明此前已写过交互记录）但损坏：按安全默认抑制首页提示条，避免二次打扰。
            return (ReviewPromptState(bannerDismissed: true), true)
        }
        return (
            ReviewPromptState(
                bannerRated: fields.bool("bannerRated") ?? false,
                bannerDismissed: fields.bool("bannerDismissed") ?? false,
                moreEntryTapped: fields.bool("moreEntryTapped") ?? false,
                cleanupReviewRequested: fields.bool("cleanupReviewRequested") ?? false
            ),
            false
        )
    }
}
