package com.klrotech.krdesk.protocol

import com.google.protobuf.MessageLite
import com.klrotech.krdesk.protocol.protobuf.Clock
import com.klrotech.krdesk.protocol.protobuf.ControlType
import com.klrotech.krdesk.protocol.protobuf.Reply
import com.klrotech.krdesk.protocol.protobuf.Result
import java.io.DataInputStream
import java.io.OutputStream
import java.nio.ByteBuffer

internal const val ALPN = "krdesk/1"

internal class Control private constructor(val type: ControlType, val body: ByteArray) {
    constructor(type: ControlType, body: MessageLite) : this(type, body.toByteArray())

    fun write(output: OutputStream) {
        require(body.size <= 65_536)
        output.write(ByteBuffer.allocate(5 + body.size).put(type.number.toByte()).putInt(body.size).put(body).array())
        output.flush()
    }

    fun reply(): Reply = Reply.parseFrom(body).also {
        require(it.result != Result.RESULT_UNSPECIFIED && it.result != Result.UNRECOGNIZED)
        require(!it.hasSettings() || it.settings.fps in 0..65535)
    }

    companion object {
        fun read(input: DataInputStream): Control {
            val type = ControlType.forNumber(input.readUnsignedByte())
            require(type != null && type != ControlType.CONTROL_TYPE_UNSPECIFIED) { "无效的控制消息类型。" }
            val length = input.readInt()
            require(length in 0..65_536) { "无效的控制消息长度。" }
            val body = ByteArray(length)
            input.readFully(body)
            return Control(type, body)
        }

        fun ping(sequence: Int) = Control(ControlType.CONTROL_TYPE_PING, Clock.newBuilder().setSequence(sequence).build())
    }
}
