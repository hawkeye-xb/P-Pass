package com.hawkeyexb.ppass.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.material3.Text
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ViewerOverlayScrollPreservationComposeTest {

    @get:Rule
    val compose = createComposeRule()

    @Test
    fun overlayHostPreservesGridScrollPositionBlocksTouchAndHidesUnderlyingSemantics() {
        val gridState = LazyGridState()
        var overlayVisible by mutableStateOf(false)
        var filter by mutableStateOf(TimelineFilter.All)
        var underlyingClicks by mutableIntStateOf(0)
        val itemsList = (0 until 60).map { "item-$it" }

        compose.setContent {
            PPTheme {
                val filterScrollTracker = remember { FilterScrollResetTracker(filter) }
                LaunchedEffect(filter) {
                    if (filterScrollTracker.shouldResetOnFilter(filter)) {
                        gridState.requestScrollToItem(0)
                    }
                }
                OverlayPreservingHost(
                    overlayVisible = overlayVisible,
                    overlayTestTag = "test_viewer_overlay",
                    content = {
                        LazyVerticalGrid(
                            columns = GridCells.Fixed(3),
                            state = gridState,
                            modifier = Modifier.fillMaxSize().testTag("test_grid"),
                        ) {
                            items(itemsList, key = { it }) { label ->
                                Box(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .height(100.dp)
                                        .clickable { underlyingClicks++ },
                                ) {
                                    Text(label)
                                }
                            }
                        }
                    },
                    overlay = {
                        Box(Modifier.fillMaxSize().testTag("overlay_surface")) {
                            Text("viewer-overlay-active")
                        }
                    },
                )
            }
        }

        compose.runOnIdle {
            runBlocking {
                gridState.scrollToItem(30, 40)
            }
        }
        compose.waitForIdle()

        compose.onNodeWithText("item-30").assertIsDisplayed()
        assertEquals(30, gridState.firstVisibleItemIndex)
        assertEquals(40, gridState.firstVisibleItemScrollOffset)

        // Open overlay: semantics of underlying grid must be hidden, and clicks on overlay must not leak through.
        overlayVisible = true
        compose.waitForIdle()

        compose.onNodeWithText("viewer-overlay-active").assertIsDisplayed()
        compose.onAllNodesWithText("item-30").assertCountEquals(0)
        compose.onNodeWithTag("test_viewer_overlay").performClick()
        assertEquals(0, underlyingClicks)

        // Close overlay: exact scroll offset must remain intact.
        overlayVisible = false
        compose.waitForIdle()

        compose.onNodeWithText("item-30").assertIsDisplayed()
        assertEquals(30, gridState.firstVisibleItemIndex)
        assertEquals(40, gridState.firstVisibleItemScrollOffset)

        // Filter switch resets back to top (0, 0).
        filter = TimelineFilter.LocalOnly
        compose.waitForIdle()

        compose.onNodeWithText("item-0").assertIsDisplayed()
        assertEquals(0, gridState.firstVisibleItemIndex)
        assertEquals(0, gridState.firstVisibleItemScrollOffset)
    }
}
