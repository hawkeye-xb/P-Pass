package com.hawkeyexb.ppass.ui

import android.graphics.Bitmap
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.LocalFirstLoader
import com.hawkeyexb.ppass.backup.LocalFirstOriginals
import com.hawkeyexb.ppass.backup.LocalSourceIndex
import com.hawkeyexb.ppass.backup.OriginalReader
import com.hawkeyexb.ppass.proto.AlbumSummary
import com.hawkeyexb.ppass.proto.AssetMeta
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * #2253 & #2310 INV-1..4 / INV-6：真 Compose 渲染与交互断言测试（非空壳）。
 */
@RunWith(AndroidJUnit4::class)
class AlbumsScreenComposeTest {

    @get:Rule
    val compose = createComposeRule()

    private val ctx get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun stubLocalMedia(): LocalFirstLoader<Bitmap> = LocalFirstLoader(
        local = LocalFirstOriginals(
            reader = object : OriginalReader<Bitmap> {
                override suspend fun thumb(uri: String, sourceVersion: String, maxPx: Int): Bitmap? = null
                override suspend fun copy(uri: String, sourceVersion: String, dest: File): Boolean = false
            },
            loadIndex = { LocalSourceIndex.EMPTY },
        ),
        remoteThumb = { _, _ -> null },
        remoteDownload = { _, _ -> },
    )

