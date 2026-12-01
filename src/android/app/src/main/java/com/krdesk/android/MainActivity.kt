package com.krdesk.android

import android.os.Bundle
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.ButtonDefaults
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Surface
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField
import top.yukonga.miuix.kmp.extra.SuperDropdown
import top.yukonga.miuix.kmp.theme.MiuixTheme
import top.yukonga.miuix.kmp.theme.darkColorScheme
import top.yukonga.miuix.kmp.theme.lightColorScheme

class MainActivity : ComponentActivity() {
    private val scope = MainScope()
    private lateinit var viewer: ViewerModel

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        viewer = ViewerModel(applicationContext, scope)
        setContent {
            val dark = isSystemInDarkTheme()
            val colors = remember(dark) { if (dark) darkColorScheme() else lightColorScheme() }
            MiuixTheme(colors = colors) {
                Surface(Modifier.fillMaxSize()) {
                    LaunchedEffect(viewer.active) {
                        if (viewer.active) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    }
                    BackHandler(viewer.active || viewer.discovering) { viewer.disconnect() }
                    if (viewer.active) RemoteDesktop(viewer) else ConnectionPage(viewer)
                }
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus && ::viewer.isInitialized) viewer.releaseInput()
    }

    override fun onStop() {
        if (!isChangingConfigurations) viewer.disconnect()
        super.onStop()
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }
}

@Composable
private fun ConnectionPage(model: ViewerModel) {
    val focus = LocalFocusManager.current
    var editingQuality by remember { mutableStateOf(false) }
    Box(Modifier.fillMaxSize().safeDrawingPadding().imePadding(), contentAlignment = Alignment.TopCenter) {
        Column(
            Modifier.widthIn(max = 620.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(22.dp),
            verticalArrangement = Arrangement.spacedBy(18.dp),
        ) {
            Text("krdesk", color = MiuixTheme.colorScheme.primary, fontWeight = FontWeight.SemiBold)
            Text("远程协助", fontSize = 34.sp, fontWeight = FontWeight.Bold)
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("连接到设备", fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
                    TextField(model.host, { model.host = it }, label = "IP 地址或主机名", singleLine = true,
                        modifier = Modifier.fillMaxWidth(), enabled = !model.discovering)
                    TextField(model.port, { model.port = it }, label = "UDP 端口", singleLine = true,
                        modifier = Modifier.fillMaxWidth(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                        enabled = !model.discovering)
                    TextField(model.code, { model.code = it }, label = "访问验证码", singleLine = true,
                        modifier = Modifier.fillMaxWidth(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        visualTransformation = PasswordVisualTransformation(), enabled = !model.discovering)
                    if (model.remembered) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text("设备已信任", Modifier.weight(1f))
                            Button(onClick = model::forget, enabled = !model.discovering) { Text("忘记设备") }
                        }
                    }
                    if (model.error.isNotEmpty()) Text(model.error, color = MiuixTheme.colorScheme.error)
                    PrimaryButton(
                        if (model.discovering) "取消连接" else "连接",
                        Modifier.fillMaxWidth(),
                    ) {
                        focus.clearFocus()
                        if (model.discovering) model.disconnect() else model.connect()
                    }
                }
            }
            Card(Modifier.fillMaxWidth()) {
                Row(Modifier.padding(18.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("远程画质", fontWeight = FontWeight.SemiBold)
                        Text("${model.quality.bitrate / 1_000_000.0} Mbps · ${model.quality.fps} fps")
                    }
                    Button(onClick = { editingQuality = true }) { Text("调整") }
                }
            }
        }
    }
    model.pendingTrust?.let { prompt ->
        Dialog(onDismissRequest = model::disconnect) {
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    Text("信任这台远程设备？", fontSize = 21.sp, fontWeight = FontWeight.Bold)
                    Text(prompt.endpoint.label)
                    Text("与被控端 krdesk 显示的 SHA-256 指纹核对后，确认发送验证码。")
                    Text(prompt.fingerprint.chunked(4).chunked(4).joinToString("\n") { it.joinToString(" ") },
                        fontFamily = FontFamily.Monospace)
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                        Button(onClick = model::disconnect) { Text("取消") }
                        PrimaryButton("信任并连接", action = model::confirmTrust)
                    }
                }
            }
        }
    }
    if (editingQuality) QualityDialog(model.quality, { editingQuality = false }) { model.quality = it }
}

