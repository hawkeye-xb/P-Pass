import XCTest
@testable import PPassCore

private func makeHash(_ tag: UInt8) -> String {
    String(repeating: String(format: "%02x", tag), count: 32)
}

private func makeBinding(
    pairingId: String = "pair-1",
    libraryId: String = "0123456789abcdef0123456789abcdef",
    daemonInstanceId: String = "fedcba9876543210fedcba9876543210",
    rootFingerprint: String = String(repeating: "aa", count: 32)
) -> VerifyBinding {
    VerifyBinding(
        pairingId: pairingId,
        libraryId: libraryId,
        daemonInstanceId: daemonInstanceId,
        rootFingerprint: rootFingerprint
    )
}

private final class MockVerifier: SafeCleanupCapabilityVerifying, @unchecked Sendable {
    var capabilityError: Error?
    var batchesRequested: [[String]] = []
    var expectedBindingsRequested: [VerifyBinding?] = []
    var inFlight = 0
    var maxConcurrentInFlight = 0
    var responder: @Sendable ([String], VerifyBinding?) async throws -> AssetVerifyPresentReply

    init(
        capabilityError: Error? = nil,
        defaultBinding: VerifyBinding = makeBinding(),
        responder: (@Sendable ([String], VerifyBinding?) async throws -> AssetVerifyPresentReply)? = nil
    ) {
        self.capabilityError = capabilityError
        self.responder = responder ?? { hashes, _ in
            AssetVerifyPresentReply(verified: hashes, missing: [], binding: defaultBinding)
        }
    }

    func checkDesktopCapability() async throws {
        if let capabilityError {
            throw capabilityError
        }
    }

    func verifyPresent(hashes: [String], expectedBinding: VerifyBinding?) async throws -> AssetVerifyPresentReply {
        if let capabilityError {
            throw capabilityError
        }
        inFlight += 1
        maxConcurrentInFlight = max(maxConcurrentInFlight, inFlight)
        batchesRequested.append(hashes)
        expectedBindingsRequested.append(expectedBinding)
        defer { inFlight -= 1 }
        return try await responder(hashes, expectedBinding)
    }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivedWaiters: [CheckedContinuation<Void, Never>] = []
    private var arrivedCount = 0

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            arrivedCount += 1
            let pending = arrivedWaiters
            arrivedWaiters.removeAll()
            if open {
                lock.unlock()
                pending.forEach { $0.resume() }
                cont.resume()
                return
            }
            waiters.append(cont)
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    func waitUntilArrived() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if arrivedCount > 0 {
                lock.unlock()
                cont.resume()
                return
            }
            arrivedWaiters.append(cont)
            lock.unlock()
        }
    }

    func signal() {
        lock.lock()
        guard !open else {
            lock.unlock()
            return
        }
        open = true
        let list = waiters
        waiters.removeAll()
        lock.unlock()
        list.forEach { $0.resume() }
    }
}

private final class MockDeleter: SystemPhotoDeleting, @unchecked Sendable {
    var deletableFilter: @Sendable ([String]) -> Set<String>
    var versionChangedFilter: @Sendable ([SafeCleanupCandidate]) -> Set<String>
    var partialDeletedFilter: @Sendable ([String]) -> Set<String>
    var outcomesByBatchIndex: [SystemDeleteHandoffOutcome?]
    var errorOnBatchIndex: [Int: Error]
    var localPreHandoffFailure: (@Sendable (PreparedDeleteBatch) -> PreHandoffCheckFailure?)?
    var onPrepare: (@Sendable (Int, [String]) async -> Void)?
    var onBeforeDelete: (@Sendable (Int, [String]) async -> Void)?
    private(set) var deleteCalls: [[String]] = []
    private(set) var prepareCalls: [[String]] = []
    private(set) var discardedAttemptIds: [String] = []

    init(
        deletableFilter: @escaping @Sendable ([String]) -> Set<String> = { Set($0) },
        versionChangedFilter: @escaping @Sendable ([SafeCleanupCandidate]) -> Set<String> = { _ in [] },
        partialDeletedFilter: @escaping @Sendable ([String]) -> Set<String> = { Set($0) },
        outcomes: [SystemDeleteHandoffOutcome?] = [nil],
        errorOnBatchIndex: [Int: Error] = [:],
        localPreHandoffFailure: (@Sendable (PreparedDeleteBatch) -> PreHandoffCheckFailure?)? = nil,
        onPrepare: (@Sendable (Int, [String]) async -> Void)? = nil,
        onBeforeDelete: (@Sendable (Int, [String]) async -> Void)? = nil
    ) {
        self.deletableFilter = deletableFilter
        self.versionChangedFilter = versionChangedFilter
        self.partialDeletedFilter = partialDeletedFilter
        self.outcomesByBatchIndex = outcomes
        self.errorOnBatchIndex = errorOnBatchIndex
        self.localPreHandoffFailure = localPreHandoffFailure
        self.onPrepare = onPrepare
        self.onBeforeDelete = onBeforeDelete
    }

    func prepareDeleteBatch(
        _ candidates: [SafeCleanupCandidate],
        batchAttemptId: String
    ) async throws -> PreparedDeleteBatch {
        let ids = candidates.map(\.localIdentifier)
        let idx = prepareCalls.count
        prepareCalls.append(ids)
        if let onPrepare {
            await onPrepare(idx, ids)
        }
        let allowed = deletableFilter(ids)
        let changed = versionChangedFilter(candidates)
        var submitted: [SafeCleanupCandidate] = []
        var cannotDeleteCount = 0
        var versionChangedCount = 0
        for cand in candidates {
            if changed.contains(cand.localIdentifier) {
                versionChangedCount += 1
            } else if allowed.contains(cand.localIdentifier) {
                submitted.append(cand)
            } else {
                cannotDeleteCount += 1
            }
        }
        return PreparedDeleteBatch(
            batchAttemptId: batchAttemptId,
            submittedCandidates: submitted,
            skippedCannotDeleteCount: cannotDeleteCount,
            skippedVersionChangedCount: versionChangedCount,
            localToken: "tok-\(batchAttemptId)"
        )
    }

    func executePreparedDeleteBatch(
        _ prepared: PreparedDeleteBatch,
        preHandoffCheck: @Sendable () -> PreHandoffCheckFailure?
    ) async throws -> SystemDeleteHandoffOutcome {
        if let failure = preHandoffCheck() {
            return .abortedBeforeSystemCall(failure)
        }
        if let localFailure = localPreHandoffFailure?(prepared) {
            return .abortedBeforeSystemCall(localFailure)
        }
        let ids = prepared.submittedIds
        let idx = deleteCalls.count
        deleteCalls.append(ids)
        if let hook = onBeforeDelete {
            await hook(idx, ids)
        }
        if let err = errorOnBatchIndex[idx] {
            throw err
        }
        let configured: SystemDeleteHandoffOutcome? = idx < outcomesByBatchIndex.count
            ? outcomesByBatchIndex[idx]
            : outcomesByBatchIndex.last ?? nil
        switch configured {
        case .some(.abortedBeforeSystemCall(let failure)):
            return .abortedBeforeSystemCall(failure)
        case .some(.cancelled):
            return .cancelled
        case .some(.deleted(let explicit)):
            return .deleted(deletedIdentifiers: explicit)
        case .none:
            return .deleted(deletedIdentifiers: partialDeletedFilter(ids))
        }
    }

    func discardPreparedDeleteBatch(_ prepared: PreparedDeleteBatch) {
        discardedAttemptIds.append(prepared.batchAttemptId)
    }
}

private final class MockCommitter: SafeCleanupLedgerCommitting, @unchecked Sendable {
    private(set) var committedBatches: [[SafeCleanupCandidate]] = []
    var errorOnCommitIndex: [Int: Error] = [:]
    var onCommit: (@Sendable ([SafeCleanupCandidate]) -> Void)?

    func commitDeletedBatch(_ batch: [SafeCleanupCandidate]) throws {
        let idx = committedBatches.count
        if let err = errorOnCommitIndex[idx] {
            throw err
        }
        committedBatches.append(batch)
        onCommit?(batch)
    }
}

final class SafeCleanupWireAndExecutorTests: XCTestCase {
    func test2508EmptyDetailsAndReceiptCannotAuthorizeDeletion() async throws {
        let rig = try Rig()
        let photo = rig.photo(1, generation: 1)
        let hash = makeHash(0xa1)
        let order = try rig.store.insert(NewOrder(mediaId: photo.mediaId, sourceVersion: photo.sourceVersion,
            bucketId: photo.bucket, contentHash: hash, state: .transferring, pairingId: "e1"))
        try rig.store.transition(order.id, expected: [.transferring], to: .confirmed, countAttempt: false,
            contentHash: nil, advance: nil, scanTo: nil, audit: AuditRecord(eventId: "receipt", kind: AuditKinds.itemConfirmed,
            roundId: nil, occurredAtMs: 123, payload: ["receiptRef": "receipt"]))
        XCTAssertNotNil(try rig.current(1)?.confirmedAt)
        let details = try await rig.engine.syncItems()
        XCTAssertTrue(details.isEmpty)
        let binding = makeBinding(pairingId: "e1")
        let missing = Locked(false)
        let verifier = MockVerifier { hashes, _ in
            AssetVerifyPresentReply(verified: missing.get() ? [] : hashes, missing: missing.get() ? hashes : [], binding: binding)
        }
        let deleter = MockDeleter()
        let executor = SafeCleanupExecutor(verifier: verifier, deleter: deleter, ledgerCommitter: MockCommitter(),
                                           livePairingIdProvider: { binding.pairingId })
        let candidate = SafeCleanupCandidate(localIdentifier: photo.mediaId, orderIds: [order.id], source: .backedUpOrder,
                                             primaryHash: hash, estimatedBytes: photo.size)
        guard case .readyToDelete(let plan) = try await executor.verify(candidates: [candidate]) else { return XCTFail() }
        missing.set(true)
        do { _ = try await executor.executeDeletion(plan: plan); XCTFail("stale receipt authorized deletion") }
        catch let error as SafeCleanupError { XCTAssertEqual(error, .reverificationFailed(missingCount: 1)) }
        XCTAssertTrue(deleter.deleteCalls.isEmpty)
    }

    func testProtoConstantsAndWireSerdeDefaults() throws {
        XCTAssertEqual(SafeCleanupProto.capability, "asset.verify_present.bound.v1")
        XCTAssertEqual(SafeCleanupProto.legacyCapability, "asset.verify_present.v1")
        XCTAssertEqual(SafeCleanupProto.method, "asset.verify_present")
        XCTAssertEqual(SafeCleanupProto.verifyBatchMax, 200)
        XCTAssertEqual(SafeCleanupProto.verifyTimeoutMs, 15_000)
        XCTAssertEqual(SafeCleanupProto.deleteBatchMax, 5_000)
        XCTAssertEqual(SafeCleanupProto.maxReverifyRetriesPerBatch, 2)

        let h1 = makeHash(0xab)
        XCTAssertTrue(SafeCleanupProto.isValidLowerHex64(h1))
        XCTAssertFalse(SafeCleanupProto.isValidLowerHex64(h1.uppercased()))
        XCTAssertFalse(SafeCleanupProto.isValidLowerHex64(String(h1.dropLast())))

        // 无 expectedBinding 时必须省略 expected_binding 字段（与 Rust skip_serializing_if 对齐）
        let legacyReq = AssetVerifyPresentRequest(hashes: [h1])
        let legacyEncoded = try JSONEncoder().encode(legacyReq)
        let legacyString = String(decoding: legacyEncoded, as: UTF8.self)
        XCTAssertFalse(legacyString.contains("expected_binding"))
        let decodedLegacyReq = try JSONDecoder().decode(AssetVerifyPresentRequest.self, from: legacyEncoded)
        XCTAssertEqual(decodedLegacyReq, legacyReq)

        // 携带 expectedBinding 时精确按 snake_case 往返编解码
        let binding = makeBinding()
        let boundReq = AssetVerifyPresentRequest(hashes: [h1], expectedBinding: binding)
        let boundEncoded = try JSONEncoder().encode(boundReq)
        let boundString = String(decoding: boundEncoded, as: UTF8.self)
        XCTAssertTrue(boundString.contains("expected_binding"))
        XCTAssertTrue(boundString.contains("pairing_id"))
        XCTAssertTrue(boundString.contains("library_id"))
        XCTAssertTrue(boundString.contains("daemon_instance_id"))
        XCTAssertTrue(boundString.contains("root_fingerprint"))
        let decodedBoundReq = try JSONDecoder().decode(AssetVerifyPresentRequest.self, from: boundEncoded)
        XCTAssertEqual(decodedBoundReq, boundReq)

        let emptyReply = try JSONDecoder().decode(AssetVerifyPresentReply.self, from: Data("{}".utf8))
        XCTAssertEqual(emptyReply, AssetVerifyPresentReply(verified: [], missing: [], binding: nil))

        let boundReplyJson = """
        {"verified":["\(h1)"],"missing":[],"binding":{"pairing_id":"pair-1","library_id":"0123456789abcdef0123456789abcdef","daemon_instance_id":"fedcba9876543210fedcba9876543210","root_fingerprint":"\(String(repeating: "aa", count: 32))"}}
        """
        let decodedBoundReply = try JSONDecoder().decode(AssetVerifyPresentReply.self, from: Data(boundReplyJson.utf8))
        XCTAssertEqual(decodedBoundReply.verified, [h1])
        XCTAssertEqual(decodedBoundReply.missing, [])
        XCTAssertEqual(decodedBoundReply.binding, binding)

        // VerifyBinding.isValid 必须严格校核 32 位小写十六进制 library_id / daemon_instance_id 与 64 位小写十六进制 root_fingerprint
        XCTAssertTrue(binding.isValid)
        XCTAssertFalse(makeBinding(pairingId: "").isValid)
        XCTAssertFalse(makeBinding(libraryId: "not-hex-32").isValid)
        XCTAssertFalse(makeBinding(libraryId: "0123456789ABCDEF0123456789ABCDEF").isValid)
        XCTAssertFalse(makeBinding(daemonInstanceId: "short").isValid)
        XCTAssertFalse(makeBinding(rootFingerprint: "not-hex-64").isValid)
    }

