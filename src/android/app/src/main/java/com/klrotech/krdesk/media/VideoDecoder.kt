package com.klrotech.krdesk.media

import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.view.Surface
import com.klrotech.krdesk.protocol.Frame
import com.klrotech.krdesk.protocol.MAX_FRAME
import com.klrotech.krdesk.protocol.protobuf.Codec
import com.klrotech.krdesk.protocol.protobuf.VideoConfig as VideoConfigMessage
import java.nio.ByteBuffer

internal data class VideoConfig(val generation: Int, val codec: Codec, val width: Int, val height: Int, val csd: List<ByteArray>) {
    companion object {
        fun read(body: VideoConfigMessage): VideoConfig {
            val codec = body.codec
            val width = body.width
            val height = body.height
            require(body.generation != 0 && width in 1..3840 && height in 1..2160)
            require(codec in supportedCodecs && body.parameterSetsCount in 2..32)
            val units = body.parameterSetsList.map { set ->
                require(set.size() in 1..8192)
                byteArrayOf(0, 0, 0, 1) + set.toByteArray()
            }
            val csd = if (codec == Codec.CODEC_H264) {
                val groups = listOf(7, 8).map { type ->
                    units.filter { it[4].toInt() and 31 == type }.fold(ByteArray(0), ByteArray::plus)
                }
                require(groups.all { it.isNotEmpty() })
                groups
            } else {
                listOf(units.fold(ByteArray(0), ByteArray::plus))
            }
            return VideoConfig(body.generation, codec, width, height, csd)
        }
    }
}

internal val supportedCodecs: List<Codec> by lazy {
    val decoders = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filterNot { it.isEncoder }
    buildList {
        if (decoders.any { MediaFormat.MIMETYPE_VIDEO_AVC in it.supportedTypes }) add(Codec.CODEC_H264)
        if (decoders.any { it.isHardwareAccelerated && MediaFormat.MIMETYPE_VIDEO_HEVC in it.supportedTypes }) add(Codec.CODEC_HEVC)
    }
}

internal class VideoDecoder(config: VideoConfig, surface: Surface) : AutoCloseable {
    private val mime = if (config.codec == Codec.CODEC_HEVC) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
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
