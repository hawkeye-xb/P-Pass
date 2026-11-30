// 暗底扫码页与独立手动输入配对串子页；CameraX 通过纯 Java ZXing 解码（无 Play Services 依赖，兼容鸿蒙）。
package com.hawkeyexb.ppass.ui

import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.hawkeyexb.ppass.R
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

private fun decodeQr(image: ImageProxy, reader: MultiFormatReader): String? {
    val plane = image.planes[0]
    val bytes = ByteArray(plane.buffer.remaining()).also { plane.buffer.get(it) }
    val source = PlanarYUVLuminanceSource(
        bytes, plane.rowStride, image.height,
        0, 0, plane.rowStride, image.height, false,
    )
    return try {
        reader.decodeWithState(BinaryBitmap(HybridBinarizer(source))).text
    } catch (_: Exception) {
        null
    } finally {
        reader.reset()
    }
}

@Composable
fun ScanScreen(
    onQr: (String) -> Unit,
    onCancel: () -> Unit,
    // 直接以手动输入子页起步（没有摄像头权限 / 欢迎页点「无法扫码？」）。
    // 此时手动页返回 = 离开扫码流程（onCancel），不退回会开相机的取景页。
    startManual: Boolean = false,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val delivered = remember { AtomicBoolean(false) }
    val executor = remember { Executors.newSingleThreadExecutor() }
    val reader = remember {
        MultiFormatReader().apply {
            setHints(mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE)))
        }
    }
    // 独立手动输入配对串子页（无摄像头或扫码失败时的入口）。
    var manual by remember { mutableStateOf(startManual) }
    var input by remember { mutableStateOf("") }
    var inputError by remember { mutableStateOf(false) }

    if (manual) {
        val leaveManual: () -> Unit = {
            if (startManual) {
                onCancel()
            } else {
                manual = false
            }
        }
        BackHandler { leaveManual() }
        ManualPairScreen(
            input = input,
            onInputChange = { input = it; inputError = false },
            error = inputError,
            onBack = leaveManual,
            onSubmit = {
                if (input.trim().startsWith("ppf://pair")) {
                    onQr(input.trim())
                } else {
                    inputError = true
                }
            },
        )
        return
    }

    PPScreen(background = PPColor.SurfaceDark) {
        androidx.compose.material3.ProvideTextStyle(
            androidx.compose.material3.LocalTextStyle.current.copy(fontFamily = PPFont.Sans),
        ) {
        Column(Modifier.fillMaxSize()) {
            // 头部：X 关闭 + 居中标题 + 对称占位。
            Row(
                Modifier.fillMaxWidth().padding(20.dp, 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    "✕", fontSize = 18.sp, color = PPColor.Paper,
                    modifier = Modifier.clickable(onClick = onCancel).padding(4.dp),
                )
                Text(
                    stringResource(R.string.scan_header_title),
                    fontSize = 15.sp, fontWeight = FontWeight.Bold, color = PPColor.Paper,
                    modifier = Modifier.weight(1f), textAlign = TextAlign.Center,
                )
                Spacer(Modifier.width(20.dp))
            }

            // 取景窗口为 240dp 圆角方框，预览画面需裁剪在框内以保留外围纯黑背景。
            Box(
                Modifier.weight(1f).fillMaxWidth(),
                contentAlignment = Alignment.Center,
            ) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    // 裁剪只套在摄像头预览本身上，窗口外保持纯黑背景。
                    Box(
                        Modifier.size(240.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        AndroidView(
                            modifier = Modifier.fillMaxSize().clip(RoundedCornerShape(20.dp)),
                            factory = { ctx ->
                                val view = PreviewView(ctx)
                                val future = ProcessCameraProvider.getInstance(ctx)
                                future.addListener({
                                    val provider = future.get()
                                    val preview = Preview.Builder().build().also {
                                        it.surfaceProvider = view.surfaceProvider
                                    }
                                    val analysis = ImageAnalysis.Builder()
                                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                                        .build()
                                    analysis.setAnalyzer(executor) { image ->
                                        val text = decodeQr(image, reader)
                                        image.close()
                                        if (text != null && text.startsWith("ppf://pair") &&
                                            delivered.compareAndSet(false, true)
                                        ) {
                                            ContextCompat.getMainExecutor(ctx).execute { onQr(text) }
                                        }
                                    }
                                    provider.unbindAll()
                                    provider.bindToLifecycle(
                                        lifecycleOwner, CameraSelector.DEFAULT_BACK_CAMERA,
                                        preview, analysis,
                                    )
                                }, ContextCompat.getMainExecutor(ctx))
                                view
                            },
                        )

                    }
                    Spacer(Modifier.height(24.dp))
                    Text(
                        stringResource(R.string.scan_hint),
                        fontSize = 15.sp, lineHeight = 24.sp,
                        color = PPColor.PaperDim, textAlign = TextAlign.Center,
                    )
                }
            }

            // 底部文字链接切换至手动输入子页。
            Text(
                stringResource(R.string.scan_manual_link),
                fontSize = 14.sp, fontWeight = FontWeight.Bold, color = PPColor.PaperDim,
                textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth()
                    .clickable { manual = true }
                    .padding(26.dp, 8.dp, 26.dp, 28.dp),
            )
        }
        }
    }
}

