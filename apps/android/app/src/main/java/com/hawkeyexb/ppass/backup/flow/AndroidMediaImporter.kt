// 原图 → 手机侧 iroh store（引用优先，条件不满足回退复制；导入与供数分两步）。
package com.hawkeyexb.ppass.backup.flow

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import java.io.FileNotFoundException

/**
 * [MediaImporter] 实现：导入返回即关闭只读描述符；原生侧校验 `dataPath` 与描述符一致，否则回退复制。
 * Android 10+ 有 `ACCESS_MEDIA_LOCATION` 时通过 `MediaStore.setRequireOriginal` 读原样字节，
 * 否则（含读取瞬间权限被收回抛 [UnsupportedOperationException]）如实标记 [ImportResult.Imported.locationRedacted]。
 */
internal class AndroidMediaImporter(
    private val bridge: IrohBlobsProviderBridge,
    private val open: (String) -> AutoCloseable?,
    private val log: FlowLogger = FlowLogger {},
    private val openOriginal: (String) -> AutoCloseable? = open,
    private val locationReadable: () -> Boolean = { true },
) : MediaImporter {

    override fun import(mediaId: Long, contentUri: String, dataPath: String?, ownership: ImportOwnershipToken): ImportResult =
        importFrom(mediaId, contentUri, dataPath, allowOriginal = true, expectedEpoch = ownership.expectedEpoch)

    /** 系统选择器 URI 无 `setRequireOriginal`，按普通描述符读并如实记 locationRedacted。 */
    override fun importPicked(contentUri: String, ownership: ImportOwnershipToken): ImportResult =
        importFrom(0L, contentUri, null, allowOriginal = false, expectedEpoch = ownership.expectedEpoch)

    private fun importFrom(
        mediaId: Long,
        contentUri: String,
        dataPath: String?,
        allowOriginal: Boolean,
        expectedEpoch: Long,
    ): ImportResult {
        // 入口快速核验：跨断开/同电脑重配后在打开 ContentResolver 描述符之前即拒绝（零文件/FD 打开）。
        if (bridge.currentRevokeEpoch() != expectedEpoch) {
            return ImportResult.RevokedEpoch
        }
        var original = allowOriginal && locationReadable()
        val source = try {
            if (original) {
                try {
                    openOriginal(contentUri)
                } catch (_: UnsupportedOperationException) {
                    original = false
                    open(contentUri)
                }
            } else {
                open(contentUri)
            }
        } catch (_: FileNotFoundException) {
            null
        } catch (_: SourceMissingException) {
            null
        } ?: return ImportResult.SourceMissing
        val imported = try {
            source.use { bridge.importMedia(dataPath, it, expectedEpoch) }
        } catch (_: RevokedEpochException) {
            return ImportResult.RevokedEpoch
        }
        if (!imported.byReference) {
            // 引用回退到复制会多读写整张图，保留可见日志以便排查。
            log.log("import media=$mediaId copied: fallback=${imported.fallback} ${imported.detail.orEmpty()}")
        }
        return ImportResult.Imported(
            contentHash = imported.contentHash,
            sizeBytes = imported.sizeBytes,
            byReference = imported.byReference,
            locationRedacted = !original,
            importId = imported.importId,
            revokeEpoch = imported.revokeEpoch,
        )
    }

    override fun beginServeReservation(): Long = bridge.beginServeReservation()

    override fun cancelServeReservation(reservationId: Long) = bridge.cancelServeReservation(reservationId)

    /** 原图已删 / 已变 → [SourceMissingException]；这份内容没导入过或已 release → IllegalStateException。 */
    override fun serve(lease: ProviderLease, reservationId: Long): ServedProviderLease =
        bridge.serve(lease, reservationId)

    override fun pause(served: ServedProviderLease) {
        try {
            bridge.pause(served)
        } catch (failure: Exception) {
            log.log("pause leaseGen=${served.leaseGen} failed; ignoring: $failure")
        }
    }

    override fun release(handle: ImportHandle) {
        try {
            bridge.release(handle)
        } catch (failure: Exception) {
            log.log("release ${handle.contentHash.take(8)}#${handle.importId} failed; ignoring: $failure")
        }
    }

    companion object {
        fun forContentResolver(context: Context, bridge: IrohBlobsProviderBridge, log: FlowLogger): AndroidMediaImporter {
            val app = context.applicationContext
            val resolver = app.contentResolver
            return AndroidMediaImporter(
                bridge,
                open = { uri -> resolver.openFileDescriptor(Uri.parse(uri), "r") },
                log = log,
                openOriginal = { uri ->
                    val parsed = Uri.parse(uri)
                    val target = if (Build.VERSION.SDK_INT >= 29) MediaStore.setRequireOriginal(parsed) else parsed
                    resolver.openFileDescriptor(target, "r")
                },
                locationReadable = { canReadMediaLocation(app) },
            )
        }

        /** 是否具备读取原样字节权限（Android 10 以下恒为真）。 */
        fun canReadMediaLocation(context: Context): Boolean =
            Build.VERSION.SDK_INT < 29 ||
                context.checkSelfPermission(Manifest.permission.ACCESS_MEDIA_LOCATION) == PackageManager.PERMISSION_GRANTED
    }
}
