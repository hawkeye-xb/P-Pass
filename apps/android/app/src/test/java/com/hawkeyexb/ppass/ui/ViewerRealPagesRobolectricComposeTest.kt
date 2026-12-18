package com.hawkeyexb.ppass.ui

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.SemanticsNodeInteractionCollection
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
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
    fun photosScreenInsideTwoTabsPreservesTailScrollBlocksTouchAndIsolatesSemantics() {
        val localNodeId = "11".repeat(32)
        val assets = (0 until 60).map { i ->
            AssetMeta(
                hash = hexHash(i + 1),
                takenAt = 1_767_500_000L + i * 60L,
                mediaType = "photo",
                width = 4032,
                height = 3024,
                bytes = 1_024_000L,
                srcDevice = localNodeId,
            )
        }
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
        val adjacentAsset = assets[assets.size - 2]
        val adjacentBounds = compose.onNodeWithTag("selectable_thumb_${adjacentAsset.hash.take(12)}").fetchSemanticsNode().boundsInRoot

        // Open MediaViewer on tail photo inside real PhotosScreen (this hides TwoTabs's 64dp bar).
        val tailAsset = assets.last()
        val tailCellTag = "selectable_thumb_${tailAsset.hash.take(12)}"
        compose.onNodeWithTag(tailCellTag).performClick()
        compose.waitForIdle()

        assertTrue("Viewer must be open", photoViewerOpen)
        compose.onAllNodesWithTag("two_tabs_bar").assertCountEquals(0)
        compose.onNodeWithTag("photos_viewer_overlay").assertIsDisplayed()
        compose.onAllNodesWithTag("viewer_compact_date").firstDisplayed().assertIsDisplayed()

        // TalkBack isolation: underlying layer must carry HideFromAccessibility and its children must be unreachable.
        assertTrue(
            compose.onAllNodes(
                SemanticsMatcher.keyIsDefined(SemanticsProperties.HideFromAccessibility),
                useUnmergedTree = true,
            ).fetchSemanticsNodes().isNotEmpty(),
        )
        compose.onAllNodesWithTag("photos_filter_dropdown").assertCountEquals(0)
        compose.onAllNodesWithTag(tailCellTag).assertCountEquals(0)

        // Touch blocking: tapping at underlying tile bounds + swiping on overlay must not leak through or move grid.
        compose.onNodeWithTag("photos_viewer_overlay").performTouchInput {
            click(adjacentBounds.center)
            swipeUp()
        }
        compose.waitForIdle()
        assertTrue("Overlay tap must not dismiss viewer or leak through", photoViewerOpen)
        assertEquals(tailIndex, gridState.firstVisibleItemIndex)
        assertEquals(tailOffset, gridState.firstVisibleItemScrollOffset)

        // Dismiss via system Back: restores TwoTabs bottom bar AND keeps exact tail scroll position.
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
