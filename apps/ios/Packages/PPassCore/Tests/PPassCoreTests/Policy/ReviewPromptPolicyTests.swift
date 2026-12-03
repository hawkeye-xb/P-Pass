// 首页静默评分轻提示条纯判定策略、写评 URL 构造、落盘读写与断开保留测试（#2246）。
import Foundation
import XCTest
@testable import PPassCore

final class ReviewPromptPolicyTests: XCTestCase {
    private let dayMs: Int64 = 86_400_000
    private let baseNowMs: Int64 = 1_800_000_000_000

    private func eligibleInput(
        isDemo: Bool = false,
        pairedAtMs: Int64? = nil,
        needsRepair: Bool = false,
        nowMs: Int64? = nil,
        confirmed: Int64 = 100,
        lastSuccessAt: Int64? = nil,
        countsReadable: Bool = true,
        failed: Int64 = 0,
        unfinished: Int64 = 0,
        isRunning: Bool = false,
        isPaused: Bool = false,
        isTrouble: Bool = false,
        state: ReviewPromptState = ReviewPromptState()
    ) -> ReviewPromptPolicy.Input {
        let now = nowMs ?? baseNowMs
        return ReviewPromptPolicy.Input(
            isDemo: isDemo,
            pairedAtMs: pairedAtMs ?? (now - 14 * dayMs),
            needsRepair: needsRepair,
            nowMs: now,
            confirmed: confirmed,
            lastSuccessAt: lastSuccessAt ?? (now - 60_000),
            countsReadable: countsReadable,
            failed: failed,
            unfinished: unfinished,
            isRunning: isRunning,
            isPaused: isPaused,
            isTrouble: isTrouble,
            state: state
        )
    }

    // MARK: - App Store Write Review URL

    /// 反证：写评链接误改 App ID 或漏掉 `action=write-review` 查询参数，本条红。
    func testWriteReviewURLUsesOfficialAppIDAndWriteReviewAction() {
        XCTAssertEqual(ReviewPromptPolicy.appStoreID, "6822143047")
        XCTAssertEqual(
            ReviewPromptPolicy.writeReviewURL.absoluteString,
            "https://apps.apple.com/app/id6822143047?action=write-review"
        )
        XCTAssertEqual(
            ReviewPromptPolicy.makeWriteReviewURL(appID: "1234567890").absoluteString,
            "https://apps.apple.com/app/id1234567890?action=write-review"
        )
    }

    // MARK: - Policy Boundary Matrix

    /// 全部条件恰好压线满足（14 天整 + 100 张整）时展示首页轻提示条。
    func testExactThresholdsAllowBanner() {
        XCTAssertTrue(ReviewPromptPolicy.shouldShowBanner(eligibleInput()))
    }

