package com.klrotech.krdesk.ui.cloud

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.klrotech.krdesk.KRDeskApplication
import com.klrotech.krdesk.cloud.CloudApi
import com.klrotech.krdesk.ui.components.PrimaryButton
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Switch
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField
import top.yukonga.miuix.kmp.theme.MiuixTheme

class CloudSettingsActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val cloud = (application as KRDeskApplication).cloud
        setContent {
            var address by rememberSaveable { mutableStateOf(cloud.address) }
            val invalid = address.isNotBlank() && CloudApi.endpoint(address) == null
            CloudActivityContent("设置", back = ::finish) {
                Card(Modifier.fillMaxWidth()) {
                    Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        Text("云平台", fontWeight = FontWeight.SemiBold)
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text("启用云平台", Modifier.weight(1f))
                            Switch(cloud.enabled, { cloud.configure(it, cloud.address) })
                        }
                        TextField(address, { address = it }, label = "API URL", singleLine = true,
                            modifier = Modifier.fillMaxWidth(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
                        if (invalid) {
                            Text("请输入 HTTPS 地址。本机或局域网的测试服务可使用 HTTP。", color = MiuixTheme.colorScheme.error)
                        }
                        PrimaryButton("保存 API URL", enabled = address.trim() != cloud.address && !invalid) {
                            cloud.configure(cloud.enabled, address)
                            address = cloud.address
                        }
                    }
                }
            }
        }
    }
}
