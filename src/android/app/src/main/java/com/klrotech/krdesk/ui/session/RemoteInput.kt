package com.klrotech.krdesk.ui.session

import android.view.KeyEvent
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.isPrimaryPressed
import androidx.compose.ui.input.pointer.isSecondaryPressed
import androidx.compose.ui.input.pointer.isTertiaryPressed
import androidx.compose.ui.input.pointer.pointerInput
import com.klrotech.krdesk.input.ClickCounter
import com.klrotech.krdesk.input.InputMode
import com.klrotech.krdesk.input.RemoteTouchGesture
import com.klrotech.krdesk.input.TouchAction
import com.klrotech.krdesk.input.fittedDesktop
import com.klrotech.krdesk.input.hidUsage
import com.klrotech.krdesk.input.normalized
import com.klrotech.krdesk.input.slidePointer
import com.klrotech.krdesk.viewer.ViewerModel
import kotlin.math.roundToInt

internal fun Modifier.remoteInput(
    model: ViewerModel,
    dimensions: Pair<Int, Int>?,
    mode: InputMode,
    enabled: Boolean,
    focus: FocusRequester,
    keyboardEnabled: Boolean,
    viewport: (Size) -> Rect,
    zoom: (Size, TouchAction.Zoom) -> Unit,
    followPointer: (Size, Offset) -> Unit,
    pointer: () -> Offset,
    rememberPointer: (Offset) -> Unit,
): Modifier = focusRequester(focus)
    .onFocusChanged { if (!it.hasFocus) model.releaseInput() }
    .onPreviewKeyEvent { event ->
        val native = event.nativeKeyEvent
        val usage = hidUsage(native.keyCode)
        if (!enabled || !keyboardEnabled || dimensions == null || usage == null || native.action !in KeyEvent.ACTION_DOWN..KeyEvent.ACTION_UP) {
            false
        } else {
            model.key(usage, native.action == KeyEvent.ACTION_DOWN)
            true
        }
    }
    .focusable(enabled && keyboardEnabled && dimensions != null)
    .pointerInput(dimensions, mode, enabled, keyboardEnabled) {
        if (!enabled || dimensions == null) return@pointerInput
        val clicks = ClickCounter()
        awaitEachGesture {
            val down = awaitFirstDown()
            if (down.type == PointerType.Mouse || size.width == 0 || size.height == 0) return@awaitEachGesture
            val canvas = Size(size.width.toFloat(), size.height.toFloat())
            val desktop = fittedDesktop(canvas, dimensions.first, dimensions.second)
            if (mode == InputMode.TOUCH && !viewport(canvas).contains(down.position)) return@awaitEachGesture
            down.consume()
            if (keyboardEnabled) focus.requestFocus()
            var dragging = false
            var scrollRemainder = Offset.Zero
            fun position(screen: Offset): Offset = if (mode == InputMode.TOUCH) {
                viewport(canvas).normalized(screen).also(rememberPointer)
            } else pointer()
            fun slide(delta: Offset): Offset = viewport(canvas).slidePointer(pointer(), delta).also { normalized ->
                rememberPointer(normalized)
                followPointer(canvas, normalized)
            }
            val gesture = RemoteTouchGesture(
                mode, down.position, down.uptimeMillis, viewConfiguration.touchSlop, viewConfiguration.longPressTimeoutMillis,
            ) { action ->
                when (action) {
                    is TouchAction.Tap -> {
                        val normalized = position(action.position)
                        val clickPosition = if (mode == InputMode.TOUCH) action.position
                            else Offset(normalized.x * desktop.width, normalized.y * desktop.height)
                        val count = if (action.right) {
                            clicks.reset()
                            1
                        } else clicks.left(clickPosition, action.time, viewConfiguration.doubleTapTimeoutMillis, viewConfiguration.touchSlop * 2)
                        model.click(normalized, if (action.right) 1 else 0, count)
                    }
                    is TouchAction.Move -> {
                        clicks.reset()
                        model.move(model.point(slide(action.delta)))
                    }
                    is TouchAction.DragStart -> {
                        clicks.reset()
                        dragging = true
                        model.button(model.point(position(action.position)), down = true)
                    }
                    is TouchAction.DragMove -> {
                        val normalized = if (mode == InputMode.TOUCH) position(action.position) else slide(action.delta)
                        model.move(model.point(normalized))
                    }
                    is TouchAction.DragEnd -> {
                        dragging = false
                        model.button(model.point(position(action.position)), down = false)
                    }
                    is TouchAction.Zoom -> {
                        clicks.reset()
                        zoom(canvas, action)
                    }
                    TouchAction.ZoomEnd -> followPointer(canvas, pointer())
                    is TouchAction.Scroll -> {
                        clicks.reset()
                        scrollRemainder += action.delta
                        val dx = scrollRemainder.x.toInt()
                        val dy = scrollRemainder.y.toInt()
                        if (dx != 0 || dy != 0) {
                            scrollRemainder -= Offset(dx.toFloat(), dy.toFloat())
                            val anchor = if (mode == InputMode.TOUCH) viewport(canvas).normalized(action.anchor) else pointer()
                            model.scroll(model.point(anchor), dx, dy)
                        }
                    }
                }
            }
            try {
                var fingers: Int
                do {
                    val event = awaitPointerEvent()
                    val contacts = event.changes.filter { it.type != PointerType.Mouse && it.pressed }
                    fingers = contacts.size
                    val original = event.changes.firstOrNull { it.id == down.id }
                    val position = if (fingers >= 2) {
                        contacts.fold(Offset.Zero) { sum, contact -> sum + contact.position } / fingers.toFloat()
                    } else contacts.firstOrNull()?.position ?: original?.position ?: down.position
                    val span = if (fingers == 2) (contacts[0].position - contacts[1].position).getDistance() else 0f
                    gesture.update(position, fingers, event.changes.maxOf { it.uptimeMillis }, span)
                    event.changes.filter { it.type != PointerType.Mouse }.forEach { it.consume() }
                } while (fingers != 0)
            } finally {
                if (dragging) model.releaseInput()
            }
        }
    }
    .pointerInput(dimensions, enabled, keyboardEnabled) {
        if (!enabled || dimensions == null) return@pointerInput
        val pressed = BooleanArray(3)
        val clickCount = IntArray(3) { 1 }
        val clicks = ClickCounter()
        try {
            awaitPointerEventScope {
                while (true) {
                    val event = awaitPointerEvent()
                    val change = event.changes.firstOrNull { it.type == PointerType.Mouse } ?: continue
                    if (size.width == 0 || size.height == 0) continue
                    val desktop = viewport(Size(size.width.toFloat(), size.height.toFloat()))
                    val inside = desktop.contains(change.position)
                    if (!inside && pressed.none { it }) continue
                    val normalized = desktop.normalized(change.position).also(rememberPointer)
                    val buttons = booleanArrayOf(event.buttons.isPrimaryPressed, event.buttons.isSecondaryPressed,
                        event.buttons.isTertiaryPressed)
                    var changedButton = false
                    for (button in buttons.indices) {
                        val down = buttons[button]
                        if (pressed[button] == down || (down && !inside)) continue
                        pressed[button] = down
                        changedButton = true
                        if (down) {
                            if (keyboardEnabled) focus.requestFocus()
                            if (button == 0) {
                                clickCount[button] = clicks.left(change.position, change.uptimeMillis,
                                    viewConfiguration.doubleTapTimeoutMillis, viewConfiguration.touchSlop)
                            } else clicks.reset()
                        }
                        model.button(model.point(normalized), down, button, clickCount[button])
                    }
                    val scroll = change.scrollDelta
                    if (scroll != Offset.Zero) {
                        model.scroll(model.point(normalized), (-scroll.x * 32).roundToInt(), (-scroll.y * 32).roundToInt())
                    } else if (!changedButton && change.position != change.previousPosition) {
                        model.move(model.point(normalized))
                    }
                    change.consume()
                }
            }
        } finally {
            if (pressed.any { it }) model.releaseInput()
        }
    }

private fun ViewerModel.point(normalized: Offset) = point(normalized.x, normalized.y)

private fun ViewerModel.click(normalized: Offset, button: Int, count: Int) {
    button(point(normalized), down = true, button = button, clicks = count)
    button(point(normalized), down = false, button = button, clicks = count)
}
