package com.klrotech.krdesk.cloud

import android.content.Context
import android.os.Build
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.klrotech.krdesk.security.EncryptedPreferences
import java.net.URI
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import org.json.JSONObject

internal class CloudModel(context: Context, private val scope: CoroutineScope) {
    private val preferences = context.getSharedPreferences("cloud", Context.MODE_PRIVATE)
    private val credentials = EncryptedPreferences(
        context.getSharedPreferences("cloud_credentials", Context.MODE_PRIVATE), "krdesk-cloud-v1", "session:",
    )
    private val installation = preferences.getString("installation", null)?.let(UUID::fromString) ?: UUID.randomUUID().also {
        preferences.edit().putString("installation", it.toString()).apply()
    }
    private var request: Job? = null

    var enabled by mutableStateOf(preferences.getBoolean("enabled", false))
        private set
    var address by mutableStateOf(preferences.getString("address", "").orEmpty())
        private set
    var session by mutableStateOf<CloudSession?>(null)
        private set
    var devices by mutableStateOf(emptyList<CloudDevice>())
        private set
    var loading by mutableStateOf(false)
        private set
    var error by mutableStateOf<String?>(null)
        private set

    private val endpoint get() = CloudApi.endpoint(address)
    val available get() = enabled && endpoint != null
    val connection: CloudConnection?
        get() {
            val url = endpoint?.takeIf { enabled } ?: return null
            val active = session?.takeIf { it.expiresAt > Instant.now() } ?: return null
            return CloudConnection(url, active.token, installation).takeIf { it.available }
        }
    val localDevice get() = devices.firstOrNull { it.installation == installation }

    fun connectionIssue(device: CloudDevice): String? = when {
        device.id == localDevice?.id -> "这是本机"
        !device.supportsHosting -> "此设备不支持被控"
        !device.online -> "设备离线"
        !device.allowsAccountAccess -> "对方未允许同账号设备连接"
        connection == null -> "当前云平台地址不支持直连"
        else -> null
    }

    init { restore() }

    fun configure(enabled: Boolean, address: String) {
        val value = address.trim()
        if (this.enabled == enabled && this.address == value) return
        this.enabled = enabled
        this.address = value
        preferences.edit().putBoolean("enabled", enabled).putString("address", value).apply()
        restore()
    }

    private fun restore() {
        request?.cancel()
        request = null
        loading = false
        session = null
        devices = emptyList()
        error = null
        val endpoint = endpoint?.takeIf { enabled } ?: return
        try {
            val saved = credentials.read(endpoint.toString())?.let { CloudSession.parse(JSONObject(it)) } ?: return
            if (saved.expiresAt > Instant.now()) {
                session = saved
                refresh()
            } else {
                credentials.remove(endpoint.toString())
            }
        } catch (exception: Exception) {
            error = "无法读取本地登录会话，请重新登录。"
        }
    }

    fun login(username: String, password: String) {
        if (session != null) return
        perform { api, endpoint ->
            val signedIn = api.login(username, password)
            currentCoroutineContext().ensureActive()
            check(signedIn.expiresAt > Instant.now()) { "服务器返回了已过期的登录会话。" }
            val model = Build.MODEL.filterNot(Char::isISOControl).trim().ifEmpty { "Android" }
            val name = model.substring(0, model.offsetByCodePoints(0, minOf(80, model.codePointCount(0, model.length))))
            api.register(installation, name, signedIn.token)
            currentCoroutineContext().ensureActive()
            credentials.save(endpoint.toString(), signedIn.serialize().toString())
            session = signedIn
            loadDevices(api, signedIn.token)
        }
    }

    fun refresh() {
        val token = session?.token ?: return
        perform { api, _ -> loadDevices(api, token) }
    }

    fun logout() {
        val token = session?.token ?: return
        perform { api, endpoint ->
            api.unregister(installation, token)
            currentCoroutineContext().ensureActive()
            devices = devices.filterNot { it.installation == installation }
            api.logout(token)
            currentCoroutineContext().ensureActive()
            clearSession(endpoint)
        }
    }

    fun rename(device: CloudDevice, name: String) {
        val token = session?.token ?: return
        perform { api, _ ->
            val updated = api.rename(device.id, name, token)
            currentCoroutineContext().ensureActive()
            devices = devices.map { if (it.id == updated.id) updated.copy(
                online = it.online, allowsAccountAccess = it.allowsAccountAccess,
            ) else it }
        }
    }

    fun delete(device: CloudDevice) {
        val token = session?.token ?: return
        perform { api, _ ->
            api.delete(device.id, token)
            currentCoroutineContext().ensureActive()
            devices = devices.filterNot { it.id == device.id }
        }
    }

    private suspend fun loadDevices(api: CloudApi, token: String) {
        val result = api.devices(token)
        currentCoroutineContext().ensureActive()
        devices = result
    }

    private fun clearSession(endpoint: URI) {
        session = null
        devices = emptyList()
        credentials.remove(endpoint.toString())
    }

    private fun perform(action: suspend (CloudApi, URI) -> Unit) {
        val endpoint = endpoint?.takeIf { enabled && !loading } ?: return
        loading = true
        error = null
        request = scope.launch {
            try {
                action(CloudApi(endpoint), endpoint)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (exception: Exception) {
                currentCoroutineContext().ensureActive()
                error = if (exception is CloudApi.Failure && exception.status == 401 && session != null) {
                    runCatching { clearSession(endpoint) }.exceptionOrNull()?.message ?: "登录已失效，请重新登录。"
                } else {
                    exception.message.takeIf { exception is CloudApi.Failure || exception is IllegalStateException }
                        ?: "无法访问云平台，请检查 API URL 和网络连接。"
                }
            } finally {
                currentCoroutineContext().ensureActive()
                loading = false
                request = null
            }
        }
    }
}
