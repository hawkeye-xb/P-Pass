import PPassCore
import UserNotifications
import XCTest
@testable import PPass

/// #2555：手选传输首页行只保留进行中进度；失败/中断改由后台本地通知 + 前台一次性弹窗交代并可永久清除。
@MainActor
final class PickedLineTests: XCTestCase {
    private struct DummyPayload: PickedPayload {}

    private final class StubNotificationCenter: LocalNotificationCenterPort, @unchecked Sendable {
        private let lock = NSLock()
        private var _auth: NotificationAuthorization
        private var _added: [LocalNotificationPayload] = []
        private var _removed: [[String]] = []

        init(auth: NotificationAuthorization) {
            _auth = auth
        }

        var added: [LocalNotificationPayload] { lock.withLock { _added } }
        var removed: [[String]] { lock.withLock { _removed } }

        func authorizationStatus() async -> NotificationAuthorization {
            lock.withLock { _auth }
        }

        func add(_ payload: LocalNotificationPayload, completion: @escaping @Sendable (Error?) -> Void) {
            lock.withLock { _added.append(payload) }
            completion(nil)
        }

        func removeDeliveredAndPending(identifiers: [String]) {
            lock.withLock { _removed.append(identifiers) }
        }
    }

    private final class PickedStubEngine: BackupEngine {
        let queue: PickedQueue
        let center: StubNotificationCenter
        var dismissCallCount = 0

        init(queue: PickedQueue, center: StubNotificationCenter) {
            self.queue = queue
            self.center = center
        }

        func facts() -> FlowFacts { FlowFacts() }
        func observe(_ onChange: @escaping () -> Void) {}
        func pauseOrResume() async {}
        func wake() async {}
        func autoRule() -> Bool { true }
        func setAutoRule(_ on: Bool) throws {}
        func sendAllowedPhotos() async -> Int { 0 }
        func pickedSummary() -> PickedBatchSummary? { queue.summary() }
        func dismissPickedNotice() {
            dismissCallCount += 1
            queue.dismissNotice()
            center.removeDeliveredAndPending(identifiers: [FailureNotifier.pickedIncompleteIdentifier])
        }
        func addPicked(_ items: [(fileName: String, mimeType: String, payload: PickedPayload)]) async -> Int {
            let added = queue.addBatch(items)
            if added > 0 {
                center.removeDeliveredAndPending(identifiers: [FailureNotifier.pickedIncompleteIdentifier])
            }
            return added
        }
        func retryFailed() async throws {}
        func remainingSnapshot() async throws -> RemainingSnapshot { throw FakeBackendError.demoHasNoLedger }
        func cancelRemaining(_ snapshot: RemainingSnapshot) async throws -> Int? { nil }
        func restoreSkipped() async throws {}
        func acknowledgeMissingSource() {}
        func notifyOnFailure() -> Bool { true }
        func setNotifyOnFailure(_ on: Bool) throws {}
        func notificationAuthorization() async -> NotificationAuthorization { await center.authorizationStatus() }
        func requestNotificationAuthorization() async -> NotificationAuthorization {
            XCTFail("绝不允许在手选失败路径主动请求系统通知授权")
            return .notDetermined
        }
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

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppass-picked-notice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeApp(queue: PickedQueue, center: StubNotificationCenter, foregroundActive: Bool = true) -> (AppModel, PickedStubEngine) {
        let fake = FakeBackend.make(.allSafe)
        let engine = PickedStubEngine(queue: queue, center: center)
        let backend = Backend(
            isDemo: true,
            timeline: fake.timeline,
            live: fake.live,
            media: fake.media,
            pairing: fake.pairing,
            engine: engine,
            entitlement: fake.entitlement
        )
        let app = AppModel(backend: backend, isForegroundActive: { foregroundActive })
        app.pickedNoticePresentDelayNs = 0
        return (app, engine)
    }

