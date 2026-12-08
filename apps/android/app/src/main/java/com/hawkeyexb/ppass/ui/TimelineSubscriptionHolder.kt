package com.hawkeyexb.ppass.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.hawkeyexb.ppass.cache.OfflineAlbumSnapshot
import com.hawkeyexb.ppass.cache.OfflineIndexStore
import com.hawkeyexb.ppass.proto.AlbumListReply
import com.hawkeyexb.ppass.proto.AssetMeta
import com.hawkeyexb.ppass.proto.TimelinePage
import com.hawkeyexb.ppass.transport.Pairing
import com.hawkeyexb.ppass.transport.SubscribeRejectedException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

internal const val SUBSCRIBE_MONITOR_POLL_MS = 2_000L

internal data class SubscriptionSessionState(
    val subscribeAttempt: Int = 0,
    val subscribeExhausted: Boolean = false,
    val subscribeConnected: Boolean = false,
    val subscribeHadFailure: Boolean = false,
    val subscriptionsStarted: Int = 0,
)

internal fun onSubscriptionSessionStarted(s: SubscriptionSessionState): SubscriptionSessionState =
    s.copy(
        subscribeConnected = false,
        subscriptionsStarted = s.subscriptionsStarted + 1,
    )

internal fun onSubscriptionConnected(s: SubscriptionSessionState): SubscriptionSessionState =
    s.copy(subscribeConnected = true, subscribeHadFailure = false)

internal data class SubscriptionEndedResult(
    val state: SubscriptionSessionState,
    val delayMs: Long?,
)

internal fun onSubscriptionEnded(
    s: SubscriptionSessionState,
    wasLive: Boolean,
    retry: (attempt: Int, wasLive: Boolean) -> SubscribeRetryDecision = ::nextSubscribeRetry,
): SubscriptionEndedResult {
    val decision = retry(s.subscribeAttempt, wasLive)
    return SubscriptionEndedResult(
        state = s.copy(
            subscribeConnected = false,
            subscribeHadFailure = true,
            subscribeAttempt = decision.nextAttempt,
            subscribeExhausted = decision.exhausted,
        ),
        delayMs = decision.delayMs,
    )
}

internal fun onSubscriptionManualRetry(s: SubscriptionSessionState): SubscriptionSessionState =
    s.copy(subscribeAttempt = 0, subscribeExhausted = false)

internal fun onSubscriptionDesktopReachable(s: SubscriptionSessionState): SubscriptionSessionState? =
    if (s.subscribeExhausted) onSubscriptionManualRetry(s) else null

internal data class ConnectionState(
    val status: Status,
    val daysUnreachable: Int? = null,
) {
    enum class Status {
        PairingLost,
        Connected,
        Reconnecting,
        Offline,
        Unknown,
    }

    val isConnected: Boolean get() = status == Status.Connected
    val needsRepair: Boolean get() = status == Status.PairingLost
}

internal fun connectionStateOf(
    pairingLost: Boolean,
    state: SubscriptionSessionState,
    daysUnreachable: Int? = null,
): ConnectionState = ConnectionState(
    status = when {
        pairingLost -> ConnectionState.Status.PairingLost
        state.subscribeConnected -> ConnectionState.Status.Connected
        state.subscribeExhausted -> ConnectionState.Status.Offline
        state.subscribeHadFailure -> ConnectionState.Status.Reconnecting
        else -> ConnectionState.Status.Unknown
    },
    daysUnreachable = daysUnreachable,
)

internal interface TimelineChannel {
    val loader: TimelineLoader?

    suspend fun loadPage(cursor: String?): TimelinePage

    suspend fun loadAlbums(): AlbumListReply? = null

    suspend fun subscribe(
        onConnected: suspend () -> Unit = {},
        onInvalidated: suspend () -> Unit,
    )

    fun onRefreshed(hashes: Set<String>)

    fun onAppended(hashes: Set<String>)
}

internal class LoaderTimelineChannel(private val l: TimelineLoader) : TimelineChannel {
    override val loader: TimelineLoader get() = l
    override suspend fun loadPage(cursor: String?): TimelinePage = l.page(cursor)
    override suspend fun loadAlbums(): AlbumListReply? = runCatching { l.albums() }.getOrNull()
    override suspend fun subscribe(
        onConnected: suspend () -> Unit,
        onInvalidated: suspend () -> Unit,
    ) = l.subscribe(onConnected, onInvalidated)
    override fun onRefreshed(hashes: Set<String>) = l.onTimelineRefreshed(hashes)
    override fun onAppended(hashes: Set<String>) = l.onTimelineAppended(hashes)
}

internal enum class AppendPageResult {
    APPENDED,
    ALREADY_IN_FLIGHT,
    STALE_IGNORED,
    FAILED,
}

