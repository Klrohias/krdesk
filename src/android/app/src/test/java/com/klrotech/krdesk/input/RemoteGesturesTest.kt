package com.klrotech.krdesk.input

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RemoteGesturesTest {
    private val start = Offset(60f, 40f)
    private val end = Offset(90f, 50f)
    private val actions = mutableListOf<TouchAction>()

    @Test fun directCoordinatesExcludeLetterboxAndTrackpadClampsAtEdges() {
        val desktop = fittedDesktop(Size(300f, 400f), 1200, 600)
        assertFalse(desktop.contains(Offset(150f, 50f)))
        assertEquals(Offset(0.5f, 0.5f), desktop.normalized(Offset(150f, 200f)))
        assertEquals(Offset(0.25f, 0.75f), desktop.slidePointer(Offset(0.5f, 0.5f), Offset(-60f, 30f)))
        assertEquals(Offset(1f, 0f), desktop.slidePointer(Offset(0.9f, 0.1f), Offset(60f, -30f)))
    }

    @Test fun directTapAndDragUseScreenCoordinates() {
        gesture(InputMode.TOUCH).update(start, 0, 100)
        val drag = gesture(InputMode.TOUCH)
        drag.update(end, 1, 100)
        drag.update(end, 0, 150)
        assertEquals(listOf(TouchAction.Tap(start, 100), TouchAction.DragStart(start),
            TouchAction.DragMove(end, end - start), TouchAction.DragEnd(end)), actions)
    }

    @Test fun trackpadSwipeMovesWithoutClickAndHoldStartsDrag() {
        val swipe = gesture(InputMode.TRACKPAD)
        swipe.update(end, 1, 100)
        swipe.update(end, 0, 160)
        assertEquals(listOf(TouchAction.Move(end - start)), actions)
        actions.clear()

        val drag = gesture(InputMode.TRACKPAD)
        drag.update(end, 1, 600)
        drag.update(end, 0, 700)
        assertEquals(listOf(TouchAction.DragStart(start), TouchAction.DragMove(end, end - start),
            TouchAction.DragEnd(end)), actions)
    }

    @Test fun twoFingerScrollSuppressesTheClickAndLiftDoesNotMoveThePointer() {
        val scroll = gesture(InputMode.TRACKPAD)
        scroll.update(start, 2, 50)
        scroll.update(end, 2, 90)
        scroll.update(end, 1, 100)
        scroll.update(end + Offset(80f, 80f), 1, 120)
        scroll.update(end, 0, 140)
        assertEquals(listOf(TouchAction.Scroll(start, end - start)), actions)
    }

    @Test fun trackpadPinchDoesNotScrollOrClick() {
        val pinch = gesture(InputMode.TRACKPAD)
        pinch.update(start, 2, 30, span = 80f)
        pinch.update(start, 2, 65, span = 120f)
        pinch.update(start + Offset(12f, 0f), 2, 80, span = 120f)
        pinch.update(start, 1, 85)
        pinch.update(start, 0, 95)
        assertEquals(listOf(TouchAction.Zoom(start, 1.5f, Offset.Zero),
            TouchAction.Zoom(start, 1f, Offset(12f, 0f)), TouchAction.ZoomEnd), actions)
    }

    @Test fun viewportKeepsPinchAnchorAndClampsZoomAndPan() {
        val size = Size(300f, 200f)
        val fit = fittedDesktop(size, 1200, 800)
        val anchor = Offset(75f, 80f)
        val zoomed = DesktopViewport().zoom(size, fit, anchor, 2f, Offset.Zero)
        val bounds = zoomed.bounds(size, 1200, 800)
        assertEquals(fit.normalized(anchor).x, bounds.normalized(anchor).x, 0.0001f)
        assertEquals(fit.normalized(anchor).y, bounds.normalized(anchor).y, 0.0001f)
        val panned = zoomed.zoom(size, fit, anchor, 10f, Offset(10_000f, 10_000f))
        assertEquals(4f, panned.scale, 0f)
        assertEquals(0f, panned.bounds(size, 1200, 800).left, 0.0001f)
        assertEquals(0f, panned.bounds(size, 1200, 800).top, 0.0001f)
        assertEquals(DesktopViewport(), panned.zoom(size, fit, anchor, 0.1f, Offset.Zero))
    }

    @Test fun zoomedViewportFollowsTrackpadPointerAndStopsAtDesktopEdges() {
        val canvas = Size(300f, 200f)
        val fit = fittedDesktop(canvas, 1200, 800)
        val start = DesktopViewport().zoom(canvas, fit, Offset(150f, 100f), 2f, Offset.Zero)

        val followed = start.followPointer(canvas, fit, Offset(0.8f, 0.5f), 48f)
        val bounds = followed.bounds(canvas, 1200, 800)
        val cursor = Offset(bounds.left + bounds.width * 0.8f, bounds.top + bounds.height * 0.5f)

        assertEquals(252f, cursor.x, 0.001f)
        assertEquals(100f, cursor.y, 0.001f)
        assertEquals(2f, followed.scale, 0f)

        val atEdge = followed.followPointer(canvas, fit, Offset(1f, 0.5f), 48f).bounds(canvas, 1200, 800)
        assertEquals(canvas.width, atEdge.right, 0.001f)
    }

    @Test fun viewportFollowsOnlyAlongTheCroppedAxis() {
        val canvas = Size(300f, 200f)
        val fit = fittedDesktop(canvas, 200, 100)
        val viewport = DesktopViewport(1.2f)
        val followed = viewport.followPointer(canvas, fit, Offset.Zero, 48f)
        val bounds = followed.bounds(canvas, 200, 100)

        assertEquals(0f, bounds.left, 0.001f)
        assertEquals(10f, bounds.top, 0.001f)
        assertEquals(viewport.scale, followed.scale, 0f)
        assertEquals(DesktopViewport(), DesktopViewport().followPointer(canvas, fit, Offset.Zero, 48f))
    }

    @Test fun twoFingerTapSendsOnlyRightClickAndThirdFingerSuppressesIt() {
        val tap = gesture(InputMode.TRACKPAD)
        tap.update(start, 2, 30)
        tap.update(start, 1, 65)
        tap.update(start, 0, 90)
        assertEquals(listOf(TouchAction.Tap(start, 90, right = true)), actions)
        actions.clear()

        val three = gesture(InputMode.TOUCH)
        three.update(start, 2, 30)
        three.update(start, 3, 50)
        three.update(start, 0, 90)
        assertTrue(actions.isEmpty())
    }

    @Test fun onlyNearbyTapsWithinTheTimeoutBecomeDoubleClicks() {
        val clicks = ClickCounter()
        assertEquals(1, clicks.left(start, 100, 250, 8f))
        assertEquals(2, clicks.left(start + Offset(2f, 3f), 250, 250, 8f))
        assertEquals(1, clicks.left(start, 300, 250, 8f))
        assertEquals(1, clicks.left(end, 400, 250, 8f))
        assertEquals(1, clicks.left(end, 700, 250, 8f))
    }

    private fun gesture(mode: InputMode) = RemoteTouchGesture(mode, start, 0, 8f, 500, actions::add)
}
