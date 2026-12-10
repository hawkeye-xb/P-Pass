package com.hawkeyexb.ppass.ui

import android.content.ContentResolver
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.provider.MediaStore
import com.hawkeyexb.ppass.backup.SaveResult
import com.hawkeyexb.ppass.backup.galleryExportDisplayNamePrefix
import com.hawkeyexb.ppass.backup.isAssetSavedInGallery
import com.hawkeyexb.ppass.backup.writeLegacyGalleryFileAtomically
import com.hawkeyexb.ppass.cache.CACHE_LOW_SPACE_THRESHOLD_BYTES
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.InMemoryOfflineIndexStore
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.ThreeBucketQuota
import com.hawkeyexb.ppass.cache.findCompleteOriginalInBucket
import com.hawkeyexb.ppass.cache.originalBucketPrefix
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
import org.junit.Assert.assertNull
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
        val localFamilySavedItem = asset(hash = "6".repeat(64), isMine = false)
        val localBrokenFallbackItem = asset(hash = "3".repeat(64), isMine = true)
        val cachedVideoItem = asset(hash = "4".repeat(64), isMine = false, mediaType = "video/mp4", bytes = 256L)
        val remoteItem = asset(hash = "5".repeat(64), isMine = false)

        val fetchedHashes = mutableListOf<String>()
        val directUriSavedHashes = mutableListOf<String>()
        val resolvedUriForHashes = mutableListOf<String>()
        val fileSavedItems = mutableListOf<Pair<String, File>>()

        val summary = executeBatchSave(
            assets = listOf(
                alreadySavedItem,
                localMineItem,
                localFamilySavedItem,
                localBrokenFallbackItem,
                cachedVideoItem,
                remoteItem,
            ),
            localNodeId = me,
            stagingDir = staging,
            isAlreadySaved = { it.hash == alreadySavedItem.hash },
            resolveLocalUri = { a, _ ->
                resolvedUriForHashes += a.hash
                when (a.hash) {
                    localMineItem.hash, localFamilySavedItem.hash, localBrokenFallbackItem.hash ->
                        "content://media/external/images/media/${a.hash.take(4)}"
                    else -> null
                }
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

        assertEquals(BatchSaveSummary(saved = 5, alreadyExisted = 1, failed = 0), summary)
        assertFalse("已存在相册的照片绝不能查本地或下载", alreadySavedItem.hash in resolvedUriForHashes)
        assertFalse("已存在相册的照片绝不能下载", alreadySavedItem.hash in fetchedHashes)
        assertEquals(
            listOf(
                "content://media/external/images/media/2222:${localMineItem.hash}",
                "content://media/external/images/media/6666:${localFamilySavedItem.hash}",
            ),
            directUriSavedHashes,
        )
        assertFalse("本机直存成功绝不能拉取或拷临时文件", localMineItem.hash in fetchedHashes)
        assertFalse("跨设备已存回本机的照片移除 isMine 门控后同样零网络直存", localFamilySavedItem.hash in fetchedHashes)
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

        // 1. 精确命中 P-Pass-<hash前12位>.，且 API 30+ selection 必须显式限定 IS_PENDING = 0 AND IS_TRASHED = 0
        val matchingCursor = fakeDisplayNameCursor("P-Pass-abcdef123456.jpg")
        val pendingZeroRegex = Regex("${Regex.escape(MediaStore.MediaColumns.IS_PENDING)}\\s*=\\s*0\\b")
        val trashedZeroRegex = Regex("${Regex.escape(MediaStore.MediaColumns.IS_TRASHED)}\\s*=\\s*0\\b")
        val resolverHit = mockk<ContentResolver>()
        every {
            resolverHit.query(
                collectionUri,
                any(),
                match {
                    it.contains(MediaStore.MediaColumns.DISPLAY_NAME) &&
                        it.contains("LIKE ?") &&
                        pendingZeroRegex.containsMatchIn(it) &&
                        trashedZeroRegex.containsMatchIn(it)
                },
                match { it.contentEquals(arrayOf("$prefix%")) },
                null,
            )
        } returns matchingCursor
        val ctxHit = mockk<Context>()
        every { ctxHit.contentResolver } returns resolverHit
        assertTrue(isAssetSavedInGallery(ctxHit, asset(hash), sdkInt = 30, collectionUri = collectionUri))

        // 1b. API 29 不带 IS_TRASHED 列（向后兼容 Android 10）
        val resolverApi29 = mockk<ContentResolver>()
        every {
            resolverApi29.query(
                collectionUri,
                any(),
                match {
                    it.contains(MediaStore.MediaColumns.DISPLAY_NAME) &&
                        pendingZeroRegex.containsMatchIn(it) &&
                        !it.contains(MediaStore.MediaColumns.IS_TRASHED)
                },
                match { it.contentEquals(arrayOf("$prefix%")) },
                null,
            )
        } returns fakeDisplayNameCursor("P-Pass-abcdef123456.jpg")
        val ctxApi29 = mockk<Context>()
        every { ctxApi29.contentResolver } returns resolverApi29
        assertTrue(isAssetSavedInGallery(ctxApi29, asset(hash), sdkInt = 29, collectionUri = collectionUri))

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
        assertEquals(assets.map { it.hash }, prepared.items.map { it.second.hash })
        assertEquals((1..5).map { it to 5 }, progress.toList())
        assertTrue("缓存视频必须复制到 shareDir", prepared.items[1].first.readText() == "video-cache-bytes")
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
        val c2Started = CompletableDeferred<Unit>()
        val releaseC2 = CompletableDeferred<Unit>()
        val channel = object : TimelineChannel {
            override val loader: TimelineLoader? = null
            override suspend fun loadPage(cursor: String?): TimelinePage {
                pageCalls += cursor
                return when (cursor) {
                    null -> TimelinePage(items = listOf(asset("h1"), asset("h2")), next = "c2")
                    "c2" -> {
                        c2Started.complete(Unit)
                        releaseC2.await()
                        TimelinePage(items = listOf(asset("h2"), asset("h3")), next = null)
                    }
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

        val firstAppend = async { holder.appendNextPage("c2") }
        runCurrent()
        c2Started.await()

        // 第一次 "c2" 在途时再次触发，必须立刻返回 ALREADY_IN_FLIGHT 且绝不重复发 RPC
        val secondResult = holder.appendNextPage("c2")
        assertEquals(AppendPageResult.ALREADY_IN_FLIGHT, secondResult)
        assertEquals(listOf(null, "c2"), pageCalls)

        releaseC2.complete(Unit)
        val firstResult = firstAppend.await()
        assertEquals(AppendPageResult.APPENDED, firstResult)
        assertEquals(listOf("h1", "h2", "h3"), holder.items.map { it.hash })
        assertEquals(listOf(null, "c2"), pageCalls)
        holder.stop()
    }

    @Test
    fun legacy_gallery_atomic_write_cleans_temp_on_failure_allows_fallback_and_protects_existing() {
        val dir = tmp.newFolder("pics-legacy")
        val name = "P-Pass-abcdef123456.jpg"
        val target = File(dir, name)

        // 1. 直存读流写到一半抛异常：不得留下残缺 target 或孤立临时文件
        var threw = false
        try {
            writeLegacyGalleryFileAtomically(dir, name) {
                object : java.io.InputStream() {
                    private var count = 0
                    override fun read(): Int {
                        if (count++ < 4) return 'A'.code
                        throw IllegalStateException("local uri read interrupted")
                    }
                }
            }
        } catch (_: IllegalStateException) {
            threw = true
        }
        assertTrue(threw)
        assertFalse("失败写入不得遗留残缺目标文件", target.exists())
        assertTrue("失败写入必须清理临时文件", dir.listFiles().orEmpty().isEmpty())

        // 2. 紧接回退写入完整原图：必须真正落盘且 alreadyExisted == false
        val (savedFile, existedAfterFail) = writeLegacyGalleryFileAtomically(dir, name) {
            "FULL_IMAGE_BYTES".byteInputStream()
        }
        assertFalse(existedAfterFail)
        assertEquals(target, savedFile)
        assertEquals("FULL_IMAGE_BYTES", target.readText())

        // 3. 真正已存在的完整文件：不得被覆盖且直接返回 alreadyExisted == true
        val (existingFile, alreadyExisted) = writeLegacyGalleryFileAtomically(dir, name) {
            error("should not reopen source when full file already exists")
        }
        assertTrue(alreadyExisted)
        assertEquals(target, existingFile)
        assertEquals("FULL_IMAGE_BYTES", target.readText())
    }

    @Test
    fun concurrent_batch_saves_use_isolated_staging_dirs_and_cancel_only_cleans_own_dir() = runTest {
        val rootShare = tmp.newFolder("share-save-root")
        val dirA = createBatchSaveStagingDir(rootShare)
        val dirB = createBatchSaveStagingDir(rootShare)
        assertTrue("连续两次批量存回必须分配独立暂存子目录", dirA != dirB)

        val a1 = asset(hash = "1".repeat(64))
        val b1 = asset(hash = "2".repeat(64))
        val gateAEntered = CompletableDeferred<Unit>()
        val gateAHold = CompletableDeferred<Unit>()
        val gateBEntered = CompletableDeferred<Unit>()
        val gateBHold = CompletableDeferred<Unit>()
        var fileBAtFetch: File? = null

        val jobA = launch {
            try {
                executeBatchSave(
                    assets = listOf(a1),
                    localNodeId = me,
                    stagingDir = dirA,
                    isAlreadySaved = { false },
                    resolveLocalUri = { _, _ -> null },
                    saveLocalUri = { _, _ -> error("unused") },
                    findCachedVideo = { null },
                    fetchToTemp = { _, _, dest ->
                        dest.writeText("temp-A")
                        gateAEntered.complete(Unit)
                        gateAHold.await()
                        dest
                    },
                    saveFile = { f, _ -> SaveResult(mockk(relaxed = true), alreadyExisted = false) },
                )
            } catch (_: CancellationException) {
            }
        }
        val jobB = async {
            executeBatchSave(
                assets = listOf(b1),
                localNodeId = me,
                stagingDir = dirB,
                isAlreadySaved = { false },
                resolveLocalUri = { _, _ -> null },
                saveLocalUri = { _, _ -> error("unused") },
                findCachedVideo = { null },
                fetchToTemp = { _, _, dest ->
                    dest.writeText("temp-B")
                    fileBAtFetch = dest
                    gateBEntered.complete(Unit)
                    gateBHold.await()
                    dest
                },
                saveFile = { f, _ ->
                    assertTrue("B 批暂存文件不得被正在取消的 A 批误删", f.isFile && f.readText() == "temp-B")
                    SaveResult(mockk(relaxed = true), alreadyExisted = false)
                },
            )
        }

        gateAEntered.await()
        gateBEntered.await()
        jobA.cancel()
        jobA.join()
        assertFalse("取消 A 批只应清理 A 自己的目录", dirA.exists())
        assertTrue("B 批暂存文件必须完整保留", fileBAtFetch?.isFile == true)

        gateBHold.complete(Unit)
        val summaryB = jobB.await()
        assertEquals(BatchSaveSummary(saved = 1, alreadyExisted = 0, failed = 0), summaryB)
        assertFalse("B 批完成后应清理自己的独立目录", dirB.exists())
    }

    @Test
    fun concurrent_batch_shares_use_isolated_dirs_and_cancel_never_deletes_other_batch_files() = runTest {
        val rootShare = tmp.newFolder("share-batch-root")
        val dirA = createBatchShareDir(rootShare)
        val dirB = createBatchShareDir(rootShare)
        assertTrue("每次分享必须分配独立子目录", dirA != dirB)

        val a1 = asset(hash = "3".repeat(64))
        val b1 = asset(hash = "4".repeat(64))
        val preparedB = executeBatchPrepareShare(
            assets = listOf(b1),
            localNodeId = me,
            shareDirectory = dirB,
            findCachedVideo = { null },
            fetchToTemp = { _, _, dest ->
                dest.writeText("delivered-B")
                dest
            },
        )
        assertEquals("delivered-B", preparedB.items.single().first.readText())

        // 启动 A 批并在写入后取消，验证只清 dirA、不删 dirB 中已交付文件
        val gateAEntered = CompletableDeferred<Unit>()
        val gateAHold = CompletableDeferred<Unit>()
        val jobA = launch {
            try {
                executeBatchPrepareShare(
                    assets = listOf(a1),
                    localNodeId = me,
                    shareDirectory = dirA,
                    findCachedVideo = { null },
                    fetchToTemp = { _, _, dest ->
                        dest.writeText("stale-A")
                        gateAEntered.complete(Unit)
                        gateAHold.await()
                        dest
                    },
                )
            } catch (_: CancellationException) {
            }
        }
        gateAEntered.await()
        jobA.cancel()
        jobA.join()

        assertFalse("A 批取消后只应删自己的目录", dirA.exists())
        assertTrue("B 批已交付的分享文件绝不能被 A 批删除", preparedB.items.single().first.isFile)
        assertEquals("delivered-B", preparedB.items.single().first.readText())

        // B 批按自己的 batchDir 清理也只删 B 目录
        deleteBatchDirectoryRecursively(preparedB.batchDir)
        assertFalse(dirB.exists())
    }

    @Test
    fun timeline_holder_stale_append_after_refresh_does_not_overwrite_items_cursor_or_cache() = runTest {
        val daemonId = "a".repeat(64)
        val store = InMemoryOfflineIndexStore()
        val oldAppendEntered = CompletableDeferred<Unit>()
        val oldAppendRelease = CompletableDeferred<Unit>()
        val refreshCount = AtomicInteger(0)
        val appendedNotifications = CopyOnWriteArrayList<Set<String>>()

        val channel = object : TimelineChannel {
            override val loader: TimelineLoader? = null
            override suspend fun loadPage(cursor: String?): TimelinePage = when (cursor) {
                null -> if (refreshCount.getAndIncrement() == 0) {
                    TimelinePage(items = listOf(asset("h1"), asset("h2")), next = "C_old")
                } else {
                    TimelinePage(items = listOf(asset("h_new1"), asset("h_new2")), next = "C_new")
                }
                "C_old" -> {
                    oldAppendEntered.complete(Unit)
                    oldAppendRelease.await()
                    TimelinePage(items = listOf(asset("h_stale3")), next = "C_stale")
                }
                "C_new" -> TimelinePage(items = listOf(asset("h_fresh3")), next = null)
                else -> TimelinePage()
            }
            override suspend fun subscribe(onConnected: suspend () -> Unit, onInvalidated: suspend () -> Unit) {
                CompletableDeferred<Unit>().await()
            }
            override fun onRefreshed(hashes: Set<String>) {}
            override fun onAppended(hashes: Set<String>) { appendedNotifications += hashes }
        }

        val holder = TimelineSubscriptionHolder(
            scope = backgroundScope,
            currentPairing = { Pairing(daemonId, "tok", "Mac") },
            channelFor = { channel },
            offlineIndex = store,
        )
        holder.start()
        runCurrent()
        assertEquals(listOf("h1", "h2"), holder.items.map { it.hash })
        assertEquals("C_old", holder.next)

        // 先发起旧游标 C_old 分页并挂起
        val staleAppend = async { holder.appendNextPage("C_old") }
        oldAppendEntered.await()

        // 刷新替换首屏为 C_new
        holder.refresh()
        runCurrent()
        assertEquals(listOf("h_new1", "h_new2"), holder.items.map { it.hash })
        assertEquals("C_new", holder.next)

        // 放行旧分页响应：必须被忽略，不能污染 items/next/缓存/onAppended
        oldAppendRelease.complete(Unit)
        val staleResult = staleAppend.await()
        assertEquals(AppendPageResult.STALE_IGNORED, staleResult)
        assertEquals(listOf("h_new1", "h_new2"), holder.items.map { it.hash })
        assertEquals("C_new", holder.next)
        assertFalse("h_stale3" in store.loadAssets(daemonId).map { it.hash })
        assertTrue(appendedNotifications.isEmpty())

        // 未被刷新打断的正常分页应顺利提交
        val normalResult = holder.appendNextPage("C_new")
        assertEquals(AppendPageResult.APPENDED, normalResult)
        assertEquals(listOf("h_new1", "h_new2", "h_fresh3"), holder.items.map { it.hash })
        assertEquals(null, holder.next)
        assertTrue("h_fresh3" in store.loadAssets(daemonId).map { it.hash })
        holder.stop()
    }

    @Test
    fun timeline_holder_append_failure_preserves_cursor_sets_error_and_retry_succeeds() = runTest {
        var failNextC2 = true
        val channel = object : TimelineChannel {
            override val loader: TimelineLoader? = null
            override suspend fun loadPage(cursor: String?): TimelinePage = when (cursor) {
                null -> TimelinePage(items = listOf(asset("h1"), asset("h2")), next = "c2")
                "c2" -> {
                    if (failNextC2) {
                        failNextC2 = false
                        throw IllegalStateException("page timeout")
                    }
                    TimelinePage(items = listOf(asset("h3")), next = null)
                }
                else -> TimelinePage()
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
        assertEquals("c2", holder.next)

        // 分页请求失败：保留游标 c2 并暴露 appendError，不能误清空为末页
        val failRes = holder.appendNextPage("c2")
        assertEquals(AppendPageResult.FAILED, failRes)
        assertEquals("c2", holder.next)
        assertTrue(!holder.appendError.isNullOrBlank())

        // 重试成功后追加数据并清空游标与错误状态
        val okRes = holder.appendNextPage("c2")
        assertEquals(AppendPageResult.APPENDED, okRes)
        assertEquals(listOf("h1", "h2", "h3"), holder.items.map { it.hash })
        assertEquals(null, holder.next)
        assertEquals(null, holder.appendError)
        holder.stop()
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun timeline_append_rejects_stale_cursor_read_before_refresh_without_rpc() = runTest {
        var refreshCount = 0
        val pageCalls = CopyOnWriteArrayList<String?>()
        val channel = object : TimelineChannel {
            override val loader: TimelineLoader? = null
            override suspend fun loadPage(cursor: String?): TimelinePage {
                pageCalls += cursor
                return when (cursor) {
                    null -> {
                        refreshCount++
                        if (refreshCount == 1) {
                            TimelinePage(items = listOf(asset("v1-h1")), next = "C_old")
                        } else {
                            TimelinePage(items = listOf(asset("v2-h1")), next = "C_new")
                        }
                    }
                    "C_new" -> TimelinePage(items = listOf(asset("v2-h2")), next = null)
                    else -> error("stale cursor $cursor must not trigger RPC")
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
        val staleCursor = holder.next
        assertEquals("C_old", staleCursor)

        // 全量刷新后 next 变为 C_new
        holder.refresh()
        runCurrent()
        assertEquals("C_new", holder.next)
        val callsAfterRefresh = pageCalls.size

        // 用刷新前读取的旧游标 C_old 调用 appendNextPage，必须在入口直接拒绝，0 次 RPC，且保留 C_new
        val staleRes = holder.appendNextPage(staleCursor!!)
        assertEquals(AppendPageResult.STALE_IGNORED, staleRes)
        assertEquals(callsAfterRefresh, pageCalls.size)
        assertEquals("C_new", holder.next)

        // 传入过期 expectedVersion 时同样入口拒绝
        val wrongVersionRes = holder.appendNextPage("C_new", expectedVersion = 0L)
        assertEquals(AppendPageResult.STALE_IGNORED, wrongVersionRes)
        assertEquals(callsAfterRefresh, pageCalls.size)

        // 当前有效游标 C_new 正常续拉
        val okRes = holder.appendNextPage("C_new")
        assertEquals(AppendPageResult.APPENDED, okRes)
        assertEquals(listOf("v2-h1", "v2-h2"), holder.items.map { it.hash })
        assertEquals(null, holder.next)
        holder.stop()
    }

    @Test
    fun active_batch_share_registry_protects_live_share_and_sweeps_orphaned_dirs() {
        ActiveBatchShareRegistry.clearForTests()
        try {
            val rootShareDir = tmp.newFolder("cache-share")
            val activeDir = createBatchShareDir(rootShareDir).apply {
                mkdirs()
                File(this, "share-0.jpg").writeText("live")
            }
            val orphanedDir = createBatchShareDir(rootShareDir).apply {
                mkdirs()
                File(this, "share-0.jpg").writeText("orphan")
            }
            val unrelatedDir = File(rootShareDir, "other-temp").apply {
                mkdirs()
                File(this, "keep.txt").writeText("keep")
            }

            ActiveBatchShareRegistry.register(activeDir)
            val sweptFirst = ActiveBatchShareRegistry.sweepOrphanedShareDirs(rootShareDir)
            assertEquals(1, sweptFirst)
            assertTrue("活跃分享目录不得被误删", activeDir.exists())
            assertFalse("未注册的孤立 batch-share-* 目录必须被清扫", orphanedDir.exists())
            assertTrue("非 batch-share-* 目录不受影响", unrelatedDir.exists())

            ActiveBatchShareRegistry.unregister(activeDir)
            val sweptSecond = ActiveBatchShareRegistry.sweepOrphanedShareDirs(rootShareDir)
            assertEquals(1, sweptSecond)
            assertFalse("注销后再次清扫应清理已结束目录", activeDir.exists())
        } finally {
            ActiveBatchShareRegistry.clearForTests()
        }
    }

    @Test
    fun legacy_gallery_atomic_write_tolerates_concurrent_mkdirs_race() {
        val realDir = tmp.newFolder("pics-race")
        val racingDir = object : File(realDir.absolutePath) {
            override fun exists(): Boolean = false
            override fun mkdirs(): Boolean = false
            override fun isDirectory(): Boolean = true
        }
        val (saved, existed) = writeLegacyGalleryFileAtomically(racingDir, "P-Pass-race12345678.jpg") {
            "RACE_BYTES".byteInputStream()
        }
        assertFalse(existed)
        assertEquals("RACE_BYTES", saved.readText())

        val failingDir = object : File(File(tmp.root, "not-a-dir").absolutePath) {
            override fun exists(): Boolean = false
            override fun mkdirs(): Boolean = false
            override fun isDirectory(): Boolean = false
        }
        var failed = false
        try {
            writeLegacyGalleryFileAtomically(failingDir, "P-Pass-fail12345678.jpg") {
                "BYTES".byteInputStream()
            }
        } catch (_: IllegalStateException) {
            failed = true
        }
        assertTrue("exists/mkdirs/isDirectory 均为 false 时仍必须抛错", failed)
    }

    @Test
    fun batch_save_releases_bucket4_protect_before_promotion_eviction_and_does_not_fallback_on_callback_error() = runBlocking {
        val cacheDir = tmp.newFolder("bucket4-promote-cache")
        val cache = ThreeBucketCache(
            cacheRoot = cacheDir,
            quota = ThreeBucketQuota(
                totalBytes = 100_000L,
                thumb256Bytes = 35_000L,
                preview1440Bytes = 25_000L,
                videoSegmentBytes = 20_000L,
                originalsBytes = 20_000L,
            ),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )

        // 1) 桶 4 已缓存原图且 findCachedVideo 加锁 protect：必须先 finally unprotect 再晋升删桶 4
        val hash1 = "c1".repeat(32)
        val payload1 = ByteArray(1024) { 7 }
        val key1 = "$hash1.jpg"
        cache.putBytes(CacheBucket.ORIGINALS, key1, payload1)
        val photo1 = asset(hash = hash1, isMine = false, mediaType = "image/jpeg", bytes = payload1.size.toLong())

        var protectedDuringSave = false
        var protectedDuringCallback = true
        val summary1 = executeBatchSave(
            assets = listOf(photo1),
            localNodeId = me,
            stagingDir = tmp.newFolder("staging-case1"),
            isAlreadySaved = { false },
            resolveLocalUri = { _, _ -> null },
            saveLocalUri = { _, _ -> error("unused") },
            findCachedVideo = { a ->
                val f = findCompleteOriginalInBucket(cache, a.hash, a.bytes)
                if (f != null && !a.mediaType.startsWith("video")) {
                    cache.protect(originalBucketPrefix(a.hash))
                }
                f
            },
            fetchToTemp = { _, _, _ -> error("桶 4 命中不得重新下载") },
            saveFile = { _, _ ->
                protectedDuringSave = cache.isProtected(key1)
                SaveResult(mockk(relaxed = true), alreadyExisted = false)
            },
            onSavedToGallery = { a, _ ->
                protectedDuringCallback = cache.isProtected(key1)
                cache.removeByPrefixIfUnprotected(CacheBucket.ORIGINALS, originalBucketPrefix(a.hash))
            },
            releaseCachedHandle = { a ->
                if (!a.mediaType.startsWith("video")) {
                    cache.unprotect(originalBucketPrefix(a.hash))
                }
            },
        )
        assertTrue("写入相册期间必须持有桶 4 保护锁", protectedDuringSave)
        assertFalse("执行晋升淘汰回调前必须已释放 protect 锁", protectedDuringCallback)
        assertEquals(BatchSaveSummary(saved = 1, alreadyExisted = 0, failed = 0), summary1)
        assertFalse("存回完成后保护锁必须已归零", cache.isProtected(key1))
        assertNull("晋升后桶 4 重复副本必须被立即删除", findCompleteOriginalInBucket(cache, hash1, payload1.size.toLong()))
        assertEquals(0L, cache.bucketUsageBytes(CacheBucket.ORIGINALS))

        // 2) saveFile 成功但 onSavedToGallery 抛异常：绝不得误回退重新下载重复保存，且保护锁必须释放
        val hash2 = "d2".repeat(32)
        val payload2 = ByteArray(512) { 9 }
        val key2 = "$hash2.jpg"
        cache.putBytes(CacheBucket.ORIGINALS, key2, payload2)
        val photo2 = asset(hash = hash2, isMine = false, mediaType = "image/jpeg", bytes = payload2.size.toLong())
        var saveFileCalls2 = 0
        var fetchCalls2 = 0
        val summary2 = executeBatchSave(
            assets = listOf(photo2),
            localNodeId = me,
            stagingDir = tmp.newFolder("staging-case2"),
            isAlreadySaved = { false },
            resolveLocalUri = { _, _ -> null },
            saveLocalUri = { _, _ -> error("unused") },
            findCachedVideo = { a ->
                findCompleteOriginalInBucket(cache, a.hash, a.bytes)?.also {
                    cache.protect(originalBucketPrefix(a.hash))
                }
            },
            fetchToTemp = { _, _, dest ->
                fetchCalls2++
                dest
            },
            saveFile = { _, _ ->
                saveFileCalls2++
                SaveResult(mockk(relaxed = true), alreadyExisted = false)
            },
            onSavedToGallery = { _, _ -> throw IllegalStateException("post-save hook boom") },
            releaseCachedHandle = { a -> cache.unprotect(originalBucketPrefix(a.hash)) },
        )
        assertEquals(BatchSaveSummary(saved = 1, alreadyExisted = 0, failed = 0), summary2)
        assertEquals(1, saveFileCalls2)
        assertEquals(0, fetchCalls2)
        assertFalse(cache.isProtected(key2))

        // 3) saveLocalUri 成功但 onSavedToGallery 抛异常：同样不得误回退重新下载保存
        val hash3 = "e3".repeat(32)
        val photo3 = asset(hash = hash3, isMine = false, mediaType = "image/jpeg", bytes = 256L)
        var saveLocalUriCalls3 = 0
        var fetchCalls3 = 0
        val summary3 = executeBatchSave(
            assets = listOf(photo3),
            localNodeId = me,
            stagingDir = tmp.newFolder("staging-case3"),
            isAlreadySaved = { false },
            resolveLocalUri = { _, _ -> "content://media/external/images/media/3333" },
            saveLocalUri = { _, _ ->
                saveLocalUriCalls3++
                SaveResult(mockk(relaxed = true), alreadyExisted = false)
            },
            findCachedVideo = { null },
            fetchToTemp = { _, _, dest ->
                fetchCalls3++
                dest
            },
            saveFile = { _, _ -> error("不应回退至 saveFile") },
            onSavedToGallery = { _, _ -> throw IllegalStateException("post-save hook boom") },
        )
        assertEquals(BatchSaveSummary(saved = 1, alreadyExisted = 0, failed = 0), summary3)
        assertEquals(1, saveLocalUriCalls3)
        assertEquals(0, fetchCalls3)
    }
}
