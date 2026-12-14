package com.hawkeyexb.ppass.ui

import android.app.Activity
import android.content.Context
import android.content.IntentSender
import android.os.Build
import android.text.format.Formatter
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.hawkeyexb.ppass.R
import com.hawkeyexb.ppass.backup.AppOriginalServices
import com.hawkeyexb.ppass.backup.cleanup.CleanupService
import com.hawkeyexb.ppass.backup.cleanup.DeviceRemovalController
import com.hawkeyexb.ppass.backup.cleanup.DeviceRemovalEvent
import com.hawkeyexb.ppass.backup.cleanup.DeviceRemovalNoticeKind
import com.hawkeyexb.ppass.backup.cleanup.TRASH_MIN_API
import com.hawkeyexb.ppass.backup.cleanup.observeMediaStoreChanges
import com.hawkeyexb.ppass.transport.DaemonClient
import com.hawkeyexb.ppass.transport.Pairing

/** `#2370` 在图库 / 相册 / 看图页间共享的 L2+L3 移除会话宿主（Android API < 30 返回 null）。 */
@Composable
internal fun rememberDeviceRemovalController(
    client: DaemonClient?,
    pairing: Pairing?,
    onShowNotice: (String) -> Unit,
    onRemoved: (DeviceRemovalEvent.Removed) -> Unit = {},
    sdkInt: Int = Build.VERSION.SDK_INT,
): DeviceRemovalController<IntentSender>? {
    val context = LocalContext.current
    val appContext = context.applicationContext
    val scope = rememberCoroutineScope()
    val currentNotice by rememberUpdatedState(onShowNotice)
    val currentRemoved by rememberUpdatedState(onRemoved)

    val controller = remember(client, pairing?.pairingId, sdkInt) {
        if (client == null || pairing == null || sdkInt < TRASH_MIN_API) {
            null
        } else {
            val service = CleanupService(
                context = appContext,
                client = client,
                pairing = pairing,
                localLibrary = AppOriginalServices.localLibrary(appContext),
                savedStore = AppOriginalServices.savedStore(appContext),
                sdkInt = sdkInt,
            )
            DeviceRemovalController<IntentSender>(
                sdkInt = sdkInt,
                scope = scope,
                loadPool = service::loadPool,
                executorFactory = { launch -> service.createExecutor(launch = launch) },
            )
        }
    }

    if (controller == null) return null

    val localLibrary = remember(appContext) { AppOriginalServices.localLibrary(appContext) }
    val localRevision by localLibrary.revisions.collectAsState()
    LaunchedEffect(controller, localRevision) {
        controller.refreshPool()
    }
    DisposableEffect(appContext, controller) {
        val observer = observeMediaStoreChanges(appContext) {
            controller.refreshPool()
        }
        onDispose {
            observer.close()
            controller.cancelWork()
        }
    }

    val pendingLaunch by controller.pendingLaunch.collectAsState()
    val trashLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartIntentSenderForResult(),
    ) { result ->
        controller.onTrashResult(result.resultCode == Activity.RESULT_OK)
    }
    LaunchedEffect(pendingLaunch) {
        val next = pendingLaunch ?: return@LaunchedEffect
        runCatching {
            trashLauncher.launch(IntentSenderRequest.Builder(next.sender).build())
        }.onFailure { controller.onTrashLaunchFailed(it) }
    }

    val event by controller.event.collectAsState()
    LaunchedEffect(event) {
        val current = event ?: return@LaunchedEffect
        controller.consumeEvent()
        when (current) {
            is DeviceRemovalEvent.Removed -> {
                currentRemoved(current)
                val sizeText = Formatter.formatShortFileSize(context, current.freedBytes)
                val msg = if (current.ledgerFailed) {
                    context.getString(R.string.cleanup_failure_ledger)
                } else if (current.isSingle && current.removedCount == 1) {
                    context.getString(R.string.remove_from_phone_done_single, sizeText)
                } else {
                    context.getString(R.string.remove_from_phone_done_batch, current.removedCount, sizeText)
                }
                currentNotice(msg)
            }
            is DeviceRemovalEvent.Notice -> {
                currentNotice(formatDeviceRemovalNotice(context, current.kind))
            }
        }
    }

    return controller
}

internal fun formatDeviceRemovalNotice(context: Context, kind: DeviceRemovalNoticeKind): String =
    when (kind) {
        DeviceRemovalNoticeKind.OFFLINE -> context.getString(R.string.remove_from_phone_offline)
        DeviceRemovalNoticeKind.NONE_ELIGIBLE -> context.getString(R.string.remove_from_phone_none_eligible)
        DeviceRemovalNoticeKind.CANCELLED -> context.getString(R.string.remove_from_phone_cancelled)
        DeviceRemovalNoticeKind.NOTHING_VERIFIED -> context.getString(R.string.cleanup_failure_nothing_verified)
        DeviceRemovalNoticeKind.CAPABILITY_MISSING -> context.getString(R.string.cleanup_failure_capability)
        DeviceRemovalNoticeKind.ROLE_FORBIDDEN -> context.getString(R.string.cleanup_failure_role)
        DeviceRemovalNoticeKind.NOT_PAIRED -> context.getString(R.string.cleanup_failure_not_paired)
        DeviceRemovalNoticeKind.LIBRARY_UNAVAILABLE -> context.getString(R.string.cleanup_failure_library)
        DeviceRemovalNoticeKind.FAILED -> context.getString(R.string.remove_from_phone_failed)
    }

