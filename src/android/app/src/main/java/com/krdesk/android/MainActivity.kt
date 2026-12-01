package com.krdesk.android

import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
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
                        val bars = WindowCompat.getInsetsController(window, window.decorView)
                        if (viewer.active) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                            bars.hide(WindowInsetsCompat.Type.systemBars())
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            bars.show(WindowInsetsCompat.Type.systemBars())
                        }
                    }
                    ViewerHome(viewer)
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
internal fun ConnectionPage(model: ViewerModel) {
    val focus = LocalFocusManager.current
    var editingQuality by remember { mutableStateOf(false) }
    Box(Modifier.fillMaxSize().imePadding(), contentAlignment = Alignment.TopCenter) {
        Column(
            Modifier.widthIn(max = 620.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(22.dp),
            verticalArrangement = Arrangement.spacedBy(18.dp),
        ) {
            HomeHeading("远程协助")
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
internal fun QualityDialog(initial: Quality, dismiss: () -> Unit, save: (Quality) -> Unit) {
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
internal fun PrimaryButton(label: String, modifier: Modifier = Modifier, enabled: Boolean = true, action: () -> Unit) {
    Button(onClick = action, modifier = modifier, enabled = enabled, colors = ButtonDefaults.buttonColorsPrimary()) {
        Text(label, color = if (enabled) MiuixTheme.colorScheme.onPrimary else MiuixTheme.colorScheme.disabledOnPrimaryButton)
    }
}
