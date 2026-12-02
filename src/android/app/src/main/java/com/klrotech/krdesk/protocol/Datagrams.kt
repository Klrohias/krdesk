package com.klrotech.krdesk.protocol

import com.klrotech.krdesk.protocol.protobuf.Pointer
import java.nio.ByteBuffer

internal const val MAX_DATAGRAM = 1150

internal enum class DatagramKind(val id: Byte) {
    VIDEO(1), VIDEO_PARITY(2), AUDIO(3), POINTER(4);

    companion object {
        fun read(packet: ByteArray): DatagramKind? =
            if (packet.size in 1..MAX_DATAGRAM) entries.getOrNull(packet[0].toInt() - 1) else null
    }
}

internal data class AudioPacket(val sequence: Int, val pts: Long, val payload: ByteBuffer) {
    companion object {
        fun read(packet: ByteArray): AudioPacket? {
            if (packet.size !in 14..MAX_DATAGRAM || packet[0] != DatagramKind.AUDIO.id) return null
            val input = ByteBuffer.wrap(packet)
            input.get()
            val sequence = input.int
            val pts = input.long
            if (pts < 0) return null
            return AudioPacket(sequence, pts, input.slice().asReadOnlyBuffer())
        }
    }
}

internal data class RemotePointer(val sequence: Int, val x: Int, val y: Int) {
    fun protobuf(): Pointer = Pointer.newBuilder().setSequence(sequence).setX(x).setY(y).build()
    fun datagram(): ByteArray = ByteBuffer.allocate(9).put(DatagramKind.POINTER.id).putInt(sequence)
        .putShort(x.toShort()).putShort(y.toShort()).array()
}
