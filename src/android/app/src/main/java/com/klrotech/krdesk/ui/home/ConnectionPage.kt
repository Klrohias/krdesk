package com.klrotech.krdesk.ui.home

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
import com.klrotech.krdesk.ui.components.HomeHeading
import com.klrotech.krdesk.ui.components.PrimaryButton
import com.klrotech.krdesk.ui.components.QualityDialog
import com.klrotech.krdesk.viewer.ViewerModel
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField
import top.yukonga.miuix.kmp.theme.MiuixTheme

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
