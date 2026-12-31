// 传输端口实现（serve → offer → 等结局 → 四字段核对回执）。字节传输走原生 iroh-blobs（FFI）。
// 取消时：停原生传输 → 在不继承取消的 Task 中发 `flow.suspend`（绝不发 `flow.cancel`）→ 再抛取消。
import Foundation

/// 一次供数占用 provider 的凭据：queue_sequence = order 行 id，lease_token = `lease-<id>`。
public struct ProviderLease: Equatable, Sendable {
    public let orderId: Int64
    public let leaseToken: String
    public let handle: ImportHandle

    public var contentHash: String { handle.contentHash }

    public init(orderId: Int64, leaseToken: String, handle: ImportHandle) {
        self.orderId = orderId
        self.leaseToken = leaseToken
        self.handle = handle
    }

    public init(orderId: Int64, leaseToken: String, contentHash: String) {
        self.init(orderId: orderId, leaseToken: leaseToken, handle: ImportHandle(contentHash: contentHash))
    }
}

/// #2476：原生 `serve_leased` 发布的单次供数尝试租约，携带精确 `leaseGen` 供暂停、释放保留与健康快照核验。
public struct ServedProviderLease: Equatable, Sendable {
    public let lease: ProviderLease
    public let ticket: String
    public let leaseGen: UInt64

    public init(lease: ProviderLease, ticket: String, leaseGen: UInt64) {
        self.lease = lease
        self.ticket = ticket
        self.leaseGen = leaseGen
    }
}

/// 原生 iroh-blobs provider 接口。
public protocol BlobProvider: Sendable {
    /// 认领本次 `serve`、派发至异步任务/FFI 之前预领原生单调预约编号。
    func beginServeReservation() -> UInt64
    /// 取消尚未生效的供数预约（仅当该预约仍为当前有效时清零）。
    func cancelServeReservation(_ reservationId: UInt64)
    /// 以预领预约让已导入句柄成为当前 lease 并返回含精确 `leaseGen` 的租约。
    func serve(_ lease: ProviderLease, reservationId: UInt64) async throws -> ServedProviderLease
    /// 指定代次租约的本地传输状态（读本地字段，不走网络；代次失配或已清槽返 `.noLease`）。
    func transferStatus(for served: ServedProviderLease) -> TransferStatus
    /// 按精确代次停掉本次供数尝试的原生传输（绝不调用 `revoke`，保留同轮导入内容）。
    func pause(_ served: ServedProviderLease)
    /// 已确认：按精确代次放掉供数占用与对应单次导入引用。不许抛。
    func releaseRetention(_ served: ServedProviderLease)
}

/// 一轮的推送订阅（`timeline.subscribe` 上的 `flow.delivered` / `flow.failed`）。
public protocol FlowPushSource: Sendable {
    /// 订阅一次：确认帧到达时调 [onConnected]，之后每条推送调 [onEvent]；流结束时返回，出错时抛；必须响应取消。
    func subscribe(onConnected: @escaping @Sendable () -> Void, onEvent: @escaping @Sendable (String, JSONValue) -> Void) async throws
}

/// 传输端口需要的桌面控制面。对端可达但拒绝时抛 [DesktopRejected]。
public protocol FlowDesktop: Sendable {
    func hello() async throws -> Hello
    /// offer 回复与 status 同形；桌面判重已有时可能直接随 offer 返回终态。
    func offer(_ request: FlowFetchRequest) async throws -> FlowStatusReply
    func status(_ tuple: FlowTupleRef) async throws -> FlowStatusReply
    /// `flow.suspend`：打断桌面的拉取任务，grant 保持 active（半截受保护，续传只补缺的）。
    func suspendFetch(_ tuple: FlowTupleRef) async throws
    /// `flow.cancel_tuple`：丢掉桌面半截。
    func cancelTuple(_ tuple: FlowTupleRef) async throws
    func auditSubmit(_ events: [FlowAuditEvent]) async throws -> FlowAuditAccepted
    func presence(_ query: BackupPresenceQuery) async throws -> BackupMissing
}

/// [FlowDesktop] 的控制面实现：一切经 [ProtoClient]（FFI 的 `call(method, params_json)`）。
public struct ControlPlaneDesktop: FlowDesktop {
    public let client: ProtoClient
    /// 本地保存的配对代号；提供时用于核对 `hello` 应答中的 pairingId，不匹配或缺失按被拒处理。
    public let localPairingId: (@Sendable () -> String?)?

