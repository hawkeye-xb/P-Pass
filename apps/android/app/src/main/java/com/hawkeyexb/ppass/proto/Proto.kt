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

/** The single Json instance every wire encode/decode must go through. */
val ProtoJson: Json = Json {
    ignoreUnknownKeys = true
    explicitNulls = false
    encodeDefaults = true
}

// ── Envelope ────────────────────────────────────────

/** RPC request envelope carrying [PROTO_VER] and [MIN_SUPPORTED_VER]. */
@Serializable
data class Req(
    val id: String = "",
    val method: String = "",
    val params: JsonElement = JsonNull,
    @SerialName("min_ver") val minVer: Int = MIN_SUPPORTED_VER,
    val ver: Int = PROTO_VER,
)

/** Protocol v2 error payload; the phone branches on [reason] and owns user-facing wording. */
@Serializable
data class RespError(
    val code: String = "",
    val reason: String = "",
    val params: JsonObject? = null,
)

/** [RespError.reason] mapped onto the registry; anything unregistered is [Reason.UNKNOWN]. */
val RespError.reasonKind: Reason get() = Reason.fromWire(reason)

/** Mirror of `proto::Reason`; unknown wire values decode to [UNKNOWN] while keeping raw [RespError.reason]. */
enum class Reason(val wire: String) {
    NOT_PAIRED("not_paired"),
    ROLE_FORBIDDEN("role_forbidden"),
    PAIR_TOKEN_INVALID("pair_token_invalid"),
    /** The pairing confirmation code typed on the computer did not match the one shown on this phone. */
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

/** RPC response envelope; `ver` / `min_ver` default to [V1] when omitted by a pre-v2 desktop. */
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
    /** Desktop health status; null from legacy desktops means healthy. */
    val health: HelloHealth? = null,
)

/** Fixed-schema `health` block in `hello` replies. */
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
    /** True requests queued ack + `pair.status` polling; null (never false) omits key for legacy frames. */
    @SerialName("ack_then_poll") val ackThenPoll: Boolean? = null,
    /** Phone SPAKE2 message (66-char hex), required by v3+ desktops. */
    @SerialName("pake_a") val pakeA: String? = null,
)

@Serializable
data class PairAccepted(
    @SerialName("storage_device_name") val storageDeviceName: String = "",
    @SerialName("pairing_id") val pairingId: String = "",
)

/** Queued reply for `pair.request` when [PairRequest.ackThenPoll] is true; poll [requestId]. */
@Serializable
data class PairSubmitted(
    val accepted: Boolean = false,
    @SerialName("request_id") val requestId: String = "",
    /** Polling deadline from the desktop (single source: its PENDING_TTL_MS). */
    @SerialName("ttl_ms") val ttlMs: Long = 0,
)

/** Parameters for `pair.status`. */
@Serializable
data class PairStatusRequest(
    @SerialName("request_id") val requestId: String = "",
)

/** Reply for `pair.status` (`pending` / `accepted` / `denied` / `expired` / `not_found` / `failed`). */
@Serializable
data class PairStatusReply(
    val state: String = "",
    val accepted: PairAccepted? = null,
    /** Desktop SPAKE2 message; appears while `state` is `pending` once the owner enters the code. */
    @SerialName("pake_b") val pakeB: String? = null,
    /** Desktop key confirmation, present with `accepted`. */
    @SerialName("confirm_b") val confirmB: String? = null,
)

/** Wire strings for `pair.status` `state` (mirror of `proto::PairStatusState`). */
object PairStatusState {
    const val PENDING = "pending"
    const val ACCEPTED = "accepted"
    const val DENIED = "denied"
    const val EXPIRED = "expired"
    /** Code confirmation mismatch; the request and its token are void. */
    const val FAILED = "failed"
    const val NOT_FOUND = "not_found"
}

/** Parameters for `pair.confirm`: phone key confirmation for [requestId]. */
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
    @SerialName("duration_ms") val durationMs: Long? = null,
    val thumbhash: String? = null,
    @SerialName("source_count") val sourceCount: Int? = null,
    @SerialName("pair_id") val pairId: String? = null,
    @SerialName("pair_role") val pairRole: String? = null,
    @SerialName("motion_clip") val motionClip: MotionClip? = null,
)

@Serializable
data class MotionClip(
    @SerialName("blob_hash") val blobHash: String = "",
    val offset: Long = 0L,
    val length: Long = 0L,
    val kind: String = "",
)

// ── Virtual Albums ──────────────────────────────────

