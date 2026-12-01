package com.krdesk.android

import java.io.ByteArrayInputStream
import java.io.DataInputStream
import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Test

class ProtocolTest {
    @Test fun pointerMatchesProtocolVector() {
        assertArrayEquals(byteArrayOf(4, 0, 0, 0, 4, -128, 0, -1, -1),
            RemotePointer(4, 32768, 65535).datagram())
    }

    @Test fun readsRecoveryAndConvertsNalPrefixes() {
        val nal = byteArrayOf(0, 0, 0, 2, 0x65, 0x42)
        val record = ByteBuffer.allocate(21 + nal.size).put(1).putInt(7).putInt(4)
            .putLong(3000).putInt(nal.size).put(nal).array()
        val frame = Frame.recovery(DataInputStream(ByteArrayInputStream(record)))
        assertEquals(7, frame.generation)
        assertEquals(4, frame.sequence)
        assertEquals(3000L, frame.pts)
        assertTrue(frame.key)
        assertArrayEquals(byteArrayOf(0, 0, 0, 1, 0x65, 0x42), annexB(frame.data))
    }

    @Test fun xorShardRecoversTruncatedFinalDataShard() {
        val receiver = Reassembly(true)
        val first = ByteArray(256) { it.toByte() }
        val last = ByteArray(11) { (it * 3).toByte() }
        val parity = first.copyOf()
        for (offset in last.indices) parity[offset] = (parity[offset].toInt() xor last[offset].toInt()).toByte()
        fun packet(kind: Byte, bytes: ByteArray) = ByteBuffer.allocate(26 + bytes.size)
            .put(kind).put(0).putInt(1).putInt(8).putLong(0).putInt(267).putShort(256).putShort(0).put(bytes).array()
        assertNull(receiver.receive(packet(1, first), 2, 10))
        assertNull(receiver.receive(packet(2, parity), 1, 11))
        val frame = requireNotNull(receiver.receive(packet(1, first), 1, 12))
        assertArrayEquals(first + last, frame.data)
    }
}
