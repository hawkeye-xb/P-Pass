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

private final class MockDeleter: SystemPhotoDeleting, @unchecked Sendable {
    var deletableFilter: @Sendable ([String]) -> Set<String>
    var outcomesByBatchIndex: [SystemDeleteBatchOutcome]
    private(set) var deleteCalls: [[String]] = []
    private(set) var filterCalls: [[String]] = []

    init(
        deletableFilter: @escaping @Sendable ([String]) -> Set<String> = { Set($0) },
        outcomes: [SystemDeleteBatchOutcome] = [.deleted]
    ) {
        self.deletableFilter = deletableFilter
        self.outcomesByBatchIndex = outcomes
    }

    func filterDeletableIdentifiers(_ identifiers: [String]) async -> Set<String> {
        filterCalls.append(identifiers)
        return deletableFilter(identifiers)
    }

    func deleteAssets(localIdentifiers: [String]) async throws -> SystemDeleteBatchOutcome {
        let idx = deleteCalls.count
        deleteCalls.append(localIdentifiers)
        if idx < outcomesByBatchIndex.count {
            return outcomesByBatchIndex[idx]
        }
        return outcomesByBatchIndex.last ?? .deleted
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

        // 超时 Fail-Closed（毫秒级完成）
        let timeoutVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in
                try await Task.sleep(nanoseconds: 500_000_000)
                return AssetVerifyPresentReply(verified: [h1], missing: [])
            },
            capabilitiesProvider: { [SafeCleanupProto.capability] },
            timeoutMs: 10
        )
        do {
            _ = try await timeoutVerifier.verifyPresent(hashes: [h1])
            XCTFail("expected timedOut")
        } catch let error as SafeCleanupError {
            XCTAssertEqual(error, .timedOut)
        }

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
        let deleter = MockDeleter(
            deletableFilter: { ids in Set(ids.filter { $0 != "id-skip-del" }) },
            outcomes: [.deleted, .cancelled, .deleted]
        )
        let committer = MockCommitter()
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

        // 3. 多批删除：批1删2张并立即落账；批2第1张瞬间失去 canDelete 权限，批2弹出后用户取消 -> 批1已落账保留，批2未落账，批3未触发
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
                isDemo: false, isPaired: true, role: .guest, desktopCapability: .supported, isOnline: true, estimatedBytes: 100
            ),
            .hidden
        )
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

        // 1. Timeout
        let timeoutVerifier = ProtoSafeCleanupVerifier(
            invokeRPC: { _, _ in
                try await Task.sleep(nanoseconds: 500_000_000)
                return AssetVerifyPresentReply(verified: [cand.primaryHash], missing: [])
            },
            capabilitiesProvider: { [SafeCleanupProto.capability] },
            timeoutMs: 10
        )
        let timeoutExecutor = SafeCleanupExecutor(verifier: timeoutVerifier, deleter: deleter, ledgerCommitter: committer)
        do {
            _ = try await timeoutExecutor.verify(candidates: [cand])
            XCTFail("expected timedOut")
        } catch let error as SafeCleanupError {
            XCTAssertEqual(error, .timedOut)
        }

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
}
