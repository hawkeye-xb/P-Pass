package com.hawkeyexb.ppass.backup

import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.content.SharedPreferences
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.provider.MediaStore
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import com.hawkeyexb.ppass.backup.flow.EngineView
import com.hawkeyexb.ppass.backup.flow.FlowProjection
import com.hawkeyexb.ppass.backup.flow.GlobalState
import com.hawkeyexb.ppass.backup.flow.RemainingSnapshot
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.IdentityStore
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.ui.selectedExistingCount
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkStatic
import io.mockk.unmockkStatic
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(ExperimentalCoroutinesApi::class)
class BackupUiMediaObserverPerfTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private lateinit var filesDir: File
    private lateinit var context: Context
    private lateinit var resolver: ContentResolver
    private lateinit var scopePrefs: InMemorySharedPreferences
    private lateinit var imagesUri: Uri
    private lateinit var videoUri: Uri
    private val queries = mutableListOf<QueryRecord>()

    private data class QueryRecord(
        val uri: Uri?,
        val projection: List<String>?,
        val selection: String?,
        val selectionArgs: List<String>?,
    )

    @Before
    fun setUp() {
        PLog.sink = PLog.Sink { _, _, _ -> }
        queries.clear()
        filesDir = tmp.newFolder("app-files")
        context = mockk(relaxed = true)
        resolver = mockk(relaxed = true)
        scopePrefs = InMemorySharedPreferences()
        imagesUri = mockk(relaxed = true)
        videoUri = mockk(relaxed = true)
        every { imagesUri.toString() } returns "content://media/external/images/media"
        every { videoUri.toString() } returns "content://media/external/video/media"

        every { context.applicationContext } returns context
        every { context.filesDir } returns filesDir
        every { context.contentResolver } returns resolver
        every { context.getSharedPreferences(any(), any()) } returns scopePrefs

        mockkStatic(ContentUris::class)
        every { ContentUris.withAppendedId(any(), any()) } answers {
            val id = secondArg<Long>()
            mockk<Uri>(relaxed = true).also {
                every { it.toString() } returns "content://media/external/images/media/$id"
            }
        }
    }

    @After
    fun tearDown() {
        unmockkStatic(ContentUris::class)
        PLog.resetSink()
    }

    @Test
    fun `content_observer_registers_only_images_and_video_on_start_and_unregisters_on_stop`() = runTest {
        scopePrefs.put("bucket_ids", "100")
        stubBuckets(existingBuckets = setOf(100L), countPerBucket = 3)
        val registrar = FakeMediaChangeRegistrar()
        val gateway = FakeEngineGateway()
        val holder = createHolder(this, registrar, gateway)
        val lifecycle = LifecycleRegistry.createUnsafe(mockk<LifecycleOwner>(relaxed = true))
        lifecycle.addObserver(holder.lifecycleObserver())

        runCurrent()
        assertEquals("启动前未到 ON_START 不得注册 ContentObserver", 0, registrar.registerCalls)
        assertEquals("启动前未到 ON_START 不得查询 MediaStore", 0, queries.size)

        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_START)
        runCurrent()
        assertEquals(1, registrar.registerCalls)
        assertEquals(listOf(imagesUri, videoUri), registrar.lastRegisteredUris)

        // 幂等重进 onStart 不重复注册
        holder.onStart()
        runCurrent()
        assertEquals(1, registrar.registerCalls)

        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_STOP)
        runCurrent()
        assertEquals(1, registrar.unregisterCalls)

        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_START)
        runCurrent()
        assertEquals(2, registrar.registerCalls)
        assertEquals(listOf(imagesUri, videoUri), registrar.lastRegisteredUris)

        assertEquals(2, mediaStoreObserverUris().size)
        holder.dispose()
    }

    @Test
    fun `foreground_burst_media_changes_coalesce_via_debounce_and_cancel_on_stop`() = runTest {
        scopePrefs.put("bucket_ids", "100")
        stubBuckets(existingBuckets = setOf(100L), countPerBucket = 5)
        val registrar = FakeMediaChangeRegistrar()
        val gateway = FakeEngineGateway()
        val holder = createHolder(this, registrar, gateway, debounceMs = 500L)
        val lifecycle = LifecycleRegistry.createUnsafe(mockk<LifecycleOwner>(relaxed = true))
        lifecycle.addObserver(holder.lifecycleObserver())

        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_START)
        runCurrent()
        val queriesAfterStart = queries.size
        assertTrue(queriesAfterStart > 0)
        assertEquals(0, gateway.mediaChangedCalls)

        // 前台 200ms 内连发 8 次变更，防抖窗口内不得触发查库或唤醒引擎
        repeat(8) { idx ->
            registrar.emitChange()
            if (idx < 7) advanceTimeBy(25)
        }
        advanceTimeBy(499)
        runCurrent()
        assertEquals(0, gateway.mediaChangedCalls)
        assertEquals(queriesAfterStart, queries.size)

        // 到达 500ms 尾沿后合并触发恰好 1 次
        advanceTimeBy(1)
        runCurrent()
        assertEquals("连发 8 次变更防抖后仅通知引擎 1 次", 1, gateway.mediaChangedCalls)
        val queriesAfterBurst = queries.size
        assertTrue(queriesAfterBurst > queriesAfterStart)

        // 变更后未满防抖窗口即退后台 ON_STOP：挂起防抖必须取消，0 次查库
        registrar.emitChange()
        advanceTimeBy(100)
        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_STOP)
        advanceTimeBy(5_000)
        runCurrent()
        assertEquals("退后台时未触发的防抖必须取消", 1, gateway.mediaChangedCalls)
        assertEquals("退后台后禁止因挂起防抖查询 MediaStore", queriesAfterBurst, queries.size)

        holder.dispose()
    }

    @Test
    fun `background_changes_and_engine_revisions_trigger_zero_mediastore_queries`() = runTest {
        scopePrefs.put("bucket_ids", "100")
        stubBuckets(existingBuckets = setOf(100L), countPerBucket = 4)
        val registrar = FakeMediaChangeRegistrar()
        val gateway = FakeEngineGateway()
        val holder = createHolder(this, registrar, gateway)
        val lifecycle = LifecycleRegistry.createUnsafe(mockk<LifecycleOwner>(relaxed = true))
        lifecycle.addObserver(holder.lifecycleObserver())

        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_START)
        runCurrent()
        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_STOP)
        runCurrent()

        val queriesAtStop = queries.size
        val engineCallsAtStop = gateway.mediaChangedCalls

        repeat(5) { idx ->
            gateway.revisionFlow.tryEmit(idx.toLong() + 1L)
            registrar.emitChange()
        }
        advanceTimeBy(2_000)
        runCurrent()

        assertEquals("退后台后任何 revision 与遗留变更均不得查询 MediaStore", queriesAtStop, queries.size)
        assertEquals("退后台后不得触发引擎前台变更", engineCallsAtStop, gateway.mediaChangedCalls)

        holder.dispose()
    }

    @Test
    fun `holder_recount_checks_only_selected_buckets_without_full_list_buckets`() = runTest {
        scopePrefs.put("bucket_ids", "100,200")
        stubBuckets(existingBuckets = setOf(100L), countPerBucket = 7)
        val registrar = FakeMediaChangeRegistrar()
        val gateway = FakeEngineGateway()
        var access = MediaAccess.FULL
        val holder = createHolder(
            this,
            registrar,
            gateway,
            mediaAccessProvider = { access },
        )
        val lifecycle = LifecycleRegistry.createUnsafe(mockk<LifecycleOwner>(relaxed = true))
        lifecycle.addObserver(holder.lifecycleObserver())

        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_START)
        runCurrent()

        val fullScans = queries.count { it.selection == null }
        assertEquals("不得调用全表 listBuckets()（selection == null）", 0, fullScans)
        assertEquals(setOf(100L), holder.existingMediaBuckets.value)
        assertEquals(1, selectedExistingCount(setOf(100L, 200L), holder.existingMediaBuckets.value))

        // 降级为 PARTIAL 权限时不查不存在相册，回退未知（null）
        val beforePartial = queries.size
        access = MediaAccess.PARTIAL
        holder.onMediaAccess(MediaAccess.PARTIAL)
        advanceTimeBy(1_000)
        runCurrent()
        // 首次调用 onMediaAccess 记录初始档位后切 FULL 再切 PARTIAL 测试门控
        holder.onMediaAccess(MediaAccess.FULL)
        runCurrent()
        access = MediaAccess.PARTIAL
        queries.clear()
        holder.onMediaAccess(MediaAccess.PARTIAL)
        runCurrent()

        assertNull("PARTIAL 权限下 existingMediaBuckets 应为 null", holder.existingMediaBuckets.value)
        val bucketChecksInPartial = queries.count { it.selection?.contains(MediaStore.MediaColumns.BUCKET_ID) == true && it.projection == listOf(MediaStore.MediaColumns._ID) && it.selectionArgs != null }
        assertEquals("PARTIAL 权限下不应发起定向相册存在性校验", 0, bucketChecksInPartial)
        assertTrue(beforePartial >= 0)

        holder.dispose()
    }

    @Test
    fun `in_scope_total_recounts_only_on_resume_scope_change_or_debounced_media_change`() = runTest {
        scopePrefs.put("bucket_ids", "100")
        stubBuckets(existingBuckets = setOf(100L, 300L), countPerBucket = 3)
        val registrar = FakeMediaChangeRegistrar()
        val gateway = FakeEngineGateway()
        val holder = createHolder(this, registrar, gateway)
        val lifecycle = LifecycleRegistry.createUnsafe(mockk<LifecycleOwner>(relaxed = true))
        lifecycle.addObserver(holder.lifecycleObserver())

        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_START)
        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_RESUME)
        holder.onResume()
        runCurrent()

        val afterFirstResume = queries.size
        assertTrue(afterFirstResume > 0)

        // 前台范围未变时收到多次引擎 revision：不应重复查 MediaStore 重算分母
        repeat(5) { idx ->
            gateway.revisionFlow.tryEmit(idx.toLong() + 10L)
            advanceTimeBy(200)
        }
        runCurrent()
        assertEquals("前台仅 revision 变化时不得重查 MediaStore", afterFirstResume, queries.size)

        // 修改范围后触发 revision：重算一次
        scopePrefs.put("bucket_ids", "100,300")
        gateway.revisionFlow.tryEmit(99L)
        advanceTimeBy(200)
        runCurrent()
        val afterScopeChange = queries.size
        assertTrue("范围变化后应重算一次", afterScopeChange > afterFirstResume)

        // 退后台再回前台（ON_STOP -> ON_START -> onResume）：重算一次
        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_STOP)
        runCurrent()
        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_START)
        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_RESUME)
        holder.onResume()
        runCurrent()
        assertTrue("切回前台时应重算一次", queries.size > afterScopeChange)

        holder.dispose()
    }

    @Test
    fun `in_flight_ordinary_refresh_does_not_drop_concurrent_revision_without_recounting_mediastore`() = runTest {
        scopePrefs.put("bucket_ids", "100")
        stubBuckets(existingBuckets = setOf(100L), countPerBucket = 4)
        val registrar = FakeMediaChangeRegistrar()
        val gateway = FakeEngineGateway()
        val enteredSecondRefresh = CompletableDeferred<Unit>()
        val releaseSecondRefresh = CompletableDeferred<Unit>()
        var mergedCalls = 0
        val holder = createHolder(
            this,
            registrar,
            gateway,
            mergedDuplicatesProvider = { _, _ ->
                mergedCalls++
                if (mergedCalls == 2) {
                    enteredSecondRefresh.complete(Unit)
                    releaseSecondRefresh.await()
                }
                0
            },
        )
        val lifecycle = LifecycleRegistry.createUnsafe(mockk<LifecycleOwner>(relaxed = true))
        lifecycle.addObserver(holder.lifecycleObserver())

        lifecycle.handleLifecycleEvent(Lifecycle.Event.ON_START)
        runCurrent()
        assertEquals(1, mergedCalls)
        assertEquals(0L, holder.projection.value?.failed)
        val queriesAfterStart = queries.size
        assertTrue(queriesAfterStart > 0)

        // 触发第一轮普通 revision（recount=false），并在读取旧 facts 后暂停于 mergedDuplicatesProvider
        gateway.revisionFlow.tryEmit(1L)
        advanceTimeBy(200)
        runCurrent()
        enteredSecondRefresh.await()
        assertEquals(0L, holder.projection.value?.failed)

        // 在途期间账本失败数变为 2，并到达第二条普通 revision（recount=false）
        gateway.failedCount = 2L
        gateway.revisionFlow.tryEmit(2L)
        advanceTimeBy(200)
        runCurrent()

        // 放行第一轮刷新，确认在途期间的普通 revision 不会被丢弃，且不会重查 MediaStore
        releaseSecondRefresh.complete(Unit)
        runCurrent()

        assertEquals(
            "在途 refresh 期间到达的普通 revision 必须触发补跑并发布最新 failed",
            2L,
            holder.projection.value?.failed,
        )
        assertEquals(
            "普通 revision 补跑不得重新查询 MediaStore",
            queriesAfterStart,
            queries.size,
        )

        holder.dispose()
    }

    private fun createHolder(
        testScope: TestScope,
        registrar: MediaChangeRegistrar,
        gateway: EngineGateway,
        debounceMs: Long = 500L,
        mediaAccessProvider: () -> MediaAccess = { MediaAccess.FULL },
        mergedDuplicatesProvider: suspend (Set<Long>?, Long?) -> Int = { _, _ -> 0 },
    ): BackupUiStateHolder {
        val dispatcher = StandardTestDispatcher(testScope.testScheduler)
        val pairing = Pairing("node-1", "tok", "Mac", pairedAt = 1L, pairingId = "pair-1")
        return BackupUiStateHolder(
            context = context,
            client = mockk<DaemonClient>(relaxed = true),
            identity = mockk<IdentityStore>(relaxed = true),
            pairing = pairing,
            scopeStore = BackupScopeStore(context, pairing.daemonNodeId),
            mainDispatcher = dispatcher,
            ioDispatcher = dispatcher,
            mediaRegistrar = registrar,
            observedUris = { listOf(imagesUri, videoUri) },
            mediaChangeDebounceMs = debounceMs,
            gatewayProvider = { gateway },
            scannerFactory = { MediaScanner(resolver, mediaCollections = { listOf(imagesUri, videoUri) }) },
            mediaAccessProvider = mediaAccessProvider,
            folderBucketsOverride = { emptySet() },
            mergedDuplicatesProvider = mergedDuplicatesProvider,
        )
    }

    private fun stubBuckets(existingBuckets: Set<Long>, countPerBucket: Int) {
        every {
            resolver.query(any(), any(), any(), any(), any())
        } answers {
            val uri = firstArg<Uri?>()
            val projection = secondArg<Array<String>?>()
            val selection = thirdArg<String?>()
            val args = arg<Array<String>?>(3)
            queries += QueryRecord(uri, projection?.toList(), selection, args?.toList())
            val bucketArg = args?.firstOrNull()?.toLongOrNull()
            when {
                selection == null -> cursorWithRows(emptyList())
                bucketArg != null -> {
                    val hasRow = uri == imagesUri && bucketArg in existingBuckets
                    cursorWithRows(if (hasRow) listOf(bucketArg) else emptyList())
                }
                else -> {
                    val count = if (uri == imagesUri) countPerBucket else 0
                    countCursor(count)
                }
            }
        }
        every {
            resolver.query(any(), any(), any(), any())
        } answers {
            val uri = firstArg<Uri?>()
            val projection = secondArg<Array<String>?>()
            val bundle = thirdArg<Bundle?>()
            val selection = bundle?.getString(ContentResolver.QUERY_ARG_SQL_SELECTION)
            val args = bundle?.getStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS)
            queries += QueryRecord(uri, projection?.toList(), selection, args?.toList())
            val bucketArg = args?.firstOrNull()?.toLongOrNull()
            val hasRow = uri == imagesUri && bucketArg != null && bucketArg in existingBuckets
            cursorWithRows(if (hasRow) listOf(bucketArg!!) else emptyList())
        }
    }

    private fun countCursor(count: Int): Cursor {
        val c = mockk<Cursor>(relaxed = true)
        every { c.count } returns count
        return c
    }

    private fun cursorWithRows(ids: List<Long>): Cursor {
        val c = mockk<Cursor>(relaxed = true)
        var idx = -1
        every { c.moveToNext() } answers {
            idx++
            idx < ids.size
        }
        every { c.moveToFirst() } answers {
            idx = 0
            ids.isNotEmpty()
        }
        every { c.getLong(any()) } answers { ids[idx] }
        return c
    }

    private class FakeMediaChangeRegistrar : MediaChangeRegistrar {
        var registerCalls = 0
        var unregisterCalls = 0
        var lastRegisteredUris: List<Uri?> = emptyList()
        private var callback: (() -> Unit)? = null

        override fun register(uris: List<Uri?>, onChange: () -> Unit): Boolean {
            registerCalls++
            lastRegisteredUris = uris
            callback = onChange
            return true
        }

        override fun unregister() {
            unregisterCalls++
            callback = null
        }

        fun emitChange() {
            callback?.invoke()
        }
    }

    private class FakeEngineGateway : EngineGateway {
        val revisionFlow = MutableSharedFlow<Long>(extraBufferCapacity = 16)
        override val view = MutableStateFlow<EngineView?>(EngineView(GlobalState.IDLE, pending = 0))
        override val revision = revisionFlow
        var mediaChangedCalls = 0
        @Volatile var failedCount = 0L

        override fun facts(bucketIds: Set<Long>?, inScopeTotal: Long?, sinceSec: Long?): FlowProjection =
            FlowProjection(view = view.value, confirmed = 0L, inScopeTotal = inScopeTotal, failed = failedCount)

        override suspend fun pause() = Unit
        override suspend fun resume() = Unit
        override suspend fun remainingSnapshot(): RemainingSnapshot = RemainingSnapshot(count = 0, takenAtMs = 0L, targets = emptyList())
        override suspend fun cancelRemaining(snapshot: RemainingSnapshot) = Unit
        override suspend fun restoreSkipped() = Unit
        override fun syncDetails() = emptyList<com.hawkeyexb.ppass.backup.flow.SyncRow>()
        override suspend fun retryOne(key: com.hawkeyexb.ppass.backup.flow.RetryKey) = false
        override suspend fun retryFailed() = Unit
        override fun onMediaChanged() {
            mediaChangedCalls++
        }

        override fun close() = Unit
    }

    private class InMemorySharedPreferences : SharedPreferences {
        private val map = LinkedHashMap<String, Any?>()

        fun put(key: String, value: String?) {
            if (value == null) map.remove(key) else map[key] = value
        }

        override fun getAll(): MutableMap<String, *> = map.toMutableMap()
        override fun getString(key: String?, defValue: String?): String? = map[key] as? String ?: defValue
        override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? = defValues
        override fun getInt(key: String?, defValue: Int): Int = map[key] as? Int ?: defValue
        override fun getLong(key: String?, defValue: Long): Long = map[key] as? Long ?: defValue
        override fun getFloat(key: String?, defValue: Float): Float = map[key] as? Float ?: defValue
        override fun getBoolean(key: String?, defValue: Boolean): Boolean = map[key] as? Boolean ?: defValue
        override fun contains(key: String?): Boolean = map.containsKey(key)
        override fun edit(): SharedPreferences.Editor = EditorImpl()
        override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit
        override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit

        private inner class EditorImpl : SharedPreferences.Editor {
            private val pending = LinkedHashMap<String, Any?>()
            private var clear = false

            override fun putString(key: String?, value: String?): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun putStringSet(key: String?, values: MutableSet<String>?): SharedPreferences.Editor = this
            override fun putInt(key: String?, value: Int): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun putLong(key: String?, value: Long): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun putFloat(key: String?, value: Float): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun putBoolean(key: String?, value: Boolean): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = value
            }

            override fun remove(key: String?): SharedPreferences.Editor = apply {
                if (key != null) pending[key] = null
            }

            override fun clear(): SharedPreferences.Editor = apply { clear = true }
            override fun commit(): Boolean {
                apply()
                return true
            }

            override fun apply() {
                if (clear) map.clear()
                for ((k, v) in pending) {
                    if (v == null) map.remove(k) else map[k] = v
                }
            }
        }
    }
}