    public init(client: ProtoClient, localPairingId: (@Sendable () -> String?)? = nil) {
        self.client = client
        self.localPairingId = localPairingId
    }

    private func call<P: Encodable, R: Decodable>(_ method: String, _ params: P, as: R.Type) async throws -> R {
        do {
            return try await client.call(method, params, as: R.self)
        } catch let rejection as ProtoRejection {
            throw DesktopRejected(rejection.error, method: method)
        }
    }

    private func callOk<P: Encodable>(_ method: String, _ params: P) async throws {
        let resp = try await client.callRaw(method, params)
        guard resp.ok else { throw DesktopRejected(resp.error, method: method) }
    }

    public func hello() async throws -> Hello {
        let local = localPairingId?()
        let hello = try await call(Methods.hello, JSONValue.object([:]), as: Hello.self)
        if let local, let rejected = helloUnpairedRejection(advertised: hello.pairingId, local: local) { throw rejected }
        return hello
    }
    public func offer(_ request: FlowFetchRequest) async throws -> FlowStatusReply { try await call(Methods.flowOffer, request, as: FlowStatusReply.self) }
    public func status(_ tuple: FlowTupleRef) async throws -> FlowStatusReply { try await call(Methods.flowStatus, tuple, as: FlowStatusReply.self) }
    public func suspendFetch(_ tuple: FlowTupleRef) async throws { try await callOk(Methods.flowSuspend, tuple) }
    public func cancelTuple(_ tuple: FlowTupleRef) async throws { try await callOk(Methods.flowCancelTuple, tuple) }
    public func auditSubmit(_ events: [FlowAuditEvent]) async throws -> FlowAuditAccepted {
        try await call(Methods.flowAuditSubmit, FlowAuditSubmit(events: events), as: FlowAuditAccepted.self)
    }
    public func presence(_ query: BackupPresenceQuery) async throws -> BackupMissing {
        try await call(Methods.backupPresence, query, as: BackupMissing.self)
    }
}

/// `hello` 成功但电脑不认本机（缺 `pairing_id` 视作 `not_paired`，代号不符视作 `pairing_mismatch`）。
public func helloUnpairedRejection(advertised: String?, local: String) -> DesktopRejected? {
    guard let advertised, !advertised.isBlank else { return DesktopRejected(reason: .registered(.notPaired), method: Methods.hello) }
    guard advertised == local else { return DesktopRejected(reason: .registered(.pairingMismatch), method: Methods.hello) }
    return nil
}

/// 进程内的「配对已失效」事实（被桌面明确拒绝 `not_paired` / `pairing_mismatch`）；一出现即触发幂等 [onLost] 清理。
public final class PairingLoss: @unchecked Sendable {
    private let lock = NSLock()
    private var lostPairingId: String?
    private var changes: Int64 = 0
    private var onLost: (@Sendable (String) -> Void)?

    public init() {}

    /// 设置「被拒即清理」的入口（参数 = 被拒的配对代号）。构造之后再接，因为清理要用到还在构造中的 App 对象。
    public func setOnLost(_ handler: @escaping @Sendable (String) -> Void) {
        lock.lock(); defer { lock.unlock() }
        onLost = handler
    }

    public func record(pairingId: String, failure: Error) {
        guard let rejected = failure as? DesktopRejected, rejected.isPairingLost else { return }
        markLost(pairingId: pairingId)
    }

    /// 桌面权威应答确认配对失效。
    public func markLost(pairingId: String) {
        lock.lock()
        lostPairingId = pairingId
        changes += 1
        let handler = onLost
        lock.unlock()
        handler?(pairingId)
    }

    public func isLost(pairingId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return lostPairingId == pairingId
    }

    public var changeCount: Int64 {
        lock.lock(); defer { lock.unlock() }
        return changes
    }
}

/// 默认的毫秒级 sleep（可被取消）。
///
/// 公共 API 的默认参数不写 async 闭包字面量（一律传 `nil` 在函数体内补上），避免 -Onone 下
/// 调用方与本模块各自生成同名 weak async 闭包且 async context 大小不一致（Swift 6.3.3 实测 64 vs 80 字节），
/// 导致运行时越界写坏任务分配器（`freed pointer was not the last allocation`）。
func taskSleepMs(_ ms: Int64) async throws {
    try await Task.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)
}

