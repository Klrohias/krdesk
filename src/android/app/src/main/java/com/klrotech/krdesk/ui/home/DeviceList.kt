package com.klrotech.krdesk.ui.home

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.cloud.CloudDevice
import com.klrotech.krdesk.cloud.CloudModel
import com.klrotech.krdesk.ui.components.HomeHeading
import com.klrotech.krdesk.ui.components.PrimaryButton
import com.klrotech.krdesk.viewer.ViewerModel
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Icon
import top.yukonga.miuix.kmp.basic.IconButton
import top.yukonga.miuix.kmp.basic.Surface
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField
import top.yukonga.miuix.kmp.icon.MiuixIcons
import top.yukonga.miuix.kmp.icon.icons.useful.Delete
import top.yukonga.miuix.kmp.theme.MiuixTheme

@Composable
internal fun DeviceList(model: ViewerModel, cloud: CloudModel, icon: ImageVector, openAssistance: () -> Unit) {
    var pendingDelete by remember { mutableStateOf<Endpoint?>(null) }
    var pendingRename by remember(cloud.session) { mutableStateOf<CloudDevice?>(null) }
    val colors = MiuixTheme.colorScheme
    LaunchedEffect(cloud.available, cloud.session?.token) {
        if (cloud.available && cloud.session != null) {
            while (isActive) {
                cloud.refresh()
                delay(10_000)
            }
        }
    }
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        LazyColumn(
            Modifier.widthIn(max = 620.dp).fillMaxSize(),
            contentPadding = PaddingValues(22.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            item { HomeHeading("设备列表") }
            if (model.error.isNotEmpty()) item { Text(model.error, color = colors.error) }
            if (cloud.available && cloud.session != null) {
                item {
                    Card(Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Column(Modifier.weight(1f)) {
                                    Text("云平台设备", fontWeight = FontWeight.SemiBold)
                                    Text(cloud.session?.username.orEmpty(), color = colors.onSurfaceSecondary)
                                }
                                Button(onClick = cloud::refresh, enabled = !cloud.loading) { Text("刷新") }
                            }
                            if (cloud.loading) Text("正在读取设备…", color = colors.onSurfaceSecondary)
                            if (cloud.connection == null) Text("云直连需要 HTTPS，或使用本机回环地址联调。", color = colors.onSurfaceSecondary)
                            cloud.error?.let { Text(it, color = colors.error) }
                            if (cloud.devices.isEmpty() && !cloud.loading && cloud.error == null) {
                                Text("该账号下暂无已注册设备。", color = colors.onSurfaceSecondary)
                            }
                        }
                    }
                }
                items(cloud.devices, key = { "cloud:${it.id}" }) { device ->
                    Card(Modifier.fillMaxWidth()) {
                        Row(Modifier.fillMaxWidth().padding(14.dp), verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            DeviceIcon(icon)
                            Column(Modifier.weight(1f)) {
                                Text(device.name, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                val details = when {
                                    device.id == cloud.localDevice?.id -> "${device.platform} · 本机"
                                    device.online -> "${device.platform} · 可连接"
                                    else -> device.platform
                                }
                                Text(details, color = colors.onSurfaceSecondary)
                            }
                            Column(horizontalAlignment = Alignment.End) {
                                val connection = cloud.connection
                                if (device.online && device.platform == "macos" && device.id != cloud.localDevice?.id && connection != null) {
                                    Button(onClick = { model.connectCloud(connection, device) }) { Text("连接") }
                                }
                                Button(onClick = { pendingRename = device }, enabled = !cloud.loading) { Text("重命名") }
                            }
                        }
                    }
                }
                item { Text("最近连接", fontWeight = FontWeight.SemiBold) }
            }
            if (model.devices.isEmpty()) {
                item {
                    Card(Modifier.fillMaxWidth()) {
                        Column(
                            Modifier.fillMaxWidth().padding(24.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            DeviceIcon(icon)
                            Text("暂无连接过的设备", color = colors.onSurfaceSecondary)
                            PrimaryButton("发起远程协助", action = openAssistance)
                        }
                    }
                }
            }
            items(model.devices, key = { it.key }) { device ->
                Surface(
                    onClick = {
                        model.selectDevice(device)
                        openAssistance()
                    },
                    modifier = Modifier.fillMaxWidth(),
                    shape = RoundedCornerShape(18.dp),
                    color = colors.surface,
                    border = BorderStroke(1.dp, colors.dividerLine),
                ) {
                    Row(
                        Modifier.fillMaxWidth().padding(start = 14.dp, end = 6.dp, top = 9.dp, bottom = 9.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        DeviceIcon(icon)
                        Text(device.label, Modifier.weight(1f), fontWeight = FontWeight.Medium,
                            maxLines = 2, overflow = TextOverflow.Ellipsis)
                        IconButton(onClick = { pendingDelete = device }, modifier = Modifier.size(48.dp)) {
                            Icon(MiuixIcons.Useful.Delete, contentDescription = "删除 ${device.label}", tint = colors.onSurfaceSecondary)
                        }
                    }
                }
            }
        }
    }
    pendingRename?.let { device ->
        RenameCloudDeviceDialog(device, cloud.loading, onDismiss = { pendingRename = null }) { name ->
            cloud.rename(device, name)
            pendingRename = null
        }
    }
    pendingDelete?.let { device ->
        Dialog(onDismissRequest = { pendingDelete = null }) {
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("删除设备？", fontSize = 21.sp, fontWeight = FontWeight.Bold)
                    Text(device.label)
                    Text("删除后，再次连接这台设备时需要重新确认指纹。", color = colors.onSurfaceSecondary)
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                        Button(onClick = { pendingDelete = null }) { Text("取消") }
                        Button(onClick = {
                            model.deleteDevice(device)
                            pendingDelete = null
                        }) { Text("删除", color = colors.error) }
                    }
                }
            }
        }
    }
}

@Composable
private fun RenameCloudDeviceDialog(
    device: CloudDevice,
    loading: Boolean,
    onDismiss: () -> Unit,
    onSave: (String) -> Unit,
) {
    var name by remember(device.id) { mutableStateOf(device.name) }
    val trimmed = name.trim()
    Dialog(onDismissRequest = onDismiss) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text("重命名设备", fontSize = 21.sp, fontWeight = FontWeight.Bold)
                TextField(name, { name = it }, label = "设备名称", singleLine = true, modifier = Modifier.fillMaxWidth())
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                    Button(onClick = onDismiss) { Text("取消") }
                    PrimaryButton("保存", enabled = !loading && trimmed.isNotEmpty() &&
                        trimmed.codePointCount(0, trimmed.length) <= 80 && trimmed.none(Char::isISOControl)) { onSave(trimmed) }
                }
            }
        }
    }
}

@Composable
private fun DeviceIcon(icon: ImageVector) {
    val colors = MiuixTheme.colorScheme
    Surface(shape = RoundedCornerShape(12.dp), color = colors.primaryContainer) {
        Box(Modifier.size(42.dp), contentAlignment = Alignment.Center) {
            Icon(icon, contentDescription = null, modifier = Modifier.size(22.dp), tint = colors.onPrimaryContainer)
        }
    }
}