@Serializable
data class AlbumSummary(
    @SerialName("album_id") val albumId: String = "",
    val kind: String = "",
    @SerialName("owner_device") val ownerDevice: String? = null,
    @SerialName("source_key") val sourceKey: String? = null,
    val name: String = "",
    @SerialName("cover_hash") val coverHash: String? = null,
    @SerialName("item_count") val itemCount: Long = 0L,
    val rev: Long = 0L,
    @SerialName("created_at") val createdAt: Long = 0L,
    @SerialName("updated_at") val updatedAt: Long = 0L,
)

@Serializable
data object AlbumListQuery

@Serializable
data class AlbumListReply(
    @SerialName("albums_rev") val albumsRev: Long = 0L,
    val albums: List<AlbumSummary> = emptyList(),
)

@Serializable
data class AlbumItemMeta(
    val asset: AssetMeta = AssetMeta(),
    @SerialName("added_by") val addedBy: String? = null,
    @SerialName("added_at") val addedAt: Long = 0L,
)

@Serializable
data class AlbumItemsQuery(
    @SerialName("album_id") val albumId: String = "",
    val cursor: String? = null,
    val limit: Int = 200,
)

@Serializable
data class AlbumItemsReply(
    @SerialName("album_id") val albumId: String = "",
    @SerialName("albums_rev") val albumsRev: Long = 0L,
    val items: List<AlbumItemMeta> = emptyList(),
    val next: String? = null,
)

@Serializable
data class AlbumCreateRequest(
    val name: String = "",
)

@Serializable
data class AlbumCreateReply(
    val album: AlbumSummary = AlbumSummary(),
    @SerialName("albums_rev") val albumsRev: Long = 0L,
    @SerialName("snapshot_pending") val snapshotPending: Boolean = false,
)

@Serializable
data class AlbumRenameRequest(
    @SerialName("album_id") val albumId: String = "",
    val name: String = "",
)

@Serializable
data class AlbumRenameReply(
    val album: AlbumSummary = AlbumSummary(),
    @SerialName("albums_rev") val albumsRev: Long = 0L,
    @SerialName("snapshot_pending") val snapshotPending: Boolean = false,
)

@Serializable
data class AlbumDeleteRequest(
    @SerialName("album_id") val albumId: String = "",
)

@Serializable
data class AlbumDeleteReply(
    val deleted: Boolean = false,
    @SerialName("albums_rev") val albumsRev: Long = 0L,
    @SerialName("snapshot_pending") val snapshotPending: Boolean = false,
)

@Serializable
data class AlbumAddItemsRequest(
    @SerialName("album_id") val albumId: String = "",
    val hashes: List<String> = emptyList(),
)

@Serializable
data class AlbumAddItemsReply(
    val added: Long = 0L,
    @SerialName("albums_rev") val albumsRev: Long = 0L,
    @SerialName("snapshot_pending") val snapshotPending: Boolean = false,
)

@Serializable
data class AlbumRemoveItemsRequest(
    @SerialName("album_id") val albumId: String = "",
    val hashes: List<String> = emptyList(),
)

@Serializable
data class AlbumRemoveItemsReply(
    val removed: Long = 0L,
    @SerialName("albums_rev") val albumsRev: Long = 0L,
    @SerialName("snapshot_pending") val snapshotPending: Boolean = false,
)

// ── Thumbnail ───────────────────────────────────────