/** `#2370` 轻量确认弹窗 + 部分缺失二次确认弹窗（图库多选、相册多选与全屏看图共用）。 */
@Composable
internal fun DeviceRemovalDialogs(
    controller: DeviceRemovalController<IntentSender>?,
) {
    if (controller == null) return
    val context = LocalContext.current
    val pendingConfirm by controller.pendingConfirm.collectAsState()
    val pendingPartial by controller.pendingPartial.collectAsState()

    pendingConfirm?.let { confirm ->
        val sizeText = Formatter.formatShortFileSize(context, confirm.totalBytes)
        val body = when {
            confirm.isSingle -> if (confirm.totalBytes > 0L) {
                stringResource(R.string.remove_from_phone_confirm_single, sizeText)
            } else {
                stringResource(R.string.remove_from_phone_confirm_single_plain)
            }
            confirm.skippedCount > 0 -> stringResource(
                R.string.remove_from_phone_confirm_mixed,
                confirm.requestedCount,
                confirm.candidates.size,
                sizeText,
            )
            else -> stringResource(
                R.string.remove_from_phone_confirm_all,
                confirm.candidates.size,
                sizeText,
            )
        }
        AlertDialog(
            onDismissRequest = controller::dismissConfirm,
            containerColor = PPColor.Paper,
            title = {
                Text(
                    text = stringResource(R.string.remove_from_phone_confirm_title),
                    style = MaterialTheme.typography.titleMedium,
                    color = PPColor.Ink,
                )
            },
            text = {
                Text(
                    text = body,
                    style = MaterialTheme.typography.bodyMedium,
                    color = PPColor.Ink60,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = controller::confirmRemoval,
                    modifier = Modifier.testTag("device_removal_confirm_btn"),
                ) {
                    Text(
                        text = stringResource(R.string.remove_from_phone_confirm_action),
                        style = MaterialTheme.typography.labelLarge,
                        color = PPColor.Act,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = controller::dismissConfirm) {
                    Text(
                        text = stringResource(R.string.batch_cancel_action),
                        style = MaterialTheme.typography.labelLarge,
                        color = PPColor.Ink,
                    )
                }
            },
        )
    }

    pendingPartial?.let { partial ->
        val sizeText = Formatter.formatShortFileSize(context, partial.totalBytes)
        AlertDialog(
            onDismissRequest = controller::dismissPartial,
            containerColor = PPColor.Paper,
            title = {
                Text(
                    text = stringResource(R.string.remove_from_phone_partial_title),
                    style = MaterialTheme.typography.titleMedium,
                    color = PPColor.Ink,
                )
            },
            text = {
                Text(
                    text = stringResource(
                        R.string.remove_from_phone_partial_body,
                        partial.skipped,
                        partial.verified.size,
                        sizeText,
                    ),
                    style = MaterialTheme.typography.bodyMedium,
                    color = PPColor.Ink60,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = controller::confirmPartialRemoval,
                    modifier = Modifier.testTag("device_removal_partial_confirm_btn"),
                ) {
                    Text(
                        text = stringResource(R.string.remove_from_phone_partial_continue),
                        style = MaterialTheme.typography.labelLarge,
                        color = PPColor.Act,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = controller::dismissPartial) {
                    Text(
                        text = stringResource(R.string.batch_cancel_action),
                        style = MaterialTheme.typography.labelLarge,
                        color = PPColor.Ink,
                    )
                }
            },
        )
    }
}

/** `#2370` 多选期缩略图极简「手机小图标」（深色半透明底 + 白色轮廓，零 material-icons-extended 体积增量）。 */
@Composable
internal fun OnDeviceRemovableBadge(
    modifier: Modifier = Modifier,
) {
    val description = stringResource(R.string.a11y_on_device_removable_badge)
    Box(
        modifier = modifier
            .size(22.dp)
            .clip(CircleShape)
            .background(PPColor.SurfaceDark.copy(alpha = 0.68f))
            .semantics { contentDescription = description }
            .testTag("thumb_on_device_badge"),
        contentAlignment = Alignment.Center,
    ) {
        Canvas(modifier = Modifier.size(12.dp)) {
            val w = size.width
            val h = size.height
            val strokeWidth = w * 0.13f
            val left = w * 0.20f
            val top = h * 0.08f
            val phoneW = w * 0.60f
            val phoneH = h * 0.84f
            drawRoundRect(
                color = PPColor.Paper,
                topLeft = Offset(left, top),
                size = Size(phoneW, phoneH),
                cornerRadius = CornerRadius(w * 0.14f, w * 0.14f),
                style = Stroke(width = strokeWidth),
            )
            drawLine(
                color = PPColor.Paper,
                start = Offset(w * 0.42f, h * 0.78f),
                end = Offset(w * 0.58f, h * 0.78f),
                strokeWidth = strokeWidth,
                cap = StrokeCap.Round,
            )
        }
    }
}
