package com.hawkeyexb.ppass.backup

import com.hawkeyexb.ppass.proto.Reason
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.DaemonUnreachableException
import com.hawkeyexb.ppass.transport.EndpointBindTimeoutException
import com.hawkeyexb.ppass.transport.OriginalExceedsDeclaredSizeException
import com.hawkeyexb.ppass.transport.OriginalHashMismatchException
import com.hawkeyexb.ppass.transport.PeerAddrParts
import com.hawkeyexb.ppass.transport.PeerClosedException
import java.io.File
import java.io.IOException
import kotlinx.coroutines.CancellationException

/**
 * 第 1 层 L3 远端传输端口错误分类（#1732 0.13.3）。
 */
internal sealed class RemoteBlobException(
    message: String,
    cause: Throwable? = null,
) : IOException(message, cause) {
    class ComputerOffline(message: String, cause: Throwable? = null) : RemoteBlobException(message, cause)
    class NotFound(val hash: String, cause: Throwable? = null) :
        RemoteBlobException("original $hash not found on computer", cause)
    class ExceedsDeclaredSize(val declared: Long, val got: Long, cause: Throwable? = null) :
        RemoteBlobException("original grew past declared $declared bytes (got $got)", cause)
    class IntegrityMismatch(message: String, cause: Throwable? = null) : RemoteBlobException(message, cause)
    class TransportFailed(message: String, cause: Throwable? = null) : RemoteBlobException(message, cause)
}

/**
 * 第 1 层 L3 远端传输端口抽象：屏蔽 iroh / DaemonClient 细节，便于协调器与单测替换。
 */
internal interface RemoteBlobPort {
    fun isComputerOnline(): Boolean

    suspend fun downloadOriginal(
        hash: String,
        dest: File,
        declaredBytes: Long,
        onProgress: (receivedBytes: Long, declaredBytes: Long) -> Unit = { _, _ -> },
    ): Long
}

internal fun isNotFoundRejectionMessage(message: String?): Boolean {
    if (message.isNullOrBlank()) return false
    val wire = Reason.NOT_FOUND.wire
    return message.contains("rejected: $wire") ||
        message.endsWith(": $wire") ||
        message.equals(wire, ignoreCase = true)
}

internal fun classifyDownloadFailure(hash: String, throwable: Throwable): RemoteBlobException {
    if (throwable is CancellationException) throw throwable
    if (throwable is RemoteBlobException) return throwable
    var curr: Throwable? = throwable
    var depth = 0
    while (curr != null && depth < 12) {
        when (curr) {
            is OriginalExceedsDeclaredSizeException ->
                return RemoteBlobException.ExceedsDeclaredSize(0L, 0L, throwable)
            is OriginalHashMismatchException ->
                return RemoteBlobException.IntegrityMismatch(curr.message ?: "hash mismatch", throwable)
            is DaemonUnreachableException,
            is EndpointBindTimeoutException,
            is PeerClosedException,
            -> return RemoteBlobException.ComputerOffline(curr.message ?: "computer offline", throwable)
            is IllegalStateException -> if (isNotFoundRejectionMessage(curr.message)) {
                return RemoteBlobException.NotFound(hash, throwable)
            }
        }
        curr = curr.cause
        depth++
    }
    if (isNotFoundRejectionMessage(throwable.message)) {
        return RemoteBlobException.NotFound(hash, throwable)
    }
    return RemoteBlobException.TransportFailed(throwable.message ?: "download failed", throwable)
}

internal class DaemonRemoteBlobPort(
    private val online: () -> Boolean,
    private val download: suspend (hash: String, dest: File, declaredBytes: Long, onProgress: (Long, Long) -> Unit) -> Long,
) : RemoteBlobPort {

    constructor(
        client: DaemonClient,
        peer: PeerAddrParts,
        ensureBound: suspend () -> Unit,
        online: () -> Boolean,
    ) : this(
        online = online,
        download = { hash, dest, declaredBytes, onProgress ->
            ensureBound()
            client.downloadAsset(peer, hash, dest, declaredBytes, onProgress)
        },
    )

    override fun isComputerOnline(): Boolean = online()

    override suspend fun downloadOriginal(
        hash: String,
        dest: File,
        declaredBytes: Long,
        onProgress: (receivedBytes: Long, declaredBytes: Long) -> Unit,
    ): Long = try {
        download(hash, dest, declaredBytes, onProgress)
    } catch (e: CancellationException) {
        throw e
    } catch (t: Throwable) {
        throw classifyDownloadFailure(hash, t)
    }
}
