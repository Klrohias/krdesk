package com.klrotech.krdesk.protocol

import com.klrotech.krdesk.media.annexB
import com.klrotech.krdesk.session.committedTextChunks
import com.klrotech.krdesk.protocol.protobuf.Authentication
import com.klrotech.krdesk.protocol.protobuf.Codec
import com.klrotech.krdesk.protocol.protobuf.ControlType.*
import com.klrotech.krdesk.protocol.protobuf.Desktop
import com.klrotech.krdesk.protocol.protobuf.Empty
import com.klrotech.krdesk.protocol.protobuf.Hello
import com.klrotech.krdesk.protocol.protobuf.Input
import com.klrotech.krdesk.protocol.protobuf.Reply
import com.klrotech.krdesk.protocol.protobuf.Result
import com.klrotech.krdesk.protocol.protobuf.Settings
import com.klrotech.krdesk.protocol.protobuf.Welcome
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Test

class ProtocolTest {
    @Test fun protobufControlRecordsMatchProtocolVectors() {
        val settings = Settings.newBuilder().setBitrate(8_000_000).setFps(60).build()
        val pointer = RemotePointer(4, 32768, 65535).protobuf()
        val scroll = Input.newBuilder().setScroll(Input.Scroll.newBuilder().setPointer(pointer).setDx(-3).setDy(8)).build()
        val release = Input.newBuilder().setKey(Input.Key.newBuilder().setUsage(4).setDown(false)).build()
        val output = ByteArrayOutputStream()
        Control(CONTROL_TYPE_SETTINGS, settings).write(output)
        Control(CONTROL_TYPE_KEYFRAME_REQUEST, Empty.getDefaultInstance()).write(output)
        Control(CONTROL_TYPE_INPUT, scroll).write(output)
        Control(CONTROL_TYPE_INPUT, release).write(output)
        val expected = "05000000070880a4e803103c" + "0800000000" + "0a000000121a100a0a08041080800218ffff0310051810" +
            "0a000000060a0408041000"
        val bytes = output.toByteArray()
        assertArrayEquals(expected.chunked(2).map { it.toInt(16).toByte() }.toByteArray(), bytes)
        val input = DataInputStream(ByteArrayInputStream(bytes))
        assertEquals(settings, Settings.parseFrom(Control.read(input).body))
        assertEquals(CONTROL_TYPE_KEYFRAME_REQUEST, Control.read(input).type)
        assertEquals(scroll, Input.parseFrom(Control.read(input).body))
        val key = Input.parseFrom(Control.read(input).body).key
        assertTrue(key.hasDown())
        assertFalse(key.down)
        assertEquals(-1, input.read())
    }

    @Test fun protobufHandshakeMatchesProtocolVectors() {
        val settings = Settings.newBuilder().setBitrate(8_000_000).setFps(60).build()
        val hello = Hello.newBuilder().addCodecs(Codec.CODEC_H264).addCodecs(Codec.CODEC_HEVC)
            .setSettings(settings).addFeatures("xor8").build()
        val welcome = Welcome.newBuilder().setCodec(Codec.CODEC_H264).setDesktop(Desktop.DESKTOP_AVAILABLE)
            .addFeatures("xor8").build()
        val auth = Authentication.newBuilder().setCode("00112233").build()
        val accepted = Reply.newBuilder().setResult(Result.RESULT_ACCEPTED).setSettings(settings).build()
        val rejected = Reply.newBuilder().setResult(Result.RESULT_INVALID_CODE).build()
        val output = ByteArrayOutputStream()
        Control(CONTROL_TYPE_HELLO, hello).write(output)
        Control(CONTROL_TYPE_WELCOME, welcome).write(output)
        Control(CONTROL_TYPE_AUTHENTICATE, auth).write(output)
        Control(CONTROL_TYPE_AUTH_RESULT, accepted).write(output)
        Control(CONTROL_TYPE_AUTH_RESULT, rejected).write(output)
        val expected = "01000000130a02010212070880a4e803103c1a04786f7238" + "020000000a080110011a04786f7238" +
            "030000000a0a083030313132323333" + "040000000b080112070880a4e803103c" + "04000000020802"
        val bytes = output.toByteArray()
        assertArrayEquals(expected.chunked(2).map { it.toInt(16).toByte() }.toByteArray(), bytes)
        val input = DataInputStream(ByteArrayInputStream(bytes))
        assertEquals(hello, Hello.parseFrom(Control.read(input).body))
        assertEquals(welcome, Welcome.parseFrom(Control.read(input).body))
        assertEquals(auth, Authentication.parseFrom(Control.read(input).body))
        assertEquals(accepted, Control.read(input).reply())
        assertEquals(rejected, Control.read(input).reply())
        assertEquals(-1, input.read())
    }

    @Test fun committedTextRespectsUtf8RecordLimitAndKeepsSupplementaryCharacters() {
        val text = "中".repeat(299) + "🙂" + "文\n"
        val chunks = committedTextChunks(text).toList()
        assertEquals(listOf("中".repeat(299), "🙂文\n"), chunks)
        assertTrue(chunks.all { it.toByteArray().size <= 900 })
        val output = ByteArrayOutputStream()
        Control(CONTROL_TYPE_INPUT, Input.newBuilder().setText("中文🙂").build()).write(output)
        val record = Control.read(DataInputStream(ByteArrayInputStream(output.toByteArray())))
        assertEquals("中文🙂", Input.parseFrom(record.body).text)
    }

    @Test fun pointerMatchesProtocolVector() {
        assertArrayEquals(byteArrayOf(4, 0, 0, 0, 4, -128, 0, -1, -1),
            RemotePointer(4, 32768, 65535).datagram())
    }

    @Test fun audioPacketMatchesProtocolVectorAndRejectsOtherKinds() {
        val bytes = "03000000010000000000002710fcfffe".chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val packet = requireNotNull(AudioPacket.read(bytes))
        assertEquals(1, packet.sequence)
        assertEquals(10_000L, packet.pts)
        assertArrayEquals(byteArrayOf(0xfc.toByte(), 0xff.toByte(), 0xfe.toByte()),
            ByteArray(packet.payload.remaining()).also { packet.payload.get(it) })
        assertNull(AudioPacket.read(RemotePointer(4, 32768, 65535).datagram()))
        assertNull(AudioPacket.read(bytes.copyOf(13)))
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