/** Wire format: a bare u32 (256 / 1024 / 1440), same as the Rust enum. */
@Serializable(with = ThumbSizeSerializer::class)
enum class ThumbSize(val px: Int) {
    S256(256),
    S1024(1024),
    S1440(1440);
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
            1440 -> ThumbSize.S1440
            else -> throw IllegalArgumentException(
                "unknown ThumbSize: $v (expected 256, 1024, or 1440)"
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
    /** 字节数（0 表示未知），供桌面 offer 阶段预检剩余空间。 */
    @SerialName("size_bytes") val sizeBytes: Long = 0L,
    /** `"picked"` 或 `"auto"`（默认不上线，保持与旧桌面兼容）。 */
    @EncodeDefault(EncodeDefault.Mode.NEVER) val source: String = FLOW_SOURCE_AUTO,
    /** 来源相册名（系统相册或素材文件夹显示名；null 时不上线，保持与旧桌面兼容）。 */
    @SerialName("source_album") val sourceAlbum: String? = null,
    @SerialName("source_kind") val sourceKind: String? = null,
    @SerialName("pair_group_id") val pairGroupId: String? = null,
    @SerialName("pair_role") val pairRole: String? = null,
    @SerialName("pair_kind") val pairKind: String? = null,
    @SerialName("pair_primary_hash") val pairPrimaryHash: String? = null,
)

const val FLOW_SOURCE_AUTO = "auto"
const val FLOW_SOURCE_PICKED = "picked"

/** Kotlin mirror of `proto::FlowSupersedeRequest`（用原图原地替换桌面抹过地点的旧副本）。 */
@Serializable
data class FlowSupersedeRequest(
    @SerialName("pairing_id") val pairingId: String = "",
    @SerialName("old_hash") val oldHash: String = "",
    @SerialName("new_hash") val newHash: String = "",
    /** 原图 (`new_hash`) 的 iroh-blobs ticket。 */
    val provider: String = "",
)

/** Kotlin mirror of `proto::FlowFailedPush` (`flow.failed` push payload). */
@Serializable
data class FlowFailedPush(
    @SerialName("node_id") val nodeId: String = "",
    @SerialName("queue_sequence") val queueSequence: Long = 0L,
    @SerialName("pairing_id") val pairingId: String = "",
    @SerialName("lease_token") val leaseToken: String = "",
    val reason: String = "",
)

/** Kotlin mirror of `proto::FlowSupersedeReply` (`outcome` = `replaced` / `refused`). */
@Serializable
data class FlowSupersedeReply(
    val outcome: String = "",
    val reason: String = "",
)

/** Mirror of `proto::SupersedeRefusal`; unrecognized reasons decode to [UNKNOWN] while preserving raw [FlowSupersedeReply.reason]. */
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

/** Kotlin mirror of `proto::FlowCompletionReceipt`. */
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

/** Kotlin mirror of `proto::FlowStatusReply` (`state` in `active`/`completed`/`cancelled`/`not_found`; queried instead of inferring state from RPC timeout). */
@Serializable
data class FlowStatusReply(
    val state: String = "",
    val receipt: FlowCompletionReceipt? = null,
    @SerialName("task_running") val taskRunning: Boolean = false,
    @SerialName("failure_reason") val failureReason: String? = null,
    @SerialName("failure_class") val failureClass: String? = null,
    @SerialName("retry_after_ms") val retryAfterMs: Long? = null,
)

// ── Flow audit outbox delivery ──────────────────────

/** Kotlin mirror of `proto::FlowAuditEvent` — wire shape of a phone-side durable outbox event. */
@Serializable
data class FlowAuditEvent(
    @SerialName("event_id") val eventId: String = "",
    val kind: String = "",
    @SerialName("round_id") val roundId: String? = null,
    @SerialName("occurred_at_ms") val occurredAtMs: Long = 0L,
    val payload: Map<String, String> = emptyMap(),
)

/** Kotlin mirror of `proto::FlowAuditSubmit`. */
@Serializable
data class FlowAuditSubmit(
    val events: List<FlowAuditEvent> = emptyList(),
)

/** Kotlin mirror of `proto::FlowAuditAccepted`. */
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
    /** MediaStore generation watermark, persisted on success. */
    val generation: Long? = null,
)

// ── Asset presence verification (#1732 M3 PR-1) ─────

/** Control-plane batch cap for `asset.verify_present` (mirror of Rust `VERIFY_PRESENT_BATCH_MAX`). */
const val VERIFY_PRESENT_BATCH_MAX: Int = 200

/**
 * Kotlin mirror of `proto::VerifyBinding` (#2478).
 * Returned and verified by the desktop across every bound `asset.verify_present` call.
 */
@Serializable
data class VerifyBinding(
    @SerialName("pairing_id") val pairingId: String = "",
    @SerialName("library_id") val libraryId: String = "",
    @SerialName("daemon_instance_id") val daemonInstanceId: String = "",
    @SerialName("root_fingerprint") val rootFingerprint: String = "",
) {
    fun isComplete(): Boolean =
        pairingId.isNotBlank() &&
            libraryId.isNotBlank() &&
            daemonInstanceId.isNotBlank() &&
            rootFingerprint.isNotBlank()
}

/** Kotlin mirror of `proto::AssetVerifyPresentRequest`; `hashes` are 64-char lowercase hex BLAKE3. */
@Serializable
data class AssetVerifyPresentRequest(
    val hashes: List<String> = emptyList(),
    @SerialName("expected_binding") val expectedBinding: VerifyBinding? = null,
)

/**
 * Kotlin mirror of `proto::AssetVerifyPresentReply`.
 * For the deduplicated legal input the two lists are strictly disjoint and complete:
 * `verified ∩ missing = ∅` and `verified ∪ missing = unique(hashes)`.
 */
