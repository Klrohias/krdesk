package com.klrotech.krdesk.ui.components

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import com.klrotech.krdesk.session.Quality
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField
import top.yukonga.miuix.kmp.extra.SuperDropdown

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