@Composable
private fun QualityDialog(initial: Quality, dismiss: () -> Unit, save: (Quality) -> Unit) {
    val presets = listOf(2_000_000, 8_000_000, 20_000_000)
    var index by remember { mutableIntStateOf(presets.indexOf(initial.bitrate).let { if (it < 0) 3 else it }) }
    var fps by remember { mutableIntStateOf(initial.fps) }
    var custom by remember { mutableStateOf((initial.bitrate / 1_000_000.0).toString()) }
    val bitrate = presets.getOrNull(index) ?: custom.toDoubleOrNull()?.takeIf { it in 0.5..50.0 }
        ?.let { (it * 1_000_000).toInt() }
    Dialog(onDismissRequest = dismiss) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("远程画质", fontSize = 21.sp, fontWeight = FontWeight.Bold)
                SuperDropdown(title = "码率", items = listOf("2 Mbps", "8 Mbps", "20 Mbps", "自定义"),
                    selectedIndex = index, onSelectedIndexChange = { index = it })
                if (index == 3) TextField(custom, { custom = it }, label = "0.5–50 Mbps", singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal), modifier = Modifier.fillMaxWidth())
                SuperDropdown(title = "帧率", items = listOf("30 fps", "60 fps"), selectedIndex = if (fps == 30) 0 else 1,
                    onSelectedIndexChange = { fps = if (it == 0) 30 else 60 })
                PrimaryButton("应用", Modifier.fillMaxWidth(), bitrate != null) {
                    bitrate?.let { save(Quality(it, fps)) }
                    dismiss()
                }
            }
        }
    }
}

@Composable
private fun PrimaryButton(label: String, modifier: Modifier = Modifier, enabled: Boolean = true, action: () -> Unit) {
    Button(onClick = action, modifier = modifier, enabled = enabled, colors = ButtonDefaults.buttonColorsPrimary()) {
        Text(label, color = if (enabled) MiuixTheme.colorScheme.onPrimary else MiuixTheme.colorScheme.disabledOnPrimaryButton)
    }
}

