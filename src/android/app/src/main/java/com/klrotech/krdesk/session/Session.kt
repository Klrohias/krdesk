package com.klrotech.krdesk.session

import android.view.Surface
import com.klrotech.krdesk.files.FileTransferClient
import com.klrotech.krdesk.media.OpusOutput
import com.klrotech.krdesk.media.VideoConfig
import com.klrotech.krdesk.media.VideoPlayback
import com.klrotech.krdesk.media.supportedCodecs
import com.klrotech.krdesk.protocol.Control
import com.klrotech.krdesk.protocol.RemotePointer
import com.klrotech.krdesk.transport.SessionConnection
import com.klrotech.krdesk.transport.SessionConnector
import com.klrotech.krdesk.protocol.protobuf.Authentication
import com.klrotech.krdesk.protocol.protobuf.Clock
import com.klrotech.krdesk.protocol.protobuf.Codec
import com.klrotech.krdesk.protocol.protobuf.ControlType.*
import com.klrotech.krdesk.protocol.protobuf.Desktop
import com.klrotech.krdesk.protocol.protobuf.Empty
import com.klrotech.krdesk.protocol.protobuf.Hello
import com.klrotech.krdesk.protocol.protobuf.Input
import com.klrotech.krdesk.protocol.protobuf.Result
import com.klrotech.krdesk.protocol.protobuf.Service
import com.klrotech.krdesk.protocol.protobuf.Settings
import com.klrotech.krdesk.protocol.protobuf.Status
import com.klrotech.krdesk.protocol.protobuf.VideoConfig as VideoConfigMessage
import com.klrotech.krdesk.protocol.protobuf.Welcome
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

internal class AdmissionRejected(val result: Result) : Exception(when (result) {
    Result.RESULT_INVALID_CODE -> "验证码不正确。"
    Result.RESULT_THROTTLED -> "尝试次数过多，请稍后重试。"
    Result.RESULT_BUSY -> "远程设备已有连接。"
    Result.RESULT_UNAVAILABLE -> "远程桌面不可用。"
    Result.RESULT_UNSUPPORTED -> "两台设备未找到共同的视频编码。"
    else -> "远程设备拒绝了连接。"
})

