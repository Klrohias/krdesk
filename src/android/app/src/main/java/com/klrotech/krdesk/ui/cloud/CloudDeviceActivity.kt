package com.klrotech.krdesk.ui.cloud

import android.content.Context
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import com.klrotech.krdesk.KRDeskApplication
import com.klrotech.krdesk.R
import com.klrotech.krdesk.cloud.CloudDevice
import com.klrotech.krdesk.cloud.CloudModel
import com.klrotech.krdesk.device.RemoteTarget
import com.klrotech.krdesk.protocol.protobuf.Service
import com.klrotech.krdesk.ui.components.PrimaryButton
import com.klrotech.krdesk.ui.session.RemoteSessionActivity
import com.klrotech.krdesk.viewer.ViewerPreferences
import java.util.UUID
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField
import top.yukonga.miuix.kmp.theme.MiuixTheme

class CloudDeviceActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val id = intent.getStringExtra("device_id")?.let { runCatching { UUID.fromString(it) }.getOrNull() }
            ?: run { finish(); return }
        val cloud = (application as KRDeskApplication).cloud
        val preferences = ViewerPreferences(applicationContext)
        setContent {
            val device = cloud.devices.firstOrNull { it.id == id }
            LaunchedEffect(cloud.session?.token) {
                if (cloud.available && cloud.session != null) {
                    while (isActive) {
                        cloud.refresh()
                        delay(10_000)
                    }
                }
            }
            CloudActivityContent(device?.name ?: "设备详情", back = ::finish) {
                if (device == null) {
                    Text(if (cloud.loading) "正在读取设备…" else "设备已移除或当前不可用。")
                } else {
                    DeviceDetail(device, cloud) { service ->
                        RemoteSessionActivity.open(this@CloudDeviceActivity, RemoteTarget.AccountDevice(id), preferences.quality, service)
                    }
                }
                cloud.error?.let { Text(it, color = MiuixTheme.colorScheme.error) }
            }
        }
    }

    companion object {
        internal fun open(context: Context, id: UUID) {
            context.startActivity(Intent(context, CloudDeviceActivity::class.java).putExtra("device_id", id.toString()))
        }
    }
}

private val remoteTools = listOf("文件传输", "端口映射", "终端", "关机", "重启")

@Composable
private fun DeviceDetail(device: CloudDevice, cloud: CloudModel, connect: (Service) -> Unit) {
    val colors = MiuixTheme.colorScheme
    val unavailable = cloud.connectionIssue(device)
    var showingActions by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf(false) }
    var tool by remember { mutableStateOf<String?>(null) }

    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(if (device.online) "在线" else "离线", Modifier.weight(1f),
            color = if (device.online) colors.primary else colors.onSurfaceSecondary)
        Button(onClick = { showingActions = true }) { Text("更多") }
    }
    Card(Modifier.fillMaxWidth()) {
        Column {
            Box(Modifier.fillMaxWidth().aspectRatio(16f / 9f)
                .clickable(enabled = unavailable == null, role = Role.Button) { connect(Service.SERVICE_DESKTOP) }) {
                Image(painterResource(R.drawable.device_wallpaper), contentDescription = null,
                    modifier = Modifier.matchParentSize(), contentScale = ContentScale.Crop)
                Box(Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(60.dp)
                    .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.72f)))))
                Text("进入桌面 →", Modifier.align(Alignment.BottomEnd).padding(14.dp),
                    color = Color.White.copy(alpha = if (unavailable == null) 1f else 0.65f), fontWeight = FontWeight.SemiBold)
            }
            unavailable?.let {
                Text(it, Modifier.padding(horizontal = 16.dp, vertical = 12.dp), color = colors.onSurfaceSecondary)
            }
            Text("远程工具", Modifier.padding(start = 16.dp, top = 14.dp, bottom = 6.dp),
                fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
            remoteTools.forEach { title ->
                Box(Modifier.fillMaxWidth().padding(horizontal = 16.dp).height(1.dp).background(colors.dividerLine))
                val files = title == "文件传输"
                Row(Modifier.fillMaxWidth().clickable(enabled = if (files) unavailable == null else device.online, role = Role.Button) {
                    if (files) connect(Service.SERVICE_FILES) else tool = title
                }
                    .padding(horizontal = 16.dp, vertical = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(title, Modifier.weight(1f), color = if (device.online) colors.onSurface else colors.onSurfaceSecondary)
                    Text("›", color = colors.onSurfaceSecondary)
                }
            }
        }
    }
    if (showingActions) {
        DeviceDialog("设备操作", dismiss = { showingActions = false }) {
            Button(onClick = { showingActions = false; cloud.refresh() }, enabled = !cloud.loading,
                modifier = Modifier.fillMaxWidth()) { Text("刷新") }
            Button(onClick = { showingActions = false; renaming = true }, enabled = !cloud.loading,
                modifier = Modifier.fillMaxWidth()) { Text("重命名") }
            Button(onClick = { showingActions = false; removing = true }, enabled = !cloud.loading,
                modifier = Modifier.fillMaxWidth()) { Text("删除设备", color = colors.error) }
        }
    }
    if (renaming) {
        var name by remember(device.id) { mutableStateOf(device.name) }
        val trimmed = name.trim()
        DeviceDialog("重命名设备", dismiss = { renaming = false }) {
            TextField(name, { name = it }, label = "设备名称", singleLine = true, modifier = Modifier.fillMaxWidth())
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                Button(onClick = { renaming = false }) { Text("取消") }
                PrimaryButton("保存", enabled = !cloud.loading && trimmed.isNotEmpty() &&
                    trimmed.codePointCount(0, trimmed.length) <= 80 && trimmed.none(Char::isISOControl)) {
                    cloud.rename(device, trimmed)
                    renaming = false
                }
            }
        }
    }
    if (removing) {
        DeviceDialog("删除设备？", dismiss = { removing = false }) {
            Text("将从当前账号移除「" + device.name + "」。")
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                Button(onClick = { removing = false }) { Text("取消") }
                Button(onClick = { removing = false; cloud.delete(device) }, enabled = !cloud.loading) {
                    Text("删除", color = colors.error)
                }
            }
        }
    }
    tool?.let { title ->
        DeviceDialog(title, dismiss = { tool = null }) {
            Text("施工中")
            PrimaryButton("好", Modifier.align(Alignment.End)) { tool = null }
        }
    }
}

@Composable
private fun DeviceDialog(title: String, dismiss: () -> Unit, content: @Composable ColumnScope.() -> Unit) {
    Dialog(onDismissRequest = dismiss) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(title, fontSize = 21.sp, fontWeight = FontWeight.Bold)
                content()
            }
        }
    }
}