@Composable
private fun RemoteDesktop(model: ViewerModel) {
    var editingQuality by remember { mutableStateOf(false) }
    var typing by remember { mutableStateOf(false) }
    val keyboardFocus = remember { FocusRequester() }
    LaunchedEffect(model.dimensions != null, editingQuality, typing) {
        if (model.dimensions != null && !editingQuality && !typing) keyboardFocus.requestFocus()
    }
    Column(Modifier.fillMaxSize().safeDrawingPadding()) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            Button(onClick = model::disconnect) { Text("断开") }
            Button(onClick = model::toggleMute) { Text(if (model.muted) "恢复声音" else "静音") }
            Button(onClick = { editingQuality = true }, enabled = model.dimensions != null) { Text("画质") }
            Button(onClick = { typing = true }, enabled = model.dimensions != null) { Text("键盘") }
        }
        BoxWithConstraints(Modifier.fillMaxWidth().weight(1f).background(Color.Black), contentAlignment = Alignment.Center) {
            val dimensions = model.dimensions
            val ratio = dimensions?.let { it.first.toFloat() / it.second } ?: 16f / 9f
            val width = minOf(maxWidth, maxHeight * ratio)
            AndroidView(
                factory = { context ->
                    SurfaceView(context).apply {
                        holder.addCallback(object : SurfaceHolder.Callback {
                            override fun surfaceCreated(holder: SurfaceHolder) { model.attach(holder.surface) }
                            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
                            override fun surfaceDestroyed(holder: SurfaceHolder) { model.disconnect() }
                        })
                        setOnGenericMotionListener { view, event ->
                            if (model.dimensions == null || view.width == 0 || view.height == 0 ||
                                event.actionMasked !in listOf(MotionEvent.ACTION_SCROLL, MotionEvent.ACTION_HOVER_MOVE)) {
                                false
                            } else {
                                val location = model.point(event.x / view.width, event.y / view.height)
                                if (event.actionMasked == MotionEvent.ACTION_SCROLL) {
                                    model.scroll(location, (event.getAxisValue(MotionEvent.AXIS_HSCROLL) * 32).toInt(),
                                        (event.getAxisValue(MotionEvent.AXIS_VSCROLL) * 32).toInt())
                                } else model.move(location)
                                true
                            }
                        }
                    }
                },
                modifier = Modifier.size(width, width / ratio)
                    .focusRequester(keyboardFocus)
                    .onFocusChanged { if (!it.hasFocus) model.releaseInput() }
                    .onPreviewKeyEvent { event ->
                        val native = event.nativeKeyEvent
                        val usage = hidUsage(native.keyCode)
                        if (usage == null || dimensions == null || native.action !in KeyEvent.ACTION_DOWN..KeyEvent.ACTION_UP) {
                            false
                        } else {
                            model.key(usage, native.action == KeyEvent.ACTION_DOWN)
                            true
                        }
                    }
                    .focusable()
                    .pointerInput(dimensions) {
                        if (dimensions != null) detectTapGestures(
                            onTap = {
                                keyboardFocus.requestFocus()
                                click(model, it, size.width, size.height)
                            },
                            onDoubleTap = { click(model, it, size.width, size.height, clicks = 2) },
                            onLongPress = { click(model, it, size.width, size.height, button = 1) },
                        )
                    }
                    .pointerInput(dimensions) {
                        if (dimensions == null) return@pointerInput
                        var last: RemotePointer? = null
                        try {
                            detectDragGestures(
                                onDragStart = { offset ->
                                    last = model.point(offset.x / size.width, offset.y / size.height)
                                        .also { model.button(it, true) }
                                },
                                onDragEnd = { last?.let { model.button(it, false) }; last = null },
                                onDragCancel = { model.releaseInput(); last = null },
                            ) { change, _ ->
                                change.consume()
                                last = model.point(change.position.x / size.width, change.position.y / size.height)
                                    .also(model::move)
                            }
                        } finally {
                            if (last != null) model.releaseInput()
                        }
                    },
            )
            if (dimensions == null) Text(model.status, color = Color.White)
        }
        Text(if (model.hasAudioError) "${model.status} · 音频不可用" else model.status,
            Modifier.padding(horizontal = 12.dp, vertical = 7.dp), fontSize = 12.sp)
    }
    if (editingQuality) QualityDialog(model.quality, { editingQuality = false }) {
        model.quality = it
        model.applyQuality()
    }
    if (typing) RemoteKeyboard(model) { typing = false }
}

@Composable
private fun RemoteKeyboard(model: ViewerModel, dismiss: () -> Unit) {
    var text by remember { mutableStateOf("") }
    val valid = text.isNotEmpty() && text.all { usKey(it) != null }
    Dialog(onDismissRequest = dismiss) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("远程键盘", fontSize = 21.sp, fontWeight = FontWeight.Bold)
                TextField(text, { text = it.take(20) }, label = "美式键盘字符（最多 20 个）",
                    singleLine = true, modifier = Modifier.fillMaxWidth())
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Button(onClick = { model.tapKey(41) }) { Text("Esc") }
                    Button(onClick = { model.tapKey(42) }) { Text("退格") }
                    Button(onClick = { model.tapKey(40) }) { Text("回车") }
                }
                PrimaryButton("发送", Modifier.fillMaxWidth(), valid) {
                    model.type(text)
                    text = ""
                }
            }
        }
    }
}

