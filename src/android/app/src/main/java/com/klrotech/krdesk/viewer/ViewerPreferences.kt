package com.klrotech.krdesk.viewer

import android.content.Context
import com.klrotech.krdesk.device.DeviceHistory
import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.security.EncryptedPreferences
import com.klrotech.krdesk.session.Quality

internal class ViewerPreferences(context: Context) {
    private val preferences = context.getSharedPreferences("viewer", Context.MODE_PRIVATE)
    val codes = EncryptedPreferences(
        context.getSharedPreferences("viewer_access_codes", Context.MODE_PRIVATE), "krdesk-viewer-codes-v1", "code:",
    )

    private val lastEndpoint get() = Endpoint.parse(
        preferences.getString("host", "").orEmpty(), preferences.getString("port", "").orEmpty(),
    )
    val lastAddress get() = lastEndpoint?.label.orEmpty()
    val history get() = DeviceHistory.read(preferences.all)

    var quality: Quality
        get() = Quality(preferences.getInt("bitrate", 8_000_000), preferences.getInt("fps", 60))
        set(value) {
            preferences.edit().putInt("bitrate", value.bitrate).putInt("fps", value.fps).apply()
        }

    var inputMode: String?
        get() = preferences.getString("inputMode", null)
        set(value) { preferences.edit().putString("inputMode", value).apply() }

    fun pin(endpoint: Endpoint): String? = preferences.getString(endpoint.key, null)
    fun verified(endpoint: Endpoint, fingerprint: String) {
        preferences.edit().putString(endpoint.key, fingerprint)
            .putString("host", endpoint.host).putString("port", endpoint.port.toString()).apply()
    }

    fun record(endpoint: Endpoint) {
        preferences.edit().putLong(DeviceHistory.key(endpoint), System.currentTimeMillis()).apply()
    }

    fun forget(endpoint: Endpoint, removeHistory: Boolean) {
        pin(endpoint)?.let { codes.remove(codeKey(endpoint, it)) }
        val edit = preferences.edit().remove(endpoint.key)
        if (removeHistory) {
            edit.remove(DeviceHistory.key(endpoint))
            if (lastEndpoint?.key == endpoint.key) edit.remove("host").remove("port")
        }
        edit.apply()
    }

    companion object {
        fun codeKey(endpoint: Endpoint, fingerprint: String) = "direct:${endpoint.key}:$fingerprint"
    }
}
