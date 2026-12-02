package com.klrotech.krdesk.ui.cloud

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.klrotech.krdesk.KRDeskApplication
import com.klrotech.krdesk.ui.components.PrimaryButton
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextField
import top.yukonga.miuix.kmp.theme.MiuixTheme

class CloudAccountActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val cloud = (application as KRDeskApplication).cloud
        setContent {
            LaunchedEffect(cloud.available) { if (!cloud.available) finish() }
            if (!cloud.available) return@setContent
            val session = cloud.session
            val local = cloud.localDevice
            CloudActivityContent(if (session == null) "登录云平台" else "云平台账号", back = ::finish) {
                Text(cloud.address, color = MiuixTheme.colorScheme.onSurfaceSecondary)
                Card(Modifier.fillMaxWidth()) {
                    Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        if (session == null) {
                            var username by rememberSaveable { mutableStateOf("") }
                            var password by remember { mutableStateOf("") }
                            val focus = LocalFocusManager.current
                            TextField(username, { username = it }, label = "用户名", singleLine = true,
                                modifier = Modifier.fillMaxWidth())
                            TextField(password, { password = it }, label = "密码", singleLine = true,
                                modifier = Modifier.fillMaxWidth(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                                visualTransformation = PasswordVisualTransformation())
                            PrimaryButton("登录", Modifier.fillMaxWidth(), !cloud.loading && username.isNotBlank() && password.isNotEmpty()) {
                                focus.clearFocus()
                                cloud.login(username, password)
                                password = ""
                            }
                        } else {
                            Text(session.username)
                            Text(local?.name ?: if (cloud.loading) "正在读取本机设备…" else "本机未注册",
                                color = MiuixTheme.colorScheme.onSurfaceSecondary)
                            Button(onClick = cloud::logout, enabled = !cloud.loading) { Text("退出登录") }
                        }
                        if (cloud.loading) Text("正在访问云平台…", color = MiuixTheme.colorScheme.onSurfaceSecondary)
                        cloud.error?.let { Text(it, color = MiuixTheme.colorScheme.error) }
                    }
                }
            }
        }
    }
}