internal class TimelineSubscriptionHolder(
    private val scope: CoroutineScope,
    private val currentPairing: () -> Pairing?,
    private val channelFor: (Pairing) -> TimelineChannel,
    private val offlineIndex: OfflineIndexStore? = null,
    private val log: (String) -> Unit = {},
) {
    internal var state by mutableStateOf(SubscriptionSessionState())
        private set

    var items by mutableStateOf<List<AssetMeta>>(emptyList())
        private set

    var albums by mutableStateOf(OfflineAlbumSnapshot())
        private set

    var next by mutableStateOf<String?>(null)
        private set

    var appendError by mutableStateOf<String?>(null)
        private set

    var loading by mutableStateOf(false)
        private set

    var showingOfflineIndex by mutableStateOf(false)
        private set

    var refreshing by mutableStateOf(false)
        private set

    var refreshGeneration by mutableIntStateOf(0)
        private set

    var error by mutableStateOf<String?>(null)
        private set

    var loader by mutableStateOf<TimelineLoader?>(null)
        private set

    private var job: Job? = null
    private var sessionJob: Job? = null
    private var pollerJob: Job? = null
    private var refreshJob: Job? = null
    private var inFlightAppendCursor: String? = null
    private var inFlightAppendVersion: Long = -1L
    private var snapshotVersion: Long = 0L
    private var active = false
    private var targetPairing: Pairing? = null
    private var channel: TimelineChannel? = null

    internal fun connectionState(
        pairingLost: Boolean,
        daysUnreachable: Int? = null,
    ): ConnectionState = connectionStateOf(
        pairingLost = pairingLost,
        state = state,
        daysUnreachable = daysUnreachable,
    )

    fun start() {
        if (active) return
        active = true
        state = SubscriptionSessionState()
        targetPairing = null
        job = scope.launch { monitorLoop() }
        pollerJob = scope.launch { pollerLoop() }
    }

    fun stop() {
        active = false
        job?.cancel()
        job = null
        sessionJob?.cancel()
        sessionJob = null
        pollerJob?.cancel()
        pollerJob = null
        refreshJob?.cancel()
        refreshJob = null
        refreshing = false
        state = state.copy(subscribeConnected = false)
    }

    fun refresh() {
        if (!active || refreshing) return
        val ch = channel ?: return
        refreshing = true
        refreshJob?.cancel()
        refreshJob = scope.launch {
            try {
                refreshFullPage(ch)
                if (state.subscribeExhausted) retry()
            } catch (e: CancellationException) {
                throw e
            } catch (t: Throwable) {
                error = t.message
            } finally {
                refreshing = false
            }
        }
    }

    fun refreshAlbums() {
        if (!active) return
        val ch = channel ?: return
        scope.launch {
            runCatching { ch.loadAlbums() }.getOrNull()?.let { albumReply ->
                albums = OfflineAlbumSnapshot(albumsRev = albumReply.albumsRev, albums = albumReply.albums)
                targetPairing?.daemonNodeId?.let { daemonId ->
                    runCatching { offlineIndex?.replaceAlbums(daemonId, albumReply.albumsRev, albumReply.albums) }
                }
            }
        }
    }

    fun retry() {
        if (!active) return
        state = onSubscriptionManualRetry(state)
        sessionJob?.cancel()
        sessionJob = null
        launchSession()
    }

    fun onDesktopReachable() {
        if (!active) return
        if (onSubscriptionDesktopReachable(state) == null) return
        log("subscribe: auto-resume (desktop reachable after exhausted)")
        retry()
    }

    private suspend fun CoroutineScope.monitorLoop() {
        while (isActive && active) {
            val pairing = currentPairing()
            if (pairing != targetPairing) {
                sessionJob?.cancel()
                sessionJob = null
                targetPairing = pairing
                channel = null
                loader = null
                items = emptyList()
                albums = OfflineAlbumSnapshot()
                next = null
                appendError = null
                inFlightAppendCursor = null
                inFlightAppendVersion = -1L
                snapshotVersion++
                error = null
                showingOfflineIndex = false
                state = SubscriptionSessionState()
                if (pairing != null) {
                    val ch = channelFor(pairing)
                    channel = ch
                    loader = ch.loader
                    val cachedAssets = runCatching { offlineIndex?.loadAssets(pairing.daemonNodeId).orEmpty() }
                        .getOrDefault(emptyList())
                    val cachedAlbums = runCatching { offlineIndex?.loadAlbums(pairing.daemonNodeId) }
                        .getOrNull() ?: OfflineAlbumSnapshot()
                    if (cachedAssets.isNotEmpty()) {
                        items = cachedAssets
                        albums = cachedAlbums
                        showingOfflineIndex = true
                        loading = false
                    } else {
                        albums = cachedAlbums
                        loading = true
                    }
                    launchSession()
                } else {
                    loading = false
                }
            }
            delay(SUBSCRIBE_MONITOR_POLL_MS)
        }
    }

    private fun launchSession() {
        val ch = channel ?: return
        sessionJob = scope.launch { sessionLoop(ch) }
    }

    private suspend fun CoroutineScope.sessionLoop(ch: TimelineChannel) {
        try {
            if (items.isEmpty()) loading = true
            refreshFullPage(ch)
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            error = t.message
            if (items.isNotEmpty()) {
                showingOfflineIndex = true
            }
        } finally {
            loading = false
        }
        if (!isActive || !active) return

        var connectedAt: Long? = null
        while (isActive && active && !state.subscribeExhausted) {
            state = onSubscriptionSessionStarted(state)
            connectedAt = null
            try {
                ch.subscribe(
                    onConnected = {
                        state = onSubscriptionConnected(state)
                        connectedAt = System.currentTimeMillis()
                        log("subscribe: connected")
                        if (error != null) {
                            try {
                                refreshFullPage(ch)
                            } catch (e: CancellationException) {
                                throw e
                            } catch (_: Throwable) {
                            }
                        }
                    },
                ) {
                    try {
                        refreshFullPage(ch)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Throwable) {
                    }
                }
                log("subscribe: ended (peer closed)")
            } catch (e: CancellationException) {
                throw e
            } catch (rejected: SubscribeRejectedException) {
                log("subscribe: rejected by the desktop (${rejected.code}: ${rejected.reason})")
            } catch (t: Throwable) {
                log("subscribe: ended (${t::class.simpleName}: ${t.message})")
            }
            val wasLive = connectedAt?.let {
                System.currentTimeMillis() - it >= SUBSCRIBE_WAS_LIVE_MS
            } ?: false
            val ended = onSubscriptionEnded(state, wasLive)
            state = ended.state
            if (ended.state.subscribeExhausted) {
                log("subscribe: exhausted (backoff used up), waiting for manual retry or desktop reachable")
            }
            ended.delayMs?.let { delay(it) }
        }
    }

    private suspend fun refreshFullPage(ch: TimelineChannel) {
        val page = ch.loadPage(null)
        snapshotVersion++
        inFlightAppendCursor = null
        inFlightAppendVersion = -1L
        items = page.items
        next = page.next
        appendError = null
        showingOfflineIndex = false
        targetPairing?.daemonNodeId?.let { daemonId ->
            runCatching { offlineIndex?.replaceAssets(daemonId, page.items) }
        }
        ch.loadAlbums()?.let { albumReply ->
            albums = OfflineAlbumSnapshot(albumsRev = albumReply.albumsRev, albums = albumReply.albums)
            targetPairing?.daemonNodeId?.let { daemonId ->
                runCatching { offlineIndex?.replaceAlbums(daemonId, albumReply.albumsRev, albumReply.albums) }
            }
        }
        ch.onRefreshed(page.items.map { it.hash }.toSet())
        error = null
        refreshGeneration++
    }

    suspend fun appendNextPage(
        cursor: String,
        expectedVersion: Long? = null,
    ): AppendPageResult {
        val capturedVersion = snapshotVersion
        if (cursor != next || (expectedVersion != null && expectedVersion != capturedVersion)) {
            return AppendPageResult.STALE_IGNORED
        }
        if (inFlightAppendCursor == cursor && inFlightAppendVersion == capturedVersion) {
            return AppendPageResult.ALREADY_IN_FLIGHT
        }
        val ch = channel ?: run {
            appendError = "no active channel"
            return AppendPageResult.FAILED
        }
        inFlightAppendCursor = cursor
        inFlightAppendVersion = capturedVersion
        appendError = null
        try {
            val page = ch.loadPage(cursor)
            if (snapshotVersion != capturedVersion || channel !== ch || next != cursor) {
                return AppendPageResult.STALE_IGNORED
            }
            val seen = items.mapTo(HashSet(items.size)) { it.hash }
            val fresh = page.items.filter { seen.add(it.hash) }
            if (fresh.isNotEmpty()) {
                items = items + fresh
                targetPairing?.daemonNodeId?.let { daemonId ->
                    runCatching { offlineIndex?.upsertAssets(daemonId, fresh) }
                }
                ch.onAppended(fresh.map { it.hash }.toSet())
            }
            next = if (page.next == cursor) null else page.next
            appendError = null
            return AppendPageResult.APPENDED
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            if (snapshotVersion == capturedVersion && channel === ch) {
                appendError = t.message ?: t::class.simpleName ?: "append failed"
            }
            return AppendPageResult.FAILED
        } finally {
            if (inFlightAppendCursor == cursor && inFlightAppendVersion == capturedVersion) {
                inFlightAppendCursor = null
                inFlightAppendVersion = -1L
            }
        }
    }

    private suspend fun CoroutineScope.pollerLoop() {
        while (isActive && active) {
            delay(FULL_REFRESH_FALLBACK_MS)
            if (currentPairing() == null) continue
            val ch = channel ?: continue
            try {
                val page = ch.loadPage(null)
                val known = items.map { it.hash }.toSet()
                val fresh = page.items.filter { it.hash !in known }
                if (fresh.isNotEmpty()) {
                    items = fresh + items
                    targetPairing?.daemonNodeId?.let { daemonId ->
                        runCatching { offlineIndex?.upsertAssets(daemonId, fresh) }
                    }
                    ch.onAppended(fresh.map { it.hash }.toSet())
                }
            } catch (_: Throwable) {
            }
        }
    }
}
