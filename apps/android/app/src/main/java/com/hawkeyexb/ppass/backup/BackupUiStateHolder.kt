package com.hawkeyexb.ppass.backup

import android.content.ContentResolver
import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import androidx.compose.runtime.State
import androidx.compose.runtime.mutableStateOf
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.flow.AndroidFlowRuntime
import com.hawkeyexb.ppass.backup.flow.EngineView
import com.hawkeyexb.ppass.backup.flow.FlowCommand
import com.hawkeyexb.ppass.backup.flow.FlowDeliveryPairingLoss
import com.hawkeyexb.ppass.backup.flow.FlowProjection
import com.hawkeyexb.ppass.backup.flow.RetryKey
import com.hawkeyexb.ppass.backup.flow.SyncRowIndex
import com.hawkeyexb.ppass.backup.flow.MissingSourceNotice
import com.hawkeyexb.ppass.backup.flow.PairingId
import com.hawkeyexb.ppass.backup.flow.RemainingSnapshot
import com.hawkeyexb.ppass.backup.flow.TransferMark
import com.hawkeyexb.ppass.backup.flow.TransferRow
import com.hawkeyexb.ppass.backup.flow.TriggerReason
import com.hawkeyexb.ppass.backup.flow.acknowledgeFlowMissingSource
import com.hawkeyexb.ppass.backup.flow.advanceTransferMark
import com.hawkeyexb.ppass.backup.flow.backupUiStateOf
import com.hawkeyexb.ppass.backup.flow.cancelRemainingRowCount
import com.hawkeyexb.ppass.backup.flow.desktopLowSpaceWarning
import com.hawkeyexb.ppass.backup.flow.flowCommandOf
import com.hawkeyexb.ppass.backup.flow.flowDeliveryPairingLoss
import com.hawkeyexb.ppass.backup.flow.flowMissingSourceNotice
import com.hawkeyexb.ppass.backup.flow.flowTripletOf
import com.hawkeyexb.ppass.backup.flow.requestFlowWake
import com.hawkeyexb.ppass.backup.flow.runtimeFor
import com.hawkeyexb.ppass.backup.flow.skippedRowCount
import com.hawkeyexb.ppass.backup.flow.transferPermilleOf
import com.hawkeyexb.ppass.backup.flow.transferRowOf
import com.hawkeyexb.ppass.backup.flow.visibleEngineView
import com.hawkeyexb.ppass.backup.flow.waitReasonTextRes
import com.hawkeyexb.ppass.backup.folder.FolderAccess
import com.hawkeyexb.ppass.backup.folder.isFolderId
import com.hawkeyexb.ppass.isAppVisible
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.IdentityStore
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.ui.BackupUiState
import com.hawkeyexb.ppass.ui.ConnectionState
import com.hawkeyexb.ppass.ui.TimelineSubscriptionHolder
import com.hawkeyexb.ppass.ui.selectedExistingCount
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal const val MEDIA_CHANGE_DEBOUNCE_MS = 500L

internal interface MediaChangeRegistrar {
    fun register(uris: List<Uri?>, onChange: () -> Unit): Boolean
    fun unregister()
}

private class AndroidMediaChangeRegistrar(
    private val resolver: ContentResolver,
) : MediaChangeRegistrar {
    private var observer: ContentObserver? = null

    override fun register(uris: List<Uri?>, onChange: () -> Unit): Boolean {
        if (observer != null) return true
        val created = runCatching {
            object : ContentObserver(Handler(Looper.getMainLooper())) {
                override fun onChange(selfChange: Boolean) {
                    onChange()
                }
            }
        }.getOrNull() ?: return false
        var anyRegistered = false
        for (uri in uris) {
            if (uri == null) continue
            runCatching {
                resolver.registerContentObserver(uri, true, created)
                anyRegistered = true
            }
        }
        if (!anyRegistered) return false
        observer = created
        return true
    }

    override fun unregister() {
        val current = observer ?: return
        observer = null
        runCatching { resolver.unregisterContentObserver(current) }
    }
}

