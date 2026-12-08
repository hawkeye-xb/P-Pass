package com.hawkeyexb.ppass.ui

import android.content.ContentResolver
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.provider.MediaStore
import com.hawkeyexb.ppass.backup.SaveResult
import com.hawkeyexb.ppass.backup.galleryExportDisplayNamePrefix
import com.hawkeyexb.ppass.backup.isAssetSavedInGallery
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.TimelinePage
import com.hawkeyexb.ppass.transport.Pairing
import io.mockk.every
import io.mockk.mockk
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * #2310 INV-5 & INV-6 JVM 行为单测：
 * - 批量存回 / 分享 3 路受限并发 + 实时进度回调 + 异常/取消临时文件彻底清理；
 * - MediaStore 预判重（`P-Pass-<hash前12位>.` + `IS_PENDING = 0` + 异常容错）跳过下载与拷贝；
 * - 本机已有原图（`isMine == true`）直存 URI，省去临时文件拷贝，失败回退下载；
 * - 完整视频缓存只读复用；
 * - `TimelineSubscriptionHolder.appendNextPage` 分页去重与同游标并发防重。
 */
@OptIn(ExperimentalCoroutinesApi::class)
class AlbumBatchConcurrencyAndDedupTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val me = "a".repeat(64)
    private val other = "b".repeat(64)

    private fun asset(hash: String, isMine: Boolean = false, mediaType: String = "image/jpeg", bytes: Long = 128L) =
        AssetMeta(
            hash = hash,
            mediaType = mediaType,
            bytes = bytes,
            srcDevice = if (isMine) me else other,
        )

    @Test
    fun batch_save_runs_with_max_concurrency_3_reports_progress_and_cleans_staging() = runTest {
        val staging = File(tmp.root, "staging-save")
        val items = (1..6).map { idx -> asset(hash = "h$idx".padEnd(64, '0')) }
        val inFlight = AtomicInteger(0)
        val maxInFlight = AtomicInteger(0)
        val entered = CopyOnWriteArrayList<String>()
        val gates = items.associate { it.hash to CompletableDeferred<Unit>() }
        val firstWaveReady = CompletableDeferred<Unit>()
        val progressEvents = CopyOnWriteArrayList<Pair<Int, Int>>()

        val job = async {
            executeBatchSave(
                assets = items,
                localNodeId = me,
                stagingDir = staging,
                maxConcurrency = BATCH_MAX_CONCURRENCY,
                isAlreadySaved = { false },
                resolveLocalUri = { _, _ -> null },
                saveLocalUri = { _, _ -> error("should not use local uri") },
                findCachedVideo = { null },
                fetchToTemp = { a, _, dest ->
                    val now = inFlight.incrementAndGet()
                    maxInFlight.updateAndGet { prev -> maxOf(prev, now) }
                    entered.add(a.hash)
                    if (entered.size == 3) {
                        firstWaveReady.complete(Unit)
                    }
                    gates.getValue(a.hash).await()
                    dest.writeText("data-${a.hash}")
                    inFlight.decrementAndGet()
                    dest
                },
                saveFile = { f, _ ->
                    assertTrue(f.isFile)
                    SaveResult(mockk(relaxed = true), alreadyExisted = false)
                },
                onProgress = { done, total -> progressEvents += (done to total) },
            )
        }

        firstWaveReady.await()
        runCurrent()
        assertEquals("首波并发必须恰好为 3 路", 3, maxInFlight.get())
        assertEquals("超过 3 路的后续任务尚未进槽", 3, entered.size)

        gates.values.forEach { it.complete(Unit) }
        val summary = job.await()
        assertEquals(BatchSaveSummary(saved = 6, alreadyExisted = 0, failed = 0), summary)
        assertEquals(3, maxInFlight.get())
        assertEquals((1..6).map { it to 6 }, progressEvents.toList())
        assertFalse("批量存回结束后 staging 目录必须已清理", staging.exists())
    }

    @Test
    fun batch_save_pre_dedup_direct_local_uri_and_cached_video_skip_redundant_download() = runBlocking {
        val staging = File(tmp.root, "staging-priority")
        val cacheVideoFile = File(tmp.root, "cached-video.mp4").apply { writeBytes(ByteArray(256) { 1 }) }

        val alreadySavedItem = asset(hash = "1".repeat(64), isMine = true)
        val localMineItem = asset(hash = "2".repeat(64), isMine = true)
        val localBrokenFallbackItem = asset(hash = "3".repeat(64), isMine = true)
        val cachedVideoItem = asset(hash = "4".repeat(64), isMine = false, mediaType = "video/mp4", bytes = 256L)
        val remoteItem = asset(hash = "5".repeat(64), isMine = false)

        val fetchedHashes = mutableListOf<String>()
        val directUriSavedHashes = mutableListOf<String>()
        val resolvedUriForHashes = mutableListOf<String>()
        val fileSavedItems = mutableListOf<Pair<String, File>>()

        val summary = executeBatchSave(
            assets = listOf(alreadySavedItem, localMineItem, localBrokenFallbackItem, cachedVideoItem, remoteItem),
            localNodeId = me,
            stagingDir = staging,
            isAlreadySaved = { it.hash == alreadySavedItem.hash },
            resolveLocalUri = { a, isMine ->
                assertTrue(isMine)
                resolvedUriForHashes += a.hash
                "content://media/external/images/media/${a.hash.take(4)}"
            },
            saveLocalUri = { uri, a ->
                if (a.hash == localBrokenFallbackItem.hash) {
                    error("local uri read failed")
                }
                directUriSavedHashes += "$uri:${a.hash}"
                SaveResult(mockk(relaxed = true), alreadyExisted = false)
            },
            findCachedVideo = { a -> if (a.hash == cachedVideoItem.hash) cacheVideoFile else null },
            fetchToTemp = { a, _, dest ->
                fetchedHashes += a.hash
                dest.writeText("downloaded-${a.hash}")
                dest
            },
            saveFile = { f, a ->
                fileSavedItems += (a.hash to f)
                SaveResult(mockk(relaxed = true), alreadyExisted = false)
            },
        )

        assertEquals(BatchSaveSummary(saved = 4, alreadyExisted = 1, failed = 0), summary)
        assertFalse("已存在相册的照片绝不能查本地或下载", alreadySavedItem.hash in resolvedUriForHashes)
        assertFalse("已存在相册的照片绝不能下载", alreadySavedItem.hash in fetchedHashes)
        assertEquals(
            listOf("content://media/external/images/media/2222:${localMineItem.hash}"),
            directUriSavedHashes,
        )
        assertFalse("本机直存成功绝不能拉取或拷临时文件", localMineItem.hash in fetchedHashes)
        assertFalse("已完整命中的本地缓存视频绝不能重复下载", cachedVideoItem.hash in fetchedHashes)
        assertTrue("本地缓存视频直接复用且不得删除原缓存文件", cacheVideoFile.isFile)
        assertEquals(
            setOf(localBrokenFallbackItem.hash, remoteItem.hash),
            fetchedHashes.toSet(),
        )
        assertTrue(fileSavedItems.any { it.first == cachedVideoItem.hash && it.second == cacheVideoFile })
        assertFalse(staging.exists())
    }

    private fun fakeDisplayNameCursor(vararg names: String): Cursor {
        var idx = -1
        return mockk(relaxed = true) {
            every { moveToNext() } answers {
                idx += 1
                idx < names.size
            }
            every { getString(1) } answers { names[idx] }
        }
    }

    @Test
    fun gallery_pre_dedup_matches_display_name_prefix_and_handles_security_exception() = runBlocking {
        val hash = "abcdef1234567890".padEnd(64, 'a')
        val prefix = galleryExportDisplayNamePrefix(hash)
        assertEquals("P-Pass-abcdef123456.", prefix)
        val collectionUri = mockk<Uri>(relaxed = true)

        // 0. 空白 hash 直接返回 false，不触发查询
        val resolverNever = mockk<ContentResolver>()
        val ctxBlank = mockk<Context>()
        every { ctxBlank.contentResolver } returns resolverNever
        assertFalse(isAssetSavedInGallery(ctxBlank, asset(""), sdkInt = 30, collectionUri = collectionUri))

        // 1. 精确命中 P-Pass-<hash前12位>.
        val matchingCursor = fakeDisplayNameCursor("P-Pass-abcdef123456.jpg")
        val resolverHit = mockk<ContentResolver>()
        every {
            resolverHit.query(
                collectionUri,
                any(),
                match { it.contains(MediaStore.MediaColumns.DISPLAY_NAME) && it.contains("LIKE ?") && it.contains(MediaStore.MediaColumns.IS_PENDING) },
                match { it.contentEquals(arrayOf("$prefix%")) },
                null,
            )
        } returns matchingCursor
        val ctxHit = mockk<Context>()
        every { ctxHit.contentResolver } returns resolverHit
        assertTrue(isAssetSavedInGallery(ctxHit, asset(hash), sdkInt = 30, collectionUri = collectionUri))

        // 2. 通配符防误判：若 LIKE 命中其它前缀文件名，客户端前缀比对必须返回 false
        val falseLikeCursor = fakeDisplayNameCursor("P-Pass-otherfile.jpg")
        val resolverWildcard = mockk<ContentResolver>()
        every { resolverWildcard.query(collectionUri, any(), any(), any(), null) } returns falseLikeCursor
        val ctxWildcard = mockk<Context>()
        every { ctxWildcard.contentResolver } returns resolverWildcard
        assertFalse(isAssetSavedInGallery(ctxWildcard, asset(hash), sdkInt = 30, collectionUri = collectionUri))

        // 3. 权限异常时安全退回 false（不抛崩溃）
        val resolverDenied = mockk<ContentResolver>()
        every { resolverDenied.query(collectionUri, any(), any(), any(), null) } throws SecurityException("denied")
        val ctxDenied = mockk<Context>()
        every { ctxDenied.contentResolver } returns resolverDenied
        assertFalse(isAssetSavedInGallery(ctxDenied, asset(hash), sdkInt = 30, collectionUri = collectionUri))
    }

    @Test
    fun batch_prepare_share_runs_3_way_preserves_order_and_cleans_on_cancel_or_error() = runTest {
        val dir = File(tmp.root, "share-dir")
        val cachedVideo = File(tmp.root, "cached-vid.mp4").apply { writeText("video-cache-bytes") }
        val assets = listOf(
            asset(hash = "1".repeat(64)),
            asset(hash = "2".repeat(64), mediaType = "video/mp4", bytes = cachedVideo.length()),
            asset(hash = "3".repeat(64)),
            asset(hash = "4".repeat(64)),
            asset(hash = "5".repeat(64)),
        )
        val gates = assets.associate { it.hash to CompletableDeferred<Unit>() }
        val inFlight = AtomicInteger(0)
        val maxInFlight = AtomicInteger(0)
        val firstWaveReady = CompletableDeferred<Unit>()
        val entered = CopyOnWriteArrayList<String>()
        val progress = CopyOnWriteArrayList<Pair<Int, Int>>()

        val task = async {
            executeBatchPrepareShare(
                assets = assets,
                localNodeId = me,
                shareDirectory = dir,
                maxConcurrency = BATCH_MAX_CONCURRENCY,
                findCachedVideo = { a -> if (a.hash == assets[1].hash) cachedVideo else null },
                fetchToTemp = { a, _, dest ->
                    val cur = inFlight.incrementAndGet()
                    maxInFlight.updateAndGet { prev -> maxOf(prev, cur) }
                    entered += a.hash
                    if (entered.size == 3) {
                        firstWaveReady.complete(Unit)
                    }
                    gates.getValue(a.hash).await()
                    dest.writeText("share-${a.hash}")
                    inFlight.decrementAndGet()
                    dest
                },
                onProgress = { done, total -> progress += (done to total) },
            )
        }

        // asset[1] 命中视频缓存立即完成不阻塞 fetchToTemp，剩下 4 项里首波最多 3 个进槽
        firstWaveReady.await()
        runCurrent()
        assertEquals(3, maxInFlight.get())

        // 逆序释放以证明输出严格保持原输入顺序
        assets.reversed().forEach { gates.getValue(it.hash).complete(Unit) }
        val prepared = task.await()
        assertEquals(assets.map { it.hash }, prepared.map { it.second.hash })
        assertEquals((1..5).map { it to 5 }, progress.toList())
        assertTrue("缓存视频必须复制到 shareDir", prepared[1].first.readText() == "video-cache-bytes")
        assertTrue("原视频缓存必须保留", cachedVideo.isFile)

        // 失败/取消时必须清理已创建的分享临时文件
        val failGate = CompletableDeferred<Unit>()
        val failJob = launch {
            try {
                executeBatchPrepareShare(
                    assets = assets.take(3),
                    localNodeId = me,
                    shareDirectory = dir,
                    findCachedVideo = { null },
                    fetchToTemp = { a, _, dest ->
                        dest.writeText("partial")
                        if (a.hash == assets[1].hash) {
                            failGate.await()
                            throw IllegalStateException("boom")
                        }
                        dest
                    },
                )
            } catch (_: IllegalStateException) {
            }
        }
        runCurrent()
        failGate.complete(Unit)
        failJob.join()
        assertTrue("异常失败后 shareDir 临时文件必须全部清理", dir.listFiles().orEmpty().isEmpty())

        // 协程取消同样清理全部已生成临时文件并上抛 CancellationException
        val cancelGate = CompletableDeferred<Unit>()
        var sawCancel = false
        val cancelJob = launch {
            try {
                executeBatchPrepareShare(
                    assets = assets.take(2),
                    localNodeId = me,
                    shareDirectory = dir,
                    findCachedVideo = { null },
                    fetchToTemp = { _, _, dest ->
                        dest.writeText("temp")
                        cancelGate.await()
                        dest
                    },
                )
            } catch (_: CancellationException) {
                sawCancel = true
            }
        }
        runCurrent()
        cancelJob.cancel()
        cancelJob.join()
        assertTrue(sawCancel)
        assertTrue("取消后 shareDir 临时文件必须全部清理", dir.listFiles().orEmpty().isEmpty())
    }

    @Test
    fun timeline_holder_append_next_page_deduplicates_items_and_prevents_duplicate_cursor_fetches() = runTest {
        val pageCalls = mutableListOf<String?>()
        val channel = object : TimelineChannel {
            override val loader: TimelineLoader? = null
            override suspend fun loadPage(cursor: String?): TimelinePage {
                pageCalls += cursor
                return when (cursor) {
                    null -> TimelinePage(items = listOf(asset("h1"), asset("h2")), next = "c2")
                    "c2" -> TimelinePage(items = listOf(asset("h2"), asset("h3")), next = null)
                    else -> TimelinePage()
                }
            }
            override suspend fun subscribe(onConnected: suspend () -> Unit, onInvalidated: suspend () -> Unit) {
                CompletableDeferred<Unit>().await()
            }
            override fun onRefreshed(hashes: Set<String>) {}
            override fun onAppended(hashes: Set<String>) {}
        }
        val holder = TimelineSubscriptionHolder(
            scope = backgroundScope,
            currentPairing = { Pairing("a".repeat(64), "tok", "Mac") },
            channelFor = { channel },
        )
        holder.start()
        runCurrent()
        assertEquals(listOf("h1", "h2"), holder.items.map { it.hash })

        holder.appendNextPage("c2")
        assertEquals(listOf("h1", "h2", "h3"), holder.items.map { it.hash })
        assertEquals(listOf(null, "c2"), pageCalls)
        holder.stop()
    }
}
