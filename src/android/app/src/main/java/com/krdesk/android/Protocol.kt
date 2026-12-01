package com.krdesk.android

import java.io.DataInputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import org.json.JSONObject

internal const val MAX_FRAME = 2 * 1024 * 1024
internal const val ALPN = "krdesk/1"

internal data class Quality(val bitrate: Int = 8_000_000, val fps: Int = 60) {
    fun json() = JSONObject().put("bitrate", bitrate).put("fps", fps)
}

internal data class Control(val type: Int, val body: JSONObject = JSONObject()) {
    fun write(output: OutputStream) {
        val bytes = body.toString().toByteArray(Charsets.UTF_8)
        require(bytes.size in 2..65_536)
        output.write(ByteBuffer.allocate(5 + bytes.size).put(type.toByte()).putInt(bytes.size).put(bytes).array())
        output.flush()
    }

    companion object {
        fun read(input: DataInputStream): Control {
            val type = input.readUnsignedByte()
            val length = input.readInt()
            require(length in 2..65_536) { "无效的控制消息长度。" }
            val body = ByteArray(length)
            input.readFully(body)
            return Control(type, JSONObject(Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(body)).toString()))
        }
    }
}

internal data class Frame(val generation: Int, val sequence: Int, val pts: Long, val key: Boolean, val data: ByteArray) {
    fun reference() = JSONObject().put("generation", Integer.toUnsignedLong(generation))
        .put("sequence", Integer.toUnsignedLong(sequence))

    companion object {
        fun recovery(input: DataInputStream): Frame {
            require(input.readUnsignedByte() == 1)
            val generation = input.readInt()
            val sequence = input.readInt()
            val pts = input.readLong()
            val size = input.readInt()
            require(pts >= 0 && size in 1..MAX_FRAME)
            val bytes = ByteArray(size)
            input.readFully(bytes)
            require(input.read() == -1)
            return Frame(generation, sequence, pts, true, bytes)
        }
    }
}

internal data class RemotePointer(val sequence: Int, val x: Int, val y: Int) {
    fun json() = JSONObject().put("sequence", Integer.toUnsignedLong(sequence)).put("x", x).put("y", y)
    fun datagram(): ByteArray = ByteBuffer.allocate(9).put(4).putInt(sequence)
        .putShort(x.toShort()).putShort(y.toShort()).array()
}

internal class Reassembly(private val xor: Boolean) {
    private val frames = LinkedHashMap<Int, Partial>()

    fun receive(bytes: ByteArray, generation: Int, now: Long): Frame? {
        if (bytes.size !in 27..1150) return null
        val input = ByteBuffer.wrap(bytes)
        val kind = input.get().toInt()
        val flags = input.get().toInt()
        val epoch = input.int
        val sequence = input.int
        val pts = input.long
        val length = input.int
        val shard = input.short.toInt() and 0xffff
        val index = input.short.toInt() and 0xffff
        if (epoch != generation || flags !in 0..1 || pts < 0 || length !in 1..MAX_FRAME || shard !in 256..1124) return null
        val count = (length + shard - 1) / shard
        val payload = when (kind) {
            1 -> if (index < count) minOf(shard, length - index * shard) else return null
            2 -> if (xor && index < (count + 7) / 8) shard else return null
            else -> return null
        }
        if (input.remaining() != payload) return null
        frames.entries.removeAll { now - it.value.started > 55 }
        val partial = frames[sequence] ?: run {
            while (frames.size >= 8 || frames.values.sumOf { it.capacity } + length + ((count + 7) / 8) * shard > 8 * 1024 * 1024) {
                frames.remove(frames.keys.first())
            }
            Partial(now, pts, flags == 1, length, shard, count).also { frames[sequence] = it }
        }
        if (partial.pts != pts || partial.key != (flags == 1) || partial.data.size != length || partial.shard != shard) return null
        if (kind == 1 && !partial.present[index]) {
            input.get(partial.data, index * shard, payload)
            partial.present[index] = true
            partial.remaining--
        } else if (kind == 2 && partial.parity[index] == null) {
            partial.parity[index] = ByteArray(shard).also { input.get(it) }
        }
        if (xor) partial.recover(if (kind == 1) index / 8 else index)
        if (partial.remaining != 0) return null
        frames.remove(sequence)
        return Frame(epoch, sequence, pts, partial.key, partial.data)
    }

    private class Partial(val started: Long, val pts: Long, val key: Boolean, size: Int, val shard: Int, count: Int) {
        val data = ByteArray(size)
        val present = BooleanArray(count)
        val parity = arrayOfNulls<ByteArray>((count + 7) / 8)
        val capacity = size + parity.size * shard
        var remaining = count

        fun recover(group: Int) {
            val source = parity[group] ?: return
            val members = group * 8 until minOf(group * 8 + 8, present.size)
            val missing = members.filter { !present[it] }.singleOrNull() ?: return
            val start = missing * shard
            for (offset in 0 until minOf(shard, data.size - start)) {
                var value = source[offset].toInt()
                for (member in members) {
                    val position = member * shard + offset
                    if (member != missing && position < data.size) value = value xor data[position].toInt()
                }
                data[start + offset] = value.toByte()
            }
            present[missing] = true
            remaining--
            parity[group] = null
        }
    }
}

internal fun annexB(bytes: ByteArray): ByteArray {
    val input = ByteBuffer.wrap(bytes)
    while (input.hasRemaining()) {
        require(input.remaining() >= 4)
        val offset = input.position()
        val length = input.int
        require(length in 1..input.remaining())
        input.putInt(offset, 1)
        input.position(input.position() + length)
    }
    return bytes
}