internal fun mediaStoreObserverUris(): List<Uri?> = listOf(
    MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
    MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
)

class BackupUiStateHolder internal constructor(
    private val context: Context,
    private val client: DaemonClient,
    @Suppress("UNUSED_PARAMETER") identity: IdentityStore,
    private val pairing: Pairing,
    private val scopeStore: BackupScopeStore = BackupScopeStore(context),
    mainDispatcher: CoroutineDispatcher = Dispatchers.Main,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val mediaRegistrar: MediaChangeRegistrar = AndroidMediaChangeRegistrar(context.contentResolver),
    private val observedUris: () -> List<Uri?> = ::mediaStoreObserverUris,
    private val mediaChangeDebounceMs: Long = MEDIA_CHANGE_DEBOUNCE_MS,
    private val gatewayProvider: suspend () -> EngineGateway? = { runtimeFor(context)?.let(::engineGatewayFor) },
    private val scannerFactory: () -> MediaScanner = { MediaScanner(context.contentResolver) },
    private val mediaAccessProvider: () -> MediaAccess = { currentMediaAccess(context) },
    private val folderBucketsOverride: (() -> Set<Long>)? = null,
    private val mergedDuplicatesProvider: suspend (Set<Long>?, Long?) -> Int = { bucketIds, sinceSec ->
        runCatching {
            com.hawkeyexb.ppass.backup.flow.liveFlowRuntime()?.store?.readCurrentOrders { seq ->
                com.hawkeyexb.ppass.ui.mergedDuplicateCountOf(seq, bucketIds, sinceSec)
            } ?: 0
        }.getOrDefault(0)
    },
) {
    private val scope = CoroutineScope(SupervisorJob() + mainDispatcher)
    private val _state = mutableStateOf<BackupUiState>(BackupUiState.Idle)
    val state: State<BackupUiState> get() = _state

    private val _triplet = mutableStateOf<BackupTriplet?>(null)
    val triplet: State<BackupTriplet?> get() = _triplet

    private val _missingSourceNotice = mutableStateOf<MissingSourceNotice?>(null)
    val missingSourceNotice: State<MissingSourceNotice?> get() = _missingSourceNotice
    private val _acknowledgedMissingSourceCount = mutableStateOf(0)
    val acknowledgedMissingSourceCount: State<Int> get() = _acknowledgedMissingSourceCount
    private val pairingLostState = HolderPairingLostState()

    private val _commandPending = mutableStateOf(false)
    val commandPending: State<Boolean> get() = _commandPending

    private val _transferProgress = mutableStateOf<Float?>(null)
    val transferProgress: State<Float?> get() = _transferProgress

    private val _transferRow = mutableStateOf<TransferRow?>(null)
    val transferRow: State<TransferRow?> get() = _transferRow
    private var transferMark: TransferMark? = null
    private var transferTicker: Job? = null

    private val _cancelRemainingCount = mutableStateOf<Long?>(null)
    val cancelRemainingCount: State<Long?> get() = _cancelRemainingCount

    private val _skippedCount = mutableStateOf<Long?>(null)
    val skippedCount: State<Long?> get() = _skippedCount

    private var cancelSnapshot: RemainingSnapshot? = null
    private val _cancelConfirmCount = mutableStateOf<Int?>(null)
    val cancelConfirmCount: State<Int?> get() = _cancelConfirmCount

    private val _waitReasonNotice = mutableStateOf<Int?>(null)
    val waitReasonNotice: State<Int?> get() = _waitReasonNotice

    private val _desktopLowSpace = mutableStateOf(false)
    val desktopLowSpace: State<Boolean> get() = _desktopLowSpace

    private val _countsReadable = mutableStateOf(true)
    val countsReadable: State<Boolean> get() = _countsReadable
    private val _scopeSaved = mutableStateOf(true)
    val scopeSaved: State<Boolean> get() = _scopeSaved

    private val _noSources = mutableStateOf(false)
    val noSources: State<Boolean> get() = _noSources

    private val _notices = MutableSharedFlow<Int>(extraBufferCapacity = 4)
    val notices: SharedFlow<Int> get() = _notices

    private val _projection = mutableStateOf<FlowProjection?>(null)
    val projection: State<FlowProjection?> get() = _projection

    /** #248：当前备份范围内已确认但内容重复被合并的张数（仅在 > 0 时于备份页对账状态说明）。 */
    private val _mergedDuplicates = mutableStateOf(0)
    val mergedDuplicates: State<Int> get() = _mergedDuplicates

    /** 供首页复用轻量定向校验后的已存在 MediaStore 相册 ID，避免重复调用 `listBuckets()`。 */
    private val _existingMediaBuckets = mutableStateOf<Set<Long>?>(null)
    val existingMediaBuckets: State<Set<Long>?> get() = _existingMediaBuckets

    private val refreshPending = AtomicBoolean(false)
    private val pendingRefresh = AtomicBoolean(false)
    private val pendingRecount = AtomicBoolean(false)
    private val pendingDetailCheck = AtomicBoolean(false)
    @Volatile private var foregroundActive = false
    @Volatile private var inScopeTotal: Long? = null
    @Volatile private var existingBuckets: Set<Long>? = null
    @Volatile private var folderBuckets: Set<Long> = emptySet()
    @Volatile private var gateway: EngineGateway? = null
    private var observerRegistered = false
    private var dirtyWhileStopped = false
    private var resumedOnce = false
    private var stoppedSinceStart = false
    private var mediaDebounceJob: Job? = null
    private var lastScopeLoaded = false
    private var lastBucketIds: Set<Long>? = null
    private var lastSinceSec: Long? = null
    private var lastNoAlbums = false
    private var countsUnreadableLogged = false
    private val accessGate = MediaAccessRecountGate()

    init {
        scope.launch { subscribe() }
        scope.launch {
            flowDeliveryPairingLoss.changes.collect {
                pairingLostState.syncFrom(flowDeliveryPairingLoss, PairingId(pairing.pairingId))
            }
        }
    }

    internal fun connectionState(
        timeline: TimelineSubscriptionHolder,
        daysUnreachable: Int? = null,
    ): ConnectionState = timeline.connectionState(
        pairingLost = pairingLostState.value.value,
        daysUnreachable = daysUnreachable,
    )

    @OptIn(FlowPreview::class)
    private suspend fun subscribe() {
        var g = withContext(ioDispatcher) { gatewayProvider() }
        while (g == null) {
            delay(RUNTIME_RETRY_MS)
            g = withContext(ioDispatcher) { gatewayProvider() }
        }
        gateway = g
        if (foregroundActive) {
            scheduleRefresh(recount = false)
        } else {
            dirtyWhileStopped = true
        }
        scope.launch {
            g.revision.debounce(UI_DEBOUNCE_MS).collect {
                if (foregroundActive) {
                    scheduleRefresh(recount = false)
                } else {
                    dirtyWhileStopped = true
                }
            }
        }
        g.view.collect { view ->
            pairingLostState.syncFrom(flowDeliveryPairingLoss, PairingId(pairing.pairingId))
            accessGate.onEngineView()
            _projection.value?.let { publish(it.copy(view = view)) }
        }
    }

    private fun scheduleRefresh(recount: Boolean) {
        if (recount) pendingRecount.set(true)
        pendingRefresh.set(true)
        if (!foregroundActive) {
            dirtyWhileStopped = true
            return
        }
        launchRefreshLoopIfIdle()
    }

    private fun launchRefreshLoopIfIdle() {
        if (!refreshPending.compareAndSet(false, true)) return
        scope.launch {
            try {
                while (foregroundActive) {
                    val needRefresh = pendingRefresh.getAndSet(false)
                    val needRecount = pendingRecount.getAndSet(false)
                    if (!needRefresh && !needRecount) break
                    refresh(recount = needRecount)
                    if (!pendingRefresh.get() && !pendingRecount.get()) break
                }
            } finally {
                refreshPending.set(false)
                if (foregroundActive && (pendingRefresh.get() || pendingRecount.get())) {
                    launchRefreshLoopIfIdle()
                }
            }
        }
    }

    private fun onMediaObserverChanged() {
        if (!foregroundActive) return
        mediaDebounceJob?.cancel()
        mediaDebounceJob = scope.launch {
            delay(mediaChangeDebounceMs)
            if (!foregroundActive) return@launch
            gateway?.onMediaChanged()
            scheduleRefresh(recount = true)
        }
    }

    fun onStart() {
        foregroundActive = true
        if (!observerRegistered) {
            observerRegistered = mediaRegistrar.register(observedUris(), ::onMediaObserverChanged)
        }
        if (dirtyWhileStopped || pendingRefresh.get() || pendingRecount.get() || inScopeTotal == null) {
            val needRecount = pendingRecount.get() || inScopeTotal == null
            dirtyWhileStopped = false
            scheduleRefresh(recount = needRecount)
        }
    }

    fun onStop() {
        foregroundActive = false
        stoppedSinceStart = true
        mediaDebounceJob?.cancel()
        mediaDebounceJob = null
        if (observerRegistered) {
            observerRegistered = false
            mediaRegistrar.unregister()
        }
    }

    fun lifecycleObserver(): LifecycleEventObserver = LifecycleEventObserver { _, event ->
        when (event) {
            Lifecycle.Event.ON_START -> onStart()
            Lifecycle.Event.ON_STOP -> onStop()
            else -> Unit
        }
    }

    // Android 授权变更不会触发 MediaStore ContentObserver，必须显式清空计数缓存并重算
    fun onMediaAccess(access: MediaAccess) {
        if (!accessGate.onAccess(access)) return
        inScopeTotal = null
        existingBuckets = null
        gateway?.onMediaChanged()
        scope.launch { refresh(recount = true) }
    }

    fun onResume() {
        if (!foregroundActive) return
        val isReturn = resumedOnce || stoppedSinceStart
        resumedOnce = true
        stoppedSinceStart = false
        scheduleRefresh(recount = isReturn)
    }

    fun dispose() {
        onStop()
        gateway?.close()
        scope.cancel()
    }

    fun acknowledgeMissingSourceNotice() {
        if (_missingSourceNotice.value == null) return
        command("acknowledge-missing-source") { acknowledgeFlowMissingSource(context) }
    }

    private fun command(what: String, block: suspend () -> Unit) {
        if (_commandPending.value) return
        _commandPending.value = true
        scope.launch {
            try {
                withContext(ioDispatcher) { attemptUserCommand(what) { block() } }
                    .onFailure { _notices.tryEmit(R.string.command_failed) }
            } finally {
                _commandPending.value = false
                if (foregroundActive) {
                    refresh(recount = false)
                } else {
                    dirtyWhileStopped = true
                }
            }
        }
    }

    /** SAF 没有相册变更通知。打开明细时复核开放项，不重新扫描相册。 */
    internal fun refreshSyncDetails() {
        pendingDetailCheck.set(true)
        scheduleRefresh(recount = false)
    }

    internal fun retryOne(key: RetryKey) = command("retry-one") {
        check(key.pairingId == pairing.pairingId && gateway?.retryOne(key) == true)
    }

    fun backupNow() {
        val c = _projection.value?.let(::flowCommandOf) ?: FlowCommand.Wake
        command(c.name.lowercase()) {
            dispatchFlowCommand(c, gateway) { requestFlowWake(context, TriggerReason.MANUAL) }
        }
    }

    fun requestCancelRemaining() {
        if (_commandPending.value) return
        val g = gateway ?: return
        _commandPending.value = true
        scope.launch {
            try {
                val snapshot = withContext(ioDispatcher) { attemptUserCommand("remaining-snapshot") { g.remainingSnapshot() } }
                    .getOrElse {
                        _notices.tryEmit(R.string.command_failed)
                        return@launch
                    }
                cancelSnapshot = snapshot.takeIf { it.count > 0 }
                _cancelConfirmCount.value = cancelSnapshot?.count
            } finally {
                _commandPending.value = false
            }
        }
    }

    fun restoreSkipped() = command("restore-skipped") { gateway?.restoreSkipped() }

    fun dismissCancelRemaining() {
        cancelSnapshot = null
        _cancelConfirmCount.value = null
    }

    fun confirmCancelRemaining() {
        val snapshot = cancelSnapshot ?: return
        cancelSnapshot = null
        _cancelConfirmCount.value = null
        command("cancel-remaining") { gateway?.cancelRemaining(snapshot) }
    }

    private fun currentFacts(recount: Boolean, bucketIds: Set<Long>?, sinceSec: Long?): FlowProjection? {
        val g = gateway ?: return null
        folderBuckets = folderBucketsOverride?.invoke() ?: try {
            FolderAccess.registry(context).allRecords().mapTo(HashSet()) { it.bucketId }
        } catch (_: Throwable) {
            emptySet()
        }
        if (recount || inScopeTotal == null) {
            val scanner = scannerFactory()
            inScopeTotal = try {
                bucketIds?.let { scanner.countAll(it, sinceSec) }
            } catch (_: Throwable) {
                null
            }
            existingBuckets = try {
                val selectedMediaIds = bucketIds?.filterNot(::isFolderId)?.toSet()
                when {
                    selectedMediaIds == null -> null
                    selectedMediaIds.isEmpty() -> emptySet()
                    mediaAccessProvider() != MediaAccess.FULL -> null
                    else -> scanner.existingBucketIds(selectedMediaIds)
                }
            } catch (_: Throwable) {
                null
            }
        }
        val view = accessGate.visible(g.view.value)
        val total = inScopeTotal
        val p = factsOrUnreadable(
            total, view,
            onUnreadable = { e -> if (!countsUnreadableLogged) PLog.w(TAG, "home-facts: order counts unreadable", e) },
        ) {
            if (pendingDetailCheck.getAndSet(false) || recount) g.invalidateSyncRows()
            g.facts(bucketIds, total, sinceSec)
        }
        countsUnreadableLogged = !p.countsReadable
        return p
    }

    private suspend fun refresh(recount: Boolean) {
        if (!foregroundActive) {
            if (recount) pendingRecount.set(true)
            dirtyWhileStopped = true
            return
        }
        pairingLostState.syncFrom(flowDeliveryPairingLoss, PairingId(pairing.pairingId))
        val (bucketIds, knownSources) = withContext(ioDispatcher) {
            (scopeStore.readScope() as? ScopeRead.Saved)?.ids to scopeStore.knownBucketIds()
        }
        val sinceSec = withContext(ioDispatcher) { scopeStore.sinceSec() }
        if (!foregroundActive) {
            if (recount) pendingRecount.set(true)
            dirtyWhileStopped = true
            return
        }
        val scopeChanged = lastScopeLoaded && (bucketIds != lastBucketIds || sinceSec != lastSinceSec)
        val p = withContext(ioDispatcher) { currentFacts(recount || scopeChanged, bucketIds, sinceSec) } ?: return
        val merged = withContext(ioDispatcher) { mergedDuplicatesProvider(bucketIds, sinceSec) }
        lastScopeLoaded = true
        lastBucketIds = bucketIds
        lastSinceSec = sinceSec
        lastNoAlbums = noAlbumsOf(bucketIds, existingBuckets, folderBuckets, knownSources)
        _existingMediaBuckets.value = existingBuckets
        _mergedDuplicates.value = merged
        publish(p)
    }

    private fun publish(p: FlowProjection) {
        _projection.value = p
        _state.value = backupUiStateOf(p, noAlbums = lastNoAlbums)
        _countsReadable.value = p.countsReadable
        _scopeSaved.value = heroScopeSavedOf(lastNoAlbums)
        _noSources.value = lastNoAlbums
        _missingSourceNotice.value = flowMissingSourceNotice(p)
        _acknowledgedMissingSourceCount.value = p.missingSourceAcknowledged.toInt()
        _transferProgress.value = transferPermilleOf(p.current)?.let { it / 1000f }
        publishTransferRow(p)
        _waitReasonNotice.value = waitReasonTextRes(p)
        _desktopLowSpace.value = desktopLowSpaceWarning(p)
        _cancelRemainingCount.value = cancelRemainingRowCount(p, pairingLostState.value.value)
        _skippedCount.value = skippedRowCount(p)
        _triplet.value = flowTripletOf(p, lastBucketIds)
    }

    private fun publishTransferRow(p: FlowProjection?) {
        val current = p?.current
        val now = monotonicNowMs()
        transferMark = advanceTransferMark(transferMark, current, now)
        _transferRow.value = transferRowOf(current, transferMark, now)
        if (current == null) {
            transferTicker?.cancel()
            transferTicker = null
        } else if (transferTicker?.isActive != true) {
            transferTicker = scope.launch {
                while (true) {
                    delay(TRANSFER_TICK_MS)
                    publishTransferRow(_projection.value)
                }
            }
        }
    }

    private companion object {
        const val TAG = "PPassHome"
        const val RUNTIME_RETRY_MS = 2_000L
        const val TRANSFER_TICK_MS = 1_000L

        fun monotonicNowMs(): Long = System.nanoTime() / 1_000_000
        const val UI_DEBOUNCE_MS = 150L
    }
}