private final class BoundedWaitState<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Result<T, Error>?, Never>?
    private var settled = false
    private var cancelled = false
    private var opTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?

    func attach(
        cont: CheckedContinuation<Result<T, Error>?, Never>,
        makeOpTask: () -> Task<Void, Never>,
        makeSleepTask: () -> Task<Void, Never>
    ) {
        lock.lock()
        if settled || cancelled {
            settled = true
            lock.unlock()
            cont.resume(returning: nil)
            return
        }
        self.cont = cont
        opTask = makeOpTask()
        sleepTask = makeSleepTask()
        lock.unlock()
    }

    func finish(_ result: Result<T, Error>?) {
        lock.lock()
        guard !settled else { lock.unlock(); return }
        settled = true
        let c = cont
        cont = nil
        let op = opTask
        let sl = sleepTask
        opTask = nil
        sleepTask = nil
        lock.unlock()
        op?.cancel()
        sl?.cancel()
        c?.resume(returning: result)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        if settled {
            let op = opTask
            let sl = sleepTask
            opTask = nil
            sleepTask = nil
            lock.unlock()
            op?.cancel()
            sl?.cancel()
            return
        }
        settled = true
        let c = cont
        cont = nil
        let op = opTask
        let sl = sleepTask
        opTask = nil
        sleepTask = nil
        lock.unlock()
        op?.cancel()
        sl?.cancel()
        c?.resume(returning: nil)
    }
}

/// 只有界地等一个异步操作：默认（`cancelOnTaskCancellation == false`）操作跑在不继承取消的非结构化 Task 里
/// （供取消收尾期的控制面调用，调用方已被取消时也照样发出去）；当 `cancelOnTaskCancellation == true` 时，
/// 外层 Task 被取消会立即取消在途操作与超时睡眠并返回 nil（供探活与前台心跳及时打断旧死连接）。
func boundedWait<T: Sendable>(
    _ timeoutMs: Int64,
    sleep: @escaping @Sendable (Int64) async throws -> Void,
    cancelOnTaskCancellation: Bool = false,
    _ op: @escaping @Sendable () async throws -> T
) async -> Result<T, Error>? {
    if cancelOnTaskCancellation {
        if Task.isCancelled { return nil }
        let state = BoundedWaitState<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Result<T, Error>?, Never>) in
                state.attach(
                    cont: cont,
                    makeOpTask: {
                        Task {
                            let result: Result<T, Error>
                            do { result = .success(try await op()) } catch { result = .failure(error) }
                            state.finish(result)
                        }
                    },
                    makeSleepTask: {
                        Task {
                            do {
                                try await sleep(timeoutMs)
                                state.finish(nil)
                            } catch {
                                if !Task.isCancelled { state.finish(nil) }
                            }
                        }
                    }
                )
            }
        } onCancel: {
            state.cancel()
        }
    }
    let once = OnceFlag()
    return await withCheckedContinuation { (cont: CheckedContinuation<Result<T, Error>?, Never>) in
        Task {
            let result: Result<T, Error>
            do { result = .success(try await op()) } catch { result = .failure(error) }
            if once.claim() { cont.resume(returning: result) }
        }
        Task {
            try? await sleep(timeoutMs)
            if once.claim() { cont.resume(returning: nil) }
        }
    }
}

/// 同一 tuple 在飞的调用共享一份结果；单个等待者取消不影响其它等待者。
actor FlowStatusFlights {
    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<FlowStatusReply, Error>]
    }
    private var flights: [FlowTupleRef: Flight] = [:]

    func waiterCount(_ tuple: FlowTupleRef) -> Int { flights[tuple]?.waiters.count ?? 0 }

    func status(_ tuple: FlowTupleRef, desktop: FlowDesktop) async throws -> FlowStatusReply {
        try Task.checkCancellation()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                if flights[tuple] != nil {
                    flights[tuple]?.waiters[id] = waiter
                    return
                }
                let task = Task {
                    let result: Result<FlowStatusReply, Error>
                    do { result = .success(try await desktop.status(tuple)) }
                    catch { result = .failure(error) }
                    guard let flight = flights[tuple], flight.id == id else { return }
                    flights.removeValue(forKey: tuple)
                    for waiter in flight.waiters.values { waiter.resume(with: result) }
                }
                flights[tuple] = Flight(id: id, task: task, waiters: [id: waiter])
            }
        } onCancel: {
            Task { await self.cancel(tuple, id) }
        }
    }

    private func cancel(_ tuple: FlowTupleRef, _ id: UUID) {
        guard let waiter = flights[tuple]?.waiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: CancellationError())
        if flights[tuple]?.waiters.isEmpty == true { flights.removeValue(forKey: tuple)?.task.cancel() }
    }
}

