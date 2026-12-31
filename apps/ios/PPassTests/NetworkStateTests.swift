import XCTest
@testable import PPass
@testable import PPassCore

final class NetworkStateTests: XCTestCase {
    final class FakeSource: NetworkPathSource, @unchecked Sendable {
        var handler: (@Sendable (NetworkPathSnapshot) -> Void)?
        func start(_ handler: @escaping @Sendable (NetworkPathSnapshot) -> Void) { self.handler = handler }
        func emit(
            satisfied: Bool,
            expensive: Bool,
            constrained: Bool = false,
            supportsIPv4: Bool = true,
            supportsIPv6: Bool = false,
            interfaces: [String] = ["en0"],
            gateways: [String] = []
        ) {
            handler?(NetworkPathSnapshot(
                satisfied: satisfied,
                expensive: expensive,
                constrained: constrained,
                supportsIPv4: supportsIPv4,
                supportsIPv6: supportsIPv6,
                interfaces: interfaces,
                gateways: gateways
            ))
        }
    }

    /// 「仅 Wi‑Fi」的判据随路径更新走；每次更新都带着引擎动作交给 onUpdate，首次回调不带动作。
    func testPathUpdatesDriveExpensivenessAndTheEngineActions() {
        let source = FakeSource()
        let state = NetworkState(source: source)
        var updates: [NetworkPathTracker.Update] = []
        state.onUpdate = { updates.append($0) }

        source.emit(satisfied: true, expensive: false)
        XCTAssertFalse(state.isExpensive)
        source.emit(satisfied: true, expensive: false) // 重复回调（信号强度等）：去重，不触发
        source.emit(satisfied: true, expensive: true) // Wi‑Fi → 热点 / 蜂窝
        XCTAssertTrue(state.isExpensive)
        source.emit(satisfied: false, expensive: false) // 断网
        source.emit(satisfied: true, expensive: false) // 回来

        XCTAssertEqual(updates.map(\.action), [nil, nil, .changed, .lost, .changed])
        XCTAssertEqual(updates.map(\.recovered), [false, false, false, false, true])
    }

    /// #2553：同接口（en0）下网关、IPv4/IPv6 或受限模式变化必须产生新签名并触发 .changed，
    /// 而相同网关集合乱序到达时仍稳定去重不误触发。
    func test2553SameInterfaceGatewayProtocolAndConstrainedChangesAreNotSwallowed() {
        let source = FakeSource()
        let state = NetworkState(source: source)
        var updates: [NetworkPathTracker.Update] = []
        state.onUpdate = { updates.append($0) }

        source.emit(satisfied: true, expensive: false, constrained: false, supportsIPv4: true, supportsIPv6: false, interfaces: ["en0"], gateways: [])
        source.emit(satisfied: true, expensive: false, constrained: false, supportsIPv4: true, supportsIPv6: false, interfaces: ["en0"], gateways: [])
        source.emit(satisfied: true, expensive: false, constrained: false, supportsIPv4: true, supportsIPv6: false, interfaces: ["en0"], gateways: ["192.168.1.1:0"])
        source.emit(satisfied: true, expensive: false, constrained: false, supportsIPv4: true, supportsIPv6: false, interfaces: ["en0"], gateways: ["10.0.0.1:0"])
        source.emit(satisfied: true, expensive: false, constrained: false, supportsIPv4: true, supportsIPv6: false, interfaces: ["en0"], gateways: ["10.0.0.1:0", "fe80::1:0"])
        source.emit(satisfied: true, expensive: false, constrained: false, supportsIPv4: true, supportsIPv6: false, interfaces: ["en0"], gateways: ["fe80::1:0", "10.0.0.1:0"])
        source.emit(satisfied: true, expensive: false, constrained: false, supportsIPv4: true, supportsIPv6: true, interfaces: ["en0"], gateways: ["10.0.0.1:0", "fe80::1:0"])
        source.emit(satisfied: true, expensive: false, constrained: false, supportsIPv4: false, supportsIPv6: true, interfaces: ["en0"], gateways: ["10.0.0.1:0", "fe80::1:0"])
        source.emit(satisfied: true, expensive: false, constrained: true, supportsIPv4: false, supportsIPv6: true, interfaces: ["en0"], gateways: ["10.0.0.1:0", "fe80::1:0"])

        XCTAssertEqual(
            updates.map(\.action),
            [nil, nil, .changed, .changed, .changed, nil, .changed, .changed, .changed],
            "同接口下网关获取/切换、IPv4/IPv6 与 constrained 变化绝不能被签名去重吞掉；同集合网关乱序应去重"
        )
    }
}