internal class MediaAccessRecountGate {
    private var last: MediaAccess? = null
    @Volatile private var holdView = false

    fun onAccess(now: MediaAccess): Boolean {
        val changed = last != null && last != now
        last = now
        if (changed) holdView = true
        return changed
    }

    fun onEngineView() {
        holdView = false
    }

    fun <V> visible(view: V?): V? = if (holdView) null else view
}

internal interface EngineGateway {
    val view: StateFlow<EngineView?>
    val revision: Flow<Long>

    fun facts(bucketIds: Set<Long>?, inScopeTotal: Long?, sinceSec: Long?): FlowProjection

    suspend fun pause()
    suspend fun resume()
    suspend fun remainingSnapshot(): RemainingSnapshot
    suspend fun cancelRemaining(snapshot: RemainingSnapshot)
    suspend fun restoreSkipped()
    suspend fun retryFailed()
    fun invalidateSyncRows()
    suspend fun retryOne(key: RetryKey): Boolean
    fun onMediaChanged()
    fun close()
}

internal suspend fun dispatchFlowCommand(
    command: FlowCommand,
    gateway: EngineGateway?,
    onWake: suspend () -> Unit,
) {
    when (command) {
        FlowCommand.Pause -> gateway?.pause()
        FlowCommand.Continue -> gateway?.resume()
        FlowCommand.Retry -> gateway?.retryFailed()
        FlowCommand.Wake -> onWake()
    }
}

