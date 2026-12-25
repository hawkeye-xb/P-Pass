import Foundation
import PPassCore
import SwiftUI
import UIKit

/// 生产环境 `UIApplication.shared.isIdleTimerDisabled` 单点写入适配器。
@MainActor
final class UIApplicationIdleTimerController: IdleTimerControlling {
    func setIdleTimerDisabled(_ disabled: Bool) {
        UIApplication.shared.isIdleTimerDisabled = disabled
    }
}

/// iOS 前台活跃传输防自动熄屏单一 `@MainActor` 协调器：
/// - 冷启动初始化即显式归零为 `false`；
/// - 汇总场景激活态（覆盖 `.inactive -> .active` 弹框恢复与多 Scene 切换）、引擎工作态、低电量模式与充电状态；
/// - 全部写入收敛到唯一 `applyCurrentState()` 并按布尔翻转输出脱敏审计日志。
@MainActor
final class IdleTimerCoordinator {
    private let port: any IdleTimerControlling
    private let isForegroundActiveProvider: @MainActor () -> Bool
    private let isLowPowerModeProvider: @MainActor () -> Bool
    private let isPluggedInProvider: @MainActor () -> Bool
    private let notificationCenter: NotificationCenter
    private let logger: CoreLogger

    private var input: IdleTimerInput
    private var currentDisabled = false
    private var lastEngineSequence: UInt64 = 0
    private var observers: [NSObjectProtocol] = []

    var isIdleTimerDisabled: Bool { currentDisabled }
    var currentInput: IdleTimerInput { input }

    init(
        port: (any IdleTimerControlling)? = nil,
        policy: ForegroundKeepAwakePolicy = .activeTransferExceptLowPower,
        isForegroundActiveProvider: @escaping @MainActor () -> Bool = { LiveBackend.isSystemForegroundActive() },
        isLowPowerModeProvider: @escaping @MainActor () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
        isPluggedInProvider: @escaping @MainActor () -> Bool = {
            let state = UIDevice.current.batteryState
            return state == .charging || state == .full
        },
        notificationCenter: NotificationCenter = .default,
        subscribeSystemNotifications: Bool = true,
        logger: CoreLogger = NoopLogger()
    ) {
        let resolvedPort = port ?? UIApplicationIdleTimerController()
        self.port = resolvedPort
        self.isForegroundActiveProvider = isForegroundActiveProvider
        self.isLowPowerModeProvider = isLowPowerModeProvider
        self.isPluggedInProvider = isPluggedInProvider
        self.notificationCenter = notificationCenter
        self.logger = logger
        self.input = IdleTimerInput(
            isSystemForegroundActive: false,
            engineState: .idle,
            hasActiveTransferWork: false,
            isLowPowerMode: isLowPowerModeProvider(),
            isPluggedIn: isPluggedInProvider(),
            initiatedByExplicitUserAction: false,
            policy: policy
        )
        // 冷启动初值必为 false，绝不依赖进程初始遗留态。
        resolvedPort.setIdleTimerDisabled(false)
        if subscribeSystemNotifications {
            installObservers()
        }
    }

    deinit {
        for token in observers {
            notificationCenter.removeObserver(token)
        }
    }

    private func installObservers() {
        let sceneNames: [Notification.Name] = [
            UIScene.didActivateNotification,
            UIScene.willDeactivateNotification,
            UIScene.didEnterBackgroundNotification,
            UIApplication.didBecomeActiveNotification,
            UIApplication.willResignActiveNotification,
        ]
        for name in sceneNames {
            let token = notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshSceneActivation()
                }
            }
            observers.append(token)
        }
        let powerToken = notificationCenter.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPowerAndBatteryState()
            }
        }
        observers.append(powerToken)
        let batteryToken = notificationCenter.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPowerAndBatteryState()
            }
        }
        observers.append(batteryToken)
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            input.isSystemForegroundActive = isForegroundActiveProvider()
        case .inactive, .background:
            input.isSystemForegroundActive = false
        @unknown default:
            input.isSystemForegroundActive = false
        }
        refreshPowerAndBatteryState()
    }

    func refreshSceneActivation() {
        input.isSystemForegroundActive = isForegroundActiveProvider()
        applyCurrentState()
    }

    func updateSceneStates(applicationState: UIApplication.State, sceneStates: [UIScene.ActivationState]) {
        input.isSystemForegroundActive = LiveBackend.isSystemForegroundActive(
            applicationState: applicationState,
            sceneStates: sceneStates
        )
        applyCurrentState()
    }

    func refreshPowerAndBatteryState() {
        input.isLowPowerMode = isLowPowerModeProvider()
        input.isPluggedIn = isPluggedInProvider()
        applyCurrentState()
    }

    func updateEngine(
        view: EngineView,
        hasOpenPicked: Bool,
        initiatedByExplicitUserAction: Bool = false,
        sequence: UInt64? = nil
    ) {
        if let sequence {
            guard sequence >= lastEngineSequence else { return }
            lastEngineSequence = sequence
        }
        input.engineState = view.state
        input.hasActiveTransferWork = IdleTimerInput.hasActiveTransferWork(view: view, hasOpenPicked: hasOpenPicked)
        input.initiatedByExplicitUserAction = initiatedByExplicitUserAction
        applyCurrentState()
    }

    func setPolicy(_ policy: ForegroundKeepAwakePolicy) {
        input.policy = policy
        applyCurrentState()
    }

    private func applyCurrentState() {
        let next = IdleTimerReducer.shouldDisableIdleTimer(input)
        guard next != currentDisabled else { return }
        currentDisabled = next
        port.setIdleTimerDisabled(next)
        logger.log("idle-timer: disabled=\(next) reason=\(IdleTimerReducer.auditReason(for: input))")
    }
}
