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

/// scenePhase 映射为执行窗口：前台可跑，退后台申请收尾时间，到期收回租约。
@MainActor
final class LiveLifecycle {
    private let backend: LiveBackend
    private var finishing: UIBackgroundTaskIdentifier = .invalid
    /// 控制中心、权限弹窗等只会触发 .inactive → .active，不算回到前台，不重跑前台补捞与心跳。
    private var inForeground = false

    init(backend: LiveBackend) {
        self.backend = backend
        backend.continuedBackup.setOnWindowOpened { [weak self] in
            Task { @MainActor [weak self] in
                self?.endFinishing(expired: false)
            }
        }
    }

    func scenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            guard !inForeground else {
                backend.logger.log("scene: active again without leaving the foreground (inactive → active); no catch-up")
                return
            }
            inForeground = true
            LaunchOriginRecorder.shared.foregroundReached(logger: backend.logger)
            endFinishing(expired: false)
            backend.continuedBackup.cancelPending(reason: "foreground_active")
            backend.setActive(true)
        case .background:
            inForeground = false
            // BGContinuedProcessingTask 必须由当前仍在活跃前台的用户显式动作提交（iPhoneOS26.5 SDK
            // BGTaskRequest.h:155-158 / BGTask.h:121）。进入 .background 时 App 已离开前台，
            // 绝不沿用过期前台标志补提，也绝不为非用户主动发起的自动备份轮次提交持续任务；
            // 切后台后的在飞收尾与自动轮次统一交由下方 beginBackgroundTask 30 秒宽限期及 BGProcessingTask/nightly 承接。
            backend.setActive(false)
            backend.scheduler.ensureShortScheduled()
            // 持续后台任务已开启时不再叠加冗余的 30 秒宽限期，确保灵动岛点停止能立即收口。
            guard !backend.window.hasContinuedTask, finishing == .invalid else { return }
            backend.window.setFinishingTime(true)
            // 到期前必须同步关窗口并结束后台任务，否则进程会被系统杀掉。
            finishing = UIApplication.shared.beginBackgroundTask(withName: "ppass.finish") { [weak self] in
                MainActor.assumeIsolated { self?.endFinishing(expired: true) }
            }
        default:
            break
        }
    }

    private func endFinishing(expired: Bool) {
        guard finishing != .invalid else { return }
        backend.window.setFinishingTime(false)
        if expired {
            // 只关宽限期自己；停不停由引擎按此刻的租约定（前台 / 长任务 / 短任务还开着就不停这一轮）。
            let engine = backend.engine, window = backend.window
            Task { await BackgroundRun.expireFinishingTime(engine: engine, window: window) }
        }
        UIApplication.shared.endBackgroundTask(finishing)
        finishing = .invalid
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
