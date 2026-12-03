package com.klrotech.krdesk.viewer

import android.content.Context
import android.view.Surface
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.klrotech.krdesk.cloud.CloudConnection
import com.klrotech.krdesk.cloud.CloudDevice
import com.klrotech.krdesk.device.DeviceHistory
import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.input.InputMode
import com.klrotech.krdesk.media.supportedCodecs
import com.klrotech.krdesk.protocol.RemotePointer
import com.klrotech.krdesk.session.Quality
import com.klrotech.krdesk.session.Session
import com.klrotech.krdesk.transport.directQuicSession
import com.klrotech.krdesk.transport.discover
import java.net.SocketTimeoutException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal data class TrustPrompt(val endpoint: Endpoint, val fingerprint: String)

internal class ViewerModel(context: Context, private val scope: CoroutineScope) {
    private val preferences = context.getSharedPreferences("viewer", Context.MODE_PRIVATE)
    private var task: Job? = null
    private var session: Session? = null
    private var request: Request? = null
    private var cloudRequest: Pair<CloudConnection, CloudDevice>? = null
    private var sequence = 0
    private var revision = 0
    private data class Request(val endpoint: Endpoint, val code: String, val quality: Quality, val fingerprint: String?)

    var host by mutableStateOf(preferences.getString("host", "").orEmpty())
    var port by mutableStateOf(preferences.getString("port", "47321").orEmpty())
    var code by mutableStateOf("")
    var quality by mutableStateOf(Quality())
    var active by mutableStateOf(false)
        private set
    var discovering by mutableStateOf(false)
        private set
    var error by mutableStateOf("")
        private set
    var status by mutableStateOf("")
        private set
    var supportsTextInput by mutableStateOf(false)
        private set
    var dimensions by mutableStateOf<Pair<Int, Int>?>(null)
        private set
    var pendingTrust by mutableStateOf<TrustPrompt?>(null)
        private set
    var muted by mutableStateOf(false)
        private set
    var inputMode by mutableStateOf(
        InputMode.entries.firstOrNull { it.name == preferences.getString("inputMode", null) } ?: InputMode.TOUCH,
    )
        private set
    var hasAudioError by mutableStateOf(false)
        private set
    var devices by mutableStateOf(DeviceHistory.read(preferences.all))
        private set
    private var trustRevision by mutableIntStateOf(0)
    val remembered: Boolean
        get() = trustRevision.let { endpoint()?.let { savedPin(it) } != null }

    fun connect() {
        if (active || discovering || pendingTrust != null) return
        error = ""
        val endpoint = endpoint() ?: return report("请输入有效的 IP 地址或主机名，以及 UDP 端口。")
        if (code.toByteArray(Charsets.UTF_8).size !in 1..64) return report("请输入对方提供的有效验证码。")
        if (supportedCodecs.isEmpty()) return report("此设备没有可用的 H.264 或 HEVC 解码器。")
        val pin = savedPin(endpoint)
        request = Request(endpoint, code, quality, pin)
        code = ""
        if (pin != null) {
            openViewer()
        } else {
            discovering = true
            val current = ++revision
            task = scope.launch {
                try {
                    val pin = withContext(Dispatchers.IO) { discover(endpoint) }
                    if (revision == current) pendingTrust = TrustPrompt(endpoint, pin)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    if (revision == current) {
                        request = null
                        report(connectionError(failure))
                    }
                } finally {
                    if (revision == current) discovering = false
                }
            }
        }
    }

    fun confirmTrust() {
        val prompt = pendingTrust ?: return
        request = request?.copy(fingerprint = prompt.fingerprint) ?: return
        pendingTrust = null
        openViewer()
    }

    fun forget() {
        if (active || discovering || pendingTrust != null) return
        endpoint()?.let { preferences.edit().remove(it.key).apply() }
        trustRevision++
        error = ""
    }

    fun selectDevice(device: Endpoint) {
        if (active || discovering || pendingTrust != null) return
        host = device.host
        port = device.port.toString()
        code = ""
        error = ""
    }

    fun deleteDevice(device: Endpoint) {
        val savedEndpoint = Endpoint.parse(preferences.getString("host", "").orEmpty(),
            preferences.getString("port", "").orEmpty())
        val edit = preferences.edit().remove(DeviceHistory.key(device)).remove(device.key)
        if (savedEndpoint?.key == device.key) edit.remove("host").remove("port")
        edit.apply()
        devices = DeviceHistory.read(preferences.all)
        trustRevision++
    }

