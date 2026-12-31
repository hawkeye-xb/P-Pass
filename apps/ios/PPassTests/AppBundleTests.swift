#if canImport(BackgroundTasks)
import BackgroundTasks
#endif
@testable import PPass
@testable import PPassBackgroundTasks
@testable import PPassCore
import UIKit
import XCTest

/// 宿主 App 能被装进模拟器、测试 bundle 能注入并读到它的 Info.plist。
/// 这是脚手架的冒烟测试——测的是「工程能构建、能跑测试」，不是业务行为。
final class AppBundleTests: XCTestCase {
    func testHostAppBundleIsLoaded() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["CFBundleExecutable"] as? String, "PPass")
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "P-Pass")
        let bundleId = try XCTUnwrap(Bundle.main.bundleIdentifier)
        XCTAssertFalse(bundleId.isEmpty)
        XCTAssertFalse(bundleId.hasSuffix(".tests"), "Bundle.main 应是宿主 App，不是测试 bundle")
    }

    func testBackgroundTaskIdentifiersIncludeNightlyAndContinuedWildcardWithoutExtraModes() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let ids = try XCTUnwrap(info["BGTaskSchedulerPermittedIdentifiers"] as? [String])
        XCTAssertEqual(
            Set(ids),
            Set([
                "com.hawkeyexb.ppass.backup",
                "com.hawkeyexb.ppass.backup.nightly",
                "com.hawkeyexb.ppass.refresh",
                "com.hawkeyexb.ppass.continued.*",
            ])
        )
        let modes = try XCTUnwrap(info["UIBackgroundModes"] as? [String])
        XCTAssertEqual(Set(modes), Set(["processing", "fetch"]), "不新增 UIBackgroundModes")
    }

    /// 路径 A 锁屏隐私红线（#2204 / #2423）：中英文灵动岛/锁屏文案仅包含通用标题与项序号/百分比，
    /// 不接受且不包含文件名、相册名、电脑名或节点 ID 占位符，且覆盖进行中/已完成/暂停/等待全部四态。
    func testContinuedBackupLocalizedCopyIsGenericAndPrivacySafe() throws {
        let keys = [
            "continued_backup_title",
            "continued_backup_subtitle",
            "continued_backup_completed_title",
            "continued_backup_completed_subtitle",
            "continued_backup_paused_title",
            "continued_backup_paused_subtitle",
            "continued_backup_waiting_subtitle",
            "continued_backup_waiting_foreground_subtitle",
        ]
        for lang in ["zh-Hans", "en", "de", "ja"] {
            let bundle = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj").flatMap(Bundle.init(path:)))
            for key in keys {
                let value = bundle.localizedString(forKey: key, value: "__missing__", table: "IOS")
                XCTAssertNotEqual(value, "__missing__", "\(lang) 缺 \(key)")
                XCTAssertFalse(value.contains("%@"), "\(lang) \(key) 不得拼接任意字符串（防文件名/设备名泄露）")
            }
            let subtitleFormat = bundle.localizedString(forKey: "continued_backup_subtitle", value: "__missing__", table: "IOS")
            let rendered = String(format: subtitleFormat, locale: Locale(identifier: lang), 2, 10, 45)
            XCTAssertTrue(rendered.contains("2") && rendered.contains("10") && rendered.contains("45%"), "\(lang) 渲染结果应包含项计数与百分比：\(rendered)")

            let completedFormat = bundle.localizedString(forKey: "continued_backup_completed_subtitle", value: "__missing__", table: "IOS")
            let completedRendered = String(format: completedFormat, locale: Locale(identifier: lang), 10, 10)
            XCTAssertTrue(completedRendered.contains("10") && completedRendered.contains("100%"), "\(lang) 完成副标题应包含项计数与 100%：\(completedRendered)")
        }

        let suiteName = "AppBundleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            L.reset()
            defaults.removePersistentDomain(forName: suiteName)
        }

        L.apply(.zh, defaults: defaults)
        let zhProgress = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .inProgress))
        XCTAssertEqual(zhProgress.title, "正在备份照片")
        XCTAssertEqual(zhProgress.subtitle, "正在备份第 2/5 项 · 40%")
        let zhCompleted = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 5, totalItems: 5, percent: 100, phase: .completed))
        XCTAssertEqual(zhCompleted.title, "备份已完成")
        XCTAssertEqual(zhCompleted.subtitle, "已完成 5/5 项 · 100%")
        let zhPaused = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .paused))
        XCTAssertEqual(zhPaused.title, "备份已暂停")
        XCTAssertEqual(zhPaused.subtitle, "可随时在 P-Pass 中继续")
        let zhWaiting = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .waiting))
        XCTAssertEqual(zhWaiting.title, "备份已暂停")
        XCTAssertEqual(zhWaiting.subtitle, "条件满足后自动继续")
        let zhWaitingForeground = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .waitingRequiresForeground))
        XCTAssertEqual(zhWaitingForeground.title, "备份已暂停")
        XCTAssertEqual(zhWaitingForeground.subtitle, "请返回 P-Pass 继续")

        L.apply(.en, defaults: defaults)
        let enProgress = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .inProgress))
        XCTAssertEqual(enProgress.title, "Backing up photos")
        XCTAssertEqual(enProgress.subtitle, "Backing up item 2 of 5 · 40%")
        let enCompleted = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 5, totalItems: 5, percent: 100, phase: .completed))
        XCTAssertEqual(enCompleted.title, "Backup complete")
        XCTAssertEqual(enCompleted.subtitle, "Completed 5 of 5 · 100%")
        let enPaused = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .paused))
        XCTAssertEqual(enPaused.title, "Backup paused")
        XCTAssertEqual(enPaused.subtitle, "Resume anytime in P-Pass")
        let enWaiting = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .waiting))
        XCTAssertEqual(enWaiting.title, "Backup paused")
        XCTAssertEqual(enWaiting.subtitle, "Will resume automatically when ready")
        let enWaitingForeground = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .waitingRequiresForeground))
        XCTAssertEqual(enWaitingForeground.title, "Backup paused")
        XCTAssertEqual(enWaitingForeground.subtitle, "Return to P-Pass to resume")

        L.apply(.de, defaults: defaults)
        let deProgress = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .inProgress))
        XCTAssertEqual(deProgress.title, "Fotos werden gesichert")
        XCTAssertEqual(deProgress.subtitle, "Element 2 von 5 wird gesichert · 40%")
        let deCompleted = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 5, totalItems: 5, percent: 100, phase: .completed))
        XCTAssertEqual(deCompleted.title, "Backup abgeschlossen")
        XCTAssertEqual(deCompleted.subtitle, "5 von 5 abgeschlossen · 100%")
        let dePaused = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .paused))
        XCTAssertEqual(dePaused.title, "Backup pausiert")
        XCTAssertEqual(dePaused.subtitle, "Jederzeit in P-Pass fortsetzen")
        let deWaiting = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .waiting))
        XCTAssertEqual(deWaiting.title, "Backup pausiert")
        XCTAssertEqual(deWaiting.subtitle, "Wird automatisch fortgesetzt, sobald bereit")
        let deWaitingForeground = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .waitingRequiresForeground))
        XCTAssertEqual(deWaitingForeground.title, "Backup pausiert")
        XCTAssertEqual(deWaitingForeground.subtitle, "Zurück zu P-Pass, um fortzufahren")

        L.apply(.ja, defaults: defaults)
        let jaProgress = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .inProgress))
        XCTAssertEqual(jaProgress.title, "写真をバックアップ中")
        XCTAssertEqual(jaProgress.subtitle, "2 / 5 件目をバックアップ中 · 40%")
        let jaCompleted = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 5, totalItems: 5, percent: 100, phase: .completed))
        XCTAssertEqual(jaCompleted.title, "バックアップ完了")
        XCTAssertEqual(jaCompleted.subtitle, "5 / 5 件完了 · 100%")
        let jaPaused = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .paused))
        XCTAssertEqual(jaPaused.title, "バックアップ一時停止中")
        XCTAssertEqual(jaPaused.subtitle, "いつでもP-Passから再開できます")
        let jaWaiting = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .waiting))
        XCTAssertEqual(jaWaiting.title, "バックアップ一時停止中")
        XCTAssertEqual(jaWaiting.subtitle, "準備が整い次第、自動で再開します")
        let jaWaitingForeground = LiveBackend.formatContinuedBackupCopy(ContinuedBackupDisplay(currentItemIndex: 2, totalItems: 5, percent: 40, phase: .waitingRequiresForeground))
        XCTAssertEqual(jaWaitingForeground.title, "バックアップ一時停止中")
        XCTAssertEqual(jaWaitingForeground.subtitle, "P-Passに戻ると再開します")
    }

    func testStorageRootAppliesLockScreenFileProtectionInAppSandbox() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("storage-root-fp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try StorageRoot.resolve(appPrivateDirectory: base, logger: NoopLogger())
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.url.path))
        #if !targetEnvironment(simulator)
        let attrs = try FileManager.default.attributesOfItem(atPath: root.url.path)
        XCTAssertEqual(
            attrs[.protectionKey] as? FileProtectionType,
            .completeUntilFirstUserAuthentication,
            "真机沙盒内 StorageRoot 必须真实落盘 completeUntilFirstUserAuthentication"
        )
        #endif
    }

    /// 路径 A（#2204）：在 iOS 26+ 真机上核实 `Info.plist` 通配符 `com.hawkeyexb.ppass.continued.*` 可通过系统动态注册。
    func testContinuedWildcardIdentifierRegistersOnIOS26Device() {
        #if canImport(BackgroundTasks) && !targetEnvironment(simulator)
        if #available(iOS 26.0, *) {
            let id = BackgroundWakePlanner.makeContinuedIdentifier()
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
                task.setTaskCompleted(success: true)
            }
            XCTAssertTrue(registered, "iOS 26+ 真机必须接受 com.hawkeyexb.ppass.continued.* 动态标识注册")
        }
        #endif
    }

    /// #2427 R2 阻断 3 确定性交错反证：异步手选/重试回调恢复到主线程提交边界时，
    /// 若系统已切为 `.inactive` 或 `.background`（即使旧缓存标志 `window.isAppActive` 仍为 true），
    /// 必须实时拦截提交且验证检查均在主线程同步完成。
    func testContinuedBackupSubmitBoundaryVerifiesLiveMainThreadActiveState() async {
        struct StubPickedPayload: PickedPayload {}

        // 1. 实时前台激活真值表（#2477：空 sceneStates 必须返回 false）
        let truthCases: [(UIApplication.State, [UIScene.ActivationState], Bool)] = [
            (.active, [.foregroundActive], true),
            (.active, [], false),
            (.inactive, [.foregroundInactive], false),
            (.inactive, [.foregroundActive], false),
            (.active, [.foregroundInactive], false),
            (.background, [.background], false),
            (.active, [.background], false),
        ]
        for (appState, scenes, expected) in truthCases {
            let actual = await MainActor.run {
                LiveBackend.isSystemForegroundActive(applicationState: appState, sceneStates: scenes)
            }
            XCTAssertEqual(actual, expected, "appState=\(appState.rawValue) scenes=\(scenes.map(\.rawValue))")
        }

        // 2. 确定性交错：异步手选/重试在非主线程恢复期间 App 已退至 .inactive（缓存 window.isAppActive 仍为 true）
        final class AtomicState: @unchecked Sendable {
            private let lock = NSLock()
            private var appState: UIApplication.State = .active
            private var scenes: [UIScene.ActivationState] = [.foregroundActive]
            private var checkOnMainFlags: [Bool] = []
            private var submitCount = 0
            private var lastSubmittedContext: ContinuedBackupContext?
            private var submitOnMainFlags: [Bool] = []

            func snapshotLive() -> (UIApplication.State, [UIScene.ActivationState]) {
                lock.lock(); defer { lock.unlock() }
                return (appState, scenes)
            }

            func setLive(_ app: UIApplication.State, _ sceneList: [UIScene.ActivationState]) {
                lock.lock(); defer { lock.unlock() }
                appState = app
                scenes = sceneList
            }

            func recordCheck(isMainThread: Bool) {
                lock.lock(); defer { lock.unlock() }
                checkOnMainFlags.append(isMainThread)
            }

            func recordSubmit(context: ContinuedBackupContext, isMainThread: Bool) {
                lock.lock(); defer { lock.unlock() }
                submitCount += 1
                lastSubmittedContext = context
                submitOnMainFlags.append(isMainThread)
            }

            func snapshotResults() -> (checks: [Bool], submits: Int, context: ContinuedBackupContext?, submitMain: [Bool]) {
                lock.lock(); defer { lock.unlock() }
                return (checkOnMainFlags, submitCount, lastSubmittedContext, submitOnMainFlags)
            }
        }

        let window = ExecutionWindow()
        window.setAppActive(true) // 陈旧缓存标志位刻意维持 true（.inactive 不刷新它）

        let state = AtomicState()
        let asyncStarted = DispatchSemaphore(value: 0)
        let allowAsyncSubmit = DispatchSemaphore(value: 0)

        let pickedTask = Task.detached { () -> Bool in
            asyncStarted.signal()
            _ = allowAsyncSubmit.wait(timeout: .now() + 5)
            return await LiveBackend.requestContinuedBackupAtMainBoundary(
                origin: .foregroundPicked,
                canWrite: { true },
                isLiveForegroundActive: {
                    state.recordCheck(isMainThread: Thread.isMainThread)
                    let (app, scenes) = state.snapshotLive()
                    return LiveBackend.isSystemForegroundActive(applicationState: app, sceneStates: scenes)
                },
                isPaired: true,
                readWindowPhase: { window.status.phase },
                readProcessingPicked: { window.status.processingPicked },
                readLatestView: { EngineView(state: .running, pending: 0, doneThisRound: 0, processingPicked: true) },
                readPickedSummary: { PickedBatchSummary(total: 1, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false) },
                readHasOpenPicked: { true },
                submit: { _, ctx, _, _ in
                    state.recordSubmit(context: ctx, isMainThread: Thread.isMainThread)
                    return true
                }
            )
        }

        XCTAssertEqual(asyncStarted.wait(timeout: .now() + 5), .success)
        // App 此时切入 .inactive（如系统弹窗、控制中心或锁屏前过渡），缓存 window.isAppActive 仍为 true
        state.setLive(.inactive, [.foregroundInactive])
        XCTAssertTrue(window.isAppActive, "验证旧缓存标志位尚未更新场景")
        allowAsyncSubmit.signal()

        let pickedSubmitted = await pickedTask.value
        XCTAssertFalse(pickedSubmitted, ".inactive 态下即使缓存 window.isAppActive=true 也绝不能提交持续任务")
        var snap = state.snapshotResults()
        XCTAssertEqual(snap.submits, 0)
        XCTAssertEqual(snap.checks, [true])

        // 用户点击重试回调也在 .inactive 返回
        let retryInInactive = await LiveBackend.requestContinuedBackupAtMainBoundary(
            origin: .foregroundUserAction,
            canWrite: { true },
            isLiveForegroundActive: {
                state.recordCheck(isMainThread: Thread.isMainThread)
                let (app, scenes) = state.snapshotLive()
                return LiveBackend.isSystemForegroundActive(applicationState: app, sceneStates: scenes)
            },
            isPaired: true,
            readWindowPhase: { window.status.phase },
            readProcessingPicked: { window.status.processingPicked },
            readLatestView: { EngineView(state: .running, pending: 1, doneThisRound: 0) },
            readPickedSummary: { nil },
            readHasOpenPicked: { false },
            submit: { _, ctx, _, _ in
                state.recordSubmit(context: ctx, isMainThread: Thread.isMainThread)
                return true
            }
        )
        XCTAssertFalse(retryInInactive)
        XCTAssertEqual(state.snapshotResults().submits, 0)

        // App 进入 .background 也必须拦截
        state.setLive(.background, [.background])
        let inBackground = await LiveBackend.requestContinuedBackupAtMainBoundary(
            origin: .foregroundUserAction,
            canWrite: { true },
            isLiveForegroundActive: {
                state.recordCheck(isMainThread: Thread.isMainThread)
                let (app, scenes) = state.snapshotLive()
                return LiveBackend.isSystemForegroundActive(applicationState: app, sceneStates: scenes)
            },
            isPaired: true,
            readWindowPhase: { window.status.phase },
            readProcessingPicked: { window.status.processingPicked },
            readLatestView: { EngineView(state: .running, pending: 1, doneThisRound: 0) },
            readPickedSummary: { nil },
            readHasOpenPicked: { false },
            submit: { _, ctx, _, _ in
                state.recordSubmit(context: ctx, isMainThread: Thread.isMainThread)
                return true
            }
        )
        XCTAssertFalse(inBackground)
        XCTAssertEqual(state.snapshotResults().submits, 0)

        // 真正回到活跃前台 .active + .foregroundActive 才允许在主线程放行
        state.setLive(.active, [.foregroundActive])
        let inActive = await LiveBackend.requestContinuedBackupAtMainBoundary(
            origin: .foregroundPicked,
            canWrite: { true },
            isLiveForegroundActive: {
                state.recordCheck(isMainThread: Thread.isMainThread)
                let (app, scenes) = state.snapshotLive()
                return LiveBackend.isSystemForegroundActive(applicationState: app, sceneStates: scenes)
            },
            isPaired: true,
            readWindowPhase: { window.status.phase },
            readProcessingPicked: { window.status.processingPicked },
            readLatestView: { EngineView(state: .running, pending: 0, doneThisRound: 0, processingPicked: true) },
            readPickedSummary: { PickedBatchSummary(total: 1, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false) },
            readHasOpenPicked: { true },
            submit: { _, ctx, _, _ in
                state.recordSubmit(context: ctx, isMainThread: Thread.isMainThread)
                return true
            }
        )
        XCTAssertTrue(inActive)
        snap = state.snapshotResults()
        XCTAssertEqual(snap.submits, 1)
        XCTAssertEqual(snap.submitMain, [true])
        XCTAssertEqual(snap.context?.isForeground, true)
        XCTAssertTrue(snap.checks.allSatisfy { $0 })
    }

    /// #2427 R4（GEL4n）：仅当 `engine.pause()` 确实接受并进入暂停态时，才调 `finishForUserPause()` 收口持续任务；
    /// 若引擎已先切入 `.waiting(.executionBlocked)` 导致 `pause()` 返回 `false`，绝不得误撤待接力请求。
    func testPauseForUserActionOnlyFinishesContinuedTaskWhenEngineAcceptsPause() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var cancelBackfillCount = 0
            var finishPauseCount = 0
            func incBackfill() { lock.lock(); cancelBackfillCount += 1; lock.unlock() }
            func incFinish() { lock.lock(); finishPauseCount += 1; lock.unlock() }
        }

        let rejectedCounter = Counter()
        let acceptedRejection = await LiveBackend.pauseForUserAction(
            cancelBackfill: { rejectedCounter.incBackfill() },
            pauseEngine: { false },
            finishContinuedForUserPause: { rejectedCounter.incFinish() }
        )
        XCTAssertFalse(acceptedRejection)
        XCTAssertEqual(rejectedCounter.cancelBackfillCount, 1)
        XCTAssertEqual(rejectedCounter.finishPauseCount, 0, "pauseEngine 返回 false 时绝不能误调 finishForUserPause")

        let acceptedCounter = Counter()
        let acceptedPause = await LiveBackend.pauseForUserAction(
            cancelBackfill: { acceptedCounter.incBackfill() },
            pauseEngine: { true },
            finishContinuedForUserPause: { acceptedCounter.incFinish() }
        )
        XCTAssertTrue(acceptedPause)
        XCTAssertEqual(acceptedCounter.cancelBackfillCount, 1)
        XCTAssertEqual(acceptedCounter.finishPauseCount, 1)
    }

    /// #2427 R6 阻断 3（App）：真实 `EntitlementAccessBox` + `LiveBackend.applyEntitlementStateUpdate` + `ExecutionWindow`
    /// 与 `ContinuedBackupController.handleLaunch` 的开窗检查必须共享同一串行边界：
    /// 即使在权限刚切为 `.expiredReadOnly`、异步撤单尚未触发时，也绝不允许凭旧快照打开持续后台租约。
    func testEntitlementUpdateAndContinuedWindowOpenShareExecutionWindowSerializationBoundary() async throws {
        final class FakeAppContinuedHandle: ContinuedProcessingTaskHandle, @unchecked Sendable {
            let identifier: String
            let progress = Progress(totalUnitCount: 0)
            private let lock = NSLock()
            private var completionsList: [Bool] = []
            private var expirationHandler: (@Sendable () -> Void)?
            init(identifier: String) { self.identifier = identifier }
            var completions: [Bool] { lock.withLock { completionsList } }
            func updateTitle(_ title: String, subtitle: String) {}
            func setExpirationHandler(_ handler: (@Sendable () -> Void)?) {
                lock.withLock { expirationHandler = handler }
            }
            func setTaskCompleted(success: Bool) {
                lock.withLock { completionsList.append(success) }
            }
        }

        struct EmptyMedia: MediaSource {
            var preciseDiscovery: Bool { true }
            func libraryIdentity() async throws -> String? { nil }
            func currentPosition() async throws -> DiscoveryPosition { DiscoveryPosition(raw: Data("0".utf8)) }
            func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot] { [] }
            func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] { [] }
            func lookup(_ mediaId: String) async throws -> MediaDetails? { nil }
            func existingIds(_ mediaIds: [String]) async throws -> Set<String>? { [] }
        }

        struct NoopImporter: MediaImporter {
            func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult { .sourceMissing }
            func release(_ handle: ImportHandle) {}
        }

        struct NoopDelivery: ItemDelivery {
            func session<T>(_ body: () async throws -> T) async throws -> T { try await body() }
            func deliver(_ r: DeliveryRequest, onProgress: @escaping @Sendable (Int64) -> Void) async throws -> DeliveryOutcome { .itemFailure("unused") }
            func discardPartial(orderId: Int64, pairingId: String) async {}
        }

        struct NoopProbe: DesktopProbe {
            func probe() async -> ProbeResult { .unreachable }
        }

        struct NoopPresence: RemotePresence {
            func missing(_ hashes: [String]) async throws -> Set<String> { [] }
        }

        final class NoopWakeScheduler: WakeScheduler, @unchecked Sendable {
            func setBacklog(_ hasBacklog: Bool) {}
            func scheduleWhenConditionsMet(_ reason: WaitReason) {}
            func scheduleUnreachableProbes() {}
            func cancelUnreachableProbes() {}
        }

        final class LockedFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ v: Bool) { lock.withLock { value = v } }
            func get() -> Bool { lock.withLock { value } }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-r6-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let window = ExecutionWindow()
        window.setAppActive(true)
        let entitlementAccess = EntitlementAccessBox()
        _ = LiveBackend.applyEntitlementStateUpdate(
            entitlementAccess: entitlementAccess,
            window: window,
            newState: .trial(daysRemaining: 3),
            storeKitVerified: false
        )
        XCTAssertTrue(window.isWriteAccessAllowed)
        XCTAssertTrue(entitlementAccess.canWriteAndCleanup)

        let picked = PickedQueue(directory: tmpDir)
        struct StubPicked: PickedPayload {}
        let receipt = picked.addBatchCapturingReceipt([
            (fileName: "app-boundary.mov", mimeType: "video/quicktime", payload: StubPicked()),
        ])

        let engine = FlowEngine(
            store: try SQLiteOrderStore(directory: tmpDir),
            media: EmptyMedia(),
            importer: NoopImporter(),
            delivery: NoopDelivery(),
            probe: NoopProbe(),
            presence: NoopPresence(),
            lease: window,
            scheduler: NoopWakeScheduler(),
            control: FlowControlStore(directory: tmpDir),
            conditions: { Conditions(paired: true, autoBackupEnabled: false, wifiOnly: false, onUnmetered: false, batteryLow: false) },
            inScope: { _ in true },
            pairingId: { "pair-r6" },
            logger: NoopLogger(),
            afterCycle: {},
            onPairingIdAdvertised: { _ in },
            picked: picked,
            isForeground: { window.isAppActive },
            autoRuleEnabled: { false },
            writeAllowed: { entitlementAccess.canWriteAndCleanup }
        )

        let beforeWindowEntered = DispatchSemaphore(value: 0)
        let allowOpenWindow = DispatchSemaphore(value: 0)
        let launchFinished = DispatchSemaphore(value: 0)
        let windowOpenedFlag = LockedFlag()
        let submittedLock = NSLock()
        var submittedLaunch: (@Sendable (any ContinuedProcessingTaskHandle) -> Void)?
        var submittedId: String?

        let controller = ContinuedBackupController(
            logger: NoopLogger(),
            isSupported: { true },
            submitContinued: { id, _, _, onLaunch in
                submittedLock.withLock {
                    submittedId = id
                    submittedLaunch = onLaunch
                }
                return true
            },
            onBeforeOpenWindow: {
                beforeWindowEntered.signal()
                allowOpenWindow.wait()
            },
            titleThrottleInterval: 0
        )
        controller.setTarget(
            engine: engine,
            window: window,
            hasOpenPicked: { picked.hasOpen() },
            pickedState: { picked.currentState() },
            withLockedPickedState: { picked.withLockedState($0) },
            retainPickedBatch: { picked.retainBatchResult($0) },
            releasePickedBatch: { picked.releaseBatchResult($0) },
            canWrite: { entitlementAccess.canWriteAndCleanup }
        )
        controller.setOnWindowOpened { windowOpenedFlag.set(true) }

        let submitted = controller.request(
            origin: .foregroundPicked,
            context: ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 0, processingPicked: true, hasOpenPicked: true),
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 1, percent: 0),
            pickedBatchReceipt: receipt
        )
        XCTAssertTrue(submitted)
        let reqId = try XCTUnwrap(submittedLock.withLock { submittedId })
        let launch = try XCTUnwrap(submittedLock.withLock { submittedLaunch })

        // 模拟 App 退到后台等待 launch（无进行中异步撤单），到达开窗边界时由权限评估切换为只读态
        let handle = FakeAppContinuedHandle(identifier: reqId)
        DispatchQueue.global().async {
            launch(handle)
            launchFinished.signal()
        }
        XCTAssertEqual(beforeWindowEntered.wait(timeout: .now() + 5), .success)

        _ = LiveBackend.applyEntitlementStateUpdate(
            entitlementAccess: entitlementAccess,
            window: window,
            newState: .expiredReadOnly(canExtendGrace: true),
            storeKitVerified: true
        )
        XCTAssertFalse(window.isWriteAccessAllowed)
        XCTAssertFalse(entitlementAccess.canWriteAndCleanup)

        allowOpenWindow.signal()
        XCTAssertEqual(launchFinished.wait(timeout: .now() + 5), .success)

        XCTAssertFalse(window.hasContinuedTask, "LiveBackend 只读更新后绝不能打开持续任务租约")
        XCTAssertFalse(windowOpenedFlag.get())
        XCTAssertEqual(handle.completions, [false])
    }

    /// #2427 R10 (#9)：纯手选入口 `.foregroundPicked` 在库内已有自动待办（`view.pending > 0`）时仍须只统计当前手选批次（`.pickedOnly`），
    /// 绝不叠加自动待办；而开启自动备份的 `.foregroundUserAction` 保持 `.includesAuto`。
    func testRequestContinuedBackupAtMainBoundarySeparatesPurePickedScopeFromAutoBacklog() async {
        final class Recorded: @unchecked Sendable {
            private let lock = NSLock()
            var items: [(origin: ContinuedBackupOrigin, totalItems: Int, scope: ContinuedBackupWorkScope)] = []
            func append(_ origin: ContinuedBackupOrigin, _ total: Int, _ scope: ContinuedBackupWorkScope) {
                lock.lock()
                items.append((origin, total, scope))
                lock.unlock()
            }
        }

        let recorded = Recorded()
        let pickedReceipt = PickedBatchReceipt(batchGeneration: 7, added: 1, total: 1, baselineFailed: 0)
        let pickedOk = await LiveBackend.requestContinuedBackupAtMainBoundary(
            origin: .foregroundPicked,
            canWrite: { true },
            isLiveForegroundActive: { true },
            isPaired: true,
            readWindowPhase: { .running },
            readProcessingPicked: { true },
            readLatestView: { EngineView(state: .running, pending: 10, doneThisRound: 4, processingPicked: true) },
            readPickedSummary: { PickedBatchSummary(total: 1, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false) },
            readHasOpenPicked: { true },
            readAutoRuleEnabled: { true },
            pickedBatchReceipt: pickedReceipt,
            submit: { origin, _, initial, scope in
                recorded.append(origin, initial.totalItems, scope)
                return true
            }
        )
        XCTAssertTrue(pickedOk)

        let autoResumeOk = await LiveBackend.requestContinuedBackupAtMainBoundary(
            origin: .foregroundUserAction,
            canWrite: { true },
            isLiveForegroundActive: { true },
            isPaired: true,
            readWindowPhase: { .running },
            readProcessingPicked: { true },
            readLatestView: { EngineView(state: .running, pending: 10, doneThisRound: 2, processingPicked: true) },
            readPickedSummary: { PickedBatchSummary(total: 1, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false) },
            readHasOpenPicked: { true },
            readAutoRuleEnabled: { true },
            pickedBatchReceipt: pickedReceipt,
            submit: { origin, _, initial, scope in
                recorded.append(origin, initial.totalItems, scope)
                return true
            }
        )
        XCTAssertTrue(autoResumeOk)

        let pureResumeReceipt = PickedBatchReceipt(batchGeneration: 8, added: 0, total: 2, baselineFailed: 0)
        let pureResumeOk = await LiveBackend.requestContinuedBackupAtMainBoundary(
            origin: .foregroundUserAction,
            canWrite: { true },
            isLiveForegroundActive: { true },
            isPaired: true,
            readWindowPhase: { .running },
            readProcessingPicked: { true },
            readLatestView: { EngineView(state: .running, pending: 10, doneThisRound: 2, processingPicked: true) },
            readPickedSummary: { PickedBatchSummary(total: 2, delivered: 0, alreadyThere: 0, failed: 0, interrupted: false) },
            readHasOpenPicked: { true },
            readAutoRuleEnabled: { false },
            pickedBatchReceipt: pureResumeReceipt,
            submit: { origin, _, initial, scope in
                recorded.append(origin, initial.totalItems, scope)
                return true
            }
        )
        XCTAssertTrue(pureResumeOk)

        XCTAssertEqual(recorded.items.count, 3)
        XCTAssertEqual(recorded.items[0].totalItems, 1)
        XCTAssertEqual(recorded.items[0].scope, .pickedOnly)
        XCTAssertEqual(recorded.items[1].totalItems, 13)
        XCTAssertEqual(recorded.items[1].scope, .includesAuto)
        XCTAssertEqual(recorded.items[2].totalItems, 2)
        XCTAssertEqual(recorded.items[2].scope, .pickedOnly)
    }

    /// #2552：`LiveLifecycle` 注册 `UIApplication.willTerminateNotification` 后，收到通知必须在主线程同步驱动
    /// `ContinuedBackupController.handleAppWillTerminate()` 与 `FinishingTaskCoordinator.end(expired: false)`，
    /// 且在 `deinit` 自动移除观察者，不残留悬垂订阅、不写 `paused = true`。
    @MainActor
    func testLiveLifecycleWillTerminateNotificationSynchronouslyCompletesContinuedAndFinishingTasks() async throws {
        final class FakeAppContinuedHandle: ContinuedProcessingTaskHandle, @unchecked Sendable {
            let identifier: String
            let progress = Progress(totalUnitCount: 0)
            private let lock = NSLock()
            private var titlesList: [(String, String)] = []
            private var completionsList: [Bool] = []
            private var expirationHandler: (@Sendable () -> Void)?

            init(identifier: String) { self.identifier = identifier }
            var titles: [(String, String)] { lock.withLock { titlesList } }
            var completions: [Bool] { lock.withLock { completionsList } }

            func updateTitle(_ title: String, subtitle: String) {
                lock.withLock { titlesList.append((title, subtitle)) }
            }
            func setExpirationHandler(_ handler: (@Sendable () -> Void)?) {
                lock.withLock { expirationHandler = handler }
            }
            func setTaskCompleted(success: Bool) {
                lock.withLock { completionsList.append(success) }
            }
        }

        struct SingleItemMedia: MediaSource {
            let snapshot: MediaSnapshot
            let details: MediaDetails
            var preciseDiscovery: Bool { true }
            func libraryIdentity() async throws -> String? { "lib-2552" }
            func currentPosition() async throws -> DiscoveryPosition { DiscoveryPosition(raw: Data("1".utf8)) }
            func changes(after position: DiscoveryPosition, limit: Int) async throws -> [MediaSnapshot] {
                position.raw == Data("1".utf8) ? [] : [snapshot]
            }
            func inScope(after: String?, limit: Int) async throws -> [MediaSnapshot] {
                after == nil ? [snapshot] : []
            }
            func lookup(_ mediaId: String) async throws -> MediaDetails? {
                mediaId == snapshot.mediaId ? details : nil
            }
            func existingIds(_ mediaIds: [String]) async throws -> Set<String>? {
                mediaIds.contains(snapshot.mediaId) ? [snapshot.mediaId] : []
            }
        }

        struct StubImporter: MediaImporter {
            func importMedia(_ details: MediaDetails, ownership: ImportOwnershipToken, onFetch: @escaping @Sendable (OriginalFetchUpdate) -> Void) async throws -> ImportResult {
                .imported(handle: ImportHandle(contentHash: String(repeating: "a", count: 64)), sizeBytes: details.sizeBytes)
            }
            func release(_ handle: ImportHandle) {}
        }

        final class BlockingDelivery: ItemDelivery, @unchecked Sendable {
            private let startedCont: AsyncStream<Void>.Continuation
            let startedStream: AsyncStream<Void>
            private let releaseCont: AsyncStream<Void>.Continuation
            private let releaseStream: AsyncStream<Void>

            init() {
                (startedStream, startedCont) = AsyncStream.makeStream(of: Void.self)
                (releaseStream, releaseCont) = AsyncStream.makeStream(of: Void.self)
            }

            func release() {
                releaseCont.yield()
                releaseCont.finish()
            }

            func session<T>(_ body: () async throws -> T) async throws -> T { try await body() }
            func deliver(_ r: DeliveryRequest, onProgress: @escaping @Sendable (Int64) -> Void) async throws -> DeliveryOutcome {
                startedCont.yield()
                startedCont.finish()
                for await _ in releaseStream { break }
                return .pathFailure("test_release")
            }
            func discardPartial(orderId: Int64, pairingId: String) async {}
        }

        struct ReachableProbe: DesktopProbe {
            func probe() async -> ProbeResult {
                .reachable(advertisedPairingId: "pair-2552", health: nil, capabilities: [])
            }
        }

        struct MissingAllPresence: RemotePresence {
            func missing(_ hashes: [String]) async throws -> Set<String> { Set(hashes) }
        }

        final class NoopWakeScheduler: WakeScheduler, @unchecked Sendable {
            func setBacklog(_ hasBacklog: Bool) {}
            func scheduleWhenConditionsMet(_ reason: WaitReason) {}
            func scheduleUnreachableProbes() {}
            func cancelUnreachableProbes() {}
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ppass-2552-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let snapshot = MediaSnapshot(
            mediaId: "m-2552-1",
            sourceVersion: "v1",
            bucketId: "B1",
            position: DiscoveryPosition(raw: Data("1".utf8))
        )
        let details = MediaDetails(
            snapshot: snapshot,
            fileName: "clip.mov",
            mimeType: "video/quicktime",
            sizeBytes: 1_000,
            captureAtMs: 1_800_000_000_000
        )

        let window = ExecutionWindow()
        let control = FlowControlStore(directory: tmpDir)
        let store = try SQLiteOrderStore(directory: tmpDir)
        _ = try store.insert(NewOrder(
            mediaId: snapshot.mediaId,
            sourceVersion: snapshot.sourceVersion,
            bucketId: snapshot.bucketId,
            contentHash: nil,
            state: .pending,
            pairingId: "pair-2552"
        ))
        let delivery = BlockingDelivery()
        let engine = FlowEngine(
            store: store,
            media: SingleItemMedia(snapshot: snapshot, details: details),
            importer: StubImporter(),
            delivery: delivery,
            probe: ReachableProbe(),
            presence: MissingAllPresence(),
            lease: window,
            scheduler: NoopWakeScheduler(),
            control: control,
            conditions: { Conditions(paired: true, autoBackupEnabled: true, wifiOnly: false, onUnmetered: true, batteryLow: false) },
            inScope: { _ in true },
            pairingId: { "pair-2552" },
            logger: NoopLogger(),
            afterCycle: {},
            onPairingIdAdvertised: { _ in }
        )

        let ledger = ContinuedTaskProcessLedger()
        let submittedLock = NSLock()
        var submittedId: String?
        var submittedLaunch: (@Sendable (any ContinuedProcessingTaskHandle) -> Void)?

        let controller = ContinuedBackupController(
            logger: NoopLogger(),
            isSupported: { true },
            submitContinued: { id, _, _, onLaunch in
                submittedLock.withLock {
                    submittedId = id
                    submittedLaunch = onLaunch
                }
                return true
            },
            onRecordSubmitted: { ledger.record($0) },
            onReleaseSubmitted: { ledger.remove($0) },
            titleThrottleInterval: 60.0
        )
        controller.setTarget(engine: engine, window: window)

        var nextTaskIds: [UIBackgroundTaskIdentifier] = [
            UIBackgroundTaskIdentifier(rawValue: 77),
            UIBackgroundTaskIdentifier(rawValue: 88),
        ]
        var endedTaskIds: [UIBackgroundTaskIdentifier] = []
        var expireCallbacks = 0
        let finishing = FinishingTaskCoordinator(
            beginBackgroundTask: { _, _ in nextTaskIds.removeFirst() },
            endBackgroundTask: { endedTaskIds.append($0) },
            setFinishingTime: { window.setFinishingTime($0) },
            hasContinuedTask: { window.hasContinuedTask },
            onExpireFinishingTime: { expireCallbacks += 1 }
        )

        // 1. 前台启动一轮真实在飞传输，确保 engine 处于活跃传输中（monitor 不会提前按 idle 完成）。
        await engine.start()
        window.setAppActive(true)
        await engine.trigger(.userContinue)
        for await _ in delivery.startedStream { break }

        // 2. 提交持续任务，随后退后台并同时打开短宽限期与持续任务会话（模拟活跃传输下两者并存）。
        let ctx = ContinuedBackupContext(isForeground: true, isPaired: true, phase: .running, pending: 2, processingPicked: false, hasOpenPicked: false)
        XCTAssertTrue(controller.request(
            origin: .foregroundUserAction,
            context: ctx,
            initialDisplay: ContinuedBackupDisplay(currentItemIndex: 1, totalItems: 2, percent: 0)
        ))
        let reqId = try XCTUnwrap(submittedLock.withLock { submittedId })
        let launch = try XCTUnwrap(submittedLock.withLock { submittedLaunch })

        window.setAppActive(false)
        XCTAssertNotNil(finishing.beginIfNeeded(name: "ppass.finish"))
        XCTAssertTrue(finishing.isActive)

        let handle = FakeAppContinuedHandle(identifier: reqId)
        launch(handle)
        controller.updateProgress(
            view: EngineView(
                state: .running,
                pending: 2,
                doneThisRound: 0,
                current: CurrentItem(orderId: 1, fileName: "clip.mov", bytesSent: 500, totalBytes: 1_000)
            ),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertTrue(window.hasContinuedTask)
        XCTAssertTrue(ledger.contains(reqId))

        let nc = NotificationCenter()
        var lifecycle: LiveLifecycle? = LiveLifecycle(
            finishingCoordinator: finishing,
            onAppWillTerminateContinued: { controller.handleAppWillTerminate() },
            notificationCenter: nc
        )
        _ = lifecycle

        // 3. 发出 UIApplication.willTerminateNotification，绝不 await 或让出 RunLoop，直接同步断言！
        nc.post(name: UIApplication.willTerminateNotification, object: nil)

        XCTAssertEqual(handle.completions, [true], "willTerminate 通知必须同步以 success: true 收口持续后台任务")
        XCTAssertEqual(handle.progress.completedUnitCount, 460, "不得把进度推到 100%")
        XCTAssertEqual(handle.titles.last?.0, "Backup paused")
        XCTAssertEqual(handle.titles.last?.1, "Resume anytime in P-Pass")
        XCTAssertFalse(window.hasContinuedTask)
        XCTAssertFalse(ledger.contains(reqId))
        XCTAssertFalse(finishing.isActive, "willTerminate 通知必须同步结束短宽限期")
        XCTAssertEqual(endedTaskIds, [UIBackgroundTaskIdentifier(rawValue: 77)])
        XCTAssertEqual(expireCallbacks, 0, "主动终止收口应传 expired: false，不触发到期回调")
        XCTAssertFalse(window.hasExecutionTime)
        XCTAssertFalse(control.paused(), "绝不得写 paused = true")

        // 4. 释放 LiveLifecycle 后，deinit 必须移除观察者：再次发送通知不得影响新开的宽限期
        lifecycle = nil
        XCTAssertNotNil(finishing.beginIfNeeded(name: "ppass.finish.after-deinit"))
        XCTAssertTrue(finishing.isActive)
        nc.post(name: UIApplication.willTerminateNotification, object: nil)
        XCTAssertTrue(finishing.isActive, "deinit 移除观察者后，再次发送 willTerminate 不得误关新宽限期")
        XCTAssertEqual(endedTaskIds, [UIBackgroundTaskIdentifier(rawValue: 77)])
        finishing.end(expired: false)

        delivery.release()
        await engine.awaitIdle()
    }
}
