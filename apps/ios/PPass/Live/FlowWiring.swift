import Foundation
import PPassCore

enum FlowWiring {
    /// hello 宣布的配对代号与本地不一致时按被拒清理，不写回新代号（防止越权认下未配对关系）。
    static func pairingIdAdvertised(loss: PairingLoss, currentPairingId: @escaping @Sendable () -> String?) -> @Sendable (String) -> Void {
        { _ in
            if let local = currentPairingId() { loss.markLost(pairingId: local) }
        }
    }

    /// 脱离引擎生命周期异步冲刷审计 outbox，避免网络操作阻塞取消或占用后台执行窗口。
    static func afterCycle(dispatcher: AuditOutboxDispatcher) -> @Sendable () async -> Void {
        { Task.detached { await dispatcher.flush() } }
    }

    static func auditDesktop(store: PairingStore, desktop: FlowDesktop) -> @Sendable () -> FlowDesktop? {
        { store.load() == nil ? nil : desktop }
    }
}
