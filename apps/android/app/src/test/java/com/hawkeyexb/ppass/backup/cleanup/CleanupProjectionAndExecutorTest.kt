// #2367：L2 资格投影 O(1) 查询（供 #2370 复用）、L3 SafeCleanupExecutor 子集提交与 L4 视觉/文案投影反证（INV-3 / INV-4）。
package com.hawkeyexb.ppass.backup.cleanup

import android.graphics.Bitmap
import androidx.compose.material3.SnackbarHostState
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.LocalFirstOriginals
import com.hawkeyexb.ppass.backup.LocalSourceIndex
import com.hawkeyexb.ppass.backup.OriginalReader
import com.hawkeyexb.ppass.backup.SavedGalleryEntry
import com.hawkeyexb.ppass.backup.folder.FOLDER_ID_FLAG
import com.hawkeyexb.ppass.backup.order.Order
import com.hawkeyexb.ppass.backup.order.OrderState
import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import com.hawkeyexb.ppass.proto.VerifyBinding
import com.hawkeyexb.ppass.ui.CLEANUP_PRIMARY_BUTTON_CONTAINER_COLOR
import com.hawkeyexb.ppass.ui.CLEANUP_PRIMARY_BUTTON_CONTENT_COLOR
import com.hawkeyexb.ppass.ui.PPColor
import com.hawkeyexb.ppass.ui.cleanupRetentionLabelRes
import com.hawkeyexb.ppass.ui.loadAlbumCoverThumb
import com.hawkeyexb.ppass.ui.loadCleanupCandidateThumb
import com.hawkeyexb.ppass.ui.showCancelledNoticeThenDismiss
import io.mockk.mockk
import java.io.File
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CleanupProjectionAndExecutorTest {

    private val now = 1_800_000_000_000L
    private val day = CLEANUP_DAY_MS

    @Test fun confirmedAtAndEmptyDetailsNeverBypassMissingFileCheck() = runTest {
        val row = order(1).copy(confirmedAt = now)
        val details = com.hawkeyexb.ppass.backup.flow.SyncRowIndex().project(listOf(row), "pair", com.hawkeyexb.ppass.backup.BackupScope(setOf(10L), null)) { error("confirmed") }
        assertTrue(details.isEmpty())
        val pool = buildCleanupLocalPool(nowMs = now, scopeBucketIds = setOf(10L), orders = listOf(row),
            orderMedia = mapOf(1L to media(1)), savedEntries = emptyMap(), savedMediaByUri = emptyMap())
        val candidate = CleanupProjection(pool, osSupported = true).eligibilityForHash(hash('a')).candidate!!
        var checks = 0
        val executor = SafeCleanupExecutor<List<String>>(
            sdkInt = TRASH_MIN_API, checkCapability = {},
            verifyBatch = { chunk, _ ->
                checks++
                AssetVerifyPresentReply(emptyList(), chunk, VerifyBinding("pair", "a".repeat(32), "b".repeat(32), "c".repeat(64)))
            },
            submit = { error("must not submit") }, launch = { error("must not trash") },
            probeTrashedIds = { error("must not probe") }, release = { error("must not release") },
        )
        val failure = runCatching { executor.submit(listOf(candidate)) }.exceptionOrNull()
        assertEquals(CleanupFailure.NOTHING_VERIFIED, (failure as? CleanupAbort)?.failure)
        assertEquals(1, checks)
    }

    private fun hash(ch: Char): String = ch.toString().repeat(64)

    private fun order(
        id: Long,
        mediaId: Long = id,
        bucketId: Long = 10L,
        contentHash: String? = hash('a'),
        state: OrderState = OrderState.CONFIRMED,
        sourceMissing: Boolean = false,
        version: String = "100:4096",
        locationRedacted: Boolean = false,
    ) = Order(
        id = id,
        mediaId = mediaId,
        sourceVersion = version,
        bucketId = bucketId,
        contentHash = contentHash,
        state = state,
        attempts = 0,
        pairingId = "pair",
        createdAtMs = 0L,
        updatedAtMs = 0L,
        sourceMissing = sourceMissing,
        locationRedacted = locationRedacted,
    )

    private fun media(
        id: Long,
        bucketId: Long = 10L,
        version: String = "100:4096",
        bytes: Long = 4096L,
        ageDays: Long = 40L,
        favorite: Boolean = false,
        uri: String = "content://media/external/images/media/$id",
    ) = CleanupMedia(
        mediaId = id,
        uri = uri,
        bucketId = bucketId,
        sourceVersion = version,
        bytes = bytes,
        dateTakenMs = now - ageDays * day,
        dateAddedMs = now - ageDays * day,
        isFavorite = favorite,
        mimeType = "image/jpeg",
    )

    @Test
    fun `inv3 l2 eligibility queries filter folder unconfirmed edited remote and os version in O(1)`() {
        val validHash = hash('1')
        val recentFavHash = hash('2')
        val savedHash = hash('3')
        val folderHash = hash('4')
        val unconfirmedHash = hash('5')
        val editedHash = hash('6')
        val remoteOnlyHash = hash('7')

        val savedUri = "content://media/external/images/media/30"
        val pool = buildCleanupLocalPool(
            nowMs = now,
            scopeBucketIds = setOf(10L),
            orders = listOf(
                order(id = 1, mediaId = 1, contentHash = validHash),
                order(id = 2, mediaId = 2, contentHash = recentFavHash),
                order(id = 4, mediaId = FOLDER_ID_FLAG or 4L, contentHash = folderHash),
                order(id = 5, mediaId = 5, contentHash = unconfirmedHash, state = OrderState.PENDING),
                order(id = 6, mediaId = 6, contentHash = editedHash, version = "999:4096"),
            ),
            orderMedia = mapOf(
                1L to media(1, bytes = 5_000L, ageDays = 45L),
                2L to media(2, bytes = 3_000L, ageDays = 1L, favorite = true),
                (FOLDER_ID_FLAG or 4L) to media(FOLDER_ID_FLAG or 4L, bytes = 2_000L),
                5L to media(5, bytes = 2_000L),
                6L to media(6, version = "100:4096", bytes = 2_000L),
            ),
            savedEntries = mapOf(
                savedHash to SavedGalleryEntry(savedUri, bytes = 6_000L, savedAtEpochMs = now - 2 * day),
            ),
            savedMediaByUri = mapOf(
                savedUri to media(30, bytes = 6_000L, ageDays = 2L, uri = savedUri),
            ),
        )

        val projection = CleanupProjection(pool, osSupported = true)

        // 单张 O(1) 查询（含大小写归一化）
        val valid = projection.eligibilityForHash(validHash.uppercase())
        assertTrue(valid.isEligible)
        assertEquals(1L, valid.candidate?.mediaId)
        assertEquals(5_000L, valid.releasableBytes)
        assertNull(valid.ineligibleReason)

        // 最近收藏图 & 刚存回图：手动单张/多选（#2370）允许用户显式移除
        val recentFav = projection.eligibilityForHash(recentFavHash)
        assertTrue(recentFav.isEligible)
        assertEquals(3_000L, recentFav.releasableBytes)

        val saved = projection.eligibilityForHash(savedHash)
        assertTrue(saved.isEligible)
        assertEquals(CleanupOrigin.SAVED_TO_GALLERY, saved.candidate?.origin)
        assertEquals(6_000L, saved.releasableBytes)

        // 红线拦截：素材文件夹 / 未确认 / 已编辑 / 纯远端
        assertEquals(CleanupIneligibleReason.FOLDER_SOURCE, projection.eligibilityForHash(folderHash).ineligibleReason)
        assertEquals(CleanupIneligibleReason.UNCONFIRMED_OR_EDITED, projection.eligibilityForHash(unconfirmedHash).ineligibleReason)
        assertEquals(CleanupIneligibleReason.UNCONFIRMED_OR_EDITED, projection.eligibilityForHash(editedHash).ineligibleReason)
        assertEquals(CleanupIneligibleReason.NOT_PRESENT_ON_DEVICE, projection.eligibilityForHash(remoteOnlyHash).ineligibleReason)

        // 多选混合查询：去重 + 跳过不可移除项
        val batch = projection.batchEligibilityForHashes(
            listOf(validHash, validHash, recentFavHash, savedHash, folderHash, editedHash, remoteOnlyHash),
        )
        assertEquals(7, batch.requestedCount)
        assertEquals(listOf(1L, 2L, 30L), batch.eligibleCandidates.map { it.mediaId })
        assertEquals(14_000L, batch.totalReleasableBytes)
        assertEquals(3, batch.skippedCount)

        // 移除已释放条目后零延迟更新内存投影
        val updated = projection.withoutMediaIds(setOf(1L))
        assertFalse(updated.eligibilityForHash(validHash).isEligible)
        assertEquals(CleanupIneligibleReason.NOT_PRESENT_ON_DEVICE, updated.eligibilityForHash(validHash).ineligibleReason)
        assertTrue(updated.eligibilityForHash(recentFavHash).isEligible)

        // Android API < 30 严格屏蔽
        val unsupported = CleanupProjection(pool, osSupported = false)
        assertFalse(unsupported.eligibilityForHash(validHash).isEligible)
        assertEquals(CleanupIneligibleReason.UNSUPPORTED_OS, unsupported.eligibilityForHash(validHash).ineligibleReason)
        assertTrue(unsupported.batchEligibilityForHashes(listOf(validHash)).eligibleCandidates.isEmpty())
    }

    @Test
    fun `inv3 l3 SafeCleanupExecutor submits subsets with fail-closed verify partial confirm and ledger commit`() = runTest {
        val h1 = hash('a')
        val h2 = hash('b')
        val testBinding = VerifyBinding(
            pairingId = "pair-1",
            libraryId = "0123456789abcdef0123456789abcdef",
            daemonInstanceId = "fedcba9876543210fedcba9876543210",
            rootFingerprint = "aa".repeat(32),
        )
        val c1 = CleanupCandidate(1L, 10L, "content://media/external/images/media/1", h1, 4_000L, "1:4000", 1L, 1L, false, CleanupOrigin.BACKUP_LEDGER, "image/jpeg")
        val c2 = CleanupCandidate(2L, 10L, "content://media/external/images/media/2", h2, 6_000L, "2:6000", 2L, 2L, false, CleanupOrigin.BACKUP_LEDGER, "image/jpeg")

        // 1) 全量验真通过 → 能力检查 + 实盘验真 + 每批强绑定复核 + 系统回收站 + 探针 + 落账
        var capChecks = 0
        val committed = ArrayList<Long>()
        val executorOk = SafeCleanupExecutor<List<String>>(
            sdkInt = TRASH_MIN_API,
            checkCapability = { capChecks += 1 },
            verifyBatch = { chunk, _ -> AssetVerifyPresentReply(verified = chunk, missing = emptyList(), binding = testBinding) },
            submit = { uris -> uris },
            launch = { batchLaunch ->
                assertNull(batchLaunch.finalHandoffCheck())
                TrashLaunchOutcome.Approved
            },
            probeTrashedIds = { ids -> ids.toSet() },
            release = { batch -> batch.mapTo(committed) { it.mediaId } },
        )
        val okOutcome = executorOk.submit(listOf(c1, c2)) as SafeCleanupSubmissionOutcome.Finished
        val completed = okOutcome.result as TrashRunResult.Completed
        assertEquals(1, capChecks)
        assertEquals(listOf(1L, 2L), completed.released.map { it.mediaId })
        assertEquals(listOf(1L, 2L), committed)

        // 2) 部分缺失 → 返回 NeedsPartialConfirmation，0 次系统回收站调用
        var trashCallsPartial = 0
        val executorPartial = SafeCleanupExecutor<List<String>>(
            sdkInt = TRASH_MIN_API,
            checkCapability = {},
            verifyBatch = { _, _ -> AssetVerifyPresentReply(verified = listOf(h1), missing = listOf(h2), binding = testBinding) },
            submit = { uris -> trashCallsPartial += 1; uris },
            launch = { TrashLaunchOutcome.Approved },
            probeTrashedIds = { ids -> ids.toSet() },
            release = {},
        )
        val partialOutcome = executorPartial.submit(listOf(c1, c2)) as SafeCleanupSubmissionOutcome.NeedsPartialConfirmation
        assertEquals(listOf(1L), partialOutcome.verified.map { it.mediaId })
        assertEquals(1, partialOutcome.skipped)
        assertEquals(testBinding, partialOutcome.binding)
        assertEquals("部分缺失未经二次确认前绝不可调系统回收站", 0, trashCallsPartial)

        // 3) 电脑离线 / 验真失败 → Fail-Closed 抛错且 0 次回收站调用
        var trashCallsFail = 0
        val executorOffline = SafeCleanupExecutor<List<String>>(
            sdkInt = TRASH_MIN_API,
            checkCapability = { throw CleanupAbort(CleanupFailure.DISCONNECTED, "offline") },
            verifyBatch = { _, _ -> error("must not verify when capability check failed") },
            submit = { uris -> trashCallsFail += 1; uris },
            launch = { TrashLaunchOutcome.Approved },
            probeTrashedIds = { ids -> ids.toSet() },
            release = {},
        )
        val offlineError = runCatching { executorOffline.submit(listOf(c1)) }.exceptionOrNull() as? CleanupAbort
        assertEquals(CleanupFailure.DISCONNECTED, offlineError?.failure)
        assertEquals(0, trashCallsFail)

        // 4) Android API < 30 硬拒绝且 0 次验真/回收站调用
        var verifyCallsOldOs = 0
        val executorOldOs = SafeCleanupExecutor<List<String>>(
            sdkInt = 29,
            checkCapability = { verifyCallsOldOs += 1 },
            verifyBatch = { _, _ -> error("must not call") },
            submit = { error("must not call") },
            launch = { error("must not call") },
            probeTrashedIds = { error("must not call") },
            release = { error("must not call") },
        )
        val oldOsError = runCatching { executorOldOs.submit(listOf(c1)) }.exceptionOrNull()
        assertTrue(oldOsError is UnsupportedOsVersionException)
        assertEquals(0, verifyCallsOldOs)
    }

    @Test
    fun `inv2 ui projection enforces monotonic segmented range order ink primary button and label resources`() {
        assertEquals(
            "释放范围分段顺序应为由远及近 90天前 / 30天前 / 7天前 / 全部（可释放容量严格单调递增，默认选中 30天前）",
            listOf(
                CleanupRetention.LAST_90,
                CleanupRetention.LAST_30,
                CleanupRetention.LAST_7,
                CleanupRetention.ALL,
            ),
            CleanupRetention.DISPLAY_ORDER,
        )
        assertEquals(CleanupRetention.LAST_30, CleanupRetention.DEFAULT)
        assertEquals(R.string.cleanup_retention_7, cleanupRetentionLabelRes(CleanupRetention.LAST_7))
        assertEquals(R.string.cleanup_retention_30, cleanupRetentionLabelRes(CleanupRetention.LAST_30))
        assertEquals(R.string.cleanup_retention_90, cleanupRetentionLabelRes(CleanupRetention.LAST_90))
        assertEquals(R.string.cleanup_retention_all, cleanupRetentionLabelRes(CleanupRetention.ALL))

        // 验证沿 DISPLAY_ORDER 切换时，可释放字节数严格单调非递减（90天前 ≤ 30天前 ≤ 7天前 ≤ 全部）
        val pool = CleanupLocalPool(
            eligibleCandidates = listOf(
                CleanupCandidate(1L, 10L, "u1", hash('1'), 1_000L, "v", now - 3 * day, now - 3 * day, false, CleanupOrigin.BACKUP_LEDGER, "image/jpeg"),
                CleanupCandidate(2L, 10L, "u2", hash('2'), 2_000L, "v", now - 15 * day, now - 15 * day, false, CleanupOrigin.BACKUP_LEDGER, "image/jpeg"),
                CleanupCandidate(3L, 10L, "u3", hash('3'), 4_000L, "v", now - 45 * day, now - 45 * day, false, CleanupOrigin.BACKUP_LEDGER, "image/jpeg"),
                CleanupCandidate(4L, 10L, "u4", hash('4'), 8_000L, "v", now - 120 * day, now - 120 * day, false, CleanupOrigin.BACKUP_LEDGER, "image/jpeg"),
            ),
            capturedAtMs = now,
        )
        val projection = CleanupProjection(pool)
        val bytesAlongOrder = CleanupRetention.DISPLAY_ORDER.map { retention ->
            projection.projectBatch(retention = retention, protectFavorites = true, nowMs = now).releasableBytes
        }
        assertEquals(listOf(8_000L, 12_000L, 14_000L, 15_000L), bytesAlongOrder)

        // 主按钮必须是墨黑 PPColor.Ink，彻底移除报错红 PPColor.Act
        assertEquals(PPColor.Ink, CLEANUP_PRIMARY_BUTTON_CONTAINER_COLOR)
        assertNotEquals(PPColor.Act, CLEANUP_PRIMARY_BUTTON_CONTAINER_COLOR)
        assertEquals(PPColor.Paper, CLEANUP_PRIMARY_BUTTON_CONTENT_COLOR)
    }

    @Test
    fun `inv4 cancelled notice snackbar dismisses state only after showSnackbar completes and never self-cancels on first frame`() = runTest {
        val hostState = SnackbarHostState()
        var dismissCount = 0
        var showFlag = true
        var effectJob: Job? = null

        // 模拟 Compose LaunchedEffect(showCancelledNotice)：一旦 onDismiss 把 showFlag 翻回 false，
        // 下一帧重组立刻取消该 effectJob。若在 showSnackbar 之前调用 onDismiss，Snackbar 会当场被取消并消失。
        effectJob = launch {
            showCancelledNoticeThenDismiss(
                snackbarHostState = hostState,
                message = "已取消释放",
                onDismiss = {
                    dismissCount += 1
                    showFlag = false
                    effectJob?.cancel()
                },
            )
        }

        advanceUntilIdle()
        assertTrue("Snackbar 展示期间绝不可提前把 showCancelledNotice 翻回 false", showFlag)
        assertEquals("Snackbar 尚未结束前不得提前触发 onDismissCancelledNotice", 0, dismissCount)
        val activeSnackbar = hostState.currentSnackbarData
        assertEquals("Snackbar 必须保持可见且文案准确", "已取消释放", activeSnackbar?.visuals?.message)

        // 模拟 Snackbar 自然展示完毕 / 用户关闭
        activeSnackbar!!.dismiss()
        advanceUntilIdle()
        assertFalse("Snackbar 结束后应清空 showCancelledNotice 标记", showFlag)
        assertEquals("Snackbar 结束后应恰好触发 1 次 onDismissCancelledNotice", 1, dismissCount)
        assertNull(hostState.currentSnackbarData)

        // 取消路径：展示期间若页面退出取消协程，finally 仍必须清空状态避免下次进入重复弹提示
        var cancelDismissCount = 0
        val cancelHost = SnackbarHostState()
        val cancelJob = launch {
            showCancelledNoticeThenDismiss(
                snackbarHostState = cancelHost,
                message = "已取消释放",
                onDismiss = { cancelDismissCount += 1 },
            )
        }
        advanceUntilIdle()
        assertEquals("取消前不得提前触发 onDismiss", 0, cancelDismissCount)
        assertEquals("已取消释放", cancelHost.currentSnackbarData?.visuals?.message)
        cancelJob.cancel()
        advanceUntilIdle()
        assertEquals("协程被外部取消时 finally 仍必须清理取消标记", 1, cancelDismissCount)
        assertNull(cancelHost.currentSnackbarData)
    }

    @Test
    fun `inv3 cleanup thumb reads candidate uri directly populates cache and skips remote loader`() = runTest {
        val uri = "content://media/external/video/media/77"
        val contentHash = hash('c')
        val candidate = CleanupCandidate(
            mediaId = 77L,
            bucketId = 10L,
            uri = uri,
            contentHash = contentHash,
            bytes = 8_192L,
            sourceVersion = "200:8192",
            protectAnchorMs = now - 40 * day,
            takenAtMs = now - 40 * day,
            isFavorite = false,
            origin = CleanupOrigin.BACKUP_LEDGER,
            mimeType = "video/mp4",
        )
        val localBmp = mockk<Bitmap>(relaxed = true)
        val fallbackBmp = mockk<Bitmap>(relaxed = true)
        var directUriCalls = 0
        var lastDirectUri: String? = null
        var lastDirectPx = 0
        var remoteCalls = 0
        val cache = HashMap<String, Bitmap>()

        val originals = LocalFirstOriginals(
            reader = object : OriginalReader<Bitmap> {
                override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): Bitmap? = null
                override suspend fun thumbUnchecked(uri: String, maxPx: Int): Bitmap? {
                    directUriCalls++
                    lastDirectUri = uri
                    lastDirectPx = maxPx
                    return localBmp
                }
                override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean = false
            },
            loadIndex = { LocalSourceIndex.EMPTY },
        )
        val localMedia = LocalFirstLoader(
            local = originals,
            remoteThumb = { _, _ ->
                remoteCalls++
                fallbackBmp
            },
            remoteDownload = { _, _ -> },
        )

        val got = loadCleanupCandidateThumb(
            candidate = candidate,
            localOriginals = originals,
            localMedia = localMedia,
            cacheGet = { cache[it] },
            cachePut = { k, b -> cache[k] = b },
        )
        assertEquals(localBmp, got)
        assertEquals(1, directUriCalls)
        assertEquals(uri, lastDirectUri)
        assertEquals(256, lastDirectPx)
        assertEquals("直读本机 URI 命中时严禁走远端网络 loader", 0, remoteCalls)
        assertEquals("命中缩略图必须写入内存缓存", localBmp, cache["$contentHash/256"])

        // 二次读取走缓存，不重复读盘
        val cached = loadCleanupCandidateThumb(
            candidate = candidate,
            localOriginals = originals,
            localMedia = localMedia,
            cacheGet = { cache[it] },
            cachePut = { k, b -> cache[k] = b },
        )
        assertEquals(localBmp, cached)
        assertEquals(1, directUriCalls)

        // 反证：直读 URI 返回 null 时才兜底回退 localMedia
        cache.clear()
        val missOriginals = LocalFirstOriginals(
            reader = object : OriginalReader<Bitmap> {
                override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): Bitmap? = null
                override suspend fun thumbUnchecked(uri: String, maxPx: Int): Bitmap? = null
                override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean = false
            },
            loadIndex = { LocalSourceIndex.EMPTY },
        )
        val missMedia = LocalFirstLoader(
            local = missOriginals,
            remoteThumb = { _, _ ->
                remoteCalls++
                fallbackBmp
            },
            remoteDownload = { _, _ -> },
        )
        val fellBack = loadCleanupCandidateThumb(
            candidate = candidate,
            localOriginals = missOriginals,
            localMedia = missMedia,
            cacheGet = { cache[it] },
            cachePut = { k, b -> cache[k] = b },
        )
        assertEquals(fallbackBmp, fellBack)
        assertEquals(1, remoteCalls)
    }

    @Test
    fun `inv3 album cover prefers localMedia before remote loader and caches result`() = runTest {
        val coverHash = hash('d')
        val localBmp = mockk<Bitmap>(relaxed = true)
        var remoteCalls = 0
        val cache = HashMap<String, Bitmap>()
        val index = LocalSourceIndex.of(
            sequenceOf(order(id = 1L, mediaId = 88L, contentHash = coverHash, version = "100:4096")),
        )
        val originals = LocalFirstOriginals(
            reader = object : OriginalReader<Bitmap> {
                override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): Bitmap? =
                    if (uri.endsWith("/88") && maxPx == 256) localBmp else null
                override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean = false
            },
            loadIndex = { index },
            resolveUri = { _, id -> "content://media/external/images/media/$id" },
        )
        val localMedia = LocalFirstLoader(
            local = originals,
            remoteThumb = { _, _ ->
                remoteCalls++
                null
            },
            remoteDownload = { _, _ -> },
        )

        val loaded = loadAlbumCoverThumb(
            coverHash = coverHash,
            localMedia = localMedia,
            loader = null,
            cacheGet = { cache[it] },
            cachePut = { k, b -> cache[k] = b },
        )
        assertEquals(localBmp, loaded)
        assertEquals("本机原图命中封面时不得回退远端请求", 0, remoteCalls)
        assertEquals(localBmp, cache["$coverHash/256"])
    }
}
