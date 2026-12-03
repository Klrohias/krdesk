package com.klrotech.krdesk

import android.content.Intent
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.klrotech.krdesk.ui.home.ViewerHome
import com.klrotech.krdesk.ui.cloud.CloudAccountActivity
import com.klrotech.krdesk.ui.cloud.CloudSettingsActivity
import com.klrotech.krdesk.viewer.ViewerModel
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import top.yukonga.miuix.kmp.basic.Surface
import top.yukonga.miuix.kmp.theme.MiuixTheme
import top.yukonga.miuix.kmp.theme.darkColorScheme
import top.yukonga.miuix.kmp.theme.lightColorScheme

class MainActivity : ComponentActivity() {
    private val scope = MainScope()
    private lateinit var viewer: ViewerModel

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        viewer = ViewerModel(applicationContext, scope)
        val cloud = (application as KRDeskApplication).cloud
        setContent {
            val dark = isSystemInDarkTheme()
            val colors = remember(dark) { if (dark) darkColorScheme() else lightColorScheme() }
            MiuixTheme(colors = colors) {
                Surface(Modifier.fillMaxSize()) {
                    val cloudConnection = cloud.connection
                    LaunchedEffect(cloudConnection) { viewer.updateCloud(cloudConnection) }
                    LaunchedEffect(viewer.active) {
                        val bars = WindowCompat.getInsetsController(window, window.decorView)
                        if (viewer.active) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                            bars.hide(WindowInsetsCompat.Type.systemBars())
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            bars.show(WindowInsetsCompat.Type.systemBars())
                        }
                    }
                    ViewerHome(
                        viewer, cloud,
                        openSettings = { startActivity(Intent(this, CloudSettingsActivity::class.java)) },
                        openAccount = { startActivity(Intent(this, CloudAccountActivity::class.java)) },
                    )
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        (application as KRDeskApplication).cloud.refresh()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus && ::viewer.isInitialized) viewer.releaseInput()
    }

    override fun onStop() {
        if (!isChangingConfigurations) viewer.disconnect()
        super.onStop()
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }
}
