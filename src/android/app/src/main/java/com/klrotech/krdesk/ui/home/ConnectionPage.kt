package com.klrotech.krdesk.ui.home

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import com.klrotech.krdesk.cloud.CloudModel
import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.device.RemoteTarget
import com.klrotech.krdesk.protocol.protobuf.Service
import com.klrotech.krdesk.ui.components.HomeHeading
import com.klrotech.krdesk.ui.components.PrimaryButton
import com.klrotech.krdesk.ui.components.QualityDialog
import com.klrotech.krdesk.viewer.ViewerPreferences
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Icon
import top.yukonga.miuix.kmp.basic.IconButton
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField
import top.yukonga.miuix.kmp.icon.MiuixIcons
import top.yukonga.miuix.kmp.icon.icons.useful.Delete
import top.yukonga.miuix.kmp.theme.MiuixTheme

@Composable
internal fun ConnectionPage(
    address: String,
    editAddress: (String) -> Unit,
    preferences: ViewerPreferences,
    history: List<Endpoint>,
    cloud: CloudModel,
    refreshHistory: () -> Unit,
    openSession: (RemoteTarget, Service) -> Unit,
) {
    val focus = LocalFocusManager.current
    val scope = rememberCoroutineScope()
    val scroll = rememberScrollState()
    val colors = MiuixTheme.colorScheme
    var editingQuality by remember { mutableStateOf(false) }
    var quality by remember { mutableStateOf(preferences.quality) }
    var inputError by remember(address) { mutableStateOf<String?>(null) }
    var credentialError by remember { mutableStateOf<String?>(null) }
    var pendingRemoval by remember { mutableStateOf<Endpoint?>(null) }
    var trustRevision by remember { mutableIntStateOf(0) }
    val endpoint = remember(address) { Endpoint.parse(address) }
    val remembered = remember(endpoint, trustRevision, history) { endpoint?.let(preferences::pin) != null }

    fun forget(endpoint: Endpoint, removeHistory: Boolean) {
        scope.launch {
            val result = withContext(Dispatchers.IO) { runCatching { preferences.forget(endpoint, removeHistory) } }
            credentialError = result.exceptionOrNull()?.localizedMessage
            trustRevision++
            refreshHistory()
        }
    }

    fun connect(service: Service = Service.SERVICE_DESKTOP) {
        focus.clearFocus()
        credentialError = null
        val value = address.trim()
        if (value.isNotEmpty() && value.all { it in '0'..'9' }) {
            val target = RemoteTarget.DeviceId.parse(value)
            when {
                target == null -> inputError = "请输入有效的 9 位设备 ID。"
                cloud.connection == null -> inputError = "请先登录支持直连的云平台。"
                cloud.localDevice?.publicId == target -> inputError = "不能连接本机。"
                else -> openSession(target, service)
            }
        } else if (endpoint != null) {
            openSession(RemoteTarget.Direct(endpoint), service)
        } else {
            inputError = "请输入有效的远程地址，例如 127.0.0.1:47321。"
        }
    }

    Box(Modifier.fillMaxSize().imePadding(), contentAlignment = Alignment.TopCenter) {
        Column(
            Modifier.widthIn(max = 620.dp).fillMaxWidth().verticalScroll(scroll).padding(22.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            HomeHeading("远程协助")
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("发起远程连接", fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
                    TextField(address, editAddress, label = if (cloud.enabled) "设备 ID 或远程地址" else "远程地址",
                        singleLine = true, modifier = Modifier.fillMaxWidth(),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go),
                        keyboardActions = KeyboardActions(onGo = { connect() }))
                    if (remembered && endpoint != null) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text("设备已信任", Modifier.weight(1f))
                            Button(onClick = { forget(endpoint, removeHistory = false) }) { Text("忘记设备") }
                        }
                    }
                    (inputError ?: credentialError)?.let { Text(it, color = colors.error) }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        PrimaryButton("连接", Modifier.weight(1f), enabled = address.isNotBlank()) { connect() }
                        Button(enabled = address.isNotBlank(), onClick = { connect(Service.SERVICE_FILES) }) {
                            Text("文件传输")
                        }
                    }
                }
            }
            Text("最近连接", fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(start = 4.dp))
            if (history.isEmpty()) {
                Text("暂无连接记录", color = colors.onSurfaceSecondary, modifier = Modifier.padding(start = 4.dp))
            } else {
                Card(Modifier.fillMaxWidth()) {
                    Column {
                        history.forEach { entry ->
                            Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                                Text(entry.label, Modifier.weight(1f).clickable {
                                    editAddress(entry.label)
                                    scope.launch { scroll.animateScrollTo(0) }
                                }.padding(12.dp), maxLines = 2, overflow = TextOverflow.Ellipsis)
                                IconButton(onClick = { pendingRemoval = entry }, modifier = Modifier.size(48.dp)) {
                                    Icon(MiuixIcons.Useful.Delete, contentDescription = "移除 " + entry.label, tint = colors.onSurfaceSecondary)
                                }
                            }
                        }
                    }
                }
            }
            Card(Modifier.fillMaxWidth()) {
                Row(Modifier.padding(18.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("远程画质", fontWeight = FontWeight.SemiBold)
                        Text("${quality.bitrate / 1_000_000.0} Mbps · ${quality.fps} fps")
                    }
                    Button(onClick = { editingQuality = true }) { Text("调整") }
                }
            }
        }
    }
    pendingRemoval?.let { entry ->
        Dialog(onDismissRequest = { pendingRemoval = null }) {
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("移除近期连接？", fontSize = 21.sp, fontWeight = FontWeight.Bold)
                    Text(entry.label)
                    Text("移除此记录也会清除该地址的信任和验证码。", color = colors.onSurfaceSecondary)
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                        Button(onClick = { pendingRemoval = null }) { Text("取消") }
                        Button(onClick = {
                            pendingRemoval = null
                            forget(entry, removeHistory = true)
                        }) { Text("移除", color = colors.error) }
                    }
                }
            }
        }
    }
    if (editingQuality) QualityDialog(quality, { editingQuality = false }) {
        quality = it
        preferences.quality = it
    }
}
