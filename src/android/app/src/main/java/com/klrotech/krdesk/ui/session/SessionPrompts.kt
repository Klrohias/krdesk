package com.klrotech.krdesk.ui.session

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import com.klrotech.krdesk.ui.components.PrimaryButton
import com.klrotech.krdesk.viewer.ViewerModel
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Switch
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField
import top.yukonga.miuix.kmp.theme.MiuixTheme

@Composable
internal fun SessionPrompts(model: ViewerModel, close: () -> Unit) {
    val fingerprint = model.pendingTrust
    val codePrompt = model.codePrompt
    val error = model.error
    when {
        error != null -> SessionDialog("远程连接失败", close) {
            Text(error)
            PrimaryButton("关闭", Modifier.align(Alignment.End), action = close)
        }
        fingerprint != null -> SessionDialog("信任这台远程设备？", model::disconnect) {
            Text(model.label)
            Text("确认此指纹与被控端 krdesk 显示的 SHA-256 指纹一致。")
            Text(fingerprint.chunked(4).chunked(4).joinToString("\n") { it.joinToString(" ") },
                fontFamily = FontFamily.Monospace)
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                Button(onClick = model::disconnect) { Text("取消") }
                PrimaryButton("信任并继续", action = model::confirmTrust)
            }
        }
        codePrompt != null -> SessionDialog("输入访问验证码", model::disconnect) {
            var code by remember(codePrompt) { mutableStateOf("") }
            var rememberCode by remember { mutableStateOf(false) }
            Text(codePrompt.target)
            TextField(code, { code = it }, label = "访问验证码", singleLine = true,
                modifier = Modifier.fillMaxWidth(), visualTransformation = PasswordVisualTransformation(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password))
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("记住验证码", Modifier.weight(1f).clickable { rememberCode = !rememberCode }.padding(vertical = 8.dp))
                Switch(rememberCode, { rememberCode = it })
            }
            codePrompt.error?.let { Text(it, color = MiuixTheme.colorScheme.error) }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                Button(onClick = model::disconnect) { Text("取消") }
                PrimaryButton("连接", enabled = code.toByteArray(Charsets.UTF_8).size in 1..64) {
                    model.submitCode(code, rememberCode)
                }
            }
        }
    }
}

@Composable
private fun SessionDialog(title: String, dismiss: () -> Unit, content: @Composable ColumnScope.() -> Unit) {
    Dialog(onDismissRequest = dismiss) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Text(title, fontSize = 21.sp, fontWeight = FontWeight.Bold)
                content()
            }
        }
    }
}
