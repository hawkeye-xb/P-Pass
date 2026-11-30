// P-Pass protocol — Kotlin mirror of crates/proto (verified by GoldenDriftTest).
package com.hawkeyexb.ppass.proto

import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject

const val PROTO_VER: Int = 3
const val MIN_SUPPORTED_VER: Int = 3

/** Sentinel version for pre-v2 frames without `ver` / `min_ver`. */
const val V1: Int = 1

val ProtoJson: Json = Json {
    ignoreUnknownKeys = true
    explicitNulls = false
    encodeDefaults = true
}

// ── Envelope ────────────────────────────────────────

@Serializable
data class Req(
    val id: String = "",
    val method: String = "",
    val params: JsonElement = JsonNull,
    @SerialName("min_ver") val minVer: Int = MIN_SUPPORTED_VER,
    val ver: Int = PROTO_VER,
)

@Serializable
data class RespError(
    val code: String = "",
    val reason: String = "",
    val params: JsonObject? = null,
)

val RespError.reasonKind: Reason get() = Reason.fromWire(reason)

/** Mirror of `proto::Reason`; unknown wire values decode to [UNKNOWN] while keeping raw [RespError.reason]. */
enum class Reason(val wire: String) {
    NOT_PAIRED("not_paired"),
    ROLE_FORBIDDEN("role_forbidden"),
    PAIR_TOKEN_INVALID("pair_token_invalid"),
    PAIR_CODE_WRONG("pair_code_wrong"),
    PHONE_OUTDATED("phone_outdated"),
    DESKTOP_OUTDATED("desktop_outdated"),
    UNSUPPORTED_METHOD("unsupported_method"),
    BAD_REQUEST("bad_request"),
    NOT_FOUND("not_found"),
    INTERNAL("internal"),
    BACKUP_FAILED("backup_failed"),
    STORAGE_FULL("storage_full"),
    LIBRARY_UNAVAILABLE("library_unavailable"),
    STORAGE_FAILED("storage_failed"),
    FETCH_FAILED("fetch_failed"),
    PAIRING_MISMATCH("pairing_mismatch"),
    GRANT_NOT_FOUND("grant_not_found"),
    GRANT_CONFLICT("grant_conflict"),
    CANCELLED("cancelled"),
    UNKNOWN("");

    companion object {
        fun fromWire(wire: String): Reason =
            entries.firstOrNull { it != UNKNOWN && it.wire == wire } ?: UNKNOWN
    }
}

@Serializable
data class Resp(
    val id: String = "",
    val ok: Boolean = false,
    val result: JsonElement? = null,
    val error: RespError? = null,
    val ver: Int = V1,
    @SerialName("min_ver") val minVer: Int = V1,
)

// ── Hello ───────────────────────────────────────────

@Serializable
data class Hello(
    @SerialName("proto_ver") val protoVer: Int = PROTO_VER,
    val capabilities: List<String> = emptyList(),
    @SerialName("device_name") val deviceName: String = "",
    @SerialName("pairing_id") val pairingId: String? = null,
    val health: HelloHealth? = null,
)

@Serializable
data class HelloHealth(
    @SerialName("free_bytes") val freeBytes: Long? = null,
    @SerialName("library_writable") val libraryWritable: Boolean = true,
    @SerialName("index_ok") val indexOk: Boolean = true,
)

// ── Pair ────────────────────────────────────────────

@Serializable
data class PairRequest(
    val token: String = "",
    @SerialName("device_name") val deviceName: String = "",
    val role: String = "member",
    // null (never false) so legacy frames omit the key, matching Rust skip_serializing_if.
    @SerialName("ack_then_poll") val ackThenPoll: Boolean? = null,
    @SerialName("pake_a") val pakeA: String? = null,
)

@Serializable
data class PairAccepted(
    @SerialName("storage_device_name") val storageDeviceName: String = "",
    @SerialName("pairing_id") val pairingId: String = "",
)

@Serializable
data class PairSubmitted(
    val accepted: Boolean = false,
    @SerialName("request_id") val requestId: String = "",
    @SerialName("ttl_ms") val ttlMs: Long = 0,
)

@Serializable
data class PairStatusRequest(
    @SerialName("request_id") val requestId: String = "",
)

@Serializable
data class PairStatusReply(
    val state: String = "",
    val accepted: PairAccepted? = null,
    @SerialName("pake_b") val pakeB: String? = null,
    @SerialName("confirm_b") val confirmB: String? = null,
)

object PairStatusState {
    const val PENDING = "pending"
    const val ACCEPTED = "accepted"
    const val DENIED = "denied"
    const val EXPIRED = "expired"
    const val FAILED = "failed"
    const val NOT_FOUND = "not_found"
}

@Serializable
data class PairConfirmRequest(
    @SerialName("request_id") val requestId: String = "",
    @SerialName("confirm_a") val confirmA: String = "",
)

