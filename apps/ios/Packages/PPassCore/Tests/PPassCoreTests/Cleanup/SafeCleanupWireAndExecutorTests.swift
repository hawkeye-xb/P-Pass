import XCTest
@testable import PPassCore

private func makeHash(_ tag: UInt8) -> String {
    String(repeating: String(format: "%02x", tag), count: 32)
}

private final class MockVerifier: SafeCleanupCapabilityVerifying, @unchecked Sendable {
    var capabilityError: Error?
    var batchesRequested: [[String]] = []
    var inFlight = 0
    var maxConcurrentInFlight = 0
    var responder: @Sendable ([String]) async throws -> AssetVerifyPresentReply

    init(
        capabilityError: Error? = nil,
        responder: @escaping @Sendable ([String]) async throws -> AssetVerifyPresentReply = { hashes in
            AssetVerifyPresentReply(verified: hashes, missing: [])
        }
    ) {
        self.capabilityError = capabilityError
        self.responder = responder
    }

    func checkDesktopCapability() async throws {
        if let capabilityError {
            throw capabilityError
        }
    }

    func verifyPresent(hashes: [String]) async throws -> AssetVerifyPresentReply {
        if let capabilityError {
            throw capabilityError
        }
        inFlight += 1
        maxConcurrentInFlight = max(maxConcurrentInFlight, inFlight)
        batchesRequested.append(hashes)
        defer { inFlight -= 1 }
        return try await responder(hashes)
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
    var outcomesByBatchIndex: [SystemDeleteBatchOutcome?]
    var errorOnBatchIndex: [Int: Error]
    var onBeforeDelete: (@Sendable (Int, [String]) async -> Void)?
    private(set) var deleteCalls: [[String]] = []
    private(set) var validationCalls: [[String]] = []

    init(
        deletableFilter: @escaping @Sendable ([String]) -> Set<String> = { Set($0) },
        versionChangedFilter: @escaping @Sendable ([SafeCleanupCandidate]) -> Set<String> = { _ in [] },
        partialDeletedFilter: @escaping @Sendable ([String]) -> Set<String> = { Set($0) },
        outcomes: [SystemDeleteBatchOutcome?] = [nil],
        errorOnBatchIndex: [Int: Error] = [:],
        onBeforeDelete: (@Sendable (Int, [String]) async -> Void)? = nil
    ) {
        self.deletableFilter = deletableFilter
        self.versionChangedFilter = versionChangedFilter
        self.partialDeletedFilter = partialDeletedFilter
        self.outcomesByBatchIndex = outcomes
        self.errorOnBatchIndex = errorOnBatchIndex
        self.onBeforeDelete = onBeforeDelete
    }

    func validateDeletableCandidates(_ candidates: [SafeCleanupCandidate]) async -> PreDeleteValidationResult {
        let ids = candidates.map(\.localIdentifier)
        validationCalls.append(ids)
        let allowed = deletableFilter(ids)
        let changed = versionChangedFilter(candidates)
        var finalAllowed: Set<String> = []
        var cannotDeleteCount = 0
        var versionChangedCount = 0
        for id in ids {
            if changed.contains(id) {
                versionChangedCount += 1
            } else if allowed.contains(id) {
                finalAllowed.insert(id)
            } else {
                cannotDeleteCount += 1
            }
        }
        return PreDeleteValidationResult(
            deletableIdentifiers: finalAllowed,
            skippedCannotDeleteCount: cannotDeleteCount,
            skippedVersionChangedCount: versionChangedCount
        )
    }

    func deleteAssets(candidates: [SafeCleanupCandidate]) async throws -> SystemDeleteBatchOutcome {
        let ids = candidates.map(\.localIdentifier)
        let idx = deleteCalls.count
        deleteCalls.append(ids)
        if let hook = onBeforeDelete {
            await hook(idx, ids)
        }
        if let err = errorOnBatchIndex[idx] {
            throw err
        }
        let configured: SystemDeleteBatchOutcome? = idx < outcomesByBatchIndex.count
            ? outcomesByBatchIndex[idx]
            : outcomesByBatchIndex.last ?? nil
        switch configured {
        case .some(.cancelled):
            return .cancelled
        case .some(.deleted(let explicit)):
            return .deleted(deletedIdentifiers: explicit)
        case .none:
            return .deleted(deletedIdentifiers: partialDeletedFilter(ids))
        }
    }
}

private final class MockCommitter: SafeCleanupLedgerCommitting, @unchecked Sendable {
    private(set) var committedBatches: [[SafeCleanupCandidate]] = []