internal fun engineGatewayFor(runtime: AndroidFlowRuntime): EngineGateway = EngineViewGateway(runtime)

private class EngineViewGateway(private val runtime: AndroidFlowRuntime) : EngineGateway {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val engine get() = runtime.engine
    private val syncRows = SyncRowIndex()

    override val view: StateFlow<EngineView?> =
        combine(engine.view, engine.pendingKnown, ::visibleEngineView)
            .stateIn(scope, SharingStarted.Eagerly, null)

    override val revision: Flow<Long> = engine.revision

    override fun facts(bucketIds: Set<Long>?, inScopeTotal: Long?, sinceSec: Long?): FlowProjection =
        FlowProjection.facts(
            runtime.store, runtime.control, bucketIds, inScopeTotal, view = null,
            sinceSec = sinceSec, scopeTimeOf = runtime.scopeTimeOf,
            details = engine.syncDetails(syncRows).filter { it.key.pairingId == runtime.pairingId },
        )

    override suspend fun pause() {
        engine.pause().await()
    }

    override suspend fun resume() {
        engine.resume().await()
    }

    override suspend fun remainingSnapshot(): RemainingSnapshot = engine.remainingSnapshot()

    override suspend fun cancelRemaining(snapshot: RemainingSnapshot) {
        engine.cancelRemaining(snapshot).await()
    }

