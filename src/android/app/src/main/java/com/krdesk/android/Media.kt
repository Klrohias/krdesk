package com.krdesk.android

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.util.Base64
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import org.json.JSONObject

internal data class VideoConfig(val generation: Int, val codec: String, val width: Int, val height: Int, val csd: List<ByteArray>) {
    companion object {
        fun read(body: JSONObject): VideoConfig {
            val generation = body.getLong("generation")
            val codec = body.getString("codec")
            val width = body.getInt("width")
            val height = body.getInt("height")
            val sets = body.getJSONArray("parameterSets")
            require(generation in 1..0xffffffffL && width in 1..3840 && height in 1..2160)
            require(codec in supportedCodecs && sets.length() in 2..32)
            val units = (0 until sets.length()).map { index ->
                val bytes = Base64.decode(sets.getString(index), Base64.DEFAULT)
                require(bytes.size in 1..8192)
                byteArrayOf(0, 0, 0, 1) + bytes
            }
            val csd = if (codec == "h264") {
                val groups = listOf(7, 8).map { type ->
                    units.filter { it[4].toInt() and 31 == type }.fold(ByteArray(0), ByteArray::plus)
                }
                require(groups.all { it.isNotEmpty() })
                groups
            } else {
                listOf(units.fold(ByteArray(0), ByteArray::plus))
            }
            return VideoConfig(generation.toInt(), codec, width, height, csd)
        }
    }
}

internal val supportedCodecs: List<String> by lazy {
    val decoders = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filterNot { it.isEncoder }
    buildList {
        if (decoders.any { MediaFormat.MIMETYPE_VIDEO_AVC in it.supportedTypes }) add("h264")
        if (decoders.any { it.isHardwareAccelerated && MediaFormat.MIMETYPE_VIDEO_HEVC in it.supportedTypes }) add("hevc")
    }
}

internal class VideoDecoder(config: VideoConfig, surface: Surface) : AutoCloseable {
    private val mime = if (config.codec == "hevc") MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
    private val codec = MediaCodec.createDecoderByType(mime)
    private val info = MediaCodec.BufferInfo()

    init {
        try {
            val format = MediaFormat.createVideoFormat(mime, config.width, config.height)
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, MAX_FRAME)
            config.csd.forEachIndexed { index, bytes -> format.setByteBuffer("csd-$index", ByteBuffer.wrap(bytes)) }
            codec.configure(format, surface, null, 0)
            codec.start()
        } catch (failure: Exception) {
            codec.release()
            throw failure
        }
    }

    fun queue(frame: Frame): Boolean {
        val index = codec.dequeueInputBuffer(0)
        if (index < 0) return false
        val bytes = annexB(frame.data)
        val input = checkNotNull(codec.getInputBuffer(index))
        require(bytes.size <= input.remaining()) { "视频帧超出解码器容量。" }
        input.put(bytes)
        codec.queueInputBuffer(index, 0, bytes.size, frame.pts, if (frame.key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
        return true
    }

    fun drain(decoded: (Long) -> Unit) {
        while (true) {
            val index = codec.dequeueOutputBuffer(info, 0)
            if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue
            if (index < 0) return
            codec.releaseOutputBuffer(index, true)
            decoded(info.presentationTimeUs)
        }
    }

    override fun close() { codec.release() }
}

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

    fun consume(packet: ByteArray, muted: Boolean) {
        if (packet.size !in 14..1150) return
        val input = ByteBuffer.wrap(packet)
        input.get()
        val sequence = input.int
        val pts = input.long
        val gap = nextSequence?.let { sequence - it } ?: 0
        if (gap < 0 || pts < 0) return
        nextSequence = sequence + 1
        val index = decoder.dequeueInputBuffer(10_000)
        if (index >= 0) {
            checkNotNull(decoder.getInputBuffer(index)).put(input)
            decoder.queueInputBuffer(index, 0, packet.size - 13, pts, 0)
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
