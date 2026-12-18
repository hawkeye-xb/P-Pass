package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.ImageDecoder
import android.graphics.Rect
import android.media.ExifInterface
import android.os.ParcelFileDescriptor
import android.util.Size
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.AVIF_IMIR_SELF_PROBE_BYTES
import com.hawkeyexb.ppass.backup.AndroidOriginalImageDecoder
import com.hawkeyexb.ppass.backup.AndroidRegionDecodeSession
import com.hawkeyexb.ppass.backup.Api28ImageDecoderBackend
import com.hawkeyexb.ppass.backup.DecodedOriginalBase
import com.hawkeyexb.ppass.backup.DefaultLocalLibraryPort
import com.hawkeyexb.ppass.backup.DefaultPlatformIsoBmffCapabilityCache
import com.hawkeyexb.ppass.backup.ExifOrientation
import com.hawkeyexb.ppass.backup.HEIC_IMIR_SELF_PROBE_BYTES
import com.hawkeyexb.ppass.backup.HeifContainerMeta
import com.hawkeyexb.ppass.backup.ImageDecoderRegionDecodeSession
import com.hawkeyexb.ppass.backup.ImageHeaderInfo
import com.hawkeyexb.ppass.backup.IsoBmffImageBrand
import com.hawkeyexb.ppass.backup.LocalFirstOriginals
import com.hawkeyexb.ppass.backup.LocalLibraryPort
import com.hawkeyexb.ppass.backup.LocalSourceIndex
import com.hawkeyexb.ppass.backup.MAX_IMAGE_DECODER_INTERMEDIATE_BYTES
import com.hawkeyexb.ppass.backup.OriginalAcquireResult
import com.hawkeyexb.ppass.backup.OriginalAssetCoordinator
import com.hawkeyexb.ppass.backup.OriginalImageMetadata
import com.hawkeyexb.ppass.backup.OriginalReader
import com.hawkeyexb.ppass.backup.OriginalTextureLifecycle
import com.hawkeyexb.ppass.backup.PlatformImageDecoderBackend
import com.hawkeyexb.ppass.backup.PlatformIsoBmffCapabilityCache
import com.hawkeyexb.ppass.backup.PlatformIsoBmffDecoderCapability
import com.hawkeyexb.ppass.backup.RawSensorRect
import com.hawkeyexb.ppass.backup.RegionDecodeSession
import com.hawkeyexb.ppass.backup.RemoteBlobPort
import com.hawkeyexb.ppass.backup.SavedToGalleryStore
import com.hawkeyexb.ppass.backup.VisibleRegionTilePlan
import com.hawkeyexb.ppass.backup.blake3Hex
import com.hawkeyexb.ppass.backup.classifyImirProbePixels
import com.hawkeyexb.ppass.backup.computeAospDecodeSizeBytes
import com.hawkeyexb.ppass.backup.computeAospImageDecoderEffectiveSampleSize
import com.hawkeyexb.ppass.backup.computeBaseDecodePlan
import com.hawkeyexb.ppass.backup.computeFullFrameRgbaBytes
import com.hawkeyexb.ppass.backup.computeImageDecoderTileParams
import com.hawkeyexb.ppass.backup.computeVisibleRegionTilePlan
import com.hawkeyexb.ppass.backup.configureOrientationMatrix
import com.hawkeyexb.ppass.backup.exceedsImageDecoderFullFrameBudget
import com.hawkeyexb.ppass.backup.exceedsImageDecoderFullFrameBudgetForHeif
import com.hawkeyexb.ppass.backup.exceedsRgbaByteBudget
import com.hawkeyexb.ppass.backup.fallbackIsoBmffDecoderCapability
import com.hawkeyexb.ppass.backup.inspectImirProbeBitmap
import com.hawkeyexb.ppass.backup.loadAndAttachResourceSafely
import com.hawkeyexb.ppass.backup.mapDisplayRectToRawSensorRect
import com.hawkeyexb.ppass.backup.parseHeifContainerMeta
import com.hawkeyexb.ppass.backup.probeIsoBmffImirWithImageDecoder
import com.hawkeyexb.ppass.backup.readOriginalImageMetadata
import com.hawkeyexb.ppass.backup.resolveIsoBmffDecoderCapability
import com.hawkeyexb.ppass.backup.resolveOriginalOrientationPlan
import com.hawkeyexb.ppass.backup.shouldUseImageDecoderForRegion
import com.hawkeyexb.ppass.cache.CACHE_LOW_SPACE_THRESHOLD_BYTES
import com.hawkeyexb.ppass.cache.ThreeBucketCache
import com.hawkeyexb.ppass.cache.ThreeBucketQuota
import com.hawkeyexb.ppass.proto.AssetMeta
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkStatic
import io.mockk.slot
import io.mockk.unmockkStatic
import io.mockk.verify
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.roundToInt
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import kotlin.coroutines.CoroutineContext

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
        val r0 = mapDisplayRectToRawSensorRect(100, 200, 500, 700, rawW, rawH, ExifOrientation.NORMAL)
        assertEquals(100 to 500, r0.left to r0.right)
        assertEquals(200 to 700, r0.top to r0.bottom)

        // 90° CW：display size = (3000, 4000)
        val r90 = mapDisplayRectToRawSensorRect(100, 200, 500, 700, rawW, rawH, ExifOrientation.ROTATE_90)
        assertEquals(200, r90.left)
        assertEquals(700, r90.right)
        assertEquals(rawH - 500, r90.top)
        assertEquals(rawH - 100, r90.bottom)

        val r180 = mapDisplayRectToRawSensorRect(100, 200, 500, 700, rawW, rawH, ExifOrientation.ROTATE_180)
        assertEquals(rawW - 500, r180.left)
        assertEquals(rawW - 100, r180.right)
        assertEquals(rawH - 700, r180.top)
        assertEquals(rawH - 200, r180.bottom)

        // 270° CW：display size = (3000, 4000)
        val r270 = mapDisplayRectToRawSensorRect(100, 200, 500, 700, rawW, rawH, ExifOrientation.ROTATE_270)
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

    private data class PixelGrid(
        val width: Int,
        val height: Int,
        val pixels: IntArray,
    ) {
        fun get(x: Int, y: Int): Int = pixels[y * width + x]
        fun crop(left: Int, top: Int, right: Int, bottom: Int): PixelGrid {
            val w = right - left
            val h = bottom - top
            val out = IntArray(w * h)
            for (y in 0 until h) {
                for (x in 0 until w) {
                    out[y * w + x] = get(left + x, top + y)
                }
            }
            return PixelGrid(w, h, out)
        }
    }

    private fun applyRecordedMatrixToGrid(
        src: PixelGrid,
        orientation: ExifOrientation,
    ): PixelGrid {
        val ops = mutableListOf<Pair<String, Pair<Float, Float>>>()
        val matrix = mockk<android.graphics.Matrix>()
        every { matrix.postRotate(any()) } answers {
            ops += "rotate" to (firstArg<Float>() to 0f)
            true
        }
        every { matrix.postScale(any(), any()) } answers {
            ops += "scale" to (firstArg<Float>() to secondArg<Float>())
            true
        }
        configureOrientationMatrix(orientation, matrix)

        fun transformPoint(x: Float, y: Float): Pair<Float, Float> {
            var px = x
            var py = y
            for ((kind, args) in ops) {
                when (kind) {
                    "rotate" -> {
                        val rad = Math.toRadians(args.first.toDouble())
                        val cos = kotlin.math.cos(rad).toFloat()
                        val sin = kotlin.math.sin(rad).toFloat()
                        val nx = px * cos - py * sin
                        val ny = px * sin + py * cos
                        px = nx
                        py = ny
                    }
                    "scale" -> {
                        px *= args.first
                        py *= args.second
                    }
                }
            }
            return px to py
        }

        val corners = listOf(
            transformPoint(0f, 0f),
            transformPoint(src.width.toFloat(), 0f),
            transformPoint(0f, src.height.toFloat()),
            transformPoint(src.width.toFloat(), src.height.toFloat()),
        )
        val minX = corners.minOf { it.first }.roundToInt()
        val maxX = corners.maxOf { it.first }.roundToInt()
        val minY = corners.minOf { it.second }.roundToInt()
        val maxY = corners.maxOf { it.second }.roundToInt()
        val outW = maxX - minX
        val outH = maxY - minY
        val out = IntArray(outW * outH)
        for (sy in 0 until src.height) {
            for (sx in 0 until src.width) {
                val (tx, ty) = transformPoint(sx + 0.5f, sy + 0.5f)
                val ox = (tx - minX).toInt()
                val oy = (ty - minY).toInt()
                out[oy * outW + ox] = src.get(sx, sy)
            }
        }
        return PixelGrid(outW, outH, out)
    }

    private fun buildRawSensorGridForDisplay(
        upright: PixelGrid,
        orientation: ExifOrientation,
    ): PixelGrid {
        val rawW = if (orientation.swapsAxes) upright.height else upright.width
        val rawH = if (orientation.swapsAxes) upright.width else upright.height
        val raw = IntArray(rawW * rawH)
        for (dy in 0 until upright.height) {
            for (dx in 0 until upright.width) {
                val (rx, ry) = when (orientation) {
                    ExifOrientation.NORMAL -> dx to dy
                    ExifOrientation.FLIP_HORIZONTAL -> (rawW - 1 - dx) to dy
                    ExifOrientation.ROTATE_180 -> (rawW - 1 - dx) to (rawH - 1 - dy)
                    ExifOrientation.FLIP_VERTICAL -> dx to (rawH - 1 - dy)
                    ExifOrientation.TRANSPOSE -> dy to dx
                    ExifOrientation.ROTATE_90 -> dy to (rawH - 1 - dx)
                    ExifOrientation.TRANSVERSE -> (rawW - 1 - dy) to (rawH - 1 - dx)
                    ExifOrientation.ROTATE_270 -> (rawW - 1 - dy) to dx
                }
                raw[ry * rawW + rx] = upright.get(dx, dy)
            }
        }
        return PixelGrid(rawW, rawH, raw)
    }

    @Test
    fun allEightExifOrientationsIncludingMirrorsRestoreAsymmetricPixelsForBaseAndRegion() {
        val displayW = 6
        val displayH = 4
        val uprightPixels = IntArray(displayW * displayH) { idx ->
            val dx = idx % displayW
            val dy = idx / displayW
            (0xFF shl 24) or ((dx + 1) shl 16) or ((dy + 1) shl 8) or (idx + 17)
        }
        val upright = PixelGrid(displayW, displayH, uprightPixels)

        val expectedByTag = mapOf(
            ExifInterface.ORIENTATION_NORMAL to ExifOrientation.NORMAL,
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL to ExifOrientation.FLIP_HORIZONTAL,
            ExifInterface.ORIENTATION_ROTATE_180 to ExifOrientation.ROTATE_180,
            ExifInterface.ORIENTATION_FLIP_VERTICAL to ExifOrientation.FLIP_VERTICAL,
            ExifInterface.ORIENTATION_TRANSPOSE to ExifOrientation.TRANSPOSE,
            ExifInterface.ORIENTATION_ROTATE_90 to ExifOrientation.ROTATE_90,
            ExifInterface.ORIENTATION_TRANSVERSE to ExifOrientation.TRANSVERSE,
            ExifInterface.ORIENTATION_ROTATE_270 to ExifOrientation.ROTATE_270,
        )
        assertEquals(8, expectedByTag.size)

        // Check mirror metadata flags explicitly for 2/4/5/7
        assertTrue(ExifOrientation.fromExifTag(ExifInterface.ORIENTATION_FLIP_HORIZONTAL).flipHorizontal)
        assertTrue(ExifOrientation.fromExifTag(ExifInterface.ORIENTATION_FLIP_VERTICAL).flipVertical)
        assertTrue(ExifOrientation.fromExifTag(ExifInterface.ORIENTATION_TRANSPOSE).let { it.flipHorizontal && it.swapsAxes })
        assertTrue(ExifOrientation.fromExifTag(ExifInterface.ORIENTATION_TRANSVERSE).let { it.flipHorizontal && it.swapsAxes })

        val subLeft = 1
        val subTop = 0
        val subRight = 5
        val subBottom = 3
        val expectedSub = upright.crop(subLeft, subTop, subRight, subBottom)

        for ((tag, expectedOrientation) in expectedByTag) {
            val orientation = ExifOrientation.fromExifTag(tag)
            assertEquals("tag=$tag", expectedOrientation, orientation)

            val rawSensor = buildRawSensorGridForDisplay(upright, orientation)
            val header = ImageHeaderInfo(
                rawWidth = rawSensor.width,
                rawHeight = rawSensor.height,
                orientation = orientation,
                mimeType = "image/jpeg",
                orientationApplied = false,
            )
            assertEquals("displayWidth for tag=$tag", displayW, header.displayWidth)
            assertEquals("displayHeight for tag=$tag", displayH, header.displayHeight)

            val decodedBase = applyRecordedMatrixToGrid(rawSensor, orientation)
            assertEquals("base width for tag=$tag", displayW, decodedBase.width)
            assertEquals("base height for tag=$tag", displayH, decodedBase.height)
            assertTrue(
                "base pixels must exactly match upright asymmetric grid for tag=$tag ($orientation)",
                upright.pixels.contentEquals(decodedBase.pixels),
            )

            val rawRect = mapDisplayRectToRawSensorRect(
                left = subLeft,
                top = subTop,
                right = subRight,
                bottom = subBottom,
                rawWidth = rawSensor.width,
                rawHeight = rawSensor.height,
                orientation = orientation,
            )
            val croppedRaw = rawSensor.crop(rawRect.left, rawRect.top, rawRect.right, rawRect.bottom)
            val decodedTile = applyRecordedMatrixToGrid(croppedRaw, orientation)
            assertEquals("tile width for tag=$tag", expectedSub.width, decodedTile.width)
            assertEquals("tile height for tag=$tag", expectedSub.height, decodedTile.height)
            assertTrue(
                "region tile pixels must exactly match display sub-rect for tag=$tag ($orientation)",
                expectedSub.pixels.contentEquals(decodedTile.pixels),
            )
        }
    }

    @Test
    fun imageDecoderTileParamsScaleCropInsideTargetBoundsAndRouteHeicToImageDecoder() {
        val planSample1Unshrunk = VisibleRegionTilePlan(
            leftPx = 120,
            topPx = 240,
            rightPx = 920,
            bottomPx = 1440,
            sampleSize = 1,
        )
        val paramsUnshrunk = computeImageDecoderTileParams(
            displayWidth = 1512,
            displayHeight = 2016,
            plan = planSample1Unshrunk,
        )
        assertNotNull(paramsUnshrunk)
        assertEquals(1512, paramsUnshrunk!!.targetWidth)
        assertEquals(2016, paramsUnshrunk.targetHeight)
        assertEquals(120, paramsUnshrunk.cropLeft)
        assertEquals(240, paramsUnshrunk.cropTop)
        assertEquals(920, paramsUnshrunk.cropRight)
        assertEquals(1440, paramsUnshrunk.cropBottom)

        val planSample2 = VisibleRegionTilePlan(leftPx = 301, topPx = 403, rightPx = 1511, bottomPx = 2016, sampleSize = 2)
        val params2 = computeImageDecoderTileParams(displayWidth = 1512, displayHeight = 2016, plan = planSample2)
        assertNotNull(params2)
        assertEquals(756, params2!!.targetWidth)
        assertEquals(1008, params2.targetHeight)
        assertTrue(params2.cropLeft in 0 until params2.cropRight && params2.cropRight <= params2.targetWidth)
        assertTrue(params2.cropTop in 0 until params2.cropBottom && params2.cropBottom <= params2.targetHeight)

        // Over-16 MiB full-frame HEIC (e.g., 12MP 3024x4032 = 46.51 MiB) must skip ImageDecoder tile decode
        val overBudgetPlan = VisibleRegionTilePlan(leftPx = 1001, topPx = 2003, rightPx = 3023, bottomPx = 4032, sampleSize = 4)
        assertNull(computeImageDecoderTileParams(displayWidth = 3024, displayHeight = 4032, plan = overBudgetPlan))

        assertTrue(shouldUseImageDecoderForRegion("image/heic"))
        assertTrue(shouldUseImageDecoderForRegion("IMAGE/HEIF"))
        assertTrue(shouldUseImageDecoderForRegion("image/heic-sequence"))
        assertTrue(shouldUseImageDecoderForRegion("image/avif"))
        assertTrue(shouldUseImageDecoderForRegion(null))
        assertFalse(shouldUseImageDecoderForRegion("image/jpeg"))
        assertFalse(shouldUseImageDecoderForRegion("image/png"))
        assertFalse(shouldUseImageDecoderForRegion("image/webp"))
    }

    @Test
    fun imageDecoderTileParamsCapsIntermediateBufferAt16MiBFor48MpHeic() {
        // 1. Exact full-frame uncompressed RGBA budgets (getImageAtIndex allocates full-frame RGBA on HEIC/AVIF)
        assertEquals(33_177_600L, computeFullFrameRgbaBytes(3840, 2160))
        assertEquals(48_771_072L, computeFullFrameRgbaBytes(3024, 4032))
        assertEquals(192_000_000L, computeFullFrameRgbaBytes(8000, 6000))
        assertEquals(16_777_216L, computeFullFrameRgbaBytes(2048, 2048))
        assertEquals(12_192_768L, computeFullFrameRgbaBytes(1512, 2016))

        assertTrue(exceedsImageDecoderFullFrameBudget(3840, 2160))
        assertTrue(exceedsImageDecoderFullFrameBudget(3024, 4032))
        assertTrue(exceedsImageDecoderFullFrameBudget(8000, 6000))
        assertFalse(exceedsImageDecoderFullFrameBudget(2048, 2048))
        assertFalse(exceedsImageDecoderFullFrameBudget(1512, 2016))

        // 2. Both 4K (3840x2160 = 31.64 MiB) and 48MP (8000x6000 = 183.11 MiB) MUST skip ImageDecoder tiling across sample sizes
        val overBudgetFrames = listOf(
            3840 to 2160,
            3024 to 4032,
            8000 to 6000,
        )
        for ((rawW, rawH) in overBudgetFrames) {
            for (sample in listOf(1, 2, 4, 8)) {
                assertNull(
                    "${rawW}x$rawH (${computeFullFrameRgbaBytes(rawW, rawH)} B) must skip ImageDecoder tile decode at sample=$sample",
                    computeImageDecoderTileParams(
                        decoderWidth = rawW,
                        decoderHeight = rawH,
                        decoderSpaceRect = RawSensorRect(left = 100, top = 100, right = 1200, bottom = 1000),
                        sampleSize = sample,
                    ),
                )
            }
        }

        // Container primary ispe over 16 MiB must block tile params even if clap display dims are below 16 MiB
        assertNull(
            computeImageDecoderTileParams(
                decoderWidth = 2112,
                decoderHeight = 1952,
                decoderSpaceRect = RawSensorRect(left = 100, top = 100, right = 800, bottom = 900),
                sampleSize = 1,
                encodedWidth = 2176,
                encodedHeight = 1952,
                requireEncodedBounds = true,
            ),
        )
        // Primary ispe missing on HEIC/AVIF MUST fail closed and skip tile params
        assertNull(
            computeImageDecoderTileParams(
                decoderWidth = 1000,
                decoderHeight = 1000,
                decoderSpaceRect = RawSensorRect(left = 100, top = 100, right = 600, bottom = 600),
                sampleSize = 1,
                encodedWidth = null,
                encodedHeight = null,
                requireEncodedBounds = true,
            ),
        )
        assertEquals(15_360_000L, computeFullFrameRgbaBytes(2400, 1600))
        assertEquals(16_490_496L, computeFullFrameRgbaBytes(2112, 1952))
        assertEquals(16_990_208L, computeFullFrameRgbaBytes(2176, 1952))
        assertTrue(exceedsImageDecoderFullFrameBudgetForHeif(2112, 1952, 2176, 1952))
        assertTrue(exceedsImageDecoderFullFrameBudgetForHeif(1000, 1000, null, null))
        assertFalse(exceedsImageDecoderFullFrameBudgetForHeif(1512, 2016, 1512, 2016))
        // 90-degree rotated 2400x1600 (14.65 MiB): separate frame areas must NOT combine into 2400x2400 (21.97 MiB)
        assertFalse(exceedsImageDecoderFullFrameBudgetForHeif(1600, 2400, 2400, 1600))
        val rotatedAllowedParams = computeImageDecoderTileParams(
            decoderWidth = 1600,
            decoderHeight = 2400,
            decoderSpaceRect = RawSensorRect(left = 100, top = 200, right = 1200, bottom = 1800),
            sampleSize = 1,
            encodedWidth = 2400,
            encodedHeight = 1600,
            requireEncodedBounds = true,
        )
        assertNotNull("Rotated 2400x1600 HEIC (14.65 MiB) must allow ImageDecoder tile params", rotatedAllowedParams)

        // Int.MAX_VALUE x Int.MAX_VALUE overflow trap (wrapping -17179869180 in Long): must saturate/divide and skip!
        assertEquals(Long.MAX_VALUE, computeFullFrameRgbaBytes(Int.MAX_VALUE, Int.MAX_VALUE))
        assertEquals(Long.MAX_VALUE, computeAospDecodeSizeBytes(Int.MAX_VALUE, Int.MAX_VALUE, 1))
        assertTrue(exceedsRgbaByteBudget(Int.MAX_VALUE, Int.MAX_VALUE))
        assertTrue(exceedsImageDecoderFullFrameBudget(Int.MAX_VALUE, Int.MAX_VALUE))
        assertTrue(exceedsImageDecoderFullFrameBudgetForHeif(1000, 1000, Int.MAX_VALUE, Int.MAX_VALUE))
        assertNull(
            computeImageDecoderTileParams(
                decoderWidth = 1000,
                decoderHeight = 1000,
                decoderSpaceRect = RawSensorRect(left = 0, top = 0, right = 500, bottom = 500),
                sampleSize = 1,
                encodedWidth = Int.MAX_VALUE,
                encodedHeight = Int.MAX_VALUE,
                requireEncodedBounds = true,
            ),
        )

        // 3. Within-budget HEIC frames (<= 16 MiB full-frame RGBA) still allow bounded crop tiling
        val withinBudgetCases = listOf(
            2048 to 2048,
            1512 to 2016,
        )
        for ((rawW, rawH) in withinBudgetCases) {
            val params = computeImageDecoderTileParams(
                decoderWidth = rawW,
                decoderHeight = rawH,
                decoderSpaceRect = RawSensorRect(left = 200, top = 180, right = 1200, bottom = 1400),
                sampleSize = 1,
            )
            assertNotNull("Expected valid tile params for within-budget ${rawW}x$rawH", params)
            val resolved = params!!
            val aospSample = computeAospImageDecoderEffectiveSampleSize(
                rawWidth = rawW,
                rawHeight = rawH,
                targetWidth = resolved.targetWidth,
                targetHeight = resolved.targetHeight,
            )
            val mDecodeSizeBytes = computeAospDecodeSizeBytes(rawW, rawH, aospSample)
            assertEquals(aospSample, resolved.effectiveSampleSize)
            assertTrue(
                "${rawW}x$rawH AOSP mDecodeSize ($mDecodeSizeBytes B at sample=$aospSample) must be <= $MAX_IMAGE_DECODER_INTERMEDIATE_BYTES B",
                mDecodeSizeBytes <= MAX_IMAGE_DECODER_INTERMEDIATE_BYTES,
            )
            assertTrue(resolved.cropLeft in 0 until resolved.cropRight && resolved.cropRight <= resolved.targetWidth)
            assertTrue(resolved.cropTop in 0 until resolved.cropBottom && resolved.cropBottom <= resolved.targetHeight)
        }

        // 4. End-to-end 4K (3840x2160) and 48MP (8000x6000) HEIC: base bitmap decodes cleanly, openRegionSession returns null
        //    to keep the bounded base bitmap, and JPEG retains BitmapRegionDecoder routing cleanly.
        assertFalse(shouldUseImageDecoderForRegion("image/jpeg"))

        val localLibrary = mockk<LocalLibraryPort>(relaxed = true)
        val mockSource4k = mockk<ImageDecoder.Source>()
        val mockSource48Mp = mockk<ImageDecoder.Source>()
        val mockDecoder = mockk<ImageDecoder>(relaxed = true)
        val mockInfo = mockk<ImageDecoder.ImageInfo>()
        val mockSize = mockk<Size>()
        val baseBitmap4k = mockk<Bitmap>(relaxed = true)
        val baseBitmap48Mp = mockk<Bitmap>(relaxed = true)
        val currentDim = AtomicReference(3840 to 2160)
        every { mockSize.width } answers { currentDim.get().first }
        every { mockSize.height } answers { currentDim.get().second }
        every { mockInfo.size } returns mockSize
        every { mockInfo.mimeType } returns "image/heic"

        mockkStatic(ImageDecoder::class)
        try {
            val file4k = tmp.newFile("uhd_4k.heic").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) }
            val file48Mp = tmp.newFile("uhd_48mp.heic").apply { writeBytes(byteArrayOf(5, 6, 7, 8)) }
            every { ImageDecoder.createSource(file4k) } returns mockSource4k
            every { ImageDecoder.createSource(file48Mp) } returns mockSource48Mp

            val listenerSlot = slot<ImageDecoder.OnHeaderDecodedListener>()
            every { ImageDecoder.decodeBitmap(mockSource4k, capture(listenerSlot)) } answers {
                listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, mockSource4k)
                baseBitmap4k
            }
            every { ImageDecoder.decodeBitmap(mockSource48Mp, capture(listenerSlot)) } answers {
                listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, mockSource48Mp)
                baseBitmap48Mp
            }

            for ((file, dims, expectedBase) in listOf(
                Triple(file4k, 3840 to 2160, baseBitmap4k),
                Triple(file48Mp, 8000 to 6000, baseBitmap48Mp),
            )) {
                currentDim.set(dims)
                val backend = Api28ImageDecoderBackend(
                    localLibrary = localLibrary,
                    metadataReader = {
                        OriginalImageMetadata(
                            heifMeta = HeifContainerMeta(
                                isHeifContainer = true,
                                containerBrand = IsoBmffImageBrand.HEIF,
                                rawWidth = dims.first,
                                rawHeight = dims.second,
                                encodedWidth = dims.first,
                                encodedHeight = dims.second,
                            ),
                        )
                    },
                )
                val decoder = AndroidOriginalImageDecoder(localLibrary = localLibrary, platformBackend = backend)
                val handle = OriginalHandle.CachedFile(file.absolutePath)
                val base = decoder.decodeScreenSizedBitmap(handle, viewportWidthPx = 1080, viewportHeightPx = 2400)
                assertNotNull("Base bitmap must still decode cleanly for ${dims.first}x${dims.second} HEIC", base)
                assertEquals(expectedBase, base!!.bitmap)

                val regionSession = decoder.openRegionSession(handle, base.header)
                assertNull(
                    "${dims.first}x${dims.second} HEIC exceeds 16 MiB uncompressed RGBA budget and must skip region session cleanly",
                    regionSession,
                )

                val directSession = ImageDecoderRegionDecodeSession(
                    source = mockSource4k,
                    header = base.header,
                )
                val skipped = directSession.decodeTile(
                    VisibleRegionTilePlan(leftPx = 0, topPx = 0, rightPx = 1000, bottomPx = 1000, sampleSize = 1),
                )
                assertNull("Direct ImageDecoderRegionDecodeSession must skip over-16MiB tile decode cleanly", skipped)
            }
            verify(exactly = 0) { mockDecoder.setCrop(any()) }

            // 5. Real primary-ispe > 16 MiB with clap < 16 MiB (2176x1952 ispe = 16.203 MiB, 2112x1952 clap = 15.727 MiB)
            //    and missing primary-ispe fail-closed cases must both skip tiling and keep base bitmap.
            val clapBypassBytes = buildSyntheticHeicBytes(
                rawWidth = 2176,
                rawHeight = 1952,
                clapDims = 2112 to 1952,
            )
            val clapBypassMeta = clapBypassBytes.inputStream().use(::parseHeifContainerMeta)!!
            assertEquals(2176, clapBypassMeta.encodedWidth)
            assertEquals(1952, clapBypassMeta.encodedHeight)
            assertEquals(2112, clapBypassMeta.rawWidth)
            assertEquals(1952, clapBypassMeta.rawHeight)

            val overflowIspeBytes = buildSyntheticHeicBytes(
                rawWidth = Int.MAX_VALUE,
                rawHeight = Int.MAX_VALUE,
                clapDims = 1000 to 1000,
            )
            val overflowIspeMeta = overflowIspeBytes.inputStream().use(::parseHeifContainerMeta)!!
            assertEquals(Int.MAX_VALUE, overflowIspeMeta.encodedWidth)
            assertEquals(Int.MAX_VALUE, overflowIspeMeta.encodedHeight)
            assertEquals(1000, overflowIspeMeta.rawWidth)
            assertEquals(1000, overflowIspeMeta.rawHeight)

            val missingIspeBytes = buildSyntheticHeicBytes(
                rawWidth = 1000,
                rawHeight = 1000,
                clapDims = 1000 to 1000,
                includePrimaryIspe = false,
            )
            val missingIspeMeta = missingIspeBytes.inputStream().use(::parseHeifContainerMeta)!!
            assertNull(missingIspeMeta.encodedWidth)
            assertNull(missingIspeMeta.encodedHeight)
            assertEquals(1000, missingIspeMeta.rawWidth)
            assertEquals(1000, missingIspeMeta.rawHeight)

            for ((label, meta, dims) in listOf(
                Triple("clap_cropped_over_ispe", clapBypassMeta, 2112 to 1952),
                Triple("overflow_ispe_small_clap", overflowIspeMeta, 1000 to 1000),
                Triple("missing_primary_ispe", missingIspeMeta, 1000 to 1000),
            )) {
                currentDim.set(dims)
                val caseFile = tmp.newFile("$label.heic").apply { writeBytes(byteArrayOf(9, 8, 7)) }
                val caseSource = mockk<ImageDecoder.Source>()
                val caseBaseBmp = mockk<Bitmap>(relaxed = true)
                every { ImageDecoder.createSource(caseFile) } returns caseSource
                every { ImageDecoder.decodeBitmap(caseSource, capture(listenerSlot)) } answers {
                    listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, caseSource)
                    caseBaseBmp
                }
                val backend = Api28ImageDecoderBackend(
                    localLibrary = localLibrary,
                    metadataReader = { OriginalImageMetadata(heifMeta = meta) },
                )
                val decoder = AndroidOriginalImageDecoder(localLibrary = localLibrary, platformBackend = backend)
                val handle = OriginalHandle.CachedFile(caseFile.absolutePath)
                val base = decoder.decodeScreenSizedBitmap(handle, viewportWidthPx = 1080, viewportHeightPx = 2400)
                assertNotNull("$label base bitmap must still decode cleanly", base)
                assertEquals(caseBaseBmp, base!!.bitmap)
                assertNull("$label must skip HEIC region session cleanly", decoder.openRegionSession(handle, base.header))

                val directSession = ImageDecoderRegionDecodeSession(
                    source = caseSource,
                    header = base.header,
                    heifMeta = meta,
                )
                assertNull(
                    "$label direct ImageDecoderRegionDecodeSession must skip tile decode cleanly",
                    directSession.decodeTile(VisibleRegionTilePlan(leftPx = 0, topPx = 0, rightPx = 500, bottomPx = 500, sampleSize = 1)),
                )
            }
            verify(exactly = 0) { mockDecoder.setCrop(any()) }

            // 6. Rotated 2400x1600 HEIC (14.65 MiB <= 16 MiB) must allow region session & tile decode cleanly,
            //    even though display dims (1600x2400) are axis-swapped relative to encoded ispe (2400x1600).
            val rotatedHeicBytes = buildSyntheticHeicBytes(
                rawWidth = 2400,
                rawHeight = 1600,
                irotAngle = 3,
            )
            val rotatedMeta = rotatedHeicBytes.inputStream().use(::parseHeifContainerMeta)!!
            assertEquals(2400, rotatedMeta.encodedWidth)
            assertEquals(1600, rotatedMeta.encodedHeight)
            val rotatedFile = tmp.newFile("rotated_2400x1600.heic").apply { writeBytes(rotatedHeicBytes) }
            val rotatedSource = mockk<ImageDecoder.Source>()
            val rotatedDecoder = mockk<ImageDecoder>(relaxed = true)
            val rotatedBaseBmp = mockk<Bitmap>(relaxed = true)
            val rotatedTileBmp = mockk<Bitmap>(relaxed = true)
            currentDim.set(1600 to 2400)
            var rotatedNextBmp = rotatedBaseBmp
            every { ImageDecoder.createSource(rotatedFile) } returns rotatedSource
            every { ImageDecoder.decodeBitmap(rotatedSource, capture(listenerSlot)) } answers {
                listenerSlot.captured.onHeaderDecoded(rotatedDecoder, mockInfo, rotatedSource)
                rotatedNextBmp
            }
            val rotatedBackend = Api28ImageDecoderBackend(
                localLibrary = localLibrary,
                metadataReader = { OriginalImageMetadata(heifMeta = rotatedMeta) },
            )
            val rotatedImgDecoder = AndroidOriginalImageDecoder(localLibrary = localLibrary, platformBackend = rotatedBackend)
            val rotatedHandle = OriginalHandle.CachedFile(rotatedFile.absolutePath)
            val rotatedBase = rotatedImgDecoder.decodeScreenSizedBitmap(rotatedHandle, viewportWidthPx = 1080, viewportHeightPx = 2400)
            assertNotNull(rotatedBase)
            assertEquals(1600, rotatedBase!!.header.displayWidth)
            assertEquals(2400, rotatedBase.header.displayHeight)
            val rotatedSession = rotatedImgDecoder.openRegionSession(rotatedHandle, rotatedBase.header)
            assertNotNull("90-degree rotated 2400x1600 HEIC (14.65 MiB) must allow region session", rotatedSession)
            rotatedNextBmp = rotatedTileBmp
            val rotatedTile = rotatedSession!!.decodeTile(
                VisibleRegionTilePlan(leftPx = 100, topPx = 200, rightPx = 1200, bottomPx = 1800, sampleSize = 1),
            )
            assertEquals(rotatedTileBmp, rotatedTile)
            verify(exactly = 1) { rotatedDecoder.setCrop(any()) }
            rotatedSession.close()
        } finally {
            unmockkStatic(ImageDecoder::class)
        }
    }

    private fun isoBox(type: String, payload: ByteArray): ByteArray {
        require(type.length == 4)
        val total = 8 + payload.size
        return ByteArrayOutputStream(total).apply {
            write((total ushr 24) and 0xFF)
            write((total ushr 16) and 0xFF)
            write((total ushr 8) and 0xFF)
            write(total and 0xFF)
            write(type.toByteArray(Charsets.US_ASCII))
            write(payload)
        }.toByteArray()
    }

    private fun u32be(v: Int): ByteArray = byteArrayOf(
        ((v ushr 24) and 0xFF).toByte(),
        ((v ushr 16) and 0xFF).toByte(),
        ((v ushr 8) and 0xFF).toByte(),
        (v and 0xFF).toByte(),
    )

    private fun u16be(v: Int): ByteArray = byteArrayOf(
        ((v ushr 8) and 0xFF).toByte(),
        (v and 0xFF).toByte(),
    )

    private fun buildSyntheticHeicBytes(
        rawWidth: Int,
        rawHeight: Int,
        irotAngle: Int? = null,
        imirAxis: Int? = null,
        imirBeforeIrot: Boolean = false,
        majorBrand: String = "heic",
        compatibleBrands: String = "heicmif1",
        clapDims: Pair<Int, Int>? = null,
        includePrimaryIspe: Boolean = true,
    ): ByteArray {
        val ftypPayload = ByteArrayOutputStream().apply {
            write(majorBrand.toByteArray(Charsets.US_ASCII))
            write(u32be(0))
            write(compatibleBrands.toByteArray(Charsets.US_ASCII))
        }.toByteArray()

        // pitm v0: primary item_id = 1
        val pitmPayload = ByteArray(6).apply {
            this[4] = 0
            this[5] = 1
        }

        fun makeIspe(w: Int, h: Int): ByteArray {
            val payload = ByteArray(12)
            u32be(w).copyInto(payload, 4)
            u32be(h).copyInto(payload, 8)
            return isoBox("ispe", payload)
        }

        fun makeClap(w: Int, h: Int): ByteArray {
            val payload = ByteArray(32)
            u32be(w).copyInto(payload, 0)
            u32be(1).copyInto(payload, 4)
            u32be(h).copyInto(payload, 8)
            u32be(1).copyInto(payload, 12)
            return isoBox("clap", payload)
        }

        // ipco: [1] distractor thumb 320x240, followed by optional primary ispe / clap / irot / imir
        val ipcoOut = ByteArrayOutputStream()
        ipcoOut.write(makeIspe(320, 240))
        var nextPropIdx = 2
        val primaryProps = mutableListOf<Int>()
        if (includePrimaryIspe) {
            ipcoOut.write(makeIspe(rawWidth, rawHeight))
            primaryProps += nextPropIdx++
        }
        if (clapDims != null) {
            ipcoOut.write(makeClap(clapDims.first, clapDims.second))
            primaryProps += (0x80 or nextPropIdx++)
        }
        if (imirBeforeIrot) {
            if (imirAxis != null) {
                ipcoOut.write(isoBox("imir", byteArrayOf((imirAxis and 0x01).toByte())))
                primaryProps += (0x80 or nextPropIdx++)
            }
            if (irotAngle != null) {
                ipcoOut.write(isoBox("irot", byteArrayOf((irotAngle and 0x03).toByte())))
                primaryProps += (0x80 or nextPropIdx++)
            }
        } else {
            if (irotAngle != null) {
                ipcoOut.write(isoBox("irot", byteArrayOf((irotAngle and 0x03).toByte())))
                primaryProps += (0x80 or nextPropIdx++)
            }
            if (imirAxis != null) {
                ipcoOut.write(isoBox("imir", byteArrayOf((imirAxis and 0x01).toByte())))
                primaryProps += (0x80 or nextPropIdx++)
            }
        }
        val ipcoBody = ipcoOut.toByteArray()

        val ipmaPayload = ByteArrayOutputStream().apply {
            write(u32be(0)) // v0, flags=0
            write(u32be(2)) // entry_count=2
            // item 2 -> [1] (distractor thumbnail)
            write(u16be(2))
            write(1)
            write(1)
            // item 1 (pitm) -> primaryProps
            write(u16be(1))
            write(primaryProps.size)
            primaryProps.forEach { write(it) }
        }.toByteArray()

        val iprpBody = ByteArrayOutputStream().apply {
            write(isoBox("ipco", ipcoBody))
            write(isoBox("ipma", ipmaPayload))
        }.toByteArray()

        val metaBody = ByteArrayOutputStream().apply {
            write(ByteArray(4)) // meta FullBox version+flags
            write(isoBox("pitm", pitmPayload))
            write(isoBox("iprp", iprpBody))
        }.toByteArray()

        return ByteArrayOutputStream().apply {
            write(isoBox("ftyp", ftypPayload))
            write(isoBox("meta", metaBody))
        }.toByteArray()
    }

    @Test
    fun android16CrabbyAvifMirrorAvoidsDoubleFlipWhileHeicAppliesMirrorOnce() {
        // 1. Embedded genuine libheif-encoded 64x64 HEIC and AVIF imir probes must parse validly
        val realHeicProbeMeta = HEIC_IMIR_SELF_PROBE_BYTES.inputStream().use(::parseHeifContainerMeta)!!
        assertEquals(IsoBmffImageBrand.HEIF, realHeicProbeMeta.containerBrand)
        assertEquals(64, realHeicProbeMeta.rawWidth)
        assertEquals(64, realHeicProbeMeta.rawHeight)
        assertTrue(realHeicProbeMeta.hasImir)
        assertFalse(realHeicProbeMeta.hasIrot)
        assertEquals(ExifOrientation.FLIP_HORIZONTAL, realHeicProbeMeta.containerOrientation)

        val realAvifProbeMeta = AVIF_IMIR_SELF_PROBE_BYTES.inputStream().use(::parseHeifContainerMeta)!!
        assertEquals(IsoBmffImageBrand.AVIF, realAvifProbeMeta.containerBrand)
        assertEquals(64, realAvifProbeMeta.rawWidth)
        assertEquals(64, realAvifProbeMeta.rawHeight)
        assertTrue(realAvifProbeMeta.hasImir)
        assertFalse(realAvifProbeMeta.hasIrot)
        assertEquals(ExifOrientation.FLIP_HORIZONTAL, realAvifProbeMeta.containerOrientation)

        // 2. Pixel inspector distinguishes mirrored (blue left / red right) vs unmirrored (red left / blue right)
        val argbRed = (0xFF shl 24) or (254 shl 16)
        val argbBlue = (0xFF shl 24) or 254
        val argbGray = (0xFF shl 24) or (128 shl 16) or (128 shl 8) or 128
        assertEquals(
            PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS,
            classifyImirProbePixels(leftArgb = argbBlue, rightArgb = argbRed),
        )
        assertEquals(
            PlatformIsoBmffDecoderCapability.IROT_ONLY,
            classifyImirProbePixels(leftArgb = argbRed, rightArgb = argbBlue),
        )
        assertNull(classifyImirProbePixels(leftArgb = argbGray, rightArgb = argbGray))

        fun mockProbeBitmap(w: Int, h: Int, leftPixel: Int, rightPixel: Int): Bitmap {
            val bmp = mockk<Bitmap>(relaxed = true)
            every { bmp.width } returns w
            every { bmp.height } returns h
            every { bmp.getPixel(w / 4, h / 2) } returns leftPixel
            every { bmp.getPixel((w * 3) / 4, h / 2) } returns rightPixel
            return bmp
        }
        val mirroredProbeBmp = mockProbeBitmap(64, 64, argbBlue, argbRed)
        val unmirroredProbeBmp = mockProbeBitmap(64, 64, argbRed, argbBlue)
        assertEquals(PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS, inspectImirProbeBitmap(mirroredProbeBmp))
        assertEquals(PlatformIsoBmffDecoderCapability.IROT_ONLY, inspectImirProbeBitmap(unmirroredProbeBmp))

        // 3. SDK fallback in JVM / probe-null environments: API 36+ CrabbyAvif enables BOTH HEIC & AVIF imir!
        assertEquals(
            PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS,
            fallbackIsoBmffDecoderCapability(brand = IsoBmffImageBrand.HEIF, sdkInt = 36),
        )
        assertEquals(
            PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS,
            fallbackIsoBmffDecoderCapability(brand = IsoBmffImageBrand.AVIF, sdkInt = 36),
        )
        assertEquals(
            PlatformIsoBmffDecoderCapability.IROT_ONLY,
            fallbackIsoBmffDecoderCapability(brand = IsoBmffImageBrand.HEIF, sdkInt = 35),
        )
        assertEquals(
            PlatformIsoBmffDecoderCapability.IROT_ONLY,
            fallbackIsoBmffDecoderCapability(brand = IsoBmffImageBrand.AVIF, sdkInt = 35),
        )

        DefaultPlatformIsoBmffCapabilityCache.clearForTest()
        assertEquals(
            PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS,
            resolveIsoBmffDecoderCapability(brand = IsoBmffImageBrand.HEIF, sdkInt = 36),
        )
        assertEquals(
            PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS,
            resolveIsoBmffDecoderCapability(brand = IsoBmffImageBrand.AVIF, sdkInt = 36),
        )
        assertEquals(
            PlatformIsoBmffDecoderCapability.IROT_ONLY,
            resolveIsoBmffDecoderCapability(brand = IsoBmffImageBrand.HEIF, sdkInt = 35),
        )

        // 4. Runtime cache probes at most once per brand, honors probe result over SDK guesses, and falls back on null/error
        val probeInvocations = AtomicInteger(0)
        val capturedProbeBytes = AtomicReference<ByteArray>()
        val probeCacheFull = PlatformIsoBmffCapabilityCache { _, bytes ->
            probeInvocations.incrementAndGet()
            capturedProbeBytes.set(bytes)
            PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS
        }
        assertEquals(PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS, probeCacheFull.resolve(IsoBmffImageBrand.HEIF, sdkInt = 34))
        assertEquals(PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS, probeCacheFull.resolve(IsoBmffImageBrand.HEIF, sdkInt = 34))
        assertEquals("Runtime probe must execute once per process key and cache result", 1, probeInvocations.get())
        assertTrue(HEIC_IMIR_SELF_PROBE_BYTES.contentEquals(capturedProbeBytes.get()))

        val probeCacheIrotOnlyOnApi36 = PlatformIsoBmffCapabilityCache { _, _ ->
            PlatformIsoBmffDecoderCapability.IROT_ONLY
        }
        assertEquals(
            "OEM API 36 HEIC ignoring imir must be overridden by runtime probe",
            PlatformIsoBmffDecoderCapability.IROT_ONLY,
            probeCacheIrotOnlyOnApi36.resolve(IsoBmffImageBrand.HEIF, sdkInt = 36),
        )

        val throwingCache = PlatformIsoBmffCapabilityCache { _, _ -> error("decoder unavailable") }
        assertEquals(PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS, throwingCache.resolve(IsoBmffImageBrand.HEIF, sdkInt = 36))
        assertEquals(PlatformIsoBmffDecoderCapability.IROT_ONLY, throwingCache.resolve(IsoBmffImageBrand.HEIF, sdkInt = 35))

        // 5. Direct probeIsoBmffImirWithImageDecoder passes genuine bytes to ImageDecoder.createSource(ByteBuffer) and recycles bitmap
        mockkStatic(ImageDecoder::class)
        try {
            val byteBufferSlot = slot<ByteBuffer>()
            val probeSource = mockk<ImageDecoder.Source>()
            val probeListenerSlot = slot<ImageDecoder.OnHeaderDecodedListener>()
            val probeDecoder = mockk<ImageDecoder>(relaxed = true)
            val probeInfo = mockk<ImageDecoder.ImageInfo>()
            every { ImageDecoder.createSource(capture(byteBufferSlot)) } returns probeSource
            var probeReturnBitmap = mirroredProbeBmp
            every { ImageDecoder.decodeBitmap(probeSource, capture(probeListenerSlot)) } answers {
                probeListenerSlot.captured.onHeaderDecoded(probeDecoder, probeInfo, probeSource)
                probeReturnBitmap
            }

            assertEquals(
                PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS,
                probeIsoBmffImirWithImageDecoder(IsoBmffImageBrand.HEIF),
            )
            val capturedHeic = ByteArray(byteBufferSlot.captured.remaining()).also { byteBufferSlot.captured.duplicate().get(it) }
            assertTrue(HEIC_IMIR_SELF_PROBE_BYTES.contentEquals(capturedHeic))
            verify(exactly = 1) { mirroredProbeBmp.recycle() }

            probeReturnBitmap = unmirroredProbeBmp
            assertEquals(
                PlatformIsoBmffDecoderCapability.IROT_ONLY,
                probeIsoBmffImirWithImageDecoder(IsoBmffImageBrand.AVIF),
            )
            val capturedAvif = ByteArray(byteBufferSlot.captured.remaining()).also { byteBufferSlot.captured.duplicate().get(it) }
            assertTrue(AVIF_IMIR_SELF_PROBE_BYTES.contentEquals(capturedAvif))
            verify(exactly = 1) { unmirroredProbeBmp.recycle() }
        } finally {
            unmockkStatic(ImageDecoder::class)
        }

        // 6. Real encoded HEIC & AVIF probe files + synthetic irot/imir vectors across base and tile without double-flip
        val uprightW = 12
        val uprightH = 8
        val uprightPixels = IntArray(uprightW * uprightH) { idx ->
            val dx = idx % uprightW
            val dy = idx / uprightW
            (0xFF shl 24) or ((dx + 1) shl 16) or ((dy + 1) shl 8) or (idx + 31)
        }
        val upright = PixelGrid(uprightW, uprightH, uprightPixels)
        val subLeft = 2
        val subTop = 1
        val subRight = 10
        val subBottom = 7
        val expectedSub = upright.crop(subLeft, subTop, subRight, subBottom)

        data class MirrorCase(
            val name: String,
            val expected: ExifOrientation,
            val irotAngle: Int?,
            val imirAxis: Int?,
            val irotApplied: ExifOrientation,
        )

        val mirrorCases = listOf(
            MirrorCase("flip_h", ExifOrientation.FLIP_HORIZONTAL, irotAngle = null, imirAxis = 1, irotApplied = ExifOrientation.NORMAL),
            MirrorCase("flip_v", ExifOrientation.FLIP_VERTICAL, irotAngle = null, imirAxis = 0, irotApplied = ExifOrientation.NORMAL),
            MirrorCase("transpose", ExifOrientation.TRANSPOSE, irotAngle = 3, imirAxis = 1, irotApplied = ExifOrientation.ROTATE_90),
            MirrorCase("transverse", ExifOrientation.TRANSVERSE, irotAngle = 1, imirAxis = 1, irotApplied = ExifOrientation.ROTATE_270),
            MirrorCase("rot180", ExifOrientation.ROTATE_180, irotAngle = 2, imirAxis = null, irotApplied = ExifOrientation.ROTATE_180),
        )

        val localLibrary = mockk<LocalLibraryPort>(relaxed = true)
        val mockSource = mockk<ImageDecoder.Source>()
        val mockDecoder = mockk<ImageDecoder>(relaxed = true)
        val mockInfo = mockk<ImageDecoder.ImageInfo>()
        val mockSize = mockk<Size>()
        val currentSize = AtomicReference(0 to 0)
        val currentMime = AtomicReference("image/avif")
        every { mockSize.width } answers { currentSize.get().first }
        every { mockSize.height } answers { currentSize.get().second }
        every { mockInfo.size } returns mockSize
        every { mockInfo.mimeType } answers { currentMime.get() }

        mockkStatic(ImageDecoder::class)
        try {
            every { ImageDecoder.createSource(any<File>()) } returns mockSource

            // Verify genuine encoded 64x64 HEIC_IMIR_SELF_PROBE_BYTES & AVIF_IMIR_SELF_PROBE_BYTES bytes on disk
            // for both CrabbyAvif (applies imir) and SkHeifCodec (ignores imir) modes with single cached probe
            val probeUpright64 = PixelGrid(
                64,
                64,
                IntArray(64 * 64) { idx -> if ((idx % 64) < 32) argbBlue else argbRed },
            )
            val sub64Expected = probeUpright64.crop(8, 8, 56, 56)
            for ((brandName, rawBytes, mime) in listOf(
                Triple("real_heic", HEIC_IMIR_SELF_PROBE_BYTES, "image/heic"),
                Triple("real_avif", AVIF_IMIR_SELF_PROBE_BYTES, "image/avif"),
            )) {
                val parsedReal = rawBytes.inputStream().use(::parseHeifContainerMeta)!!
                val rawSensor64 = buildRawSensorGridForDisplay(probeUpright64, ExifOrientation.FLIP_HORIZONTAL)
                val realFile = tmp.newFile("${brandName}_imir.bin").apply { writeBytes(rawBytes) }

                for (platformHonorsImir in listOf(true, false)) {
                    val modeProbeCount = AtomicInteger(0)
                    val detectedCap = if (platformHonorsImir) {
                        PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS
                    } else {
                        PlatformIsoBmffDecoderCapability.IROT_ONLY
                    }
                    val modeCache = PlatformIsoBmffCapabilityCache { _, _ ->
                        modeProbeCount.incrementAndGet()
                        detectedCap
                    }
                    val aosp64 = if (platformHonorsImir) probeUpright64 else rawSensor64
                    currentSize.set(64 to 64)
                    currentMime.set(mime)
                    var inOnHeaderDecoded = false
                    var probedInsideCallback = false
                    val capturedResidual = AtomicReference<ExifOrientation>()
                    var capturedCrop: IntArray? = null
                    val listenerSlot = slot<ImageDecoder.OnHeaderDecodedListener>()
                    every { ImageDecoder.decodeBitmap(mockSource, capture(listenerSlot)) } answers {
                        inOnHeaderDecoded = true
                        listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, mockSource)
                        inOnHeaderDecoded = false
                        mockk<Bitmap>(relaxed = true)
                    }
                    val resolvingCache: (IsoBmffImageBrand, Int) -> PlatformIsoBmffDecoderCapability = { br, sdk ->
                        if (inOnHeaderDecoded) probedInsideCallback = true
                        modeCache.resolve(br, sdk)
                    }
                    val backend = Api28ImageDecoderBackend(
                        localLibrary = localLibrary,
                        rectFactory = { l, t, r, b ->
                            capturedCrop = intArrayOf(l, t, r, b)
                            mockk<Rect>()
                        },
                        metadataReader = { OriginalImageMetadata(heifMeta = parsedReal, exifOrientation = ExifOrientation.NORMAL) },
                        bitmapTransformer = { bmp, orient ->
                            capturedResidual.set(orient)
                            bmp
                        },
                        sdkInt = 36,
                        capabilityResolver = resolvingCache,
                    )
                    val decoder = AndroidOriginalImageDecoder(localLibrary = localLibrary, platformBackend = backend)
                    val handle = OriginalHandle.CachedFile(realFile.absolutePath)

                    val base = decoder.decodeScreenSizedBitmap(handle, 1080, 2400)!!
                    assertFalse("Self-probe must run before onHeaderDecoded, never recursively inside it", probedInsideCallback)
                    val expectedResidual = if (platformHonorsImir) ExifOrientation.NORMAL else ExifOrientation.FLIP_HORIZONTAL
                    assertEquals("$brandName honorsImir=$platformHonorsImir base residual", expectedResidual, capturedResidual.get())
                    val baseFinal = applyRecordedMatrixToGrid(aosp64, capturedResidual.get())
                    assertTrue(
                        "$brandName honorsImir=$platformHonorsImir base pixels must have blue-left / red-right",
                        probeUpright64.pixels.contentEquals(baseFinal.pixels),
                    )

                    val session = decoder.openRegionSession(handle, base.header)!!
                    assertNotNull(session.decodeTile(VisibleRegionTilePlan(8, 8, 56, 56, 1)))
                    assertFalse("Self-probe must never run inside tile onHeaderDecoded", probedInsideCallback)
                    assertEquals("$brandName honorsImir=$platformHonorsImir tile residual", expectedResidual, capturedResidual.get())
                    val crop = capturedCrop!!
                    val tileFinal = applyRecordedMatrixToGrid(aosp64.crop(crop[0], crop[1], crop[2], crop[3]), capturedResidual.get())
                    assertTrue(
                        "$brandName honorsImir=$platformHonorsImir tile pixels must match upright sub-rect",
                        sub64Expected.pixels.contentEquals(tileFinal.pixels),
                    )
                    session.close()
                    assertEquals("Process cache must probe exactly once across base and tile", 1, modeProbeCount.get())
                }
            }

            fun verifyContainerPath(
                label: String,
                isAvif: Boolean,
                sdkInt: Int,
                caseSpec: MirrorCase,
                platformApplied: ExifOrientation,
                expectResidualNormal: Boolean,
                probedCapability: PlatformIsoBmffDecoderCapability? = null,
            ) {
                val rawW = if (caseSpec.expected.swapsAxes) uprightH else uprightW
                val rawH = if (caseSpec.expected.swapsAxes) uprightW else uprightH
                val bytes = buildSyntheticHeicBytes(
                    rawWidth = rawW,
                    rawHeight = rawH,
                    irotAngle = caseSpec.irotAngle,
                    imirAxis = caseSpec.imirAxis,
                    majorBrand = if (isAvif) "avif" else "heic",
                    compatibleBrands = if (isAvif) "avifmif1" else "heicmif1",
                )
                val parsed = bytes.inputStream().use(::parseHeifContainerMeta)!!
                assertEquals(if (isAvif) IsoBmffImageBrand.AVIF else IsoBmffImageBrand.HEIF, parsed.containerBrand)

                val file = tmp.newFile("$label.img").apply { writeBytes(bytes) }
                val rawSensor = buildRawSensorGridForDisplay(upright, caseSpec.expected)
                val aospOutput = applyRecordedMatrixToGrid(rawSensor, platformApplied)
                currentSize.set(aospOutput.width to aospOutput.height)
                currentMime.set(if (isAvif) "image/avif" else "image/heic")

                val capturedResidual = AtomicReference<ExifOrientation>()
                var capturedCrop: IntArray? = null
                val listenerSlot = slot<ImageDecoder.OnHeaderDecodedListener>()
                every { ImageDecoder.decodeBitmap(mockSource, capture(listenerSlot)) } answers {
                    listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, mockSource)
                    mockk<Bitmap>(relaxed = true)
                }

                val testCache = PlatformIsoBmffCapabilityCache { _, _ -> probedCapability }
                val backend = Api28ImageDecoderBackend(
                    localLibrary = localLibrary,
                    rectFactory = { l, t, r, b ->
                        capturedCrop = intArrayOf(l, t, r, b)
                        mockk<Rect>()
                    },
                    metadataReader = { OriginalImageMetadata(heifMeta = parsed, exifOrientation = ExifOrientation.TRANSVERSE) },
                    bitmapTransformer = { bmp, orient ->
                        capturedResidual.set(orient)
                        bmp
                    },
                    sdkInt = sdkInt,
                    capabilityResolver = testCache::resolve,
                )
                val decoder = AndroidOriginalImageDecoder(localLibrary = localLibrary, platformBackend = backend)
                val handle = OriginalHandle.CachedFile(file.absolutePath)

                val base = decoder.decodeScreenSizedBitmap(handle, 1080, 2400)!!
                if (expectResidualNormal) {
                    assertEquals("$label base must not apply extra transform", ExifOrientation.NORMAL, capturedResidual.get())
                }
                val baseFinal = applyRecordedMatrixToGrid(aospOutput, capturedResidual.get())
                assertTrue(
                    "$label base pixels must match upright grid (residual=${capturedResidual.get()})",
                    upright.pixels.contentEquals(baseFinal.pixels),
                )

                val session = decoder.openRegionSession(handle, base.header)!!
                assertNotNull(session.decodeTile(VisibleRegionTilePlan(subLeft, subTop, subRight, subBottom, 1)))
                if (expectResidualNormal) {
                    assertEquals("$label tile must not double-flip", ExifOrientation.NORMAL, capturedResidual.get())
                }
                val crop = capturedCrop!!
                val cropped = aospOutput.crop(crop[0], crop[1], crop[2], crop[3])
                val tileFinal = applyRecordedMatrixToGrid(cropped, capturedResidual.get())
                assertTrue(
                    "$label tile pixels must match upright sub-rect (residual=${capturedResidual.get()})",
                    expectedSub.pixels.contentEquals(tileFinal.pixels),
                )
                session.close()
            }

            for (mc in mirrorCases) {
                // Android 16 (API 36) CrabbyAvif applies both irot + imir for HEIC and AVIF -> residual MUST be NORMAL
                verifyContainerPath(
                    label = "api36_avif_crabby_${mc.name}",
                    isAvif = true,
                    sdkInt = 36,
                    caseSpec = mc,
                    platformApplied = mc.expected,
                    expectResidualNormal = true,
                    probedCapability = PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS,
                )
                verifyContainerPath(
                    label = "api36_heic_crabby_${mc.name}",
                    isAvif = false,
                    sdkInt = 36,
                    caseSpec = mc,
                    platformApplied = mc.expected,
                    expectResidualNormal = true,
                    probedCapability = PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS,
                )
                // Android 16 (API 36) fallback (probe null) must ALSO treat HEIC as FULL_CONTAINER_TRANSFORMS
                verifyContainerPath(
                    label = "api36_heic_fallback_${mc.name}",
                    isAvif = false,
                    sdkInt = 36,
                    caseSpec = mc,
                    platformApplied = mc.expected,
                    expectResidualNormal = true,
                    probedCapability = null,
                )
                // Runtime probe overriding to IROT_ONLY (e.g. API 34/35 SkHeifCodec or OEM without imir)
                verifyContainerPath(
                    label = "api36_heic_probed_irot_${mc.name}",
                    isAvif = false,
                    sdkInt = 36,
                    caseSpec = mc,
                    platformApplied = mc.irotApplied,
                    expectResidualNormal = false,
                    probedCapability = PlatformIsoBmffDecoderCapability.IROT_ONLY,
                )
                verifyContainerPath(
                    label = "api34_avif_${mc.name}",
                    isAvif = true,
                    sdkInt = 34,
                    caseSpec = mc,
                    platformApplied = mc.irotApplied,
                    expectResidualNormal = false,
                    probedCapability = null,
                )
            }

            // 7. Non-MIAF order (ipma applies imir BEFORE 90/270 irot) when decoder applies irot-then-imir (appliesImir=true):
            //    platformApplied != fileTarget, and residual algebraic compensation produces exact upright pixels for base and tile.
            data class NonMiafVector(
                val label: String,
                val irotAngle: Int,
                val imirAxis: Int,
                val expectedTarget: ExifOrientation,
                val expectedPlatformApplied: ExifOrientation,
                val expectedResidual: ExifOrientation,
            )

            val nonMiafVectors = listOf(
                NonMiafVector(
                    label = "non_miaf_imir1_then_irot3",
                    irotAngle = 3,
                    imirAxis = 1,
                    expectedTarget = ExifOrientation.TRANSVERSE,
                    expectedPlatformApplied = ExifOrientation.TRANSPOSE,
                    expectedResidual = ExifOrientation.ROTATE_180,
                ),
                NonMiafVector(
                    label = "non_miaf_imir0_then_irot3",
                    irotAngle = 3,
                    imirAxis = 0,
                    expectedTarget = ExifOrientation.TRANSPOSE,
                    expectedPlatformApplied = ExifOrientation.TRANSVERSE,
                    expectedResidual = ExifOrientation.ROTATE_180,
                ),
                NonMiafVector(
                    label = "non_miaf_imir1_then_irot1",
                    irotAngle = 1,
                    imirAxis = 1,
                    expectedTarget = ExifOrientation.TRANSPOSE,
                    expectedPlatformApplied = ExifOrientation.TRANSVERSE,
                    expectedResidual = ExifOrientation.ROTATE_180,
                ),
            )
            for (vec in nonMiafVectors) {
                val heicBytes = buildSyntheticHeicBytes(
                    rawWidth = uprightH,
                    rawHeight = uprightW,
                    irotAngle = vec.irotAngle,
                    imirAxis = vec.imirAxis,
                    imirBeforeIrot = true,
                )
                val parsed = heicBytes.inputStream().use(::parseHeifContainerMeta)!!
                assertEquals(vec.expectedTarget, parsed.containerOrientation)
                assertEquals(vec.expectedPlatformApplied, parsed.platformIrotThenImirOrientation)
                assertNotEquals(parsed.platformIrotThenImirOrientation, parsed.containerOrientation)

                val planDirect = resolveOriginalOrientationPlan(
                    mimeType = "image/heic",
                    heifMeta = parsed,
                    exifOrientation = ExifOrientation.NORMAL,
                    decoderIsImageDecoder = true,
                    decoderReportedWidth = uprightW,
                    decoderReportedHeight = uprightH,
                    sdkInt = 36,
                    isoBmffCapability = PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS,
                )
                assertEquals(vec.expectedTarget, planDirect.targetOrientation)
                assertEquals(vec.expectedPlatformApplied, planDirect.decoderAppliedOrientation)
                assertEquals(vec.expectedResidual, planDirect.residualOrientation)

                val rawSensor = buildRawSensorGridForDisplay(upright, vec.expectedTarget)
                val aospOutput = applyRecordedMatrixToGrid(rawSensor, vec.expectedPlatformApplied)
                currentSize.set(aospOutput.width to aospOutput.height)
                currentMime.set("image/heic")

                val file = tmp.newFile("${vec.label}.heic").apply { writeBytes(heicBytes) }
                val capturedResidual = AtomicReference<ExifOrientation>()
                var capturedCrop: IntArray? = null
                val listenerSlot = slot<ImageDecoder.OnHeaderDecodedListener>()
                every { ImageDecoder.decodeBitmap(mockSource, capture(listenerSlot)) } answers {
                    listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, mockSource)
                    mockk<Bitmap>(relaxed = true)
                }
                val nonMiafCache = PlatformIsoBmffCapabilityCache { _, _ ->
                    PlatformIsoBmffDecoderCapability.FULL_CONTAINER_TRANSFORMS
                }
                val backend = Api28ImageDecoderBackend(
                    localLibrary = localLibrary,
                    rectFactory = { l, t, r, b ->
                        capturedCrop = intArrayOf(l, t, r, b)
                        mockk<Rect>()
                    },
                    metadataReader = { OriginalImageMetadata(heifMeta = parsed, exifOrientation = ExifOrientation.NORMAL) },
                    bitmapTransformer = { bmp, orient ->
                        capturedResidual.set(orient)
                        bmp
                    },
                    sdkInt = 36,
                    capabilityResolver = nonMiafCache::resolve,
                )
                val decoder = AndroidOriginalImageDecoder(localLibrary = localLibrary, platformBackend = backend)
                val handle = OriginalHandle.CachedFile(file.absolutePath)

                val base = decoder.decodeScreenSizedBitmap(handle, 1080, 2400)!!
                assertEquals(vec.expectedResidual, capturedResidual.get())
                val baseFinal = applyRecordedMatrixToGrid(aospOutput, capturedResidual.get())
                assertTrue(
                    "${vec.label} base pixels must match upright grid with residual=${vec.expectedResidual}",
                    upright.pixels.contentEquals(baseFinal.pixels),
                )

                val session = decoder.openRegionSession(handle, base.header)!!
                assertNotNull(session.decodeTile(VisibleRegionTilePlan(subLeft, subTop, subRight, subBottom, 1)))
                assertEquals(vec.expectedResidual, capturedResidual.get())
                val crop = capturedCrop!!
                val tileFinal = applyRecordedMatrixToGrid(
                    aospOutput.crop(crop[0], crop[1], crop[2], crop[3]),
                    capturedResidual.get(),
                )
                assertTrue(
                    "${vec.label} tile pixels must match upright sub-rect with residual=${vec.expectedResidual}",
                    expectedSub.pixels.contentEquals(tileFinal.pixels),
                )
                session.close()
            }
        } finally {
            unmockkStatic(ImageDecoder::class)
        }
    }

    @Test
    fun syntheticHeicBytesCoverAllEightOrientationsForBaseAndTileWithoutDoubleFlip() {
        val uprightW = 12
        val uprightH = 8
        val uprightPixels = IntArray(uprightW * uprightH) { idx ->
            val dx = idx % uprightW
            val dy = idx / uprightW
            (0xFF shl 24) or ((dx + 1) shl 16) or ((dy + 1) shl 8) or (idx + 23)
        }
        val upright = PixelGrid(uprightW, uprightH, uprightPixels)
        val subLeft = 2
        val subTop = 1
        val subRight = 10
        val subBottom = 7
        val expectedSub = upright.crop(subLeft, subTop, subRight, subBottom)

        data class HeicContainerVector(
            val name: String,
            val expected: ExifOrientation,
            val irotAngle: Int?,
            val imirAxis: Int?,
            val imirBeforeIrot: Boolean = false,
            val expectedAospApplied: ExifOrientation,
            val conflictingExif: ExifOrientation = ExifOrientation.TRANSVERSE,
        )

        val containerVectors = listOf(
            HeicContainerVector("container_normal", ExifOrientation.NORMAL, irotAngle = 0, imirAxis = null, expectedAospApplied = ExifOrientation.NORMAL),
            HeicContainerVector("container_flip_h", ExifOrientation.FLIP_HORIZONTAL, irotAngle = null, imirAxis = 1, expectedAospApplied = ExifOrientation.NORMAL),
            HeicContainerVector("container_rot180", ExifOrientation.ROTATE_180, irotAngle = 2, imirAxis = null, expectedAospApplied = ExifOrientation.ROTATE_180),
            HeicContainerVector("container_flip_v", ExifOrientation.FLIP_VERTICAL, irotAngle = null, imirAxis = 0, expectedAospApplied = ExifOrientation.NORMAL),
            HeicContainerVector("container_transpose_irot3_imir1", ExifOrientation.TRANSPOSE, irotAngle = 3, imirAxis = 1, imirBeforeIrot = false, expectedAospApplied = ExifOrientation.ROTATE_90),
            HeicContainerVector("container_rot90_irot3", ExifOrientation.ROTATE_90, irotAngle = 3, imirAxis = null, expectedAospApplied = ExifOrientation.ROTATE_90),
            HeicContainerVector("container_transverse_irot1_imir1", ExifOrientation.TRANSVERSE, irotAngle = 1, imirAxis = 1, imirBeforeIrot = false, expectedAospApplied = ExifOrientation.ROTATE_270),
            HeicContainerVector("container_rot270_irot1", ExifOrientation.ROTATE_270, irotAngle = 1, imirAxis = null, expectedAospApplied = ExifOrientation.ROTATE_270),
            HeicContainerVector("container_imir1_then_irot3_reverse_order", ExifOrientation.TRANSVERSE, irotAngle = 3, imirAxis = 1, imirBeforeIrot = true, expectedAospApplied = ExifOrientation.ROTATE_90),
            HeicContainerVector("container_imir0_then_irot3_transpose", ExifOrientation.TRANSPOSE, irotAngle = 3, imirAxis = 0, imirBeforeIrot = true, expectedAospApplied = ExifOrientation.ROTATE_90),
        )

        val localLibrary = mockk<LocalLibraryPort>(relaxed = true)
        val mockSource = mockk<ImageDecoder.Source>()
        val mockDecoder = mockk<ImageDecoder>(relaxed = true)
        val mockInfo = mockk<ImageDecoder.ImageInfo>()
        val mockSize = mockk<Size>()
        val currentSize = AtomicReference(0 to 0)
        every { mockSize.width } answers { currentSize.get().first }
        every { mockSize.height } answers { currentSize.get().second }
        every { mockInfo.size } returns mockSize
        every { mockInfo.mimeType } returns "image/heic"

        mockkStatic(ImageDecoder::class)
        try {
            every { ImageDecoder.createSource(any<File>()) } returns mockSource

            fun verifyFullDecodeRoundTrip(
                label: String,
                heicBytes: ByteArray,
                exifFallback: ExifOrientation,
                targetOrientation: ExifOrientation,
                aospApplied: ExifOrientation,
            ) {
                val heicFile = tmp.newFile("$label.heic").apply { writeBytes(heicBytes) }
                val parsedMeta = heicBytes.inputStream().use(::parseHeifContainerMeta)
                assertNotNull("$label must parse as ISO BMFF HEIC", parsedMeta)
                assertTrue("$label isHeifContainer", parsedMeta!!.isHeifContainer)

                val rawSensor = buildRawSensorGridForDisplay(upright, targetOrientation)
                assertEquals("$label rawWidth from ispe", rawSensor.width, parsedMeta.rawWidth)
                assertEquals("$label rawHeight from ispe", rawSensor.height, parsedMeta.rawHeight)

                // Simulate Android 14/16 AOSP HEIC decoder output (applies aospApplied, drops mirror & EXIF)
                val aospOutputGrid = applyRecordedMatrixToGrid(rawSensor, aospApplied)
                currentSize.set(aospOutputGrid.width to aospOutputGrid.height)

                val metadata = OriginalImageMetadata(
                    heifMeta = parsedMeta,
                    exifOrientation = exifFallback,
                )
                val capturedResidual = AtomicReference<ExifOrientation>()
                var capturedCropCoords: IntArray? = null
                var capturedTargetW = 0
                var capturedTargetH = 0
                every { mockDecoder.setTargetSize(any(), any()) } answers {
                    capturedTargetW = firstArg()
                    capturedTargetH = secondArg()
                }
                every { mockDecoder.setCrop(any()) } answers {}
                val listenerSlot = slot<ImageDecoder.OnHeaderDecodedListener>()
                every { ImageDecoder.decodeBitmap(mockSource, capture(listenerSlot)) } answers {
                    listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, mockSource)
                    mockk<Bitmap>(relaxed = true)
                }

                val backend = Api28ImageDecoderBackend(
                    localLibrary = localLibrary,
                    rectFactory = { l, t, r, b ->
                        capturedCropCoords = intArrayOf(l, t, r, b)
                        mockk<Rect>()
                    },
                    metadataReader = { metadata },
                    bitmapTransformer = { bmp, orient ->
                        capturedResidual.set(orient)
                        bmp
                    },
                )
                val decoder = AndroidOriginalImageDecoder(
                    localLibrary = localLibrary,
                    platformBackend = backend,
                )

                val base = decoder.decodeScreenSizedBitmap(
                    handle = OriginalHandle.CachedFile(heicFile.absolutePath),
                    viewportWidthPx = 1080,
                    viewportHeightPx = 2400,
                )
                assertNotNull("$label base decode", base)
                assertEquals("$label displayWidth", uprightW, base!!.header.displayWidth)
                assertEquals("$label displayHeight", uprightH, base.header.displayHeight)
                val baseResidualGrid = applyRecordedMatrixToGrid(aospOutputGrid, capturedResidual.get())
                assertEquals("$label base output width", uprightW, baseResidualGrid.width)
                assertEquals("$label base output height", uprightH, baseResidualGrid.height)
                assertTrue(
                    "$label base pixels must match upright grid (aosp=$aospApplied, residual=${capturedResidual.get()})",
                    upright.pixels.contentEquals(baseResidualGrid.pixels),
                )

                val session = decoder.openRegionSession(
                    handle = OriginalHandle.CachedFile(heicFile.absolutePath),
                    knownHeader = base.header,
                )
                assertNotNull("$label region session", session)
                val tilePlan = VisibleRegionTilePlan(
                    leftPx = subLeft,
                    topPx = subTop,
                    rightPx = subRight,
                    bottomPx = subBottom,
                    sampleSize = 1,
                )
                val tile = session!!.decodeTile(tilePlan)
                assertNotNull("$label tile decode", tile)
                assertEquals("$label tile targetW", aospOutputGrid.width, capturedTargetW)
                assertEquals("$label tile targetH", aospOutputGrid.height, capturedTargetH)
                val crop = capturedCropCoords!!
                val croppedAosp = aospOutputGrid.crop(crop[0], crop[1], crop[2], crop[3])
                val tileResidualGrid = applyRecordedMatrixToGrid(croppedAosp, capturedResidual.get())
                assertEquals("$label tile width", expectedSub.width, tileResidualGrid.width)
                assertEquals("$label tile height", expectedSub.height, tileResidualGrid.height)
                assertTrue(
                    "$label tile pixels must match upright sub-rect (aosp=$aospApplied, residual=${capturedResidual.get()})",
                    expectedSub.pixels.contentEquals(tileResidualGrid.pixels),
                )
                session.close()
            }

            // 1. Container irot/imir vectors (plus conflicting EXIF proving container takes precedence)
            for (vec in containerVectors) {
                val rawW = if (vec.expected.swapsAxes) uprightH else uprightW
                val rawH = if (vec.expected.swapsAxes) uprightW else uprightH
                val heicBytes = buildSyntheticHeicBytes(
                    rawWidth = rawW,
                    rawHeight = rawH,
                    irotAngle = vec.irotAngle,
                    imirAxis = vec.imirAxis,
                    imirBeforeIrot = vec.imirBeforeIrot,
                )
                verifyFullDecodeRoundTrip(
                    label = vec.name,
                    heicBytes = heicBytes,
                    exifFallback = vec.conflictingExif,
                    targetOrientation = vec.expected,
                    aospApplied = vec.expectedAospApplied,
                )
            }

            // 2. EXIF-only HEIC (no irot/imir in container) across all 8 states when AOSP drops EXIF
            for (orientation in ExifOrientation.entries) {
                val rawW = if (orientation.swapsAxes) uprightH else uprightW
                val rawH = if (orientation.swapsAxes) uprightW else uprightH
                val heicBytes = buildSyntheticHeicBytes(
                    rawWidth = rawW,
                    rawHeight = rawH,
                    irotAngle = null,
                    imirAxis = null,
                )
                verifyFullDecodeRoundTrip(
                    label = "exif_only_heic_${orientation.name}",
                    heicBytes = heicBytes,
                    exifFallback = orientation,
                    targetOrientation = orientation,
                    aospApplied = ExifOrientation.NORMAL,
                )
            }
        } finally {
            unmockkStatic(ImageDecoder::class)
        }
    }

    @Test
    fun regionSessionCloseDoesNotBlockCallerWhileDecodeIsInFlight() {
        // 1. AndroidRegionDecodeSession: non-blocking close while decodeRegion is blocked, then cleanup on worker exit
        val decodeStarted = CountDownLatch(1)
        val allowDecodeFinish = CountDownLatch(1)
        val mockRegionDecoder = mockk<BitmapRegionDecoder>()
        val mockPfd = mockk<ParcelFileDescriptor>()
        val inFlightBitmap = mockk<Bitmap>(relaxed = true)
        val recycleCount = AtomicInteger(0)
        val pfdCloseCount = AtomicInteger(0)

        every { mockRegionDecoder.decodeRegion(any(), any()) } answers {
            decodeStarted.countDown()
            assertTrue(allowDecodeFinish.await(5, TimeUnit.SECONDS))
            inFlightBitmap
        }
        every { mockRegionDecoder.recycle() } answers { recycleCount.incrementAndGet() }
        every { mockPfd.close() } answers { pfdCloseCount.incrementAndGet() }

        val session = AndroidRegionDecodeSession(
            decoder = mockRegionDecoder,
            header = ImageHeaderInfo(rawWidth = 4000, rawHeight = 3000, orientation = ExifOrientation.FLIP_HORIZONTAL),
            ownedPfd = mockPfd,
            releaseDispatcher = Dispatchers.IO,
        )
        val plan = VisibleRegionTilePlan(leftPx = 0, topPx = 0, rightPx = 500, bottomPx = 500, sampleSize = 1)
        val workerResult = AtomicReference<Bitmap?>(inFlightBitmap)
        val worker = Thread {
            workerResult.set(session.decodeTile(plan))
        }
        worker.start()
        assertTrue("decodeRegion must enter before close", decodeStarted.await(5, TimeUnit.SECONDS))

        val closeStartNs = System.nanoTime()
        session.close()
        val closeElapsedMs = (System.nanoTime() - closeStartNs) / 1_000_000L
        assertTrue("close() must return immediately without waiting on decodeLock (was ${closeElapsedMs}ms)", closeElapsedMs < 200L)
        assertEquals("recycle must not run while decodeRegion is in flight", 0, recycleCount.get())
        assertEquals("pfd close must not run while decodeRegion is in flight", 0, pfdCloseCount.get())

        allowDecodeFinish.countDown()
        worker.join(5_000L)
        assertFalse(worker.isAlive)
        assertNull("in-flight tile canceled by close must return null", workerResult.get())
        verify(exactly = 1) { inFlightBitmap.recycle() }
        assertEquals(1, recycleCount.get())
        assertEquals(1, pfdCloseCount.get())

        // Idle close must also dispatch cleanup onto releaseDispatcher without blocking caller
        val idleDispatched = AtomicInteger(0)
        val idleReleaseLatch = CountDownLatch(1)
        val customDispatcher = object : CoroutineDispatcher() {
            override fun dispatch(context: CoroutineContext, block: Runnable) {
                idleDispatched.incrementAndGet()
                Thread {
                    block.run()
                    idleReleaseLatch.countDown()
                }.start()
            }
        }
        val idleDecoder = mockk<BitmapRegionDecoder>(relaxed = true)
        val idleSession = AndroidRegionDecodeSession(
            decoder = idleDecoder,
            header = ImageHeaderInfo(rawWidth = 1000, rawHeight = 1000),
            releaseDispatcher = customDispatcher,
        )
        idleSession.close()
        assertEquals(1, idleDispatched.get())
        assertTrue(idleReleaseLatch.await(5, TimeUnit.SECONDS))
        verify(exactly = 1) { idleDecoder.recycle() }

        // 2. ImageDecoderRegionDecodeSession: non-blocking close while decodeBitmap is blocked
        val imgStarted = CountDownLatch(1)
        val allowImgFinish = CountDownLatch(1)
        val imgSource = mockk<ImageDecoder.Source>()
        val imgBitmap = mockk<Bitmap>(relaxed = true)
        val imgSession = ImageDecoderRegionDecodeSession(
            source = imgSource,
            header = ImageHeaderInfo(rawWidth = 2000, rawHeight = 1500),
            heifMeta = HeifContainerMeta(
                isHeifContainer = true,
                containerBrand = IsoBmffImageBrand.HEIF,
                rawWidth = 2000,
                rawHeight = 1500,
                encodedWidth = 2000,
                encodedHeight = 1500,
            ),
        )
        mockkStatic(ImageDecoder::class)
        try {
            every { ImageDecoder.decodeBitmap(imgSource, any()) } answers {
                imgStarted.countDown()
                assertTrue(allowImgFinish.await(5, TimeUnit.SECONDS))
                imgBitmap
            }
            val imgResult = AtomicReference<Bitmap?>(imgBitmap)
            val imgWorker = Thread {
                imgResult.set(imgSession.decodeTile(plan))
            }
            imgWorker.start()
            assertTrue(imgStarted.await(5, TimeUnit.SECONDS))
            val imgCloseStartNs = System.nanoTime()
            imgSession.close()
            val imgCloseElapsedMs = (System.nanoTime() - imgCloseStartNs) / 1_000_000L
            assertTrue("ImageDecoderRegionDecodeSession.close() must be lock-free", imgCloseElapsedMs < 200L)
            allowImgFinish.countDown()
            imgWorker.join(5_000L)
            assertNull(imgResult.get())
            verify(exactly = 1) { imgBitmap.recycle() }
        } finally {
            unmockkStatic(ImageDecoder::class)
        }
    }

    @Test
    fun api28ImageDecoderBackendDecodesBaseWithSoftwareAllocatorAndCroppedRegions() {
        val withinBudgetBytes = buildSyntheticHeicBytes(rawWidth = 1512, rawHeight = 2016)
        val withinBudgetFile = tmp.newFile("sample-within-budget.heic").apply { writeBytes(withinBudgetBytes) }
        val overBudgetFile = tmp.newFile("sample-over-budget.heic").apply { writeBytes(byteArrayOf(5, 6, 7, 8)) }
        val missingIspeFile = tmp.newFile("sample-missing-ispe.heic").apply { writeBytes(byteArrayOf(7, 7, 7, 7)) }
        val withinSource = mockk<ImageDecoder.Source>()
        val overSource = mockk<ImageDecoder.Source>()
        val missingIspeSource = mockk<ImageDecoder.Source>()
        val mockDecoder = mockk<ImageDecoder>(relaxed = true)
        val mockInfo = mockk<ImageDecoder.ImageInfo>()
        val mockSize = mockk<Size>()
        val mockBaseBitmap = mockk<Bitmap>(relaxed = true)
        val mockTileBitmap = mockk<Bitmap>(relaxed = true)
        val mockRect = mockk<Rect>()
        val currentDim = AtomicReference(1512 to 2016)
        every { mockSize.width } answers { currentDim.get().first }
        every { mockSize.height } answers { currentDim.get().second }
        every { mockInfo.size } returns mockSize
        every { mockInfo.mimeType } returns "image/heic"

        val localLibrary = mockk<LocalLibraryPort>(relaxed = true)
        val listenerSlot = slot<ImageDecoder.OnHeaderDecodedListener>()
        var nextBitmap = mockBaseBitmap

        mockkStatic(ImageDecoder::class)
        try {
            every { ImageDecoder.createSource(withinBudgetFile) } returns withinSource
            every { ImageDecoder.createSource(overBudgetFile) } returns overSource
            every { ImageDecoder.createSource(missingIspeFile) } returns missingIspeSource
            every { ImageDecoder.decodeBitmap(withinSource, capture(listenerSlot)) } answers {
                listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, withinSource)
                nextBitmap
            }
            every { ImageDecoder.decodeBitmap(overSource, capture(listenerSlot)) } answers {
                listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, overSource)
                nextBitmap
            }
            every { ImageDecoder.decodeBitmap(missingIspeSource, capture(listenerSlot)) } answers {
                listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, missingIspeSource)
                nextBitmap
            }

            val backend = Api28ImageDecoderBackend(
                localLibrary = localLibrary,
                rectFactory = { _, _, _, _ -> mockRect },
            )
            val decoder = AndroidOriginalImageDecoder(
                localLibrary = localLibrary,
                platformBackend = backend,
            )

            // 1. Within-16MiB HEIC (1512x2016 = 11.63 MiB): base + cropped tile decode + clean close
            val base = decoder.decodeScreenSizedBitmap(
                handle = OriginalHandle.CachedFile(withinBudgetFile.absolutePath),
                viewportWidthPx = 1080,
                viewportHeightPx = 2400,
            )
            assertNotNull(base)
            assertEquals(mockBaseBitmap, base!!.bitmap)
            assertTrue(base.header.orientationApplied)
            assertEquals(1512, base.header.displayWidth)
            assertEquals(2016, base.header.displayHeight)
            assertEquals("image/heic", base.header.mimeType)
            verify { mockDecoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE }
            verify { mockDecoder.setTargetSize(1512, 2016) }

            nextBitmap = mockTileBitmap
            val session = decoder.openRegionSession(
                handle = OriginalHandle.CachedFile(withinBudgetFile.absolutePath),
                knownHeader = base.header,
            )
            assertNotNull(session)
            val tile = session!!.decodeTile(
                VisibleRegionTilePlan(leftPx = 300, topPx = 400, rightPx = 1200, bottomPx = 1800, sampleSize = 2),
            )
            assertEquals(mockTileBitmap, tile)
            verify { mockDecoder.setTargetSize(756, 1008) }
            verify { mockDecoder.setCrop(mockRect) }

            session.close()
            assertNull(
                session.decodeTile(
                    VisibleRegionTilePlan(leftPx = 0, topPx = 0, rightPx = 100, bottomPx = 100, sampleSize = 1),
                ),
            )

            // 2. Over-16MiB HEIC (3024x4032 = 46.51 MiB): base bitmap decodes with downsampling while region session skips cleanly
            currentDim.set(3024 to 4032)
            nextBitmap = mockBaseBitmap
            val overBase = decoder.decodeScreenSizedBitmap(
                handle = OriginalHandle.CachedFile(overBudgetFile.absolutePath),
                viewportWidthPx = 1080,
                viewportHeightPx = 2400,
            )
            assertNotNull(overBase)
            assertEquals(3024, overBase!!.header.displayWidth)
            assertEquals(4032, overBase.header.displayHeight)
            assertNull(
                decoder.openRegionSession(
                    handle = OriginalHandle.CachedFile(overBudgetFile.absolutePath),
                    knownHeader = overBase.header,
                ),
            )

            // 3. Missing primary ispe fails closed even for small display dims (1512x2016): base keeps working, region skips
            currentDim.set(1512 to 2016)
            val missingIspeBase = decoder.decodeScreenSizedBitmap(
                handle = OriginalHandle.CachedFile(missingIspeFile.absolutePath),
                viewportWidthPx = 1080,
                viewportHeightPx = 2400,
            )
            assertNotNull(missingIspeBase)
            assertNull(
                decoder.openRegionSession(
                    handle = OriginalHandle.CachedFile(missingIspeFile.absolutePath),
                    knownHeader = missingIspeBase!!.header,
                ),
            )
        } finally {
            unmockkStatic(ImageDecoder::class)
        }
    }

    @Test
    fun androidOriginalImageDecoderDelegatesBaseAndFallsBackToRegionBackendWhenNeeded() {
        val localLibrary = mockk<LocalLibraryPort>(relaxed = true)
        val fakeBackend = mockk<PlatformImageDecoderBackend>()
        val fakeBitmap = mockk<Bitmap>(relaxed = true)
        val fakeSession = mockk<RegionDecodeSession>(relaxed = true)
        val heicHeader = ImageHeaderInfo(
            rawWidth = 3024,
            rawHeight = 4032,
            orientation = ExifOrientation.NORMAL,
            mimeType = "image/heic",
            orientationApplied = true,
        )
        every { fakeBackend.decodeBase(any(), any(), any()) } returns DecodedOriginalBase(fakeBitmap, heicHeader)
        every { fakeBackend.openImageDecoderRegionSession(any(), heicHeader) } returns fakeSession

        val decoder = AndroidOriginalImageDecoder(
            localLibrary = localLibrary,
            platformBackend = fakeBackend,
        )
        val handle = OriginalHandle.LocalUri("content://media/external/images/media/42")
        val base = decoder.decodeScreenSizedBitmap(handle, 1080, 2400)
        assertNotNull(base)
        assertEquals(fakeBitmap, base!!.bitmap)
        assertEquals(heicHeader, base.header)

        val session = decoder.openRegionSession(handle, base.header)
        assertEquals(fakeSession, session)
    }

    @Test
    fun containerMetadataProbeIoExceptionFallsBackToExifAndBaseDecodeWhileKeepingHeifTileFailClosed() {
        val uri = "content://media/external/images/media/901"
        val handle = OriginalHandle.LocalUri(uri)

        fun failingReadStream(): InputStream = object : InputStream() {
            override fun read(): Int = throw IOException("simulated container stream read failure")
        }

        // 1. Metadata helper: stream #1 read() throws IOException -> falls back to EXIF stream #2
        val metaLocal = mockk<LocalLibraryPort>(relaxed = true)
        val metaCalls = AtomicInteger(0)
        every { metaLocal.openInputStream(uri) } answers {
            when (metaCalls.getAndIncrement()) {
                0 -> failingReadStream()
                else -> byteArrayOf(1, 2, 3, 4).inputStream()
            }
        }
        val fallbackMeta = readOriginalImageMetadata(
            handle = handle,
            localLibrary = metaLocal,
            exifReader = { ExifOrientation.FLIP_HORIZONTAL },
        )
        assertNull(fallbackMeta.heifMeta)
        assertEquals(ExifOrientation.FLIP_HORIZONTAL, fallbackMeta.exifOrientation)
        assertEquals(2, metaCalls.get())

        // 2. Metadata helper: both openInputStream calls throw IOException -> NORMAL orientation without throwing
        val bothFailLocal = mockk<LocalLibraryPort>(relaxed = true)
        every { bothFailLocal.openInputStream(uri) } throws IOException("provider open failure")
        val normalMeta = readOriginalImageMetadata(
            handle = handle,
            localLibrary = bothFailLocal,
            exifReader = { ExifOrientation.ROTATE_180 },
        )
        assertNull(normalMeta.heifMeta)
        assertEquals(ExifOrientation.NORMAL, normalMeta.exifOrientation)

        // 3. Container orientation still takes precedence over EXIF when container stream succeeds
        val containerLocal = mockk<LocalLibraryPort>(relaxed = true)
        every { containerLocal.openInputStream(uri) } returns HEIC_IMIR_SELF_PROBE_BYTES.inputStream()
        val exifInvocations = AtomicInteger(0)
        val containerMeta = readOriginalImageMetadata(
            handle = handle,
            localLibrary = containerLocal,
            exifReader = {
                exifInvocations.incrementAndGet()
                ExifOrientation.ROTATE_270
            },
        )
        assertNotNull(containerMeta.heifMeta)
        assertEquals(ExifOrientation.FLIP_HORIZONTAL, containerMeta.heifMeta!!.containerOrientation)
        assertEquals(ExifOrientation.NORMAL, containerMeta.exifOrientation)
        assertEquals(0, exifInvocations.get())

        // 4. API 27 fallback path: bounds succeeds, container stream throws IOException -> EXIF ROTATE_90 still decodes base bitmap
        val api27Local = mockk<LocalLibraryPort>(relaxed = true)
        val api27StreamIndex = AtomicInteger(0)
        every { api27Local.openInputStream(uri) } answers {
            when (api27StreamIndex.getAndIncrement()) {
                0 -> byteArrayOf(1).inputStream() // readHeader bounds
                1 -> failingReadStream() // container probe IOException
                2 -> byteArrayOf(2).inputStream() // EXIF fallback
                3 -> byteArrayOf(3).inputStream() // pixel decode
                else -> null
            }
        }
        val mockApi27RawBitmap = mockk<Bitmap>(relaxed = true)
        val appliedOrientation = AtomicReference<ExifOrientation>()
        val api27Decoder = AndroidOriginalImageDecoder(
            localLibrary = api27Local,
            platformBackend = null,
            exifReader = { ExifOrientation.ROTATE_90 },
            bitmapTransformer = { bmp, orient ->
                appliedOrientation.set(orient)
                bmp
            },
        )
        mockkStatic(BitmapFactory::class)
        try {
            every { BitmapFactory.decodeStream(any(), any(), any()) } answers {
                val opts = thirdArg<BitmapFactory.Options>()
                if (opts.inJustDecodeBounds) {
                    opts.outWidth = 1200
                    opts.outHeight = 800
                    opts.outMimeType = "image/jpeg"
                    null
                } else {
                    mockApi27RawBitmap
                }
            }
            val header = api27Decoder.readHeader(handle)
            assertNotNull("readHeader must recover via EXIF fallback when container probe throws IOException", header)
            assertEquals(ExifOrientation.ROTATE_90, header!!.orientation)

            api27StreamIndex.set(0)
            val base = api27Decoder.decodeScreenSizedBitmap(handle, viewportWidthPx = 1080, viewportHeightPx = 2400)
            assertNotNull("decodeScreenSizedBitmap must still decode pixels after container probe IOException", base)
            assertEquals(mockApi27RawBitmap, base!!.bitmap)
            assertEquals(ExifOrientation.ROTATE_90, appliedOrientation.get())

            // Both container & EXIF fail IOException -> still falls back to NORMAL orientation and decodes base pixels
            val bothIoFailLocal = mockk<LocalLibraryPort>(relaxed = true)
            val ioFailIdx = AtomicInteger(0)
            every { bothIoFailLocal.openInputStream(uri) } answers {
                when (ioFailIdx.getAndIncrement()) {
                    0 -> byteArrayOf(1).inputStream()
                    1 -> throw IOException("container stream IOException")
                    2 -> throw IOException("exif stream IOException")
                    3 -> byteArrayOf(3).inputStream()
                    else -> null
                }
            }
            val normalFallbackDecoder = AndroidOriginalImageDecoder(
                localLibrary = bothIoFailLocal,
                platformBackend = null,
                exifReader = { ExifOrientation.ROTATE_270 },
                bitmapTransformer = { bmp, orient ->
                    appliedOrientation.set(orient)
                    bmp
                },
            )
            val normalBase = normalFallbackDecoder.decodeScreenSizedBitmap(handle, viewportWidthPx = 1080, viewportHeightPx = 2400)
            assertNotNull("decodeScreenSizedBitmap must fall back to NORMAL when both container and EXIF streams throw IOException", normalBase)
            assertEquals(ExifOrientation.NORMAL, normalBase!!.header.orientation)
            assertEquals(ExifOrientation.NORMAL, appliedOrientation.get())
        } finally {
            unmockkStatic(BitmapFactory::class)
        }

        // 5. API 28+ HEIC URI: metadata stream throws IOException -> base ImageDecoder decodes, while HEIC tiles fail closed (skip)
        val heicIoLocal = mockk<LocalLibraryPort>(relaxed = true)
        val heicSource = mockk<ImageDecoder.Source>()
        val heicDecoder = mockk<ImageDecoder>(relaxed = true)
        val heicInfo = mockk<ImageDecoder.ImageInfo>()
        val heicSize = mockk<Size>()
        val heicBaseBitmap = mockk<Bitmap>(relaxed = true)
        every { heicSize.width } returns 1512
        every { heicSize.height } returns 2016
        every { heicInfo.size } returns heicSize
        every { heicInfo.mimeType } returns "image/heic"
        every { heicIoLocal.createImageDecoderSource(uri) } returns heicSource
        every { heicIoLocal.openInputStream(uri) } throws IOException("HEIC metadata stream unavailable")

        mockkStatic(ImageDecoder::class)
        try {
            val listenerSlot = slot<ImageDecoder.OnHeaderDecodedListener>()
            every { ImageDecoder.decodeBitmap(heicSource, capture(listenerSlot)) } answers {
                listenerSlot.captured.onHeaderDecoded(heicDecoder, heicInfo, heicSource)
                heicBaseBitmap
            }
            val api28Backend = Api28ImageDecoderBackend(localLibrary = heicIoLocal)
            val api28Decoder = AndroidOriginalImageDecoder(localLibrary = heicIoLocal, platformBackend = api28Backend)
            val api28Base = api28Decoder.decodeScreenSizedBitmap(handle, viewportWidthPx = 1080, viewportHeightPx = 2400)
            assertNotNull("API 28+ base decode must succeed even when metadata openInputStream throws IOException", api28Base)
            assertEquals(heicBaseBitmap, api28Base!!.bitmap)
            assertNull(
                "Missing container ispe after IOException must still fail closed for HEIC region tiling",
                api28Decoder.openRegionSession(handle, api28Base.header),
            )
            verify(exactly = 0) { heicDecoder.setCrop(any()) }
        } finally {
            unmockkStatic(ImageDecoder::class)
        }
    }
}
