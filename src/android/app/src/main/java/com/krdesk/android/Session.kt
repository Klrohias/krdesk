package com.krdesk.android

import android.os.SystemClock
import android.view.Surface
import java.io.DataInputStream
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import org.json.JSONArray
import org.json.JSONObject
import tech.kwik.core.QuicClientConnection

internal class Session(
    private val endpoint: Endpoint,
    private val fingerprint: String,
    private val code: String,
    private val initial: Quality,
    private val surface: Surface,
    private val verified: () -> Unit,
    private val connected: () -> Unit,
    private val status: (String) -> Unit,
    private val resolution: (Int, Int) -> Unit,
    private val audioError: () -> Unit,
) {
    private val stopped = AtomicBoolean()
    private val video = Channel<ByteArray>(256, BufferOverflow.DROP_OLDEST)
    private val audio = Channel<ByteArray>(16, BufferOverflow.DROP_OLDEST)
    private val recovery = Channel<Frame>(2, BufferOverflow.DROP_OLDEST)
    private val control = Channel<Control>(64)
    @Volatile private var connection: QuicClientConnection? = null
    @Volatile private var authenticated = false
    @Volatile private var config: VideoConfig? = null
    @Volatile private var xor = false
    @Volatile var muted = false

    fun send(message: Control) {
        if (authenticated && !stopped.get() && !control.trySend(message).isSuccess) stop()
    }

    fun move(point: RemotePointer) {
        if (authenticated && !stopped.get()) runCatching { connection?.sendDatagram(point.datagram()) }
    }

    fun stop() {
        if (stopped.compareAndSet(false, true)) {
            connection?.close()
        }
    }

    suspend fun run() = coroutineScope {
        val check = FingerprintCheck(fingerprint)
        val link = quic(endpoint, check)
        connection = link
        val datagrams = ThreadPoolExecutor(1, 1, 0, TimeUnit.MILLISECONDS, ArrayBlockingQueue(256),
            Executors.defaultThreadFactory(), ThreadPoolExecutor.DiscardOldestPolicy())
        try {
            if (stopped.get()) return@coroutineScope
            link.setDatagramHandler({ packet ->
                if (authenticated) when (packet.firstOrNull()?.toInt()) {
                    1, 2 -> video.trySend(packet)
                    3 -> audio.trySend(packet)
                }
            }, datagrams)
            link.setPeerInitiatedStreamCallback { stream ->
                if (!stream.isUnidirectional) stream.abortReading(1)
                else launch(Dispatchers.IO) {
                    try {
                        recovery.trySend(runInterruptible { Frame.recovery(DataInputStream(stream.inputStream)) })
                    } catch (_: java.io.IOException) {
                        stream.abortReading(1)
                    } catch (_: IllegalArgumentException) {
                        stream.abortReading(1)
                    }
                }
            }
            try {
                runInterruptible { link.connect() }
            } catch (failure: java.io.IOException) {
                if (check.seen != null && check.seen != fingerprint) error("设备指纹已变更。请核实后忘记设备，再重新连接。")
                throw failure
            }
            check(check.seen == fingerprint && link.isDatagramExtensionEnabled) { "无法验证设备或远程端不支持 QUIC DATAGRAM。" }
            verified()
            val stream = link.createStream(true)
            val writer = launch(Dispatchers.IO) {
                val output = stream.outputStream
                output.write(ALPN.toByteArray(Charsets.US_ASCII))
                Control(1, JSONObject().put("codecs", JSONArray(supportedCodecs))
                    .put("settings", initial.json()).put("features", JSONArray(listOf("xor8")))).write(output)
                for (message in control) message.write(output)
            }
            val videoWorker = launch(Dispatchers.IO) { playVideo() }
            val audioWorker = launch(Dispatchers.IO) { playAudio() }
            val heartbeat = launch(Dispatchers.IO) {
                var sequence = 0
                while (isActive) {
                    delay(1000)
                    send(Control(12, JSONObject().put("sequence", Integer.toUnsignedLong(sequence++))))
                }
            }
            try {
                val input = DataInputStream(stream.inputStream)
                var welcomed = false
                var selectedCodec = ""
                while (isActive && !stopped.get()) {
                    val message = runInterruptible { Control.read(input) }
                    val body = message.body
                    when (message.type) {
                        2 -> {
                            check(!welcomed && !authenticated)
                            selectedCodec = body.getString("codec")
                            check(selectedCodec in supportedCodecs && body.getString("desktop") == "available") { "远程桌面不可用。" }
                            val features = body.optJSONArray("features")
                            xor = features != null && (0 until features.length()).any { features.optString(it) == "xor8" }
                            welcomed = true
                            control.send(Control(3, JSONObject().put("code", code)))
                        }
                        4 -> {
                            check(!authenticated)
                            val result = body.getString("result")
                            check(result == "accepted") { resultText(result) }
                            check(welcomed)
                            authenticated = true
                            connected()
                            status("已连接，等待画面")
                        }
                        6 -> {
                            check(authenticated)
                            status(if (body.getString("result") == "accepted") "画质已更新" else "远程端未应用画质设置")
                        }
                        7 -> {
                            check(authenticated)
                            val current = VideoConfig.read(body)
                            val previous = config
                            check(current.codec == selectedCodec && (previous == null ||
                                Integer.compareUnsigned(current.generation, previous.generation) > 0))
                            config = current
                            resolution(current.width, current.height)
                            status("${current.width} × ${current.height} · ${current.codec.uppercase()}")
                        }
                        11 -> {
                            check(authenticated)
                            check(body.getString("desktop") == "available") { "远程桌面已不可用。" }
                        }
                        13 -> check(authenticated)
                        14 -> return@coroutineScope
                        else -> error("收到不支持的控制消息。")
                    }
                }
            } finally {
                writer.cancel()
                videoWorker.cancel()
                audioWorker.cancel()
                heartbeat.cancel()
            }
        } finally {
            stopped.set(true)
            link.close()
            datagrams.shutdownNow()
        }
    }

    private suspend fun playVideo() {
        var decoder: VideoDecoder? = null
        var current: VideoConfig? = null
        var fragments = Reassembly(false)
        var expected: Int? = null
        var waiting: Frame? = null
        var pendingKeyframe: Frame? = null
        var decodingKeyframe: Frame? = null
        var decodeStarted = 0L
        var lastRequest = 0L
        var pendingSince = 0L
        val ready = HashMap<Int, Frame>()
        fun request(now: Long) {
            ready.clear()
            expected = null
            pendingSince = 0
            if (now - lastRequest >= 200) {
                send(Control(8))
                lastRequest = now
            }
        }
        try {
            while (!stopped.get()) {
                val now = SystemClock.elapsedRealtime()
                val latest = config
                if (latest != current && latest != null) {
                    decoder?.close()
                    decoder = null
                    decoder = VideoDecoder(latest, surface)
                    current = latest
                    fragments = Reassembly(xor)
                    ready.clear()
                    expected = null
                    decodingKeyframe = null
                    pendingKeyframe = null
                    pendingSince = 0
                }
                repeat(4) {
                    val frame = recovery.tryReceive().getOrNull() ?: return@repeat
                    val sequence = expected
                    if (current == null || Integer.compareUnsigned(frame.generation, current.generation) > 0) {
                        waiting = frame
                    } else if (frame.generation == current.generation && (sequence == null || frame.sequence - sequence >= 0)) {
                        pendingKeyframe = frame
                    }
                }
                waiting?.let { frame ->
                    if (frame.generation == current?.generation) {
                        pendingKeyframe = frame
                        waiting = null
                    }
                }
                decoder?.drain { pts ->
                    val key = decodingKeyframe
                    if (key != null && pts == key.pts) {
                        decodingKeyframe = null
                        expected = key.sequence + 1
                        send(Control(9, key.reference()))
                    }
                }
                if (decodingKeyframe != null && now - decodeStarted >= 700) {
                    val latestConfig = checkNotNull(current)
                    decoder?.close()
                    decoder = null
                    decoder = VideoDecoder(latestConfig, surface)
                    decodingKeyframe = null
                    request(now)
                }
                pendingKeyframe?.let { frame ->
                    if (decodingKeyframe == null && decoder?.queue(frame) == true) {
                        pendingKeyframe = null
                        decodingKeyframe = frame
                        decodeStarted = now
                        expected = null
                        ready.clear()
                        pendingSince = 0
                    }
                }
                repeat(96) {
                    val packet = video.tryReceive().getOrNull() ?: return@repeat
                    val epoch = current?.generation ?: return@repeat
                    val sequence = expected ?: return@repeat
                    val frame = fragments.receive(packet, epoch, now) ?: return@repeat
                    val distance = frame.sequence - sequence
                    if (distance > 8) request(now)
                    else if (distance >= 0) ready.putIfAbsent(frame.sequence, frame)
                }
                val sequence = expected
                if (sequence != null && ready.isNotEmpty()) {
                    val frame = ready[sequence]
                    if (frame != null && decoder?.queue(frame) == true) {
                        ready.remove(sequence)
                        expected = sequence + 1
                        pendingSince = 0
                    } else if (pendingSince == 0L) pendingSince = now
                    else if (now - pendingSince >= 55) request(now)
                }
                delay(3)
            }
        } finally {
            decoder?.close()
        }
    }

    private suspend fun playAudio() {
        try {
            OpusOutput().use { output ->
                for (packet in audio) output.consume(packet, muted)
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            audioError()
        }
    }

    private fun resultText(result: String) = when (result) {
        "invalidCode" -> "验证码不正确。"
        "throttled" -> "尝试次数过多，请稍后重试。"
        "busy" -> "远程设备已有连接。"
        "unavailable" -> "远程桌面不可用。"
        "unsupported" -> "两台设备未找到共同的视频编码。"
        else -> "远程设备拒绝了连接。"
    }
}