    /// 反证：配对时长门槛改松（如改为 > 13 天或忽略毫秒差），14 天差 1ms 会误显示导致本条红。
    func testPairedDurationBoundary13DaysVs14Days() {
        let thirteenDays = eligibleInput(pairedAtMs: baseNowMs - 13 * dayMs)
        let almostFourteenDays = eligibleInput(pairedAtMs: baseNowMs - (14 * dayMs - 1))
        let exactFourteenDays = eligibleInput(pairedAtMs: baseNowMs - 14 * dayMs)
        let futureClockSkew = eligibleInput(pairedAtMs: baseNowMs + dayMs)

        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(thirteenDays), "配对 13 天不显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(almostFourteenDays), "差 1ms 到 14 天不显示")
        XCTAssertTrue(ReviewPromptPolicy.shouldShowBanner(exactFourteenDays), "满 14 天整显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(futureClockSkew), "系统时钟倒拨不显示")
    }

    /// 反证：张数门槛改松（如改为 >= 50 或 > 0），99 张会误显示导致本条红。
    func testConfirmedCountBoundary99Vs100() {
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(confirmed: 0)))
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(confirmed: 99)), "99 张不显示")
        XCTAssertTrue(ReviewPromptPolicy.shouldShowBanner(eligibleInput(confirmed: 100)), "满 100 张显示")
        XCTAssertTrue(ReviewPromptPolicy.shouldShowBanner(eligibleInput(confirmed: 5_000)))
    }

    /// 反证：漏掉任一健康度或配对守卫，对应分支会误返回 true 导致本条红。
    func testUnhealthyOrUnpairedOrDemoConditionsSuppressBanner() {
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(isDemo: true)), "Demo 模式永不显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(needsRepair: true)), "配对失效（pairingLost）不显示")

        var missingPairedAt = eligibleInput()
        missingPairedAt.pairedAtMs = nil
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(missingPairedAt), "未配对不显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(pairedAtMs: 0)), "配对时间 0 视为无效")

        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(lastSuccessAt: 0)), "无最近成功记录不显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(countsReadable: false)), "账本不可读不显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(failed: 1)), "有失败任务不显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(unfinished: 1)), "有未完成任务不显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(isRunning: true)), "备份运行中不显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(isPaused: true)), "备份暂停中不显示")
        XCTAssertFalse(ReviewPromptPolicy.shouldShowBanner(eligibleInput(isTrouble: true)), "trouble 状态不显示")
    }

    /// 反证：去掉任一交互标记的抑制判断，对应动作后横幅会复现导致本条红。
    func testAnyLifetimeInteractionPermanentlySuppressesBanner() {
        XCTAssertFalse(
            ReviewPromptPolicy.shouldShowBanner(eligibleInput(state: ReviewPromptState(bannerRated: true))),
            "点过首页去评分后永久隐藏"
        )
        XCTAssertFalse(
            ReviewPromptPolicy.shouldShowBanner(eligibleInput(state: ReviewPromptState(bannerDismissed: true))),
            "点过首页关闭后永久隐藏"
        )
        XCTAssertFalse(
            ReviewPromptPolicy.shouldShowBanner(eligibleInput(state: ReviewPromptState(moreEntryTapped: true))),
            "点过更多页评分入口后永久隐藏"
        )
    }

    // MARK: - ReviewPromptPrefs Persistence & Corrupt Fallback

    /// 三个动作各自落盘且重启后仍保持抑制；二次交互保留先前字段。
    func testPrefsRoundTripsAllThreeActionsAndPreservesPriorFlags() throws {
        let tmp = TempDir()
        let fresh = ReviewPromptPrefs(directory: tmp.url)
        XCTAssertEqual(fresh.state(), ReviewPromptState())
        XCTAssertFalse(fresh.isSuppressed())

        try fresh.markBannerDismissed()
        let afterDismiss = ReviewPromptPrefs(directory: tmp.url).state()
        XCTAssertEqual(afterDismiss, ReviewPromptState(bannerDismissed: true))
        XCTAssertTrue(afterDismiss.isSuppressed)

        try ReviewPromptPrefs(directory: tmp.url).markMoreEntryTapped()
        let afterMore = ReviewPromptPrefs(directory: tmp.url).state()
        XCTAssertEqual(afterMore, ReviewPromptState(bannerDismissed: true, moreEntryTapped: true))

        let tmp2 = TempDir()
        try ReviewPromptPrefs(directory: tmp2.url).markBannerRated()
        XCTAssertEqual(ReviewPromptPrefs(directory: tmp2.url).state(), ReviewPromptState(bannerRated: true))
        XCTAssertTrue(ReviewPromptPrefs(directory: tmp2.url).isSuppressed())
    }

    /// 反证：若损坏文件回退为 `isSuppressed == false`，已交互过的用户在文件损坏后会被再次打扰，本条红。
    func testPrefsCorruptFileFallsBackToSafeSuppressedDefaultAndLogs() throws {
        let tmp = TempDir()
        tmp.write(ReviewPromptPrefs.fileName, "{corrupt json")
        let logger = RecordingLogger()
        let prefs = ReviewPromptPrefs(directory: tmp.url, logger: logger)

        XCTAssertTrue(prefs.isSuppressed(), "已存在但损坏的文件按安全默认抑制，绝不二次打扰")
        XCTAssertTrue(logger.contains("review_prompt_prefs.json unreadable"), "\(logger.lines)")

        // 非对象 JSON（如数组）同样按损坏安全兜底。
        tmp.write(ReviewPromptPrefs.fileName, "[]")
        XCTAssertTrue(prefs.isSuppressed())

        // 后续合法写入能自愈覆盖损坏文件。
        try prefs.markMoreEntryTapped()
        let healed = ReviewPromptPrefs(directory: tmp.url).state()
        XCTAssertEqual(healed, ReviewPromptState(moreEntryTapped: true))
    }

    func testPrefsWriteFailureThrows() throws {
        let tmp = TempDir()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: tmp.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.url.path) }
        XCTAssertThrowsError(try ReviewPromptPrefs(directory: tmp.url).markBannerDismissed())
    }

    // MARK: - DisconnectManifest Registration

    /// 反证：若 `DisconnectState.reviewPrompt` 误设为 `.clear` 或未登记，本条红。
    func testDisconnectManifestKeepsReviewPromptPrefs() throws {
        XCTAssertEqual(DisconnectState.reviewPrompt.disposition, .keep)
        XCTAssertEqual(DisconnectState.reviewPrompt.path, ReviewPromptPrefs.fileName)
        XCTAssertTrue(DisconnectState.reviewPrompt.matches(ReviewPromptPrefs.fileName))

        let tmp = TempDir()
        try ReviewPromptPrefs(directory: tmp.url).markBannerRated()
        XCTAssertEqual(unregisteredStatePaths(root: tmp.url), [])

        struct NoopRuntime: DisconnectRuntime {
            func stopFlowRuntime() {}
            func cancelScheduledWakes() {}
            func stopMediaChangeObserver() {}
            func clearThumbnailMemoryCache() {}
        }
        try applyDisconnectManifest(root: tmp.url, runtime: NoopRuntime())
        XCTAssertTrue(ReviewPromptPrefs(directory: tmp.url).state().bannerRated, "断开后终身仅一次记录必须保留")
    }
}