    @Test
    fun my_albums_section_header_renders_subtitle_and_triggers_backup_scope_callback() {
        var openScopeCalls = 0
        compose.setContent {
            PPTheme {
                MyAlbumsSectionHeader(onOpenBackupScope = { openScopeCalls++ })
            }
        }

        compose.onNodeWithText(ctx.getString(R.string.albums_section_mine)).assertIsDisplayed()
        compose.onNodeWithTag("albums_mine_subtitle").assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.albums_mine_readonly_hint)).assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.backup_scope)).assertIsDisplayed()
        compose.onNodeWithText("›").assertIsDisplayed()

        compose.onNodeWithTag("albums_mine_scope_btn").assertIsDisplayed().performClick()
        assertEquals("点击「备份范围 ›」必须触发 onOpenBackupScope 回调", 1, openScopeCalls)
    }

    @Test
    fun empty_album_cover_tiles_render_distinguished_placeholders_for_shared_and_source() {
        val shared = AlbumSummary(albumId = "s1", kind = ALBUM_KIND_SHARED, name = "Family Trip", itemCount = 0)
        val source = AlbumSummary(albumId = "m1", kind = ALBUM_KIND_SOURCE, name = "Camera", itemCount = 0)
        compose.setContent {
            PPTheme {
                androidx.compose.foundation.layout.Column {
                    AlbumCoverTile(album = shared, loader = null, onClick = {})
                    AlbumCoverTile(album = source, loader = null, onClick = {})
                }
            }
        }

        compose.onNodeWithTag("album_cover_placeholder_shared", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("album_cover_placeholder_source", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("Family Trip").assertIsDisplayed()
        compose.onNodeWithText("Camera").assertIsDisplayed()
    }

    @Test
    fun album_detail_top_bar_shows_plus_and_overflow_menu_with_select_rename_delete() {
        var addClicks = 0
        var selectClicks = 0
        var renameClicks = 0
        var deleteClicks = 0
        val perms = AlbumPermissions(
            isShared = true,
            isOnline = true,
            canAddItems = true,
            canRename = true,
            canDelete = true,
            isCreator = true,
        )
        compose.setContent {
            PPTheme {
                AlbumDetailTopBar(
                    title = "Trip 2026",
                    perms = perms,
                    hasItems = true,
                    multiSelectActive = false,
                    onBackOrCancel = {},
                    onCancelMultiSelect = {},
                    onEnterMultiSelect = { selectClicks++ },
                    onAddPhotos = { addClicks++ },
                    onRename = { renameClicks++ },
                    onDelete = { deleteClicks++ },
                )
            }
        }

        compose.onNodeWithTag("album_detail_add_btn").assertIsDisplayed().performClick()
        assertEquals(1, addClicks)
        // 「选择」「重命名」「删除」不能平铺暴露在顶栏上
        compose.onAllNodesWithText(ctx.getString(R.string.batch_select_action)).assertCountEquals(0)
        compose.onAllNodesWithText(ctx.getString(R.string.albums_rename_action)).assertCountEquals(0)
        compose.onAllNodesWithText(ctx.getString(R.string.albums_delete_action)).assertCountEquals(0)

        compose.onNodeWithTag("album_detail_more_btn").assertIsDisplayed().performClick()
        compose.onNodeWithTag("album_detail_menu_rename").assertIsDisplayed()
        compose.onNodeWithTag("album_detail_menu_delete").assertIsDisplayed()
        compose.onNodeWithTag("album_detail_menu_select").assertIsDisplayed().performClick()
        assertEquals(1, selectClicks)
        assertEquals(0, renameClicks)
        assertEquals(0, deleteClicks)
    }

    @Test
    fun shared_album_picker_sheet_content_has_no_cancel_button_and_picks_album() {
        val albums = listOf(
            AlbumSummary(albumId = "s1", kind = ALBUM_KIND_SHARED, name = "Kyoto", itemCount = 12),
            AlbumSummary(albumId = "s2", kind = ALBUM_KIND_SHARED, name = "Family", itemCount = 34),
        )
        var pickedId: String? = null
        compose.setContent {
            PPTheme {
                SharedAlbumPickerSheetContent(
                    sharedAlbums = albums,
                    maxHeightDp = 464,
                    onPick = { pickedId = it.albumId },
                )
            }
        }

        compose.onNodeWithTag("shared_album_picker_sheet").assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.albums_picker_title)).assertIsDisplayed()
        compose.onAllNodesWithText(ctx.getString(R.string.batch_cancel_action)).assertCountEquals(0)
        compose.onNodeWithTag("shared_album_picker_item_s2").assertIsDisplayed().performClick()
        assertEquals("s2", pickedId)
    }

    @Test
    fun batch_action_bar_displays_progress_status_and_disables_buttons_while_busy() {
        compose.setContent {
            PPTheme {
                BatchActionBar(
                    selectedCount = 5,
                    busy = true,
                    busyStatus = BatchBusyStatus.Saving(completed = 2, total = 10),
                    showAddToAlbum = true,
                    addToAlbumEnabled = true,
                    showRemoveFromAlbum = false,
                    onSave = {},
                    onShare = {},
                )
            }
        }

        compose.onNodeWithTag("batch_busy_indicator").assertIsDisplayed()
        compose.onNodeWithTag("batch_busy_text").assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.batch_saving_progress, 2, 10)).assertIsDisplayed()
        compose.onNodeWithTag("batch_btn_save").assertIsNotEnabled()
        compose.onNodeWithTag("batch_btn_share").assertIsNotEnabled()
        compose.onNodeWithTag("batch_btn_add_album").assertIsNotEnabled()
    }

    @Test
    fun add_photos_sheet_filters_existing_hashes_renders_portrait_video_and_triggers_paging() {
        val already250th = "h-250".padEnd(64, 'a')
        val portraitVideo = AssetMeta(
            hash = "v-9x16".padEnd(64, 'b'),
            mediaType = "video/mp4",
            width = 1080,
            height = 1920,
            durationMs = 12_000L,
        )
        val landscapePhoto = AssetMeta(
            hash = "p-16x9".padEnd(64, 'c'),
            mediaType = "image/jpeg",
            width = 1920,
            height = 1080,
        )
        val existingAsset = AssetMeta(hash = already250th, mediaType = "image/jpeg", width = 1000, height = 1000)
        var loadMoreCalls = 0
        var confirmed: List<String> = emptyList()

        compose.setContent {
            PPTheme {
                AddPhotosToAlbumSheetContent(
                    candidates = listOf(existingAsset, portraitVideo, landscapePhoto),
                    existingState = ExistingAlbumHashesState.Ready(setOf(already250th)),
                    loadingMore = false,
                    hasMoreCandidates = true,
                    localMedia = stubLocalMedia(),
                    localNodeId = null,
                    onLoadMore = { loadMoreCalls++ },
                    onDismiss = {},
                    onConfirm = { confirmed = it },
                )
            }
        }

        compose.onNodeWithTag("add_photos_sheet").assertIsDisplayed()
        compose.onNodeWithText("0:12").assertIsDisplayed()
        compose.onAllNodesWithTag("selectable_thumb_${already250th.take(12)}").assertCountEquals(0)
        compose.onNodeWithTag("selectable_thumb_${landscapePhoto.hash.take(12)}").performClick()
        compose.onNodeWithTag("add_photos_confirm_btn").performClick()
        compose.runOnIdle {
            assertEquals(listOf(landscapePhoto.hash), confirmed)
        }
        compose.onAllNodesWithTag("add_photos_pager").assertCountEquals(1)
        assertEquals(1, loadMoreCalls)
    }

    @Test
    fun add_photos_sheet_blocks_confirm_and_shows_retry_on_incomplete_hashes() {
        val candidate = AssetMeta(hash = "cand-1".padEnd(64, 'd'), mediaType = "image/jpeg", width = 1000, height = 1000)
        var existingState by mutableStateOf<ExistingAlbumHashesState>(ExistingAlbumHashesState.Ready(emptySet()))
        var retryExistingCalls = 0
        var confirmed: List<String> = emptyList()

        compose.setContent {
            PPTheme {
                AddPhotosToAlbumSheetContent(
                    candidates = listOf(candidate),
                    existingState = existingState,
                    loadingMore = false,
                    hasMoreCandidates = false,
                    localMedia = stubLocalMedia(),
                    localNodeId = null,
                    onRetryExisting = { retryExistingCalls++ },
                    onLoadMore = {},
                    onDismiss = {},
                    onConfirm = { confirmed = it },
                )
            }
        }
        // 先在 Ready 态选中 1 张照片，确认「确定」按钮可用
        compose.onNodeWithTag("selectable_thumb_${candidate.hash.take(12)}").performClick()
        compose.onNodeWithTag("add_photos_confirm_btn").assertIsEnabled()

        // 切到 Incomplete 后，即使已有选中项，「确定」按钮必须立刻变为禁用且不能提交
        compose.runOnIdle {
            existingState = ExistingAlbumHashesState.Incomplete(
                partialHashes = emptySet(),
                reason = AlbumHashesIncompleteReason.FETCH_FAILED,
            )
        }
        compose.onNodeWithTag("add_photos_confirm_btn").assertIsNotEnabled()
        assertEquals(emptyList<String>(), confirmed)
        compose.onNodeWithTag("add_photos_retry_existing_btn").assertIsDisplayed().performClick()
        assertEquals(1, retryExistingCalls)
    }

    @Test
    fun add_photos_sheet_shows_retry_on_load_more_failure() {
        val candidate = AssetMeta(hash = "cand-1".padEnd(64, 'd'), mediaType = "image/jpeg", width = 1000, height = 1000)
        var retryMoreCalls = 0

        compose.setContent {
            PPTheme {
                AddPhotosToAlbumSheetContent(
                    candidates = listOf(candidate),
                    existingState = ExistingAlbumHashesState.Ready(setOf(candidate.hash)),
                    loadingMore = false,
                    hasMoreCandidates = true,
                    loadMoreFailed = true,
                    localMedia = stubLocalMedia(),
                    localNodeId = null,
                    onLoadMore = { retryMoreCalls++ },
                    onDismiss = {},
                    onConfirm = {},
                )
            }
        }
        compose.onAllNodesWithText(ctx.getString(R.string.albums_add_photos_all_added)).assertCountEquals(0)
        assertEquals(0, retryMoreCalls)
        compose.onNodeWithTag("add_photos_retry_more_btn").assertIsDisplayed().performClick()
        assertEquals(1, retryMoreCalls)
    }

    @Test
    fun photos_pager_footer_shows_retry_button_and_invokes_callback_on_failure() {
        var retryClicks = 0
        compose.setContent {
            PPTheme {
                PhotosPagerFooter(
                    appendFailed = true,
                    onRetry = { retryClicks++ },
                )
            }
        }
        compose.onNodeWithTag("photos_pager_retry_row").assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.albums_op_failed)).assertIsDisplayed()
        compose.onNodeWithTag("photos_pager_retry_btn").assertIsDisplayed().performClick()
        assertEquals(1, retryClicks)
    }

    @Test
    fun album_detail_busy_bar_displays_adding_to_album_progress_outside_multiselect() {
        compose.setContent {
            PPTheme {
                AlbumDetailBusyBar(busyStatus = BatchBusyStatus.AddingToAlbum)
            }
        }
        compose.onNodeWithTag("album_detail_busy_bar").assertIsDisplayed()
        compose.onNodeWithTag("album_detail_busy_indicator").assertIsDisplayed()
        compose.onNodeWithTag("album_detail_busy_text").assertIsDisplayed()
        compose.onNodeWithText(ctx.getString(R.string.batch_adding_to_album)).assertIsDisplayed()
    }
}
