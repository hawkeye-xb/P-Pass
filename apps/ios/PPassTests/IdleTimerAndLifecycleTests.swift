@testable import PPass
import PPassCore
import SwiftUI
import UIKit
import XCTest

/// #2477 确定性行为与反证单测：
/// - TC-CORE-018：IdleTimerCoordinator 冷启动初值、活跃常亮、全退出边即时归还与低电量优先级；
/// - TC-CORE-019：多 Scene 交错、`.inactive -> .active` 弹框恢复（不受 `inForeground` 盲区阻塞）与迟到旧视图回调防覆盖；
/// - TC-CORE-020：显式用户动作（保存范围/目录、重授权、开自动备份唯一入口、解除 Wi-Fi 等待）与 `AppModel` 单路径防重复提单；
/// - TC-CORE-021：`isSystemForegroundActive` 空 `sceneStates` 反证与主线程提交边界零越权提单；
/// - TC-CORE-025：`FinishingTaskCoordinator` `.invalid` 保护与 `expiry` / `onWindowOpened` 代次隔离；
/// - 方案 1 首页 `HeroCard` 轻条渲染（真文本断言 + 按钮接线）与 `en`/`zh-Hans`/`de`/`ja` 四语完整无泄漏断言。
@MainActor
final class IdleTimerAndLifecycleTests: XCTestCase {
    private final class SpyIdleTimerPort: IdleTimerControlling {
        private(set) var history: [Bool] = []
        var current: Bool { history.last ?? false }
        func setIdleTimerDisabled(_ disabled: Bool) {
            history.append(disabled)
        }
    }

