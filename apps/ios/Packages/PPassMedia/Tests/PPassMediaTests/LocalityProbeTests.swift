import Foundation
import Photos
import XCTest
@testable import PPassMedia

/// 确定性异步门闩：用 actor + sticky 状态控制等待，不使用无锁 `Task.yield()` 或固定长 `sleep`。
private actor DeterministicGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Error>] = []

    func wait() async throws {
        if opened { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if opened {
                    continuation.resume(returning: ())
                } else {
                    waiters.append(continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelAll() }
        }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(returning: ())
        }
    }

    private func cancelAll() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(throwing: CancellationError())
        }
    }
}

private final class CancelledIDRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [PHAssetResourceDataRequestID] = []

    func record(_ id: PHAssetResourceDataRequestID) {
        lock.lock()
        ids.append(id)
        lock.unlock()
    }

    var all: [PHAssetResourceDataRequestID] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }
}

final class LocalityProbeTests: XCTestCase {

    // INV-2: 任务取消必须立即解除挂起并取消底层 PHAssetResourceManager 请求，绝不永久卡死。
    func testProbeLocalityCancelsUnderlyingRequestImmediatelyOnTaskCancellation() async {
        let requestStarted = DeterministicGate()
        let neverFiresSleep = DeterministicGate()
        let recorder = CancelledIDRecorder()
        let savedComplete = LockedCallback()
        let expectedRequestId: PHAssetResourceDataRequestID = 42

        let probeTask = Task<Bool?, Never> {
            await PhotoKitOriginalSource.probeLocality(
                timeoutNs: PhotoKitOriginalSource.defaultLocalityProbeTimeoutNs,
                sleep: { _ in try await neverFiresSleep.wait() },
                startRequest: { _, onComplete in
                    savedComplete.store(onComplete)
                    Task { await requestStarted.open() }
                    return expectedRequestId
                },
                cancelRequest: { id in
                    recorder.record(id)
                }
            )
        }

        try? await requestStarted.wait()
        probeTask.cancel()
        let result = await probeTask.value

        XCTAssertNil(result)
        XCTAssertEqual(recorder.all, [expectedRequestId])

        // 迟到的系统回调不得触发二次 resume 崩溃
        savedComplete.fire(nil)
    }

    // INV-2: PhotoKit 回调永久挂起时，超出单次超时上限必须安全返回 nil 并取消底层请求。
    func testProbeLocalityReturnsNilAndCancelsOnTimeout() async {
        let requestStarted = DeterministicGate()
        let timeoutTrigger = DeterministicGate()
        let recorder = CancelledIDRecorder()
        let recordedTimeout = LockedUInt64()
        let savedComplete = LockedCallback()
        let expectedRequestId: PHAssetResourceDataRequestID = 99

        XCTAssertGreaterThanOrEqual(PhotoKitOriginalSource.defaultLocalityProbeTimeoutNs, 1_500_000_000)
        XCTAssertLessThanOrEqual(PhotoKitOriginalSource.defaultLocalityProbeTimeoutNs, 2_000_000_000)

        let probeTask = Task<Bool?, Never> {
            await PhotoKitOriginalSource.probeLocality(
                timeoutNs: PhotoKitOriginalSource.defaultLocalityProbeTimeoutNs,
                sleep: { ns in
                    recordedTimeout.set(ns)
                    try await timeoutTrigger.wait()
                },
                startRequest: { _, onComplete in
                    savedComplete.store(onComplete)
                    Task { await requestStarted.open() }
                    return expectedRequestId
                },
                cancelRequest: { id in
                    recorder.record(id)
                }
            )
        }

        try? await requestStarted.wait()
        await timeoutTrigger.open()
        let result = await probeTask.value

        XCTAssertNil(result)
        XCTAssertEqual(recordedTimeout.get(), PhotoKitOriginalSource.defaultLocalityProbeTimeoutNs)
        XCTAssertEqual(recorder.all, [expectedRequestId])

        // 超时后迟到回调安全丢弃
        savedComplete.fire(nil)
    }

    // 收到首块字节立即返回 true 并取消后续流读取（包含 startRequest 返回 reqId 前的同步回调竞态）。
    func testProbeLocalityFirstDataReturnsTrueAndCancelsOnce() async {
        let neverFiresSleep = DeterministicGate()
        let recorder = CancelledIDRecorder()
        let expectedRequestId: PHAssetResourceDataRequestID = 7

        let result = await PhotoKitOriginalSource.probeLocality(
            timeoutNs: PhotoKitOriginalSource.defaultLocalityProbeTimeoutNs,
            sleep: { _ in try await neverFiresSleep.wait() },
            startRequest: { onData, _ in
                onData()
                return expectedRequestId
            },
            cancelRequest: { id in
                recorder.record(id)
            }
        )

        XCTAssertEqual(result, true)
        XCTAssertEqual(recorder.all, [expectedRequestId])
    }

    // 收到 networkAccessRequired 错误明确判定为 false（仅在 iCloud 优化存储）。
    func testProbeLocalityNetworkRequiredReturnsFalse() async {
        let neverFiresSleep = DeterministicGate()
        let recorder = CancelledIDRecorder()
        let cloudError = NSError(
            domain: PHPhotosErrorDomain,
            code: PHPhotosError.networkAccessRequired.rawValue
        )

        let result = await PhotoKitOriginalSource.probeLocality(
            timeoutNs: PhotoKitOriginalSource.defaultLocalityProbeTimeoutNs,
            sleep: { _ in try await neverFiresSleep.wait() },
            startRequest: { _, onComplete in
                onComplete(cloudError)
                return 13
            },
            cancelRequest: { id in
                recorder.record(id)
            }
        )

        XCTAssertEqual(result, false)
        XCTAssertTrue(recorder.all.isEmpty)
    }
}

private final class LockedCallback: @unchecked Sendable {
    private let lock = NSLock()
    private var cb: (@Sendable (Error?) -> Void)?

    func store(_ callback: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        cb = callback
        lock.unlock()
    }

    func fire(_ error: Error?) {
        lock.lock()
        let callback = cb
        lock.unlock()
        callback?(error)
    }
}

private final class LockedUInt64: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func set(_ next: UInt64) {
        lock.lock()
        value = next
        lock.unlock()
    }

    func get() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
