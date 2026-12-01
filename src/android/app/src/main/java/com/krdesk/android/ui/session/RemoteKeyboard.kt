package com.krdesk.android.ui.session

import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import com.krdesk.android.input.usKey
import com.krdesk.android.ui.components.PrimaryButton
import com.krdesk.android.viewer.ViewerModel
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField

@Composable
internal fun RemoteKeyboard(model: ViewerModel, dismiss: () -> Unit) {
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
