import Foundation
import XCTest
@testable import PPassCore

private func projectionHash(_ byte: UInt8) -> String {
    String(repeating: String(format: "%02x", byte), count: 32)
}

final class SafeCleanupProjectionTests: XCTestCase {
    private let dayMs: Int64 = 86_400_000
    private let nowMs: Int64 = 1_800_000_000_000

    // INV-1: 基于同一份 L0+L1 快照纯内存切换 30天前 / 7天前 / 90天前 / 全部已备份 与收藏保护开关，结果实时一致。
    func testBatchProjectionSwitchesWindowsAndFavoritesInMemory() {
        let pool = SafeCleanupSnapshotPool(
            rawCandidates: [
                // 3 天前普通图
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-3d",
                    orderId: 1,
                    source: .backedUpOrder,
                    primaryHash: projectionHash(0x01),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 3 * dayMs,
                    isFavorite: false,
                    canDelete: true,
                    estimatedBytes: 1_000
                ),
                // 15 天前普通图
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-15d",
                    orderId: 2,
                    source: .backedUpOrder,
                    primaryHash: projectionHash(0x02),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 15 * dayMs,
                    isFavorite: false,
                    canDelete: true,
                    estimatedBytes: 2_000
                ),
                // 45 天前普通图
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-45d",
                    orderId: 3,
                    source: .backedUpOrder,
                    primaryHash: projectionHash(0x03),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 45 * dayMs,
                    isFavorite: false,
                    canDelete: true,
                    estimatedBytes: 4_000
                ),
                // 120 天前收藏图
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-120d-fav",
                    orderId: 4,
                    source: .backedUpOrder,
                    primaryHash: projectionHash(0x04),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 120 * dayMs,
                    isFavorite: true,
                    canDelete: true,
                    estimatedBytes: 8_000
                ),
                // 120 天前普通图
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-120d",
                    orderId: 5,
                    source: .backedUpOrder,
                    primaryHash: projectionHash(0x05),
                    orderConfirmed: true,
                    creationDateMs: nowMs - 120 * dayMs,
                    isFavorite: false,
                    canDelete: true,
                    estimatedBytes: 16_000
                ),
            ],
            photoAccessDenied: false,
            folderSummary: nil,
            capturedAtMs: nowMs
        )

        let projection = SafeCleanupProjection(pool: pool)

        // 默认：30 天前 + 保护收藏 → ph-45d + ph-120d
        let d30 = projection.projectBatch(
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .days30, includeFavorites: false)
        )
        XCTAssertEqual(Set(d30.eligible.map(\.localIdentifier)), ["ph-45d", "ph-120d"])
        XCTAssertEqual(d30.totalEstimatedBytes, 20_000)
        XCTAssertEqual(d30.excludedByFavoriteCount, 1)
        XCTAssertEqual(d30.excludedByTimeWindowCount, 2)

        // 切至 7 天前 + 保护收藏 → ph-15d + ph-45d + ph-120d
        let d7 = projection.projectBatch(
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .days7, includeFavorites: false)
        )
        XCTAssertEqual(Set(d7.eligible.map(\.localIdentifier)), ["ph-15d", "ph-45d", "ph-120d"])
        XCTAssertEqual(d7.totalEstimatedBytes, 22_000)

        // 切至 90 天前 + 保护收藏 → ph-120d
        let d90 = projection.projectBatch(
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .days90, includeFavorites: false)
        )
        XCTAssertEqual(d90.eligible.map(\.localIdentifier), ["ph-120d"])
        XCTAssertEqual(d90.totalEstimatedBytes, 16_000)

        // 验证沿 displayOrder（90天前 / 30天前 / 7天前 / 全部）切换时，可释放容量严格单调非递减且默认 30 天前
        XCTAssertEqual(CleanupProtectionWindow.displayOrder, [.days90, .days30, .days7, .all])
        XCTAssertEqual(CleanupFilterOptions().protectionWindow, .days30)
        let bytesAlongOrder = CleanupProtectionWindow.displayOrder.map { window in
            projection.projectBatch(
                scope: .allInBackupScope,
                options: CleanupFilterOptions(protectionWindow: window, includeFavorites: false)
            ).totalEstimatedBytes
        }
        XCTAssertEqual(bytesAlongOrder, [16_000, 20_000, 22_000, 23_000])

        // 切至 全部已备份 + 关闭收藏保护 → 全部 5 张
        let allWithFav = projection.projectBatch(
            scope: .allInBackupScope,
            options: CleanupFilterOptions(protectionWindow: .all, includeFavorites: true)
        )
        XCTAssertEqual(allWithFav.eligible.count, 5)
        XCTAssertEqual(allWithFav.totalEstimatedBytes, 31_000)
        XCTAssertEqual(allWithFav.favoriteIncludedCount, 1)
    }

    // INV-3: O(1) 单张与多选资格查询（供 #2370 图库手动移除直接复用）精确拦截所有安全红线。
    func testEligibilityQueriesFilterAllSafetyRedlinesForSingleAndMultiSelect() {
        let validHash = projectionHash(0x11)
        let recentFavHash = projectionHash(0x12)
        let folderHash = projectionHash(0x13)
        let unconfirmedHash = projectionHash(0x14)
        let editedHash = projectionHash(0x15)
        let readOnlyHash = projectionHash(0x16)
        let incompleteLiveHash = projectionHash(0x17)
        let remoteOnlyHash = projectionHash(0x18)

        let pool = SafeCleanupSnapshotPool(
            rawCandidates: [
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-valid",
                    orderId: 10,
                    source: .backedUpOrder,
                    primaryHash: validHash,
                    orderConfirmed: true,
                    creationDateMs: nowMs - 40 * dayMs,
                    canDelete: true,
                    estimatedBytes: 5_000
                ),
                // 最近拍摄且收藏的图：批量默认保护，但 #2370 手动单选/多选移除允许用户显式移除
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-recent-fav",
                    orderId: 11,
                    source: .backedUpOrder,
                    primaryHash: recentFavHash,
                    orderConfirmed: true,
                    creationDateMs: nowMs - 1 * dayMs,
                    isFavorite: true,
                    canDelete: true,
                    estimatedBytes: 3_000
                ),
                SafeCleanupRawCandidate(
                    localIdentifier: "folder:src1:a.jpg",
                    sourceIdentifier: "folder:src1:a.jpg",
                    orderId: 12,
                    source: .backedUpOrder,
                    primaryHash: folderHash,
                    orderConfirmed: true,
                    creationDateMs: nowMs - 40 * dayMs,
                    canDelete: true,
                    estimatedBytes: 2_000,
                    isFolderSource: true
                ),
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-unconfirmed",
                    orderId: 13,
                    source: .backedUpOrder,
                    primaryHash: unconfirmedHash,
                    orderConfirmed: false,
                    creationDateMs: nowMs - 40 * dayMs,
                    canDelete: true,
                    estimatedBytes: 2_000
                ),
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-edited",
                    orderId: 14,
                    source: .backedUpOrder,
                    primaryHash: editedHash,
                    orderConfirmed: true,
                    sourceVersionMatches: false,
                    creationDateMs: nowMs - 40 * dayMs,
                    canDelete: true,
                    estimatedBytes: 2_000
                ),
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-readonly",
                    orderId: 15,
                    source: .backedUpOrder,
                    primaryHash: readOnlyHash,
                    orderConfirmed: true,
                    creationDateMs: nowMs - 40 * dayMs,
                    canDelete: false,
                    estimatedBytes: 2_000
                ),
                SafeCleanupRawCandidate(
                    localIdentifier: "ph-incomplete-live",
                    orderId: 16,
                    source: .backedUpOrder,
                    primaryHash: incompleteLiveHash,
                    orderConfirmed: true,
                    isLivePhoto: true,
                    companionConfirmed: false,
                    companionHash: nil,
                    creationDateMs: nowMs - 40 * dayMs,
                    canDelete: true,
                    estimatedBytes: 6_000
                ),
            ],
            capturedAtMs: nowMs
        )

        let projection = SafeCleanupProjection(pool: pool)

        // 单张 O(1) 查询（含大小写归一化）
        let validResult = projection.eligibility(forHash: validHash.uppercased())
        XCTAssertTrue(validResult.isEligible)
        XCTAssertEqual(validResult.candidate?.localIdentifier, "ph-valid")
        XCTAssertEqual(validResult.releasableBytes, 5_000)
        XCTAssertNil(validResult.ineligibleReason)

        let recentFavResult = projection.eligibility(forHash: recentFavHash)
        XCTAssertTrue(recentFavResult.isEligible)
        XCTAssertEqual(recentFavResult.releasableBytes, 3_000)

        XCTAssertEqual(projection.eligibility(forHash: folderHash).ineligibleReason, .folderSource)
        XCTAssertFalse(projection.eligibility(forHash: folderHash).isEligible)

        XCTAssertEqual(projection.eligibility(forHash: unconfirmedHash).ineligibleReason, .unconfirmedOrEdited)
        XCTAssertEqual(projection.eligibility(forHash: editedHash).ineligibleReason, .unconfirmedOrEdited)
        XCTAssertEqual(projection.eligibility(forHash: readOnlyHash).ineligibleReason, .cannotDelete)
        XCTAssertEqual(projection.eligibility(forHash: incompleteLiveHash).ineligibleReason, .incompleteLivePhoto)
        XCTAssertEqual(projection.eligibility(forHash: remoteOnlyHash).ineligibleReason, .notPresentOnDevice)

        // 多选混合查询（重复 hash 去重 + 跳过纯远端/素材文件夹/不可删）
        let batch = projection.batchEligibility(forHashes: [
            validHash,
            validHash, // duplicate of same localIdentifier
            recentFavHash,
            folderHash,
            readOnlyHash,
            remoteOnlyHash,
        ])
        XCTAssertEqual(batch.requestedCount, 6)
        XCTAssertEqual(batch.eligibleCandidates.map(\.localIdentifier), ["ph-valid", "ph-recent-fav"])
        XCTAssertEqual(batch.totalReleasableBytes, 8_000)
        XCTAssertEqual(batch.skippedCount, 3)

        // 移除已删除资产后零延迟更新内存投影
        let afterRemoval = projection.removing(localIdentifiers: ["ph-valid"])
        XCTAssertFalse(afterRemoval.eligibility(forHash: validHash).isEligible)
        XCTAssertEqual(afterRemoval.eligibility(forHash: validHash).ineligibleReason, .notPresentOnDevice)
        XCTAssertTrue(afterRemoval.eligibility(forHash: recentFavHash).isEligible)
    }

    // INV-3: L3 SafeCleanupExecutor.submit 支持给定候选子集直接提交（Fail-Closed 验真 + 部分缺失阻断 + 落账）。
    func testExecutorSubmitReusesSamePipelineForSelectedSubset() async throws {
        let h1 = projectionHash(0x31)
        let h2 = projectionHash(0x32)
        let c1 = SafeCleanupCandidate(localIdentifier: "ph-1", orderIds: [1], source: .backedUpOrder, primaryHash: h1, estimatedBytes: 4_000)
        let c2 = SafeCleanupCandidate(localIdentifier: "ph-2", orderIds: [2], source: .backedUpOrder, primaryHash: h2, estimatedBytes: 6_000)

        // 场景 A: 全量验真通过 → 直接删除并落账
        let binding = VerifyBinding(
            pairingId: "pair-subset",
            libraryId: "0123456789abcdef0123456789abcdef",
            daemonInstanceId: "fedcba9876543210fedcba9876543210",
            rootFingerprint: projectionHash(0xee)
        )
        let verifierAll = StubSubsetVerifier(verified: [h1, h2], missing: [], binding: binding)
        let deleterAll = StubSubsetDeleter()
        let committerAll = StubSubsetCommitter()
        let executorAll = SafeCleanupExecutor(
            verifier: verifierAll,
            deleter: deleterAll,
            ledgerCommitter: committerAll,
            livePairingIdProvider: { binding.pairingId }
        )

        let outcomeAll = try await executorAll.submit(candidates: [c1, c2])
        guard case .completed(let result) = outcomeAll else {
            return XCTFail("expected .completed, got \(outcomeAll)")
        }
        XCTAssertEqual(result.deletedCount, 2)
        XCTAssertEqual(result.systemDeletedCount, 2)
        XCTAssertFalse(result.ledgerCommitFailed)
        XCTAssertEqual(result.freedBytes, 10_000)
        XCTAssertEqual(committerAll.committedIds, ["ph-1", "ph-2"])

        // 场景 B: 部分缺失 → Fail-Closed 返回 needsPartialConfirmation，0 次系统删除调用
        let verifierPartial = StubSubsetVerifier(verified: [h1], missing: [h2], binding: binding)
        let deleterPartial = StubSubsetDeleter()
        let committerPartial = StubSubsetCommitter()
        let executorPartial = SafeCleanupExecutor(
            verifier: verifierPartial,
            deleter: deleterPartial,
            ledgerCommitter: committerPartial,
            livePairingIdProvider: { binding.pairingId }
        )

        let outcomePartial = try await executorPartial.submit(candidates: [c1, c2])
        guard case .needsPartialConfirmation(let plan) = outcomePartial else {
            return XCTFail("expected .needsPartialConfirmation, got \(outcomePartial)")
        }
        XCTAssertEqual(plan.verifiedCandidates.map(\.localIdentifier), ["ph-1"])
        XCTAssertEqual(plan.skippedMissingCount, 1)
        XCTAssertEqual(plan.binding, binding)
        XCTAssertEqual(deleterPartial.deleteCallCount, 0)
        XCTAssertTrue(committerPartial.committedIds.isEmpty)

        // 场景 C: 电脑离线/断连 → Fail-Closed 抛错且 0 次删除
        let verifierOffline = StubSubsetVerifier(verified: [], missing: [], binding: binding, error: SafeCleanupError.disconnected)
        let deleterOffline = StubSubsetDeleter()
        let committerOffline = StubSubsetCommitter()
        let executorOffline = SafeCleanupExecutor(
            verifier: verifierOffline,
            deleter: deleterOffline,
            ledgerCommitter: committerOffline,
            livePairingIdProvider: { binding.pairingId }
        )
        do {
            _ = try await executorOffline.submit(candidates: [c1])
            XCTFail("expected disconnected error")
        } catch let err as SafeCleanupError {
            XCTAssertEqual(err, .disconnected)
        }
        XCTAssertEqual(deleterOffline.deleteCallCount, 0)
    }
}

