package com.hawkeyexb.ppass.ui

import com.hawkeyexb.ppass.backup.cleanup.CleanupAbort
import com.hawkeyexb.ppass.backup.cleanup.CleanupCandidate
import com.hawkeyexb.ppass.backup.cleanup.CleanupFailure
import com.hawkeyexb.ppass.backup.cleanup.CleanupIneligibleReason
import com.hawkeyexb.ppass.backup.cleanup.CleanupLocalPool
import com.hawkeyexb.ppass.backup.cleanup.CleanupOrigin
import com.hawkeyexb.ppass.backup.cleanup.CleanupProjection
import com.hawkeyexb.ppass.backup.cleanup.DeviceRemovalController
import com.hawkeyexb.ppass.backup.cleanup.DeviceRemovalEvent
import com.hawkeyexb.ppass.backup.cleanup.DeviceRemovalNoticeKind
import com.hawkeyexb.ppass.backup.cleanup.SafeCleanupExecutor
import com.hawkeyexb.ppass.backup.cleanup.TrashLaunchOutcome
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.AssetVerifyPresentReply
import com.hawkeyexb.ppass.proto.VerifyBinding
import java.util.Locale
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * `#2369`（INV-1..4）+ `#2370`（INV-1..4）Android 端真实行为单测（无源码字符串假测试、无 sleep 门闩）。
 */
@OptIn(ExperimentalCoroutinesApi::class)
class ViewerRedesignAndDeviceRemovalTest {

    private val localHash = "a".repeat(64)
    private val localHash2 = "b".repeat(64)
    private val remoteHash = "c".repeat(64)
    private val folderHash = "d".repeat(64)
    private val testBinding = VerifyBinding(
        pairingId = "pair-1",
        libraryId = "0123456789abcdef0123456789abcdef",
        daemonInstanceId = "fedcba9876543210fedcba9876543210",
        rootFingerprint = "aa".repeat(32),
    )

    private fun sampleCandidate(
        mediaId: Long,
        hash: String,
        bytes: Long = 4_200_000L,
    ): CleanupCandidate = CleanupCandidate(
        mediaId = mediaId,
        bucketId = 100L,
        uri = "content://media/external/images/media/$mediaId",
        contentHash = hash,
        bytes = bytes,
        sourceVersion = "v1",
        protectAnchorMs = 1_700_000_000_000L,
        takenAtMs = 1_700_000_000_000L,
        isFavorite = false,
        origin = CleanupOrigin.BACKUP_LEDGER,
        mimeType = "image/jpeg",
    )

    private fun samplePool(): CleanupLocalPool = CleanupLocalPool(
        eligibleCandidates = listOf(
            sampleCandidate(1L, localHash, 4_200_000L),
            sampleCandidate(2L, localHash2, 2_100_000L),
        ),
        ineligibleReasonsByHash = mapOf(
            folderHash to CleanupIneligibleReason.FOLDER_SOURCE,
        ),
        capturedAtMs = 1_700_000_000_000L,
    )

    // ── #2369 INV-1 & INV-2 ──────────────────────────────────────────────

    @Test
    fun inv1_single_tap_toggles_immersive_chrome_visibility() {
        assertFalse(toggleViewerChrome(true))
        assertTrue(toggleViewerChrome(false))
    }

    @Test
    fun inv2_compact_date_shows_only_month_day_without_redundant_attribution() {
        val dateText = viewerCompactDateText(takenAtSeconds = 1_733_702_400L, locale = Locale.US)
        assertTrue("精简日期必须为 MM-dd 格式：$dateText", Regex("^\\d{2}-\\d{2}$").matches(dateText))
        assertFalse("顶栏不得包含冗余来源文字", dateText.contains("手机") || dateText.contains("phone"))
    }

    // ── #2369 INV-3 & #2370 INV-2/INV-4 ──────────────────────────────────

