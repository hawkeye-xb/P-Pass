import PPassBackgroundTasks
import PPassCore
import SwiftUI
import UIKit

@main
struct PPassApp: App {
    @Environment(\.scenePhase) private var scenePhase
    /// 在 App init 里建：后台任务的 handler 必须在启动完成前注册（AppBoot.init 里注册）。
    private let boot = AppBoot()

    init() {
        L.apply(AppLanguageStore().load())
        PPAppearance.install()
        ForegroundNotificationPresenter.install() // 前台发出的通知也要展示，须在启动早期设代理
    }

    var body: some Scene {
        WindowGroup {
            BootView(boot: boot)
                // 系统默认 tint 是蓝色，根上统一换成品牌 accent
                .tint(PPColor.ink)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { boot.retryIfWaitingForUnlock() }
            guard case .ready(let model, let live) = boot.state else { return }
            live?.scenePhase(phase)
            if phase == .active { model.sceneBecameActive() }
        }
    }
}

private struct BootView: View {
    @ObservedObject var boot: AppBoot

    var body: some View {
        switch boot.state {
        case .ready(let model, _): RootView().environmentObject(model)
        case .waitingForUnlock: PPColor.paper.ignoresSafeArea()
        case .identityUnavailable(_, let resetFailed):
            IdentityUnavailableView(resetFailed: resetFailed,
                                    onRetry: { boot.retry() }, onReset: { boot.resetIdentityAndRetry() })
        case .failed(let message): StartupFailureView(message: message)
        }
    }
}

/// 装配端口实现：真实现起不来时按锁屏等待 / 钥匙串故障拒启 / 错误页如实暴露，不悄悄退回演示数据。
@MainActor
final class AppBoot: ObservableObject {
    enum State {
        case ready(AppModel, LiveLifecycle?)
        case waitingForUnlock
        case identityUnavailable(String, resetFailed: Bool)
        case failed(String)
    }

    @Published private(set) var state: State = .waitingForUnlock
    private let target = BackgroundTargetBox()
    private let logger = OSLogger()
    private var unlockObserver: NSObjectProtocol?

    init() {
        if Self.useDemo {
            state = .ready(AppModel(backend: FakeBackend.make()), nil)
            return
        }
        AppLog.logLaunch()
        #if DEBUG
        OriginalLocalityProbe.logTestFilesAtLaunch()
        if DebugLaunchInput.e2eReset {
            do { E2EReset.wipe(root: try LiveBackend.resolveRoot(logger: logger), identity: KeychainIdentityStore(), logger: logger) } catch {
                logger.log("boot: DEBUG E2E reset could not resolve the storage root: \(error)")
            }
        }
        // 仅 DEBUG：只删钥匙串身份保留存储根，模拟「备份恢复到新机 / 钥匙串被清」
        if DebugLaunchInput.dropIdentity {
            do { try KeychainIdentityStore().delete(); logger.log("boot: DEBUG dropped the identity key") } catch {
                logger.log("boot: DEBUG drop identity failed: \(error)")
            }
        }
        #endif
        // 不等 App 起来就注册：系统按 identifier 拉起进程而 handler 没注册会崩；没起来时 handler 直接交还系统。
        let target = self.target
        PPassBackgroundTasks.register(logger: logger, target: { target.get() })
        unlockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.retryIfWaitingForUnlock() }
        }
        state = build()
    }

    /// 开机首次解锁后补试启动（预热挂起时可能收不到系统通知，回前台时兜底）。
    func retryIfWaitingForUnlock() {
        guard case .waitingForUnlock = state else { return }
        logger.log("boot: protected data available, starting again")
        state = build()
    }

    func retry() { state = build() }

    /// 换新私钥、清本地配对后重起（回到未配对扫码）。
    func resetIdentityAndRetry() {
        do {
            try LiveBackend.resetIdentity()
            state = build()
        } catch {
            logger.log("boot: identity reset failed: \(error)")
            state = .identityUnavailable(String(describing: error), resetFailed: true)
        }
    }

    private func build() -> State {
        do {
            let live = try LiveBackend(identityStore: Self.identityStore)
            #if DEBUG
            logger.log("identity: debug fingerprint \(live.identityFingerprint)")
            #endif
            LiveTimeline.clearShareDir() // 上次崩溃留下的原图残留
            SavedToGalleryStore.removeLegacyDefaults() // 清理旧版 UserDefaults 去重记录
            BatteryState.shared.start()
            let model = AppModel(backend: live.ports())
            ForegroundNotificationPresenter.shared.setOnTap { [weak model] identifier, userInfo in
                model?.handleNotificationTap(identifier: identifier, userInfo: userInfo)
            }
            live.start()
            target.set(live.backgroundTarget())
            #if DEBUG
            if E2EDriver.requested { E2EDriver.run(model: model) }
            #endif
            return .ready(model, LiveLifecycle(backend: live))
        } catch IdentityStoreError.locked {
            logger.log("boot: keychain locked (device not unlocked since restart); waiting")
            return .waitingForUnlock
        } catch let error as IdentityStoreError {
            logger.log("boot: identity unavailable: \(error)")
            return .identityUnavailable(String(describing: error), resetFailed: false)
        } catch {
            return .failed(String(describing: error))
        }
    }

    private static var identityStore: IdentitySecretStore {
        #if DEBUG
        if DebugLaunchInput.identityFail { return FailingIdentityStore() }
        #endif
        return KeychainIdentityStore()
    }

    static var useDemo: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil { return true }
        if DebugLaunchInput.scenario != nil { return true }
        return false
    }
}

