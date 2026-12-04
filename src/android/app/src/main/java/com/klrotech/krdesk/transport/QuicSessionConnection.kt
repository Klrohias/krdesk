package com.klrotech.krdesk.transport

import com.klrotech.krdesk.device.Endpoint
import com.klrotech.krdesk.protocol.ALPN
import com.klrotech.krdesk.protocol.AudioPacket
import com.klrotech.krdesk.protocol.Control
import com.klrotech.krdesk.protocol.DatagramKind
import com.klrotech.krdesk.protocol.Frame
import com.klrotech.krdesk.protocol.RemotePointer
import com.klrotech.krdesk.protocol.protobuf.Authentication
import com.klrotech.krdesk.protocol.protobuf.Service
import java.net.DatagramSocket
import java.io.DataInputStream
import java.io.IOException
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import tech.kwik.core.QuicClientConnection
import tech.kwik.core.QuicStream

internal fun directQuicSession(endpoint: Endpoint, fingerprint: String) = SessionConnector {
    openQuicSession(endpoint, fingerprint)
}

internal suspend fun openQuicSession(
    endpoint: Endpoint,
    fingerprint: String,
    socket: DatagramSocket? = null,
    authentication: Authentication? = null,
): SessionConnection {
    val check = FingerprintCheck(fingerprint)
    val link = quic(endpoint, check, socket)
    val connection = QuicSessionConnection(link, authentication)
    try {
        connection.registerCallbacks()
        runInterruptible { link.connect() }
        check(check.seen == fingerprint && link.isDatagramExtensionEnabled) {
            "无法验证设备或远程端不支持 QUIC DATAGRAM。"
        }
        connection.openControl()
        return connection
    } catch (failure: Throwable) {
        connection.close()
        if (failure is IOException && check.seen != null && check.seen != fingerprint) {
            throw IOException("设备指纹已变更。请核实后忘记设备，再重新连接。")
        }
        throw failure
    }
}

private class QuicSessionConnection(
    private val link: QuicClientConnection,
    override val cloudAuthentication: Authentication?,
) : SessionConnection {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val datagramExecutor = ThreadPoolExecutor(1, 1, 0, TimeUnit.MILLISECONDS, ArrayBlockingQueue(256),
        Executors.defaultThreadFactory(), ThreadPoolExecutor.DiscardOldestPolicy())
    private val closed = AtomicBoolean()
    private val videoPackets = Channel<ByteArray>(256, BufferOverflow.DROP_OLDEST)
    private val audioPackets = Channel<AudioPacket>(16, BufferOverflow.DROP_OLDEST)
    private val recoveryFrames = Channel<Frame>(2, BufferOverflow.DROP_OLDEST)
    @Volatile private var mediaEnabled = false

    override lateinit var control: ControlChannel
        private set
    override val video: ReceiveChannel<ByteArray> get() = videoPackets
    override val audio: ReceiveChannel<AudioPacket> get() = audioPackets
    override val recovery: ReceiveChannel<Frame> get() = recoveryFrames

    fun registerCallbacks() {
        link.setDatagramHandler(::routeDatagram, datagramExecutor)
        link.setPeerInitiatedStreamCallback { stream ->
            if (!stream.isUnidirectional) stream.abortReading(1)
            else scope.launch {
                try {
                    recoveryFrames.trySend(runInterruptible { Frame.recovery(DataInputStream(stream.inputStream)) })
                } catch (_: IOException) {
                    stream.abortReading(1)
                } catch (_: IllegalArgumentException) {
                    stream.abortReading(1)
                }
            }
        }
    }

    suspend fun openControl() = runInterruptible {
        val stream = link.createStream(true)
        stream.outputStream.write(ALPN.toByteArray(Charsets.US_ASCII))
        control = QuicControlChannel(stream)
    }

    override fun openService(service: Service): ServiceStream {
        val stream = ServiceStream(link.createStream(true))
        try {
            stream.open(service)
            return stream
        } catch (failure: Throwable) {
            stream.abort()
            throw failure
        }
    }

    override fun enableMedia() { mediaEnabled = true }

    override fun sendPointer(point: RemotePointer) {
        if (mediaEnabled && !closed.get()) runCatching { link.sendDatagram(point.datagram()) }
    }

    private fun routeDatagram(packet: ByteArray) {
        if (!mediaEnabled) return
        when (DatagramKind.read(packet)) {
            DatagramKind.VIDEO, DatagramKind.VIDEO_PARITY -> videoPackets.trySend(packet)
            DatagramKind.AUDIO -> AudioPacket.read(packet)?.let { audioPackets.trySend(it) }
            else -> Unit
        }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        try { link.close() }
        finally {
            scope.cancel()
            datagramExecutor.shutdownNow()
            videoPackets.cancel()
            audioPackets.cancel()
            recoveryFrames.cancel()
        }
    }
}

private class QuicControlChannel(stream: QuicStream) : ControlChannel {
    private val input = DataInputStream(stream.inputStream)
    private val output = stream.outputStream

    override suspend fun read(): Control = runInterruptible { Control.read(input) }
    override suspend fun write(message: Control) = runInterruptible { message.write(output) }
}