// ── Timeline ────────────────────────────────────────

@Serializable
data class TimelineQuery(
    val cursor: String? = null,
    val limit: Int = 200,
)

@Serializable
data class TimelinePage(
    val items: List<AssetMeta> = emptyList(),
    val next: String? = null,
)

@Serializable
data class AssetMeta(
    val hash: String = "",
    @SerialName("taken_at") val takenAt: Long = 0,
    @SerialName("media_type") val mediaType: String = "",
    val width: Int = 0,
    val height: Int = 0,
    val bytes: Long = 0,
    @SerialName("src_device") val srcDevice: String? = null,
)

// ── Thumbnail ───────────────────────────────────────

/** Wire format: a bare u32 (256 / 1024), same as the Rust enum. */
@Serializable(with = ThumbSizeSerializer::class)
enum class ThumbSize(val px: Int) {
    S256(256),
    S1024(1024);
}

object ThumbSizeSerializer : KSerializer<ThumbSize> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("ThumbSize", PrimitiveKind.INT)

    override fun serialize(encoder: Encoder, value: ThumbSize) =
        encoder.encodeInt(value.px)

    override fun deserialize(decoder: Decoder): ThumbSize =
        when (val v = decoder.decodeInt()) {
            256 -> ThumbSize.S256
            1024 -> ThumbSize.S1024
            else -> throw IllegalArgumentException(
                "unknown ThumbSize: $v (expected 256 or 1024)"
            )
        }
}

@Serializable
data class ThumbGet(
    val hash: String = "",
    val size: ThumbSize = ThumbSize.S256,
)

@Serializable
data class ThumbData(
    @SerialName("jpeg_base64") val jpegBase64: String = "",
    // daemon 回占位图时置 true（真图时 Rust 侧不序列化）；手机端拒存 thumbCache，保持骨架态待重试。
    val placeholder: Boolean = false,
    @SerialName("retry_after_ms") val retryAfterMs: Long = 0,
)

// ── Blob transfer ───────────────────────────────────

@Serializable
data class BlobTicketRequest(val hash: String = "")

@Serializable
data class BlobTicketResponse(val ticket: String = "")

// ── Single-item Flow delivery ───────────────────────

/** Kotlin mirror of proto::FlowFetchRequest. */
@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class FlowFetchRequest(
    @SerialName("queue_sequence") val queueSequence: Long = 0L,
    @SerialName("pairing_id") val pairingId: String = "",
    @SerialName("lease_token") val leaseToken: String = "",
    @SerialName("content_hash") val contentHash: String = "",
    @SerialName("file_name") val fileName: String = "",
    @SerialName("media_type") val mediaType: String = "",
    /** Native iroh-blobs ticket for this exact hash. */
    val provider: String = "",
    // DESK-12: MediaStore DATE_TAKEN (unix ms; 0 = unknown) — Desktop uses
    // this only when the file itself has no EXIF, instead of falling back
    // to its own local mtime (which for a Flow-delivered file is the
    // export/ingest moment, not the real capture moment).
    @SerialName("capture_at_ms") val captureAtMs: Long = 0L,
    @SerialName("size_bytes") val sizeBytes: Long = 0L,
    /** `"picked"` 或 `"auto"`（默认不上线，保持与旧桌面兼容）。 */
    @EncodeDefault(EncodeDefault.Mode.NEVER) val source: String = FLOW_SOURCE_AUTO,
)

const val FLOW_SOURCE_AUTO = "auto"
const val FLOW_SOURCE_PICKED = "picked"

@Serializable
data class FlowSupersedeRequest(
    @SerialName("pairing_id") val pairingId: String = "",
    @SerialName("old_hash") val oldHash: String = "",
    @SerialName("new_hash") val newHash: String = "",
    val provider: String = "",
)

@Serializable
data class FlowFailedPush(
    @SerialName("node_id") val nodeId: String = "",
    @SerialName("queue_sequence") val queueSequence: Long = 0L,
    @SerialName("pairing_id") val pairingId: String = "",
    @SerialName("lease_token") val leaseToken: String = "",
    val reason: String = "",
)

@Serializable
data class FlowSupersedeReply(
    val outcome: String = "",
    val reason: String = "",
)

enum class SupersedeRefusal(val wire: String) {
    OLD_MISSING("old_missing"),
    NOT_UPLOADER("not_uploader"),
    OLD_CHANGED("old_changed"),
    UNKNOWN_FORMAT("unknown_format"),
    REGION_TOO_LARGE("region_too_large"),
    SIZE_MISMATCH("size_mismatch"),
    INCOMPLETE_RANGES("incomplete_ranges"),
    NOT_A_REDACTION("not_a_redaction"),
    HASH_MISMATCH("hash_mismatch"),
    PAIRING_MISMATCH("pairing_mismatch"),
    BAD_REQUEST("bad_request"),
    FETCH_FAILED("fetch_failed"),
    UNKNOWN("");

