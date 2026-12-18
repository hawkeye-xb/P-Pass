package com.hawkeyexb.ppass.ui

import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.SaverScope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ViewerScrollPreservationTest {

    @Test
    fun filterScrollResetTrackerPreservesScrollAcrossOverlayCyclesAndResetsOnlyOnFilterChange() {
        val tracker = FilterScrollResetTracker(TimelineFilter.All)

        // Initial LaunchedEffect firing on mount must not trigger a reset.
        assertFalse(tracker.shouldResetOnFilter(TimelineFilter.All))

        // Opening and closing an overlay keeps the same filter; never reset scroll.
        assertFalse(tracker.shouldResetOnFilter(TimelineFilter.All))
        assertEquals(TimelineFilter.All, tracker.lastFilter)

        // Switching filter must request a scroll reset once, then stay stable.
        assertTrue(tracker.shouldResetOnFilter(TimelineFilter.LocalOnly))
        assertEquals(TimelineFilter.LocalOnly, tracker.lastFilter)
        assertFalse(tracker.shouldResetOnFilter(TimelineFilter.LocalOnly))

        assertTrue(tracker.shouldResetOnFilter(TimelineFilter.Family))
        assertEquals(TimelineFilter.Family, tracker.lastFilter)
        assertFalse(tracker.shouldResetOnFilter(TimelineFilter.Family))

        assertTrue(tracker.shouldResetOnFilter(TimelineFilter.All))
        assertEquals(TimelineFilter.All, tracker.lastFilter)
    }

    @Test
    fun lazyGridStateRetainsOffsetAcrossViewerOverlayAndResetsToTopOnFilterTransition() {
        val gridState = LazyGridState(
            firstVisibleItemIndex = 24,
            firstVisibleItemScrollOffset = 72,
        )
        val tracker = FilterScrollResetTracker(TimelineFilter.All)

        // Simulate initial composition + opening MediaViewer + closing MediaViewer with filter unchanged.
        var viewerOpen = false
        for (cycle in 0 until 3) {
            if (tracker.shouldResetOnFilter(TimelineFilter.All)) {
                gridState.requestScrollToItem(0)
            }
            viewerOpen = !viewerOpen
        }
        assertEquals(24, gridState.firstVisibleItemIndex)
        assertEquals(72, gridState.firstVisibleItemScrollOffset)

        // Simulate explicit TimelineFilter switch -> resets back to top (0, 0).
        if (tracker.shouldResetOnFilter(TimelineFilter.LocalOnly)) {
            gridState.requestScrollToItem(0)
        }
        assertEquals(0, gridState.firstVisibleItemIndex)
        assertEquals(0, gridState.firstVisibleItemScrollOffset)
    }

    private fun <S : Any> roundTripSaver(
        saver: Saver<LazyGridState, S>,
        original: LazyGridState,
    ): LazyGridState? {
        val scope = SaverScope { true }
        val saved = with(saver) { scope.save(original) } ?: return null
        return saver.restore(saved)
    }

    @Test
    fun lazyGridStateSaverRoundTripsExactIndexAndOffsetForAlbumDetailHost() {
        val original = LazyGridState(
            firstVisibleItemIndex = 18,
            firstVisibleItemScrollOffset = 95,
        )
        val restored = roundTripSaver(LazyGridState.Saver, original)
        assertNotNull(restored)
        assertEquals(18, restored!!.firstVisibleItemIndex)
        assertEquals(95, restored.firstVisibleItemScrollOffset)
    }
}