    @Test
    fun inv3_viewer_more_menu_mutually_switches_save_and_remove_by_local_eligibility() {
        val projection = CleanupProjection(samplePool(), osSupported = true)

        // 仅在电脑 → 存回手机相册
        assertEquals(
            ViewerPrimaryMenuAction.SaveToGallery,
            projectViewerPrimaryMenuAction(
                onLocalDevice = false,
                eligibility = projection.eligibilityForHash(remoteHash),
                osSupported = true,
            ),
        )

        // 本机与电脑且可安全移除 → 仅从手机移除（腾出 X MB）
        assertEquals(
            ViewerPrimaryMenuAction.RemoveFromPhone(4_200_000L),
            projectViewerPrimaryMenuAction(
                onLocalDevice = true,
                eligibility = projection.eligibilityForHash(localHash),
                osSupported = true,
            ),
        )

        // 本机持有但属素材文件夹 → 绝不展示移除，也不重复展示存回
        assertEquals(
            ViewerPrimaryMenuAction.None,
            projectViewerPrimaryMenuAction(
                onLocalDevice = true,
                eligibility = projection.eligibilityForHash(folderHash),
                osSupported = true,
            ),
        )

        // Android API < 30 → 严格不提供移除入口
        val unsupportedProjection = CleanupProjection(samplePool(), osSupported = false)
        assertEquals(
            ViewerPrimaryMenuAction.None,
            projectViewerPrimaryMenuAction(
                onLocalDevice = true,
                eligibility = unsupportedProjection.eligibilityForHash(localHash),
                osSupported = false,
            ),
        )
    }

    // ── #2369 INV-4 ──────────────────────────────────────────────────────

    @Test
    fun inv4_bottom_info_line_deduplicates_source_and_shows_storage_and_dimensions() {
        val asset = AssetMeta(
            hash = localHash,
            mediaType = "image/jpeg",
            width = 4032,
            height = 3024,
            bytes = 4_200_000L,
            srcDevice = "dev-family",
            sourceCount = 1,
        )

        val onPhoneLine = buildViewerBottomInfoText(
            asset = asset,
            isMine = false,
            onLocalDevice = true,
            releasableBytes = 4_200_000L,
            thisDeviceLabel = "本机",
            otherDeviceLabel = "家人设备",
            formatBytes = { "4.2 MB" },
            formatOnPhone = { "电脑已存好 · 仍占手机 $it" },
            onPhonePlain = "电脑已存好 · 手机有副本",
            notOnPhone = "电脑已存好 · 不占手机空间",
            formatMoreSources = { "等 $it 台设备" },
        )
        assertEquals("电脑已存好 · 仍占手机 4.2 MB · 家人设备 · 4032×3024", onPhoneLine)

        val remoteOnlyLine = buildViewerBottomInfoText(
            asset = asset,
            isMine = false,
            onLocalDevice = false,
            releasableBytes = 0L,
            thisDeviceLabel = "本机",
            otherDeviceLabel = "家人设备",
            formatBytes = { "4.2 MB" },
            formatOnPhone = { "电脑已存好 · 仍占手机 $it" },
            onPhonePlain = "电脑已存好 · 手机有副本",
            notOnPhone = "电脑已存好 · 不占手机空间",
            formatMoreSources = { "等 $it 台设备" },
        )
        assertEquals("电脑已存好 · 不占手机空间 · 家人设备 · 4032×3024", remoteOnlyLine)
    }

    @Test
    fun inv4_compact_original_button_strictly_obeys_orthogonal_cache_and_local_rules() {
        // 纯远端 1440 态 → 展示紧凑「原图」入口
        val remote1440 = projectViewerOriginalState(
            PageAssetState(
                assetHash = remoteHash,
                inSystemGallery = false,
                displaySource = ViewerDisplaySource.PREVIEW_1440,
            ),
        )
        assertTrue(remote1440.showViewOriginalButton)

        // 命中 L2 桶 4 原图缓存 → 自动隐藏
        val bucket4Hit = projectViewerOriginalState(
            PageAssetState(
                assetHash = remoteHash,
                inSystemGallery = false,
                displaySource = ViewerDisplaySource.LOCAL_ORIGINAL,
                originalHandle = OriginalHandle.CachedFile("/cache/orig.jpg"),
            ),
        )
        assertFalse(bucket4Hit.showViewOriginalButton)

        // 命中 L1 本机相册 → 自动隐藏
        val localHit = projectViewerOriginalState(
            PageAssetState(
                assetHash = localHash,
                inSystemGallery = true,
                displaySource = ViewerDisplaySource.LOCAL_ORIGINAL,
                originalHandle = OriginalHandle.LocalUri("content://media/external/images/media/1"),
            ),
        )
        assertFalse(localHit.showViewOriginalButton)
    }

    // ── #2370 INV-1 ──────────────────────────────────────────────────────

