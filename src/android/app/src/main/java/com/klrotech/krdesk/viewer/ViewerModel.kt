package com.klrotech.krdesk.viewer

import android.view.Surface
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.klrotech.krdesk.cloud.CloudConnection
import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.device.RemoteTarget
import com.klrotech.krdesk.files.FileTransferClient
import com.klrotech.krdesk.input.InputMode
import com.klrotech.krdesk.media.supportedCodecs
import com.klrotech.krdesk.protocol.RemotePointer
import com.klrotech.krdesk.protocol.protobuf.Result
import com.klrotech.krdesk.protocol.protobuf.Service
import com.klrotech.krdesk.session.AdmissionRejected
import com.klrotech.krdesk.session.Quality
import com.klrotech.krdesk.session.Session
import com.klrotech.krdesk.transport.SessionConnector
import com.klrotech.krdesk.transport.directQuicSession
import com.klrotech.krdesk.transport.discover
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal class ViewerModel(
    private val preferences: ViewerPreferences,
    private val scope: CoroutineScope,
    private val target: RemoteTarget,
    private val cloud: CloudConnection?,
    initialQuality: Quality,
    val service: Service = Service.SERVICE_DESKTOP,
) {
    private data class Connection(val connector: SessionConnector, val codeKey: String?, val fingerprint: String? = null)
    private data class AccessCode(val value: String, val remember: Boolean = false, val saved: Boolean = false)
    data class CodePrompt(val target: String, val error: String? = null)

    private var task: Job? = null
    private var session: Session? = null
    private var connection: Connection? = null
    private var accessCode: AccessCode? = null
    private var surface: Surface? = null
    private var sequence = 0

    var fileTransfer by mutableStateOf<FileTransferClient?>(null)
        private set
    var quality by mutableStateOf(initialQuality)
    var finished by mutableStateOf(false)
        private set
    var connected by mutableStateOf(false)
        private set
    var error by mutableStateOf<String?>(null)
        private set
    var status by mutableStateOf("正在准备连接…")
        private set
    var supportsTextInput by mutableStateOf(false)
        private set
    var dimensions by mutableStateOf<Pair<Int, Int>?>(null)
        private set
    var pendingTrust by mutableStateOf<String?>(null)
        private set
    var codePrompt by mutableStateOf<CodePrompt?>(null)
        private set
    var muted by mutableStateOf(false)
        private set
    var inputMode by mutableStateOf(
        InputMode.entries.firstOrNull { it.name == preferences.inputMode } ?: InputMode.TOUCH,
    )
        private set
    var hasAudioError by mutableStateOf(false)
        private set

    val label: String get() = when (target) {
        is RemoteTarget.Direct -> target.endpoint.label
        is RemoteTarget.DeviceId -> target.number
        is RemoteTarget.AccountDevice -> "同账号设备"
    }

    fun start() {
        if (service == Service.SERVICE_DESKTOP && supportedCodecs.isEmpty()) return finish("此设备没有可用的 H.264 或 HEVC 解码器。")
        when (target) {
            is RemoteTarget.Direct -> {
                val endpoint = target.endpoint
                val fingerprint = preferences.pin(endpoint)
                if (fingerprint != null) {
                    prepareDirect(endpoint, fingerprint)
                } else {
                    status = "正在读取设备指纹…"
                    task = scope.launch {
                        try {
                            pendingTrust = withContext(Dispatchers.IO) { discover(endpoint) }
                            status = "等待确认设备…"
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (failure: Exception) {
                            finish(connectionError(failure))
                        }
                    }
                }
            }
            is RemoteTarget.DeviceId -> {
                val cloud = cloud ?: return finish("请先登录支持直连的云平台。")
                prepare(Connection(cloud.connector(target), "assistance:" + cloud.endpoint + ":" + target.number))
            }
            is RemoteTarget.AccountDevice -> {
                val cloud = cloud ?: return finish("请先登录支持直连的云平台。")
                prepare(Connection(cloud.connector(target), codeKey = null))
            }
        }
    }

    fun updateCloud(connection: CloudConnection?) {
        if (target !is RemoteTarget.Direct && cloud != connection) disconnect()
    }

    fun confirmTrust() {
        val fingerprint = pendingTrust ?: return
        val direct = target as? RemoteTarget.Direct ?: return
        pendingTrust = null
        prepareDirect(direct.endpoint, fingerprint)
    }

    private fun prepareDirect(endpoint: Endpoint, fingerprint: String) {
        prepare(Connection(directQuicSession(endpoint, fingerprint), ViewerPreferences.codeKey(endpoint, fingerprint), fingerprint))
    }

    private fun prepare(connection: Connection) {
        this.connection = connection
        val key = connection.codeKey
        if (key == null) {
            begin(AccessCode(""))
            return
        }
        task = scope.launch {
            val saved = withContext(Dispatchers.IO) { runCatching { preferences.codes.read(key) }.getOrNull() }
            if (saved == null) askForCode() else begin(AccessCode(saved, saved = true))
        }
    }

    private fun askForCode(error: String? = null) {
        status = "等待输入访问验证码…"
        codePrompt = CodePrompt(label, error)
    }

    fun submitCode(code: String, remember: Boolean) {
        if (codePrompt == null || code.toByteArray(Charsets.UTF_8).size !in 1..64) return
        codePrompt = null
        begin(AccessCode(code, remember))
    }

    private fun begin(code: AccessCode) {
        accessCode = code
        status = if (target is RemoteTarget.Direct) "正在连接远程设备…" else "正在建立 P2P 连接…"
        startSession()
    }

    fun attach(surface: Surface) {
        this.surface = surface
        startSession()
    }

    fun detach(surface: Surface) {
        if (this.surface !== surface) return
        this.surface = null
        disconnect()
    }

    private fun startSession() {
        if (service == Service.SERVICE_DESKTOP && surface == null) return
        val connection = connection ?: return
        val code = accessCode ?: return
        if (finished || session != null) return
        accessCode = null
        val direct = target as? RemoteTarget.Direct
        val remote = Session(connection.connector, code.value, quality, surface, service,
            verified = {
                scope.launch {
                    val pin = connection.fingerprint
                    if (!finished && direct != null && pin != null) preferences.verified(direct.endpoint, pin)
                }
            },
            connected = { textInput, files ->
                scope.launch {
                    if (!finished) {
                        fileTransfer = files
                        connected = true
                        supportsTextInput = textInput
                        if (direct != null) preferences.record(direct.endpoint)
                        if (code.remember && connection.codeKey != null) {
                            withContext(Dispatchers.IO) { runCatching { preferences.codes.save(connection.codeKey, code.value) } }
                        }
                    }
                }
            },
            status = { value -> scope.launch { if (!finished) status = value } },
            resolution = { width, height -> scope.launch { if (!finished) dimensions = width to height } },
            audioError = { scope.launch { if (!finished) hasAudioError = true } },
        )
        remote.muted = muted
        session = remote
        task = scope.launch {
            try {
                withContext(Dispatchers.IO) { remote.run() }
                finish()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                if (failure is AdmissionRejected && failure.result == Result.RESULT_INVALID_CODE && connection.codeKey != null) {
                    session = null
                    if (code.saved) withContext(Dispatchers.IO) { runCatching { preferences.codes.remove(connection.codeKey) } }
                    askForCode(failure.message)
                } else {
                    finish(connectionError(failure))
                }
            }
        }
    }

    fun disconnect() = finish()

    private fun finish(message: String? = null) {
        if (finished) return
        finished = true
        error = message
        task?.cancel()
        task = null
        session = null
        connection = null
        pendingTrust = null
        codePrompt = null
        accessCode = null
        fileTransfer = null
        connected = false
        dimensions = null
        supportsTextInput = false
    }

    fun applyQuality() { session?.changeQuality(quality) }
    fun toggleMute() { muted = !muted; session?.muted = muted }
    fun chooseInputMode(mode: InputMode) {
        if (inputMode == mode) return
        releaseInput()
        inputMode = mode
        preferences.inputMode = mode.name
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

    private fun connectionError(failure: Throwable): String {
        val cause = generateSequence(failure) { it.cause }.last()
        return when (cause) {
            is SocketTimeoutException -> "连接超时，请检查网络和远程设备的接入设置。"
            is UnknownHostException -> "无法解析远程地址。"
            is java.io.EOFException -> "远程端已关闭连接。"
            else -> failure.localizedMessage ?: "连接失败。"
        }
    }
}