    private func batch(
        total: Int,
        delivered: Int = 0,
        existing: Int = 0,
        failed: Int = 0,
        interrupted: Bool = false,
        incompleteFileNames: [String] = [],
        notifiedBySystem: Bool = false,
        noticeDismissed: Bool = false
    ) -> PickedBatchSummary {
        PickedBatchSummary(
            total: total,
            delivered: delivered,
            alreadyThere: existing,
            failed: failed,
            interrupted: interrupted,
            incompleteFileNames: incompleteFileNames,
            notifiedBySystem: notifiedBySystem,
            noticeDismissed: noticeDismissed
        )
    }

    // MARK: - HomeProjection 仅保留进行中进度，移除永久失败/中断行

    func test_none_means_no_line() {
        XCTAssertNil(HomeProjection.pickedLine(nil))
    }

    func test_progress_counts_the_one_in_flight() {
        XCTAssertEqual(HomeProjection.pickedLine(batch(total: 5, delivered: 2)), L.f("picked_progress", 3, 5))
    }

    func test_settled_failed_and_interrupted_batches_never_render_permanent_home_line() {
        XCTAssertNil(HomeProjection.pickedLine(batch(total: 3, delivered: 3)))
        XCTAssertNil(HomeProjection.pickedLine(batch(total: 3, delivered: 1, existing: 2)))
        XCTAssertNil(HomeProjection.pickedLine(batch(total: 3, delivered: 2, failed: 1)),
                     "结项失败不再永久残留在首页底部")
        XCTAssertNil(HomeProjection.pickedLine(batch(total: 2, failed: 2)))
        XCTAssertNil(HomeProjection.pickedLine(batch(total: 12, delivered: 9, interrupted: true)),
                     "被杀中断不再永久残留在首页底部")
        XCTAssertNil(HomeProjection.pickedLine(batch(total: 12, delivered: 12, interrupted: true)))
    }

    // MARK: - 后台本地通知 + 点击即清 + 冷启动 pending tap 不丢

    func test_background_authorized_failure_posts_notification_and_tap_dismisses_without_alert() async throws {
        L.apply(.zh)
        defer {
            L.reset()
            ForegroundNotificationPresenter.shared.resetForTesting()
        }

        let dir = try makeTempDir()
        let queue = PickedQueue(directory: dir)
        let center = StubNotificationCenter(auth: .authorized)
        let receipt = queue.addBatchCapturingReceipt([
            (fileName: "/var/tmp/IMG_1001.HEIC", mimeType: "image/heic", payload: DummyPayload()),
            (fileName: "clip_02.mov", mimeType: "video/quicktime", payload: DummyPayload()),
            (fileName: "ok.jpg", mimeType: "image/jpeg", payload: DummyPayload()),
        ])
        queue.mark(try XCTUnwrap(queue.nextOpen()).id, .failed)
        queue.mark(try XCTUnwrap(queue.nextOpen()).id, .failed)
        queue.mark(try XCTUnwrap(queue.nextOpen()).id, .delivered)

        let summary = try XCTUnwrap(queue.summary())
        let posted = await FailureNotifier.notifyPickedIncompleteIfNeeded(
            generation: receipt.batchGeneration,
            summary: summary,
            isForegroundActive: { false },
            notifyEnabled: { true },
            markNotified: { gen in queue.markNotifiedBySystem(ifBatchGeneration: gen) },
            logger: NoopLogger(),
            center: center
        )

        XCTAssertTrue(posted)
        XCTAssertEqual(center.added.count, 1)
        let payload = try XCTUnwrap(center.added.first)
        XCTAssertEqual(payload.identifier, FailureNotifier.pickedIncompleteIdentifier)
        XCTAssertEqual(payload.userInfo[FailureNotifier.pickedIncompleteKindKey], FailureNotifier.pickedIncompleteKindValue)
        XCTAssertTrue(payload.body.contains("IMG_1001.HEIC"))
        XCTAssertTrue(payload.body.contains("clip_02.mov"))
        XCTAssertFalse(payload.body.contains("/var/tmp/"), "通知文案不得暴露路径")
        XCTAssertEqual(queue.summary()?.notifiedBySystem, true)

        // 模拟冷启动时序竞态：点击事件在 AppModel 挂载回调前到达，挂载后必须立即消费
        ForegroundNotificationPresenter.shared.resetForTesting()
        ForegroundNotificationPresenter.shared.handleNotificationTap(
            identifier: payload.identifier,
            userInfo: payload.userInfo
        )

        let (app, engine) = makeApp(queue: queue, center: center, foregroundActive: true)
        ForegroundNotificationPresenter.shared.setOnTap { [weak app] identifier, userInfo in
            app?.handleNotificationTap(identifier: identifier, userInfo: userInfo)
        }

        XCTAssertEqual(engine.dismissCallCount, 1)
        XCTAssertEqual(queue.summary()?.noticeDismissed, true)
        XCTAssertEqual(center.removed, [[FailureNotifier.pickedIncompleteIdentifier]])
        XCTAssertNil(app.notice, "点击通知进 App 首页干净打开，绝不重复弹框")
        app.sceneBecameActive()
        XCTAssertNil(app.notice)
    }