    override suspend fun restoreSkipped() {
        engine.restoreSkipped().await()
    }

    override fun invalidateSyncRows() = syncRows.invalidate()
    override suspend fun retryOne(key: RetryKey) = engine.retryOne(key).await()

    override suspend fun retryFailed() {
        engine.retryFailed().await()
    }

    override fun onMediaChanged() {
        if (isAppVisible()) engine.trigger(TriggerReason.FOREGROUND_MEDIA_CHANGE)
    }

    override fun close() = scope.cancel()
}

internal fun factsOrUnreadable(
    inScopeTotal: Long?,
    view: EngineView?,
    onUnreadable: (Exception) -> Unit,
    read: () -> FlowProjection,
): FlowProjection =
    try {
        read().copy(view = view)
    } catch (e: kotlinx.coroutines.CancellationException) {
        throw e
    } catch (e: Exception) {
        onUnreadable(e)
        FlowProjection.unreadable(inScopeTotal, view)
    }

internal fun noAlbumsOf(
    bucketIds: Set<Long>?,
    existing: Set<Long>?,
    folderBuckets: Set<Long> = emptySet(),
    knownBucketIds: Set<Long>? = null,
): Boolean {
    val effective = effectiveBackupScope(
        saved = bucketIds?.let { BackupScope(it, sinceSec = null) },
        knownSourceIds = knownBucketIds,
        existingFolderBuckets = folderBuckets,
        sinceSec = null,
    )?.buckets.orEmpty()
    val albums = selectedExistingCount(effective.filterNot(::isFolderId).toSet(), existing) ?: 0
    val folders = effective.count { isFolderId(it) && it in folderBuckets }
    return albums == 0 && folders == 0
}