    func testProtoVerifierCapabilityAndReplyValidationAndTimeout() async throws {
        let h1 = makeHash(0x01)
        let h2 = makeHash(0x02)
        let binding = makeBinding()

        // 旧桌面仅声明 asset.verify_present.v1（缺少 bound.v1）必须 Fail-Closed 抛 desktopLacksCapability 且 0 RPC
        var rpcCalled = false
        let legacyOnlyCapVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in
                rpcCalled = true
                return AssetVerifyPresentReply(verified: [h1], missing: [], binding: binding)
            },
            capabilitiesProvider: { ["timeline.v2", SafeCleanupProto.legacyCapability] }
        )
        do {
            _ = try await legacyOnlyCapVerifier.verifyPresent(hashes: [h1], expectedBinding: nil)
            XCTFail("expected desktopLacksCapability")
        } catch let error as SafeCleanupError {
            XCTAssertEqual(error, .desktopLacksCapability)
        }
        XCTAssertFalse(rpcCalled)

        // 返回缺少 binding 必须 Fail-Closed 抛 invalidReply
        let missingBindingVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in AssetVerifyPresentReply(verified: [h1], missing: [], binding: nil) },
            capabilitiesProvider: { [SafeCleanupProto.capability] }
        )
        do {
            _ = try await missingBindingVerifier.verifyPresent(hashes: [h1], expectedBinding: nil)
            XCTFail("expected invalidReply for nil binding")
        } catch let error as SafeCleanupError {
            if case .invalidReply = error {} else { XCTFail("unexpected \(error)") }
        }

        // 返回 binding != expectedBinding 必须 Fail-Closed 抛 bindingMismatch
        let driftedBinding = makeBinding(rootFingerprint: String(repeating: "bb", count: 32))
        let mismatchVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in AssetVerifyPresentReply(verified: [h1], missing: [], binding: driftedBinding) },
            capabilitiesProvider: { [SafeCleanupProto.capability] }
        )
        do {
            _ = try await mismatchVerifier.verifyPresent(hashes: [h1], expectedBinding: binding)
            XCTFail("expected bindingMismatch")
        } catch let error as SafeCleanupError {
            if case .bindingMismatch = error {} else { XCTFail("unexpected \(error)") }
        }

        // 返回重迭 / 漏 hash 必须 Fail-Closed
        let overlapVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in AssetVerifyPresentReply(verified: [h1], missing: [h1], binding: binding) },
            capabilitiesProvider: { [SafeCleanupProto.capability] }
        )
        do {
            _ = try await overlapVerifier.verifyPresent(hashes: [h1], expectedBinding: nil)
            XCTFail("expected invalidReply")
        } catch let error as SafeCleanupError {
            if case .invalidReply = error {} else { XCTFail("unexpected \(error)") }
        }

        let missingReturnVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in AssetVerifyPresentReply(verified: [h1], missing: [], binding: binding) },
            capabilitiesProvider: { [SafeCleanupProto.capability] }
        )
        do {
            _ = try await missingReturnVerifier.verifyPresent(hashes: [h1, h2], expectedBinding: nil)
            XCTFail("expected invalidReply")
        } catch let error as SafeCleanupError {
            if case .invalidReply = error {} else { XCTFail("unexpected \(error)") }
        }

        // 超时 Fail-Closed：用可控时钟信号 + 不响应取消的 RPC 替身证明调用方在超时一刻立刻返回，且迟到回复安全丢弃
        let clockGate = AsyncGate()
        let rpcReleaseGate = AsyncGate()
        let lateReplyArrived = AsyncGate()
        let timeoutVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in
                await rpcReleaseGate.wait()
                lateReplyArrived.signal()
                return AssetVerifyPresentReply(verified: [h1], missing: [], binding: binding)
            },
            capabilitiesProvider: { [SafeCleanupProto.capability] },
            timeoutMs: 5_000,
            sleep: { _ in
                await clockGate.wait()
            }
        )
        let pendingVerify = Task {
            try await timeoutVerifier.verifyPresent(hashes: [h1])
        }
        await clockGate.waitUntilArrived()
        await rpcReleaseGate.waitUntilArrived()
        clockGate.signal()
        do {
            _ = try await pendingVerify.value
            XCTFail("expected timedOut")
        } catch let error as SafeCleanupError {
            XCTAssertEqual(error, .timedOut)
        }
        rpcReleaseGate.signal()
        await lateReplyArrived.wait()

        // NotPaired 触发配对吊销回调
        final class Box: @unchecked Sendable { var called = false }
        let box = Box()
        let notPairedVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in
                throw ProtoRejection(
                    method: SafeCleanupProto.method,
                    error: RespError(code: "NOT_PAIRED", msgKey: "err.not_paired", reason: ProtoReason.notPaired.rawValue)
                )
            },
            capabilitiesProvider: { [SafeCleanupProto.capability] },
            onPairingRejected: { err in
                if err == .notPaired { box.called = true }
            }
        )
        do {
            _ = try await notPairedVerifier.verifyPresent(hashes: [h1])
            XCTFail("expected notPaired")
        } catch let error as SafeCleanupError {
            XCTAssertEqual(error, .notPaired)
        }
        XCTAssertTrue(box.called)
    }

    func testFilterRulesINV5INV6INVM39INVM311() {
        let dayMs: Int64 = 86_400_000
        let nowMs: Int64 = 1_800_000_000_000

        // 1. folder:* 永不进候选
        let folderItem = SafeCleanupRawCandidate(
            localIdentifier: "folder:abc/1.jpg",
            sourceIdentifier: "folder:abc/1.jpg",
            source: .backedUpOrder,
            primaryHash: makeHash(0x01),
            orderConfirmed: true,
            creationDateMs: nowMs - 60 * dayMs,
            canDelete: true,
            estimatedBytes: 1_000,
            isFolderSource: true
        )

        // 2. locallyAvailable == false 的 iCloud 优化图 MUST 保留（INV-M3-9）
        let cloudOptimizedOld = SafeCleanupRawCandidate(
            localIdentifier: "id-cloud",
            orderId: 11,
            source: .backedUpOrder,
            primaryHash: makeHash(0x02),
            orderConfirmed: true,
            creationDateMs: nowMs - 45 * dayMs,
            isFavorite: false,
            locallyAvailable: false,
            canDelete: true,
            estimatedBytes: 2_000
        )

        // 3. canDelete == false 必须剔除（INV-M3-9）
        let readOnlyItem = SafeCleanupRawCandidate(
            localIdentifier: "id-nodelete",
            orderId: 12,
            source: .backedUpOrder,
            primaryHash: makeHash(0x03),
            orderConfirmed: true,
            creationDateMs: nowMs - 45 * dayMs,
            locallyAvailable: true,
            canDelete: false,
            estimatedBytes: 3_000
        )

        // 4. Live Photo 缺失 companionHash 或未 CONFIRMED 必须剔除（INV-5）
        let brokenLive = SafeCleanupRawCandidate(
            localIdentifier: "id-broken-live",
            orderId: 13,
            source: .backedUpOrder,
            primaryHash: makeHash(0x04),
            orderConfirmed: true,
            isLivePhoto: true,
            companionConfirmed: false,
            companionHash: makeHash(0x05),
            creationDateMs: nowMs - 45 * dayMs,
            canDelete: true,
            estimatedBytes: 4_000
        )

        // 5. INV-M3-11: 老图但 5 天前通过 SavedToGallery 回存 -> protectAnchorTime 受 30 天保护
        let savedRecentlyOrder = SafeCleanupRawCandidate(
            localIdentifier: "id-saved-recent",
            orderId: 14,
            source: .backedUpOrder,
            primaryHash: makeHash(0x06),
            orderConfirmed: true,
            creationDateMs: nowMs - 90 * dayMs,
            canDelete: true,
            estimatedBytes: 5_000
        )
        let savedRecentlyEntry = SafeCleanupRawCandidate(
            localIdentifier: "id-saved-recent",
            source: .savedToGallery,
            primaryHash: makeHash(0x06),
            orderConfirmed: true,
            creationDateMs: nowMs - 90 * dayMs,
            savedAtMs: nowMs - 5 * dayMs,
            canDelete: true,
            estimatedBytes: 5_000
        )

        // 6. INV-M3-11: 老图但 3 天前在相册里被修图编辑（hasAdjustmentData == true）-> 受 30 天保护
        let editedRecently = SafeCleanupRawCandidate(
            localIdentifier: "id-edited-recent",
            orderId: 15,
            source: .backedUpOrder,
            primaryHash: makeHash(0x07),
            orderConfirmed: true,
            creationDateMs: nowMs - 100 * dayMs,
            hasAdjustmentData: true,
            modificationDateMs: nowMs - 3 * dayMs,
            canDelete: true,
            estimatedBytes: 6_000
        )

        // 7. 老收藏图：默认被保护，开开关后可见（INV-6）
        let oldFavorite = SafeCleanupRawCandidate(
            localIdentifier: "id-fav",
            orderId: 16,
            source: .backedUpOrder,
            primaryHash: makeHash(0x08),
            orderConfirmed: true,
            creationDateMs: nowMs - 50 * dayMs,
            isFavorite: true,
            canDelete: true,
            estimatedBytes: 7_000
        )

        // 8. 正常完整实况老图
        let validLive = SafeCleanupRawCandidate(
            localIdentifier: "id-valid-live",
            orderId: 17,
            source: .backedUpOrder,
            primaryHash: makeHash(0x09),
            orderConfirmed: true,
            isLivePhoto: true,
            companionConfirmed: true,
            companionHash: makeHash(0x0a),
            creationDateMs: nowMs - 60 * dayMs,
            canDelete: true,
            estimatedBytes: 8_000
        )

        let raw = [
            folderItem,
            cloudOptimizedOld,
            readOnlyItem,
            brokenLive,
            savedRecentlyOrder,
            savedRecentlyEntry,
            editedRecently,
            oldFavorite,
            validLive,
        ]

        let defaultResult = SafeCleanupFilter.evaluate(
            rawCandidates: raw,
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .days30, includeFavorites: false),
            nowMs: nowMs
        )
        XCTAssertEqual(Set(defaultResult.eligible.map(\.localIdentifier)), ["id-cloud", "id-valid-live"])
        XCTAssertEqual(defaultResult.cloudOptimizedCount, 1)
        XCTAssertTrue(defaultResult.hasCloudOptimizedItems)
        XCTAssertEqual(defaultResult.excludedByFolderSourceCount, 1)
        XCTAssertEqual(defaultResult.excludedByCannotDeleteCount, 1)
        XCTAssertEqual(defaultResult.excludedByIncompleteLivePhotoCount, 1)
        XCTAssertEqual(defaultResult.excludedByTimeWindowCount, 2)
        XCTAssertEqual(defaultResult.excludedByFavoriteCount, 1)

        // 开启「包含收藏」并切到「全部时间」：id-saved-recent、id-edited-recent、id-fav 也进入，folder/cannotDelete/incompleteLive 仍被拦截
        let allIncludeFav = SafeCleanupFilter.evaluate(
            rawCandidates: raw,
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .all, includeFavorites: true),
            nowMs: nowMs
        )
        XCTAssertEqual(
            Set(allIncludeFav.eligible.map(\.localIdentifier)),
            ["id-cloud", "id-valid-live", "id-saved-recent", "id-edited-recent", "id-fav"]
        )
        let mergedSaved = allIncludeFav.eligible.first { $0.localIdentifier == "id-saved-recent" }
        XCTAssertEqual(mergedSaved?.source, .both)
        XCTAssertEqual(mergedSaved?.orderIds, [14])
        XCTAssertEqual(allIncludeFav.favoriteIncludedCount, 1)
    }

    func testExecutorSerialVerifyLivePairCheckAndMidBatchCancelCommit() async throws {
        // 1. 超过 200 hashes 严格串行分批
        var many: [SafeCleanupCandidate] = []
        for idx in 0..<250 {
            let h = String(format: "%064x", idx + 1)
            many.append(
                SafeCleanupCandidate(
                    localIdentifier: "id-\(idx)",
                    orderIds: [Int64(idx + 1)],
                    source: .backedUpOrder,
                    primaryHash: h,
                    estimatedBytes: 100
                )
            )
        }
        let binding = makeBinding()
        let verifier = MockVerifier(defaultBinding: binding)
        let executor = SafeCleanupExecutor(
            verifier: verifier,
            deleter: MockDeleter(),
            ledgerCommitter: MockCommitter(),
            livePairingIdProvider: { binding.pairingId }
        )
        let outcome = try await executor.verify(candidates: many)
        XCTAssertEqual(verifier.maxConcurrentInFlight, 1)
        XCTAssertEqual(verifier.batchesRequested.map(\.count), [200, 50])
        XCTAssertEqual(verifier.expectedBindingsRequested, [nil, binding])
        guard case .readyToDelete(let bigPlan) = outcome else {
            return XCTFail("expected readyToDelete")
        }
        XCTAssertEqual(bigPlan.verifiedCandidates.count, 250)
        XCTAssertEqual(bigPlan.binding, binding)

        // 2. 实况照片 companionHash 落在 missing 时，整张实况必须被剔除
        let pHash = makeHash(0x11)
        let cHash = makeHash(0x12)
        let liveCand = SafeCleanupCandidate(
            localIdentifier: "live-1",
            orderIds: [99],
            source: .backedUpOrder,
            primaryHash: pHash,
            isLivePhoto: true,
            companionHash: cHash,
            estimatedBytes: 500
        )
        let stillHash = makeHash(0x13)
        let stillCand = SafeCleanupCandidate(
            localIdentifier: "still-1",
            orderIds: [100],
            source: .backedUpOrder,
            primaryHash: stillHash,
            estimatedBytes: 200
        )
        let partialVerifier = MockVerifier { hashes, _ in
            AssetVerifyPresentReply(
                verified: hashes.filter { $0 != cHash },
                missing: hashes.contains(cHash) ? [cHash] : [],
                binding: binding
            )
        }
        final class BatchHookState: @unchecked Sendable {
            var batch1CommittedBeforeBatch2 = false
        }
        let hookState = BatchHookState()
        let committer = MockCommitter()
        let deleter = MockDeleter(
            deletableFilter: { ids in Set(ids.filter { $0 != "id-skip-del" }) },
            outcomes: [nil, .cancelled, nil],
            onBeforeDelete: { batchIndex, _ in
                // Item 9: 第 2 批 deleteAssets 刚进入时，第 1 批必须已经落盘提交完毕
                if batchIndex == 1 {
                    hookState.batch1CommittedBeforeBatch2 = (committer.committedBatches.count == 1 && committer.committedBatches[0].map(\.localIdentifier) == ["id-1", "id-2"])
                }
            }
        )
        let partialExec = SafeCleanupExecutor(
            verifier: partialVerifier,
            deleter: deleter,
            ledgerCommitter: committer,
            livePairingIdProvider: { binding.pairingId },
            verifyBatchMax: 200,
            deleteBatchMax: 2
        )
        let partialOutcome = try await partialExec.verify(candidates: [liveCand, stillCand])
        guard case .needsPartialConfirmation(let partialPlan) = partialOutcome else {
            return XCTFail("expected needsPartialConfirmation")
        }
        XCTAssertEqual(partialPlan.skippedMissingCount, 1)
        XCTAssertEqual(partialPlan.verifiedCandidates.map(\.localIdentifier), ["still-1"])
        XCTAssertEqual(partialPlan.binding, binding)

        // 3. 多批删除：批1删2张并立即落账；批2第1张瞬间失去 canDelete 权限，批2弹出时已核批1落账、批2用户取消 -> 批1已落账保留，批2未落账，批3未触发
        let batchItems: [SafeCleanupCandidate] = [
            SafeCleanupCandidate(localIdentifier: "id-1", orderIds: [1], source: .backedUpOrder, primaryHash: makeHash(0x21), estimatedBytes: 100),
            SafeCleanupCandidate(localIdentifier: "id-2", orderIds: [2], source: .backedUpOrder, primaryHash: makeHash(0x22), estimatedBytes: 200),
            SafeCleanupCandidate(localIdentifier: "id-skip-del", orderIds: [3], source: .backedUpOrder, primaryHash: makeHash(0x23), estimatedBytes: 300),
            SafeCleanupCandidate(localIdentifier: "id-4", orderIds: [4], source: .backedUpOrder, primaryHash: makeHash(0x24), estimatedBytes: 400),
            SafeCleanupCandidate(localIdentifier: "id-5", orderIds: [5], source: .backedUpOrder, primaryHash: makeHash(0x25), estimatedBytes: 500),
        ]
        let batchPlan = SafeCleanupVerifiedPlan(verifiedCandidates: batchItems, skippedMissingCount: 0, binding: binding)
        var progresses: [SafeCleanupBatchProgress] = []
        let execResult = try await partialExec.executeDeletion(plan: batchPlan) { p in
            progresses.append(p)
        }
        XCTAssertTrue(hookState.batch1CommittedBeforeBatch2)
        XCTAssertEqual(progresses, [
            SafeCleanupBatchProgress(currentBatch: 1, totalBatches: 3),
            SafeCleanupBatchProgress(currentBatch: 2, totalBatches: 3),
        ])
        XCTAssertEqual(deleter.deleteCalls, [["id-1", "id-2"], ["id-4"]])
        XCTAssertEqual(committer.committedBatches.count, 1)
        XCTAssertEqual(committer.committedBatches[0].map(\.localIdentifier), ["id-1", "id-2"])
        XCTAssertEqual(execResult.deletedCount, 2)
        XCTAssertEqual(execResult.freedBytes, 300)
        XCTAssertEqual(execResult.committedBatches, 1)
        XCTAssertEqual(execResult.totalBatches, 3)
        XCTAssertEqual(execResult.skippedCannotDeleteCount, 1)
        XCTAssertTrue(execResult.cancelledMidWay)
    }

    func testEntryProjectionAndReviewPromptPolicyAndPrefsPersistence() throws {
        // Global entry visibility rules
        XCTAssertEqual(
            SafeCleanupEntryProjection.globalEntryState(
                isDemo: true, isPaired: true, role: .member, desktopCapability: .supported, isOnline: true, estimatedBytes: 100
            ),
            .hidden
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.globalEntryState(
                isDemo: false, isPaired: true, role: .viewer, desktopCapability: .supported, isOnline: true, estimatedBytes: 100
            ),
            .hidden
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.globalEntryState(
                isDemo: false, isPaired: true, role: .guest, desktopCapability: .supported, isOnline: true, estimatedBytes: 100
            ),
            .hidden
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.globalEntryState(
                isDemo: false, isPaired: true, role: .unknown, desktopCapability: .supported, isOnline: true, estimatedBytes: 100
            ),
            .hidden
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.globalEntryState(
                isDemo: false, isPaired: true, role: .member, desktopCapability: .unknown, isOnline: true, estimatedBytes: 100
            ),
            .disabledPendingCapability(estimatedBytes: 100)
        )
        XCTAssertEqual(CleanupPeerRole.fromWireRole("member"), .member)
        XCTAssertEqual(CleanupPeerRole.fromWireRole("viewer"), .viewer)
        XCTAssertEqual(CleanupPeerRole.fromWireRole("guest"), .guest)
        XCTAssertEqual(CleanupPeerRole.fromWireRole("admin"), .unknown)
        XCTAssertEqual(
            SafeCleanupEntryProjection.globalEntryState(
                isDemo: false, isPaired: true, role: .member, desktopCapability: .unsupported, isOnline: true, estimatedBytes: 100
            ),
            .disabledUpgradeDesktop
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.globalEntryState(
                isDemo: false, isPaired: true, role: .member, desktopCapability: .supported, isOnline: false, estimatedBytes: 100
            ),
            .disabledOffline(estimatedBytes: 100)
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.globalEntryState(
                isDemo: false, isPaired: true, role: .member, desktopCapability: .supported, isOnline: true, estimatedBytes: 512
            ),
            .enabled(estimatedBytes: 512)
        )

        // Album detail entry rules: shared/remote hidden, folder read-only, local source album enabled
        XCTAssertEqual(
            SafeCleanupEntryProjection.albumDetailEntryKind(
                isDemo: false, isPaired: true, role: .member,
                albumId: "shared-1", albumKind: "shared", isLocalDeviceAlbum: true,
                desktopCapability: .supported, isOnline: true, estimatedBytes: 100
            ),
            .hidden
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.albumDetailEntryKind(
                isDemo: false, isPaired: true, role: .member,
                albumId: "src-remote", albumKind: "source", isLocalDeviceAlbum: false,
                desktopCapability: .supported, isOnline: true, estimatedBytes: 100
            ),
            .hidden
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.albumDetailEntryKind(
                isDemo: false, isPaired: true, role: .member,
                albumId: "folder:abc", albumKind: "source", isLocalDeviceAlbum: true,
                desktopCapability: .supported, isOnline: true, estimatedBytes: 100
            ),
            .folderReadOnlySummary
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.albumDetailEntryKind(
                isDemo: false, isPaired: true, role: .member,
                albumId: "local-1", albumKind: "source", isLocalDeviceAlbum: true,
                desktopCapability: .supported, isOnline: true, estimatedBytes: 100
            ),
            .cleanupEntry(.enabled(estimatedBytes: 100))
        )

        // Mandatory notice presentation
        XCTAssertEqual(
            SafeCleanupEntryProjection.noticePresentation(hasCloudOptimizedItems: true).cloudNoticeSeverity,
            .highVisibilityWarning
        )
        XCTAssertEqual(
            SafeCleanupEntryProjection.noticePresentation(hasCloudOptimizedItems: false).cloudNoticeSeverity,
            .standard
        )

        // ReviewPromptPolicy cleanup review gate + backwards compatible decode + prefs persistence
        XCTAssertGreaterThanOrEqual(ReviewPromptPolicy.cleanupReviewDelayMs, 1_500)
        XCTAssertLessThanOrEqual(ReviewPromptPolicy.cleanupReviewDelayMs, 2_000)

        let legacyJson = Data("{\"bannerRated\":false,\"bannerDismissed\":false,\"moreEntryTapped\":true}".utf8)
        let decodedLegacy = try JSONDecoder().decode(ReviewPromptState.self, from: legacyJson)
        XCTAssertFalse(decodedLegacy.cleanupReviewRequested)
        XCTAssertTrue(decodedLegacy.isSuppressed)

        XCTAssertTrue(ReviewPromptPolicy.shouldRequestCleanupReview(
            .init(isDemo: false, deletedCount: 1, hadError: false, cancelled: false, state: ReviewPromptState())
        ))
        XCTAssertFalse(ReviewPromptPolicy.shouldRequestCleanupReview(
            .init(isDemo: true, deletedCount: 1, hadError: false, cancelled: false, state: ReviewPromptState())
        ))
        XCTAssertFalse(ReviewPromptPolicy.shouldRequestCleanupReview(
            .init(isDemo: false, deletedCount: 0, hadError: false, cancelled: false, state: ReviewPromptState())
        ))
        XCTAssertFalse(ReviewPromptPolicy.shouldRequestCleanupReview(
            .init(isDemo: false, deletedCount: 2, hadError: true, cancelled: false, state: ReviewPromptState())
        ))
        XCTAssertFalse(ReviewPromptPolicy.shouldRequestCleanupReview(
            .init(isDemo: false, deletedCount: 2, hadError: false, cancelled: true, state: ReviewPromptState())
        ))
        XCTAssertFalse(ReviewPromptPolicy.shouldRequestCleanupReview(
            .init(isDemo: false, deletedCount: 2, hadError: false, cancelled: false, state: ReviewPromptState(bannerDismissed: true))
        ))

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("review-prefs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let prefs = ReviewPromptPrefs(directory: tmpDir)
        try prefs.markCleanupReviewRequested()
        let reloaded = prefs.state()
        XCTAssertTrue(reloaded.cleanupReviewRequested)
        XCTAssertTrue(reloaded.isSuppressed)
        XCTAssertFalse(ReviewPromptPolicy.shouldRequestCleanupReview(
            .init(isDemo: false, deletedCount: 5, hadError: false, cancelled: false, state: reloaded)
        ))
    }

    func testFailClosedZeroDeletionsOnTimeoutAndDesktopRejections() async throws {
        let cand = SafeCleanupCandidate(
            localIdentifier: "fail-closed-id",
            orderIds: [77],
            source: .backedUpOrder,
            primaryHash: makeHash(0x33),
            estimatedBytes: 1_024
        )
        let deleter = MockDeleter()
        let committer = MockCommitter()

        // 1. Timeout (controllable clock gate + uncooperative RPC that ignores cancellation)
        let failClosedClockGate = AsyncGate()
        let failClosedRpcHold = AsyncGate()
        let failClosedDeleter = MockDeleter()
        let failClosedCommitter = MockCommitter()
        let binding = makeBinding()
        let timeoutVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in
                await failClosedRpcHold.wait()
                return AssetVerifyPresentReply(verified: [cand.primaryHash], missing: [], binding: binding)
            },
            capabilitiesProvider: { [SafeCleanupProto.capability] },
            timeoutMs: 5_000,
            sleep: { _ in
                await failClosedClockGate.wait()
            }
        )
        let timeoutExecutor = SafeCleanupExecutor(
            verifier: timeoutVerifier,
            deleter: failClosedDeleter,
            ledgerCommitter: failClosedCommitter,
            livePairingIdProvider: { binding.pairingId }
        )
        let verifyTask = Task {
            try await timeoutExecutor.verify(candidates: [cand])
        }
        await failClosedClockGate.waitUntilArrived()
        await failClosedRpcHold.waitUntilArrived()
        failClosedClockGate.signal()
        do {
            _ = try await verifyTask.value
            XCTFail("expected timedOut")
        } catch let error as SafeCleanupError {
            XCTAssertEqual(error, .timedOut)
        }
        failClosedRpcHold.signal()
        XCTAssertTrue(failClosedDeleter.deleteCalls.isEmpty)
        XCTAssertTrue(failClosedCommitter.committedBatches.isEmpty)

        // 2. LibraryUnavailable / NotPaired / RoleForbidden
        let rejectionCases: [(reason: String, code: String, expected: SafeCleanupError)] = [
            (ProtoReason.libraryUnavailable.rawValue, "LIBRARY_UNAVAILABLE", .libraryUnavailable),
            (ProtoReason.notPaired.rawValue, "NOT_PAIRED", .notPaired),
            (ProtoReason.roleForbidden.rawValue, "ROLE_FORBIDDEN", .roleForbidden),
        ]
        for testCase in rejectionCases {
            let rejVerifier = ProtoSafeCleanupVerifier(
                invokeRPC: { _, _ in
                    throw ProtoRejection(
                        method: SafeCleanupProto.method,
                        error: RespError(code: testCase.code, msgKey: "err.\(testCase.code.lowercased())", reason: testCase.reason)
                    )
                },
                capabilitiesProvider: { [SafeCleanupProto.capability] }
            )
            let exec = SafeCleanupExecutor(verifier: rejVerifier, deleter: deleter, ledgerCommitter: committer)
            do {
                _ = try await exec.verify(candidates: [cand])
                XCTFail("expected \(testCase.expected)")
            } catch let error as SafeCleanupError {
                XCTAssertEqual(error, testCase.expected)
            }
        }

        XCTAssertTrue(deleter.deleteCalls.isEmpty)
        XCTAssertTrue(committer.committedBatches.isEmpty)
    }

    func testOfflineMetadataIndexAllBytesByHash() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("offline-bytes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let index = try OfflineMetadataIndex(directory: tmpDir, logger: NoopLogger())
        let h1 = makeHash(0x41)
        let h2 = makeHash(0x42)
        try index.upsertAssets([
            OfflineAssetRecord(hash: h1, takenAt: 1_700_000_000, mediaType: "image/jpeg", width: 100, height: 100, bytes: 12_345, durationMs: nil, thumbhash: nil, srcDevice: nil),
            OfflineAssetRecord(hash: h2, takenAt: 1_700_000_001, mediaType: "video/mp4", width: 100, height: 100, bytes: 0, durationMs: 1000, thumbhash: nil, srcDevice: nil),
        ])
        let bytesMap = try index.allBytesByHash()
        XCTAssertEqual(bytesMap[h1], 12_345)
        XCTAssertNil(bytesMap[h2])
    }

    func testAtomicFilterMergingEditedSavedRejectionAndMixedRecordOrder() {
        let nowMs: Int64 = 1_800_000_000_000
        let oldCreationMs = nowMs - 90 * 86_400_000

        // Item 5: 实况照片不能用记录 A 的主图去混拼记录 B 的 companionConfirmed
        let badLiveA = SafeCleanupRawCandidate(
            localIdentifier: "live-mix",
            orderId: 1,
            source: .backedUpOrder,
            primaryHash: makeHash(0x10),
            orderConfirmed: true,
            isLivePhoto: true,
            companionConfirmed: false,
            companionHash: makeHash(0x11),
            creationDateMs: oldCreationMs
        )
        let incompleteSavedB = SafeCleanupRawCandidate(
            localIdentifier: "live-mix",
            source: .savedToGallery,
            primaryHash: makeHash(0x10),
            orderConfirmed: true,
            isLivePhoto: true,
            companionConfirmed: true,
            companionHash: nil,
            creationDateMs: oldCreationMs
        )
        let mixRejected = SafeCleanupFilter.evaluate(
            rawCandidates: [badLiveA, incompleteSavedB],
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .all, includeFavorites: true),
            nowMs: nowMs
        )
        XCTAssertTrue(mixRejected.eligible.isEmpty)
        XCTAssertEqual(mixRejected.excludedByIncompleteLivePhotoCount, 1)

        // Item 6: 版本不匹配订单 A (badHash) + 合格存回记录 B (goodHash) 无论传入顺序如何，必须只用 goodHash，不可借 B 放行 A
        let badHash = makeHash(0xaa)
        let goodHash = makeHash(0xbb)
        let badOrderA = SafeCleanupRawCandidate(
            localIdentifier: "id-order-mix",
            orderId: 50,
            source: .backedUpOrder,
            primaryHash: badHash,
            orderConfirmed: true,
            sourceVersionMatches: false,
            creationDateMs: oldCreationMs,
            expectedSourceVersion: "v-old"
        )
        let validSavedB = SafeCleanupRawCandidate(
            localIdentifier: "id-order-mix",
            source: .savedToGallery,
            primaryHash: goodHash,
            orderConfirmed: true,
            sourceVersionMatches: true,
            creationDateMs: oldCreationMs,
            requiresUneditedAsset: true
        )
        let resAB = SafeCleanupFilter.evaluate(
            rawCandidates: [badOrderA, validSavedB],
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .all, includeFavorites: true),
            nowMs: nowMs
        )
        let resBA = SafeCleanupFilter.evaluate(
            rawCandidates: [validSavedB, badOrderA],
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .all, includeFavorites: true),
            nowMs: nowMs
        )
        XCTAssertEqual(resAB.eligible.first?.primaryHash, goodHash)
        XCTAssertEqual(resBA.eligible.first?.primaryHash, goodHash)
        XCTAssertEqual(resAB.eligible.first?.hashesToUnbind, [goodHash])
        XCTAssertEqual(resAB.eligible.first?.orderIds, [])
        XCTAssertEqual(resAB.eligible.first?.requiresUneditedAsset, true)

        // Item 15: 已编辑存回照片即使在 .all 档位下也必须被排除
        let editedSaved = SafeCleanupRawCandidate(
            localIdentifier: "id-edited-saved",
            source: .savedToGallery,
            primaryHash: makeHash(0xcc),
            orderConfirmed: true,
            sourceVersionMatches: false,
            creationDateMs: oldCreationMs,
            hasAdjustmentData: true,
            requiresUneditedAsset: true
        )
        let editedOut = SafeCleanupFilter.evaluate(
            rawCandidates: [editedSaved],
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .all, includeFavorites: true),
            nowMs: nowMs
        )
        XCTAssertTrue(editedOut.eligible.isEmpty)
        XCTAssertEqual(editedOut.excludedByUnconfirmedOrMissingCount, 1)
    }

    func testExecutorVersionRecheckPartialDeleteOutcomeAndBatch2ErrorPreservation() async throws {
        let c1 = SafeCleanupCandidate(localIdentifier: "id-1", orderIds: [1], source: .backedUpOrder, primaryHash: makeHash(0x61), estimatedBytes: 100, expectedSourceVersion: "v1")
        let c2 = SafeCleanupCandidate(localIdentifier: "id-2", orderIds: [2], source: .backedUpOrder, primaryHash: makeHash(0x62), estimatedBytes: 200, expectedSourceVersion: "v2")
        let c3 = SafeCleanupCandidate(localIdentifier: "id-3", orderIds: [3], source: .backedUpOrder, primaryHash: makeHash(0x63), estimatedBytes: 300, expectedSourceVersion: "v3")
        let c4 = SafeCleanupCandidate(localIdentifier: "id-4", orderIds: [4], source: .backedUpOrder, primaryHash: makeHash(0x64), estimatedBytes: 400, expectedSourceVersion: "v4")

        // Item 2 & 4: id-2 在删除前一刻版本变化被跳过；批 1 提交 [id-1]；deleteAssets 返回只实际删除 id-1 的部分集合
        let binding = makeBinding()
        let verifier = MockVerifier(defaultBinding: binding)
        let deleter1 = MockDeleter(
            versionChangedFilter: { cands in Set(cands.filter { $0.expectedSourceVersion == "v2" }.map(\.localIdentifier)) },
            partialDeletedFilter: { ids in Set(ids.filter { $0 != "id-3" }) }
        )
        let committer1 = MockCommitter()
        let exec1 = SafeCleanupExecutor(
            verifier: verifier,
            deleter: deleter1,
            ledgerCommitter: committer1,
            livePairingIdProvider: { binding.pairingId },
            deleteBatchMax: 3
        )
        let plan1 = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2, c3], skippedMissingCount: 0, binding: binding)
        let res1 = try await exec1.executeDeletion(plan: plan1)
        XCTAssertEqual(res1.deletedCount, 1)
        XCTAssertEqual(res1.systemDeletedCount, 1)
        XCTAssertFalse(res1.ledgerCommitFailed)
        XCTAssertEqual(res1.freedBytes, 100)
        XCTAssertEqual(res1.skippedVersionChangedCount, 1)
        XCTAssertEqual(res1.skippedCannotDeleteCount, 1)
        XCTAssertEqual(committer1.committedBatches.flatMap { $0 }.map(\.localIdentifier), ["id-1"])

        // Item 3: 批 1 已删 2 张并落账，批 2 deleteAssets 抛错 -> partialDeletionFailed 携带 completed(deletedCount: 2) 且 shouldRequestCleanupReview 拒绝
        let deleter2 = MockDeleter(
            outcomes: [nil, nil],
            errorOnBatchIndex: [1: SafeCleanupError.deletionFailed("disk failure")]
        )
        let committer2 = MockCommitter()
        let exec2 = SafeCleanupExecutor(
            verifier: verifier,
            deleter: deleter2,
            ledgerCommitter: committer2,
            livePairingIdProvider: { binding.pairingId },
            deleteBatchMax: 2
        )
        let plan2 = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2, c3, c4], skippedMissingCount: 0, binding: binding)
        do {
            _ = try await exec2.executeDeletion(plan: plan2)
            XCTFail("expected partialDeletionFailed")
        } catch let SafeCleanupError.partialDeletionFailed(completed, reason) {
            XCTAssertEqual(completed.deletedCount, 2)
            XCTAssertEqual(completed.freedBytes, 300)
            XCTAssertEqual(completed.committedBatches, 1)
            XCTAssertFalse(reason.isEmpty)
            XCTAssertFalse(ReviewPromptPolicy.shouldRequestCleanupReview(
                .init(isDemo: false, deletedCount: completed.deletedCount, hadError: true, cancelled: false, state: ReviewPromptState())
            ))
        }
        XCTAssertEqual(committer2.committedBatches.flatMap { $0 }.map(\.localIdentifier), ["id-1", "id-2"])
    }

    func testTaskCancellationBetweenVerificationAndBatchesCommitsInFlightBatchOnly() async throws {
        // Item 17: 核验途中取消返回 CancellationError；第 1 批删除弹窗在途取消仍完整落账第 1 批并停止第 2 批
        let binding = makeBinding()
        let verifyHold = AsyncGate()
        let verifier = MockVerifier { hashes, _ in
            await verifyHold.wait()
            try Task.checkCancellation()
            return AssetVerifyPresentReply(verified: hashes, missing: [], binding: binding)
        }
        let c1 = SafeCleanupCandidate(localIdentifier: "c-1", orderIds: [1], source: .backedUpOrder, primaryHash: makeHash(0x71), estimatedBytes: 100)
        let c2 = SafeCleanupCandidate(localIdentifier: "c-2", orderIds: [2], source: .backedUpOrder, primaryHash: makeHash(0x72), estimatedBytes: 200)

        let deleter1 = MockDeleter()
        let committer1 = MockCommitter()
        let exec1 = SafeCleanupExecutor(
            verifier: verifier,
            deleter: deleter1,
            ledgerCommitter: committer1,
            livePairingIdProvider: { binding.pairingId },
            deleteBatchMax: 1
        )
        let verifyTask = Task {
            try await exec1.verify(candidates: [c1, c2])
        }
        await verifyHold.waitUntilArrived()
        verifyTask.cancel()
        verifyHold.signal()
        do {
            _ = try await verifyTask.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        XCTAssertTrue(deleter1.deleteCalls.isEmpty)

        // 批 1 系统删除正在进行时取消父 Task：批 1 必须落账，批 2 绝不触发
        let batch1DeleteGate = AsyncGate()
        let deleter2 = MockDeleter(
            onBeforeDelete: { idx, _ in
                if idx == 0 {
                    await batch1DeleteGate.wait()
                }
            }
        )
        let committer2 = MockCommitter()
        let exec2 = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: deleter2,
            ledgerCommitter: committer2,
            livePairingIdProvider: { binding.pairingId },
            deleteBatchMax: 1
        )
        let plan = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2], skippedMissingCount: 0, binding: binding)
        let deleteTask = Task {
            try await exec2.executeDeletion(plan: plan)
        }
        await batch1DeleteGate.waitUntilArrived()
        deleteTask.cancel()
        batch1DeleteGate.signal()
        let res = try await deleteTask.value
        XCTAssertTrue(res.cancelledMidWay)
        XCTAssertEqual(res.deletedCount, 1)
        XCTAssertEqual(deleter2.deleteCalls, [["c-1"]])
        XCTAssertEqual(committer2.committedBatches.count, 1)
        XCTAssertEqual(committer2.committedBatches[0].map(\.localIdentifier), ["c-1"])
    }

    func testSavedToGalleryStoreRemoveMatchingPreservesOtherLocalIdentifier() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("saved-match-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = SavedToGalleryStore(directory: tmpDir)
        let sharedHash = makeHash(0x88)
        let deletedHash = makeHash(0x89)
        try store.remember(hash: sharedHash, localIdentifier: "ph-surviving-B", savedAtEpochMs: 1_000)
        try store.remember(hash: deletedHash, localIdentifier: "ph-deleted-C", savedAtEpochMs: 2_000)

        let removed = try store.removeMatching(entries: [
            (hash: sharedHash, localIdentifier: "ph-deleted-A"),
            (hash: deletedHash, localIdentifier: "ph-deleted-C"),
        ])
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(store.localIdentifier(for: sharedHash), "ph-surviving-B")
        XCTAssertNil(store.localIdentifier(for: deletedHash))
    }

    func testSafeCleanupExecutorReportsCommittedBatchFreedBytes() async throws {
        let binding = makeBinding()
        let batchBytes = Locked<[Int64]>([])
        let c1 = SafeCleanupCandidate(localIdentifier: "id-10", orderIds: [1], source: .backedUpOrder, primaryHash: makeHash(0x91), estimatedBytes: 120)
        let c2 = SafeCleanupCandidate(localIdentifier: "id-11", orderIds: [2], source: .backedUpOrder, primaryHash: makeHash(0x92), estimatedBytes: 380)
        let c3 = SafeCleanupCandidate(localIdentifier: "id-12", orderIds: [3], source: .backedUpOrder, primaryHash: makeHash(0x93), estimatedBytes: 250)
        let exec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: MockDeleter(),
            ledgerCommitter: MockCommitter(),
            livePairingIdProvider: { binding.pairingId },
            deleteBatchMax: 2,
            onBatchCommitted: { freed in batchBytes.update { $0.append(freed) } }
        )
        let plan = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2, c3], skippedMissingCount: 0, binding: binding)
        let result = try await exec.executeDeletion(plan: plan)
        XCTAssertEqual(result.freedBytes, 750)
        XCTAssertEqual(batchBytes.get(), [500, 250])
    }

    // MARK: - #2478 TC-CORE-048 / TC-CORE-051: 确认停留/批间删图、换盘、重配均 0 提交；无入口第 3 轮全量重验；0/199/200/201 批界
    func test2478PerBatchBoundReverifyCatchesWaitDeletionDriveSwapRepairAndBatchBoundaries() async throws {
        let bindingA = makeBinding(pairingId: "pair-A", rootFingerprint: String(repeating: "11", count: 32))
        let bindingB = makeBinding(pairingId: "pair-A", rootFingerprint: String(repeating: "22", count: 32))

        // 1. 无入口第 3 轮全量重验：单批 submit 仅发 2 次 RPC（初验 1 次 + 批 1 提交前即刻复核 1 次）
        let c1 = SafeCleanupCandidate(localIdentifier: "p-1", orderIds: [1], source: .backedUpOrder, primaryHash: makeHash(0xa1), estimatedBytes: 100)
        let c2 = SafeCleanupCandidate(localIdentifier: "p-2", orderIds: [2], source: .backedUpOrder, primaryHash: makeHash(0xa2), estimatedBytes: 200)
        let countVerifier = MockVerifier(defaultBinding: bindingA)
        let countDeleter = MockDeleter()
        let countExec = SafeCleanupExecutor(
            verifier: countVerifier,
            deleter: countDeleter,
            ledgerCommitter: MockCommitter(),
            livePairingIdProvider: { bindingA.pairingId }
        )
        let subOutcome = try await countExec.submit(candidates: [c1, c2])
        guard case .completed(let subResult) = subOutcome else {
            return XCTFail("expected completed")
        }
        XCTAssertEqual(subResult.systemDeletedCount, 2)
        XCTAssertEqual(countVerifier.batchesRequested.count, 2, "初验 1 次 + 第 1 批即刻复核 1 次，严禁入口第 3 轮全量重验")
        XCTAssertEqual(countVerifier.expectedBindingsRequested, [nil, bindingA])

        // 2. 确认停留期间电脑删图：初验通过后用户在确认页停留，电脑删掉 c2 -> 第 1 批复核缺 c2 -> 0 系统提交
        let waitDeleted = Locked<Bool>(false)
        let waitVerifier = MockVerifier { hashes, _ in
            if waitDeleted.get() {
                return AssetVerifyPresentReply(
                    verified: hashes.filter { $0 != c2.primaryHash },
                    missing: hashes.filter { $0 == c2.primaryHash },
                    binding: bindingA
                )
            }
            return AssetVerifyPresentReply(verified: hashes, missing: [], binding: bindingA)
        }
        let waitDeleter = MockDeleter()
        let waitCommitter = MockCommitter()
        let waitExec = SafeCleanupExecutor(
            verifier: waitVerifier,
            deleter: waitDeleter,
            ledgerCommitter: waitCommitter,
            livePairingIdProvider: { bindingA.pairingId }
        )
        guard case .readyToDelete(let waitPlan) = try await waitExec.verify(candidates: [c1, c2]) else {
            return XCTFail("expected readyToDelete")
        }
        waitDeleted.update { $0 = true }
        do {
            _ = try await waitExec.executeDeletion(plan: waitPlan)
            XCTFail("expected reverificationFailed")
        } catch let err as SafeCleanupError {
            XCTAssertEqual(err, .reverificationFailed(missingCount: 1))
        }
        XCTAssertTrue(waitDeleter.deleteCalls.isEmpty)
        XCTAssertTrue(waitCommitter.committedBatches.isEmpty)

        // 3. 批间换盘（binding.rootFingerprint 漂移）与重配（pairingId 变更）：批 1 成功，批 2 前变更 -> 批 2 0 系统提交
        let activeBinding = Locked<VerifyBinding>(bindingA)
        let swapVerifier = MockVerifier { hashes, _ in
            AssetVerifyPresentReply(verified: hashes, missing: [], binding: activeBinding.get())
        }
        let swapDeleter = MockDeleter(onBeforeDelete: { idx, _ in
            if idx == 0 {
                activeBinding.update { $0 = bindingB }
            }
        })
        let swapCommitter = MockCommitter()
        let swapExec = SafeCleanupExecutor(
            verifier: swapVerifier,
            deleter: swapDeleter,
            ledgerCommitter: swapCommitter,
            livePairingIdProvider: { bindingA.pairingId },
            deleteBatchMax: 1
        )
        let swapPlan = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2], skippedMissingCount: 0, binding: bindingA)
        do {
            _ = try await swapExec.executeDeletion(plan: swapPlan)
            XCTFail("expected partialDeletionFailed due to bindingMismatch on batch 2")
        } catch let SafeCleanupError.partialDeletionFailed(completed, _) {
            XCTAssertEqual(completed.systemDeletedCount, 1)
            XCTAssertEqual(completed.committedBatches, 1)
        }
        XCTAssertEqual(swapDeleter.deleteCalls, [["p-1"]])

        // 确认停留期间重新配对（livePairingId 变为 pair-B）：第 1 批 0 系统提交且 0 RPC
        let livePairing = Locked<String?>("pair-A")
        let repairVerifier = MockVerifier(defaultBinding: bindingA)
        let repairDeleter = MockDeleter()
        let repairExec = SafeCleanupExecutor(
            verifier: repairVerifier,
            deleter: repairDeleter,
            ledgerCommitter: MockCommitter(),
            livePairingIdProvider: { livePairing.get() }
        )
        livePairing.update { $0 = "pair-B" }
        do {
            _ = try await repairExec.executeDeletion(plan: waitPlan)
            XCTFail("expected bindingMismatch on pairing change")
        } catch let err as SafeCleanupError {
            if case .bindingMismatch = err {} else { XCTFail("unexpected \(err)") }
        }
        XCTAssertTrue(repairVerifier.batchesRequested.isEmpty)
        XCTAssertTrue(repairDeleter.deleteCalls.isEmpty)

        // 缺失 plan.binding 必须 Fail-Closed 0 系统提交
        let unboundPlan = SafeCleanupVerifiedPlan(verifiedCandidates: [c1], skippedMissingCount: 0, binding: nil)
        do {
            _ = try await repairExec.executeDeletion(plan: unboundPlan)
            XCTFail("expected bindingMismatch for nil binding")
        } catch let err as SafeCleanupError {
            if case .bindingMismatch = err {} else { XCTFail("unexpected \(err)") }
        }

        // 4. 0 / 199 / 200 / 201 批界精确分块与 expected_binding 传递
        for count in [0, 199, 200, 201] {
            let items: [SafeCleanupCandidate] = (0..<count).map { i in
                SafeCleanupCandidate(
                    localIdentifier: "b-\(count)-\(i)",
                    orderIds: [Int64(i + 1)],
                    source: .backedUpOrder,
                    primaryHash: String(format: "%064x", i + 1),
                    estimatedBytes: 10
                )
            }
            let boundaryVerifier = MockVerifier(defaultBinding: bindingA)
            let boundaryDeleter = MockDeleter()
            let boundaryExec = SafeCleanupExecutor(
                verifier: boundaryVerifier,
                deleter: boundaryDeleter,
                ledgerCommitter: MockCommitter(),
                livePairingIdProvider: { bindingA.pairingId }
            )
            let outcome = try await boundaryExec.submit(candidates: items)
            if count == 0 {
                XCTAssertEqual(outcome, .nothingToDelete(skippedMissingCount: 0))
                XCTAssertTrue(boundaryVerifier.batchesRequested.isEmpty)
                XCTAssertTrue(boundaryDeleter.deleteCalls.isEmpty)
            } else {
                guard case .completed(let res) = outcome else {
                    return XCTFail("expected completed for count=\(count)")
                }
                XCTAssertEqual(res.systemDeletedCount, count)
                let expectedChunks = count <= 200 ? [count] : [200, count - 200]
                XCTAssertEqual(boundaryVerifier.batchesRequested.map(\.count), expectedChunks + expectedChunks)
                let expectedBindings: [VerifyBinding?] = count <= 200
                    ? [nil, bindingA]
                    : [nil, bindingA, bindingA, bindingA]
                XCTAssertEqual(boundaryVerifier.expectedBindingsRequested, expectedBindings)
            }
        }
    }

    // MARK: - #2478 TC-CORE-049: 统一 5 步顺序、预登记写完后换版本 0 调用、持久写超龄 0 调用+折半重验、崩溃隔离与账本失败分离
    func test2478FiveStepOrderVersionChangeExpiryHalvingAndCrashIsolation() async throws {
        let binding = makeBinding()
        let c1 = SafeCleanupCandidate(localIdentifier: "id-1", orderIds: [1], source: .backedUpOrder, primaryHash: makeHash(0xb1), estimatedBytes: 100, expectedSourceVersion: "v1")
        let c2 = SafeCleanupCandidate(localIdentifier: "id-2", orderIds: [2], source: .backedUpOrder, primaryHash: makeHash(0xb2), estimatedBytes: 200, expectedSourceVersion: "v2")
        let c3 = SafeCleanupCandidate(localIdentifier: "id-3", orderIds: [3], source: .backedUpOrder, primaryHash: makeHash(0xb3), estimatedBytes: 300, expectedSourceVersion: "v3")
        let c4 = SafeCleanupCandidate(localIdentifier: "id-4", orderIds: [4], source: .backedUpOrder, primaryHash: makeHash(0xb4), estimatedBytes: 400, expectedSourceVersion: "v4")

        // 1. 严格 5 步顺序取证：reverify -> prepare -> claim(SUBMITTED_UNKNOWN) -> performChanges -> promote(SYSTEM_CONFIRMED) -> commit -> clear
        let events = Locked<[String]>([])
        final class RecordingJournal: SafeCleanupBatchJournalStoring, @unchecked Sendable {
            private let inner: InMemorySafeCleanupBatchJournalStore
            private let events: Locked<[String]>
            var onClaim: (@Sendable (SafeCleanupPendingBatchRecord) -> Void)?
            init(events: Locked<[String]>, initial: SafeCleanupPendingBatchRecord? = nil) {
                self.inner = InMemorySafeCleanupBatchJournalStore(initial: initial)
                self.events = events
            }
            func load() throws -> SafeCleanupPendingBatchRecord? { try inner.load() }
            func claimSubmittedUnknown(_ record: SafeCleanupPendingBatchRecord) throws {
                events.update { $0.append("journal.claim(\(record.phase.rawValue))") }
                try inner.claimSubmittedUnknown(record)
                onClaim?(record)
            }
            func promoteToSystemConfirmed(_ record: SafeCleanupPendingBatchRecord) throws {
                events.update { $0.append("journal.promote(\(record.phase.rawValue))") }
                try inner.promoteToSystemConfirmed(record)
            }
            func clear(matchingAttemptId batchAttemptId: String) throws {
                events.update { $0.append("journal.clear(\(batchAttemptId))") }
                try inner.clear(matchingAttemptId: batchAttemptId)
            }
        }
        let orderJournal = RecordingJournal(events: events)
        let orderVerifier = MockVerifier { hashes, _ in
            events.update { $0.append("verify") }
            return AssetVerifyPresentReply(verified: hashes, missing: [], binding: binding)
        }
        let orderDeleter = MockDeleter(
            onPrepare: { _, _ in events.update { $0.append("prepare") } },
            onBeforeDelete: { _, _ in events.update { $0.append("performChanges") } }
        )
        let orderCommitter = MockCommitter()
        orderCommitter.onCommit = { _ in events.update { $0.append("ledger.commit") } }
        let orderExec = SafeCleanupExecutor(
            verifier: orderVerifier,
            deleter: orderDeleter,
            ledgerCommitter: orderCommitter,
            journalStore: orderJournal,
            livePairingIdProvider: { binding.pairingId },
            attemptIdGenerator: { "att-1" }
        )
        let plan1 = SafeCleanupVerifiedPlan(verifiedCandidates: [c1], skippedMissingCount: 0, binding: binding)
        let res1 = try await orderExec.executeDeletion(plan: plan1)
        XCTAssertEqual(res1.systemDeletedCount, 1)
        XCTAssertFalse(res1.ledgerCommitFailed)
        XCTAssertEqual(events.get(), [
            "verify",
            "prepare",
            "journal.claim(SUBMITTED_UNKNOWN)",
            "performChanges",
            "journal.promote(SYSTEM_CONFIRMED)",
            "ledger.commit",
            "journal.clear(att-1)",
        ])
        XCTAssertNil(try orderJournal.load())

        // 2. 预登记写入未超龄，但手机同一 PHAsset 在预登记期间换版本 -> performChanges 调用 = 0 且清理本批预登记
        let monoClock = Locked<UInt64>(1_000)
        let assetMutatedDuringJournalWrite = Locked<Bool>(false)
        let versionEvents = Locked<[String]>([])
        let versionJournal = RecordingJournal(events: versionEvents)
        versionJournal.onClaim = { rec in
            if rec.phase == .submittedUnknown {
                monoClock.update { $0 += 50 } // 远小于 maxEvidenceAgeMs (10_000)
                assetMutatedDuringJournalWrite.update { $0 = true }
            }
        }
        let versionDeleter = MockDeleter(
            localPreHandoffFailure: { prepared in
                assetMutatedDuringJournalWrite.get() ? .assetVersionOrTokenChanged(changedIds: prepared.submittedIds) : nil
            }
        )
        let versionExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: versionDeleter,
            ledgerCommitter: MockCommitter(),
            journalStore: versionJournal,
            livePairingIdProvider: { binding.pairingId },
            monotonicNowMs: { monoClock.get() },
            maxEvidenceAgeMs: 10_000,
            attemptIdGenerator: { "att-mut" }
        )
        do {
            _ = try await versionExec.executeDeletion(plan: plan1)
            XCTFail("expected localStateChanged")
        } catch let err as SafeCleanupError {
            XCTAssertEqual(err, .localStateChanged)
        }
        XCTAssertTrue(versionDeleter.deleteCalls.isEmpty, "PHAsset 换版本后 performChanges 调用次数必须为 0")
        XCTAssertNil(try versionJournal.load(), "交接前中止必须清理本批 SUBMITTED_UNKNOWN 预登记")
        XCTAssertEqual(versionEvents.get(), ["journal.claim(SUBMITTED_UNKNOWN)", "journal.clear(att-mut)"])

        // 3. 持久写 SUBMITTED_UNKNOWN 耗尽证据有效期：
        //    (a) 持续超龄 -> 折半重验 2 次后中止，performChanges = 0，本批预登记清零
        let expClock = Locked<UInt64>(1_000)
        let expJournal = RecordingJournal(events: Locked([]))
        expJournal.onClaim = { rec in
            if rec.phase == .submittedUnknown {
                expClock.update { $0 += 15_000 } // 超过 maxEvidenceAgeMs (10_000)
            }
        }
        let expVerifier = MockVerifier(defaultBinding: binding)
        let expDeleter = MockDeleter()
        let expExec = SafeCleanupExecutor(
            verifier: expVerifier,
            deleter: expDeleter,
            ledgerCommitter: MockCommitter(),
            journalStore: expJournal,
            livePairingIdProvider: { binding.pairingId },
            monotonicNowMs: { expClock.get() },
            maxEvidenceAgeMs: 10_000,
            maxReverifyRetriesPerBatch: 2
        )
        let plan4 = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2, c3, c4], skippedMissingCount: 0, binding: binding)
        do {
            _ = try await expExec.executeDeletion(plan: plan4)
            XCTFail("expected evidenceExpired")
        } catch let err as SafeCleanupError {
            XCTAssertEqual(err, .evidenceExpired)
        }
        XCTAssertTrue(expDeleter.deleteCalls.isEmpty, "证据超龄时 performChanges 必须为 0")
        XCTAssertNil(try expJournal.load(), "证据超龄中止后必须清理本批预登记")
        // 首次 4 张 -> 折半 2 张 -> 再折半 1 张（最多折半重验 2 次 = 共 3 次复核）
        XCTAssertEqual(expVerifier.batchesRequested.map(\.count), [4, 2, 1])

        //    (b) 第 1 次超龄后折半重验恢复在有效期内 -> 后半仍按后续批次完成
        let recoverClock = Locked<UInt64>(1_000)
        let saveCounter = Locked<Int>(0)
        let recoverJournal = RecordingJournal(events: Locked([]))
        recoverJournal.onClaim = { rec in
            if rec.phase == .submittedUnknown {
                let n = saveCounter.update { $0 += 1; return $0 }
                recoverClock.update { $0 += (n == 1 ? 15_000 : 100) }
            }
        }
        let recoverDeleter = MockDeleter()
        let recoverExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: recoverDeleter,
            ledgerCommitter: MockCommitter(),
            journalStore: recoverJournal,
            livePairingIdProvider: { binding.pairingId },
            monotonicNowMs: { recoverClock.get() },
            maxEvidenceAgeMs: 10_000,
            maxReverifyRetriesPerBatch: 2
        )
        let recoverProgresses = Locked<[SafeCleanupBatchProgress]>([])
        let recoverRes = try await recoverExec.executeDeletion(plan: plan4) { progress in
            recoverProgresses.update { $0.append(progress) }
        }
        XCTAssertEqual(recoverRes.systemDeletedCount, 4)
        XCTAssertEqual(recoverRes.committedBatches, 2)
        XCTAssertEqual(recoverRes.totalBatches, 2)
        XCTAssertEqual(recoverProgresses.get(), [
            SafeCleanupBatchProgress(currentBatch: 1, totalBatches: 1),
            SafeCleanupBatchProgress(currentBatch: 2, totalBatches: 2),
        ])
        XCTAssertEqual(recoverDeleter.deleteCalls, [["id-1", "id-2"], ["id-3", "id-4"]])

        // 4. SYSTEM_CONFIRMED vs SUBMITTED_UNKNOWN 崩溃隔离与 file store 跨重启验证
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("cleanup-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 4a. 冷启动见到 SUBMITTED_UNKNOWN（即使外部已删图）：直接清槽计 0 成功，不重发系统删除，不补账
        let fileStore1 = FileSafeCleanupBatchJournalStore(directory: tmpDir)
        let unknownRec = SafeCleanupPendingBatchRecord(
            phase: .submittedUnknown,
            batchAttemptId: "crash-unknown-1",
            pairingId: binding.pairingId,
            submittedIds: ["id-1"],
            items: [SafeCleanupJournalItem(from: c1)],
            createdAtMs: 1_000
        )
        try fileStore1.claimSubmittedUnknown(unknownRec)
        let restartDeleter1 = MockDeleter()
        let restartCommitter1 = MockCommitter()
        let restartExec1 = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: restartDeleter1,
            ledgerCommitter: restartCommitter1,
            journalStore: FileSafeCleanupBatchJournalStore(directory: tmpDir),
            livePairingIdProvider: { binding.pairingId }
        )
        let unknownSummary = try restartExec1.reconcilePendingJournal()
        XCTAssertEqual(unknownSummary, .clearedUnknown(attemptId: "crash-unknown-1", itemCount: 1))
        XCTAssertTrue(restartDeleter1.deleteCalls.isEmpty)
        XCTAssertTrue(restartCommitter1.committedBatches.isEmpty)
        XCTAssertNil(try FileSafeCleanupBatchJournalStore(directory: tmpDir).load())

        // 4b. 写账失败分离 systemDeletedCount 与 ledgerCommitFailed，保留 SYSTEM_CONFIRMED，阻止第 2 批；
        //     冷重启后先幂等补完账本清槽才放行新批
        let failCommitter = MockCommitter()
        failCommitter.errorOnCommitIndex[0] = NSError(domain: "test", code: 5, userInfo: [NSLocalizedDescriptionKey: "sqlite busy"])
        let splitDeleter = MockDeleter()
        let splitExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: splitDeleter,
            ledgerCommitter: failCommitter,
            journalStore: FileSafeCleanupBatchJournalStore(directory: tmpDir),
            livePairingIdProvider: { binding.pairingId },
            deleteBatchMax: 1,
            attemptIdGenerator: { "att-confirmed-1" }
        )
        let splitPlan = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2], skippedMissingCount: 0, binding: binding)
        let splitRes = try await splitExec.executeDeletion(plan: splitPlan)
        XCTAssertEqual(splitRes.systemDeletedCount, 1)
        XCTAssertEqual(splitRes.deletedCount, 1)
        XCTAssertTrue(splitRes.ledgerCommitFailed)
        XCTAssertEqual(splitRes.committedBatches, 0)
        XCTAssertEqual(splitDeleter.deleteCalls, [["id-1"]], "账本写失败保留 SYSTEM_CONFIRMED 时严禁开启第 2 批")

        let persistedConfirmed = try XCTUnwrap(try FileSafeCleanupBatchJournalStore(directory: tmpDir).load())
        XCTAssertEqual(persistedConfirmed.phase, .systemConfirmed)
        XCTAssertEqual(persistedConfirmed.batchAttemptId, "att-confirmed-1")
        XCTAssertEqual(persistedConfirmed.submittedIds, ["id-1"])

        // 若补账仍失败，新批次仍被阻断（0 系统删除）
        let stillFailingCommitter = MockCommitter()
        stillFailingCommitter.errorOnCommitIndex[0] = NSError(domain: "test", code: 6)
        let blockedDeleter = MockDeleter()
        let blockedExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: blockedDeleter,
            ledgerCommitter: stillFailingCommitter,
            journalStore: FileSafeCleanupBatchJournalStore(directory: tmpDir),
            livePairingIdProvider: { binding.pairingId }
        )
        let nextPlan = SafeCleanupVerifiedPlan(verifiedCandidates: [c2], skippedMissingCount: 0, binding: binding)
        do {
            _ = try await blockedExec.executeDeletion(plan: nextPlan)
            XCTFail("expected blocked until SYSTEM_CONFIRMED reconciled")
        } catch {}
        XCTAssertTrue(blockedDeleter.deleteCalls.isEmpty)
        XCTAssertEqual(try FileSafeCleanupBatchJournalStore(directory: tmpDir).load()?.phase, .systemConfirmed)

        // 重启后账本恢复：先补写 c1 并清槽，随后才执行 c2
        let recoveredCommitter = MockCommitter()
        let recoveredDeleter = MockDeleter()
        let recoveredExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: recoveredDeleter,
            ledgerCommitter: recoveredCommitter,
            journalStore: FileSafeCleanupBatchJournalStore(directory: tmpDir),
            livePairingIdProvider: { binding.pairingId }
        )
        let afterRecoverRes = try await recoveredExec.executeDeletion(plan: nextPlan)
        XCTAssertEqual(afterRecoverRes.systemDeletedCount, 1)
        XCTAssertFalse(afterRecoverRes.ledgerCommitFailed)
        XCTAssertEqual(recoveredCommitter.committedBatches.map { $0.map(\.localIdentifier) }, [["id-1"], ["id-2"]])
        XCTAssertEqual(recoveredDeleter.deleteCalls, [["id-2"]])
        XCTAssertNil(try FileSafeCleanupBatchJournalStore(directory: tmpDir).load())
    }

    // MARK: - #2478 TC-CORE-050 & TC-CORE-053: Live Photo 伴随件缺失整组 0 提交、外部文件夹永不入候选
    func test2478LivePhotoCompanionMissingAtReverifyAndFolderSourceExclusion() async throws {
        let binding = makeBinding()
        let pHash = makeHash(0xc1)
        let cHash = makeHash(0xc2)
        let liveCand = SafeCleanupCandidate(
            localIdentifier: "live-pair-1",
            orderIds: [401],
            source: .backedUpOrder,
            primaryHash: pHash,
            isLivePhoto: true,
            companionHash: cHash,
            estimatedBytes: 1_500
        )

        // 初验双件在场，执行前伴随视频在电脑端被截断/0 字节/删除（返回 missing）-> 整组 0 系统提交
        let companionBroken = Locked<Bool>(false)
        let liveVerifier = MockVerifier { hashes, _ in
            if companionBroken.get() {
                return AssetVerifyPresentReply(
                    verified: hashes.filter { $0 != cHash },
                    missing: hashes.filter { $0 == cHash },
                    binding: binding
                )
            }
            return AssetVerifyPresentReply(verified: hashes, missing: [], binding: binding)
        }
        let liveDeleter = MockDeleter()
        let liveExec = SafeCleanupExecutor(
            verifier: liveVerifier,
            deleter: liveDeleter,
            ledgerCommitter: MockCommitter(),
            livePairingIdProvider: { binding.pairingId }
        )
        guard case .readyToDelete(let livePlan) = try await liveExec.verify(candidates: [liveCand]) else {
            return XCTFail("expected readyToDelete")
        }
        companionBroken.update { $0 = true }
        do {
            _ = try await liveExec.executeDeletion(plan: livePlan)
            XCTFail("expected reverificationFailed when Live Photo companion missing")
        } catch let err as SafeCleanupError {
            XCTAssertEqual(err, .reverificationFailed(missingCount: 1))
        }
        XCTAssertTrue(liveDeleter.deleteCalls.isEmpty, "Live Photo 伴随视频缺失时整组必须 0 系统提交")

        // 外部文件夹素材永不进入候选（即使直接传入 executor.verify / executeDeletion 也必须拦截）
        let folderCand = SafeCleanupCandidate(
            localIdentifier: "folder:src-1/IMG_0001.JPG",
            orderIds: [501],
            source: .backedUpOrder,
            primaryHash: makeHash(0xd1),
            estimatedBytes: 2_048
        )
        let folderOutcome = try await liveExec.verify(candidates: [folderCand])
        XCTAssertEqual(folderOutcome, .nothingToDelete(skippedMissingCount: 1))

        let forgedFolderPlan = SafeCleanupVerifiedPlan(verifiedCandidates: [folderCand], skippedMissingCount: 0, binding: binding)
        do {
            _ = try await liveExec.executeDeletion(plan: forgedFolderPlan)
            XCTFail("expected invalidRequest for folder candidate")
        } catch let err as SafeCleanupError {
            if case .invalidRequest = err {} else { XCTFail("unexpected \(err)") }
        }
        XCTAssertTrue(liveDeleter.deleteCalls.isEmpty)
    }

    // MARK: - #2478 回归覆盖：早退释令牌、单槽 CAS/翻态失败隔离、跨配对恢复、并发串行门与折半双半继承重试上限
    func test2478DiscardPreparedBatchSlotCASPromoteFailureCrossPairingAndHalvingRetryBudget() async throws {
        let binding = makeBinding(pairingId: "pair-1")
        let c1 = SafeCleanupCandidate(localIdentifier: "id-r1", orderIds: [11], source: .backedUpOrder, primaryHash: makeHash(0xe1), estimatedBytes: 128)
        let c2 = SafeCleanupCandidate(localIdentifier: "id-r2", orderIds: [12], source: .backedUpOrder, primaryHash: makeHash(0xe2), estimatedBytes: 128)
        let c3 = SafeCleanupCandidate(localIdentifier: "id-r3", orderIds: [13], source: .backedUpOrder, primaryHash: makeHash(0xe3), estimatedBytes: 128)
        let c4 = SafeCleanupCandidate(localIdentifier: "id-r4", orderIds: [14], source: .backedUpOrder, primaryHash: makeHash(0xe4), estimatedBytes: 128)
        let plan1 = SafeCleanupVerifiedPlan(verifiedCandidates: [c1], skippedMissingCount: 0, binding: binding)

        // 1. 第 3 步预登记写盘失败时必须释放已准备批次令牌（discardPreparedDeleteBatch）
        final class FailingClaimJournal: SafeCleanupBatchJournalStoring, @unchecked Sendable {
            func load() throws -> SafeCleanupPendingBatchRecord? { nil }
            func claimSubmittedUnknown(_ record: SafeCleanupPendingBatchRecord) throws {
                throw SafeCleanupError.journalWriteFailed("disk full")
            }
            func promoteToSystemConfirmed(_ record: SafeCleanupPendingBatchRecord) throws {
                throw SafeCleanupError.journalWriteFailed("disk full")
            }
            func clear(matchingAttemptId batchAttemptId: String) throws {}
        }
        let saveFailDeleter = MockDeleter()
        let saveFailExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: saveFailDeleter,
            ledgerCommitter: MockCommitter(),
            journalStore: FailingClaimJournal(),
            livePairingIdProvider: { binding.pairingId },
            attemptIdGenerator: { "att-save-fail" }
        )
        do {
            _ = try await saveFailExec.executeDeletion(plan: plan1)
            XCTFail("expected journalWriteFailed")
        } catch let err as SafeCleanupError {
            if case .journalWriteFailed = err {} else { XCTFail("unexpected \(err)") }
        }
        XCTAssertEqual(saveFailDeleter.discardedAttemptIds, ["att-save-fail"])

        // 2. prepare 结束后任务已取消时必须释放已准备批次令牌
        let prepareGate = AsyncGate()
        let cancelDeleter = MockDeleter(onPrepare: { _, _ in
            await prepareGate.wait()
        })
        let cancelExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: cancelDeleter,
            ledgerCommitter: MockCommitter(),
            livePairingIdProvider: { binding.pairingId },
            attemptIdGenerator: { "att-cancel-after-prepare" }
        )
        let task = Task {
            try await cancelExec.executeDeletion(plan: plan1)
        }
        await prepareGate.waitUntilArrived()
        task.cancel()
        prepareGate.signal()
        let cancelRes = try await task.value
        XCTAssertTrue(cancelRes.cancelledMidWay)
        XCTAssertEqual(cancelDeleter.discardedAttemptIds, ["att-cancel-after-prepare"])

        // 3. 单槽 CAS 所有权约束（文件存储与内存存储均拒绝覆盖活跃 SUBMITTED_UNKNOWN 或未结算 SYSTEM_CONFIRMED，并拒绝错归属 promote）
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-cas-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmpDir.path)
            try? FileManager.default.removeItem(at: tmpDir)
        }
        let casStore = FileSafeCleanupBatchJournalStore(directory: tmpDir)
        let recA = SafeCleanupPendingBatchRecord(
            phase: .submittedUnknown,
            batchAttemptId: "att-A",
            pairingId: "pair-1",
            submittedIds: ["id-r1"],
            items: [SafeCleanupJournalItem(from: c1)],
            createdAtMs: 1_000
        )
        let recB = SafeCleanupPendingBatchRecord(
            phase: .submittedUnknown,
            batchAttemptId: "att-B",
            pairingId: "pair-1",
            submittedIds: ["id-r2"],
            items: [SafeCleanupJournalItem(from: c2)],
            createdAtMs: 1_001
        )
        try casStore.claimSubmittedUnknown(recA)
        XCTAssertThrowsError(try casStore.claimSubmittedUnknown(recB), "槽内存在活跃 SUBMITTED_UNKNOWN 时必须拒绝覆盖")
        XCTAssertThrowsError(try casStore.promoteToSystemConfirmed(recB.markedSystemConfirmed()), "attemptId 不匹配时必须拒绝翻态")
        let wrongPairPromote = SafeCleanupPendingBatchRecord(
            phase: .systemConfirmed,
            batchAttemptId: "att-A",
            pairingId: "pair-OTHER",
            submittedIds: ["id-r1"],
            items: [SafeCleanupJournalItem(from: c1)],
            createdAtMs: 1_000
        )
        XCTAssertThrowsError(try casStore.promoteToSystemConfirmed(wrongPairPromote), "pairingId 不匹配时必须拒绝翻态")
        try casStore.promoteToSystemConfirmed(recA.markedSystemConfirmed())
        XCTAssertThrowsError(try casStore.claimSubmittedUnknown(recB), "槽内存在未结算 SYSTEM_CONFIRMED 时必须拒绝新预登记覆盖")

        // 4. 跨配对对账隔离：
        //    (a) 活跃配对为 pair-2 且槽内持有 pair-2 的 SYSTEM_CONFIRMED 时，提交旧配对 pair-1 的计划必须先被拒绝，绝不得误清 pair-2 确认记录
        let activePairBDir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-stale-plan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: activePairBDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: activePairBDir) }
        let pairBStore = FileSafeCleanupBatchJournalStore(directory: activePairBDir)
        let pairBRec = SafeCleanupPendingBatchRecord(
            phase: .submittedUnknown,
            batchAttemptId: "att-pair-B",
            pairingId: "pair-2",
            submittedIds: ["id-r2"],
            items: [SafeCleanupJournalItem(from: c2)],
            createdAtMs: 2_000
        )
        try pairBStore.claimSubmittedUnknown(pairBRec)
        try pairBStore.promoteToSystemConfirmed(pairBRec.markedSystemConfirmed())
        let stalePlanCommitter = MockCommitter()
        let stalePlanExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: makeBinding(pairingId: "pair-2")),
            deleter: MockDeleter(),
            ledgerCommitter: stalePlanCommitter,
            journalStore: FileSafeCleanupBatchJournalStore(directory: activePairBDir),
            livePairingIdProvider: { "pair-2" }
        )
        do {
            _ = try await stalePlanExec.executeDeletion(plan: plan1) // plan1 绑定 pair-1 != live pair-2
            XCTFail("expected bindingMismatch before reconcile")
        } catch let err as SafeCleanupError {
            if case .bindingMismatch = err {} else { XCTFail("unexpected \(err)") }
        }
        XCTAssertEqual(
            try FileSafeCleanupBatchJournalStore(directory: activePairBDir).load()?.batchAttemptId,
            "att-pair-B",
            "旧配对计划被拒时绝不得误清当前活跃配对的 SYSTEM_CONFIRMED 记录"
        )
        XCTAssertTrue(stalePlanCommitter.committedBatches.isEmpty)

        //    (b) 新配对 pair-2 重启见到旧配对 pair-1 的 SYSTEM_CONFIRMED -> 0 写入新账本并清槽
        let crossPairCommitter = MockCommitter()
        let crossPairExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: makeBinding(pairingId: "pair-2")),
            deleter: MockDeleter(),
            ledgerCommitter: crossPairCommitter,
            journalStore: FileSafeCleanupBatchJournalStore(directory: tmpDir),
            livePairingIdProvider: { "pair-2" }
        )
        let staleSummary = try crossPairExec.reconcilePendingJournal()
        XCTAssertEqual(staleSummary, .clearedStalePairing(attemptId: "att-A", pairingId: "pair-1", itemCount: 1))
        XCTAssertTrue(crossPairCommitter.committedBatches.isEmpty, "旧配对的 SYSTEM_CONFIRMED 严禁写入新配对账本")
        XCTAssertNil(try FileSafeCleanupBatchJournalStore(directory: tmpDir).load())

        // 5. 断开/切换配对后旧执行器在 performChanges 返回时绝不回写槽位或写账本
        let livePairForStale = Locked<String?>("pair-1")
        let staleStore = FileSafeCleanupBatchJournalStore(directory: tmpDir)
        let staleDeleter = MockDeleter(onBeforeDelete: { _, _ in
            // 模拟系统弹窗期间用户断开配对（DisconnectManifest 清槽 + activePairingId 置 nil）
            try? staleStore.clear(matchingAttemptId: "att-stale-post-disconnect")
            livePairForStale.update { $0 = nil }
        })
        let staleCommitter = MockCommitter()
        let staleExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: staleDeleter,
            ledgerCommitter: staleCommitter,
            journalStore: staleStore,
            livePairingIdProvider: { livePairForStale.get() },
            attemptIdGenerator: { "att-stale-post-disconnect" }
        )
        let staleRes = try await staleExec.executeDeletion(plan: plan1)
        XCTAssertEqual(staleRes.systemDeletedCount, 1)
        XCTAssertTrue(staleRes.ledgerCommitFailed)
        XCTAssertTrue(staleCommitter.committedBatches.isEmpty)
        XCTAssertNil(try FileSafeCleanupBatchJournalStore(directory: tmpDir).load(), "断开后旧执行器严禁回写日志槽")

        // 6. promoteToSystemConfirmed 写盘失败时绝不越过确认态写账本；使用全新 FileSafeCleanupBatchJournalStore 模拟冷重启验证真实磁盘边界
        let promoteFailDir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-promote-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: promoteFailDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: promoteFailDir.path)
            try? FileManager.default.removeItem(at: promoteFailDir)
        }
        let promoteDeleter = MockDeleter(onBeforeDelete: { _, _ in
            // performChanges 返回前令目录不可写，强制 promoteToSystemConfirmed 真实 I/O 失败
            try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: promoteFailDir.path)
        })
        let promoteCommitter = MockCommitter()
        let promotePlan2 = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2], skippedMissingCount: 0, binding: binding)
        let promoteExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: promoteDeleter,
            ledgerCommitter: promoteCommitter,
            journalStore: FileSafeCleanupBatchJournalStore(directory: promoteFailDir),
            livePairingIdProvider: { binding.pairingId },
            deleteBatchMax: 1,
            attemptIdGenerator: { "att-promote-fail" }
        )
        let promoteRes = try await promoteExec.executeDeletion(plan: promotePlan2)
        XCTAssertEqual(promoteRes.systemDeletedCount, 1)
        XCTAssertTrue(promoteRes.ledgerCommitFailed)
        XCTAssertEqual(promoteRes.committedBatches, 0)
        XCTAssertTrue(promoteCommitter.committedBatches.isEmpty, "promoteToSystemConfirmed 失败时严禁继续执行 commitDeletedBatch")
        XCTAssertEqual(promoteDeleter.deleteCalls, [["id-r1"]], "翻态失败后严禁开启后续批次")

        // 恢复写权限并以全新 FileSafeCleanupBatchJournalStore 实例模拟冷重启：磁盘真实保留 SUBMITTED_UNKNOWN，冷重启必须清槽计 0 成功
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: promoteFailDir.path)
        let freshColdRestartStore = FileSafeCleanupBatchJournalStore(directory: promoteFailDir)
        XCTAssertEqual(try freshColdRestartStore.load()?.phase, .submittedUnknown)
        let coldRestartCommitter = MockCommitter()
        let coldRestartExec = SafeCleanupExecutor(
            verifier: MockVerifier(defaultBinding: binding),
            deleter: MockDeleter(),
            ledgerCommitter: coldRestartCommitter,
            journalStore: freshColdRestartStore,
            livePairingIdProvider: { binding.pairingId }
        )
        let coldSummary = try coldRestartExec.reconcilePendingJournal()
        XCTAssertEqual(coldSummary, .clearedUnknown(attemptId: "att-promote-fail", itemCount: 1))
        XCTAssertTrue(coldRestartCommitter.committedBatches.isEmpty)
        XCTAssertNil(try FileSafeCleanupBatchJournalStore(directory: promoteFailDir).load())

        // 7. 折半重试预算由前后两半共同继承 retryCount + 1，原批次总重试严格封顶为 2 次：
        //    原始 4 张 (retry=0) 超龄 -> 拆为 [c1,c2](retry=1) 与 [c3,c4](retry=1)；
        //    [c1,c2](retry=1) 成功；[c3,c4](retry=1) 超龄 -> 拆为 [c3](retry=2) 与 [c4](retry=2)；
        //    [c3](retry=2) 再次超龄 -> 立即终止（不得给 [c3] 第 3 次重试）！
        let halveClock = Locked<UInt64>(1_000)
        let halveClaimCount = Locked<Int>(0)
        final class HalveClockJournal: SafeCleanupBatchJournalStoring, @unchecked Sendable {
            private let inner = InMemorySafeCleanupBatchJournalStore()
            private let onClaim: @Sendable () -> Void
            init(onClaim: @escaping @Sendable () -> Void) { self.onClaim = onClaim }
            func load() throws -> SafeCleanupPendingBatchRecord? { try inner.load() }
            func claimSubmittedUnknown(_ record: SafeCleanupPendingBatchRecord) throws {
                try inner.claimSubmittedUnknown(record)
                onClaim()
            }
            func promoteToSystemConfirmed(_ record: SafeCleanupPendingBatchRecord) throws {
                try inner.promoteToSystemConfirmed(record)
            }
            func clear(matchingAttemptId batchAttemptId: String) throws {
                try inner.clear(matchingAttemptId: batchAttemptId)
            }
        }
        let halveJournal = HalveClockJournal {
            let n = halveClaimCount.update { $0 += 1; return $0 }
            // 第 2 次（[c1,c2] retry=1）在有效期内，第 1/3/4 次全部超龄
            halveClock.update { $0 += (n == 2 ? 100 : 15_000) }
        }
        let halveVerifier = MockVerifier(defaultBinding: binding)
        let halveDeleter = MockDeleter()
        let halveExec = SafeCleanupExecutor(
            verifier: halveVerifier,
            deleter: halveDeleter,
            ledgerCommitter: MockCommitter(),
            journalStore: halveJournal,
            livePairingIdProvider: { binding.pairingId },
            monotonicNowMs: { halveClock.get() },
            deleteBatchMax: 4,
            maxEvidenceAgeMs: 10_000,
            maxReverifyRetriesPerBatch: 2
        )
        let halvePlan = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2, c3, c4], skippedMissingCount: 0, binding: binding)
        do {
            _ = try await halveExec.executeDeletion(plan: halvePlan)
            XCTFail("expected partialDeletionFailed due to evidenceExpired at retry=2 on second half")
        } catch let SafeCleanupError.partialDeletionFailed(completed, _) {
            XCTAssertEqual(completed.systemDeletedCount, 2)
        }
        // 精确复核批次序列：[4](retry=0) -> [2](retry=1 成功) -> [2](retry=1 超龄) -> [1](retry=2 超龄终止)
        XCTAssertEqual(halveVerifier.batchesRequested.map(\.count), [4, 2, 2, 1])
        XCTAssertEqual(halveDeleter.deleteCalls, [["id-r1", "id-r2"]])

        // 8. 跨入口串行互斥门（SafeCleanupExecutionGate）：并发进入的两个执行流严格互斥，maxConcurrent == 1 且零槽位冲突
        let gate = SafeCleanupExecutionGate()
        let sharedStore = FileSafeCleanupBatchJournalStore(directory: tmpDir)
        let activeCount = Locked<Int>(0)
        let maxConcurrent = Locked<Int>(0)
        let firstEntered = AsyncGate()
        let releaseFirst = AsyncGate()

        let t1 = Task { () -> Int in
            try await gate.withExclusiveAccess {
                let cur = activeCount.update { $0 += 1; return $0 }
                maxConcurrent.update { $0 = max($0, cur) }
                let exec = SafeCleanupExecutor(
                    verifier: MockVerifier(defaultBinding: binding),
                    deleter: MockDeleter(onBeforeDelete: { _, _ in
                        firstEntered.signal()
                        await releaseFirst.wait()
                    }),
                    ledgerCommitter: MockCommitter(),
                    journalStore: sharedStore,
                    livePairingIdProvider: { binding.pairingId },
                    attemptIdGenerator: { "att-gate-1" }
                )
                let res = try await exec.executeDeletion(plan: plan1)
                activeCount.update { $0 -= 1 }
                return res.systemDeletedCount
            }
        }
        await firstEntered.wait()

        let t2 = Task { () -> Int in
            try await gate.withExclusiveAccess {
                let cur = activeCount.update { $0 += 1; return $0 }
                maxConcurrent.update { $0 = max($0, cur) }
                let exec = SafeCleanupExecutor(
                    verifier: MockVerifier(defaultBinding: binding),
                    deleter: MockDeleter(),
                    ledgerCommitter: MockCommitter(),
                    journalStore: sharedStore,
                    livePairingIdProvider: { binding.pairingId },
                    attemptIdGenerator: { "att-gate-2" }
                )
                let res = try await exec.executeDeletion(plan: SafeCleanupVerifiedPlan(verifiedCandidates: [c2], skippedMissingCount: 0, binding: binding))
                activeCount.update { $0 -= 1 }
                return res.systemDeletedCount
            }
        }
        releaseFirst.signal()
        let r1 = try await t1.value
        let r2 = try await t2.value
        XCTAssertEqual(r1, 1)
        XCTAssertEqual(r2, 1)
        XCTAssertEqual(maxConcurrent.get(), 1, "跨入口并发调用必须严格串行，不得同时占有单槽")
        XCTAssertNil(try FileSafeCleanupBatchJournalStore(directory: tmpDir).load())
    }
}