/// 传输端口。
public final class FlowDeliveryPort: ItemDelivery, @unchecked Sendable {
    private let provider: BlobProvider
    private let currentPairingId: @Sendable () -> String?
    private let desktop: FlowDesktop
    private let push: FlowPushSource
    private let logger: CoreLogger
    /// 单调时钟（ms）。
    private let clock: @Sendable () -> Int64
    private let sleep: @Sendable (Int64) async throws -> Void
    private let timings: DeliveryTimings
    private let pairingLoss: PairingLoss

    private let lock = NSLock()
    private var round: Round?
    private let flights = FlowStatusFlights()
    private let retries: FlowRetryLeases

    public init(
        provider: BlobProvider,
        currentPairingId: @escaping @Sendable () -> String?,
        desktop: FlowDesktop,
        push: FlowPushSource,
        logger: CoreLogger,
        clock: @escaping @Sendable () -> Int64 = { Int64(ProcessInfo.processInfo.systemUptime * 1000) },
        sleep: (@Sendable (Int64) async throws -> Void)? = nil,
        timings: DeliveryTimings = DeliveryTimings(),
        pairingLoss: PairingLoss = PairingLoss(),
        retries: FlowRetryLeases = FlowRetryLeases()
    ) {
        self.retries = retries
        self.provider = provider
        self.currentPairingId = currentPairingId
        self.desktop = desktop
        self.push = push
        self.logger = logger
        self.clock = clock
        self.sleep = sleep ?? taskSleepMs
        self.timings = timings
        self.pairingLoss = pairingLoss
    }

    /// 一轮的推送订阅：缓冲无界（整轮共用，旧 tuple 的推送不许把要等的那条挤掉），按 tuple 过滤。
    final class Round: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [(String, JSONValue)] = []
        private var connectedFlag = false
        private var readyWaiters: [CheckedContinuation<Void, Never>] = []
        var readyAwaited = false

        func append(_ kind: String, _ data: JSONValue) {
            lock.lock(); defer { lock.unlock() }
            events.append((kind, data))
        }

        func popEvent() -> (String, JSONValue)? {
            lock.lock(); defer { lock.unlock() }
            return events.isEmpty ? nil : events.removeFirst()
        }

        func clearEvents() {
            lock.lock(); defer { lock.unlock() }
            events.removeAll()
        }

        /// 会话结束：还在等订阅就绪的一律放行（否则那个等待任务和它捕获的这一轮永远挂着）。
        func close() {
            lock.lock()
            let waiters = readyWaiters
            readyWaiters.removeAll()
            closed = true
            lock.unlock()
            waiters.forEach { $0.resume() }
        }

        private var closed = false

        func markConnected() {
            lock.lock()
            connectedFlag = true
            let waiters = readyWaiters
            readyWaiters.removeAll()
            lock.unlock()
            waiters.forEach { $0.resume() }
        }

