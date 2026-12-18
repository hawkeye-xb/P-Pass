package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import androidx.activity.ComponentActivity
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.SemanticsNodeInteractionCollection
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.click
import androidx.compose.ui.test.isDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.printToString
import androidx.compose.ui.test.swipeUp
import androidx.compose.ui.unit.dp
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.AppOriginalServices
import com.hawkeyexb.ppass.cache.AppMediaCache
import com.hawkeyexb.ppass.proto.AlbumItemMeta
import com.hawkeyexb.ppass.proto.AlbumItemsQuery
import com.hawkeyexb.ppass.proto.AlbumItemsReply
import com.hawkeyexb.ppass.proto.AlbumListReply
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.Methods
import com.hawkeyexb.ppass.proto.ProtoJson
import com.hawkeyexb.ppass.proto.Resp
import com.hawkeyexb.ppass.proto.TimelinePage
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.PeerAddrParts
import io.mockk.coEvery
import io.mockk.every
import io.mockk.mockk
import io.mockk.slot
import kotlinx.serialization.json.JsonElement
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ViewerRealPagesRobolectricComposeTest {

    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private var activeHolder: TimelineSubscriptionHolder? = null
    private var holderScope: CoroutineScope? = null

    @Before
    fun setUp() {
        AppOriginalServices.resetForTest()
        AppMediaCache.resetForTest()
        evictPhotoPreviews()
    }

    @After
    fun tearDown() {
        activeHolder?.stop()
        activeHolder = null
        holderScope?.cancel()
        holderScope = null
        AppOriginalServices.resetForTest()
        AppMediaCache.resetForTest()
        evictPhotoPreviews()
    }

    private fun hexHash(seed: Int): String =
        seed.toString(16).padStart(8, '0').repeat(8)

    private fun SemanticsNodeInteractionCollection.firstDisplayed(): SemanticsNodeInteraction {
        val nodes = fetchSemanticsNodes()
        for (i in nodes.indices) {
            val candidate = get(i)
            if (candidate.isDisplayed()) {
                return candidate
            }
        }
        throw AssertionError("Expected at least one displayed semantics node, found ${nodes.size}")
    }

    private fun createPopulatedHolder(
        assets: List<AssetMeta>,
        albums: List<AlbumSummary>,
        albumItemsByAlbumId: Map<String, List<AlbumItemMeta>> = emptyMap(),
        localNodeId: String = "11".repeat(32),
    ): TimelineSubscriptionHolder {
        val daemon = PeerAddrParts(
            idHex = "aa".repeat(32),
            relayUrl = null,
            directAddresses = emptyList(),
        )
        val client = mockk<DaemonClient>(relaxed = true)
        every { client.nodeIdHex() } returns localNodeId
        val reqSlot = slot<JsonElement>()
        coEvery { client.call(any(), eq(Methods.THUMB_GET), any(), any()) } returns Resp(ok = false)
        coEvery { client.call(any(), eq(Methods.ALBUM_ITEMS), capture(reqSlot), any()) } coAnswers {
            val req = ProtoJson.decodeFromJsonElement(AlbumItemsQuery.serializer(), reqSlot.captured)
            val reply = AlbumItemsReply(
                albumId = req.albumId,
                albumsRev = 1L,
                items = albumItemsByAlbumId[req.albumId].orEmpty(),
                next = null,
            )
            Resp(
                ok = true,
                result = ProtoJson.encodeToJsonElement(AlbumItemsReply.serializer(), reply),
            )
        }
        val realLoader = TimelineLoader(client = client, daemon = daemon) {}
        val channel = object : TimelineChannel {
            override val loader: TimelineLoader = realLoader
            override suspend fun loadPage(cursor: String?): TimelinePage =
                TimelinePage(items = assets, next = null)
            override suspend fun loadAlbums(): AlbumListReply =
                AlbumListReply(albumsRev = 1L, albums = albums)
            override suspend fun subscribe(
                onConnected: suspend () -> Unit,
                onInvalidated: suspend () -> Unit,
            ) {
                onConnected()
                awaitCancellation()
            }
            override fun onRefreshed(hashes: Set<String>) {}
            override fun onAppended(hashes: Set<String>) {}
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        holderScope = scope
        val pairing = Pairing(
            daemonNodeId = "aa".repeat(32),
            daemonAddrToken = "token-test",
            storageDeviceName = "Desktop",
            pairedAt = 1_767_500_000L,
            pairingId = "pair-test",
        )
        return TimelineSubscriptionHolder(
            scope = scope,
            currentPairing = { pairing },
            channelFor = { channel },
        ).also {
            activeHolder = it
            compose.runOnUiThread { it.start() }
        }
    }

    @Test
    fun overlaySiblingBarrierBlocksUncoveredGapClicksWithoutInterceptingForegroundSlowDrag() {
        var overlayVisible by mutableStateOf(true)
        var underlyingClicks = 0
        var dragAccumX by mutableFloatStateOf(0f)

        compose.setContent {
            PPTheme {
                Box(Modifier.width(390.dp).height(640.dp)) {
                    OverlayPreservingHost(
                        overlayVisible = overlayVisible,
                        overlayTestTag = "barrier_test_overlay",
                        content = {
                            Box(
                                modifier = Modifier
                                    .fillMaxSize()
                                    .testTag("underlying_click_box")
                                    .clickable { underlyingClicks++ },
                            )
                        },
                        overlay = {
                            Box(Modifier.fillMaxSize()) {
                                Box(
                                    modifier = Modifier
                                        .align(Alignment.TopCenter)
                                        .size(200.dp)
                                        .testTag("overlay_uncovered_gap"),
                                )
                                Box(
                                    modifier = Modifier
                                        .align(Alignment.BottomCenter)
                                        .size(260.dp)
                                        .testTag("overlay_drag_target")
                                        .pointerInput(Unit) {
                                            detectHorizontalDragGestures { _, dragAmount ->
                                                dragAccumX += kotlin.math.abs(dragAmount)
                                            }
                                        },
                                )
                            }
                        },
                    )
                }
            }
        }

        compose.waitForIdle()
        compose.onAllNodesWithTag("underlying_click_box").assertCountEquals(0)
        assertTrue(
            compose.onAllNodes(
                SemanticsMatcher.keyIsDefined(SemanticsProperties.HideFromAccessibility),
                useUnmergedTree = true,
            ).fetchSemanticsNodes().isNotEmpty(),
        )

        // Click on uncovered area of overlay must stop at sibling pointer barrier and never reach underlying box.
        compose.onNodeWithTag("overlay_uncovered_gap").performClick()
        compose.waitForIdle()
        assertEquals("Uncovered overlay clicks must not pass through to underlying box", 0, underlyingClicks)

        // Slow sub-touchSlop horizontal drag inside foreground overlay must never be cancelled by ancestor pass.
        compose.onNodeWithTag("overlay_drag_target").performTouchInput {
            down(center)
            repeat(45) {
                moveBy(Offset(4f, 0f), delayMillis = 16L)
            }
            up()
        }
        compose.waitForIdle()
        assertTrue(
            "Foreground slow drag must be recognized and accumulate >= 100px (got $dragAccumX)",
            dragAccumX >= 100f,
        )

        // Dismiss overlay and confirm underlying clicks work normally again.
        overlayVisible = false
        compose.waitForIdle()
        compose.onNodeWithTag("underlying_click_box").performClick()
        compose.waitForIdle()
        assertEquals(1, underlyingClicks)
    }

    @Test
    fun photosScreenInsideTwoTabsPreservesTailScrollBlocksTouchAndIsolatesSemantics() {
        val localNodeId = "11".repeat(32)
        val assets = (0 until 60).map { i ->
            AssetMeta(
                hash = hexHash(i + 1),
                // Keep all 60 items in 2026.01 while giving page 58 (01-04) and page 59 (01-14) distinct compact dates.
                takenAt = if (i == 59) 1_767_500_000L + 10L * 86_400L else 1_767_500_000L + i * 60L,
                mediaType = "photo",
                width = 4032,
                height = 3024,
                bytes = 1_024_000L,
                srcDevice = localNodeId,
            )
        }
        val prevAsset = assets[58]
        val tailAsset = assets[59]
        val previewBmp58 = Bitmap.createBitmap(16, 16, Bitmap.Config.ARGB_8888)
        val previewBmp59 = Bitmap.createBitmap(16, 16, Bitmap.Config.ARGB_8888)
        thumbCache.put("${prevAsset.hash}/1440", previewBmp58)
        thumbCache.put("${prevAsset.hash}/256", previewBmp58)
        thumbCache.put("${tailAsset.hash}/1440", previewBmp59)
        thumbCache.put("${tailAsset.hash}/256", previewBmp59)

        val holder = createPopulatedHolder(
            assets = assets,
            albums = emptyList(),
            localNodeId = localNodeId,
        )
        val gridState = LazyGridState()
        var photoViewerOpen by mutableStateOf(false)
        var tab by mutableIntStateOf(MainTab.Gallery.index)

        compose.setContent {
            PPTheme {
                Box(Modifier.width(390.dp).height(640.dp)) {
                    TwoTabs(
                        tab = tab,
                        onTab = { tab = it },
                        background = twoTabsBackground(viewerOpen = photoViewerOpen),
                        showTabBar = !photoViewerOpen,
                        photos = {
                            PhotosScreen(
                                holder = holder,
                                onViewerOpenChange = { photoViewerOpen = it },
                                connection = holder.connectionState(pairingLost = false),
                                gridState = gridState,
                            )
                        },
                        albums = {},
                        backup = { Text("backup") },
                    )
                }
            }
        }

        compose.waitUntil(timeoutMillis = 5_000L) {
            holder.items.size == 60
        }
        compose.onNodeWithTag("photos_grid").assertIsDisplayed()
        compose.onNodeWithTag("two_tabs_bar").assertIsDisplayed()

        // Scroll real PhotosScreen grid to the exact tail where viewport resizing would clamp scroll.
        compose.runOnIdle {
            runBlocking {
                val lastGridIndex = (gridState.layoutInfo.totalItemsCount - 1).coerceAtLeast(0)
                gridState.scrollToItem(lastGridIndex)
                gridState.scroll { scrollBy(10_000f) }
            }
        }
        compose.waitForIdle()

        assertFalse("Grid must start at the very bottom tail", gridState.canScrollForward)
        val tailIndex = gridState.firstVisibleItemIndex
        val tailOffset = gridState.firstVisibleItemScrollOffset
        assertTrue("Expected grid scrolled past top rows, got index=$tailIndex", tailIndex > 0)

        // Capture an underlying grid tile bounds before opening MediaViewer.
        val adjacentBounds = compose.onNodeWithTag("selectable_thumb_${prevAsset.hash.take(12)}").fetchSemanticsNode().boundsInRoot

        // Open MediaViewer on tail photo inside real PhotosScreen (this hides TwoTabs's 64dp bar).
        val tailCellTag = "selectable_thumb_${tailAsset.hash.take(12)}"
        compose.onNodeWithTag(tailCellTag).performClick()
        compose.waitForIdle()

        assertTrue("Viewer must be open", photoViewerOpen)
        compose.onAllNodesWithTag("two_tabs_bar").assertCountEquals(0)
        compose.onNodeWithTag("photos_viewer_overlay").assertIsDisplayed()
        compose.onAllNodesWithTag("viewer_compact_date").firstDisplayed()
            .assertIsDisplayed()
            .assertTextEquals(viewerCompactDateText(tailAsset.takenAt))

        // TalkBack isolation: underlying layer must carry HideFromAccessibility and its children must be unreachable.
        assertTrue(
            compose.onAllNodes(
                SemanticsMatcher.keyIsDefined(SemanticsProperties.HideFromAccessibility),
                useUnmergedTree = true,
            ).fetchSemanticsNodes().isNotEmpty(),
        )
        compose.onAllNodesWithTag("photos_filter_dropdown").assertCountEquals(0)
        compose.onAllNodesWithTag(tailCellTag).assertCountEquals(0)

        // Touch isolation + foreground click: tapping over an underlying tile toggles foreground viewer chrome
        // (after Telephoto's double-tap timeout) without hitting the underlying grid cell or changing scroll.
        compose.onNodeWithTag("photos_viewer_overlay").performTouchInput {
            click(adjacentBounds.center)
        }
        compose.mainClock.advanceTimeBy(500L)
        compose.waitForIdle()
        assertTrue("Overlay tap must stay in viewer", photoViewerOpen)
        compose.onAllNodesWithTag("viewer_compact_date").assertCountEquals(0)
        assertEquals(tailIndex, gridState.firstVisibleItemIndex)
        assertEquals(tailOffset, gridState.firstVisibleItemScrollOffset)

        compose.onNodeWithTag("photos_viewer_overlay").performTouchInput {
            click(adjacentBounds.center)
        }
        compose.mainClock.advanceTimeBy(500L)
        compose.waitForIdle()
        compose.onAllNodesWithTag("viewer_compact_date").firstDisplayed()
            .assertIsDisplayed()
            .assertTextEquals(viewerCompactDateText(tailAsset.takenAt))

        // Foreground slow horizontal drag must page HorizontalPager from page 59 (01-14) to page 58 (01-04).
        compose.onAllNodesWithTag("viewer_media_stage").firstDisplayed().performTouchInput {
            down(androidx.compose.ui.geometry.Offset(left + 32f, centerY))
            repeat(75) {
                moveBy(Offset(4f, 0f), delayMillis = 16L)
            }
            up()
        }
        compose.waitForIdle()
        compose.onAllNodesWithTag("viewer_compact_date").firstDisplayed()
            .assertTextEquals(viewerCompactDateText(prevAsset.takenAt))
        assertEquals(tailIndex, gridState.firstVisibleItemIndex)
        assertEquals(tailOffset, gridState.firstVisibleItemScrollOffset)

        // Foreground slow vertical drag down must trigger pull-to-dismiss cleanly without ancestor cancellation.
        compose.onAllNodesWithTag("viewer_media_stage").firstDisplayed().performTouchInput {
            down(androidx.compose.ui.geometry.Offset(centerX, top + 120f))
            repeat(50) {
                moveBy(Offset(0f, 5f), delayMillis = 16L)
            }
            up()
        }
        compose.waitForIdle()
        assertFalse("Slow vertical pull-down must dismiss MediaViewer", photoViewerOpen)
        compose.onNodeWithTag("two_tabs_bar").assertIsDisplayed()
        assertEquals(tailIndex, gridState.firstVisibleItemIndex)
        assertEquals(tailOffset, gridState.firstVisibleItemScrollOffset)

        // Re-open on tail and dismiss via system Back: restores TwoTabs bottom bar AND keeps exact tail scroll position.
        compose.onNodeWithTag(tailCellTag).performClick()
        compose.waitForIdle()
        assertTrue(photoViewerOpen)
        compose.runOnUiThread {
            compose.activity.onBackPressedDispatcher.onBackPressed()
        }
        compose.waitForIdle()

        assertFalse("System back must close MediaViewer", photoViewerOpen)
        compose.onNodeWithTag("two_tabs_bar").assertIsDisplayed()
        assertEquals("firstVisibleItemIndex must not jump back from tail", tailIndex, gridState.firstVisibleItemIndex)
        assertEquals("firstVisibleItemScrollOffset must not jump back from tail", tailOffset, gridState.firstVisibleItemScrollOffset)

        // Re-open on tail and dismiss via close button: exact tail scroll position still preserved.
        compose.onNodeWithTag(tailCellTag).performClick()
        compose.waitForIdle()
        assertTrue(photoViewerOpen)
        val closeDesc = compose.activity.getString(R.string.back)
        compose.onAllNodesWithContentDescription(closeDesc).firstDisplayed().performClick()
        compose.waitForIdle()

        assertFalse(photoViewerOpen)
        compose.onNodeWithTag("two_tabs_bar").assertIsDisplayed()
        assertEquals(tailIndex, gridState.firstVisibleItemIndex)
        assertEquals(tailOffset, gridState.firstVisibleItemScrollOffset)

        // Explicit filter change resets PhotosScreen scroll back to (0, 0).
        compose.onNodeWithTag("photos_filter_dropdown").performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("photos_filter_localonly").performClick()
        compose.waitForIdle()

        assertEquals(0, gridState.firstVisibleItemIndex)
        assertEquals(0, gridState.firstVisibleItemScrollOffset)
    }

    @Test
    fun albumsScreenAndAlbumDetailInsideTwoTabsPreserveTailScrollAcrossNestedOverlays() {
        val localNodeId = "11".repeat(32)
        val sharedAlbums = (0 until 8).map { i ->
            AlbumSummary(
                albumId = "shared-${i.toString().padStart(2, '0')}",
                kind = ALBUM_KIND_SHARED,
                name = "Shared $i",
                itemCount = 5L,
                updatedAt = 2_000L - i,
            )
        }
        val sourceAlbums = (0 until 16).map { i ->
            AlbumSummary(
                albumId = "mine-${i.toString().padStart(2, '0')}",
                kind = ALBUM_KIND_SOURCE,
                ownerDevice = localNodeId,
                name = "Source ${i.toString().padStart(2, '0')}",
                itemCount = 60L,
                updatedAt = 1_000L - i,
            )
        }
        val tailAlbum = sourceAlbums.last()
        val detailItems = (0 until 60).map { i ->
            AlbumItemMeta(
                asset = AssetMeta(
                    hash = hexHash(1000 + i),
                    takenAt = 1_767_500_000L + i * 60L,
                    mediaType = "photo",
                    width = 4032,
                    height = 3024,
                    bytes = 1_024_000L,
                    srcDevice = localNodeId,
                ),
            )
        }
        val holder = createPopulatedHolder(
            assets = detailItems.map { it.asset },
            albums = sharedAlbums + sourceAlbums,
            albumItemsByAlbumId = mapOf(tailAlbum.albumId to detailItems),
            localNodeId = localNodeId,
        )

        val albumListGridState = LazyGridState()
        val detailGridState = LazyGridState()
        var photoViewerOpen by mutableStateOf(false)
        var albumDetailOpen by mutableStateOf(false)
        var tab by mutableIntStateOf(MainTab.Albums.index)
        var noticeCount = 0

        compose.setContent {
            PPTheme {
                Box(Modifier.width(390.dp).height(640.dp)) {
                    TwoTabs(
                        tab = tab,
                        onTab = { tab = it },
                        background = twoTabsBackground(viewerOpen = photoViewerOpen),
                        showTabBar = !photoViewerOpen && !albumDetailOpen,
                        photos = {},
                        albums = {
                            AlbumsScreen(
                                holder = holder,
                                connection = holder.connectionState(pairingLost = false),
                                onViewerOpenChange = { photoViewerOpen = it },
                                onDetailOpenChange = { albumDetailOpen = it },
                                onShowNotice = { noticeCount++ },
                                albumListGridState = albumListGridState,
                                detailGridStateProvider = { detailGridState },
                            )
                        },
                        backup = { Text("backup") },
                    )
                }
            }
        }

        compose.waitUntil(timeoutMillis = 5_000L) {
            holder.albums.albums.size == 24
        }
        compose.onNodeWithTag("albums_list_grid").assertIsDisplayed()
        compose.onNodeWithTag("two_tabs_bar").assertIsDisplayed()

        // Scroll AlbumsScreen to the very tail before opening the last album.
        compose.runOnIdle {
            runBlocking {
                val lastAlbumGridIndex = (albumListGridState.layoutInfo.totalItemsCount - 1).coerceAtLeast(0)
                albumListGridState.scrollToItem(lastAlbumGridIndex)
                albumListGridState.scroll { scrollBy(10_000f) }
            }
        }
        compose.waitForIdle()

        assertFalse("Albums grid must start at the very bottom tail", albumListGridState.canScrollForward)
        val albumTailIndex = albumListGridState.firstVisibleItemIndex
        val albumTailOffset = albumListGridState.firstVisibleItemScrollOffset
        assertTrue("Expected albums grid scrolled past top rows, got index=$albumTailIndex", albumTailIndex > 0)

        // Open tail album -> hides TwoTabs 64dp bottom bar, mounts AlbumDetailScreen overlay, isolates TalkBack.
        val tailAlbumTag = "album_tile_${tailAlbum.albumId}"
        compose.onNodeWithTag(tailAlbumTag).performClick()
        compose.waitForIdle()

        assertTrue("Album detail must be open", albumDetailOpen)
        compose.onAllNodesWithTag("two_tabs_bar").assertCountEquals(0)
        compose.onNodeWithTag("album_detail_overlay").assertIsDisplayed()
        assertTrue(
            compose.onAllNodes(
                SemanticsMatcher.keyIsDefined(SemanticsProperties.HideFromAccessibility),
                useUnmergedTree = true,
            ).fetchSemanticsNodes().isNotEmpty(),
        )
        compose.onAllNodesWithTag("albums_create_btn").assertCountEquals(0)
        compose.onAllNodesWithTag(tailAlbumTag).assertCountEquals(0)

        compose.onNodeWithTag("album_detail_overlay").performTouchInput {
            click(androidx.compose.ui.geometry.Offset(centerX, 32f))
        }
        compose.waitForIdle()
        assertFalse("Overlay top bar tap must not open MediaViewer", photoViewerOpen)
        assertTrue("Album detail must remain open", albumDetailOpen)
        val createDialogTitle = compose.activity.getString(R.string.albums_create_title)
        compose.onAllNodesWithTag("albums_create_btn").assertCountEquals(0)
        compose.onAllNodesWithText(createDialogTitle).assertCountEquals(0)
        assertEquals(0, noticeCount)
        assertEquals(albumTailIndex, albumListGridState.firstVisibleItemIndex)
        assertEquals(albumTailOffset, albumListGridState.firstVisibleItemScrollOffset)

        try {
            compose.waitUntil(timeoutMillis = 5_000L) {
                compose.onAllNodesWithTag("album_detail_grid").fetchSemanticsNodes().isNotEmpty()
            }
        } catch (t: Throwable) {
            throw AssertionError("album_detail_grid not mounted:\n${compose.onRoot(useUnmergedTree = true).printToString()}", t)
        }
        compose.onNodeWithTag("album_detail_grid").assertIsDisplayed()

        // Scroll AlbumDetailScreen to the very tail before opening MediaViewer.
        compose.runOnIdle {
            runBlocking {
                val lastDetailIndex = (detailGridState.layoutInfo.totalItemsCount - 1).coerceAtLeast(0)
                detailGridState.scrollToItem(lastDetailIndex)
                detailGridState.scroll { scrollBy(10_000f) }
            }
        }
        compose.waitForIdle()

        assertFalse("Album detail grid must start at the very bottom tail", detailGridState.canScrollForward)
        val detailTailIndex = detailGridState.firstVisibleItemIndex
        val detailTailOffset = detailGridState.firstVisibleItemScrollOffset
        assertTrue("Expected detail grid scrolled past top rows, got index=$detailTailIndex", detailTailIndex > 0)

        // Open MediaViewer on tail photo inside AlbumDetailScreen.
        val tailDetailAsset = detailItems.last().asset
        val tailDetailCellTag = "selectable_thumb_${tailDetailAsset.hash.take(12)}"
        compose.onNodeWithTag(tailDetailCellTag).performClick()
        compose.waitForIdle()

        assertTrue("MediaViewer must be open", photoViewerOpen)
        compose.onNodeWithTag("album_detail_viewer_overlay").assertIsDisplayed()
        compose.onAllNodesWithTag("viewer_compact_date").firstDisplayed().assertIsDisplayed()
        compose.onAllNodesWithTag("album_detail_grid").assertCountEquals(0)

        // Touch on viewer overlay must not scroll AlbumDetailScreen underneath.
        compose.onNodeWithTag("album_detail_viewer_overlay").performTouchInput {
            click()
            swipeUp()
        }
        compose.waitForIdle()
        assertEquals(detailTailIndex, detailGridState.firstVisibleItemIndex)
        assertEquals(detailTailOffset, detailGridState.firstVisibleItemScrollOffset)

        // System Back #1: exits MediaViewer -> AlbumDetailScreen keeps exact tail scroll.
        compose.runOnUiThread {
            compose.activity.onBackPressedDispatcher.onBackPressed()
        }
        compose.waitForIdle()

        assertFalse("First back closes MediaViewer", photoViewerOpen)
        assertTrue("AlbumDetailScreen stays open", albumDetailOpen)
        try {
            compose.waitUntil(timeoutMillis = 5_000L) {
                compose.onAllNodesWithTag("album_detail_grid").fetchSemanticsNodes().isNotEmpty()
            }
        } catch (t: Throwable) {
            throw AssertionError("album_detail_grid not mounted:\n${compose.onRoot(useUnmergedTree = true).printToString()}", t)
        }
        compose.onNodeWithTag("album_detail_grid").assertIsDisplayed()
        assertEquals(detailTailIndex, detailGridState.firstVisibleItemIndex)
        assertEquals(detailTailOffset, detailGridState.firstVisibleItemScrollOffset)

        // System Back #2: exits AlbumDetailScreen -> restores TwoTabs bottom bar & AlbumsScreen exact tail scroll.
        compose.runOnUiThread {
            compose.activity.onBackPressedDispatcher.onBackPressed()
        }
        compose.waitForIdle()

        assertFalse("Second back closes AlbumDetailScreen", albumDetailOpen)
        compose.onNodeWithTag("two_tabs_bar").assertIsDisplayed()
        compose.onNodeWithTag("albums_list_grid").assertIsDisplayed()
        assertEquals("Albums list firstVisibleItemIndex must not jump back from tail", albumTailIndex, albumListGridState.firstVisibleItemIndex)
        assertEquals("Albums list firstVisibleItemScrollOffset must not jump back from tail", albumTailOffset, albumListGridState.firstVisibleItemScrollOffset)
    }
}
