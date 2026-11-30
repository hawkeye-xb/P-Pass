// 确定事件系统通知：只发「配对失效 / 相册权限降级 / 后台备份被停」三类需用户处理的事件；
// 状态落盘去重，通知开关与系统通知权限仅控制实际发送，后台从不申请 POST_NOTIFICATIONS。
package com.hawkeyexb.ppass.backup

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.content.ContextCompat
import com.hawkeyexb.ppass.backup.flow.PairingId
import com.hawkeyexb.ppass.backup.flow.flowDeliveryPairingLoss
import com.hawkeyexb.ppass.backup.folder.FolderAccess
import com.hawkeyexb.ppass.backup.folder.SafFolderTree
import com.hawkeyexb.ppass.battery.isIgnoringBatteryOptimizations
import com.hawkeyexb.ppass.io.atomicReplace
import com.hawkeyexb.ppass.log.PLog
import com.hawkeyexb.ppass.transport.PairingStore
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

enum class DefinitiveEvent { PAIRING_LOST, MEDIA_ACCESS_REVOKED, BACKGROUND_STOPPED }

sealed class DefinitiveNotice(val event: DefinitiveEvent) {
    data object PairingLost : DefinitiveNotice(DefinitiveEvent.PAIRING_LOST)

    data class MediaAccessRevoked(val now: MediaAccess) : DefinitiveNotice(DefinitiveEvent.MEDIA_ACCESS_REVOKED)

    data class BackgroundStopped(val batteryOnly: Boolean) : DefinitiveNotice(DefinitiveEvent.BACKGROUND_STOPPED)
}

data class DefinitiveFacts(
    val pairingId: String?,
    val pairingLost: Boolean,
    val mediaAccess: MediaAccess,
    val backgroundRequested: Boolean,
    val interruptionDetectedAt: Long?,
    val batteryWhitelisted: Boolean,
    val autoBackupRuleOn: Boolean = true,
    val hasUsableSource: Boolean,
)

@Serializable
data class DefinitiveNoticeState(
    val notifiedLostPairingId: String? = null,
    val lastMediaAccess: String? = null,
    val notifiedInterruptionAt: Long? = null,
    val lastBatteryWhitelisted: Boolean? = null,
)

data class DefinitiveDecision(
    val next: DefinitiveNoticeState,
    val post: List<DefinitiveNotice>,
    val cancel: Set<DefinitiveEvent>,
)

private fun rankOf(access: MediaAccess): Int = when (access) {
    MediaAccess.FULL -> 2
    MediaAccess.PARTIAL -> 1
    MediaAccess.NONE -> 0
}

fun decideDefinitiveNotices(prev: DefinitiveNoticeState, facts: DefinitiveFacts): DefinitiveDecision {
    val post = mutableListOf<DefinitiveNotice>()
    val cancel = mutableSetOf<DefinitiveEvent>()
    val paired = facts.pairingId != null

    // 配对失效以 pairingId 去重；被拒清理删配对后仍保留已发记录，直到重新配出新 pairingId 才复位撤销。
    var notifiedLostPairingId = prev.notifiedLostPairingId
    if (notifiedLostPairingId != null && facts.pairingId != null && notifiedLostPairingId != facts.pairingId) {
        notifiedLostPairingId = null
        cancel += DefinitiveEvent.PAIRING_LOST
    }
    if (paired && facts.pairingLost && notifiedLostPairingId != facts.pairingId) {
        post += DefinitiveNotice.PairingLost
        notifiedLostPairingId = facts.pairingId
        cancel -= DefinitiveEvent.PAIRING_LOST
    }

    val lastAccess = prev.lastMediaAccess?.let { name -> MediaAccess.entries.firstOrNull { it.name == name } }
    if (lastAccess != null && rankOf(facts.mediaAccess) < rankOf(lastAccess) && paired && facts.autoBackupRuleOn && !facts.hasUsableSource) {
        post += DefinitiveNotice.MediaAccessRevoked(facts.mediaAccess)
    }
    if (lastAccess != null && lastAccess != MediaAccess.FULL && facts.mediaAccess == MediaAccess.FULL) {
        cancel += DefinitiveEvent.MEDIA_ACCESS_REVOKED
    }

    val interruptionAt = facts.interruptionDetectedAt?.takeIf { facts.backgroundRequested }
    val newInterruption = interruptionAt != null && interruptionAt != prev.notifiedInterruptionAt
    val batteryReenabled = prev.lastBatteryWhitelisted == true && !facts.batteryWhitelisted && facts.backgroundRequested
    if (paired && (newInterruption || batteryReenabled)) {
        post += DefinitiveNotice.BackgroundStopped(batteryOnly = interruptionAt == null)
    }
    val wasStopped = prev.notifiedInterruptionAt != null || prev.lastBatteryWhitelisted == false
    val isStopped = interruptionAt != null || (!facts.batteryWhitelisted && facts.backgroundRequested)
    if (wasStopped && !isStopped) cancel += DefinitiveEvent.BACKGROUND_STOPPED

    return DefinitiveDecision(
        next = DefinitiveNoticeState(
            notifiedLostPairingId = notifiedLostPairingId,
            lastMediaAccess = facts.mediaAccess.name,
            notifiedInterruptionAt = interruptionAt,
            lastBatteryWhitelisted = facts.batteryWhitelisted,
        ),
        post = post,
        cancel = cancel,
    )
}