#if DEBUG
private struct FailingIdentityStore: IdentitySecretStore {
    func read() throws -> Data? { throw IdentityStoreError.failed(op: "read", status: -25291) }
    func write(_ key: Data) throws { throw IdentityStoreError.failed(op: "write", status: -25291) }
    func delete() throws { throw IdentityStoreError.failed(op: "delete", status: -25291) }
}
#endif

/// 后台任务 handler 与 AppBoot 之间的那一格：App 起来之前是 nil。
final class BackgroundTargetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: BackgroundTarget?

    func get() -> BackgroundTarget? {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ target: BackgroundTarget) {
        lock.lock(); value = target; lock.unlock()
    }
}

/// 收尾短宽限期（`beginBackgroundTask`）协调器：
/// - 先拿到有效 `id != .invalid` 并登记单调 `finishingGeneration` 后才打开 `window.setFinishingTime(true)`；
/// - `.invalid` 时保持 `finishingTime == false` 且绝不调 `endBackgroundTask(.invalid)`；
/// - 到期回调与异步派发的 `onWindowOpened` 回调均受 `finishingGeneration` 代次约束，迟到回调绝不误关新宽限期。
@MainActor
final class FinishingTaskCoordinator {
    typealias BeginTask = @MainActor (_ name: String, _ expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    typealias EndTask = @MainActor (UIBackgroundTaskIdentifier) -> Void

    private let beginBackgroundTask: BeginTask
    private let endBackgroundTask: EndTask
    private let setFinishingTime: @MainActor (Bool) -> Void
    private let hasContinuedTask: @MainActor () -> Bool
    private let onExpireFinishingTime: @MainActor () -> Void

    private let snapshotLock = NSLock()
    private nonisolated(unsafe) var activeGenerationSnapshotValue: UInt64?

    private var activeTaskId: UIBackgroundTaskIdentifier = .invalid
    private var generation: UInt64 = 0

    var currentGeneration: UInt64 { generation }
    var isActive: Bool { activeTaskId != .invalid }

    init(
        beginBackgroundTask: @escaping BeginTask = { name, handler in
            UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: handler)
        },
        endBackgroundTask: @escaping EndTask = { UIApplication.shared.endBackgroundTask($0) },
        setFinishingTime: @escaping @MainActor (Bool) -> Void,
        hasContinuedTask: @escaping @MainActor () -> Bool,
        onExpireFinishingTime: @escaping @MainActor () -> Void
    ) {
        self.beginBackgroundTask = beginBackgroundTask
        self.endBackgroundTask = endBackgroundTask
        self.setFinishingTime = setFinishingTime
        self.hasContinuedTask = hasContinuedTask
        self.onExpireFinishingTime = onExpireFinishingTime
    }

