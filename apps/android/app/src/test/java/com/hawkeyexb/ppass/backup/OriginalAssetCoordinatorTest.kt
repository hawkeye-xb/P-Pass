package com.hawkeyexb.ppass.backup

import android.net.Uri
import com.hawkeyexb.ppass.cache.CACHE_LOW_SPACE_THRESHOLD_BYTES
import com.hawkeyexb.ppass.cache.CACHE_MIB
import com.hawkeyexb.ppass.cache.CacheBucket
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.ThreeBucketQuota
import com.hawkeyexb.ppass.cache.findCompleteOriginalInBucket
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.ui.OriginalFailureReason
import com.hawkeyexb.ppass.ui.ViewerDisplaySource
import com.hawkeyexb.ppass.ui.executeBatchPrepareShare
import com.hawkeyexb.ppass.ui.executeBatchSave
import io.mockk.every
import io.mockk.mockk
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(ExperimentalCoroutinesApi::class)
class OriginalAssetCoordinatorTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private fun jpegPayload(size: Int, seed: Int = 1): ByteArray {
        val out = ByteArray(size) { ((it + seed) % 251).toByte() }
        out[0] = 0xFF.toByte()
        out[1] = 0xD8.toByte()
        out[2] = 0xFF.toByte()
        return out
    }

    private fun fakeUri(str: String): Uri = mockk(relaxed = true) {
        every { this@mockk.toString() } returns str
    }

    private fun buildTestEnvironment(
        quota: ThreeBucketQuota = ThreeBucketQuota(
            totalBytes = 1_000_000L,
            thumb256Bytes = 350_000L,
            preview1440Bytes = 250_000L,
            videoSegmentBytes = 200_000L,
            originalsBytes = 200_000L,
        ),
        initialFreeBytes: Long = 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES,
        reclaimedAddsFreeSpace: Boolean = true,
    ): TestEnv {
        val filesDir = tmp.newFolder("files-${System.nanoTime()}")
        val cacheDir = tmp.newFolder("cache-${System.nanoTime()}")
        val shareDir = tmp.newFolder("share-${System.nanoTime()}")
        val savedStore = SavedToGalleryStore(filesDir)
        val validGalleryUris = HashSet<String>()
        val backedUpUris = HashMap<String, String>()
        val gallerySavedCopies = HashMap<String, ByteArray>()

        var simFree = initialFreeBytes
        lateinit var cache: ThreeBucketCache
        val trackingFree: () -> Long = {
            if (!reclaimedAddsFreeSpace) {
                simFree
            } else {
                simFree
            }
        }
        cache = ThreeBucketCache(
            cacheRoot = cacheDir,
            quota = quota,
            freeSpaceBytes = trackingFree,
            log = {},
        )

        val localOriginals = LocalFirstOriginals(
            reader = object : OriginalReader<String> {
                override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): String? = null
                override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean = false
                override suspend fun playableUri(uri: String, sourceVersion: String): String? = uri
            },
            loadIndex = { LocalSourceIndex.EMPTY },
        )
        val localLibrary = DefaultLocalLibraryPort(
            savedStore = savedStore,
            localOriginals = localOriginals,
            verifySavedUri = { uri, _, _ -> uri in validGalleryUris },
            findSavedByDisplayName = { null },
            copyUriToFile = { uri, dest ->
                val bytes = gallerySavedCopies[uri] ?: return@DefaultLocalLibraryPort false
                dest.writeBytes(bytes)
                true
            },
            openInputStreamFn = { null },
            openFileDescriptorFn = { null },
        )
        return TestEnv(
            filesDir = filesDir,
            cacheDir = cacheDir,
            shareDir = shareDir,
            savedStore = savedStore,
            validGalleryUris = validGalleryUris,
            backedUpUris = backedUpUris,
            gallerySavedCopies = gallerySavedCopies,
            cache = cache,
            localLibrary = localLibrary,
            setSimFree = { simFree = it },
            getSimFree = { simFree },
        )
    }

    private class TestEnv(
        val filesDir: File,
        val cacheDir: File,
        val shareDir: File,
        val savedStore: SavedToGalleryStore,
        val validGalleryUris: MutableSet<String>,
        val backedUpUris: MutableMap<String, String>,
        val gallerySavedCopies: MutableMap<String, ByteArray>,
        val cache: ThreeBucketCache,
        val localLibrary: DefaultLocalLibraryPort,
        val setSimFree: (Long) -> Unit,
        val getSimFree: () -> Long,
    ) {
        var online = true
        val downloadCalls = AtomicInteger(0)
        val galleryWrites = AtomicInteger(0)
    }

    @Test
    fun inv3_singleFlightDeduplicatesConcurrentViewSaveShareAndRefCountsCancellation() = runTest {
        val env = buildTestEnvironment()
        val payload = jpegPayload(2048, seed = 7)
        val hash = blake3Hex(payload)
        val asset = AssetMeta(hash = hash, mediaType = "photo", bytes = payload.size.toLong())

        val downloadGate = CompletableDeferred<Unit>()
        val downloadStarted = CompletableDeferred<Unit>()

        val coordinator = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = env.online
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    env.downloadCalls.incrementAndGet()
                    dest.writeBytes(payload.copyOf(512))
                    downloadStarted.complete(Unit)
                    downloadGate.await()
                    dest.writeBytes(payload)
                    onProgress(payload.size.toLong(), declaredBytes)
                    return payload.size.toLong()
                }
            },
            saveFileToGallery = { file, a ->
                env.galleryWrites.incrementAndGet()
                val uriStr = "content://media/external/images/media/${a.hash.take(6)}"
                env.validGalleryUris.add(uriStr)
                env.gallerySavedCopies[uriStr] = file.readBytes()
                SaveResult(fakeUri(uriStr), alreadyExisted = false)
            },
            saveUriToGallery = { uri, _ -> SaveResult(fakeUri(uri), alreadyExisted = true) },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
            verifySavedReadable = { _, uri, _ -> uri in env.validGalleryUris },
        )

        // 1) 并发触发 View + Save + Share，底层远端下载恒为 1
        val viewJob = async { coordinator.ensureOriginalForView(asset) }
        downloadStarted.await()
        val saveJob = async { coordinator.saveOriginalToGallery(asset) }
        val shareJob = async { coordinator.prepareSingleShare(asset) }
        runCurrent()
        assertEquals("并发查看/保存/分享必须合并为 1 条远端下载", 1, env.downloadCalls.get())

        // 关闭查看器取消 VIEW 订阅：因为挂有 SAVE 订阅，下载不能中断且必须写完相册并晋升清桶！
        viewJob.cancel()
        runCurrent()
        downloadGate.complete(Unit)
        val saveRes = saveJob.await()
        val shareRes = shareJob.await()
        assertTrue(saveRes is SaveOriginalResult.Saved)
        assertTrue(shareRes is SingleShareResult.DirectUri || shareRes is SingleShareResult.TempFile)
        assertEquals(1, env.downloadCalls.get())
        assertEquals(1, env.galleryWrites.get())
        assertTrue("存回后 SavedToGalleryStore 必须立即有记录", env.savedStore.get(hash) != null)
        assertNull(
            "晋升即清桶：引用归零后桶 4 重复副本必须已清理",
            findCompleteOriginalInBucket(env.cache, hash, asset.bytes),
        )

        // 2) 仅查看订阅（无保存订阅）取消：必须立即中止下载并销毁 .inflight-*.part
        val payload2 = jpegPayload(1024, seed = 9)
        val hash2 = blake3Hex(payload2)
        val asset2 = AssetMeta(hash = hash2, mediaType = "photo", bytes = payload2.size.toLong())
        val gate2 = CompletableDeferred<Unit>()
        val started2 = CompletableDeferred<Unit>()
        var cancelled2 = false
        val coord2 = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    dest.writeBytes(ByteArray(128))
                    started2.complete(Unit)
                    try {
                        gate2.await()
                    } catch (e: CancellationException) {
                        cancelled2 = true
                        throw e
                    }
                    return declaredBytes
                }
            },
            saveFileToGallery = { _, _ -> error("unused") },
            saveUriToGallery = { _, _ -> error("unused") },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
        )
        val soloView = async { coord2.ensureOriginalForView(asset2) }
        started2.await()
        soloView.cancel()
        runCurrent()
        assertTrue("纯查看订阅归零必须取消底层下载流", cancelled2)
        assertEquals(
            "取消后桶 4 不得遗留 .inflight-*.part",
            emptyList<String>(),
            env.cache.bucketDir(CacheBucket.ORIGINALS).list().orEmpty().toList(),
        )
    }

    @Test
    fun inv3_sizeGuardAndBlake3DoubleCheckRejectOverrunTruncatedAndCorruptedStreams() = runTest {
        val env = buildTestEnvironment()
        val payload = jpegPayload(1024, seed = 11)
        val validHash = blake3Hex(payload)

        // 1) 超字节 SizeGuard 熔断
        val overrunAsset = AssetMeta(hash = validHash, mediaType = "photo", bytes = 512L)
        val coordOverrun = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    dest.writeBytes(ByteArray(600))
                    onProgress(600L, declaredBytes)
                    return 600L
                }
            },
            saveFileToGallery = { _, _ -> error("unused") },
            saveUriToGallery = { _, _ -> error("unused") },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
        )
        val overrunRes = coordOverrun.ensureOriginalForView(overrunAsset)
        assertTrue(overrunRes is OriginalAcquireResult.Failed)
        assertEquals(
            emptyList<String>(),
            env.cache.bucketDir(CacheBucket.ORIGINALS).list().orEmpty().toList(),
        )

        // 2) 长度一致但 BLAKE3 不符必须拒绝入桶
        val badHash = "ff".repeat(32)
        val corruptAsset = AssetMeta(hash = badHash, mediaType = "photo", bytes = payload.size.toLong())
        val coordCorrupt = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    dest.writeBytes(payload)
                    onProgress(payload.size.toLong(), declaredBytes)
                    return payload.size.toLong()
                }
            },
            saveFileToGallery = { _, _ -> error("unused") },
            saveUriToGallery = { _, _ -> error("unused") },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
        )
        val corruptRes = coordCorrupt.ensureOriginalForView(corruptAsset)
        assertTrue(corruptRes is OriginalAcquireResult.Failed)
        assertEquals(
            "BLAKE3 不符绝不能留在桶 4",
            emptyList<String>(),
            env.cache.bucketDir(CacheBucket.ORIGINALS).list().orEmpty().toList(),
        )
    }

    @Test
    fun inv4_and_inv5_promoteEvictWithLeaseOfflineAndNotFoundKeepPreviewsIntact() = runTest {
        val env = buildTestEnvironment()
        val payload = jpegPayload(1500, seed = 19)
        val hash = blake3Hex(payload)
        val asset = AssetMeta(hash = hash, mediaType = "photo", bytes = payload.size.toLong(), srcDevice = "family-phone")

        // 预写入桶 1 / 桶 2 预览底图
        env.cache.putBytes(CacheBucket.THUMB_256, "${hash}_256.jpg", ByteArray(64) { 1 })
        env.cache.putBytes(CacheBucket.PREVIEW_1440, "${hash}_1440.jpg", ByteArray(128) { 2 })

        // 1) 离线且本地无缓存时秒报 COMPUTER_OFFLINE，0 远端请求
        env.online = false
        val coord = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = env.online
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    env.downloadCalls.incrementAndGet()
                    if (hash == "missing".padEnd(64, '0')) {
                        throw IllegalStateException("asset.blob_ticket $hash rejected: not_found")
                    }
                    dest.writeBytes(payload)
                    onProgress(payload.size.toLong(), declaredBytes)
                    return payload.size.toLong()
                }
            },
            saveFileToGallery = { file, a ->
                env.galleryWrites.incrementAndGet()
                val uriStr = "content://media/external/images/media/${a.hash.take(6)}"
                env.validGalleryUris.add(uriStr)
                env.gallerySavedCopies[uriStr] = file.readBytes()
                SaveResult(fakeUri(uriStr), alreadyExisted = false)
            },
            saveUriToGallery = { uri, _ -> SaveResult(fakeUri(uri), alreadyExisted = true) },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
            verifySavedReadable = { _, uri, _ -> uri in env.validGalleryUris },
        )
        assertEquals(
            OriginalAcquireResult.Failed(OriginalFailureReason.COMPUTER_OFFLINE),
            coord.ensureOriginalForView(asset),
        )
        assertEquals(0, env.downloadCalls.get())

        // 2) 在线但桌面返回 Reason::NotFound -> 报 UNAVAILABLE，严禁删桶 1/桶 2 底图
        env.online = true
        val missingHash = "missing".padEnd(64, '0')
        env.cache.putBytes(CacheBucket.THUMB_256, "${missingHash}_256.jpg", ByteArray(32) { 3 })
        env.cache.putBytes(CacheBucket.PREVIEW_1440, "${missingHash}_1440.jpg", ByteArray(64) { 4 })
        val notFoundRes = coord.ensureOriginalForView(AssetMeta(hash = missingHash, mediaType = "photo", bytes = 500L))
        assertEquals(OriginalAcquireResult.Failed(OriginalFailureReason.UNAVAILABLE), notFoundRes)
        assertEquals(1, env.downloadCalls.get())
        assertNotNull("NotFound 严禁清桶 1 缩略图", env.cache.getBytes(CacheBucket.THUMB_256, "${missingHash}_256.jpg"))
        assertNotNull("NotFound 严禁清桶 2 预览图", env.cache.getBytes(CacheBucket.PREVIEW_1440, "${missingHash}_1440.jpg"))

        // 3) 点「查看原图」拉入桶 4（<hash>.jpg），活跃引用锁保护；随后点「保存」触发晋升即清桶
        val viewRes = coord.ensureOriginalForView(asset)
        assertTrue(viewRes is OriginalAcquireResult.Ready)
        val ready = viewRes as OriginalAcquireResult.Ready
        assertTrue(ready.filePath.endsWith("$hash.jpg"))
        assertEquals(2, env.downloadCalls.get())
        coord.acquireLease(hash)

        val saveRes = coord.saveOriginalToGallery(asset)
        assertTrue(saveRes is SaveOriginalResult.Saved)
        assertEquals(2, env.downloadCalls.get()) // 零网络复用桶 4
        assertTrue("查看器活跃期间桶 4 暂时保留", findCompleteOriginalInBucket(env.cache, hash, asset.bytes) != null)
        assertTrue("L1 立即进入已存相册态", coord.probeAsset(asset).inSystemGallery)

        // 引用归零后立即腾退桶 4 重复副本
        coord.releaseLease(hash)
        assertNull("引用释放后桶 4 副本必须被立即清理", findCompleteOriginalInBucket(env.cache, hash, asset.bytes))

        // 4) 断网重进与单张分享：走 L1 直出，0 远端请求
        env.online = false
        val offlineProbe = coord.probeAsset(asset)
        assertTrue(offlineProbe.inSystemGallery)
        assertEquals(ViewerDisplaySource.LOCAL_ORIGINAL, offlineProbe.displaySource)
        assertTrue(coord.prepareSingleShare(asset) is SingleShareResult.DirectUri)
        assertEquals(2, env.downloadCalls.get())

        // 5) 幂等保存不再重写相册
        val repeatSave = coord.saveOriginalToGallery(asset)
        assertEquals(SaveOriginalResult.Saved(env.savedStore.get(hash)!!.uri, alreadyExisted = true), repeatSave)
        assertEquals(1, env.galleryWrites.get())

        // 6) INV-5 误删/回收站自愈：相册失效后自动刷新回仅电脑态、1440 底图、并允许重新保存
        env.validGalleryUris.clear()
        val healedProbe = coord.probeAsset(asset)
        assertFalse(healedProbe.inSystemGallery)
        assertEquals(ViewerDisplaySource.PREVIEW_1440, healedProbe.displaySource)
        assertNull(env.savedStore.get(hash))

        env.online = true
        val reSave = coord.saveOriginalToGallery(asset)
        assertTrue(reSave is SaveOriginalResult.Saved && !reSave.alreadyExisted)
        assertEquals(2, env.galleryWrites.get())
        assertEquals(3, env.downloadCalls.get())
    }

    @Test
    fun inv2_batchSave35BatchShare35AndOversizedSingleItemZeroFlushBuckets() = runTest {
        // 模拟低配机（桶 4 配额仅 2,000 B，远小于 35 张图总量和 5,000 B 巨图）
        val env = buildTestEnvironment(
            quota = ThreeBucketQuota(
                totalBytes = 10_000L,
                thumb256Bytes = 3_500L,
                preview1440Bytes = 2_500L,
                videoSegmentBytes = 2_000L,
                originalsBytes = 2_000L,
            ),
        )
        // 预先填充桶 1 与桶 2（256 / 1440 缓存）
        val thumbKeys = (1..10).map { "t$it.jpg" }
        val previewKeys = (1..10).map { "p$it.jpg" }
        thumbKeys.forEach { env.cache.putBytes(CacheBucket.THUMB_256, it, ByteArray(100) { 1 }) }
        previewKeys.forEach { env.cache.putBytes(CacheBucket.PREVIEW_1440, it, ByteArray(100) { 2 }) }

        val batchItems = (1..35).map { idx ->
            val bytes = jpegPayload(400, seed = idx)
            val h = blake3Hex(bytes)
            AssetMeta(hash = h, mediaType = "photo", bytes = bytes.size.toLong()) to bytes
        }
        val payloadMap = batchItems.associate { it.first.hash to it.second }

        val coord = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    val data = payloadMap[hash] ?: error("missing payload $hash")
                    dest.writeBytes(data)
                    onProgress(data.size.toLong(), declaredBytes)
                    return data.size.toLong()
                }
            },
            saveFileToGallery = { file, a ->
                val uriStr = "content://media/${a.hash}"
                env.validGalleryUris.add(uriStr)
                env.gallerySavedCopies[uriStr] = file.readBytes()
                SaveResult(fakeUri(uriStr), alreadyExisted = false)
            },
            saveUriToGallery = { uri, _ -> SaveResult(fakeUri(uri), alreadyExisted = true) },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
        )

        // 1) 35 张批量分享：走独立 batch-share-* 会话目录，低配机桶 4 仅 2KB 也 0 ENOENT
        val batchShareDir = File(env.shareDir, "batch-share-35")
        val prepared = executeBatchPrepareShare(
            assets = batchItems.map { it.first },
            localNodeId = "local",
            shareDirectory = batchShareDir,
            findCachedVideo = { null },
            fetchToTemp = { asset, _, dest ->
                coord.downloadToIsolatedStaging(asset, dest, requiredFreeBytesForViewOrShare(asset.bytes))
            },
        )
        assertEquals(35, prepared.items.size)
        assertTrue("35 张批量分享全数存在 0 ENOENT", prepared.items.all { it.first.isFile })
        assertEquals(0L, env.cache.bucketUsageBytes(CacheBucket.ORIGINALS))

        // 2) 35 张批量保存：走单张 staging 且绝不回灌桶 4
        val batchSaveDir = File(env.shareDir, "batch-save-35")
        val summary = executeBatchSave(
            assets = batchItems.map { it.first },
            localNodeId = "local",
            stagingDir = batchSaveDir,
            isAlreadySaved = { false },
            resolveLocalUri = { _, _ -> null },
            saveLocalUri = { _, _ -> error("unused") },
            findCachedVideo = { null },
            fetchToTemp = { asset, _, dest ->
                coord.downloadToIsolatedStaging(asset, dest, requiredFreeBytesForSave(asset.bytes))
            },
            saveFile = { file, a -> SaveResult(fakeUri("content://${a.hash}"), alreadyExisted = false) },
        )
        assertEquals(35, summary.saved)
        assertEquals(0, summary.failed)
        assertFalse(batchSaveDir.exists())
        assertEquals(0L, env.cache.bucketUsageBytes(CacheBucket.ORIGINALS))

        // 3) 超大单图（5,000 B > 桶 4 2,000 B 配额）走会话槽旁路，不冲刷桶 4，退出即清
        val giantBytes = jpegPayload(5_000, seed = 99)
        val giantHash = blake3Hex(giantBytes)
        val giantAsset = AssetMeta(hash = giantHash, mediaType = "photo", bytes = giantBytes.size.toLong())
        val giantDownloads = AtomicInteger(0)
        val giantCoord = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    giantDownloads.incrementAndGet()
                    dest.writeBytes(giantBytes)
                    onProgress(giantBytes.size.toLong(), declaredBytes)
                    return giantBytes.size.toLong()
                }
            },
            saveFileToGallery = { _, a -> SaveResult(fakeUri("content://giant/${a.hash}"), false) },
            saveUriToGallery = { u, _ -> SaveResult(fakeUri(u), true) },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
        )
        val giantView = giantCoord.ensureOriginalForView(giantAsset)
        assertTrue(giantView is OriginalAcquireResult.Ready && giantView.isOversizedSlot)
        giantCoord.acquireLease(giantHash)
        // 停留详情页期间分享 0 网络复用会话槽
        assertTrue(giantCoord.prepareSingleShare(giantAsset) is SingleShareResult.TempFile)
        assertEquals(1, giantDownloads.get())
        assertEquals(0L, env.cache.bucketUsageBytes(CacheBucket.ORIGINALS))
        giantCoord.releaseLease(giantHash)
        assertFalse(File((giantView as OriginalAcquireResult.Ready).filePath).exists())

        // 验证桶 1 与桶 2 既有缓存存活率 100%
        assertTrue(thumbKeys.all { env.cache.getFileIfPresent(CacheBucket.THUMB_256, it) != null })
        assertTrue(previewKeys.all { env.cache.getFileIfPresent(CacheBucket.PREVIEW_1440, it) != null })
    }

    @Test
    fun storageHeadroomPrecheckReclaims4321FirstAndRejectsWhenStillInsufficient() = runTest {
        val env = buildTestEnvironment()
        val payload = jpegPayload(1024, seed = 23)
        val hash = blake3Hex(payload)
        val asset = AssetMeta(hash = hash, mediaType = "photo", bytes = payload.size.toLong())

        env.cache.putBytes(CacheBucket.THUMB_256, "t.jpg", ByteArray(500) { 1 })
        env.cache.putBytes(CacheBucket.ORIGINALS, "${"11".repeat(32)}.jpg", ByteArray(500) { 2 })

        // 模拟极低空间：即使用尽四桶回收也无法满足 bytes + 32 MiB
        env.setSimFree(1L * CACHE_MIB)
        val coord = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    env.downloadCalls.incrementAndGet()
                    dest.writeBytes(payload)
                    return payload.size.toLong()
                }
            },
            saveFileToGallery = { _, _ -> error("should not save on low storage") },
            saveUriToGallery = { _, _ -> error("unused") },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
        )

        val viewRes = coord.ensureOriginalForView(asset)
        assertEquals(OriginalAcquireResult.Failed(OriginalFailureReason.STORAGE_LOW_FOR_VIEW), viewRes)
        assertEquals(0, env.downloadCalls.get())
        assertEquals(0L, env.cache.totalUsageBytes()) // 已先尝试跨桶回收

        val saveRes = coord.saveOriginalToGallery(asset)
        assertEquals(SaveOriginalResult.Failed(OriginalFailureReason.STORAGE_LOW_FOR_SAVE), saveRes)
        assertEquals(0, env.downloadCalls.get())
    }

    @Test
    fun storageHeadroomReclaimFreesBuckets4321AndSucceedsWhenEnoughSpaceIsRecovered() = runTest {
        val env = buildTestEnvironment()
        val payload = jpegPayload(1024, seed = 31)
        val hash = blake3Hex(payload)
        val asset = AssetMeta(hash = hash, mediaType = "photo", bytes = payload.size.toLong())

        env.cache.putBytes(CacheBucket.THUMB_256, "keep-thumb.jpg", ByteArray(400) { 1 })
        env.cache.putBytes(CacheBucket.PREVIEW_1440, "keep-preview.jpg", ByteArray(400) { 2 })
        env.cache.putBytes(CacheBucket.VIDEO_SEGMENT, "evict-video.mp4", ByteArray(400) { 3 })
        env.cache.putBytes(CacheBucket.ORIGINALS, "${"22".repeat(32)}.jpg", ByteArray(400) { 4 })

        val baselineCacheBytes = env.cache.totalUsageBytes()
        val required = requiredFreeBytesForViewOrShare(asset.bytes)
        val baseFree = required - 600L // 仅差 600B：淘汰桶 4 (400B) + 桶 3 (400B) = 800B 即可满足

        val dynamicFree: () -> Long = {
            baseFree + (baselineCacheBytes - env.cache.totalUsageBytes()).coerceAtLeast(0L)
        }
        val coord = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    env.downloadCalls.incrementAndGet()
                    dest.writeBytes(payload)
                    onProgress(payload.size.toLong(), declaredBytes)
                    return payload.size.toLong()
                }
            },
            saveFileToGallery = { _, _ -> error("unused") },
            saveUriToGallery = { _, _ -> error("unused") },
            freeSpaceBytes = dynamicFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
            log = {},
        )

        val res = coord.ensureOriginalForView(asset)
        assertTrue("回收 4→3 后满足 32 MiB 余量应继续下载成功: $res", res is OriginalAcquireResult.Ready)
        assertEquals(1, env.downloadCalls.get())
        assertNull("桶 4 旧项应最先被回收", env.cache.getFileIfPresent(CacheBucket.ORIGINALS, "${"22".repeat(32)}.jpg"))
        assertNull("桶 3 应次之被回收", env.cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "evict-video.mp4"))
        assertNotNull("空间够用后不得继续误伤桶 2 预览", env.cache.getFileIfPresent(CacheBucket.PREVIEW_1440, "keep-preview.jpg"))
        assertNotNull("空间够用后不得继续误伤桶 1 缩略图", env.cache.getFileIfPresent(CacheBucket.THUMB_256, "keep-thumb.jpg"))
    }

    @Test
    fun oversizedSlotCleanedUpAfterBackgroundSaveFinishesWhenViewerAlreadyReleasedLease() = runTest {
        val env = buildTestEnvironment(
            quota = ThreeBucketQuota(
                totalBytes = 10_000L,
                thumb256Bytes = 3_500L,
                preview1440Bytes = 2_500L,
                videoSegmentBytes = 2_000L,
                originalsBytes = 2_000L,
            ),
        )
        val payload = jpegPayload(4_000, seed = 41) // > 2000B 桶 4 上限 -> 走巨图槽
        val hash = blake3Hex(payload)
        val asset = AssetMeta(hash = hash, mediaType = "photo", bytes = payload.size.toLong())

        val saveStarted = CompletableDeferred<Unit>()
        val saveGate = CompletableDeferred<Unit>()
        val coord = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    dest.writeBytes(payload)
                    onProgress(payload.size.toLong(), declaredBytes)
                    return payload.size.toLong()
                }
            },
            saveFileToGallery = { _, a ->
                saveStarted.complete(Unit)
                saveGate.await()
                val uriStr = "content://media/external/images/media/${a.hash.take(6)}"
                env.validGalleryUris.add(uriStr)
                SaveResult(fakeUri(uriStr), alreadyExisted = false)
            },
            saveUriToGallery = { u, _ -> SaveResult(fakeUri(u), alreadyExisted = true) },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
            verifySavedReadable = { _, uri, _ -> uri in env.validGalleryUris },
            ioDispatcher = Dispatchers.Unconfined,
        )

        val viewRes = coord.ensureOriginalForView(asset) as OriginalAcquireResult.Ready
        assertTrue(viewRes.isOversizedSlot)
        val slotFile = File(viewRes.filePath)
        assertTrue(slotFile.isFile)
        coord.acquireLease(hash)

        val saveJob = async { coord.saveOriginalToGallery(asset) }
        saveStarted.await()
        // 用户在保存完成前退出查看器释放看图器租约：此时 save 仍持有 lease，之后 save 在 finalize 中从 activeSaveJobs 退出
        coord.releaseLease(hash)
        runCurrent()
        assertTrue("保存期间巨图槽文件仍在保护", slotFile.isFile)

        saveGate.complete(Unit)
        assertTrue(saveJob.await() is SaveOriginalResult.Saved)
        assertFalse("保存退出 activeSaveJobs 后无人引用的巨图槽必须立即被清理", slotFile.exists())
        assertEquals(
            "session-oversized-* 目录必须清零不留占盘",
            emptyList<String>(),
            env.shareDir.listFiles()?.filter { it.name.startsWith("session-oversized-") }.orEmpty().map { it.name },
        )
    }

    @Test
    fun mirroredAlbumZeroBytesEntriesSaveAndShareWithDeclaredResolutionAndFallback() = runTest {
        val env = buildTestEnvironment()
        val payloadA = jpegPayload(1200, seed = 51)
        val hashA = blake3Hex(payloadA)
        val payloadB = jpegPayload(900, seed = 52)
        val hashB = blake3Hex(payloadB)

        val coord = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(
                    hash: String,
                    dest: File,
                    declaredBytes: Long,
                    onProgress: (Long, Long) -> Unit,
                ): Long {
                    val data = if (hash == hashA) payloadA else payloadB
                    dest.writeBytes(data)
                    onProgress(data.size.toLong(), declaredBytes)
                    return data.size.toLong()
                }
            },
            saveFileToGallery = { _, a -> SaveResult(fakeUri("content://gallery/${a.hash.take(6)}"), false) },
            saveUriToGallery = { u, _ -> SaveResult(fakeUri(u), true) },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
            resolveDeclaredBytes = { a -> if (a.hash == hashA) payloadA.size.toLong() else null },
        )

        // 1) hashA 补齐权威字节数；hashB 补齐失败仍允许未知长度安全下载并走 BLAKE3 校验
        val staging = File(env.shareDir, "mirror-batch").apply { mkdirs() }
        val fileA = coord.downloadToIsolatedStaging(
            asset = AssetMeta(hash = hashA, mediaType = "image/jpeg", bytes = 0L),
            dest = File(staging, "a.jpg"),
            isForSave = true,
        )
        assertEquals(payloadA.size.toLong(), fileA.length())

        val fileB = coord.downloadToIsolatedStaging(
            asset = AssetMeta(hash = hashB, mediaType = "image/jpeg", bytes = 0L),
            dest = File(staging, "b.jpg"),
            isForSave = true,
        )
        assertEquals(payloadB.size.toLong(), fileB.length())

        // 2) 单张查看/分享未知长度条目也可成功（进 session-oversized 槽且过 BLAKE3）
        val viewB = coord.ensureOriginalForView(AssetMeta(hash = hashB, mediaType = "image/jpeg", bytes = 0L))
        assertTrue(viewB is OriginalAcquireResult.Ready && viewB.isOversizedSlot)
        val shareB = coord.prepareSingleShare(AssetMeta(hash = hashB, mediaType = "image/jpeg", bytes = 0L))
        assertTrue(shareB is SingleShareResult.TempFile)

        // 3) 若内容 BLAKE3 与 hash 不符，即使 bytes==0L 也必须严格拦截
        var badFailed = false
        try {
            coord.downloadToIsolatedStaging(
                asset = AssetMeta(hash = "cc".repeat(32), mediaType = "image/jpeg", bytes = 0L),
                dest = File(staging, "bad.jpg"),
            )
        } catch (_: OriginalFetchFailureException) {
            badFailed = true
        }
        assertTrue(badFailed)
    }

    @Test
    fun isolatedStagingAndOversizedReclaimNeverEvictsThumb256OrPreview1440() = runTest {
        val env = buildTestEnvironment(
            quota = ThreeBucketQuota(
                totalBytes = 10_000L,
                thumb256Bytes = 3_500L,
                preview1440Bytes = 2_500L,
                videoSegmentBytes = 2_000L,
                originalsBytes = 2_000L,
            ),
        )
        env.cache.putBytes(CacheBucket.THUMB_256, "keep-thumb.jpg", ByteArray(400) { 1 })
        env.cache.putBytes(CacheBucket.PREVIEW_1440, "keep-preview.jpg", ByteArray(400) { 2 })
        env.cache.putBytes(CacheBucket.VIDEO_SEGMENT, "evict-vid.mp4", ByteArray(400) { 3 })
        env.cache.putBytes(CacheBucket.ORIGINALS, "${"33".repeat(32)}.jpg", ByteArray(400) { 4 })
        // 写入基线缓存后再进入极低可用空间，即便清空全部四桶仍不足 32 MiB 余量
        env.setSimFree(1L * CACHE_MIB)

        val coord = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(hash: String, dest: File, declaredBytes: Long, onProgress: (Long, Long) -> Unit): Long =
                    error("should fail headroom")
            },
            saveFileToGallery = { _, _ -> error("unused") },
            saveUriToGallery = { _, _ -> error("unused") },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = { env.shareDir },
            coordinatorScope = backgroundScope,
        )

        // 批量暂存拒绝时只能回收桶 4/3，绝不可触碰桶 1/2
        var stagingThrew = false
        try {
            coord.downloadToIsolatedStaging(
                asset = AssetMeta(hash = "44".repeat(32), mediaType = "photo", bytes = 1000L),
                dest = File(env.shareDir, "low-space.jpg"),
            )
        } catch (e: OriginalFetchFailureException) {
            stagingThrew = e.reason == OriginalFailureReason.STORAGE_LOW_FOR_VIEW
        }
        assertTrue(stagingThrew)
        assertNull(env.cache.getFileIfPresent(CacheBucket.ORIGINALS, "${"33".repeat(32)}.jpg"))
        assertNull(env.cache.getFileIfPresent(CacheBucket.VIDEO_SEGMENT, "evict-vid.mp4"))
        assertNotNull(env.cache.getFileIfPresent(CacheBucket.PREVIEW_1440, "keep-preview.jpg"))
        assertNotNull(env.cache.getFileIfPresent(CacheBucket.THUMB_256, "keep-thumb.jpg"))

        // 巨图单张拉取空间不足同样不得碰桶 1/2
        val oversizedRes = coord.ensureOriginalForView(AssetMeta(hash = "55".repeat(32), mediaType = "photo", bytes = 5000L))
        assertEquals(OriginalAcquireResult.Failed(OriginalFailureReason.STORAGE_LOW_FOR_VIEW), oversizedRes)
        assertNotNull(env.cache.getFileIfPresent(CacheBucket.PREVIEW_1440, "keep-preview.jpg"))
        assertNotNull(env.cache.getFileIfPresent(CacheBucket.THUMB_256, "keep-thumb.jpg"))
    }

    @Test
    fun prepareSingleShareRunsOnIoDispatcherUnderLeaseAndCancelAllDrainsInFlightWriter() = runBlocking {
        val env = buildTestEnvironment()
        val payload = jpegPayload(1024, seed = 61)
        val hash = blake3Hex(payload)
        val asset = AssetMeta(hash = hash, mediaType = "photo", bytes = payload.size.toLong())
        env.cache.putBytes(CacheBucket.ORIGINALS, "$hash.jpg", payload)

        // 1) prepareSingleShare 切换到 ioDispatcher 执行准备、复制期间严格持有 lease、完成后释放 lease
        val ioDispatches = AtomicInteger(0)
        val trackingIoDispatcher = object : CoroutineDispatcher() {
            override fun dispatch(context: kotlin.coroutines.CoroutineContext, block: Runnable) {
                ioDispatches.incrementAndGet()
                Dispatchers.IO.dispatch(context, block)
            }
        }
        val ioEntered = CompletableDeferred<Unit>()
        val ioProceed = CountDownLatch(1)
        val gateFirstShareRoot = AtomicBoolean(true)
        val coord = OriginalAssetCoordinator(
            localLibrary = env.localLibrary,
            cache = env.cache,
            remotePort = object : RemoteBlobPort {
                override fun isComputerOnline(): Boolean = true
                override suspend fun downloadOriginal(hash: String, dest: File, declaredBytes: Long, onProgress: (Long, Long) -> Unit): Long =
                    error("should hit bucket 4")
            },
            saveFileToGallery = { _, _ -> error("unused") },
            saveUriToGallery = { _, _ -> error("unused") },
            freeSpaceBytes = env.getSimFree,
            shareRootDir = {
                if (gateFirstShareRoot.compareAndSet(true, false)) {
                    ioEntered.complete(Unit)
                    ioProceed.await(5, TimeUnit.SECONDS)
                }
                env.shareDir
            },
            ioDispatcher = trackingIoDispatcher,
            log = {},
        )
        val shareDeferred = async(Dispatchers.Default) {
            coord.prepareSingleShare(asset)
        }
        ioEntered.await()
        assertEquals("ioDispatcher 复制期间必须持续持有桶 4 lease", 1, coord.activeLeaseCount(hash))
        ioProceed.countDown()
        val res = shareDeferred.await()
        assertTrue(res is SingleShareResult.TempFile)
        assertTrue("单张分享文件准备必须切到 ioDispatcher", ioDispatches.get() >= 1)
        assertEquals(0, coord.activeLeaseCount(hash))
        assertEquals(payload.size.toLong(), File((res as SingleShareResult.TempFile).filePath).length())

        // 2) content:// L1 图库 URI 直接返回 DirectUri，不走 ioDispatcher 复制
        val contentHash = "77".repeat(32)
        env.validGalleryUris.add("content://media/external/images/media/777")
        env.localLibrary.recordSavedToGallery(contentHash, "content://media/external/images/media/777", 1024L)
        val beforeContentDispatches = ioDispatches.get()
        val contentRes = coord.prepareSingleShare(AssetMeta(hash = contentHash, mediaType = "photo", bytes = 1024L))
        assertEquals(SingleShareResult.DirectUri("content://media/external/images/media/777"), contentRes)
        assertEquals(beforeContentDispatches, ioDispatches.get())

        // 3) cancelAll 先关闭新入口并等待在途写入退出后再返回（连续 20 轮零竞态压测）
        val hash2 = "66".repeat(32)
        val asset2 = AssetMeta(hash = hash2, mediaType = "photo", bytes = 2048L)
        repeat(20) { round ->
            val writerEntered = CompletableDeferred<Unit>()
            val writerExited = AtomicInteger(0)
            val coordScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val coord2 = OriginalAssetCoordinator(
                localLibrary = env.localLibrary,
                cache = env.cache,
                remotePort = object : RemoteBlobPort {
                    override fun isComputerOnline(): Boolean = true
                    override suspend fun downloadOriginal(hash: String, dest: File, declaredBytes: Long, onProgress: (Long, Long) -> Unit): Long {
                        writerEntered.complete(Unit)
                        try {
                            awaitCancellation()
                        } finally {
                            withContext(NonCancellable) {
                                // 模拟磁盘流关闭收尾延迟，cancelAll 必须等此 finally 跑完后才返回
                                yield()
                                delay(15L)
                                writerExited.incrementAndGet()
                            }
                        }
                    }
                },
                saveFileToGallery = { _, _ -> error("unused") },
                saveUriToGallery = { _, _ -> error("unused") },
                freeSpaceBytes = env.getSimFree,
                shareRootDir = { env.shareDir },
                coordinatorScope = coordScope,
                ioDispatcher = trackingIoDispatcher,
                log = {},
            )
            val dlJob = launch(Dispatchers.Default) {
                coord2.ensureOriginalForView(asset2)
            }
            writerEntered.await()
            coord2.cancelAll()
            assertEquals("第 $round 轮 cancelAll 返回时在途写入协程必须已完全退出", 1, writerExited.get())
            assertEquals(
                "第 $round 轮关闭后发起新任务必须直接拒绝",
                OriginalAcquireResult.Failed(OriginalFailureReason.FAILED),
                coord2.ensureOriginalForView(asset2),
            )
            dlJob.cancelAndJoin()
            coordScope.cancel()
        }
    }

    @Test
    fun cancelAllConcurrentlyWithLaunchNeverMissesUnpublishedInFlightJob() = runBlocking {
        val env = buildTestEnvironment()
        val asset = AssetMeta(hash = "68".repeat(32), mediaType = "photo", bytes = 2048L)
        repeat(30) { round ->
            val writerEntered = AtomicInteger(0)
            val writerExited = AtomicInteger(0)
            val coordScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val coord = OriginalAssetCoordinator(
                localLibrary = env.localLibrary,
                cache = env.cache,
                remotePort = object : RemoteBlobPort {
                    override fun isComputerOnline(): Boolean = true
                    override suspend fun downloadOriginal(hash: String, dest: File, declaredBytes: Long, onProgress: (Long, Long) -> Unit): Long {
                        writerEntered.incrementAndGet()
                        try {
                            awaitCancellation()
                        } finally {
                            withContext(NonCancellable) {
                                yield()
                                delay(10L)
                                writerExited.incrementAndGet()
                            }
                        }
                    }
                },
                saveFileToGallery = { _, _ -> error("unused") },
                saveUriToGallery = { _, _ -> error("unused") },
                freeSpaceBytes = env.getSimFree,
                shareRootDir = { env.shareDir },
                coordinatorScope = coordScope,
                log = {},
            )
            val dlJob = launch(Dispatchers.Default) {
                coord.ensureOriginalForView(asset)
            }
            if (round % 2 == 1) {
                yield()
            }
            coord.cancelAll()
            val enteredAtCancelReturn = writerEntered.get()
            assertEquals(
                "第 $round 轮并发 cancelAll 返回前，凡已进入的写入任务必须全部退出 (entered=$enteredAtCancelReturn)",
                enteredAtCancelReturn,
                writerExited.get(),
            )
            dlJob.cancelAndJoin()
            coordScope.coroutineContext[Job]?.children?.toList()?.forEach { it.join() }
            assertEquals(
                "第 $round 轮 cancelAll 返回后绝不应延迟启动曾竞态的任务",
                enteredAtCancelReturn,
                writerEntered.get(),
            )
            coordScope.cancel()
        }
    }
}