    fun connectCloud(connection: CloudConnection, device: CloudDevice) {
        if (active || discovering || pendingTrust != null) return
        error = ""
        if (supportedCodecs.isEmpty()) return report("此设备没有可用的 H.264 或 HEVC 解码器。")
        cloudRequest = connection to device
        status = "正在建立 P2P 连接…"
        active = true
    }

    fun updateCloud(connection: CloudConnection?) {
        if (cloudRequest?.first?.let { it != connection } == true) disconnect()
    }

    fun attach(surface: Surface) {
        if (!active || session != null) return
        val requested = request
        val cloud = cloudRequest
        val pin = requested?.fingerprint
        val connector = if (cloud != null) cloud.first.connector(cloud.second.id)
            else if (requested != null && pin != null) directQuicSession(requested.endpoint, pin)
            else return
        val current = ++revision
        val remote = Session(connector, requested?.code.orEmpty(), requested?.quality ?: quality, surface,
            verified = {
                scope.launch {
                    if (revision == current && requested != null && pin != null) {
                        preferences.edit().putString(requested.endpoint.key, pin)
                            .putString("host", requested.endpoint.host).putString("port", requested.endpoint.port.toString()).apply()
                        trustRevision++
                    }
                }
            },
            connected = { textInput ->
                scope.launch {
                    if (revision == current) {
                        supportsTextInput = textInput
                        if (requested != null) {
                            preferences.edit().putLong(DeviceHistory.key(requested.endpoint), System.currentTimeMillis()).apply()
                            devices = DeviceHistory.read(preferences.all)
                        }
                    }
                }
            },
            status = { value -> scope.launch { if (revision == current) status = value } },
            resolution = { width, height -> scope.launch { if (revision == current) dimensions = width to height } },
            audioError = { scope.launch { if (revision == current) hasAudioError = true } },
        )
        remote.muted = muted
        session = remote
        task = scope.launch {
            try {
                withContext(Dispatchers.IO) { remote.run() }
                if (revision == current) report("远程会话已结束。")
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                if (revision == current) report(connectionError(failure))
            } finally {
                if (revision == current) disconnect()
            }
        }
    }

    fun disconnect() {
        revision++
        task?.cancel()
        task = null
        session?.let { remote -> scope.launch(Dispatchers.IO) { remote.stop() } }
        session = null
        request = null
        cloudRequest = null
        pendingTrust = null
        discovering = false
        active = false
        dimensions = null
        supportsTextInput = false
        hasAudioError = false
    }

    fun applyQuality() { session?.changeQuality(quality) }
    fun toggleMute() { muted = !muted; session?.muted = muted }
    fun chooseInputMode(mode: InputMode) {
        if (inputMode == mode) return
        releaseInput()
        inputMode = mode
        preferences.edit().putString("inputMode", mode.name).apply()
    }

    fun point(x: Float, y: Float): RemotePointer =
        RemotePointer(sequence++, (x.coerceIn(0f, 1f) * 65535).toInt(), (y.coerceIn(0f, 1f) * 65535).toInt())

    fun move(point: RemotePointer) { session?.move(point) }
    fun button(point: RemotePointer, down: Boolean, button: Int = 0, clicks: Int = 1) {
        session?.button(point, down, button, clicks)
    }

    fun key(usage: Int, down: Boolean) { session?.key(usage, down) }
    fun tapKey(usage: Int) { key(usage, true); key(usage, false) }
    fun commitText(text: String) { session?.commitText(text) }

    fun keyStroke(usage: Int, modifiers: List<Int>) {
        modifiers.forEach { key(it, true) }
        tapKey(usage)
        modifiers.asReversed().forEach { key(it, false) }
    }
    fun scroll(point: RemotePointer, dx: Int, dy: Int) { session?.scroll(point, dx, dy) }
    fun releaseInput() { session?.releaseInput() }

    private fun openViewer() {
        status = "正在验证设备…"
        active = true
    }

    private fun endpoint(): Endpoint? = Endpoint.parse(host, port)

    private fun savedPin(endpoint: Endpoint): String? = preferences.getString(endpoint.key, null)
    private fun report(message: String) { error = message }
    private fun connectionError(failure: Throwable): String {
        val cause = generateSequence(failure) { it.cause }.last()
        return when (cause) {
            is SocketTimeoutException -> "连接超时，请检查地址和远程端的 UDP 端口。"
            is java.net.UnknownHostException -> "无法解析远程地址。"
            is java.io.EOFException -> "远程端已关闭连接。"
            else -> failure.localizedMessage ?: "连接失败。"
        }
    }
}
