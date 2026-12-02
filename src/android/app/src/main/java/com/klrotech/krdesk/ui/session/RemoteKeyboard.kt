package com.klrotech.krdesk.ui.session

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.klrotech.krdesk.viewer.ViewerModel
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.theme.MiuixTheme

internal enum class KeyboardMode(val label: String) { IME("输入法"), STANDARD("键盘") }

@Composable
internal fun RemoteKeyboard(
    model: ViewerModel,
    mode: KeyboardMode,
    select: (KeyboardMode) -> Unit,
    dismiss: () -> Unit,
) {
    val colors = MiuixTheme.colorScheme
    Column(Modifier.fillMaxWidth().background(colors.surface).navigationBarsPadding().imePadding()) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Row(Modifier.weight(1f).selectableGroup(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                KeyboardMode.entries.forEach { item ->
                    val enabled = item != KeyboardMode.IME || model.supportsTextInput
                    val selected = item == mode
                    Box(Modifier.clip(RoundedCornerShape(8.dp))
                        .background(if (selected) colors.primaryContainer else colors.surface)
                        .selectable(selected, enabled = enabled, role = Role.Tab, onClick = { select(item) })
                        .padding(horizontal = 14.dp, vertical = 8.dp), contentAlignment = Alignment.Center) {
                        Text(item.label, fontSize = 14.sp, color = when {
                            !enabled -> colors.onSurfaceSecondary
                            selected -> colors.onPrimaryContainer
                            else -> colors.onSurface
                        })
                    }
                }
            }
            Button(onClick = dismiss) { Text("收起") }
        }
        if (mode == KeyboardMode.STANDARD) {
            if (!model.supportsTextInput) {
                Text("更新被控端后可使用系统输入法", fontSize = 12.sp, color = colors.onSurfaceSecondary,
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 3.dp))
            }
            StandardKeyboard(model)
        }
    }
}

private data class RemoteKey(
    val label: String,
    val usage: Int,
    val shifted: String? = null,
    val width: Float = 1f,
    val modifier: Boolean = false,
    val description: String = label,
)

private fun letters(row: String) = row.map { letter -> RemoteKey(letter.toString(), letter - 'a' + 4) }
private val enter = RemoteKey("↵", 40, width = 1.4f, description = "回车")
private val shift = RemoteKey("⇧", 225, width = 1.25f, modifier = true, description = "Shift")
private val keyboardRows = listOf(
    listOf(RemoteKey("Esc", 41)) + (1..12).map { RemoteKey("F$it", 57 + it) },
    listOf(RemoteKey("`", 53, "~")) + "1234567890".mapIndexed { i, digit -> RemoteKey(digit.toString(), 30 + i, "!@#$%^&*()"[i].toString()) } +
        listOf(RemoteKey("-", 45, "_"), RemoteKey("=", 46, "+"), RemoteKey("⌫", 42, width = 1.45f, description = "退格")),
    listOf(RemoteKey("Tab", 43, width = 1.4f)) + letters("qwertyuiop") + listOf(RemoteKey("[", 47, "{"), RemoteKey("]", 48, "}"), RemoteKey("\\", 49, "|")),
    listOf(RemoteKey("Caps", 57, width = 1.55f)) + letters("asdfghjkl") + listOf(RemoteKey(";", 51, ":"), RemoteKey("'", 52, "\""), enter),
    listOf(shift) + letters("zxcvbnm") + listOf(RemoteKey(",", 54, "<"), RemoteKey(".", 55, ">"), RemoteKey("/", 56, "?"),
        RemoteKey("Home", 74, width = 1.35f), RemoteKey("End", 77, width = 1.1f)),
    listOf(RemoteKey("Ctrl", 224, modifier = true), RemoteKey("Alt", 226, modifier = true), RemoteKey("⌘", 227, modifier = true, description = "Command 或 Windows"),
        RemoteKey("空格", 44, width = 3.3f), RemoteKey("Del", 76), RemoteKey("←", 80), RemoteKey("↑", 82), RemoteKey("↓", 81), RemoteKey("→", 79),
        RemoteKey("PgUp", 75, width = 1.2f), RemoteKey("PgDn", 78, width = 1.2f)),
)

@Composable
private fun StandardKeyboard(model: ViewerModel) {
    var modifiers by remember { mutableStateOf(emptyList<Int>()) }
    var caps by remember { mutableStateOf(false) }
    val shifted = 225 in modifiers
    val colors = MiuixTheme.colorScheme
    Column(Modifier.fillMaxWidth().heightIn(max = 222.dp).verticalScroll(rememberScrollState()).padding(horizontal = 4.dp, vertical = 3.dp),
        verticalArrangement = Arrangement.spacedBy(3.dp)) {
        keyboardRows.forEach { row ->
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                row.forEach { key ->
                    val selected = key.usage in modifiers || key.usage == 57 && caps
                    val letter = key.usage in 4..29
                    val label = when {
                        letter && (shifted != caps) -> key.label.uppercase()
                        shifted && key.shifted != null -> key.shifted
                        else -> key.label
                    }
                    Box(Modifier.weight(key.width).height(32.dp).clip(RoundedCornerShape(5.dp))
                        .background(if (selected) colors.primaryContainer else colors.secondaryContainer)
                        .selectable(selected, role = Role.Button, onClick = {
                            if (key.modifier) {
                                modifiers = if (selected) modifiers - key.usage else modifiers + key.usage
                            } else {
                                if (key.usage == 57) caps = !caps
                                model.keyStroke(key.usage, modifiers)
                                modifiers = emptyList()
                            }
                        }).semantics { contentDescription = if (key.description == key.label) label else key.description },
                        contentAlignment = Alignment.Center) {
                        Text(label, fontSize = (if (label.length > 2) 9 else 13).sp,
                            color = if (selected) colors.onPrimaryContainer else colors.onSecondaryContainer,
                            maxLines = 1, overflow = TextOverflow.Clip)
                    }
                }
            }
        }
    }
}