    func commitDeletedBatch(_ batch: [SafeCleanupCandidate]) throws {
        committedBatches.append(batch)
    }
}

final class SafeCleanupWireAndExecutorTests: XCTestCase {
    func testProtoConstantsAndWireSerdeDefaults() throws {
        XCTAssertEqual(SafeCleanupProto.capability, "asset.verify_present.v1")
        XCTAssertEqual(SafeCleanupProto.method, "asset.verify_present")
        XCTAssertEqual(SafeCleanupProto.verifyBatchMax, 200)
        XCTAssertEqual(SafeCleanupProto.verifyTimeoutMs, 15_000)
        XCTAssertEqual(SafeCleanupProto.deleteBatchMax, 5_000)

        let h1 = makeHash(0xab)
        XCTAssertTrue(SafeCleanupProto.isValidLowerHex64(h1))
        XCTAssertFalse(SafeCleanupProto.isValidLowerHex64(h1.uppercased()))
        XCTAssertFalse(SafeCleanupProto.isValidLowerHex64(String(h1.dropLast())))

        let req = AssetVerifyPresentRequest(hashes: [h1])
        let encoded = try JSONEncoder().encode(req)
        let decodedReq = try JSONDecoder().decode(AssetVerifyPresentRequest.self, from: encoded)
        XCTAssertEqual(decodedReq, req)

        let emptyReply = try JSONDecoder().decode(AssetVerifyPresentReply.self, from: Data("{}".utf8))
        XCTAssertEqual(emptyReply, AssetVerifyPresentReply(verified: [], missing: []))

        let onlyMissing = try JSONDecoder().decode(
            AssetVerifyPresentReply.self,
            from: Data("{\"missing\":[\"\(h1)\"]}".utf8)
        )
        XCTAssertEqual(onlyMissing.verified, [])
        XCTAssertEqual(onlyMissing.missing, [h1])
    }

    func testProtoVerifierCapabilityAndReplyValidationAndTimeout() async throws {
        let h1 = makeHash(0x01)
        let h2 = makeHash(0x02)

        // 缺能力直接阻断，RPC 不触发
        var rpcCalled = false
        let missingCapVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in
                rpcCalled = true
                return AssetVerifyPresentReply(verified: [h1], missing: [])
            },
            capabilitiesProvider: { ["timeline.v2"] }
        )
        do {
            _ = try await missingCapVerifier.verifyPresent(hashes: [h1])
            XCTFail("expected desktopLacksCapability")
        } catch let error as SafeCleanupError {
            XCTAssertEqual(error, .desktopLacksCapability)
        }
        XCTAssertFalse(rpcCalled)

