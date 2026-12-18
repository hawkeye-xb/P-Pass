package com.hawkeyexb.ppass.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.hideFromAccessibility
import androidx.compose.ui.semantics.isTraversalGroup
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/**
 * Keeps the underlying list/grid mounted in composition while a modal overlay (e.g. MediaViewer
 * or AlbumDetailScreen) is displayed on top, isolating touch events and accessibility focus
 * from passing through to the underlying layer.
 */
@Composable
internal fun OverlayPreservingHost(
    overlayVisible: Boolean,
    modifier: Modifier = Modifier,
    contentBottomInset: Dp = 0.dp,
    overlayTestTag: String? = null,
    content: @Composable BoxScope.() -> Unit,
    overlay: @Composable BoxScope.() -> Unit,
) {
    Box(modifier.fillMaxSize()) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(bottom = contentBottomInset)
                .isolateUnderlyingSemantics(hidden = overlayVisible),
            content = content,
        )
        if (overlayVisible) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .blockOverlayTouchThrough(),
            )
            val baseOverlayModifier = Modifier
                .fillMaxSize()
                .semantics { isTraversalGroup = true }
            val taggedModifier = if (overlayTestTag != null) {
                baseOverlayModifier.testTag(overlayTestTag)
            } else {
                baseOverlayModifier
            }
            Box(
                modifier = taggedModifier,
                content = overlay,
            )
        }
    }
}

internal fun Modifier.blockOverlayTouchThrough(): Modifier =
    this.pointerInput(Unit) {
        awaitPointerEventScope {
            while (true) {
                val event = awaitPointerEvent(PointerEventPass.Main)
                event.changes.forEach { change ->
                    if (!change.isConsumed) change.consume()
                }
            }
        }
    }

internal fun Modifier.isolateUnderlyingSemantics(hidden: Boolean): Modifier =
    if (hidden) {
        this.clearAndSetSemantics { hideFromAccessibility() }
    } else {
        this
    }

/**
 * Tracks filter transitions so that closing an overlay or recomposing with the same filter
 * never resets scroll position, while an actual user-initiated filter change explicitly resets to top.
 */
internal class FilterScrollResetTracker<T>(initialFilter: T) {
    var lastFilter: T = initialFilter
        private set

    fun shouldResetOnFilter(currentFilter: T): Boolean {
        if (currentFilter == lastFilter) return false
        lastFilter = currentFilter
        return true
    }
}
