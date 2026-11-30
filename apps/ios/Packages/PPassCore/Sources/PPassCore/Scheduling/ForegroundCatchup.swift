// 回到前台补捞：触发 `APP_FOREGROUND`，上一轮未跑完时合并忽略新的活跃事件。
import Foundation

public actor ForegroundCatchup {
    private let engine: FlowEngine
    private var inFlight: Task<Void, Never>?
    /// 真正发出去的补捞次数（诊断 / 测试读）。
    public private(set) var issued = 0

    public init(engine: FlowEngine) {
        self.engine = engine
    }

    /// App 回到前台。返回这次是否真的发起了补捞（false = 上一轮补捞还在跑，合并掉了）。
    @discardableResult
    public func appDidBecomeActive() async -> Bool {
        if inFlight != nil { return false }
        issued += 1
        await engine.onAppForeground()
        inFlight = Task { [engine] in
            await engine.awaitIdle()
            await self.markFinished()
        }
        return true
    }

    private func markFinished() async {
        inFlight = nil
    }

    /// 测试用：等这一轮补捞（含它合并进来的触发）跑完。
    public func awaitSettled() async {
        await inFlight?.value
    }
}
