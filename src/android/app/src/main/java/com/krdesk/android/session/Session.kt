package com.krdesk.android.session

import android.view.Surface
import com.krdesk.android.media.OpusOutput
import com.krdesk.android.media.VideoConfig
import com.krdesk.android.media.VideoPlayback
import com.krdesk.android.media.supportedCodecs
import com.krdesk.android.protocol.Control
import com.krdesk.android.protocol.RemotePointer
import com.krdesk.android.transport.SessionConnection
import com.krdesk.android.transport.SessionConnector
import com.krdesk.protocol.Authentication
import com.krdesk.protocol.Clock
import com.krdesk.protocol.Codec
import com.krdesk.protocol.ControlType.*
import com.krdesk.protocol.Desktop
import com.krdesk.protocol.Empty
import com.krdesk.protocol.Hello
import com.krdesk.protocol.Input
import com.krdesk.protocol.Result
import com.krdesk.protocol.Settings
import com.krdesk.protocol.Status
import com.krdesk.protocol.VideoConfig as VideoConfigMessage
import com.krdesk.protocol.Welcome
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

internal class Session(
    private val connector: SessionConnector,
    private val code: String,
    private val initial: Quality,
    surface: Surface,
    private val verified: () -> Unit,
    private val connected: (Boolean) -> Unit,
    private val status: (String) -> Unit,
    private val resolution: (Int, Int) -> Unit,
    private val audioError: () -> Unit,
) {
    private val stopped = AtomicBoolean()
    private val control = Channel<Sequence<Control>>(64)
    @Volatile private var connection: SessionConnection? = null
    @Volatile private var authenticated = false
    @Volatile private var textInput = false
    private val video = VideoPlayback(surface,
        requestKeyframe = { send(Control(CONTROL_TYPE_KEYFRAME_REQUEST, Empty.getDefaultInstance())) },
        acknowledgeKeyframe = { send(Control(CONTROL_TYPE_KEYFRAME_ACK, it.reference())) },
    )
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
            val hello = Hello.newBuilder().addAllCodecs(supportedCodecs).setSettings(initial.protobuf()).addFeatures("xor8").addFeatures("text-input").build()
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
                var selectedCodec = Codec.CODEC_UNSPECIFIED
                while (isActive && !stopped.get()) {
                    val message = stream.read()
                    when (message.type) {
                        CONTROL_TYPE_WELCOME -> {
                            check(!welcomed && !authenticated)
                            val welcome = Welcome.parseFrom(message.body)
                            selectedCodec = welcome.codec
                            check(selectedCodec in supportedCodecs && welcome.desktop == Desktop.DESKTOP_AVAILABLE) { "远程桌面不可用。" }
                            video.fec = "xor8" in welcome.featuresList
                            textInput = "text-input" in welcome.featuresList
                            welcomed = true
                            control.send(sequenceOf(Control(CONTROL_TYPE_AUTHENTICATE, Authentication.newBuilder().setCode(code).build())))
                        }
                        CONTROL_TYPE_AUTH_RESULT -> {
                            check(!authenticated)
                            val reply = message.reply()
                            check(reply.result == Result.RESULT_ACCEPTED) { resultText(reply.result) }
                            check(welcomed && reply.hasSettings())
                            link.enableMedia()
                            authenticated = true
                            videoWorker = launch(Dispatchers.IO) { video.play(link) }
                            audioWorker = launch(Dispatchers.IO) { playAudio(link) }
                            connected(textInput)
                            status("已连接，等待画面")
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

    private fun resultText(result: Result) = when (result) {
        Result.RESULT_INVALID_CODE -> "验证码不正确。"
        Result.RESULT_THROTTLED -> "尝试次数过多，请稍后重试。"
        Result.RESULT_BUSY -> "远程设备已有连接。"
        Result.RESULT_UNAVAILABLE -> "远程桌面不可用。"
        Result.RESULT_UNSUPPORTED -> "两台设备未找到共同的视频编码。"
        else -> "远程设备拒绝了连接。"
    }
}

private fun Quality.protobuf(): Settings = Settings.newBuilder().setBitrate(bitrate).setFps(fps).build()
