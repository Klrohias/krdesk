package com.krdesk.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.vectorResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Icon
import top.yukonga.miuix.kmp.basic.IconButton
import top.yukonga.miuix.kmp.basic.NavigationBar
import top.yukonga.miuix.kmp.basic.NavigationItem
import top.yukonga.miuix.kmp.basic.Scaffold
import top.yukonga.miuix.kmp.basic.Surface
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.icon.MiuixIcons
import top.yukonga.miuix.kmp.icon.icons.useful.Delete
import top.yukonga.miuix.kmp.icon.icons.useful.Personal
import top.yukonga.miuix.kmp.theme.MiuixTheme

private enum class HomeTab { DEVICES, ASSISTANCE, PROFILE }

@Composable
internal fun ViewerHome(model: ViewerModel) {
    var tab by rememberSaveable { mutableStateOf(HomeTab.DEVICES) }
    if (model.active) {
        RemoteDesktop(model)
        return
    }
    val focus = LocalFocusManager.current
    val devicesIcon = ImageVector.vectorResource(R.drawable.ic_devices)
    val assistanceIcon = ImageVector.vectorResource(R.drawable.ic_assistance)
    fun navigate(target: HomeTab) {
        if (target == tab) return
        focus.clearFocus()
        if (model.discovering) model.disconnect()
        tab = target
    }

    BackHandler(model.discovering || tab != HomeTab.DEVICES) {
        if (model.discovering) model.disconnect() else navigate(HomeTab.DEVICES)
    }
    Scaffold(
        bottomBar = {
            NavigationBar(
                items = listOf(
                    NavigationItem("设备列表", devicesIcon),
                    NavigationItem("远程协助", assistanceIcon),
                    NavigationItem("我的", MiuixIcons.Useful.Personal),
                ),
                selected = tab.ordinal,
                onClick = { navigate(HomeTab.entries[it]) },
            )
        },
    ) { padding ->
        Box(Modifier.fillMaxSize().padding(padding).consumeWindowInsets(padding)) {
            when (tab) {
                HomeTab.DEVICES -> DeviceList(model, devicesIcon, openAssistance = { navigate(HomeTab.ASSISTANCE) })
                HomeTab.ASSISTANCE -> ConnectionPage(model)
                HomeTab.PROFILE -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
                    Box(Modifier.widthIn(max = 620.dp).fillMaxWidth().padding(22.dp)) { HomeHeading("我的") }
                }
            }
        }
    }
}

@Composable
private fun DeviceList(model: ViewerModel, icon: ImageVector, openAssistance: () -> Unit) {
    var pendingDelete by remember { mutableStateOf<Endpoint?>(null) }
    val colors = MiuixTheme.colorScheme
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        LazyColumn(
            Modifier.widthIn(max = 620.dp).fillMaxSize(),
            contentPadding = PaddingValues(22.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            item { HomeHeading("设备列表") }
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
private fun DeviceIcon(icon: ImageVector) {
    val colors = MiuixTheme.colorScheme
    Surface(shape = RoundedCornerShape(12.dp), color = colors.primaryContainer) {
        Box(Modifier.size(42.dp), contentAlignment = Alignment.Center) {
            Icon(icon, contentDescription = null, modifier = Modifier.size(22.dp), tint = colors.onPrimaryContainer)
        }
    }
}

@Composable
internal fun HomeHeading(title: String) {
    Text(title, fontSize = 34.sp, fontWeight = FontWeight.Bold, modifier = Modifier.semantics { heading() })
}