private fun click(model: ViewerModel, point: Offset, width: Int, height: Int, button: Int = 0, clicks: Int = 1) {
    val location = model.point(point.x / width, point.y / height)
    repeat(clicks) { index ->
        model.button(location, true, button, index + 1)
        model.button(location, false, button, index + 1)
    }
}

internal fun usKey(character: Char): Pair<Int, Boolean>? {
    if (character in 'a'..'z') return (character - 'a' + 4) to false
    if (character in 'A'..'Z') return (character - 'A' + 4) to true
    if (character == ' ') return 44 to false
    val usages = listOf(30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 45, 46, 47, 48, 49, 51, 52, 53, 54, 55, 56)
    val plain = "1234567890-=[]\\;'`,./".indexOf(character)
    if (plain >= 0) return usages[plain] to false
    val shifted = "!@#$%^&*()_+{}|:\"~<>?".indexOf(character)
    return if (shifted >= 0) usages[shifted] to true else null
}

private fun hidUsage(key: Int): Int? = when (key) {
    in KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z -> key - KeyEvent.KEYCODE_A + 4
    in KeyEvent.KEYCODE_1..KeyEvent.KEYCODE_9 -> key - KeyEvent.KEYCODE_1 + 30
    in KeyEvent.KEYCODE_F1..KeyEvent.KEYCODE_F12 -> key - KeyEvent.KEYCODE_F1 + 58
    KeyEvent.KEYCODE_0 -> 39
    KeyEvent.KEYCODE_ENTER -> 40
    KeyEvent.KEYCODE_ESCAPE -> 41
    KeyEvent.KEYCODE_DEL -> 42
    KeyEvent.KEYCODE_TAB -> 43
    KeyEvent.KEYCODE_SPACE -> 44
    KeyEvent.KEYCODE_MINUS -> 45
    KeyEvent.KEYCODE_EQUALS -> 46
    KeyEvent.KEYCODE_LEFT_BRACKET -> 47
    KeyEvent.KEYCODE_RIGHT_BRACKET -> 48
    KeyEvent.KEYCODE_BACKSLASH -> 49
    KeyEvent.KEYCODE_SEMICOLON -> 51
    KeyEvent.KEYCODE_APOSTROPHE -> 52
    KeyEvent.KEYCODE_GRAVE -> 53
    KeyEvent.KEYCODE_COMMA -> 54
    KeyEvent.KEYCODE_PERIOD -> 55
    KeyEvent.KEYCODE_SLASH -> 56
    KeyEvent.KEYCODE_CAPS_LOCK -> 57
    KeyEvent.KEYCODE_MOVE_HOME -> 74
    KeyEvent.KEYCODE_PAGE_UP -> 75
    KeyEvent.KEYCODE_FORWARD_DEL -> 76
    KeyEvent.KEYCODE_MOVE_END -> 77
    KeyEvent.KEYCODE_PAGE_DOWN -> 78
    KeyEvent.KEYCODE_DPAD_RIGHT -> 79
    KeyEvent.KEYCODE_DPAD_LEFT -> 80
    KeyEvent.KEYCODE_DPAD_DOWN -> 81
    KeyEvent.KEYCODE_DPAD_UP -> 82
    KeyEvent.KEYCODE_CTRL_LEFT -> 224
    KeyEvent.KEYCODE_SHIFT_LEFT -> 225
    KeyEvent.KEYCODE_ALT_LEFT -> 226
    KeyEvent.KEYCODE_META_LEFT -> 227
    KeyEvent.KEYCODE_CTRL_RIGHT -> 228
    KeyEvent.KEYCODE_SHIFT_RIGHT -> 229
    KeyEvent.KEYCODE_ALT_RIGHT -> 230
    KeyEvent.KEYCODE_META_RIGHT -> 231
    else -> null
}
