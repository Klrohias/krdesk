package com.krdesk.android.input

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size

internal enum class InputMode(val label: String, val hint: String) {
    TOUCH("触控", "轻点画面 · 滑动拖动 · 长按右键"),
    TRACKPAD("鼠标", "像触控板一样滑动移动光标 · 轻点左键 · 长按后滑动拖动"),
}

internal fun fittedDesktop(canvas: Size, width: Int, height: Int): Rect {
    val scale = minOf(canvas.width / width, canvas.height / height)
    val size = Size(width * scale, height * scale)
    return Rect(Offset((canvas.width - size.width) / 2f, (canvas.height - size.height) / 2f), size)
}

internal fun Rect.normalized(point: Offset): Offset =
    Offset((point.x - left) / width, (point.y - top) / height).clampPointer()

internal fun Rect.slidePointer(pointer: Offset, delta: Offset): Offset =
    (pointer + Offset(delta.x / width, delta.y / height) * 1.25f).clampPointer()

private fun Offset.clampPointer() = Offset(x.coerceIn(0f, 1f), y.coerceIn(0f, 1f))

internal sealed interface TouchAction {
    data class Tap(val position: Offset, val time: Long, val right: Boolean = false) : TouchAction
    data class Move(val delta: Offset) : TouchAction
    data class DragStart(val position: Offset) : TouchAction
    data class DragEnd(val position: Offset) : TouchAction
    data class DragMove(val position: Offset, val delta: Offset) : TouchAction
    data class Scroll(val anchor: Offset, val delta: Offset) : TouchAction
}

internal class RemoteTouchGesture(
    private val mode: InputMode,
    private val start: Offset,
    private val startedAt: Long,
    private val slop: Float,
    private val holdMillis: Long,
    private val output: (TouchAction) -> Unit,
) {
    private enum class Phase { PENDING, MOVING, DRAGGING, TWO_FINGERS, SUPPRESSED }
    private var phase = Phase.PENDING
    private var last = start
    private var scrollStart = start
    private var scrollLast = start
    private var twoFingerTap = false
    private var scrolling = false
    private var liftedFinger = false

    fun update(point: Offset, fingers: Int, time: Long) {
        if (fingers == 0) {
            when (phase) {
                Phase.PENDING -> {
                    val held = time - startedAt >= holdMillis
                    if (!held || mode == InputMode.TOUCH) output(TouchAction.Tap(point, time, right = held))
                }
                Phase.DRAGGING -> {
                    if (point != last) output(TouchAction.DragMove(point, point - last))
                    output(TouchAction.DragEnd(point))
                }
                Phase.TWO_FINGERS -> {
                    if (twoFingerTap && !scrolling && time - startedAt < holdMillis) {
                        output(TouchAction.Tap(scrollStart, time, right = true))
                    }
                }
                else -> Unit
            }
            phase = Phase.SUPPRESSED
            return
        }
        if (phase == Phase.SUPPRESSED) return
        if (fingers > 2) {
            if (phase == Phase.DRAGGING) output(TouchAction.DragEnd(last))
            phase = Phase.SUPPRESSED
            return
        }
        if (fingers == 2) {
            if (phase != Phase.TWO_FINGERS) {
                if (phase == Phase.DRAGGING) output(TouchAction.DragEnd(last))
                twoFingerTap = phase == Phase.PENDING
                phase = Phase.TWO_FINGERS
                scrollStart = point
                scrollLast = point
            } else if (liftedFinger) {
                twoFingerTap = false
                scrollLast = point
                liftedFinger = false
            } else {
                if ((point - scrollStart).getDistance() >= slop) scrolling = true
                if (scrolling) {
                    output(TouchAction.Scroll(scrollStart, point - scrollLast))
                    scrollLast = point
                }
            }
            return
        }
        if (phase == Phase.TWO_FINGERS) {
            liftedFinger = true
            return
        }
        if (phase == Phase.PENDING) {
            if ((point - start).getDistance() < slop) return
            phase = if (mode == InputMode.TOUCH || time - startedAt >= holdMillis) Phase.DRAGGING else Phase.MOVING
            if (phase == Phase.DRAGGING) output(TouchAction.DragStart(start))
        }
        val delta = point - last
        if (delta != Offset.Zero) {
            if (phase == Phase.DRAGGING) output(TouchAction.DragMove(point, delta))
            else output(TouchAction.Move(delta))
        }
        last = point
    }
}

internal class ClickCounter {
    private var lastPosition = Offset.Zero
    private var lastTime: Long? = null

    fun left(position: Offset, time: Long, timeout: Long, distance: Float): Int {
        val previous = lastTime
        val double = previous != null && time - previous in 0..timeout &&
            (position - lastPosition).getDistance() <= distance
        lastTime = if (double) null else time
        lastPosition = position
        return if (double) 2 else 1
    }

    fun reset() { lastTime = null }
}
