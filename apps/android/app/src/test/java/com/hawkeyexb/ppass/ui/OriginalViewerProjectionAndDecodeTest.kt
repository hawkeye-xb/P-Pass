package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.graphics.Rect
import android.media.ExifInterface
import android.util.Size
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.AndroidOriginalImageDecoder
import com.hawkeyexb.ppass.backup.Api28ImageDecoderBackend
import com.hawkeyexb.ppass.backup.DecodedOriginalBase
import com.hawkeyexb.ppass.backup.DefaultLocalLibraryPort
import com.hawkeyexb.ppass.backup.ExifOrientation
import com.hawkeyexb.ppass.backup.ImageHeaderInfo
import com.hawkeyexb.ppass.backup.LocalFirstOriginals
import com.hawkeyexb.ppass.backup.LocalLibraryPort
import com.hawkeyexb.ppass.backup.LocalSourceIndex
import com.hawkeyexb.ppass.backup.OriginalAcquireResult
import com.hawkeyexb.ppass.backup.OriginalAssetCoordinator
import com.hawkeyexb.ppass.backup.OriginalReader
import com.hawkeyexb.ppass.backup.OriginalTextureLifecycle
import com.hawkeyexb.ppass.backup.PlatformImageDecoderBackend
import com.hawkeyexb.ppass.backup.RegionDecodeSession
import com.hawkeyexb.ppass.backup.RemoteBlobPort
import com.hawkeyexb.ppass.backup.SavedToGalleryStore
import com.hawkeyexb.ppass.backup.VisibleRegionTilePlan
import com.hawkeyexb.ppass.backup.blake3Hex
import com.hawkeyexb.ppass.backup.computeBaseDecodePlan
import com.hawkeyexb.ppass.backup.computeImageDecoderTileParams
import com.hawkeyexb.ppass.backup.computeVisibleRegionTilePlan
import com.hawkeyexb.ppass.backup.configureOrientationMatrix
import com.hawkeyexb.ppass.backup.loadAndAttachResourceSafely
import com.hawkeyexb.ppass.backup.mapDisplayRectToRawSensorRect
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
import java.io.File
import kotlin.math.roundToInt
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
        val planSample1 = VisibleRegionTilePlan(leftPx = 120, topPx = 240, rightPx = 920, bottomPx = 1440, sampleSize = 1)
        val params1 = computeImageDecoderTileParams(displayWidth = 3024, displayHeight = 4032, plan = planSample1)
        assertNotNull(params1)
        assertEquals(3024, params1!!.targetWidth)
        assertEquals(4032, params1.targetHeight)
        assertEquals(120, params1.cropLeft)
        assertEquals(240, params1.cropTop)
        assertEquals(920, params1.cropRight)
        assertEquals(1440, params1.cropBottom)

        val planSample4 = VisibleRegionTilePlan(leftPx = 1001, topPx = 2003, rightPx = 3023, bottomPx = 4032, sampleSize = 4)
        val params4 = computeImageDecoderTileParams(displayWidth = 3024, displayHeight = 4032, plan = planSample4)
        assertNotNull(params4)
        assertEquals(756, params4!!.targetWidth)
        assertEquals(1008, params4.targetHeight)
        assertTrue(params4.cropLeft in 0 until params4.cropRight && params4.cropRight <= params4.targetWidth)
        assertTrue(params4.cropTop in 0 until params4.cropBottom && params4.cropBottom <= params4.targetHeight)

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
    fun api28ImageDecoderBackendDecodesBaseWithSoftwareAllocatorAndCroppedRegions() {
        val sampleFile = tmp.newFile("sample-mirror.heic").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) }
        val mockSource = mockk<ImageDecoder.Source>()
        val mockDecoder = mockk<ImageDecoder>(relaxed = true)
        val mockInfo = mockk<ImageDecoder.ImageInfo>()
        val mockSize = mockk<Size>()
        val mockBaseBitmap = mockk<Bitmap>(relaxed = true)
        val mockTileBitmap = mockk<Bitmap>(relaxed = true)
        val mockRect = mockk<Rect>()
        every { mockSize.width } returns 3024
        every { mockSize.height } returns 4032
        every { mockInfo.size } returns mockSize
        every { mockInfo.mimeType } returns "image/heic"

        val localLibrary = mockk<LocalLibraryPort>(relaxed = true)
        val listenerSlot = slot<ImageDecoder.OnHeaderDecodedListener>()
        var nextBitmap = mockBaseBitmap

        mockkStatic(ImageDecoder::class)
        try {
            every { ImageDecoder.createSource(any<File>()) } returns mockSource
            every { ImageDecoder.decodeBitmap(mockSource, capture(listenerSlot)) } answers {
                listenerSlot.captured.onHeaderDecoded(mockDecoder, mockInfo, mockSource)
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

            val base = decoder.decodeScreenSizedBitmap(
                handle = OriginalHandle.CachedFile(sampleFile.absolutePath),
                viewportWidthPx = 1080,
                viewportHeightPx = 2400,
            )
            assertNotNull(base)
            assertEquals(mockBaseBitmap, base!!.bitmap)
            assertTrue(base.header.orientationApplied)
            assertEquals(3024, base.header.displayWidth)
            assertEquals(4032, base.header.displayHeight)
            assertEquals("image/heic", base.header.mimeType)
            verify { mockDecoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE }
            verify { mockDecoder.setTargetSize(1512, 2016) }

            nextBitmap = mockTileBitmap
            val session = decoder.openRegionSession(
                handle = OriginalHandle.CachedFile(sampleFile.absolutePath),
                knownHeader = base.header,
            )
            assertNotNull(session)
            val tile = session!!.decodeTile(
                VisibleRegionTilePlan(leftPx = 300, topPx = 400, rightPx = 1500, bottomPx = 2200, sampleSize = 2),
            )
            assertEquals(mockTileBitmap, tile)
            verify { mockDecoder.setTargetSize(1512, 2016) }
            verify { mockDecoder.setCrop(mockRect) }

            session.close()
            assertNull(
                session.decodeTile(
                    VisibleRegionTilePlan(leftPx = 0, topPx = 0, rightPx = 100, bottomPx = 100, sampleSize = 1),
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
}