        // 返回重迭 / 漏 hash 必须 Fail-Closed
        let overlapVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in AssetVerifyPresentReply(verified: [h1], missing: [h1]) },
            capabilitiesProvider: { [SafeCleanupProto.capability] }
        )
        do {
            _ = try await overlapVerifier.verifyPresent(hashes: [h1])
            XCTFail("expected invalidReply")
        } catch let error as SafeCleanupError {
            if case .invalidReply = error {} else { XCTFail("unexpected \(error)") }
        }

        let missingReturnVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in AssetVerifyPresentReply(verified: [h1], missing: []) },
            capabilitiesProvider: { [SafeCleanupProto.capability] }
        )
        do {
            _ = try await missingReturnVerifier.verifyPresent(hashes: [h1, h2])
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
                return AssetVerifyPresentReply(verified: [h1], missing: [])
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
        let verifier = MockVerifier()
        let executor = SafeCleanupExecutor(
            verifier: verifier,
            deleter: MockDeleter(),
            ledgerCommitter: MockCommitter()
        )
        let outcome = try await executor.verify(candidates: many)
        XCTAssertEqual(verifier.maxConcurrentInFlight, 1)
        XCTAssertEqual(verifier.batchesRequested.map(\.count), [200, 50])
        guard case .readyToDelete(let bigPlan) = outcome else {
            return XCTFail("expected readyToDelete")
        }
        XCTAssertEqual(bigPlan.verifiedCandidates.count, 250)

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
        let partialVerifier = MockVerifier { hashes in
            AssetVerifyPresentReply(
                verified: hashes.filter { $0 != cHash },
                missing: hashes.contains(cHash) ? [cHash] : []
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
            verifyBatchMax: 200,
            deleteBatchMax: 2
        )
        let partialOutcome = try await partialExec.verify(candidates: [liveCand, stillCand])
        guard case .needsPartialConfirmation(let partialPlan) = partialOutcome else {
            return XCTFail("expected needsPartialConfirmation")
        }
        XCTAssertEqual(partialPlan.skippedMissingCount, 1)
        XCTAssertEqual(partialPlan.verifiedCandidates.map(\.localIdentifier), ["still-1"])

        // 3. 多批删除：批1删2张并立即落账；批2第1张瞬间失去 canDelete 权限，批2弹出时已核批1落账、批2用户取消 -> 批1已落账保留，批2未落账，批3未触发
        let batchItems: [SafeCleanupCandidate] = [
            SafeCleanupCandidate(localIdentifier: "id-1", orderIds: [1], source: .backedUpOrder, primaryHash: makeHash(0x21), estimatedBytes: 100),
            SafeCleanupCandidate(localIdentifier: "id-2", orderIds: [2], source: .backedUpOrder, primaryHash: makeHash(0x22), estimatedBytes: 200),
            SafeCleanupCandidate(localIdentifier: "id-skip-del", orderIds: [3], source: .backedUpOrder, primaryHash: makeHash(0x23), estimatedBytes: 300),
            SafeCleanupCandidate(localIdentifier: "id-4", orderIds: [4], source: .backedUpOrder, primaryHash: makeHash(0x24), estimatedBytes: 400),
            SafeCleanupCandidate(localIdentifier: "id-5", orderIds: [5], source: .backedUpOrder, primaryHash: makeHash(0x25), estimatedBytes: 500),
        ]
        let batchPlan = SafeCleanupVerifiedPlan(verifiedCandidates: batchItems, skippedMissingCount: 0)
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
        let timeoutVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in
                await failClosedRpcHold.wait()
                return AssetVerifyPresentReply(verified: [cand.primaryHash], missing: [])
            },
            capabilitiesProvider: { [SafeCleanupProto.capability] },
            timeoutMs: 5_000,
            sleep: { _ in
                await failClosedClockGate.wait()
            }
        )
        let timeoutExecutor = SafeCleanupExecutor(verifier: timeoutVerifier, deleter: failClosedDeleter, ledgerCommitter: failClosedCommitter)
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
        let verifier = MockVerifier()
        let deleter1 = MockDeleter(
            versionChangedFilter: { cands in Set(cands.filter { $0.expectedSourceVersion == "v2" }.map(\.localIdentifier)) },
            partialDeletedFilter: { ids in Set(ids.filter { $0 != "id-3" }) }
        )
        let committer1 = MockCommitter()
        let exec1 = SafeCleanupExecutor(verifier: verifier, deleter: deleter1, ledgerCommitter: committer1, deleteBatchMax: 3)
        let plan1 = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2, c3], skippedMissingCount: 0)
        let res1 = try await exec1.executeDeletion(plan: plan1)
        XCTAssertEqual(res1.deletedCount, 1)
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
        let exec2 = SafeCleanupExecutor(verifier: verifier, deleter: deleter2, ledgerCommitter: committer2, deleteBatchMax: 2)
        let plan2 = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2, c3, c4], skippedMissingCount: 0)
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
        let verifyHold = AsyncGate()
        let verifier = MockVerifier { hashes in
            await verifyHold.wait()
            try Task.checkCancellation()
            return AssetVerifyPresentReply(verified: hashes, missing: [])
        }
        let c1 = SafeCleanupCandidate(localIdentifier: "c-1", orderIds: [1], source: .backedUpOrder, primaryHash: makeHash(0x71), estimatedBytes: 100)
        let c2 = SafeCleanupCandidate(localIdentifier: "c-2", orderIds: [2], source: .backedUpOrder, primaryHash: makeHash(0x72), estimatedBytes: 200)

        let deleter1 = MockDeleter()
        let committer1 = MockCommitter()
        let exec1 = SafeCleanupExecutor(verifier: verifier, deleter: deleter1, ledgerCommitter: committer1, deleteBatchMax: 1)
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
        let exec2 = SafeCleanupExecutor(verifier: MockVerifier(), deleter: deleter2, ledgerCommitter: committer2, deleteBatchMax: 1)
        let plan = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2], skippedMissingCount: 0)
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
        let batchBytes = Locked<[Int64]>([])
        let c1 = SafeCleanupCandidate(localIdentifier: "id-10", orderIds: [1], source: .backedUpOrder, primaryHash: makeHash(0x91), estimatedBytes: 120)
        let c2 = SafeCleanupCandidate(localIdentifier: "id-11", orderIds: [2], source: .backedUpOrder, primaryHash: makeHash(0x92), estimatedBytes: 380)
        let c3 = SafeCleanupCandidate(localIdentifier: "id-12", orderIds: [3], source: .backedUpOrder, primaryHash: makeHash(0x93), estimatedBytes: 250)
        let exec = SafeCleanupExecutor(
            verifier: MockVerifier(),
            deleter: MockDeleter(),
            ledgerCommitter: MockCommitter(),
            deleteBatchMax: 2,
            onBatchCommitted: { freed in batchBytes.update { $0.append(freed) } }
        )
        let plan = SafeCleanupVerifiedPlan(verifiedCandidates: [c1, c2, c3], skippedMissingCount: 0)
        let result = try await exec.executeDeletion(plan: plan)
        XCTAssertEqual(result.freedBytes, 750)
        XCTAssertEqual(batchBytes.get(), [500, 250])
    }
}
