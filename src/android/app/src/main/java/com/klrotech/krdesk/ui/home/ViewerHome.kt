package com.klrotech.krdesk.ui.home

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.vectorResource
import androidx.compose.ui.unit.dp
import com.klrotech.krdesk.R
import com.klrotech.krdesk.cloud.CloudDevice
import com.klrotech.krdesk.cloud.CloudModel
import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.device.RemoteTarget
import com.klrotech.krdesk.protocol.protobuf.Service
import com.klrotech.krdesk.ui.components.HomeHeading
import com.klrotech.krdesk.viewer.ViewerPreferences
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.NavigationBar
import top.yukonga.miuix.kmp.basic.NavigationItem
import top.yukonga.miuix.kmp.basic.Scaffold
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.icon.MiuixIcons
import top.yukonga.miuix.kmp.icon.icons.useful.Personal

private enum class HomeTab { DEVICES, ASSISTANCE, PROFILE }

@Composable
internal fun ViewerHome(
    preferences: ViewerPreferences,
    history: List<Endpoint>,
    cloud: CloudModel,
    refreshHistory: () -> Unit,
    openSession: (RemoteTarget, Service) -> Unit,
    openDevice: (CloudDevice) -> Unit,
    openSettings: () -> Unit,
    openAccount: () -> Unit,
) {
    var tab by rememberSaveable { mutableStateOf(HomeTab.DEVICES) }
    var address by rememberSaveable { mutableStateOf(preferences.lastAddress) }
    val focus = LocalFocusManager.current
    val devicesIcon = ImageVector.vectorResource(R.drawable.ic_devices)
    val assistanceIcon = ImageVector.vectorResource(R.drawable.ic_assistance)
    fun navigate(target: HomeTab) {
        if (target == tab) return
        focus.clearFocus()
        tab = target
    }

    BackHandler(tab != HomeTab.DEVICES) { navigate(HomeTab.DEVICES) }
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
                HomeTab.DEVICES -> DeviceList(cloud, openAccount, openDevice) {
                    openSession(RemoteTarget.AccountDevice(it.id), Service.SERVICE_DESKTOP)
                }
                HomeTab.ASSISTANCE -> ConnectionPage(
                    address, { address = it }, preferences, history, cloud, refreshHistory, openSession,
                )
                HomeTab.PROFILE -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
                    Column(Modifier.widthIn(max = 620.dp).fillMaxWidth().padding(22.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        HomeHeading("我的")
                        if (cloud.available) {
                            Button(onClick = openAccount, modifier = Modifier.fillMaxWidth()) {
                                Text(cloud.session?.username ?: "登录云平台")
                            }
                        }
                        Button(onClick = openSettings, modifier = Modifier.fillMaxWidth()) { Text("设置") }
                    }
                }
            }
        }
    }
}
