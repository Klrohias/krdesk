package com.krdesk.android

import android.view.KeyEvent
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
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

internal fun hidUsage(key: Int): Int? = when (key) {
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
