package com.klrotech.krdesk.input

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size

internal data class DesktopViewport(val scale: Float = 1f, val center: Offset = Offset(0.5f, 0.5f)) {
    fun bounds(canvas: Size, width: Int, height: Int): Rect = bounds(canvas, fittedDesktop(canvas, width, height))

    fun followPointer(canvas: Size, fit: Rect, pointer: Offset, margin: Float): DesktopViewport {
        if (scale == 1f) return this
        val current = bounds(canvas, fit)
        val visible = Rect(
            maxOf(current.left, 0f),
            maxOf(current.top, 0f),
            minOf(current.right, canvas.width),
            minOf(current.bottom, canvas.height),
        )
        if (visible.isEmpty) return this

        val pointerPosition = Offset(current.left + current.width * pointer.x, current.top + current.height * pointer.y)
        val horizontalMargin = minOf(margin, visible.width / 2f)
        val verticalMargin = minOf(margin, visible.height / 2f)
        val target = Offset(
            pointerPosition.x.coerceIn(visible.left + horizontalMargin, visible.right - horizontalMargin),
            pointerPosition.y.coerceIn(visible.top + verticalMargin, visible.bottom - verticalMargin),
        )
        if (target == pointerPosition) return this

        val translated = current.translate(target - pointerPosition)
        return copy(center = centerOf(canvas, translated)).clamped(canvas, fit)
    }

    fun zoom(canvas: Size, fit: Rect, anchor: Offset, factor: Float, pan: Offset): DesktopViewport {
        val next = (scale * factor).coerceIn(1f, 4f)
        if (next == 1f) return DesktopViewport()
        val previous = bounds(canvas, fit)
        val source = Offset((anchor.x - previous.left) / previous.width, (anchor.y - previous.top) / previous.height)
        val middle = Offset(canvas.width / 2f, canvas.height / 2f)
        val delta = middle - anchor - pan
        return DesktopViewport(next, source + Offset(delta.x / (fit.width * next), delta.y / (fit.height * next)))
            .clamped(canvas, fit)
    }

    private fun clamped(canvas: Size, fit: Rect) = copy(center = centerOf(canvas, bounds(canvas, fit)))

    private fun centerOf(canvas: Size, desktop: Rect) = Offset(
        (canvas.width / 2f - desktop.left) / desktop.width,
        (canvas.height / 2f - desktop.top) / desktop.height,
    )

    private fun bounds(canvas: Size, fit: Rect): Rect {
        val width = fit.width * scale
        val height = fit.height * scale
        fun origin(canvasSize: Float, extent: Float, center: Float): Float =
            if (extent <= canvasSize) (canvasSize - extent) / 2f else (canvasSize / 2f - extent * center).coerceIn(canvasSize - extent, 0f)
        return Rect(Offset(origin(canvas.width, width, center.x), origin(canvas.height, height, center.y)), Size(width, height))
    }
}
