package com.klrotech.krdesk.cloud

import com.klrotech.krdesk.device.RemoteTarget
import java.net.HttpURLConnection
import java.net.URI
import java.time.Instant
import java.util.Locale
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible
import org.json.JSONObject

internal data class CloudSession(val token: String, val username: String, val expiresAt: Instant) {
    fun serialize(): JSONObject = JSONObject()
        .put("access_token", token)
        .put("account", JSONObject().put("username", username))
        .put("expires_at", expiresAt.toString())

    companion object {
        fun parse(json: JSONObject) = CloudSession(
            json.getString("access_token"),
            json.getJSONObject("account").getString("username"),
            Instant.parse(json.getString("expires_at")),
        )
    }
}

internal data class CloudDevice(
    val id: UUID,
    val installation: UUID,
    val name: String,
    val platform: String,
    val publicId: RemoteTarget.DeviceId?,
    val online: Boolean,
    val allowsAccountAccess: Boolean,
) {
    val supportsHosting get() = platform == "macos" || platform == "windows"
}

internal class CloudApi(private val base: URI) {
    class Failure(val status: Int, code: String?) : Exception(when (code) {
        "invalid_credentials" -> "用户名或密码错误。"
        "invalid_credentials_format" -> "请检查用户名和密码格式。"
        "unauthorized" -> "登录已失效，请重新登录。"
        "rate_limited" -> "操作过于频繁，请稍后重试。"
        "invalid_device_name" -> "设备名称须包含 1 至 80 个字符。"
        "p2p_busy" -> "远程设备已有正在建立的连接。"
        "host_unavailable" -> "远程设备当前无法接入。"
        "invalid_target" -> "不能连接本机。"
        else -> "云平台请求失败（HTTP $status）。"
    })

    companion object {
        fun endpoint(input: String): URI? {
            val uri = runCatching { URI(input.trim()) }.getOrNull() ?: return null
            val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
            val host = uri.host?.lowercase(Locale.ROOT) ?: return null
            if (uri.userInfo != null || uri.rawQuery != null || uri.rawFragment != null ||
                (uri.port != -1 && uri.port !in 1..65535) ||
                (scheme != "https" && (scheme != "http" || !isLocalHost(host)))
            ) return null
            val port = if ((scheme == "https" && uri.port == 443) || (scheme == "http" && uri.port == 80)) -1 else uri.port
            val path = uri.path.trimEnd('/')
            val prefix = if (path.endsWith("/api/v1")) path else "$path/api/v1"
            return URI(scheme, null, host, port, "$prefix/", null, null).normalize()
        }

        private fun isLocalHost(host: String): Boolean {
            if (host == "localhost" || host == "[::1]" || host == "::1") return true
            val parts = host.split('.')
            if (parts.size != 4) return false
            val bytes = parts.map { part ->
                part.toIntOrNull()?.takeIf { it in 0..255 && it.toString() == part } ?: return false
            }
            return bytes[0] == 127 || bytes[0] == 10 ||
                (bytes[0] == 172 && bytes[1] in 16..31) || (bytes[0] == 192 && bytes[1] == 168)
        }
    }

    suspend fun login(username: String, password: String): CloudSession {
        val body = JSONObject().put("username", username).put("password", password)
        return CloudSession.parse(JSONObject(request("sessions", "POST", body = body)))
    }

    suspend fun devices(token: String): List<CloudDevice> {
        val devices = JSONObject(request("devices", token = token)).getJSONArray("devices")
        return List(devices.length()) { index -> parseDevice(devices.getJSONObject(index)) }
    }

    suspend fun logout(token: String) {
        request("sessions/current", "DELETE", token)
    }

    suspend fun register(installation: UUID, name: String, token: String) {
        val body = JSONObject().put("name", name).put("platform", "android").put("preserve_name", true)
        request("devices/installations/$installation", "PUT", token, body)
    }

    suspend fun unregister(installation: UUID, token: String) {
        request("devices/installations/$installation", "DELETE", token)
    }

    suspend fun rename(id: UUID, name: String, token: String): CloudDevice {
        val body = JSONObject().put("name", name)
        return parseDevice(JSONObject(request("devices/$id/name", "PUT", token, body)))
    }

    suspend fun delete(id: UUID, token: String) {
        request("devices/$id", "DELETE", token)
    }

    private fun parseDevice(device: JSONObject): CloudDevice {
        val accountAccess = device.optBoolean("p2p_available")
        return CloudDevice(
            UUID.fromString(device.getString("id")), UUID.fromString(device.getString("installation_id")),
            device.getString("name"), device.getString("platform"), RemoteTarget.DeviceId.parse(device.optString("public_id")),
            device.optBoolean("p2p_online", accountAccess), accountAccess,
        )
    }

    suspend fun request(
        path: String,
        method: String = "GET",
        token: String? = null,
        body: JSONObject? = null,
    ): String = runInterruptible(Dispatchers.IO) {
        val connection = base.resolve(path).toURL().openConnection() as HttpURLConnection
        try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = 15_000
            connection.readTimeout = 15_000
            connection.useCaches = false
            connection.requestMethod = method
            connection.setRequestProperty("Accept", "application/json")
            if (token != null) connection.setRequestProperty("Authorization", "Bearer $token")
            if (body != null) {
                val bytes = body.toString().toByteArray(Charsets.UTF_8)
                connection.doOutput = true
                connection.setFixedLengthStreamingMode(bytes.size)
                connection.setRequestProperty("Content-Type", "application/json")
                connection.outputStream.use { it.write(bytes) }
            }
            val status = connection.responseCode
            if (status !in 200..299) {
                val message = connection.errorStream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }
                val code = runCatching { JSONObject(message ?: "").getJSONObject("error").getString("code") }.getOrNull()
                throw Failure(status, code)
            }
            connection.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
        } finally {
            connection.disconnect()
        }
    }
}
