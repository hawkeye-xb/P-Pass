import Foundation

/// 一次网络路径更新，对引擎的含义。
public enum NetworkPathAction: Equatable, Sendable {
    /// 此刻无任何可用网络 → `FlowEngine.onNetworkLost()`。
    case lost
    /// 路径仍在（接口或昂贵度变化）→ `FlowEngine.onNetworkChanged()`。
    case changed
}

/// 将 `NWPathMonitor` 整条路径状态映射为引擎动作，并用「可用性 + 昂贵度 + 接口名」签名去重（Network.framework 不暴露网络 id / SSID）。
public struct NetworkPathTracker: Sendable {
    public struct Update: Equatable, Sendable {
        /// 引擎动作；首次回调与签名没变的重复回调为 nil（首次：启动由 `LiveBackend.start` 管，这里再触发一次就是重复）。
        public let action: NetworkPathAction?
        /// 从不可用变回可用（首次回调不算）。
        public let recovered: Bool
    }

    private var satisfied: Bool?
    private var signature: String?
    public init() {}

    public mutating func update(satisfied now: Bool, signature sig: String) -> Update {
        let before = satisfied
        let sameAsLast = sig == signature
        satisfied = now
        signature = sig
        guard let before else { return Update(action: nil, recovered: false) }
        if sameAsLast { return Update(action: nil, recovered: false) }
        return Update(action: now ? .changed : .lost, recovered: !before && now)
    }
}

/// 路径更新副作用顺序：先让 provider 重探路径，再通知引擎（首次回调不处理）。
public func dispatchNetworkPath(
    _ update: NetworkPathTracker.Update,
    providerNetworkChange: () -> Void,
    engineLost: () async -> Void,
    engineChanged: () async -> Void
) async {
    guard let action = update.action else { return }
    providerNetworkChange()
    switch action {
    case .lost: await engineLost()
    case .changed: await engineChanged()
    }
}