internal class Session(
    private val connector: SessionConnector,
    private val code: String,
    private val initial: Quality,
    surface: Surface?,
    private val service: Service,
    private val verified: () -> Unit,
    private val connected: (Boolean, FileTransferClient?) -> Unit,
    private val status: (String) -> Unit,
    private val resolution: (Int, Int) -> Unit,
    private val audioError: () -> Unit,
) {
    private val stopped = AtomicBoolean()
    private val control = Channel<Sequence<Control>>(64)
    @Volatile private var connection: SessionConnection? = null
    @Volatile private var authenticated = false
    @Volatile private var textInput = false
    private val video = surface?.let {
        VideoPlayback(it,
            requestKeyframe = { send(Control(CONTROL_TYPE_KEYFRAME_REQUEST, Empty.getDefaultInstance())) },
            acknowledgeKeyframe = { send(Control(CONTROL_TYPE_KEYFRAME_ACK, it.reference())) },
        )
    }
    @Volatile var muted = false

    fun changeQuality(quality: Quality) {
        send(Control(CONTROL_TYPE_SETTINGS, quality.protobuf()))
    }

    fun button(point: RemotePointer, down: Boolean, button: Int, clicks: Int) {
        val event = Input.Button.newBuilder().setPointer(point.protobuf()).setButton(button).setDown(down).setClicks(clicks)
        sendInput(Input.newBuilder().setButton(event).build())
    }

    fun key(usage: Int, down: Boolean) {
        val event = Input.Key.newBuilder().setUsage(usage).setDown(down)
        sendInput(Input.newBuilder().setKey(event).build())
    }

    fun scroll(point: RemotePointer, dx: Int, dy: Int) {
        val event = Input.Scroll.newBuilder().setPointer(point.protobuf()).setDx(dx.coerceIn(-32768, 32767))
            .setDy(dy.coerceIn(-32768, 32767))
        sendInput(Input.newBuilder().setScroll(event).build())
    }

    fun commitText(text: String) {
        if (!textInput) return
        if (text.isEmpty()) return
        enqueue(committedTextChunks(text).map { part ->
            Control(CONTROL_TYPE_INPUT, Input.newBuilder().setText(part).build())
        })
    }

    fun releaseInput() { sendInput(Input.newBuilder().setReleaseAll(Empty.getDefaultInstance()).build()) }

    private fun sendInput(event: Input) {
        send(Control(CONTROL_TYPE_INPUT, event))
    }

    private fun send(message: Control) = enqueue(sequenceOf(message))

    private fun enqueue(messages: Sequence<Control>) {
        if (authenticated && !stopped.get() && !control.trySend(messages).isSuccess) stop()
    }

    fun move(point: RemotePointer) {
        if (authenticated && !stopped.get()) connection?.sendPointer(point)
    }

    fun stop() {
        if (stopped.compareAndSet(false, true)) {
            connection?.close()
        }
    }

    suspend fun run() = coroutineScope {
        if (stopped.get()) return@coroutineScope
        val link = connector.connect()
        connection = link
        try {
            if (stopped.get()) return@coroutineScope
            verified()
            val stream = link.control
            val hello = Hello.newBuilder().apply {
                if (service == Service.SERVICE_DESKTOP) {
                    addAllCodecs(supportedCodecs).setSettings(initial.protobuf()).addFeatures("xor8").addFeatures("text-input")
                } else {
                    setPrimaryService(service).addServices(service)
                }
            }.build()
            stream.write(Control(CONTROL_TYPE_HELLO, hello))
            val writer = launch(Dispatchers.IO) {
                for (batch in control) for (message in batch) stream.write(message)
            }
            var videoWorker: Job? = null
            var audioWorker: Job? = null
            val heartbeat = launch(Dispatchers.IO) {
                var sequence = 0
                while (isActive) {
                    delay(1000)
                    send(Control.ping(sequence++))
                }
            }
            try {
                var welcomed = false
                var files: FileTransferClient? = null
                var selectedCodec = Codec.CODEC_UNSPECIFIED
                while (isActive && !stopped.get()) {
                    val message = stream.read()
                    when (message.type) {
                        CONTROL_TYPE_WELCOME -> {
                            check(!welcomed && !authenticated)
                            val welcome = Welcome.parseFrom(message.body)
                            val primary = if (welcome.primaryService == Service.SERVICE_UNSPECIFIED) {
                                Service.SERVICE_DESKTOP
                            } else welcome.primaryService
                            check(primary == service) { "远程端不支持此服务。" }
                            if (service == Service.SERVICE_FILES) {
                                check(Service.SERVICE_FILES in welcome.servicesList) { "对方未启用文件共享。" }
                                files = FileTransferClient(link)
                            } else {
                                selectedCodec = welcome.codec
                                check(selectedCodec in supportedCodecs && welcome.desktop == Desktop.DESKTOP_AVAILABLE) { "远程桌面不可用。" }
                                checkNotNull(video).fec = "xor8" in welcome.featuresList
                                textInput = "text-input" in welcome.featuresList
                            }
                            welcomed = true
                            val authentication = (link.cloudAuthentication?.toBuilder() ?: Authentication.newBuilder())
                                .setCode(code).build()
                            control.send(sequenceOf(Control(CONTROL_TYPE_AUTHENTICATE, authentication)))
                        }
                        CONTROL_TYPE_AUTH_RESULT -> {
                            check(!authenticated)
                            val reply = message.reply()
                            if (reply.result != Result.RESULT_ACCEPTED) {
                                if (service == Service.SERVICE_FILES &&
                                    reply.result in listOf(Result.RESULT_UNSUPPORTED, Result.RESULT_UNAVAILABLE)) {
                                    error("文件共享不可用，请确认对方已更新 krdesk 并选择共享文件夹。")
                                }
                                throw AdmissionRejected(reply.result)
                            }
                            check(welcomed)
                            authenticated = true
                            if (video != null) {
                                check(reply.hasSettings())
                                link.enableMedia()
                                videoWorker = launch(Dispatchers.IO) { video.play(link) }
                                audioWorker = launch(Dispatchers.IO) { playAudio(link) }
                            }
                            connected(textInput, files)
                            status(if (video == null) "文件传输已连接" else "已连接，等待画面")
                        }
                        CONTROL_TYPE_SETTINGS_RESULT -> {
                            check(authenticated)
                            val reply = message.reply()
                            check(reply.hasSettings())
                            status(if (reply.result == Result.RESULT_ACCEPTED) "画质已更新" else "远程端未应用画质设置")
                        }
                        CONTROL_TYPE_VIDEO_CONFIG -> {
                            check(authenticated)
                            val current = VideoConfig.read(VideoConfigMessage.parseFrom(message.body))
                            val video = checkNotNull(video)
                            val previous = video.config
                            check(current.codec == selectedCodec && (previous == null ||
                                Integer.compareUnsigned(current.generation, previous.generation) > 0))
                            video.config = current
                            resolution(current.width, current.height)
                            val codec = if (current.codec == Codec.CODEC_H264) "H.264" else "HEVC"
                            status("${current.width} × ${current.height} · $codec")
                        }
                        CONTROL_TYPE_STATUS -> {
                            check(authenticated)
                            check(Status.parseFrom(message.body).desktop == Desktop.DESKTOP_AVAILABLE) { "远程桌面已不可用。" }
                        }
                        CONTROL_TYPE_PONG -> {
                            check(authenticated)
                            Clock.parseFrom(message.body)
                        }
                        CONTROL_TYPE_CLOSE -> {
                            Empty.parseFrom(message.body)
                            return@coroutineScope
                        }
                        else -> error("收到不支持的控制消息。")
                    }
                }
            } finally {
                writer.cancel()
                videoWorker?.cancel()
                audioWorker?.cancel()
                heartbeat.cancel()
            }
        } finally {
            stopped.set(true)
            control.cancel()
            link.close()
            connection = null
        }
    }

    private suspend fun playAudio(link: SessionConnection) {
        try {
            OpusOutput().use { output ->
                for (packet in link.audio) output.consume(packet, muted)
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            audioError()
        }
    }

}

private fun Quality.protobuf(): Settings = Settings.newBuilder().setBitrate(bitrate).setFps(fps).build()