private final class StubSubsetVerifier: SafeCleanupCapabilityVerifying, @unchecked Sendable {
    private let verified: [String]
    private let missing: [String]
    private let binding: VerifyBinding
    private let error: Error?

    init(verified: [String], missing: [String], binding: VerifyBinding, error: Error? = nil) {
        self.verified = verified
        self.missing = missing
        self.binding = binding
        self.error = error
    }

    func checkDesktopCapability() async throws {
        if let error { throw error }
    }

    func verifyPresent(hashes: [String], expectedBinding: VerifyBinding?) async throws -> AssetVerifyPresentReply {
        if let error { throw error }
        let wanted = Set(hashes)
        return AssetVerifyPresentReply(
            verified: verified.filter { wanted.contains($0) },
            missing: missing.filter { wanted.contains($0) },
            binding: binding
        )
    }
}

private final class StubSubsetDeleter: SystemPhotoDeleting, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var deleteCallCount: Int {
        lock.lock(); defer { lock.unlock() }; return calls
    }

    func prepareDeleteBatch(_ candidates: [SafeCleanupCandidate], batchAttemptId: String) async throws -> PreparedDeleteBatch {
        PreparedDeleteBatch(batchAttemptId: batchAttemptId, submittedCandidates: candidates)
    }

    func executePreparedDeleteBatch(
        _ prepared: PreparedDeleteBatch,
        preHandoffCheck: @Sendable () -> PreHandoffCheckFailure?
    ) async throws -> SystemDeleteHandoffOutcome {
        if let failure = preHandoffCheck() {
            return .abortedBeforeSystemCall(failure)
        }
        lock.lock(); calls += 1; lock.unlock()
        return .deleted(deletedIdentifiers: Set(prepared.submittedIds))
    }
}

private final class StubSubsetCommitter: SafeCleanupLedgerCommitting, @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []

    var committedIds: [String] {
        lock.lock(); defer { lock.unlock() }; return ids
    }

    func commitDeletedBatch(_ batch: [SafeCleanupCandidate]) throws {
        lock.lock()
        ids.append(contentsOf: batch.map(\.localIdentifier))
        lock.unlock()
    }
}