    @Test
    fun inv1_grid_on_device_phone_badge_only_appears_in_multiselect_for_eligible_items() {
        val projection = CleanupProjection(samplePool(), osSupported = true)

        // 平时浏览网格：0 状态角标
        assertFalse(
            shouldShowOnDeviceRemovableBadge(
                selectionActive = false,
                osSupported = true,
                eligibility = projection.eligibilityForHash(localHash),
            ),
        )

        // 进入多选：本机可安全移除项亮手机小图标
        assertTrue(
            shouldShowOnDeviceRemovableBadge(
                selectionActive = true,
                osSupported = true,
                eligibility = projection.eligibilityForHash(localHash),
            ),
        )

        // 纯远端与素材文件夹在多选期都不亮标
        assertFalse(
            shouldShowOnDeviceRemovableBadge(
                selectionActive = true,
                osSupported = true,
                eligibility = projection.eligibilityForHash(remoteHash),
            ),
        )
        assertFalse(
            shouldShowOnDeviceRemovableBadge(
                selectionActive = true,
                osSupported = true,
                eligibility = projection.eligibilityForHash(folderHash),
            ),
        )

        // Android API < 30：始终不亮标
        assertFalse(
            shouldShowOnDeviceRemovableBadge(
                selectionActive = true,
                osSupported = false,
                eligibility = CleanupProjection(samplePool(), osSupported = false).eligibilityForHash(localHash),
            ),
        )
    }

    // ── #2370 INV-2 / INV-3 / INV-4 (L2+L3 完整闭环行为测试) ──────────────

    @Test
    fun inv2_inv3_mixed_selection_filters_remote_and_folder_then_executes_l3_and_unbinds() {
        runTest {
            val releasedBatches = mutableListOf<List<CleanupCandidate>>()
            var trashLaunchedCount = 0
            val systemResultGate = CompletableDeferred<TrashLaunchOutcome>()

            val controller = DeviceRemovalController<List<String>>(
                sdkInt = 34,
                scope = this,
                loadPool = { samplePool() },
                executorFactory = {
                    SafeCleanupExecutor<List<String>>(
                        sdkInt = 34,
                        checkCapability = {},
                        verifyBatch = { hashes, _ ->
                            AssetVerifyPresentReply(verified = hashes, missing = emptyList(), binding = testBinding)
                        },
                        submit = { uris -> uris },
                        launch = { batchLaunch ->
                            assertNull(batchLaunch.finalHandoffCheck())
                            trashLaunchedCount++
                            systemResultGate.await()
                        },
                        probeTrashedIds = { ids -> ids.toSet() },
                        release = { batch -> releasedBatches += batch },
                    )
                },
                settlementScope = this,
            )
            controller.refreshPoolAndAwait()

            // 混选：1 张本机已确认 + 1 张纯远端 + 1 张素材文件夹
            assertTrue(controller.requestBatch(listOf(localHash, remoteHash, folderHash), isOnline = true))
            val confirm = controller.pendingConfirm.value
            assertNotNull(confirm)
            assertEquals(3, confirm!!.requestedCount)
            assertEquals(1, confirm.candidates.size)
            assertEquals(2, confirm.skippedCount)
            assertEquals(localHash, confirm.candidates.single().contentHash)

            // 确认后等待宿主系统弹窗挂起，再模拟用户在系统回收站弹窗点击「允许」
            controller.confirmRemoval()
            advanceUntilIdle()
            assertEquals("系统回收站弹窗应经宿主挂起等待确认", 1, trashLaunchedCount)
            systemResultGate.complete(TrashLaunchOutcome.Approved)
            controller.joinActiveWork()
            advanceUntilIdle()

            assertEquals(1, trashLaunchedCount)
            assertEquals(1, releasedBatches.size)
            assertEquals(listOf(localHash), releasedBatches.single().map { it.contentHash })

            val event = controller.event.value as? DeviceRemovalEvent.Removed
            assertNotNull(event)
            assertEquals(1, event!!.removedCount)
            assertEquals(4_200_000L, event.freedBytes)

            // 零延迟解绑后，L2 投影立即将该项标记为不可再移除，且单张菜单自动切回「存回手机相册」
            val afterElig = controller.projection.value.eligibilityForHash(localHash)
            assertFalse(afterElig.isEligible)
            assertEquals(
                ViewerPrimaryMenuAction.SaveToGallery,
                projectViewerPrimaryMenuAction(onLocalDevice = false, eligibility = afterElig, osSupported = true),
            )
            // 另一张未删的本机照片不受影响
            assertTrue(controller.projection.value.eligibilityForHash(localHash2).isEligible)
        }
    }