    /// 线程安全地读取当前活跃宽限期代次（供任意线程的 `setOnWindowOpened` 在派发前捕获，防止迟到异步回调误关后续新宽限期）。
    nonisolated func snapshotActiveGeneration() -> UInt64? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return activeGenerationSnapshotValue
    }

    private func setActiveGenerationSnapshot(_ value: UInt64?) {
        snapshotLock.lock()
        activeGenerationSnapshotValue = value
        snapshotLock.unlock()
    }

    /// 申请 UIKit 短宽限期；已有持续任务、已持有效句柄或系统返回 `.invalid` 时均返回 `nil` 且不开启 `finishingTime`。
    @discardableResult
    func beginIfNeeded(name: String = "ppass.finish") -> UInt64? {
        guard !hasContinuedTask(), activeTaskId == .invalid else { return nil }
        let candidateGeneration: UInt64 = (generation &+ 1 == 0) ? 1 : (generation &+ 1)
        var expiredSynchronously = false
        let id = beginBackgroundTask(name) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.activeTaskId == .invalid && self.generation != candidateGeneration {
                    expiredSynchronously = true
                    return
                }
                self.end(generation: candidateGeneration, expired: true)
            }
        }
        guard id != .invalid else {
            return nil
        }
        generation = candidateGeneration
        activeTaskId = id
        setActiveGenerationSnapshot(candidateGeneration)
        setFinishingTime(true)
        if expiredSynchronously {
            end(generation: candidateGeneration, expired: true)
            return nil
        }
        return candidateGeneration
    }

    /// 仅当代次匹配（或未指定代次）且当前存在有效句柄时关闭 `finishingTime` 并恰好调用一次 `endBackgroundTask`。
    func end(generation expectedGeneration: UInt64? = nil, expired: Bool) {
        if let expectedGeneration, expectedGeneration != generation {
            return
        }
        guard activeTaskId != .invalid else { return }
        let idToEnd = activeTaskId
        activeTaskId = .invalid
        setActiveGenerationSnapshot(nil)
        setFinishingTime(false)
        if expired {
            onExpireFinishingTime()
        }
        endBackgroundTask(idToEnd)
    }

    /// 处理异步派发的「持续后台任务窗口已打开」收尾回调：仅关闭派发时刻捕获到的同一代次宽限期。
    func handleContinuedWindowOpened(capturedGeneration: UInt64?) {
        guard let capturedGeneration else { return }
        end(generation: capturedGeneration, expired: false)
    }
}

/// scenePhase 映射为执行窗口：前台可跑，退后台申请收尾时间，到期收回租约。
@MainActor
final class LiveLifecycle {
    private let backend: LiveBackend?
    let finishingCoordinator: FinishingTaskCoordinator
    private let onAppWillTerminateContinued: () -> Void
    private let notificationCenter: NotificationCenter
    private nonisolated(unsafe) var willTerminateObserver: NSObjectProtocol?
    /// 控制中心、权限弹窗等只会触发 .inactive → .active，不算回到前台，仅用于防重复前台补捞与心跳（不屏蔽防熄屏归约）。
    private var inForeground = false

    convenience init(
        backend: LiveBackend,
        notificationCenter: NotificationCenter = .default
    ) {
        let finishing = FinishingTaskCoordinator(
            setFinishingTime: { backend.window.setFinishingTime($0) },
            hasContinuedTask: { backend.window.hasContinuedTask },
            onExpireFinishingTime: {
                let engine = backend.engine, window = backend.window
                Task { await BackgroundRun.expireFinishingTime(engine: engine, window: window) }
            }
        )
        self.init(
            backend: backend,
            finishingCoordinator: finishing,
            onAppWillTerminateContinued: { backend.continuedBackup.handleAppWillTerminate() },
            notificationCenter: notificationCenter
        )
        backend.continuedBackup.setOnWindowOpened {
            let capturedGeneration = finishing.snapshotActiveGeneration()
            Task { @MainActor in
                finishing.handleContinuedWindowOpened(capturedGeneration: capturedGeneration)
            }
        }
    }