    func test_notified_by_system_direct_app_open_does_not_show_duplicate_alert() throws {
        let dir = try makeTempDir()
        let queue = PickedQueue(directory: dir)
        let center = StubNotificationCenter(auth: .authorized)
        queue.addBatch([(fileName: "a.jpg", mimeType: "image/jpeg", payload: DummyPayload())])
        queue.mark(try XCTUnwrap(queue.nextOpen()).id, .failed)
        XCTAssertTrue(queue.markNotifiedBySystem())

        let (app, _) = makeApp(queue: queue, center: center, foregroundActive: true)
        app.sceneBecameActive()
        XCTAssertNil(app.notice, "系统通知已送达后，用户直接点图标打开 App 不应再弹重复弹窗")
    }

    // MARK: - 未发通知 / 强杀重开 → 一次性原生弹窗 UserNotice + 永不覆盖紧急 notice

    func test_unauthorized_background_failure_shows_one_time_alert_on_foreground_and_persists_dismissal() async throws {
        L.apply(.zh)
        defer { L.reset() }

        let dir = try makeTempDir()
        let queue = PickedQueue(directory: dir)
        let center = StubNotificationCenter(auth: .notDetermined)
        let receipt = queue.addBatchCapturingReceipt([
            (fileName: "f1.heic", mimeType: "image/heic", payload: DummyPayload()),
            (fileName: "f2.heic", mimeType: "image/heic", payload: DummyPayload()),
            (fileName: "f3.heic", mimeType: "image/heic", payload: DummyPayload()),
            (fileName: "f4.heic", mimeType: "image/heic", payload: DummyPayload()),
        ])
        while let next = queue.nextOpen() {
            queue.mark(next.id, .failed)
        }

        let posted = await FailureNotifier.notifyPickedIncompleteIfNeeded(
            generation: receipt.batchGeneration,
            summary: try XCTUnwrap(queue.summary()),
            isForegroundActive: { false },
            notifyEnabled: { true },
            markNotified: { gen in queue.markNotifiedBySystem(ifBatchGeneration: gen) },
            logger: NoopLogger(),
            center: center
        )
        XCTAssertFalse(posted, "未授权时静默跳过通知，绝不申请权限")
        XCTAssertTrue(center.added.isEmpty)
        XCTAssertEqual(queue.summary()?.notifiedBySystem, false)

        // 后台态不弹窗
        let (app, engine) = makeApp(queue: queue, center: center, foregroundActive: false)
        app.refresh()
        XCTAssertNil(app.notice)

        // 回到前台活跃态弹出一次原生弹窗，含脱敏文件名与超出计数
        app.isForegroundActive = { true }
        app.sceneBecameActive()
        let alert = try XCTUnwrap(app.notice)
        XCTAssertEqual(alert.kind, .pickedIncomplete)
        XCTAssertEqual(alert.title, L.s("picked_incomplete_failed_title"))
        XCTAssertTrue(alert.message.contains("f1.heic"))
        XCTAssertTrue(alert.message.contains("f2.heic"))
        XCTAssertTrue(alert.message.contains("f3.heic"))
        XCTAssertFalse(alert.message.contains("f4.heic"))
        XCTAssertTrue(alert.message.contains("4"))

        // 点「知道了」永久清除，重启与刷新不再出现
        app.dismissNotice()
        XCTAssertNil(app.notice)
        XCTAssertEqual(engine.dismissCallCount, 1)
        XCTAssertEqual(queue.summary()?.noticeDismissed, true)

        let relaunchedQueue = PickedQueue(directory: dir)
        let (relaunchedApp, _) = makeApp(queue: relaunchedQueue, center: center, foregroundActive: true)
        relaunchedApp.sceneBecameActive()
        XCTAssertNil(relaunchedApp.notice, "重启后不再重复弹窗")
    }