internal fun heroScopeSavedOf(noSources: Boolean): Boolean = !noSources

internal suspend fun <T> attemptUserCommand(what: String, op: suspend () -> T): Result<T> =
    try {
        Result.success(op()).also { PLog.i(USER_COMMAND_TAG, "command $what ok") }
    } catch (e: kotlinx.coroutines.CancellationException) {
        throw e
    } catch (e: Exception) {
        PLog.w(USER_COMMAND_TAG, "command failed ($what)", e)
        Result.failure(e)
    }

private const val USER_COMMAND_TAG = "PPassHome"

internal class HolderPairingLostState {
    private val _value = mutableStateOf(false)
    val value: State<Boolean> get() = _value

    fun markLost() {
        _value.value = true
    }

    fun syncFrom(deliveryLoss: FlowDeliveryPairingLoss, pid: PairingId) {
        if (deliveryLoss.isLost(pid)) markLost()
    }
}

internal fun computeTripletSafe(
    resolver: ContentResolver?,
    store: ConfirmedStore,
    bucketIds: Set<Long>? = null,
): BackupTriplet? = try {
    if (bucketIds == null) null else {
        val scanner = MediaScanner(checkNotNull(resolver))
        tripletOf(scanner.countAll(bucketIds), store.countInScope(bucketIds).toLong(), store.lastSuccessAt())
    }
} catch (_: Throwable) {
    null
}