    init(
        backend: LiveBackend? = nil,
        finishingCoordinator: FinishingTaskCoordinator,
        onAppWillTerminateContinued: @escaping () -> Void,
        notificationCenter: NotificationCenter = .default
    ) {
        self.backend = backend
        self.finishingCoordinator = finishingCoordinator
        self.onAppWillTerminateContinued = onAppWillTerminateContinued
        self.notificationCenter = notificationCenter
        self.willTerminateObserver = notificationCenter.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleAppWillTerminate()
            }
        }
    }

    deinit {
        if let observer = willTerminateObserver {
            notificationCenter.removeObserver(observer)
        }
    }

    /// 进程即将终止（如活跃传输时被用户上滑关闭）：在主线程同步收口持续后台任务与短宽限期，不经异步 Task 延迟。
    func handleAppWillTerminate() {
        onAppWillTerminateContinued()
        finishingCoordinator.end(expired: false)
    }

    func scenePhase(_ phase: ScenePhase) {
        guard let backend else { return }
        // 防熄屏归约必须覆盖全部场景切换（含 .inactive -> .active 弹框恢复与 .inactive 立即释放），绝不受 inForeground 早退拦截。
        backend.idleTimerCoordinator.handleScenePhase(phase)
        switch phase {
        case .active:
            guard !inForeground else {
                backend.logger.log("scene: active again without leaving the foreground (inactive → active); no catch-up")
                return
            }
            inForeground = true
            LaunchOriginRecorder.shared.foregroundReached(logger: backend.logger)
            finishingCoordinator.end(expired: false)
            backend.continuedBackup.cancelStalePendingOnForeground(reason: "foreground_active")
            backend.setActive(true)
        case .inactive:
            break
        case .background:
            inForeground = false
            // BGContinuedProcessingTask 必须由当前仍在活跃前台的用户显式动作提交（iPhoneOS26.5 SDK
            // BGTaskRequest.h:155-158 / BGTask.h:121）。进入 .background 时 App 已离开前台，
            // 绝不沿用过期前台标志补提，也绝不为非用户主动发起的自动备份轮次提交持续任务；
            // 切后台后的在飞收尾与自动轮次统一交由下方 beginBackgroundTask 系统可变短宽限期及 BGProcessingTask/nightly 承接。
            backend.setActive(false)
            backend.scheduler.ensureShortScheduled()
            // 持续后台任务已开启时不再叠加冗余短宽限期，确保灵动岛点停止能立即收口。
            _ = finishingCoordinator.beginIfNeeded(name: "ppass.finish")
        @unknown default:
            break
        }
    }
}

struct StartupFailureView: View {
    let message: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(PPColor.act)
                Text(L.s("state_trouble")).font(PPFont.largeTitle).foregroundStyle(PPColor.act)
                Text(L.s("run_failed")).font(PPFont.body).foregroundStyle(PPColor.ink60)
                Text(message).font(PPFont.monoSmall).foregroundStyle(PPColor.ink40).textSelection(.enabled)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(PPColor.paper.ignoresSafeArea())
    }
}

/// 钥匙串读写失败页：不静默换身份，技术原因只进日志不上屏。
struct IdentityUnavailableView: View {
    let resetFailed: Bool
    let onRetry: () -> Void
    let onReset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            Text(L.s("identity_unavailable_title")).font(PPFont.title2).foregroundStyle(PPColor.ink)
            Text(L.s(resetFailed ? "identity_reset_failed_body" : "identity_unavailable_body"))
                .font(PPFont.body).foregroundStyle(PPColor.ink60).padding(.top, 14)
            PPButton(title: L.s("identity_unavailable_retry"), action: onRetry).padding(.top, 36)
            PPButton(title: L.s("identity_unavailable_reset"), kind: .quiet, height: 58, fontSize: 18, action: onReset).padding(.top, 12)
            Text(L.s("identity_unavailable_reset_hint")).font(PPFont.sans(14)).foregroundStyle(PPColor.ink40)
                .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 10)
            Spacer(minLength: 0)
        }
        .padding(34)
        .background(PPColor.paper.ignoresSafeArea())
    }
}
