// 桌面连接层发出的 QUIC 应用关闭码（唯一定义在 `crates/proto/src/close_codes.rs`，快照契约由测试校对）。
// 关闭帧在 TLS 握手之后经身份认证发出；仅当关闭方为当前配对桌面且关闭码属未配对时才触发被拒即清理，其余按连不上处理。
import Foundation

public enum DesktopCloseCodes {
    /// 接受连接时因为「没有配对记录、也不在配对窗口内」被拒。
    public static let notPaired: UInt64 = 401
    /// 已有连接因为这台设备的配对记录被删除而被关。
    public static let unpaired: UInt64 = 410

    /// 注册表：(关闭码, 线上原因串)，顺序与快照一致。
    public static let registry: [(code: UInt64, reason: String)] = [(notPaired, "not_paired"), (unpaired, "unpaired")]

    /// 这个关闭码是不是「未配对」。
    public static func meansNotPaired(_ code: UInt64) -> Bool { code == notPaired || code == unpaired }
}

/// 控制面调用因为连接被对端用应用关闭码关掉而失败（FFI `FfiError.PeerClosed` 的核心层镜像）。
public struct PeerClosedConnection: Error, Equatable, Sendable {
    /// 关闭帧的来源（64 位 hex，FFI 取自连接的认证对端）。
    public let nodeId: String
    public let code: UInt64

    public init(nodeId: String, code: UInt64) {
        self.nodeId = nodeId
        self.code = code
    }
}

/// 关闭帧 → 「未配对」。只有关闭方 == 本地配对记录里的 daemonNodeId、且关闭码属于「未配对」才返回
/// [DesktopRejected]（`not_paired`，走与应答同一条被拒路径）；否则 nil（调用方保持原错误，按「连不上」处理）。
public func desktopRejection(forClose closed: PeerClosedConnection, recordedDaemonNodeId: String?, method: String) -> DesktopRejected? {
    guard DesktopCloseCodes.meansNotPaired(closed.code) else { return nil }
    guard let recorded = recordedDaemonNodeId, !recorded.isBlank,
          closed.nodeId.lowercased() == recorded.lowercased() else { return nil }
    return DesktopRejected(reason: .registered(.notPaired), method: method)
}

/// 监听客户端上任意连接被对端以应用关闭码关闭；若关闭方为当前配对桌面且码属未配对，记入 [loss] 并返回 true。
@discardableResult
public func recordDesktopClose(_ closed: PeerClosedConnection, recordedDaemonNodeId: String?, pairingId: String?,
                               loss: PairingLoss) -> Bool {
    guard let pairingId,
          let rejected = desktopRejection(forClose: closed, recordedDaemonNodeId: recordedDaemonNodeId, method: "connection")
    else { return false }
    loss.record(pairingId: pairingId, failure: rejected)
    return true
}