    private final class SpyLogger: CoreLogger, @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func log(_ message: String) {
            lock.lock()
            lines.append(message)
            lock.unlock()
        }
        func snapshot() -> [String] {
            lock.lock(); defer { lock.unlock() }
            return lines
        }
    }

    private final class StubBannerEngine: BackupEngine {
        var stubFacts: FlowFacts
        var bannerState: ContinuedBackupBannerState
        var wakeCalls = 0
        var wakeForUserActionCalls = 0
        var setAutoRuleCalls: [Bool] = []
        var heroRequestCalls = 0
        var heroRequestResult = true

        init(facts: FlowFacts, bannerState: ContinuedBackupBannerState = .hidden) {
            self.stubFacts = facts
            self.bannerState = bannerState
        }

        func facts() -> FlowFacts { stubFacts }
        func observe(_ onChange: @escaping () -> Void) {}
        func pauseOrResume() async {}
        func wake() async { wakeCalls += 1 }
        func wakeForUserAction() async { wakeForUserActionCalls += 1 }
        func continuedBackupBanner() -> ContinuedBackupBannerState { bannerState }
        func requestContinuedBackupForCurrentRound() async -> Bool {
            heroRequestCalls += 1
            if heroRequestResult {
                bannerState = .granted
            } else {
                bannerState = .refused
            }
            return heroRequestResult
        }
        func autoRule() -> Bool { true }
        func setAutoRule(_ on: Bool) throws { setAutoRuleCalls.append(on) }
        func sendAllowedPhotos() async -> Int { 0 }
        func pickedSummary() -> PickedBatchSummary? { nil }
        func addPicked(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) async -> Int { items.count }
        func retryFailed() async throws {}
        func remainingSnapshot() async throws -> RemainingSnapshot { throw FakeBackendError.demoHasNoLedger }
        func cancelRemaining(_ snapshot: RemainingSnapshot) async throws -> Int? { nil }
        func restoreSkipped() async throws {}
        func acknowledgeMissingSource() {}
        func notifyOnFailure() -> Bool { true }
        func setNotifyOnFailure(_ on: Bool) throws {}
        func notificationAuthorization() async -> NotificationAuthorization { .authorized }
        func requestNotificationAuthorization() async -> NotificationAuthorization { .authorized }
        @MainActor func openNotificationSettings() {}
        func onboardedCurrent() -> Bool { true }
        func finishOnboarding() throws {}
        func wifiOnly() -> Bool { true }
        func setWifiOnly(_ on: Bool) throws {}
        func autoBackup() -> Bool { true }
        func setAutoBackup(_ on: Bool) throws {}
        func backgroundCardDismissed() -> Bool { false }
        func dismissBackgroundCard() throws {}
        func pendingFullPhotoAccess() -> Bool { false }
        func setPendingFullPhotoAccess(_ pending: Bool) throws {}
        func backgroundRefresh() -> BackgroundRefreshAvailability { .available }
        func folderSourceCount() -> Int { 0 }
        func folderSources() async -> [FolderSourceInfo] { [] }
        func addFolderSource(at url: URL, displayName: String) async throws {}
        func reauthorizeFolderSource(id: String, at url: URL) async throws {}
        func removeFolderSource(id: String) throws {}
    }

    override func tearDown() {
        L.reset()
        super.tearDown()
    }

    // MARK: - TC-CORE-018

    func testIdleTimerCoordinatorColdStartExitEdgesLowPowerAndRecovery() {
        let port = SpyIdleTimerPort()
        let logger = SpyLogger()
        let nc = NotificationCenter()
        var foregroundActive = true
        var lowPower = false
        var pluggedIn = false

        let coordinator = IdleTimerCoordinator(
            port: port,
            policy: .activeTransferExceptLowPower,
            isForegroundActiveProvider: { foregroundActive },
            isLowPowerModeProvider: { lowPower },
            isPluggedInProvider: { pluggedIn },
            notificationCenter: nc,
            subscribeSystemNotifications: false,
            logger: logger
        )

        // 冷启动初值必为 false
        XCTAssertEqual(port.history, [false])
        XCTAssertFalse(coordinator.isIdleTimerDisabled)

        // 活跃前台 + 空队列扫库：不禁用锁屏
        coordinator.handleScenePhase(.active)
        coordinator.updateEngine(view: EngineView(state: .running, pending: 0), hasOpenPicked: false, sequence: 1)
        XCTAssertFalse(coordinator.isIdleTimerDisabled)

        // 进入活跃传输：立即置 true
        let runningView = EngineView(
            state: .running,
            pending: 2,
            doneThisRound: 0,
            current: CurrentItem(orderId: 1, fileName: "clip.mov", bytesSent: 100, totalBytes: 1_000)
        )
        coordinator.updateEngine(view: runningView, hasOpenPicked: false, sequence: 2)
        XCTAssertTrue(coordinator.isIdleTimerDisabled)
        XCTAssertEqual(port.history, [false, true])

        // 低电量模式开启：立即归还 false
        lowPower = true
        coordinator.refreshPowerAndBatteryState()
        XCTAssertFalse(coordinator.isIdleTimerDisabled)

        // 关闭低电量模式：立即恢复 true
        lowPower = false
        coordinator.refreshPowerAndBatteryState()
        XCTAssertTrue(coordinator.isIdleTimerDisabled)

        // 引擎进入 .paused / .waiting / .idle 任一退出边：同次归约立即 false
        coordinator.updateEngine(view: EngineView(state: .paused, pending: 2), hasOpenPicked: false, sequence: 3)
        XCTAssertFalse(coordinator.isIdleTimerDisabled)

        coordinator.updateEngine(view: runningView, hasOpenPicked: false, sequence: 4)
        XCTAssertTrue(coordinator.isIdleTimerDisabled)

        coordinator.updateEngine(view: EngineView(state: .waiting, waitReason: .desktopUnreachable, pending: 2), hasOpenPicked: false, sequence: 5)
        XCTAssertFalse(coordinator.isIdleTimerDisabled)

        coordinator.updateEngine(view: runningView, hasOpenPicked: false, sequence: 6)
        XCTAssertTrue(coordinator.isIdleTimerDisabled)

        coordinator.updateEngine(view: EngineView(state: .idle, pending: 0), hasOpenPicked: false, sequence: 7)
        XCTAssertFalse(coordinator.isIdleTimerDisabled)

        // 退后台立即 false
        coordinator.updateEngine(view: runningView, hasOpenPicked: false, sequence: 8)
        XCTAssertTrue(coordinator.isIdleTimerDisabled)
        foregroundActive = false
        coordinator.handleScenePhase(.background)
        XCTAssertFalse(coordinator.isIdleTimerDisabled)

        // 方案 B：插电 + 显式动作下低电量同样优先退出
        foregroundActive = true
        pluggedIn = true
        coordinator.setPolicy(.pluggedInOrExplicitUserTransferOnly)
        coordinator.handleScenePhase(.active)
        coordinator.updateEngine(view: runningView, hasOpenPicked: false, initiatedByExplicitUserAction: true, sequence: 9)
        XCTAssertTrue(coordinator.isIdleTimerDisabled)
        lowPower = true
        coordinator.refreshPowerAndBatteryState()
        XCTAssertFalse(coordinator.isIdleTimerDisabled, "方案 B 低电量模式同样优先恢复锁屏")

        XCTAssertTrue(logger.snapshot().contains { $0.contains("idle-timer: disabled=true") })
        XCTAssertTrue(logger.snapshot().contains { $0.contains("idle-timer: disabled=false reason=low_power_mode") })
    }

    // MARK: - TC-CORE-019

    func testIdleTimerCoordinatorMultiSceneInactiveDialogRecoveryAndStaleSequenceGuard() {
        let port = SpyIdleTimerPort()
        var sceneStates: [UIScene.ActivationState] = [.foregroundActive]
        let appState: UIApplication.State = .active

        let coordinator = IdleTimerCoordinator(
            port: port,
            policy: .activeTransferExceptLowPower,
            isForegroundActiveProvider: {
                LiveBackend.isSystemForegroundActive(applicationState: appState, sceneStates: sceneStates)
            },
            isLowPowerModeProvider: { false },
            isPluggedInProvider: { false },
            subscribeSystemNotifications: false
        )

        let activeTransfer = EngineView(
            state: .running,
            pending: 5,
            current: CurrentItem(orderId: 9, fileName: "video.mov", bytesSent: 10, totalBytes: 100)
        )
        coordinator.handleScenePhase(.active)
        coordinator.updateEngine(view: activeTransfer, hasOpenPicked: false, sequence: 10)
        XCTAssertTrue(coordinator.isIdleTimerDisabled)

        // 弹系统权限框：.active -> .inactive 立即释放，再 .inactive -> .active 必须恢复 true（不受 inForeground 盲区阻塞）
        sceneStates = [.foregroundInactive]
        coordinator.handleScenePhase(.inactive)
        XCTAssertFalse(coordinator.isIdleTimerDisabled)

        sceneStates = [.foregroundActive]
        coordinator.handleScenePhase(.active)
        XCTAssertTrue(coordinator.isIdleTimerDisabled, ".inactive -> .active 恢复前台后必须立刻恢复防熄屏")

        // 多 Scene 交错：Scene A 弹框 .foregroundInactive + Scene B .background -> false
        coordinator.updateSceneStates(applicationState: .active, sceneStates: [.foregroundInactive, .background])
        XCTAssertFalse(coordinator.isIdleTimerDisabled)

        // Scene A .foregroundInactive + Scene B .foregroundActive -> 仍有活跃前台 Scene，保持 true
        coordinator.updateSceneStates(applicationState: .active, sceneStates: [.foregroundInactive, .foregroundActive])
        XCTAssertTrue(coordinator.isIdleTimerDisabled)

        // 引擎已落入 .idle（sequence = 20），迟到的旧 sequence = 15 (.running) 回调不得覆写恢复常亮
        coordinator.updateEngine(view: EngineView(state: .idle, pending: 0), hasOpenPicked: false, sequence: 20)
        XCTAssertFalse(coordinator.isIdleTimerDisabled)
        coordinator.updateEngine(view: activeTransfer, hasOpenPicked: false, sequence: 15)
        XCTAssertFalse(coordinator.isIdleTimerDisabled, "迟到的旧序号 running 视图不得覆盖最新 idle 态")
    }

    // MARK: - TC-CORE-020

    func testExplicitUserActionFlowGatesAndAppModelSingleSubmissionPath() async {
        // 1. triggerExplicitUserBackupFlow：有可运行路径时恰好捕获轮次、标显式并提单 1 次
        var marked: [UInt64] = []
        var submitted: [UInt64] = []
        var fallbacks = 0
        let ok = await LiveBackend.triggerExplicitUserBackupFlow(
            canWrite: true,
            hasRunnableWorkPath: true,
            triggerFallbackWithoutSubmit: { fallbacks += 1 },
            triggerCapturingCycle: { 7 },
            markExplicitCycle: { marked.append($0) },
            requestContinued: { gen in submitted.append(gen); return true }
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(marked, [7])
        XCTAssertEqual(submitted, [7])
        XCTAssertEqual(fallbacks, 0)

        // 2. 只读受限或无可运行工作路径（如自动备份关闭且无手选）或引擎未起轮次（暂停中）→ 0 提单
        let readOnly = await LiveBackend.triggerExplicitUserBackupFlow(
            canWrite: false,
            hasRunnableWorkPath: true,
            triggerFallbackWithoutSubmit: { fallbacks += 1 },
            triggerCapturingCycle: { 8 },
            markExplicitCycle: { marked.append($0) },
            requestContinued: { gen in submitted.append(gen); return true }
        )
        XCTAssertFalse(readOnly)
        XCTAssertEqual(submitted, [7])

        let noWorkPath = await LiveBackend.triggerExplicitUserBackupFlow(
            canWrite: true,
            hasRunnableWorkPath: false,
            triggerFallbackWithoutSubmit: { fallbacks += 1 },
            triggerCapturingCycle: { 9 },
            markExplicitCycle: { marked.append($0) },
            requestContinued: { gen in submitted.append(gen); return true }
        )
        XCTAssertFalse(noWorkPath)
        XCTAssertEqual(fallbacks, 1)
        XCTAssertEqual(submitted, [7])

        let pausedEngine = await LiveBackend.triggerExplicitUserBackupFlow(
            canWrite: true,
            hasRunnableWorkPath: true,
            triggerFallbackWithoutSubmit: { fallbacks += 1 },
            triggerCapturingCycle: { nil },
            markExplicitCycle: { marked.append($0) },
            requestContinued: { gen in submitted.append(gen); return true }
        )
        XCTAssertFalse(pausedEngine)
        XCTAssertEqual(submitted, [7])

        // 3. AppModel 开启自动备份（已有范围）：setAutoRule(true) 自身不提单，仅通过 wakeForUserAction 走唯一一条提单路径
        let fake = FakeBackend.make(.normal)
        let engine = StubBannerEngine(facts: FlowFacts(view: EngineSnapshot(state: .idle)))
        let backend = Backend(isDemo: true, timeline: fake.timeline, live: fake.live, media: fake.media, pairing: fake.pairing, engine: engine)
        let app = AppModel(backend: backend)
        app.setAutoRule(true)
        await app.waitForPendingCommands()
        XCTAssertEqual(engine.setAutoRuleCalls, [true])
        XCTAssertEqual(engine.wakeForUserActionCalls, 1, "开启自动备份应仅经 wakeForUserAction 触发一次显式提单")
        XCTAssertEqual(engine.wakeCalls, 0)
    }

    /// #2554：回前台自动续领接缝单测——绝不在普通冷启动/日常回前台偷领配额；
    /// 仅当上一轮已授权任务因到期或断网置起 `needsReacquire`、回前台活跃且引擎处于未暂停活跃轮次时才消费一次并续领。
    func testForegroundAutoReacquireFlowOnlyReacquiresAfterAuthorizedInterrupt() async {
        let activeSnap = FlowEngine.CycleSnapshot(generation: 11, settledGeneration: 10, isActive: true, activeCycleGeneration: 11)
        let runningView = EngineView(state: .running, pending: 5)

        // 1. 普通冷启动 / 未曾请求过后台任务（needsReacquire == false）：0 提单
        var submits: [UInt64] = []
        var marked: [UInt64] = []
        var clears = 0
        var consumes = 0
        let skippedNormal = await LiveBackend.reacquireContinuedBackupOnForegroundFlow(
            needsReacquire: false,
            canWrite: true,
            isPaired: true,
            isLiveForegroundActive: { true },
            hasRunnableWorkPath: true,
            readView: { runningView },
            hasOpenPicked: false,
            cycleSnapshot: activeSnap,
            hasAcceptedQuota: { _ in false },
            clearReacquire: { clears += 1 },
            consumeReacquire: { consumes += 1; return true },
            markExplicitCycle: { marked.append($0) },
            requestContinued: { gen in submits.append(gen); return true }
        )
        XCTAssertFalse(skippedNormal)
        XCTAssertEqual(submits, [])
        XCTAssertEqual(consumes, 0)

        // 2. 非活跃前台：不提单且保留标记等下次真正回前台
        let notForeground = await LiveBackend.reacquireContinuedBackupOnForegroundFlow(
            needsReacquire: true,
            canWrite: true,
            isPaired: true,
            isLiveForegroundActive: { false },
            hasRunnableWorkPath: true,
            readView: { runningView },
            hasOpenPicked: false,
            cycleSnapshot: activeSnap,
            hasAcceptedQuota: { _ in false },
            clearReacquire: { clears += 1 },
            consumeReacquire: { consumes += 1; return true },
            markExplicitCycle: { marked.append($0) },
            requestContinued: { gen in submits.append(gen); return true }
        )
        XCTAssertFalse(notForeground)
        XCTAssertEqual(clears, 0)
        XCTAssertEqual(submits, [])

        // 3. 用户已暂停或整轮已空闲无待办：清零标记且 0 提单
        let paused = await LiveBackend.reacquireContinuedBackupOnForegroundFlow(
            needsReacquire: true,
            canWrite: true,
            isPaired: true,
            isLiveForegroundActive: { true },
            hasRunnableWorkPath: true,
            readView: { EngineView(state: .paused, pending: 5) },
            hasOpenPicked: false,
            cycleSnapshot: activeSnap,
            hasAcceptedQuota: { _ in false },
            clearReacquire: { clears += 1 },
            consumeReacquire: { consumes += 1; return true },
            markExplicitCycle: { marked.append($0) },
            requestContinued: { gen in submits.append(gen); return true }
        )
        XCTAssertFalse(paused)
        XCTAssertEqual(clears, 1)
        XCTAssertEqual(submits, [])

        let idleEmpty = await LiveBackend.reacquireContinuedBackupOnForegroundFlow(
            needsReacquire: true,
            canWrite: true,
            isPaired: true,
            isLiveForegroundActive: { true },
            hasRunnableWorkPath: true,
            readView: { EngineView(state: .idle, pending: 0) },
            hasOpenPicked: false,
            cycleSnapshot: FlowEngine.CycleSnapshot(generation: 11, settledGeneration: 11, isActive: false),
            hasAcceptedQuota: { _ in false },
            clearReacquire: { clears += 1 },
            consumeReacquire: { consumes += 1; return true },
            markExplicitCycle: { marked.append($0) },
            requestContinued: { gen in submits.append(gen); return true }
        )
        XCTAssertFalse(idleEmpty)
        XCTAssertEqual(clears, 2)
        XCTAssertEqual(submits, [])

        // 4. 满足全部前提：原子消费一次、标显式并恰好续领 1 次
        var armed = true
        let ok = await LiveBackend.reacquireContinuedBackupOnForegroundFlow(
            needsReacquire: armed,
            canWrite: true,
            isPaired: true,
            isLiveForegroundActive: { true },
            hasRunnableWorkPath: true,
            readView: { runningView },
            hasOpenPicked: false,
            cycleSnapshot: activeSnap,
            hasAcceptedQuota: { _ in false },
            clearReacquire: { armed = false },
            consumeReacquire: {
                guard armed else { return false }
                armed = false
                consumes += 1
                return true
            },
            markExplicitCycle: { marked.append($0) },
            requestContinued: { gen in submits.append(gen); return true }
        )
        XCTAssertTrue(ok)
        XCTAssertFalse(armed)
        XCTAssertEqual(consumes, 1)
        XCTAssertEqual(marked, [11])
        XCTAssertEqual(submits, [11])
    }

    // MARK: - TC-CORE-021

    func testEmptySceneStatesRejectedAtLiveMainBoundary() async {
        XCTAssertFalse(LiveBackend.isSystemForegroundActive(applicationState: .active, sceneStates: []))
        XCTAssertFalse(LiveBackend.isSystemForegroundActive(applicationState: .active, sceneStates: [.foregroundInactive]))
        XCTAssertFalse(LiveBackend.isSystemForegroundActive(applicationState: .active, sceneStates: [.background]))
        XCTAssertTrue(LiveBackend.isSystemForegroundActive(applicationState: .active, sceneStates: [.foregroundActive]))
        XCTAssertTrue(LiveBackend.isSystemForegroundActive(applicationState: .active, sceneStates: [.background, .foregroundActive]))

        var submitCalls = 0
        let emptySceneAccepted = await LiveBackend.requestContinuedBackupAtMainBoundary(
            origin: .foregroundUserAction,
            canWrite: { true },
            isLiveForegroundActive: {
                LiveBackend.isSystemForegroundActive(applicationState: .active, sceneStates: [])
            },
            isPaired: true,
            readWindowPhase: { .running },
            readProcessingPicked: { false },
            readLatestView: { EngineView(state: .running, pending: 60) },
            readPickedSummary: { nil },
            readHasOpenPicked: { false },
            submit: { _, _, _, _ in
                submitCalls += 1
                return true
            }
        )
        XCTAssertFalse(emptySceneAccepted, "sceneStates 为空时绝不得通过活跃前台判定提交持续任务")
        XCTAssertEqual(submitCalls, 0)
    }

    // MARK: - TC-CORE-025

    func testFinishingTaskCoordinatorHandlesInvalidAndIsolatesStaleExpiryAndWindowOpened() {
        var nextIds: [UIBackgroundTaskIdentifier] = [.invalid, UIBackgroundTaskIdentifier(rawValue: 11), UIBackgroundTaskIdentifier(rawValue: 42)]
        var expiryHandlers: [UIBackgroundTaskIdentifier: @Sendable () -> Void] = [:]
        var endedIds: [UIBackgroundTaskIdentifier] = []
        var finishingTimeHistory: [Bool] = []
        var expireCallbacks = 0

        let coordinator = FinishingTaskCoordinator(
            beginBackgroundTask: { _, handler in
                let id = nextIds.removeFirst()
                if id != .invalid {
                    expiryHandlers[id] = handler
                }
                return id
            },
            endBackgroundTask: { endedIds.append($0) },
            setFinishingTime: { finishingTimeHistory.append($0) },
            hasContinuedTask: { false },
            onExpireFinishingTime: { expireCallbacks += 1 }
        )

        // 1. 系统返回 .invalid：finishingTime 保持 false，绝不调用 endBackgroundTask(.invalid)
        XCTAssertNil(coordinator.beginIfNeeded())
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(finishingTimeHistory, [])
        XCTAssertEqual(endedIds, [])

        // 2. 宽限期 A（id = 11）打开并在 onWindowOpened 派发前捕获代次 genA
        let genA = coordinator.beginIfNeeded()
        XCTAssertNotNil(genA)
        let capturedA = coordinator.snapshotActiveGeneration()
        XCTAssertEqual(capturedA, genA)
        XCTAssertEqual(finishingTimeHistory, [true])

        // 宽限期 A 正常结束（如短暂回到前台），随后重新退后台打开宽限期 B（id = 42）
        coordinator.end(expired: false)
        XCTAssertEqual(finishingTimeHistory, [true, false])
        XCTAssertEqual(endedIds, [UIBackgroundTaskIdentifier(rawValue: 11)])

        let genB = coordinator.beginIfNeeded()
        XCTAssertNotNil(genB)
        XCTAssertNotEqual(genA, genB)
        XCTAssertEqual(finishingTimeHistory, [true, false, true])

        // 3. 迟到的 A 到期回调 & 迟到的 A 异步 onWindowOpened 回调（含 nil 与 genA）：均绝不关闭宽限期 B
        expiryHandlers[UIBackgroundTaskIdentifier(rawValue: 11)]?()
        coordinator.handleContinuedWindowOpened(capturedGeneration: capturedA)
        coordinator.handleContinuedWindowOpened(capturedGeneration: nil)
        XCTAssertTrue(coordinator.isActive, "旧代次 A 的迟到 expiry 或 onWindowOpened 回调不得关闭新宽限期 B")
        XCTAssertEqual(expireCallbacks, 0)
        XCTAssertEqual(endedIds, [UIBackgroundTaskIdentifier(rawValue: 11)])

        // 4. 宽限期 B 自身到期：恰好收尾一次并只调一次 endBackgroundTask(42)
        expiryHandlers[UIBackgroundTaskIdentifier(rawValue: 42)]?()
        expiryHandlers[UIBackgroundTaskIdentifier(rawValue: 42)]?()
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(expireCallbacks, 1)
        XCTAssertEqual(finishingTimeHistory, [true, false, true, false])
        XCTAssertEqual(endedIds, [UIBackgroundTaskIdentifier(rawValue: 11), UIBackgroundTaskIdentifier(rawValue: 42)])
    }

    // MARK: - 方案 1 首页轻条渲染与四语全键断言

    func testHeroCardRendersPromptGrantedAndRefusedStripsWithLocalizedCopy() async throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let suiteName = "IdleTimerAndLifecycleTests.copy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            L.reset()
            defaults.removePersistentDomain(forName: suiteName)
        }
        let languageStore = AppLanguageStore(userDefaults: defaults)
        languageStore.save(.zh)
        L.apply(.zh, defaults: defaults)

        func hostHeroAndRenderPNG(banner: ContinuedBackupBannerState) throws -> (AppModel, StubBannerEngine, Data) {
            let fake = FakeBackend.make(.allSafe)
            let facts = FlowFacts(
                view: EngineSnapshot(
                    state: .running,
                    pending: 60,
                    doneThisRound: 1,
                    currentFileName: "VID_0001.MOV",
                    currentOrderId: 1,
                    currentBytesSent: 10_000_000,
                    currentTotalBytes: 80_000_000
                ),
                confirmed: 10,
                inScopeTotal: 70
            )
            let engine = StubBannerEngine(facts: facts, bannerState: banner)
            let backend = Backend(isDemo: true, timeline: fake.timeline, live: fake.live, media: fake.media, pairing: fake.pairing, engine: engine)
            let app = AppModel(backend: backend, languageStore: languageStore)

            let host = UIHostingController(rootView: List { HeroCard().environmentObject(app) }.ppList().ppCardSpacing())
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }

            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            layoutAllCollectionViews(in: host.view)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let cv = try XCTUnwrap(findCollectionView(in: host.view), "HeroCard 必须渲染在 List(UICollectionView) 内")
            XCTAssertEqual(cv.numberOfItems(inSection: 0), 1)
            let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
            let png = renderer.pngData { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            XCTAssertFalse(png.isEmpty)
            return (app, engine, png)
        }

        // 1. 真实视图树与像素渲染验证：.prompt / .refused 渲染无边框单行轻条；.granted 与 .hidden 一样不追加底行（顶部已有灵动岛）
        let (_, _, hiddenPNG) = try hostHeroAndRenderPNG(banner: .hidden)
        let (promptApp, promptEngine, promptPNG) = try hostHeroAndRenderPNG(banner: .prompt)
        let (_, _, grantedPNG) = try hostHeroAndRenderPNG(banner: .granted)
        let (_, _, refusedPNG) = try hostHeroAndRenderPNG(banner: .refused)
        XCTAssertNotEqual(hiddenPNG, promptPNG, "展开「后台继续」轻条后 HeroCard 渲染像素必须变化")
        XCTAssertNotEqual(promptPNG, grantedPNG, "点击后切到 .granted 收起底条，HeroCard 渲染像素必须变化")
        XCTAssertNotEqual(promptPNG, refusedPNG, "进入拒授态后 HeroCard 渲染像素必须变化")
        XCTAssertNotEqual(hiddenPNG, refusedPNG, "拒授态底条必须可见")

        // 2. SwiftUI 真实文本内容断言（不依赖无头 CI 模拟器的无障碍树是否开启）
        let promptAction = L.s("hero_continued_backup_prompt_action")
        let promptHint = L.s("hero_continued_backup_prompt_hint")
        let refusedHint = L.s("hero_continued_backup_refused_hint")

        var continueTapped = false
        let promptStrip = HeroContinuedBackupStripView(state: .prompt, requestInFlight: false) { continueTapped = true }
        let promptTexts = extractSwiftUITexts(in: promptStrip.body)
        XCTAssertTrue(promptTexts.contains(promptAction), "应渲染「后台继续」按钮，实际：\(promptTexts)")
        XCTAssertTrue(promptTexts.contains(promptHint), "应渲染强调底条说明，实际：\(promptTexts)")
        promptStrip.onContinue()
        XCTAssertTrue(continueTapped)

        // 点击「后台继续」即走统一入口并在成功后切到 .granted
        promptApp.requestContinuedBackupFromHero()
        await promptApp.waitForPendingCommands()
        XCTAssertEqual(promptEngine.heroRequestCalls, 1)
        XCTAssertEqual(promptApp.continuedBackupBanner, .granted)

        // 系统拒授时切到 .refused
        let refusedEngine = StubBannerEngine(
            facts: FlowFacts(view: EngineSnapshot(state: .running, pending: 60)),
            bannerState: .prompt
        )
        refusedEngine.heroRequestResult = false
        let fakeRefused = FakeBackend.make(.allSafe)
        let refusedApp = AppModel(
            backend: Backend(isDemo: true, timeline: fakeRefused.timeline, live: fakeRefused.live, media: fakeRefused.media, pairing: fakeRefused.pairing, engine: refusedEngine),
            languageStore: languageStore
        )
        refusedApp.requestContinuedBackupFromHero()
        await refusedApp.waitForPendingCommands()
        XCTAssertEqual(refusedApp.continuedBackupBanner, .refused)

        let grantedStrip = HeroContinuedBackupStripView(state: .granted, requestInFlight: false) {}
        XCTAssertTrue(extractSwiftUITexts(in: grantedStrip.body).isEmpty, ".granted 态不再在首页底部渲染重复附加行")

        let refusedStrip = HeroContinuedBackupStripView(state: .refused, requestInFlight: false) {}
        let refusedTexts = extractSwiftUITexts(in: refusedStrip.body)
        XCTAssertTrue(refusedTexts.contains(refusedHint), "拒授态应原地温和提示，实际：\(refusedTexts)")
        XCTAssertFalse(refusedTexts.contains(promptAction))

        let hiddenStrip = HeroContinuedBackupStripView(state: .hidden, requestInFlight: false) {}
        XCTAssertTrue(extractSwiftUITexts(in: hiddenStrip.body).isEmpty)
    }

    /// #2554：底栏去框瘦身与 `.granted` 收口几何回归：
    /// 1) 1.0× 下 `.prompt` 与 `.refused` 为同高单行无边框提示（< 26pt），1.5× 动态字号自然撑高防重叠/防裁切；
    /// 2) `.granted` 不渲染底栏，整卡高度与 `.hidden` 严格一致（0pt 跳动）；
    /// 3) `ContinuedBackupCycleTracker` 在活跃轮次合并 `.appForeground` 递增 `generation` 后仍保持 `isExplicit` / `isRefused` 绑定。
    func testBorderlessContinuedStripHeightStabilityAndCycleTrackerCoalescing() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let suiteName = "IdleTimerAndLifecycleTests.strip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            L.reset()
            defaults.removePersistentDomain(forName: suiteName)
        }
        let languageStore = AppLanguageStore(userDefaults: defaults)

        func measureHero(banner: ContinuedBackupBannerState, language: AppLanguage, sizeCategory: ContentSizeCategory) throws -> (cellHeight: CGFloat, stripHeight: CGFloat?) {
            languageStore.save(language)
            L.apply(language, defaults: defaults)
            var measured: [String: CGRect] = [:]
            let token = NotificationCenter.default.addObserver(
                forName: Notification.Name("PPassHeroLayoutMeasured"),
                object: nil,
                queue: .main
            ) { note in
                if let raw = note.userInfo?["frames"] as? [String: NSValue] {
                    for (k, v) in raw { measured[k] = v.cgRectValue }
                }
            }
            defer { NotificationCenter.default.removeObserver(token) }

            let fake = FakeBackend.make(.allSafe)
            let facts = FlowFacts(
                view: EngineSnapshot(
                    state: .running,
                    pending: 60,
                    doneThisRound: 1,
                    currentFileName: "VID_0001.MOV",
                    currentOrderId: 1,
                    currentBytesSent: 10_000_000,
                    currentTotalBytes: 80_000_000
                ),
                confirmed: 10,
                inScopeTotal: 70
            )
            let engine = StubBannerEngine(facts: facts, bannerState: banner)
            let app = AppModel(
                backend: Backend(isDemo: true, timeline: fake.timeline, live: fake.live, media: fake.media, pairing: fake.pairing, engine: engine),
                languageStore: languageStore
            )
            let host = UIHostingController(
                rootView: List { HeroCard().environmentObject(app) }
                    .ppList()
                    .ppCardSpacing()
                    .environment(\.sizeCategory, sizeCategory)
            )
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }

            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            layoutAllCollectionViews(in: host.view)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))

            let cv = try XCTUnwrap(findCollectionView(in: host.view), "HeroCard 必须渲染在 List(UICollectionView) 内")
            let cell = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: 0, section: 0)), "HeroCard cell 未实例化")
            return (cell.frame.height, measured["hero_continued_strip"]?.height)
        }

        let hidden = try measureHero(banner: .hidden, language: .zh, sizeCategory: .large)
        let granted = try measureHero(banner: .granted, language: .zh, sizeCategory: .large)
        let prompt = try measureHero(banner: .prompt, language: .zh, sizeCategory: .large)
        let refused = try measureHero(banner: .refused, language: .zh, sizeCategory: .large)

        XCTAssertNil(hidden.stripHeight)
        XCTAssertNil(granted.stripHeight, ".granted 不得在 HeroCard 底部额外渲染附加行")
        XCTAssertEqual(granted.cellHeight, hidden.cellHeight, accuracy: 1.0, ".granted 与 .hidden 整卡高度必须严格一致（0pt 跳动）")

        let promptH = try XCTUnwrap(prompt.stripHeight, "缺 .prompt 测量框")
        let refusedH = try XCTUnwrap(refused.stripHeight, "缺 .refused 测量框")
        XCTAssertLessThan(promptH, 26.0, "去框后单行提示高度应瘦身至 < 26pt（实际=\(promptH)）")
        XCTAssertEqual(promptH, refusedH, accuracy: 2.0, ".prompt 与 .refused 应保持一致的单行高度（prompt=\(promptH), refused=\(refusedH)）")

        let prompt15x = try XCTUnwrap(try measureHero(banner: .prompt, language: .zh, sizeCategory: .accessibilityMedium).stripHeight)
        XCTAssertGreaterThan(prompt15x, promptH + 6.0, "1.5× 动态字号下应自然换行撑高防重叠/裁切（1.0x=\(promptH), 1.5x=\(prompt15x)）")

        // 英文模拟器环境复验：.granted 同样 0pt 跳动，且 .prompt 在 1.5× 下自然撑高不裁切
        let hiddenEn = try measureHero(banner: .hidden, language: .en, sizeCategory: .large)
        let grantedEn = try measureHero(banner: .granted, language: .en, sizeCategory: .large)
        let promptEn = try XCTUnwrap(try measureHero(banner: .prompt, language: .en, sizeCategory: .large).stripHeight)
        let promptEn15x = try XCTUnwrap(try measureHero(banner: .prompt, language: .en, sizeCategory: .accessibilityMedium).stripHeight)
        XCTAssertEqual(grantedEn.cellHeight, hiddenEn.cellHeight, accuracy: 1.0)
        XCTAssertGreaterThan(promptEn15x, promptEn + 6.0)

        // ContinuedBackupCycleTracker 活跃轮次合并触发保活验证
        let tracker = ContinuedBackupCycleTracker()
        tracker.markExplicit(cycleGeneration: 5)
        let activeSnap = FlowEngine.CycleSnapshot(generation: 5, settledGeneration: 4, isActive: true, activeCycleGeneration: 5)
        let coalescedSnap = FlowEngine.CycleSnapshot(generation: 6, settledGeneration: 4, isActive: true, activeCycleGeneration: 5)
        let nextCycleSnap = FlowEngine.CycleSnapshot(generation: 7, settledGeneration: 6, isActive: true, activeCycleGeneration: 7)
        XCTAssertTrue(tracker.isExplicit(for: activeSnap))
        XCTAssertTrue(tracker.isExplicit(for: coalescedSnap), "同活跃轮次合并 .appForeground 递增 generation 后必须维持 isExplicit")
        XCTAssertFalse(tracker.isExplicit(for: nextCycleSnap), "进入新活跃轮次后不得误继承旧轮次显式标记")

        tracker.markRefused(cycleGeneration: 5)
        XCTAssertTrue(tracker.isRefused(for: coalescedSnap))
        XCTAssertFalse(tracker.isRefused(for: nextCycleSnap))
        tracker.clearRefused(for: coalescedSnap, fallbackGeneration: 6)
        XCTAssertFalse(tracker.isRefused(for: coalescedSnap))
    }

    func testAllNewContinuedBackupStringsExistAcrossAllFourLanguagesWithNoLeaks() throws {
        let keys = [
            "continued_backup_preparing_subtitle",
            "continued_backup_verifying_subtitle",
            "hero_continued_backup_prompt_hint",
            "hero_continued_backup_prompt_action",
            "hero_continued_backup_refused_hint",
        ]
        let hanPattern = "[\\u4e00-\\u9fff]"
        let simplifiedLeakPattern = "[节后册夹播零选已张电脑仅暂无个项确认开启关闭请试还没为这们账户连设择传删图]|重试"

        for lang in ["en", "zh-Hans", "de", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"), "缺 \(lang).lproj")
            let bundle = try XCTUnwrap(Bundle(path: path))
            let missing = "\u{1}__missing__"
            for key in keys {
                let value = bundle.localizedString(forKey: key, value: missing, table: "IOS")
                XCTAssertNotEqual(value, missing, "\(lang)/IOS.strings 缺少 key: \(key)")
                XCTAssertFalse(value.isEmpty, "\(lang)/IOS.strings 空值: \(key)")
                if lang == "en" || lang == "de" {
                    XCTAssertNil(value.range(of: hanPattern, options: .regularExpression), "\(lang)[\(key)] 不得混入汉字：\(value)")
                } else if lang == "ja" {
                    XCTAssertNil(value.range(of: simplifiedLeakPattern, options: .regularExpression), "ja[\(key)] 不得混入简体中文：\(value)")
                }
            }
        }

        // 核实 formatContinuedBackupCopy 三种进行中子阶段在四语下均脱敏且正确格式化
        for lang in [AppLanguage.en, .zh, .de, .ja] {
            L.apply(lang)
            for substage in [ContinuedBackupDisplaySubstage.preparing, .sending, .verifyingOnDesktop] {
                let copy = LiveBackend.formatContinuedBackupCopy(
                    ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 8, percent: 45, phase: .inProgress, substage: substage)
                )
                XCTAssertFalse(copy.title.isEmpty)
                XCTAssertTrue(copy.subtitle.contains("2") && copy.subtitle.contains("8") && copy.subtitle.contains("45"),
                              "\(lang) \(substage) 副标题应包含项序号、总数与百分比：\(copy.subtitle)")
                XCTAssertFalse(copy.subtitle.contains("%1$"), "\(lang) \(substage) 格式化占位符未展开：\(copy.subtitle)")
            }
        }
    }

    private func findCollectionView(in root: UIView) -> UICollectionView? {
        if let cv = root as? UICollectionView { return cv }
        for sub in root.subviews {
            if let found = findCollectionView(in: sub) { return found }
        }
        return nil
    }

    private func layoutAllCollectionViews(in root: UIView) {
        if let cv = root as? UICollectionView {
            cv.setNeedsLayout()
            cv.layoutIfNeeded()
        }
        for sub in root.subviews {
            layoutAllCollectionViews(in: sub)
        }
    }

    private func extractSwiftUITexts(in root: Any) -> [String] {
        var result: [String] = []
        var visitedObjects: Set<ObjectIdentifier> = []

        func findString(_ value: Any, depth: Int) -> String? {
            guard depth < 12 else { return nil }
            if let str = value as? String { return str }
            if let sub = value as? Substring { return String(sub) }
            if let key = value as? LocalizedStringKey {
                let keyMirror = Mirror(reflecting: key)
                if let raw = keyMirror.children.first(where: { $0.label == "key" })?.value as? String {
                    return raw
                }
            }
            for child in Mirror(reflecting: value).children {
                if let found = findString(child.value, depth: depth + 1) {
                    return found
                }
            }
            return nil
        }

        func walk(_ value: Any, depth: Int) {
            guard depth < 80 else { return }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .class {
                let id = ObjectIdentifier(value as AnyObject)
                if !visitedObjects.insert(id).inserted { return }
            }
            if value is String || value is Substring || value is Int || value is Int64 || value is Double || value is Float || value is Bool || value is CGFloat || value is CGRect || value is CGSize || value is Font || value is Color || value is Image || value is UIImage {
                return
            }
            if let text = value as? Text {
                if let str = findString(text, depth: 0), !str.isEmpty {
                    result.append(str)
                }
                return
            }
            for child in mirror.children {
                walk(child.value, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return result
    }
}