    func test_force_killed_interrupted_batch_shows_one_time_alert_without_overwriting_urgent_notice() async throws {
        L.apply(.en)
        defer { L.reset() }

        let dir = try makeTempDir()
        let first = PickedQueue(directory: dir)
        first.addBatch([
            (fileName: "sent.jpg", mimeType: "image/jpeg", payload: DummyPayload()),
            (fileName: "cut1.mov", mimeType: "video/quicktime", payload: DummyPayload()),
            (fileName: "cut2.jpg", mimeType: "image/jpeg", payload: DummyPayload()),
        ])
        first.mark(try XCTUnwrap(first.nextOpen()).id, .delivered)

        // 模拟强杀后重开
        let relaunched = PickedQueue(directory: dir)
        let center = StubNotificationCenter(auth: .denied)
        let (app, _) = makeApp(queue: relaunched, center: center, foregroundActive: false)

        // 若已有紧急 notice 在展示，绝不覆盖；等紧急 notice 关闭后再呈现手选中断提示
        let urgent = UserNotice(message: L.s("setting_save_failed"))
        app.notice = urgent
        app.isForegroundActive = { true }
        app.sceneBecameActive()
        XCTAssertEqual(app.notice, urgent, "不得覆盖已有紧急弹窗")

        // 模拟同一关闭事务内连续两次 dismiss（如 button action + Binding.set(false)）：
        // 绝不得同步换上手选弹窗后被第 2 次 dismiss 静默永久吞掉
        app.dismissNotice(id: urgent.id)
        XCTAssertNil(app.notice, "同一关闭事务内先清空旧弹窗，留待下一主线程 turn 呈现手选弹窗")
        app.dismissNotice()
        XCTAssertEqual(relaunched.summary()?.noticeDismissed, false, "重复关闭紧急弹窗绝不得误清手选提醒")

        // 下一主线程 turn 正确呈现手选中断弹窗
        await app.waitForPendingPickedNoticePresentation()
        let pickedAlert = try XCTUnwrap(app.notice)
        XCTAssertEqual(pickedAlert.kind, .pickedIncomplete)
        XCTAssertEqual(pickedAlert.title, L.s("picked_incomplete_interrupted_title"))
        XCTAssertTrue(pickedAlert.message.contains("cut1.mov"))
        XCTAssertTrue(pickedAlert.message.contains("cut2.jpg"))

        // 迟到的旧弹窗 ID dismiss 绝不得误关新的手选弹窗
        app.dismissNotice(id: urgent.id)
        XCTAssertEqual(app.notice, pickedAlert)
        XCTAssertEqual(relaunched.summary()?.noticeDismissed, false)

        // 单次确认新的手选弹窗后永久清除
        app.dismissNotice(id: pickedAlert.id)
        XCTAssertNil(app.notice)
        XCTAssertEqual(relaunched.summary()?.noticeDismissed, true)
    }

