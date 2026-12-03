package com.klrotech.krdesk.ui.home

import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.painter.Painter
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.klrotech.krdesk.R
import com.klrotech.krdesk.cloud.CloudDevice
import com.klrotech.krdesk.cloud.CloudModel
import com.klrotech.krdesk.ui.components.HomeHeading
import com.klrotech.krdesk.ui.components.PrimaryButton
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.theme.MiuixTheme

@Composable
internal fun DeviceList(
    cloud: CloudModel,
    openAccount: () -> Unit,
    openDevice: (CloudDevice) -> Unit,
    connect: (CloudDevice) -> Unit,
) {
    val colors = MiuixTheme.colorScheme
    val wallpaper = painterResource(R.drawable.device_wallpaper)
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
            item {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.weight(1f)) { HomeHeading("我的设备") }
                    if (cloud.session != null) {
                        Button(onClick = cloud::refresh, enabled = !cloud.loading) { Text("刷新") }
                    }
                }
            }
            when {
                !cloud.available -> item { Text("在「我的 → 设置」中启用云平台后即可查看设备。", color = colors.onSurfaceSecondary) }
                cloud.session == null -> item {
                    PrimaryButton("登录云平台", action = openAccount)
                }
                cloud.devices.isEmpty() && cloud.loading -> item { Text("正在读取设备…", color = colors.onSurfaceSecondary) }
                cloud.devices.isEmpty() && cloud.error == null -> item { Text("该账号下暂无设备", color = colors.onSurfaceSecondary) }
            }
            cloud.error?.let { error -> item { Text(error, color = colors.error) } }
            if (cloud.available && cloud.session != null) {
                items(cloud.devices, key = { it.id.toString() }) { device ->
                    DeviceRow(device, cloud, wallpaper, onOpen = { openDevice(device) }, onConnect = { connect(device) })
                }
            }
        }
    }
}

@Composable
private fun DeviceRow(device: CloudDevice, cloud: CloudModel, wallpaper: Painter, onOpen: () -> Unit, onConnect: () -> Unit) {
    val colors = MiuixTheme.colorScheme
    val availability = cloud.connectionIssue(device)
    val status = when {
        device.id == cloud.localDevice?.id -> "本机"
        device.online -> "在线"
        else -> "离线"
    }
    Card(Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().heightIn(min = 92.dp), verticalAlignment = Alignment.CenterVertically) {
            val actionLabel = availability ?: ("进入 " + device.name + " 的桌面")
            Image(
                wallpaper, contentDescription = null, contentScale = ContentScale.Crop,
                modifier = Modifier.padding(start = 12.dp, top = 10.dp, bottom = 10.dp)
                    .size(width = 112.dp, height = 72.dp).clip(RoundedCornerShape(10.dp))
                    .semantics { contentDescription = actionLabel }
                    .clickable(enabled = availability == null, role = Role.Button, onClick = onConnect),
            )
            Row(
                Modifier.weight(1f).heightIn(min = 92.dp)
                    .clickable(role = Role.Button, onClickLabel = "查看设备详情", onClick = onOpen)
                    .padding(horizontal = 14.dp, vertical = 10.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(device.name, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    Text(status, fontSize = 13.sp, color = if (device.online) colors.primary else colors.onSurfaceSecondary)
                }
                Text("›", fontSize = 22.sp, color = colors.onSurfaceSecondary)
            }
        }
    }
}
