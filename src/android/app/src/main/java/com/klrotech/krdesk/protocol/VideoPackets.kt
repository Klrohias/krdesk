package com.klrotech.krdesk.protocol

import com.klrotech.krdesk.protocol.protobuf.FrameRef
import java.io.DataInputStream
import java.nio.ByteBuffer

internal const val MAX_FRAME = 2 * 1024 * 1024

internal data class Frame(val generation: Int, val sequence: Int, val pts: Long, val key: Boolean, val data: ByteArray) {
    fun reference(): FrameRef = FrameRef.newBuilder().setGeneration(generation).setSequence(sequence).build()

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

internal class Reassembly(private val xor: Boolean) {
    private val frames = LinkedHashMap<Int, Partial>()

    fun receive(bytes: ByteArray, generation: Int, now: Long): Frame? {
        if (bytes.size !in 27..MAX_DATAGRAM) return null
        val input = ByteBuffer.wrap(bytes)
        val kind = input.get()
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
            DatagramKind.VIDEO.id -> if (index < count) minOf(shard, length - index * shard) else return null
            DatagramKind.VIDEO_PARITY.id -> if (xor && index < (count + 7) / 8) shard else return null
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
        if (kind == DatagramKind.VIDEO.id && !partial.present[index]) {
            input.get(partial.data, index * shard, payload)
            partial.present[index] = true
            partial.remaining--
        } else if (kind == DatagramKind.VIDEO_PARITY.id && partial.parity[index] == null) {
            partial.parity[index] = ByteArray(shard).also { input.get(it) }
        }
        if (xor) partial.recover(if (kind == DatagramKind.VIDEO.id) index / 8 else index)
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
