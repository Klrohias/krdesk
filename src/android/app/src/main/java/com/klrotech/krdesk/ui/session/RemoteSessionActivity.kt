package com.klrotech.krdesk.ui.session

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.klrotech.krdesk.KRDeskApplication
import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.device.RemoteTarget
import com.klrotech.krdesk.session.Quality
import com.klrotech.krdesk.protocol.protobuf.Service
import com.klrotech.krdesk.ui.files.FileBrowser
import com.klrotech.krdesk.viewer.ViewerModel
import com.klrotech.krdesk.viewer.ViewerPreferences
import java.util.UUID
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import top.yukonga.miuix.kmp.theme.MiuixTheme
import top.yukonga.miuix.kmp.theme.darkColorScheme
import top.yukonga.miuix.kmp.theme.lightColorScheme

class RemoteSessionActivity : ComponentActivity() {
    private val scope = MainScope()
    private var choosingDocument = false
    private lateinit var viewer: ViewerModel

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val target = readTarget() ?: run { finish(); return }
        val cloud = (application as KRDeskApplication).cloud
        val preferences = ViewerPreferences(applicationContext)
        val quality = Quality(intent.getIntExtra("bitrate", preferences.quality.bitrate), intent.getIntExtra("fps", preferences.quality.fps))
        val service = if (intent.getIntExtra("service", 0) == Service.SERVICE_FILES.number) {
            Service.SERVICE_FILES
        } else Service.SERVICE_DESKTOP
        viewer = ViewerModel(preferences, scope, target, cloud.connection, quality, service)
        setContent {
            val dark = isSystemInDarkTheme()
            val colors = remember(dark) { if (dark) darkColorScheme() else lightColorScheme() }
            MiuixTheme(colors = colors) {
                LaunchedEffect(Unit) { viewer.start() }
                val connection = cloud.connection
                LaunchedEffect(connection) { viewer.updateCloud(connection) }
                LaunchedEffect(viewer.finished, viewer.error) {
                    if (viewer.finished && viewer.error == null) finish()
                }
                if (service == Service.SERVICE_FILES) {
                    FileBrowser(viewer.fileTransfer, viewer.status, { choosingDocument = it }, viewer::disconnect)
                } else {
                    LaunchedEffect(viewer.connected) { updateSystemBars(viewer.connected) }
                    RemoteDesktop(viewer)
                }
                SessionPrompts(viewer, close = ::finish)
            }
        }
    }

    private fun updateSystemBars(connected: Boolean) {
        val bars = WindowCompat.getInsetsController(window, window.decorView)
        if (connected) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            bars.hide(WindowInsetsCompat.Type.systemBars())
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            bars.show(WindowInsetsCompat.Type.systemBars())
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus && ::viewer.isInitialized) viewer.releaseInput()
    }

    override fun onStop() {
        if (!choosingDocument && !isChangingConfigurations && ::viewer.isInitialized) {
            viewer.disconnect()
            finish()
        }
        super.onStop()
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }

    private fun readTarget(): RemoteTarget? {
        intent.getStringExtra("address")?.let { return Endpoint.parse(it)?.let { endpoint -> RemoteTarget.Direct(endpoint) } }
        intent.getStringExtra("public_id")?.let { return RemoteTarget.DeviceId.parse(it) }
        val rawId = intent.getStringExtra("account_device") ?: return null
        return runCatching { UUID.fromString(rawId) }.getOrNull()?.let { RemoteTarget.AccountDevice(it) }
    }

    companion object {
        internal fun open(
            context: Context,
            target: RemoteTarget,
            quality: Quality,
            service: Service = Service.SERVICE_DESKTOP,
        ) {
            val intent = Intent(context, RemoteSessionActivity::class.java)
                .putExtra("service", service.number)
                .putExtra("bitrate", quality.bitrate).putExtra("fps", quality.fps)
            when (target) {
                is RemoteTarget.Direct -> intent.putExtra("address", target.endpoint.label)
                is RemoteTarget.DeviceId -> intent.putExtra("public_id", target.number)
                is RemoteTarget.AccountDevice -> intent.putExtra("account_device", target.id.toString())
            }
            context.startActivity(intent)
        }
    }
}
