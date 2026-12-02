package com.klrotech.krdesk.media

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import com.klrotech.krdesk.protocol.AudioPacket
import java.nio.ByteBuffer
import java.nio.ByteOrder

internal class OpusOutput : AutoCloseable {
    private val decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
    private var track: AudioTrack? = null
    private val info = MediaCodec.BufferInfo()
    private var nextSequence: Int? = null

    init {
        try {
            val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, 48_000, 2)
            val header = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN)
                .put("OpusHead".toByteArray()).put(1).put(2).putShort(0).putInt(48_000).putShort(0).put(0)
            format.setByteBuffer("csd-0", ByteBuffer.wrap(header.array()))
            format.setByteBuffer("csd-1", opusTime(0))
            format.setByteBuffer("csd-2", opusTime(80_000_000))
            decoder.configure(format, null, null, 0)
            decoder.start()
        } catch (failure: Exception) {
            decoder.release()
            throw failure
        }
    }

    fun consume(packet: AudioPacket, muted: Boolean) {
        val gap = nextSequence?.let { packet.sequence - it } ?: 0
        if (gap < 0) return
        nextSequence = packet.sequence + 1
        val index = decoder.dequeueInputBuffer(10_000)
        if (index >= 0) {
            val payload = packet.payload.duplicate()
            val size = payload.remaining()
            checkNotNull(decoder.getInputBuffer(index)).put(payload)
            decoder.queueInputBuffer(index, 0, size, packet.pts, 0)
        }
        while (true) {
            val output = decoder.dequeueOutputBuffer(info, 0)
            if (output == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                track?.release()
                val minimum = AudioTrack.getMinBufferSize(48_000, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
                check(minimum > 0)
                track = AudioTrack.Builder()
                    .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
                    .setAudioFormat(AudioFormat.Builder().setSampleRate(48_000).setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                    .setBufferSizeInBytes(maxOf(minimum, 11_520)).build().also { it.play() }
                continue
            }
            if (output < 0) return
            try {
                val pcm = decoder.getOutputBuffer(output)
                track?.setVolume(if (muted) 0f else 1f)
                if (pcm != null && info.size > 0) {
                    pcm.position(info.offset)
                    pcm.limit(info.offset + info.size)
                    track?.write(pcm, info.size, AudioTrack.WRITE_NON_BLOCKING)
                }
            } finally {
                decoder.releaseOutputBuffer(output, false)
            }
        }
    }

    override fun close() {
        track?.release()
        decoder.release()
    }

    private fun opusTime(nanos: Long) = ByteBuffer.allocate(8).order(ByteOrder.nativeOrder()).putLong(0, nanos)
}