    func test_notification_response_ignores_non_default_actions() throws {
        defer { ForegroundNotificationPresenter.shared.resetForTesting() }

        let dir = try makeTempDir()
        let queue = PickedQueue(directory: dir)
        let center = StubNotificationCenter(auth: .authorized)
        queue.addBatch([(fileName: "a.jpg", mimeType: "image/jpeg", payload: DummyPayload())])
        queue.mark(try XCTUnwrap(queue.nextOpen()).id, .failed)
        XCTAssertTrue(queue.markNotifiedBySystem())

        let (app, engine) = makeApp(queue: queue, center: center, foregroundActive: true)
        ForegroundNotificationPresenter.shared.resetForTesting()
        ForegroundNotificationPresenter.shared.setOnTap { [weak app] identifier, userInfo in
            app?.handleNotificationTap(identifier: identifier, userInfo: userInfo)
        }

        let userInfo = [FailureNotifier.pickedIncompleteKindKey: FailureNotifier.pickedIncompleteKindValue]
        ForegroundNotificationPresenter.shared.handleNotificationResponse(
            identifier: FailureNotifier.pickedIncompleteIdentifier,
            actionIdentifier: UNNotificationDismissActionIdentifier,
            userInfo: userInfo
        )
        ForegroundNotificationPresenter.shared.handleNotificationResponse(
            identifier: FailureNotifier.pickedIncompleteIdentifier,
            actionIdentifier: "com.ppass.customAction",
            userInfo: userInfo
        )
        XCTAssertEqual(engine.dismissCallCount, 0, "非默认点击动作不得误标已读")
        XCTAssertEqual(queue.summary()?.noticeDismissed, false)

        ForegroundNotificationPresenter.shared.handleNotificationResponse(
            identifier: FailureNotifier.pickedIncompleteIdentifier,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: userInfo
        )
        XCTAssertEqual(engine.dismissCallCount, 1)
        XCTAssertEqual(queue.summary()?.noticeDismissed, true)
    }

    func test_root_view_binding_precaptures_notice_id_and_never_dismisses_newer_picked_alert() async throws {
        L.apply(.en)
        defer { L.reset() }

        let dir = try makeTempDir()
        let first = PickedQueue(directory: dir)
        first.addBatch([
            (fileName: "cut1.mov", mimeType: "video/quicktime", payload: DummyPayload()),
        ])
        let relaunched = PickedQueue(directory: dir)
        let center = StubNotificationCenter(auth: .denied)
        let (app, _) = makeApp(queue: relaunched, center: center, foregroundActive: false)

        // notice == nil 时构建的 Binding 触发 set(false) 不得穿透清除后续弹窗
        let nilBinding = RootView.noticePresentedBinding(for: app)

        let urgent = UserNotice(message: L.s("setting_save_failed"))
        app.notice = urgent
        let staleUrgentBinding = RootView.noticePresentedBinding(for: app)
        app.isForegroundActive = { true }
        app.sceneBecameActive()
        XCTAssertEqual(app.notice, urgent)

        // 关闭紧急弹窗，进入下一主线程 turn 切为 .pickedIncomplete
        app.dismissNotice(id: urgent.id)
        await app.waitForPendingPickedNoticePresentation()
        let pickedAlert = try XCTUnwrap(app.notice)
        XCTAssertEqual(pickedAlert.kind, .pickedIncomplete)

        // 迟到的旧弹窗 Binding set(false) 与 nil Binding set(false) 绝不得清除新 .pickedIncomplete
        staleUrgentBinding.wrappedValue = false
        nilBinding.wrappedValue = false
        XCTAssertEqual(app.notice, pickedAlert, "预捕获旧 ID 的 Binding 迟到触发 set(false) 不得清除新的手选弹窗")
        XCTAssertEqual(relaunched.summary()?.noticeDismissed, false)

        // 针对新 .pickedIncomplete 构建的 Binding 关闭后才永久清除
        let activePickedBinding = RootView.noticePresentedBinding(for: app)
        activePickedBinding.wrappedValue = false
        XCTAssertNil(app.notice)
        XCTAssertEqual(relaunched.summary()?.noticeDismissed, true)
    }

    private final class CancelableWaitGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var cancelled = false
        private var recordedDelayNs: UInt64?
        private var continuation: CheckedContinuation<Void, Error>?
        private var enteredWaiter: CheckedContinuation<Void, Never>?

        var wasCancelled: Bool { lock.withLock { cancelled } }
        var delayNs: UInt64? { lock.withLock { recordedDelayNs } }

