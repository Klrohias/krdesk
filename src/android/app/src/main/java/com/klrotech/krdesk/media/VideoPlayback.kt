package com.klrotech.krdesk.media

import android.os.SystemClock
import android.view.Surface
import com.klrotech.krdesk.protocol.Frame
import com.klrotech.krdesk.protocol.Reassembly
import com.klrotech.krdesk.transport.SessionConnection
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

internal class VideoPlayback(
    private val surface: Surface,
    private val requestKeyframe: () -> Unit,
    private val acknowledgeKeyframe: (Frame) -> Unit,
) {
    @Volatile var config: VideoConfig? = null
    var fec = false

    suspend fun play(link: SessionConnection) {
        var decoder: VideoDecoder? = null
        var current: VideoConfig? = null
        var fragments = Reassembly(false)
        var expected: Int? = null
        var waiting: Frame? = null
        var pendingKeyframe: Frame? = null
        var decodingKeyframe: Frame? = null
        var decodeStarted = 0L
        var lastRequest = 0L
        var pendingSince = 0L
        val ready = HashMap<Int, Frame>()
        fun request(now: Long) {
            ready.clear()
            expected = null
            pendingSince = 0
            if (now - lastRequest >= 200) {
                requestKeyframe()
                lastRequest = now
            }
        }
        try {
            while (currentCoroutineContext().isActive) {
                val now = SystemClock.elapsedRealtime()
                val latest = config
                if (latest != current && latest != null) {
                    decoder?.close()
                    decoder = null
                    decoder = VideoDecoder(latest, surface)
                    current = latest
                    fragments = Reassembly(fec)
                    ready.clear()
                    expected = null
                    decodingKeyframe = null
                    pendingKeyframe = null
                    pendingSince = 0
                }
                repeat(4) {
                    val frame = link.recovery.tryReceive().getOrNull() ?: return@repeat
                    val sequence = expected
                    if (current == null || Integer.compareUnsigned(frame.generation, current.generation) > 0) {
                        waiting = frame
                    } else if (frame.generation == current.generation && (sequence == null || frame.sequence - sequence >= 0)) {
                        pendingKeyframe = frame
                    }
                }
                waiting?.let { frame ->
                    if (frame.generation == current?.generation) {
                        pendingKeyframe = frame
                        waiting = null
                    }
                }
                decoder?.drain { pts ->
                    val key = decodingKeyframe
                    if (key != null && pts == key.pts) {
                        decodingKeyframe = null
                        expected = key.sequence + 1
                        acknowledgeKeyframe(key)
                    }
                }
                if (decodingKeyframe != null && now - decodeStarted >= 700) {
                    val latestConfig = checkNotNull(current)
                    decoder?.close()
                    decoder = null
                    decoder = VideoDecoder(latestConfig, surface)
                    decodingKeyframe = null
                    request(now)
                }
                pendingKeyframe?.let { frame ->
                    if (decodingKeyframe == null && decoder?.queue(frame) == true) {
                        pendingKeyframe = null
                        decodingKeyframe = frame
                        decodeStarted = now
                        expected = null
                        ready.clear()
                        pendingSince = 0
                    }
                }
                repeat(96) {
                    val packet = link.video.tryReceive().getOrNull() ?: return@repeat
                    val epoch = current?.generation ?: return@repeat
                    val sequence = expected ?: return@repeat
                    val frame = fragments.receive(packet, epoch, now) ?: return@repeat
                    val distance = frame.sequence - sequence
                    if (distance > 8) request(now)
                    else if (distance >= 0) ready.putIfAbsent(frame.sequence, frame)
                }
                val sequence = expected
                if (sequence != null && ready.isNotEmpty()) {
                    val frame = ready[sequence]
                    if (frame != null && decoder?.queue(frame) == true) {
                        ready.remove(sequence)
                        expected = sequence + 1
                        pendingSince = 0
                    } else if (pendingSince == 0L) pendingSince = now
                    else if (now - pendingSince >= 55) request(now)
                }
                delay(3)
            }
        } finally {
            decoder?.close()
        }
    }
}