class DefinitiveNoticeStore(private val dir: File) {
    private val file = File(dir, "definitive_notices.json")
    private val json = Json { ignoreUnknownKeys = true }

    fun load(): DefinitiveNoticeState =
        if (file.isFile) {
            runCatching { json.decodeFromString(DefinitiveNoticeState.serializer(), file.readText()) }
                .getOrDefault(DefinitiveNoticeState())
        } else {
            DefinitiveNoticeState()
        }

    fun save(state: DefinitiveNoticeState) {
        dir.mkdirs()
        val tmp = File(dir, "definitive_notices.json.tmp")
        tmp.writeText(json.encodeToString(DefinitiveNoticeState.serializer(), state))
        check(atomicReplace(tmp, file)) { "cannot persist definitive_notices.json" }
    }
}

interface DefinitiveEventNotifier {
    fun enabled(): Boolean
    fun post(notice: DefinitiveNotice)
    fun cancel(event: DefinitiveEvent)
}

/** 先落盘状态推进再尽力发送系统通知，确保开关关闭时状态不积压补发。 */
class DefinitiveEventMonitor(
    private val store: DefinitiveNoticeStore,
    private val notifier: DefinitiveEventNotifier,
) {
    fun evaluate(facts: DefinitiveFacts) = synchronized(LOCK) {
        val decision = decideDefinitiveNotices(store.load(), facts)
        store.save(decision.next)
        decision.cancel.forEach { runCatching { notifier.cancel(it) } }
        if (decision.post.isNotEmpty() && runCatching { notifier.enabled() }.getOrDefault(false)) {
            decision.post.forEach { runCatching { notifier.post(it) } }
        }
        decision
    }

    private companion object {
        val LOCK = Any()
    }
}

fun currentMediaAccess(context: Context): MediaAccess = mediaAccessOf(
    imagesGranted = ContextCompat.checkSelfPermission(
        context,
        if (Build.VERSION.SDK_INT >= 33) Manifest.permission.READ_MEDIA_IMAGES else Manifest.permission.READ_EXTERNAL_STORAGE,
    ) == PackageManager.PERMISSION_GRANTED,
    visualSelectedGranted = ContextCompat.checkSelfPermission(
        context, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
    ) == PackageManager.PERMISSION_GRANTED,
    sdkInt = Build.VERSION.SDK_INT,
)

internal fun definitiveFactsOf(context: Context): DefinitiveFacts {
    val dir = context.filesDir
    val pairing = PairingStore(dir).load()
    val pid = pairing?.pairingId
    val health = BackupHealthPrefs(dir).load()
    val mediaAccess = currentMediaAccess(context)
    val autoRuleOn = autoBackupRulePrefs(context).enabled()
    val hasUsableSource = if (pairing != null && autoRuleOn && mediaAccess != MediaAccess.FULL) {
        val store = BackupScopeStore(context, pairing.daemonNodeId)
        // 轻查根目录确认当前 SAF 授权仍有效，不递归枚举素材。
        val readableFolders = FolderAccess.registry(context).allRecords().filter { folder ->
            runCatching { SafFolderTree(context, Uri.parse(folder.treeUri)).checkReadable() }.isSuccess
        }.mapTo(HashSet()) { it.bucketId }
        SourceAvailability.usableSource(
            selected = store.selectedBucketIds(),
            known = store.knownBucketIds().orEmpty(),
            existingFolders = readableFolders,
            existingAlbums = null,
            photoAccess = mediaAccess,
        )
    } else {
        false
    }
    return DefinitiveFacts(
        pairingId = pid,
        pairingLost = pid != null && flowDeliveryPairingLoss.isLost(PairingId(pid)),
        mediaAccess = mediaAccess,
        backgroundRequested = AutoBackupPrefs(dir).requested(),
        interruptionDetectedAt = health.detectedAt.takeIf { health.interruptedUnacknowledged },
        batteryWhitelisted = isIgnoringBatteryOptimizations(context),
        autoBackupRuleOn = autoRuleOn,
        hasUsableSource = hasUsableSource,
    )
}

/** 进程启动、Worker 唤醒、回前台及配对失效时幂等评估确定事件，吞掉发送异常。 */
fun evaluateDefinitiveEvents(context: Context) {
    val app = context.applicationContext
    runCatching {
        DefinitiveEventMonitor(
            DefinitiveNoticeStore(app.filesDir),
            SystemDefinitiveEventNotifier(app, NotifyOnFailurePrefs(app.filesDir)),
        ).evaluate(definitiveFactsOf(app))
    }.onFailure { PLog.w("PPassNotice", "definitive event evaluation failed", it) }
}