        func waitForEntry() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if entered {
                    lock.unlock()
                    c.resume()
                    return
                }
                enteredWaiter = c
                lock.unlock()
            }
        }

        func sleep(_ ns: UInt64) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    lock.lock()
                    entered = true
                    recordedDelayNs = ns
                    let waiter = enteredWaiter
                    enteredWaiter = nil
                    if Task.isCancelled {
                        cancelled = true
                        lock.unlock()
                        waiter?.resume()
                        c.resume(throwing: CancellationError())
                        return
                    }
                    continuation = c
                    lock.unlock()
                    waiter?.resume()
                }
            } onCancel: {
                lock.lock()
                cancelled = true
                let c = continuation
                continuation = nil
                lock.unlock()
                c?.resume(throwing: CancellationError())
            }
        }
    }

    func test_pending_picked_notice_delay_is_cancelled_by_dismiss_disconnect_and_start_over() async throws {
        L.apply(.en)
        defer { L.reset() }

        let scenarios: [(String, @MainActor (AppModel) async -> Void)] = [
            ("dismissPickedNotice", { app in app.dismissPickedNotice() }),
            ("disconnect", { app in await app.disconnect() }),
            ("startOver", { app in app.startOver() }),
        ]

        for (label, cancelAction) in scenarios {
            let dir = try makeTempDir()
            let first = PickedQueue(directory: dir)
            first.addBatch([(fileName: "pending.mov", mimeType: "video/quicktime", payload: DummyPayload())])
            let relaunched = PickedQueue(directory: dir)
            let center = StubNotificationCenter(auth: .denied)
            let fake = FakeBackend.make(.allSafe)
            let engine = PickedStubEngine(queue: relaunched, center: center)
            let backend = Backend(
                isDemo: true,
                timeline: fake.timeline,
                live: fake.live,
                media: fake.media,
                pairing: fake.pairing,
                engine: engine,
                entitlement: fake.entitlement
            )
            let app = AppModel(backend: backend, isForegroundActive: { false })
            XCTAssertEqual(app.pickedNoticePresentDelayNs, 300_000_000, "生产默认延迟应为 300ms")

            let gate = CancelableWaitGate()
            app.pickedNoticeSleep = { ns in try await gate.sleep(ns) }

            let urgent = UserNotice(message: L.s("setting_save_failed"))
            app.notice = urgent
            app.isForegroundActive = { true }
            app.sceneBecameActive()
            app.dismissNotice(id: urgent.id)

            await gate.waitForEntry()
            XCTAssertEqual(gate.delayNs, 300_000_000, "\(label): 应传入 300ms 延迟")
            XCTAssertNil(app.notice, "\(label): 延迟等待期间不应提前弹出")

            await cancelAction(app)
            await app.waitForPendingPickedNoticePresentation()
            XCTAssertTrue(gate.wasCancelled, "\(label): 应取消挂起的手选弹窗延迟任务")
            XCTAssertNil(app.notice, "\(label): 取消后绝不得再弹出手选提醒")
        }
    }

    func test_picked_incomplete_copy_covers_all_four_languages_and_fallback() {
        let suiteName = "PickedLineTests.i18n.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            L.reset()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let failedWithNames = batch(total: 5, delivered: 1, failed: 4, incompleteFileNames: ["a.jpg", "b.mov", "c.heic"])
        let interruptedNoNames = batch(total: 6, delivered: 4, interrupted: true)

        for lang in [AppLanguage.zh, .en, .de, .ja] {
            L.apply(lang, defaults: defaults)
            let failedCopy = FailureNotifier.pickedIncompleteCopy(for: failedWithNames)
            XCTAssertFalse(failedCopy.title.isEmpty)
            XCTAssertTrue(failedCopy.body.contains("a.jpg"))
            XCTAssertTrue(failedCopy.body.contains("b.mov"))
            XCTAssertTrue(failedCopy.body.contains("c.heic"))

            let interruptedCopy = FailureNotifier.pickedIncompleteCopy(for: interruptedNoNames)
            XCTAssertFalse(interruptedCopy.title.isEmpty)
            XCTAssertTrue(interruptedCopy.body.contains("6"))
            XCTAssertTrue(interruptedCopy.body.contains("2"))
        }
    }
}
