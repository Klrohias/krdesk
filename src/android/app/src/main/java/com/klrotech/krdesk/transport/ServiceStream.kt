package com.klrotech.krdesk.transport

import com.google.protobuf.MessageLite
import com.klrotech.krdesk.protocol.protobuf.Service
import com.klrotech.krdesk.protocol.protobuf.ServiceOpen
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import tech.kwik.core.QuicStream

/** Reliable application records on one QUIC stream, with independent FINs. */
internal class ServiceStream(private val stream: QuicStream) {
    val input = DataInputStream(stream.inputStream)
    val output = DataOutputStream(stream.outputStream)

    fun open(service: Service) {
        output.write(PREFACE)
        send(ServiceOpen.newBuilder().setService(service).build())
    }

    fun send(message: MessageLite) {
        val bytes = message.toByteArray()
        check(bytes.size <= CHUNK_SIZE)
        output.writeInt(bytes.size)
        output.write(bytes)
    }

    fun receive(): ByteArray {
        val size = input.readInt()
        if (size !in 0..CHUNK_SIZE) throw IOException("远程端返回了无效的消息长度。")
        return ByteArray(size).also(input::readFully)
    }

    fun finishWriting() = output.close()

    fun expectEnd() {
        if (input.read() != -1) throw IOException("远程端发送了多余的数据。")
    }

    fun abort() {
        stream.abortReading(1)
        stream.resetStream(1)
    }

    companion object {
        const val CHUNK_SIZE = 64 * 1024
        private val PREFACE = "KRS1".toByteArray(Charsets.US_ASCII)
    }
}