    @Test
    fun inv3_system_trash_cancel_with_zero_removed_emits_cancelled_without_ledger_commit() {
        runTest {
            var releaseCalls = 0
            val systemResultGate = CompletableDeferred<TrashLaunchOutcome>()
            val controller = DeviceRemovalController<List<String>>(
                sdkInt = 34,
                scope = this,
                loadPool = { samplePool() },
                executorFactory = {
                    SafeCleanupExecutor<List<String>>(
                        sdkInt = 34,
                        checkCapability = {},
                        verifyBatch = { hashes, _ ->
                            AssetVerifyPresentReply(verified = hashes, missing = emptyList(), binding = testBinding)
                        },
                        submit = { uris -> uris },
                        launch = { systemResultGate.await() },
                        probeTrashedIds = { ids -> ids.toSet() },
                        release = { releaseCalls++ },
                    )
                },
                settlementScope = this,
            )
            controller.refreshPoolAndAwait()

            assertTrue(controller.requestSingle(localHash, isOnline = true))
            controller.confirmRemoval()
            advanceUntilIdle()

            // 用户在系统 30 天回收站弹窗点取消
            systemResultGate.complete(TrashLaunchOutcome.Cancelled)
            controller.joinActiveWork()
            advanceUntilIdle()

            assertEquals(0, releaseCalls)
            assertEquals(
                DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.CANCELLED),
                controller.event.value,
            )
            // 取消后照片仍保留在本机，L2 资格不变
            assertTrue(controller.projection.value.eligibilityForHash(localHash).isEligible)
        }
    }

    @Test
    fun inv3_offline_or_verify_failure_is_fail_closed_with_zero_trash_calls() {
        runTest {
            var trashCalls = 0
            val controller = DeviceRemovalController<List<String>>(
                sdkInt = 34,
                scope = this,
                loadPool = { samplePool() },
                executorFactory = {
                    SafeCleanupExecutor<List<String>>(
                        sdkInt = 34,
                        checkCapability = {},
                        verifyBatch = { _, _ -> throw CleanupAbort(CleanupFailure.DISCONNECTED, "offline") },
                        submit = { uris -> uris },
                        launch = {
                            trashCalls++
                            TrashLaunchOutcome.Approved
                        },
                        probeTrashedIds = { ids -> ids.toSet() },
                        release = {},
                    )
                },
                settlementScope = this,
            )
            controller.refreshPoolAndAwait()

            // 离线直接前置拦截
            assertFalse(controller.requestSingle(localHash, isOnline = false))
            assertEquals(DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.OFFLINE), controller.event.value)
            controller.consumeEvent()

            // 提交中途断连：Fail-Closed，0 次回收站调用
            assertTrue(controller.requestSingle(localHash, isOnline = true))
            controller.confirmRemoval()
            controller.joinActiveWork()
            advanceUntilIdle()

            assertEquals(0, trashCalls)
            assertEquals(DeviceRemovalEvent.Notice(DeviceRemovalNoticeKind.OFFLINE), controller.event.value)
            assertTrue(controller.projection.value.eligibilityForHash(localHash).isEligible)
        }
    }

    @Test
    fun inv3_partial_verification_requires_second_confirmation_before_trash() {
        runTest {
            var trashLaunched = 0
            val released = mutableListOf<String>()
            val systemResultGate = CompletableDeferred<TrashLaunchOutcome>()
            val controller = DeviceRemovalController<List<String>>(
                sdkInt = 34,
                scope = this,
                loadPool = { samplePool() },
                executorFactory = {
                    SafeCleanupExecutor<List<String>>(
                        sdkInt = 34,
                        checkCapability = {},
                        verifyBatch = { hashes, _ ->
                            // 仅 localHash 存在电脑，localHash2 缺失
                            AssetVerifyPresentReply(
                                verified = hashes.filter { it == localHash },
                                missing = hashes.filter { it != localHash },
                                binding = testBinding,
                            )
                        },
                        submit = { uris -> uris },
                        launch = {
                            trashLaunched++
                            systemResultGate.await()
                        },
                        probeTrashedIds = { ids -> ids.toSet() },
                        release = { batch -> released += batch.map { it.contentHash } },
                    )
                },
                settlementScope = this,
            )
            controller.refreshPoolAndAwait()

            assertTrue(controller.requestBatch(listOf(localHash, localHash2), isOnline = true))
            controller.confirmRemoval()
            controller.joinActiveWork()
            advanceUntilIdle()

            // 部分缺失时绝不静默删，必须进入二次确认
            assertEquals(0, trashLaunched)
            val partial = controller.pendingPartial.value
            assertNotNull(partial)
            assertEquals(1, partial!!.skipped)
            assertEquals(listOf(localHash), partial.verified.map { it.contentHash })
            assertEquals(testBinding, partial.binding)

            // 用户确认移出其余 1 张（复用 planBinding，经第 1 批强绑定复核后拉起系统弹窗）
            controller.confirmPartialRemoval()
            advanceUntilIdle()
            systemResultGate.complete(TrashLaunchOutcome.Approved)
            controller.joinActiveWork()
            advanceUntilIdle()

            assertEquals(1, trashLaunched)
            assertEquals(listOf(localHash), released)
            assertNull(controller.pendingPartial.value)
            assertFalse(controller.projection.value.eligibilityForHash(localHash).isEligible)
            assertTrue(controller.projection.value.eligibilityForHash(localHash2).isEligible)
        }
    }

    @Test
    fun inv4_android_api_below_30_strictly_blocks_all_removal_entries() {
        runTest {
            var poolLoaded = 0
            val controller = DeviceRemovalController<List<String>>(
                sdkInt = 29,
                scope = this,
                loadPool = {
                    poolLoaded++
                    samplePool()
                },
                executorFactory = { error("API < 30 不得创建回收站执行器") },
                settlementScope = this,
            )
            controller.refreshPoolAndAwait()

            assertFalse(controller.isOsSupported)
            assertEquals(0, poolLoaded)
            assertFalse(controller.requestSingle(localHash, isOnline = true))
            assertFalse(controller.requestBatch(listOf(localHash), isOnline = true))
            assertNull(controller.pendingConfirm.value)
            assertEquals(
                CleanupIneligibleReason.UNSUPPORTED_OS,
                controller.projection.value.eligibilityForHash(localHash).ineligibleReason,
            )
        }
    }

    @Test
    fun bottom_info_bar_locks_fixed_height_larger_than_compact_original_button() {
        assertEquals(40, VIEWER_BOTTOM_INFO_BAR_HEIGHT_DP)
        assertEquals(28, VIEWER_COMPACT_ORIGINAL_BUTTON_HEIGHT_DP)
        assertTrue(
            "原图按钮高度必须严格小于底栏固定行高，确保显隐切换 0 抖动",
            VIEWER_COMPACT_ORIGINAL_BUTTON_HEIGHT_DP < VIEWER_BOTTOM_INFO_BAR_HEIGHT_DP,
        )
    }

    @Test
    fun video_cover_supports_immersive_while_ready_playback_hides_bottom_and_locks_top_bar() {
        // 1) 视频封面态（未点击播放）：显示底栏并支持单击切换沉浸隐藏
        val coverVisible = projectVideoViewerChrome(chromeVisible = true, isVideoReady = false)
        assertTrue(coverVisible.topChromeVisible)
        assertTrue(coverVisible.bottomChromeVisible)
        assertEquals(0, coverVisible.stageTopPaddingDp)

        val coverImmersive = projectVideoViewerChrome(chromeVisible = false, isVideoReady = false)
        assertFalse(coverImmersive.topChromeVisible)
        assertFalse(coverImmersive.bottomChromeVisible)
        assertEquals(0, coverImmersive.stageTopPaddingDp)

        // 2) 进入活跃视频播放态（VideoPhase.Ready）：底栏强制隐藏（0 遮挡原生播控），顶栏强制可见且留出顶栏安全高度
        val playingFromVisible = projectVideoViewerChrome(chromeVisible = true, isVideoReady = true)
        assertTrue(playingFromVisible.topChromeVisible)
        assertFalse(playingFromVisible.bottomChromeVisible)
        assertEquals(VIEWER_TOP_CHROME_HEIGHT_DP, playingFromVisible.stageTopPaddingDp)

        // 3) 即使从沉浸隐藏态（chromeVisible = false）进入播放，返回键所在顶栏也强制可见，绝不被困
        val playingFromImmersive = projectVideoViewerChrome(chromeVisible = false, isVideoReady = true)
        assertTrue("从沉浸隐藏态进入视频播放时顶栏返回键必须强制可见", playingFromImmersive.topChromeVisible)
        assertFalse("视频播放态必须隐藏底栏信息条，防止压住原生播控条", playingFromImmersive.bottomChromeVisible)
        assertEquals(VIEWER_TOP_CHROME_HEIGHT_DP, playingFromImmersive.stageTopPaddingDp)
    }

    @Test
    fun batch_action_bar_narrow_screen_padding_budget_prevents_four_button_truncation() {
        assertEquals(6, BATCH_BAR_BUTTON_HORIZONTAL_PADDING_DP)
        assertEquals(4, BATCH_BAR_BUTTON_VERTICAL_PADDING_DP)
        assertEquals(48, BATCH_BAR_BUTTON_MIN_WIDTH_DP)
        // 360dp 窄屏减去左右各 8dp 边距余 344dp；4 按钮水平内边距总和仅 4 * 12 = 48dp，留足 296dp 给中英文标签
        val availableWidthDp = 360 - 8 * 2
        val totalHorizontalPaddingDp = 4 * (BATCH_BAR_BUTTON_HORIZONTAL_PADDING_DP * 2)
        assertTrue(
            "360dp 窄屏 4 按钮扣除内边距后剩余文本宽度应 >= 280dp",
            availableWidthDp - totalHorizontalPaddingDp >= 280,
        )
    }

    @Test
    fun ledger_failure_after_trash_preserves_removed_count_and_flags_ledger_failed() {
        runTest {
            val controller = DeviceRemovalController<List<String>>(
                sdkInt = 34,
                scope = this,
                loadPool = { samplePool() },
                executorFactory = {
                    SafeCleanupExecutor<List<String>>(
                        sdkInt = 34,
                        checkCapability = {},
                        verifyBatch = { hashes, _ ->
                            AssetVerifyPresentReply(verified = hashes, missing = emptyList(), binding = testBinding)
                        },
                        submit = { uris -> uris },
                        launch = { TrashLaunchOutcome.Approved },
                        probeTrashedIds = { ids -> ids.toSet() },
                        release = { throw CleanupAbort(CleanupFailure.LEDGER_FAILED, "db locked") },
                    )
                },
                settlementScope = this,
            )
            controller.refreshPoolAndAwait()

            assertTrue(controller.requestSingle(localHash, isOnline = true))
            controller.confirmRemoval()
            controller.joinActiveWork()
            advanceUntilIdle()

            val event = controller.event.value as? DeviceRemovalEvent.Removed
            assertNotNull("已移入回收站但落账失败时必须保留 Removed 事件而非伪报未移除", event)
            assertEquals(1, event!!.removedCount)
            assertEquals(4_200_000L, event.freedBytes)
            assertTrue("落账失败必须透传 ledgerFailed = true 给界面提示", event.ledgerFailed)
            assertFalse(controller.projection.value.eligibilityForHash(localHash).isEligible)
        }
    }

    @Test
    fun cancel_pending_before_system_submit_clears_confirm_without_aborting_submitted_launch() {
        runTest {
            val systemResultGate = CompletableDeferred<TrashLaunchOutcome>()
            var launchEntered = false
            val controller = DeviceRemovalController<List<String>>(
                sdkInt = 34,
                scope = this,
                loadPool = { samplePool() },
                executorFactory = {
                    SafeCleanupExecutor<List<String>>(
                        sdkInt = 34,
                        checkCapability = {},
                        verifyBatch = { hashes, _ ->
                            AssetVerifyPresentReply(verified = hashes, missing = emptyList(), binding = testBinding)
                        },
                        submit = { uris -> uris },
                        launch = {
                            launchEntered = true
                            systemResultGate.await()
                        },
                        probeTrashedIds = { ids -> ids.toSet() },
                        release = {},
                    )
                },
                settlementScope = this,
            )
            controller.refreshPoolAndAwait()

            // 未提交系统前退出多选：清理确认弹窗
            assertTrue(controller.requestBatch(listOf(localHash), isOnline = true))
            assertNotNull(controller.pendingConfirm.value)
            controller.cancelPendingBeforeSystemSubmit()
            assertNull(controller.pendingConfirm.value)

            // 已交给系统回收站弹窗后退出多选：不伪造取消，继续等待宿主交付系统真实结果并完成结算
            assertTrue(controller.requestBatch(listOf(localHash), isOnline = true))
            controller.confirmRemoval()
            advanceUntilIdle()
            assertTrue("应已进入系统回收站等待", launchEntered)

            controller.cancelPendingBeforeSystemSubmit()
            systemResultGate.complete(TrashLaunchOutcome.Approved)
            controller.joinActiveWork()
            advanceUntilIdle()

            val removed = controller.event.value as? DeviceRemovalEvent.Removed
            assertNotNull(removed)
            assertEquals(1, removed!!.removedCount)
        }
    }

    @Test
    fun stale_refresh_pool_started_before_removal_does_not_overwrite_post_removal_projection() {
        runTest {
            val stalePoolGate = CompletableDeferred<CleanupLocalPool>()
            var loadCall = 0
            val controller = DeviceRemovalController<List<String>>(
                sdkInt = 34,
                scope = this,
                loadPool = {
                    loadCall++
                    if (loadCall == 1) {
                        samplePool()
                    } else {
                        try {
                            stalePoolGate.await()
                        } catch (_: kotlinx.coroutines.CancellationException) {
                            samplePool()
                        }
                    }
                },
                executorFactory = {
                    SafeCleanupExecutor<List<String>>(
                        sdkInt = 34,
                        checkCapability = {},
                        verifyBatch = { hashes, _ ->
                            AssetVerifyPresentReply(verified = hashes, missing = emptyList(), binding = testBinding)
                        },
                        submit = { uris -> uris },
                        launch = { TrashLaunchOutcome.Approved },
                        probeTrashedIds = { ids -> ids.toSet() },
                        release = {},
                    )
                },
                settlementScope = this,
            )
            controller.refreshPoolAndAwait()
            assertTrue(controller.projection.value.eligibilityForHash(localHash).isEligible)

            // 移除前启动一次慢扫描
            controller.refreshPool()
            advanceUntilIdle()

            // 完成移除并零延迟解绑 localHash
            assertTrue(controller.requestSingle(localHash, isOnline = true))
            controller.confirmRemoval()
            controller.joinActiveWork()
            advanceUntilIdle()

            assertFalse(controller.projection.value.eligibilityForHash(localHash).isEligible)

            // 放行移除前启动的旧扫描，旧结果绝不能覆盖刚移除后的新投影
            stalePoolGate.complete(samplePool())
            advanceUntilIdle()

            assertFalse(
                "移除前启动的旧扫描回写绝不得覆盖刚移除后的投影",
                controller.projection.value.eligibilityForHash(localHash).isEligible,
            )
            assertTrue(controller.projection.value.eligibilityForHash(localHash2).isEligible)
        }
    }

    @Test
    fun cancel_pending_before_system_submit_after_system_approval_completes_ledger_settlement() {
        runTest {
            val releaseStarted = CompletableDeferred<Unit>()
            val releaseFinish = CompletableDeferred<Unit>()
            var releaseCompleted = false

            val controller = DeviceRemovalController<List<String>>(
                sdkInt = 34,
                scope = this,
                loadPool = { samplePool() },
                executorFactory = {
                    SafeCleanupExecutor<List<String>>(
                        sdkInt = 34,
                        checkCapability = {},
                        verifyBatch = { hashes, _ ->
                            AssetVerifyPresentReply(verified = hashes, missing = emptyList(), binding = testBinding)
                        },
                        submit = { uris -> uris },
                        launch = { TrashLaunchOutcome.Approved },
                        probeTrashedIds = { ids -> ids.toSet() },
                        release = {
                            releaseStarted.complete(Unit)
                            releaseFinish.await()
                            releaseCompleted = true
                        },
                    )
                },
                settlementScope = this,
            )
            controller.refreshPoolAndAwait()

            assertTrue(controller.requestSingle(localHash, isOnline = true))
            controller.confirmRemoval()
            advanceUntilIdle()
            releaseStarted.await()

            // 落账阶段收到 cancelPendingBeforeSystemSubmit() 绝不得取消已批准的落账提交
            controller.cancelPendingBeforeSystemSubmit()
            releaseFinish.complete(Unit)
            controller.joinActiveWork()
            advanceUntilIdle()

            assertTrue("系统批准后的落账提交不得被 cancelPendingBeforeSystemSubmit 误取消", releaseCompleted)
            val removed = controller.event.value as? DeviceRemovalEvent.Removed
            assertNotNull(removed)
            assertEquals(1, removed!!.removedCount)
            assertFalse(controller.projection.value.eligibilityForHash(localHash).isEligible)
        }
    }
}