/** 独立手动输入配对串子页：说明段 + 单行粘贴框 + 提示 + 主按钮。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ManualPairScreen(
    input: String,
    onInputChange: (String) -> Unit,
    error: Boolean,
    onBack: () -> Unit,
    onSubmit: () -> Unit,
) {
    val context = LocalContext.current
    PPScreen {
        androidx.compose.material3.ProvideTextStyle(
            androidx.compose.material3.LocalTextStyle.current.copy(fontFamily = PPFont.Sans),
        ) {
        Scaffold(
            modifier = Modifier.fillMaxSize(),
            containerColor = PPColor.Paper,
            contentColor = PPColor.Ink,
            topBar = {
                TopAppBar(
                    title = {
                        Text(
                            stringResource(R.string.scan_manual_title),
                            style = MaterialTheme.typography.headlineSmall.copy(fontFamily = PPFont.Serif),
                            color = PPColor.Ink,
                            modifier = Modifier.semantics { heading() },
                        )
                    },
                    navigationIcon = {
                        IconButton(onClick = onBack) {
                            Icon(
                                imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                                contentDescription = stringResource(R.string.back),
                                tint = PPColor.Ink,
                            )
                        }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = PPColor.Paper,
                        scrolledContainerColor = PPColor.Paper,
                        navigationIconContentColor = PPColor.Ink,
                        titleContentColor = PPColor.Ink,
                    ),
                )
            },
        ) { innerPadding ->
        Column(Modifier.fillMaxSize().padding(innerPadding).padding(24.dp)) {
            Text(
                stringResource(R.string.scan_manual_body),
                fontSize = 14.5.sp, lineHeight = 24.sp, color = PPColor.Ink60,
            )
            Spacer(Modifier.height(16.dp))
            Column(
                Modifier.fillMaxWidth()
                    .background(PPColor.Paper, RoundedCornerShape(PPSize.RadiusCard))
                    .border(1.5.dp, PPColor.BorderStrong, RoundedCornerShape(PPSize.RadiusCard)),
            ) {
                Column(Modifier.padding(16.dp)) {
                    // 使用 BasicTextField 保留系统长按选择与粘贴菜单，并关闭输入法联想与个性化学习防止配对串进词库。
                    NoPersonalizedLearning {
                    androidx.compose.foundation.text.BasicTextField(
                        value = input,
                        onValueChange = onInputChange,
                        singleLine = true,
                        keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(
                            autoCorrectEnabled = false,
                        ),
                        textStyle = androidx.compose.ui.text.TextStyle(
                            fontSize = 15.sp, fontFamily = FontFamily.Monospace, color = PPColor.Ink,
                        ),
                        cursorBrush = androidx.compose.ui.graphics.SolidColor(PPColor.Ink),
                        modifier = Modifier.fillMaxWidth(),
                        decorationBox = { innerTextField ->
                            Box {
                                if (input.isEmpty()) {
                                    Text(
                                        stringResource(R.string.scan_manual_placeholder),
                                        fontSize = 15.sp, fontFamily = FontFamily.Monospace,
                                        color = PPColor.Ink40,
                                    )
                                }
                                innerTextField()
                            }
                        },
                    )
                    }
                    Spacer(Modifier.height(10.dp))
                    OutlinedButton(
                        onClick = {
                            val clip = context.getSystemService(android.content.Context.CLIPBOARD_SERVICE)
                                    as? android.content.ClipboardManager
                            clip?.primaryClip?.getItemAt(0)?.text?.toString()?.let(onInputChange)
                        },
                        modifier = Modifier.height(38.dp),
                        shape = RoundedCornerShape(999.dp),
                        border = androidx.compose.foundation.BorderStroke(1.dp, PPColor.BorderStrong),
                        contentPadding = androidx.compose.foundation.layout.PaddingValues(14.dp, 0.dp),
                    ) { Text(stringResource(R.string.scan_manual_paste), fontSize = 13.sp, color = PPColor.Ink60) }
                }
            }
            if (error) {
                Spacer(Modifier.height(10.dp))
                Text(
                    stringResource(R.string.scan_manual_invalid),
                    color = PPColor.Act, fontSize = 14.sp,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                )
            }
            Spacer(Modifier.height(14.dp))
            Text(
                stringResource(R.string.scan_manual_note),
                fontSize = 13.sp, lineHeight = 20.sp, color = PPColor.Ink40,
            )
            Spacer(Modifier.weight(1f))
            Button(
                onClick = onSubmit,
                modifier = Modifier.fillMaxWidth().height(60.dp),
                shape = RoundedCornerShape(PPSize.RadiusControl),
                colors = ButtonDefaults.buttonColors(
                    containerColor = PPColor.Ink, contentColor = PPColor.Paper
                ),
            ) {
                Text(
                    stringResource(R.string.scan_manual_submit),
                    fontSize = 18.sp, fontWeight = FontWeight.Bold,
                )
            }
        }
        }
        }
    }
}

/** 给 [EditorInfo] 打上「不联想、不做个性化学习」的标记（手输配对串用）。 */
internal fun markNoSuggestionsNoLearning(outAttrs: android.view.inputmethod.EditorInfo) {
    outAttrs.inputType = outAttrs.inputType or android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
    outAttrs.imeOptions =
        outAttrs.imeOptions or android.view.inputmethod.EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
}

/** 包住的输入框向输入法声明 [markNoSuggestionsNoLearning]；Compose 的 KeyboardOptions 没有这个标记。 */
@OptIn(androidx.compose.ui.ExperimentalComposeUiApi::class)
@Composable
private fun NoPersonalizedLearning(content: @Composable () -> Unit) {
    androidx.compose.ui.platform.InterceptPlatformTextInput(
        interceptor = { request, nextHandler ->
            nextHandler.startInputMethod(
                object : androidx.compose.ui.platform.PlatformTextInputMethodRequest {
                    override fun createInputConnection(
                        outAttrs: android.view.inputmethod.EditorInfo,
                    ): android.view.inputmethod.InputConnection {
                        val connection = request.createInputConnection(outAttrs)
                        markNoSuggestionsNoLearning(outAttrs)
                        return connection
                    }
                },
            )
        },
        content = content,
    )
}