        /// 等订阅就绪，最多 [timeoutMs]；返回是否就绪。
        func awaitConnected(_ timeoutMs: Int64, sleep: @escaping @Sendable (Int64) async throws -> Void) async -> Bool {
            let ready = await boundedWait(timeoutMs, sleep: sleep) { [self] in
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    lock.lock()
                    if connectedFlag || closed {
                        lock.unlock()
                        c.resume()
                    } else {
                        readyWaiters.append(c)
                        lock.unlock()
                    }
                }
            }
            return ready != nil
        }
    }

    private func log(_ m: String) { logger.log(m) }

    private func setRound(_ r: Round) {
        lock.lock(); defer { lock.unlock() }
        round = r
    }

    private func clearRound(_ r: Round) {
        lock.lock(); defer { lock.unlock() }
        if round === r { round = nil }
    }

    private func currentRound() -> Round? {
        lock.lock(); defer { lock.unlock() }
        return round
    }

    public func session<T>(_ body: () async throws -> T) async throws -> T {
        guard currentPairingId() != nil else { return try await body() }
        let r = Round()
        // 推送只是加速，不是唯一路径：订阅失败不致命，本地信号 + status() 兜底。断了按退避重建。
        let subscription = Task { await self.keepSubscribed(r) }
        setRound(r)
        defer {
            clearRound(r)
            subscription.cancel()
            r.close()
        }
        return try await body()
    }

    public func deliver(_ request: DeliveryRequest, onProgress: @escaping @Sendable (Int64) -> Void) async throws -> DeliveryOutcome {
        if let r = currentRound() { return try await deliverIn(r, request, onProgress) }
        // 没有外层会话（调用方没开轮）：这一张自己开一条订阅。未配对时没有会话可开。
        guard currentPairingId() != nil else { return .pairingLost }
        return try await session { [self] in
            guard let r = currentRound() else { return .pairingLost }
            return try await deliverIn(r, request, onProgress)
        }
    }

    private func deliverIn(_ r: Round, _ request: DeliveryRequest, _ onProgress: @escaping @Sendable (Int64) -> Void) async throws -> DeliveryOutcome {
        guard let pairingId = currentPairingId() else { return .pairingLost }
        if pairingId != request.pairingId { return .pathFailure("pairing_changed") }
        let attempt = retries.current(pairingId: pairingId, sequence: UInt64(request.orderId), original: request.leaseToken)
        // 引擎已有有限重试和网络条件检查；只补足桌面建议中尚未等待的部分，且不占用供数租约。
        if attempt.delayMs > 0 {
            try await sleep(attempt.delayMs)
            try Task.checkCancellation()
            guard currentPairingId() == pairingId else { return .pathFailure("pairing_changed") }
        }
        let lease = ProviderLease(orderId: request.orderId, leaseToken: attempt.token, handle: request.importHandle)
        let reservationId = provider.beginServeReservation()
        let served: ServedProviderLease
        do {
            try Task.checkCancellation()
            served = try await withTaskCancellationHandler {
                try await provider.serve(lease, reservationId: reservationId)
            } onCancel: { [provider] in
                provider.cancelServeReservation(reservationId)
            }
        } catch is CancellationError {
            provider.cancelServeReservation(reservationId)
            throw CancellationError()
        } catch {
            provider.cancelServeReservation(reservationId)
            if Task.isCancelled { throw CancellationError() }
            if currentPairingId() != request.pairingId { return .pathFailure("pairing_changed") }
            let outcome = classifyProviderFailure(error)
            log("order \(request.orderId): provider serve failed -> \(outcome) (\(error))")
            return outcome
        }
        // 供数可能阻塞很久：返回之后、offer 之前再看一眼是不是已经被暂停 / 取消或配对已变更。
        if Task.isCancelled {
            provider.pause(served)
            throw CancellationError()
        }
        if currentPairingId() != request.pairingId {
            provider.pause(served)
            return .pathFailure("pairing_changed")
        }
        let details = request.details
        let fetch = FlowFetchRequest(
            queueSequence: UInt64(request.orderId), pairingId: request.pairingId, leaseToken: attempt.token,
            contentHash: request.contentHash, fileName: details.fileName, mediaType: details.mimeType, provider: served.ticket,
            captureAtMs: details.captureAtMs, sizeBytes: max(0, details.sizeBytes), source: request.source
        )
        let tuple = FlowTupleRef(queueSequence: fetch.queueSequence, pairingId: fetch.pairingId, leaseToken: fetch.leaseToken)
        do {
            if !r.readyAwaited {
                // 推送可能早于订阅建立，桌面的 broadcast 不重放：首张 offer 之前限时等订阅就绪（超时照样继续，status 兜底）。
                r.readyAwaited = true
                if !(await r.awaitConnected(timings.subscriptionReadyTimeoutMs, sleep: sleep)) {
                    log("Flow push subscription not ready within \(timings.subscriptionReadyTimeoutMs)ms; offering anyway")
                }
            }
            // 整轮共用一条订阅：offer 之前积压的都是别的 tuple / 上一次尝试的，丢掉。
            r.clearEvents()
            try Task.checkCancellation()
            return try await waitForCompletion(r, fetch, tuple, served, onProgress)
        } catch {
            if error is CancellationError || Task.isCancelled {
                // 暂停 / 执行时间被收回 / 断网：停掉原生传输，再同步、有界地告诉桌面「先停，别丢」（flow.suspend）。
                provider.pause(served)
                await boundedControlCall("flow.suspend", fetch.queueSequence) { [desktop] in try await desktop.suspendFetch(tuple) }
                throw CancellationError()
            }
            provider.pause(served)
            if currentPairingId() != request.pairingId { return .pathFailure("pairing_changed") }
            pairingLoss.record(pairingId: request.pairingId, failure: error)
            let outcome = classifyDeliveryFailure(error)
            log("order \(request.orderId): delivery ended with \(outcome) (\(error))")
            return outcome
        }
    }

    private func boundedControlCall(_ label: String, _ seq: UInt64, _ call: @escaping @Sendable () async throws -> Void) async {
        let result = await boundedWait(timings.controlCallTimeoutMs, sleep: sleep, call)
        switch result {
        case nil: log("\(label) seq=\(seq): no reply within \(timings.controlCallTimeoutMs)ms; not waiting")
        case let .failure(e)?: log("\(label) seq=\(seq) failed: \(e)")
        case .success?: log("\(label) seq=\(seq) sent")
        }
    }

    private func resolve(_ reply: FlowStatusReply, _ fetch: FlowFetchRequest, _ served: ServedProviderLease,
                         viaOffer: Bool, sourceFault: SourceFault?) throws -> DeliveryOutcome? {
        // 仅四字段核验通过的持久回执可以覆盖源故障。判定前不得改写重提记录。
        do {
            switch try flowStatusPollOutcome(reply) {
            case let .completed(receipt):
                return try accept(receipt, fetch, served)
            case _ where sourceFault != nil:
                break
            case let .failed(reason, delay):
                retries.failed(fetch, retryAfterMs: delay)
                provider.pause(served)
                if delay != nil { return .pathFailure(reason.description) }
                let rejected = DesktopRejected(reason: reason, method: viaOffer ? "flow.offer" : "flow.status")
                pairingLoss.record(pairingId: fetch.pairingId, failure: rejected)
                if rejected.reasonClass == .itemFailure { return .itemFailure("rejected:\(reason)", retryable: false) }
                return classifyDeliveryFailure(rejected)
            case .cancelled:
                provider.pause(served)
                return .pathFailure(viaOffer ? "offer_cancelled" : "cancelled")
            case .keepPolling:
                return nil
            }
        } catch where sourceFault != nil {
            // 缺失或不匹配的回执不是成功，仍以本地已确认的故障为准。
        }
        provider.pause(served)
        return sourceFault?.outcome
    }

    private func waitForCompletion(_ r: Round, _ fetch: FlowFetchRequest, _ tuple: FlowTupleRef,
                                   _ served: ServedProviderLease, _ onProgress: @escaping @Sendable (Int64) -> Void) async throws -> DeliveryOutcome {
        enum Call { case initialOffer, status, reoffer }
        var call = Call.initialOffer
        var needsRecovery = false
        var window = FlowReconciliation()
        var pollIndex = 0
        var failures = 0
        var lastBytes: Int64 = -1
        var sourceFault: SourceFault?
        var shouldPoll = false

        // 退避结束与 RPC 返回都是新的观测点。只认新的正高水位，不把连接事件、重读或零字节当恢复。
        func observe() {
            let local = provider.transferStatus(for: served)
            shouldPoll = window.shouldPoll(local, now: clock(), timings: timings)
            let fault: SourceFault?
            let sent: Int64?
            switch local {
            case let .aborted(_, source): (fault, sent) = (source, nil)
            case let .inProgress(_, _, bytes, _, source): (fault, sent) = (source, bytes)
            case .completed:
                // 本机已发完可能没有最后一次字节回调；只补进度，不代替桌面回执。
                (fault, sent) = (nil, fetch.sizeBytes > 0 ? fetch.sizeBytes : nil)
            default: (fault, sent) = (nil, nil)
            }
            if let sent, sent > lastBytes {
                lastBytes = sent
                onProgress(sent)
                if sent > 0 {
                    failures = 0
                    if call == .reoffer { call = .status }
                }
            }
            sourceFault = window.phase == .awaitingDesktopCommit ? nil : (sourceFault ?? fault)
        }

        while true {
            try Task.checkCancellation()
            guard currentPairingId() == fetch.pairingId else {
                provider.pause(served)
                return .pathFailure("pairing_changed")
            }
            if call != .initialOffer {
                observe()
                var hinted = false
                while let (kind, data) = r.popEvent() {
                    if parseFlowPushOutcome(kind: kind, data: data, tuple: tuple) != nil { hinted = true }
                }
                if !shouldPoll && !hinted && !needsRecovery && sourceFault == nil && failures == 0 {
                    try await sleep(timings.localStatusRecheckMs)
                    continue
                }
                if sourceFault != nil { call = .status }
            }
            let sentBeforeCall = lastBytes
            let issued = call
            let reply: FlowStatusReply
            do {
                switch issued {
                case .initialOffer, .reoffer: reply = try await desktop.offer(fetch)
                case .status: reply = try await flights.status(tuple, desktop: desktop)
                }
            } catch {
                try Task.checkCancellation()
                observe()
                if let sourceFault {
                    provider.pause(served)
                    return sourceFault.outcome
                }
                if error is DesktopRejected { throw error }
                if lastBytes > max(0, sentBeforeCall) {
                    // 即使 offer 回包丢失，字节已走也证明桌面接到了票，改为对账而不是再次发票。
                    call = .status
                    needsRecovery = false
                } else if issued == .initialOffer {
                    throw error
                } else {
                    failures += 1
                }
                log("Flow \(issued) failed seq=\(fetch.queueSequence) #\(failures) (\(error))")
                if failures >= timings.statusPollMaxConsecutiveFailures {
                    provider.pause(served)
                    return .pathFailure("network:\(type(of: error))")
                }
                try await sleep(pollDelay(pollIndex))
                pollIndex += 1
                continue
            }
            try Task.checkCancellation()
            observe()
            failures = 0
            if let outcome = try resolve(reply, fetch, served, viaOffer: issued != .status, sourceFault: sourceFault) { return outcome }
            // 先允许旧桌面经 status 自行恢复；连续两次无任务，退避后原票重提，不换租约。
            let idle = reply.state == "active" && !reply.taskRunning
            call = issued == .status && needsRecovery && idle ? .reoffer : .status
            needsRecovery = idle
            if issued == .status {
                // 推送只加速下一次查询；持续失败提示也不能跳过退避。
                try await sleep(pollDelay(pollIndex))
                pollIndex += 1
            }
        }
    }

    private func pollDelay(_ index: Int) -> Int64 {
        Int64(Double(nextStatusPollDelayMs(index)) * timings.statusPollDelayScale)
    }

    private func accept(_ receipt: FlowCompletionReceipt, _ fetch: FlowFetchRequest, _ served: ServedProviderLease) throws -> DeliveryOutcome {
        let completed = try relayFlowCompletion(receipt, fetch)
        // BLOB-03：只在核对通过之后按代次放掉供数占用。
        provider.releaseRetention(served)
        retries.clear(pairingId: fetch.pairingId, sequence: fetch.queueSequence, token: fetch.leaseToken)
        return .confirmed(completed)
    }

    /// 保持这一轮的推送订阅一直在：流结束（正常或抛错）就按退避重建，直到会话结束取消它。取消必须让它退出。
    private func keepSubscribed(_ r: Round) async {
        var attempt = 0
        while !Task.isCancelled {
            if attempt > 0 { log("Flow push subscription rebuild #\(attempt)") }
            var reason = "stream_ended"
            do {
                try await push.subscribe(onConnected: {
                    r.markConnected()
                }, onEvent: { kind, data in r.append(kind, data) })
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                reason = "\(error)"
            }
            if Task.isCancelled { return }
            let delays = timings.subscriptionRetryDelaysMs
            let retryIn = delays[min(attempt, delays.count - 1)]
            log("Flow push subscription closed attempt=\(attempt) reason=\(reason); retry in \(retryIn)ms")
            do { try await sleep(retryIn) } catch { return }
            attempt += 1
        }
    }

    public func discardPartial(orderId: Int64, pairingId: String) async {
        guard currentPairingId() != nil else { return }
        let attempt = retries.current(pairingId: pairingId, sequence: UInt64(orderId), original: leaseTokenFor(orderId))
        let tuple = FlowTupleRef(queueSequence: UInt64(orderId), pairingId: pairingId, leaseToken: attempt.token)
        retries.clear(pairingId: pairingId, sequence: tuple.queueSequence, token: attempt.token)
        await boundedControlCall("flow.cancel_tuple", tuple.queueSequence) { [desktop] in try await desktop.cancelTuple(tuple) }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// `hello` 探测（有超时）：检查桌面可达性、配对代号及健康状态。
public struct ControlPlaneProbe: DesktopProbe {
    let currentPairingId: @Sendable () -> String?
    let desktop: FlowDesktop
    let timeoutMs: Int64
    let logger: CoreLogger
    let pairingLoss: PairingLoss
    let sleep: @Sendable (Int64) async throws -> Void

    public init(currentPairingId: @escaping @Sendable () -> String?, desktop: FlowDesktop, logger: CoreLogger, pairingLoss: PairingLoss, timeoutMs: Int64 = 20_000,
                sleep: (@Sendable (Int64) async throws -> Void)? = nil) {
        self.currentPairingId = currentPairingId
        self.desktop = desktop
        self.timeoutMs = timeoutMs
        self.logger = logger
        self.pairingLoss = pairingLoss
        self.sleep = sleep ?? taskSleepMs
    }

    public func probe() async -> ProbeResult {
        guard let pairingId = currentPairingId() else { return .pairingLost }
        let result = await boundedWait(timeoutMs, sleep: sleep, cancelOnTaskCancellation: true) { [desktop] in try await desktop.hello() }
        switch result {
        case nil:
            logger.log("Flow probe result=unreachable:probe_timeout_\(timeoutMs)ms")
            return .unreachable
        case let .success(hello)?:
            logger.log("Flow probe result=reachable")
            return .reachable(advertisedPairingId: hello.pairingId, health: hello.health.map(DesktopHealth.init(wire:)), capabilities: Set(hello.capabilities))
        case let .failure(error)?:
            if let rejected = error as? DesktopRejected {
                logger.log("Flow probe result=rejected:\(rejected.reason)")
                // 桌面移除此设备时探测步就会被拒，此处同步记录配对失效以点亮提示。
                pairingLoss.record(pairingId: pairingId, failure: rejected)
                switch rejected.reasonClass {
                case .pairingLost: return .pairingLost
                case let .versionMismatch(side): return .versionMismatch(side)
                // 其余拒绝（含电脑出错、发错请求）：hello 这一步答不上来，按不可达走探测梯（与今天同）。
                case .peerFailure, .pathFailure, .itemFailure: return .unreachable
                }
            }
            logger.log("Flow probe result=unreachable error=\(error)")
            return .unreachable
        }
    }
}

/// 一页 presence 查询上限。
public let remotePresencePageSize = 500

/// 一页 presence 查询的校验：非空、不超过一页、全是 64 位十六进制 BLAKE3。
public func presenceQueryFor(_ hashes: [String]) throws -> BackupPresenceQuery {
    guard !hashes.isEmpty else { throw InconsistentReply(detail: "presence page must not be empty") }
    guard hashes.count <= remotePresencePageSize else { throw InconsistentReply(detail: "presence page exceeds \(remotePresencePageSize) hashes") }
    let hex = Set("0123456789abcdefABCDEF")
    guard hashes.allSatisfy({ $0.count == 64 && $0.allSatisfy(hex.contains) }) else { throw InconsistentReply(detail: "presence page contains an invalid hash") }
    return BackupPresenceQuery(hashes: hashes)
}

/// 对账：分页问桌面「这些 hash 你还在吗」。不可达 / 拒绝时抛（引擎这一轮放弃对账，下一轮再问）。
public struct ControlPlanePresence: RemotePresence {
    let desktop: FlowDesktop

    public init(desktop: FlowDesktop) { self.desktop = desktop }

    public func missing(_ hashes: [String]) async throws -> Set<String> {
        let query = try presenceQueryFor(hashes)
        return Set(try await desktop.presence(query).hashes)
    }
}

/// 审计 outbox 冲刷：按 seq 分页全部提交，仅删除桌面确认落库的事件。
public struct AuditOutboxDispatcher: Sendable {
    public static let batch = 200
    let store: OrderStore
    let desktop: @Sendable () -> FlowDesktop?
    /// 删已确认事件这一步回到单写者上执行（生产：`engine.acknowledgeAudit`）。
    let acknowledge: @Sendable (Set<String>) async -> Void

    public init(store: OrderStore, desktop: @escaping @Sendable () -> FlowDesktop?, acknowledge: @escaping @Sendable (Set<String>) async -> Void) {
        self.store = store
        self.desktop = desktop
        self.acknowledge = acknowledge
    }

    /// 尽力而为：任何失败（离线、未配对、IO）都停下这次冲刷，outbox 其余原样留着。
    public func flush() async {
        var cursor: Int64 = 0
        while true {
            guard let page = try? store.pendingAuditAfter(cursor, limit: Self.batch), let last = page.last else { return }
            guard let desktop = desktop() else { return }
            guard let accepted = try? await desktop.auditSubmit(page.map(\.record.wire)) else { return }
            if !accepted.eventIds.isEmpty { await acknowledge(Set(accepted.eventIds)) }
            if page.count < Self.batch { return }
            cursor = last.seq
        }
    }
}
