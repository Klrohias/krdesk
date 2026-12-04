package com.klrotech.krdesk

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.ui.cloud.CloudAccountActivity
import com.klrotech.krdesk.ui.cloud.CloudDeviceActivity
import com.klrotech.krdesk.ui.cloud.CloudSettingsActivity
import com.klrotech.krdesk.ui.home.ViewerHome
import com.klrotech.krdesk.ui.session.RemoteSessionActivity
import com.klrotech.krdesk.viewer.ViewerPreferences
import top.yukonga.miuix.kmp.basic.Surface
import top.yukonga.miuix.kmp.theme.MiuixTheme
import top.yukonga.miuix.kmp.theme.darkColorScheme
import top.yukonga.miuix.kmp.theme.lightColorScheme

class MainActivity : ComponentActivity() {
    private val preferences by lazy { ViewerPreferences(applicationContext) }
    private var history by mutableStateOf(emptyList<Endpoint>())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val cloud = (application as KRDeskApplication).cloud
        setContent {
            val dark = isSystemInDarkTheme()
            val colors = remember(dark) { if (dark) darkColorScheme() else lightColorScheme() }
            MiuixTheme(colors = colors) {
                Surface(Modifier.fillMaxSize()) {
                    ViewerHome(
                        preferences, history, cloud,
                        refreshHistory = { history = preferences.history },
                        openSession = { target, service -> RemoteSessionActivity.open(this, target, preferences.quality, service) },
                        openDevice = { CloudDeviceActivity.open(this, it.id) },
                        openSettings = { startActivity(Intent(this, CloudSettingsActivity::class.java)) },
                        openAccount = { startActivity(Intent(this, CloudAccountActivity::class.java)) },
                    )
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        history = preferences.history
        (application as KRDeskApplication).cloud.refresh()
    }
}
