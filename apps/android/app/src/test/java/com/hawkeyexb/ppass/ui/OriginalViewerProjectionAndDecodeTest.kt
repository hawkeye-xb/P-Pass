package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.DefaultLocalLibraryPort
import com.hawkeyexb.ppass.backup.LocalFirstOriginals
import com.hawkeyexb.ppass.backup.LocalSourceIndex
import com.hawkeyexb.ppass.backup.OriginalAcquireResult
import com.hawkeyexb.ppass.backup.OriginalAssetCoordinator
import com.hawkeyexb.ppass.backup.OriginalReader
import com.hawkeyexb.ppass.backup.OriginalTextureLifecycle
import com.hawkeyexb.ppass.backup.RegionDecodeSession
import com.hawkeyexb.ppass.backup.RemoteBlobPort
import com.hawkeyexb.ppass.backup.SavedToGalleryStore
import com.hawkeyexb.ppass.backup.blake3Hex
import com.hawkeyexb.ppass.backup.computeBaseDecodePlan
import com.hawkeyexb.ppass.backup.computeVisibleRegionTilePlan
import com.hawkeyexb.ppass.backup.loadAndAttachResourceSafely
import com.hawkeyexb.ppass.backup.mapDisplayRectToRawSensorRect
import com.hawkeyexb.ppass.cache.CACHE_LOW_SPACE_THRESHOLD_BYTES
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.ThreeBucketQuota
import com.hawkeyexb.ppass.proto.AssetMeta
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class OriginalViewerProjectionAndDecodeTest {

    @get:Rule
    val tmp = TemporaryFolder()

    @Test
    fun orthogonalFourStateProjectionCoversAllStatesAndAllSevenI18nKeys() {
        val hash = "a1".repeat(32)

        // 1. 系统相册有效持有 (inSystemGallery=true, LOCAL_ORIGINAL) -> 隐藏「查看原图」
        val row1 = projectViewerOriginalState(
            PageAssetState(
                assetHash = hash,
                inSystemGallery = true,
                displaySource = ViewerDisplaySource.LOCAL_ORIGINAL,
                originalHandle = OriginalHandle.LocalUri("content://media/external/images/media/1"),
                loadPhase = OriginalLoadPhase.READY,
            ),
        )
        assertTrue(row1.inSystemGallery)
        assertEquals(ViewerDisplaySource.LOCAL_ORIGINAL, row1.displaySource)
        assertFalse(row1.showViewOriginalButton)
        assertNull(row1.statusNoticeRes)

        // 2. 相册无但桶 4 缓存命中 (inSystemGallery=false, LOCAL_ORIGINAL) -> 隐藏「查看原图」
        val row2 = projectViewerOriginalState(
            PageAssetState(
                assetHash = hash,
                inSystemGallery = false,
                displaySource = ViewerDisplaySource.LOCAL_ORIGINAL,
                originalHandle = OriginalHandle.CachedFile("/tmp/cache-originals/$hash.jpg"),
                loadPhase = OriginalLoadPhase.READY,
            ),
        )
        assertFalse(row2.inSystemGallery)
        assertEquals(ViewerDisplaySource.LOCAL_ORIGINAL, row2.displaySource)
        assertFalse(row2.showViewOriginalButton)

        // 3. 相册与桶 4 均未命中 (inSystemGallery=false, PREVIEW_1440) -> 显示「查看原图」
        val row3 = projectViewerOriginalState(
            PageAssetState(
                assetHash = hash,
                inSystemGallery = false,
                displaySource = ViewerDisplaySource.PREVIEW_1440,
                originalHandle = null,
                loadPhase = OriginalLoadPhase.IDLE,
            ),
        )
        assertFalse(row3.inSystemGallery)
        assertEquals(ViewerDisplaySource.PREVIEW_1440, row3.displaySource)
        assertTrue(row3.showViewOriginalButton)
        assertTrue(row3.viewOriginalEnabled)

        // 4. 加载中与失败态映射覆盖全部 7 条冻结共享文案 key
        val loadingProj = projectViewerOriginalState(
            PageAssetState(
                assetHash = hash,
                inSystemGallery = false,
                displaySource = ViewerDisplaySource.PREVIEW_1440,
                loadPhase = OriginalLoadPhase.LOADING,
            ),
        )
        assertEquals(R.string.viewer_loading_original, loadingProj.statusNoticeRes)
        assertFalse(loadingProj.viewOriginalEnabled)

        assertEquals(R.string.viewer_view_original, viewOriginalButtonTextRes(hasKnownBytes = true))
        assertEquals(R.string.viewer_view_original_plain, viewOriginalButtonTextRes(hasKnownBytes = false))
        assertEquals(
            R.string.viewer_original_computer_offline,
            originalFailureMessageRes(OriginalFailureReason.COMPUTER_OFFLINE),
        )
        assertEquals(
            R.string.viewer_original_unavailable,
            originalFailureMessageRes(OriginalFailureReason.UNAVAILABLE),
        )
        assertEquals(
            R.string.viewer_original_storage_low,
            originalFailureMessageRes(OriginalFailureReason.STORAGE_LOW_FOR_VIEW),
        )
        assertEquals(
            R.string.save_storage_low,
            originalFailureMessageRes(OriginalFailureReason.STORAGE_LOW_FOR_SAVE),
        )
    }

    @Test
    fun inv7_48MpBaseDownsamplingVisibleRegionTilingExifMappingAndImmediateRelease() {
        // 48MP (8064×6048) 在 1080×2400 手机屏幕未放大态必须下采样至 <= 2048px 且 <= 16 MiB
        val basePlan = computeBaseDecodePlan(
            rawWidth = 8064,
            rawHeight = 6048,
            viewportWidthPx = 1080,
            viewportHeightPx = 2400,
        )
        assertEquals(4, basePlan.sampleSize)
        assertEquals(2016, basePlan.targetWidth)
        assertEquals(1512, basePlan.targetHeight)
        assertTrue(basePlan.targetWidth.toLong() * basePlan.targetHeight.toLong() * 4L <= 16L * 1024L * 1024L)

        // 4x 放大平移场景：只解码当前视口 + 8% overscan 区域，禁止全图解码
        val tilePlan = computeVisibleRegionTilePlan(
            displayWidth = 8064,
            displayHeight = 6048,
            viewportWidthPx = 1080,
            viewportHeightPx = 1920,
            boundsLeft = -1620f,
            boundsTop = -1200f,
            boundsRight = 2700f,
            boundsBottom = 3120f,
        )
        assertNotNull(tilePlan)
        val region = tilePlan!!
        assertTrue(region.leftPx in 0 until region.rightPx)
        assertTrue(region.topPx in 0 until region.bottomPx)
        assertTrue("可视瓦片宽应远小于整张 8064 宽图", (region.rightPx - region.leftPx) < 4000)
        val tileBytes = ((region.rightPx - region.leftPx) / region.sampleSize).toLong() *
            ((region.bottomPx - region.topPx) / region.sampleSize).toLong() * 4L
        assertTrue(tileBytes <= 16L * 1024L * 1024L)

        // EXIF 0° / 90° / 180° / 270° 显示坐标系 -> 原始传感器矩形精确映射
        val rawW = 4000
        val rawH = 3000
        val r0 = mapDisplayRectToRawSensorRect(100, 200, 500, 700, rawW, rawH, 0)
        assertEquals(100 to 500, r0.left to r0.right)
        assertEquals(200 to 700, r0.top to r0.bottom)

        // 90° CW：display size = (3000, 4000)
        val r90 = mapDisplayRectToRawSensorRect(100, 200, 500, 700, rawW, rawH, 90)
        assertEquals(200, r90.left)
        assertEquals(700, r90.right)
        assertEquals(rawH - 500, r90.top)
        assertEquals(rawH - 100, r90.bottom)

        val r180 = mapDisplayRectToRawSensorRect(100, 200, 500, 700, rawW, rawH, 180)
        assertEquals(rawW - 500, r180.left)
        assertEquals(rawW - 100, r180.right)
        assertEquals(rawH - 700, r180.top)
        assertEquals(rawH - 200, r180.bottom)

        // 270° CW：display size = (3000, 4000)
        val r270 = mapDisplayRectToRawSensorRect(100, 200, 500, 700, rawW, rawH, 270)
        assertEquals(rawW - 700, r270.left)
        assertEquals(rawW - 200, r270.right)
        assertEquals(100, r270.top)
        assertEquals(500, r270.bottom)

        // 连续滑看多张 48MP 原图：非当前页高清纹理滑离即释（INV-7）
        var recycledCount = 0
        var closedCount = 0
        fun fakeSession() = object : RegionDecodeSession {
            override val header get() = error("unused")
            override fun decodeTile(plan: com.hawkeyexb.ppass.backup.VisibleRegionTilePlan) = null
            override fun close() { closedCount++ }
        }
        val page1 = OriginalTextureLifecycle<String, RegionDecodeSession>(
            recycleBitmap = { recycledCount++ },
            closeSession = { it.close() },
        )
        val page2 = OriginalTextureLifecycle<String, RegionDecodeSession>(
            recycleBitmap = { recycledCount++ },
            closeSession = { it.close() },
        )

        page1.setActive(true)
        page1.attachBase("base-1")
        page1.attachTile("tile-1")
        page1.attachSession(fakeSession())

        // 滑到第 2 页：第 1 页失活立即全部释放，进程内高清纹理仅剩当前页
        page1.setActive(false)
        page2.setActive(true)
        page2.attachBase("base-2")
        page2.attachSession(fakeSession())

        assertNull(page1.baseBitmap)
        assertNull(page1.tileBitmap)
        assertNull(page1.session)
        assertEquals(2, recycledCount)
        assertEquals(1, closedCount)
    }

    @Test
    fun loadAndAttachResourceSafelyDisposesWhenCancelledBeforeMainThreadHandoff() = runBlocking {
        var attachedCount = 0
        var disposedCount = 0
        val queue = java.util.concurrent.ConcurrentLinkedQueue<Runnable>()
        val ioReturnedToCaller = CompletableDeferred<Unit>()
        val initialStarted = java.util.concurrent.atomic.AtomicBoolean(false)

        val controlledMainDispatcher = object : kotlinx.coroutines.CoroutineDispatcher() {
            override fun dispatch(context: kotlin.coroutines.CoroutineContext, block: Runnable) {
                queue.add(block)
                if (initialStarted.get() && !ioReturnedToCaller.isCompleted) {
                    ioReturnedToCaller.complete(Unit)
                }
            }
        }
        val scope = kotlinx.coroutines.CoroutineScope(controlledMainDispatcher + kotlinx.coroutines.Job())
        val job = scope.launch(start = CoroutineStart.DEFAULT) {
            loadAndAttachResourceSafely(
                ioDispatcher = Dispatchers.IO,
                create = { java.io.Closeable { disposedCount++ } },
                onAttach = { attachedCount++ },
                onDispose = { it.close() },
            )
        }
        // 启动协程进入 withContext(Dispatchers.IO) 并等待 IO 结果派发回主线程队列的那一刻（取消窗口）
        initialStarted.set(true)
        queue.poll()!!.run()
        ioReturnedToCaller.await()

        // 在主线程接收前取消：finally 必须在 NonCancellable+IO 下主动关闭已创建的 Closeable，且不调用 onAttach
        job.cancel()
        while (!job.isCompleted) {
            val next = queue.poll()
            if (next != null) {
                next.run()
            } else {
                kotlinx.coroutines.delay(5L)
            }
        }

        assertEquals(0, attachedCount)
        assertEquals(1, disposedCount)
    }

    @Test
    fun reactivatingPageAfterOversizedSlotReleaseClearsStaleHandleRestoresButtonAndGatesBaseDecode() = runTest {
        val filesDir = tmp.newFolder("files")
        val cacheDir = tmp.newFolder("cache")
        val shareDir = tmp.newFolder("share")
        val payload = ByteArray(4_000) { (it % 251).toByte() }.also {
            it[0] = 0xFF.toByte()
            it[1] = 0xD8.toByte()
            it[2] = 0xFF.toByte()
        }
        val hash = blake3Hex(payload)
        val asset = AssetMeta(hash = hash, mediaType = "photo", bytes = payload.size.toLong())

        val cache = ThreeBucketCache(
            cacheRoot = cacheDir,
            quota = ThreeBucketQuota(
                totalBytes = 10_000L,
                thumb256Bytes = 3_500L,
                preview1440Bytes = 2_500L,
                videoSegmentBytes = 2_000L,
                originalsBytes = 2_000L, // < 4_000B -> 走巨图会话槽
            ),
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            log = {},
        )
        val localLibrary = DefaultLocalLibraryPort(
            savedStore = SavedToGalleryStore(filesDir),
            localOriginals = LocalFirstOriginals(
                reader = object : OriginalReader<String> {
                    override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): String? = null
                    override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean = false
                    override suspend fun playableUri(uri: String, sourceVersion: String): String? = null
                },
                loadIndex = { LocalSourceIndex.EMPTY },
            ),
            verifySavedUri = { _, _, _ -> false },
            findSavedByDisplayName = { null },
            copyUriToFile = { _, _ -> false },
            openInputStreamFn = { null },
            openFileDescriptorFn = { null },
        )
        val coordinator = OriginalAssetCoordinator(
            localLibrary = localLibrary,
            cache = cache,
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
            freeSpaceBytes = { 10L * CACHE_LOW_SPACE_THRESHOLD_BYTES },
            shareRootDir = { shareDir },
            coordinatorScope = backgroundScope,
            ioDispatcher = Dispatchers.Unconfined,
            log = {},
        )

        // 1) 下载巨图后获取活跃租约：合并探测状态，按钮隐藏，未测得舞台尺寸前阻断解码、测得有效尺寸即放行
        val acquired = coordinator.ensureOriginalForView(asset) as OriginalAcquireResult.Ready
        assertTrue(acquired.isOversizedSlot)
        val slotFile = File(acquired.filePath)
        assertTrue(slotFile.isFile)

        val leaseJob = coordinator.acquireLeaseAsync(hash)
        leaseJob.join()
        val staleActiveState = mergeProbedPageAssetState(
            current = PageAssetState(
                assetHash = hash,
                inSystemGallery = false,
                displaySource = ViewerDisplaySource.PREVIEW_1440,
                lastFailure = OriginalFailureReason.FAILED,
            ),
            probed = coordinator.probeAsset(asset),
        )
        assertFalse(projectViewerOriginalState(staleActiveState).showViewOriginalButton)
        assertTrue(staleActiveState.originalHandle is OriginalHandle.CachedFile)
        assertNull(staleActiveState.lastFailure)
        assertFalse(shouldDecodeOriginalBase(isActivePage = true, originalHandle = staleActiveState.originalHandle, stageWidthPx = 0, stageHeightPx = 0))
        assertTrue(shouldDecodeOriginalBase(isActivePage = true, originalHandle = staleActiveState.originalHandle, stageWidthPx = 1080, stageHeightPx = 2400))
        assertFalse(shouldDecodeOriginalBase(isActivePage = false, originalHandle = staleActiveState.originalHandle, stageWidthPx = 1080, stageHeightPx = 2400))

        // 2) 模拟滑离失活释放租约删除巨图槽文件，再滑回激活等待释放后重探：清除旧句柄并恢复「查看原图」按钮
        val releaseJob = coordinator.releaseLeaseAfter(leaseJob, hash)
        releaseJob.join()
        assertFalse("失活释放后巨图槽文件必须已被物理删除", slotFile.exists())

        val reactivated = mergeProbedPageAssetState(
            current = staleActiveState,
            probed = coordinator.probeAsset(asset),
        )
        assertNull(reactivated.originalHandle)
        assertEquals(ViewerDisplaySource.PREVIEW_1440, reactivated.displaySource)
        assertTrue(projectViewerOriginalState(reactivated).showViewOriginalButton)

        // 3) 正在加载原图期间触发重探：保留 LOADING 态同时同步更新 inSystemGallery
        val whileLoading = mergeProbedPageAssetState(
            current = reactivated.copy(loadPhase = OriginalLoadPhase.LOADING),
            probed = reactivated.copy(inSystemGallery = true, displaySource = ViewerDisplaySource.LOCAL_ORIGINAL),
        )
        assertEquals(OriginalLoadPhase.LOADING, whileLoading.loadPhase)
        assertTrue(whileLoading.inSystemGallery)
    }
}