@Serializable
data class AssetVerifyPresentReply(
    val verified: List<String> = emptyList(),
    val missing: List<String> = emptyList(),
    val binding: VerifyBinding? = null,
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
    /** Read-only verdict query for an `ack_then_poll` `pair.request`. */
    const val PAIR_STATUS = "pair.status"
    /** Withdraws the phone's own pending `pair.request`. */
    const val PAIR_CANCEL = "pair.cancel"
    /** Phone key confirmation after desktop `pake_b` arrives. */
    const val PAIR_CONFIRM = "pair.confirm"
    const val TIMELINE_PAGE = "timeline.page"
    const val ASSET_META = "asset.meta"
    const val THUMB_GET = "thumb.get"
    const val ASSET_BLOB_TICKET = "asset.blob_ticket"
    const val FLOW_OFFER = "flow.offer"
    /** Read-only status query for one exact tuple. */
    const val FLOW_STATUS = "flow.status"
    /** Interrupts the active fetch task while keeping the grant active. */
    const val FLOW_SUSPEND = "flow.suspend"
    /** Cancels by tuple identity alone (no content_hash/provider required). */
    const val FLOW_CANCEL_TUPLE = "flow.cancel_tuple"
    /** Submits phone-side durable outbox audit events to daemon v2 audit repo. */
    const val FLOW_AUDIT_SUBMIT = "flow.audit.submit"
    /** Replaces a desktop redacted copy with the original; call only when `hello` advertises [FLOW_SUPERSEDE_CAPABILITY]. */
    const val FLOW_SUPERSEDE = "flow.supersede"
    const val BACKUP_BEGIN = "backup.begin"
    const val BACKUP_MANIFEST = "backup.manifest"
    const val BACKUP_PRESENCE = "backup.presence"
    const val BACKUP_COMMIT = "backup.commit"
    /** #1732：电脑端实盘 `stat` 验真（member-only，控制面，`LibraryUnavailable` fail-closed）。 */
    const val ASSET_VERIFY_PRESENT = "asset.verify_present"
    const val DIAG_STATUS = "diag.status"
    /** Foreground-only persistent timeline subscription. */
    const val TIMELINE_SUBSCRIBE = "timeline.subscribe"
    /** Virtual album RPCs (`album.*`). */
    const val ALBUM_LIST = "album.list"
    const val ALBUM_ITEMS = "album.items"
    const val ALBUM_CREATE = "album.create"
    const val ALBUM_RENAME = "album.rename"
    const val ALBUM_DELETE = "album.delete"
    const val ALBUM_ADD_ITEMS = "album.add_items"
    const val ALBUM_REMOVE_ITEMS = "album.remove_items"
}

/** Capability advertised by desktops supporting `flow.supersede`; legacy desktops lack it so original uploads aren't duplicated. */
const val FLOW_SUPERSEDE_CAPABILITY = "flow.supersede.v1"

/** Capability advertised by desktops supporting `ThumbSize.S1440`. */
const val THUMB_1440_CAPABILITY = "thumb.1440.v1"

/** Capability advertised by desktops supporting virtual album RPCs. */
const val ALBUMS_CAPABILITY = "albums.v1"

/** Capability advertised by desktops supporting range-seeking video streaming. */
const val VIDEO_RANGE_CAPABILITY = "video.range.v1"

/** Capability advertised by desktops supporting Live Photo / Motion Photo metadata (`MotionClip`, `pair_*`). */
const val LIVEPHOTO_CAPABILITY = "livephoto.v1"

/** Capability advertised by desktops supporting the real on-disk `asset.verify_present` check. */
const val ASSET_VERIFY_PRESENT_V1 = "asset.verify_present.v1"

/** Capability advertised by desktops supporting bound `asset.verify_present` (`VerifyBinding`, #2478). */
const val ASSET_VERIFY_PRESENT_BOUND_V1 = "asset.verify_present.bound.v1"

object Codes {
    const val NOT_AUTHORIZED = "NOT_AUTHORIZED"
    const val INVALID_REQUEST = "INVALID_REQUEST"
    const val NOT_FOUND = "NOT_FOUND"
    const val STORAGE_FULL = "STORAGE_FULL"
    const val VERSION_MISMATCH = "VERSION_MISMATCH"
    const val INTERNAL = "INTERNAL"
    /** Protocol error category for desktop storage failures. */
    const val DESKTOP_STORAGE = "DESKTOP_STORAGE"
    const val PATH_FAILED = "PATH_FAILED"
    const val FLOW_REJECTED = "FLOW_REJECTED"
}