    companion object {
        fun fromWire(wire: String): SupersedeRefusal =
            entries.firstOrNull { it != UNKNOWN && it.wire == wire } ?: UNKNOWN
    }
}

@Serializable
data class FlowCompletionReceipt(
    @SerialName("queue_sequence") val queueSequence: Long = 0L,
    @SerialName("receipt_id") val receiptId: String = "",
    @SerialName("pairing_id") val pairingId: String = "",
    @SerialName("lease_token") val leaseToken: String = "",
    @SerialName("content_hash") val contentHash: String = "",
)

// ── Control-plane Flow queries ──────────────────────

/** Identifies one exact grant tuple for `flow.status`/`flow.suspend`/`flow.cancel_tuple` without needing content_hash/provider. */
@Serializable
data class FlowTupleRef(
    @SerialName("queue_sequence") val queueSequence: Long = 0L,
    @SerialName("pairing_id") val pairingId: String = "",
    @SerialName("lease_token") val leaseToken: String = "",
)

@Serializable
data class FlowStatusReply(
    val state: String = "",
    val receipt: FlowCompletionReceipt? = null,
    @SerialName("task_running") val taskRunning: Boolean = false,
)

// ── Flow audit outbox delivery ──────────────────────

@Serializable
data class FlowAuditEvent(
    @SerialName("event_id") val eventId: String = "",
    val kind: String = "",
    @SerialName("round_id") val roundId: String? = null,
    @SerialName("occurred_at_ms") val occurredAtMs: Long = 0L,
    val payload: Map<String, String> = emptyMap(),
)

@Serializable
data class FlowAuditSubmit(
    val events: List<FlowAuditEvent> = emptyList(),
)

@Serializable
data class FlowAuditAccepted(
    @SerialName("event_ids") val eventIds: List<String> = emptyList(),
)

// ── Backup pipeline ─────────────────────────────────

@Serializable
data object BackupBegin

@Serializable
data class BackupItem(
    val hash: String = "",
    @SerialName("file_name") val fileName: String = "",
    @SerialName("media_type") val mediaType: String = "",
)

@Serializable
data class BackupManifest(
    val hashes: List<String> = emptyList(),
    val items: List<BackupItem> = emptyList(),
    val provider: String? = null,
)

@Serializable
data class BackupPresenceQuery(
    val hashes: List<String> = emptyList(),
)

@Serializable
data class BackupMissing(
    val hashes: List<String> = emptyList(),
)

@Serializable
data class BackupCommit(
    val generation: Long? = null,
)

// ── Diagnostics ─────────────────────────────────────

@Serializable
data object DiagStatusQuery

@Serializable
data class DiagStatus(
    val state: String = "",
    val detail: String? = null,
)

// ── Constants ───────────────────────────────────────

object Methods {
    const val HELLO = "hello"
    const val PAIR_REQUEST = "pair.request"
    const val PAIR_STATUS = "pair.status"
    const val PAIR_CANCEL = "pair.cancel"
    const val PAIR_CONFIRM = "pair.confirm"
    const val TIMELINE_PAGE = "timeline.page"
    const val ASSET_META = "asset.meta"
    const val THUMB_GET = "thumb.get"
    const val ASSET_BLOB_TICKET = "asset.blob_ticket"
    const val FLOW_OFFER = "flow.offer"
    const val FLOW_STATUS = "flow.status"
    /** Interrupts the active fetch task while keeping the grant active. */
    const val FLOW_SUSPEND = "flow.suspend"
    const val FLOW_CANCEL_TUPLE = "flow.cancel_tuple"
    const val FLOW_AUDIT_SUBMIT = "flow.audit.submit"
    const val FLOW_SUPERSEDE = "flow.supersede"
    const val BACKUP_BEGIN = "backup.begin"
    const val BACKUP_MANIFEST = "backup.manifest"
    const val BACKUP_PRESENCE = "backup.presence"
    const val BACKUP_COMMIT = "backup.commit"
    const val DIAG_STATUS = "diag.status"
    const val TIMELINE_SUBSCRIBE = "timeline.subscribe"
}

const val FLOW_SUPERSEDE_CAPABILITY = "flow.supersede.v1"

object Codes {
    const val NOT_AUTHORIZED = "NOT_AUTHORIZED"
    const val INVALID_REQUEST = "INVALID_REQUEST"
    const val NOT_FOUND = "NOT_FOUND"
    const val STORAGE_FULL = "STORAGE_FULL"
    const val VERSION_MISMATCH = "VERSION_MISMATCH"
    const val INTERNAL = "INTERNAL"
    const val DESKTOP_STORAGE = "DESKTOP_STORAGE"
    const val PATH_FAILED = "PATH_FAILED"
    const val FLOW_REJECTED = "FLOW_REJECTED"
}
