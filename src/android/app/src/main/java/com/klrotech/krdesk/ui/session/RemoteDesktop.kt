package com.klrotech.krdesk.ui.session

import android.graphics.SurfaceTexture
import android.view.Surface
import android.view.TextureView
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.klrotech.krdesk.input.DesktopViewport
import com.klrotech.krdesk.input.InputMode
import com.klrotech.krdesk.input.fittedDesktop
import com.klrotech.krdesk.ui.components.QualityDialog
import com.klrotech.krdesk.viewer.ViewerModel
import kotlin.math.roundToInt
import top.yukonga.miuix.kmp.basic.Button
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.Surface as MiuixSurface
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.theme.MiuixTheme

@Composable
internal fun RemoteDesktop(model: ViewerModel) {
    var drawerOpen by rememberSaveable { mutableStateOf(false) }
    var onRight by rememberSaveable { mutableStateOf(true) }
    var verticalPosition by rememberSaveable { mutableFloatStateOf(0.45f) }
    var editingQuality by remember { mutableStateOf(false) }
    var keyboard by remember { mutableStateOf<KeyboardMode?>(null) }
    var preferredKeyboard by rememberSaveable { mutableStateOf(KeyboardMode.IME) }
    val dimensions = model.dimensions
    var viewport by remember(model.inputMode, dimensions) { mutableStateOf(DesktopViewport()) }
    val imeView = remember { mutableStateOf<RemoteImeView?>(null) }
    var cursor by remember { mutableStateOf(Offset(0.5f, 0.5f)) }
    val keyboardFocus = remember { FocusRequester() }
    val inputEnabled = !drawerOpen && !editingQuality
    val keyboardEnabled = keyboard != KeyboardMode.IME
    val density = LocalDensity.current
    val cursorMarginPx = with(density) { 48.dp.toPx() }
    LaunchedEffect(dimensions, inputEnabled, keyboardEnabled) {
        if (dimensions != null && inputEnabled && keyboardEnabled) keyboardFocus.requestFocus()
        if (!inputEnabled || !keyboardEnabled) model.releaseInput()
    }
    val imeVisible = WindowInsets.ime.getBottom(density) > 0
    var imeWasVisible by remember { mutableStateOf(false) }
    fun setKeyboardMode(mode: KeyboardMode?) {
        if (mode == keyboard) return
        if (keyboard == KeyboardMode.IME) imeView.value?.close()
        imeWasVisible = false
        keyboard = mode
    }
    val editor = imeView.value
    LaunchedEffect(keyboard, editor) { if (keyboard == KeyboardMode.IME) editor?.open() }
    LaunchedEffect(imeVisible, keyboard) {
        if (keyboard == KeyboardMode.IME && imeVisible) imeWasVisible = true
        else if (keyboard == KeyboardMode.IME && imeWasVisible) setKeyboardMode(null)
    }
    BackHandler {
        if (!model.connected) model.disconnect()
        else if (keyboard != null) setKeyboardMode(null) else drawerOpen = !drawerOpen
    }

    Column(Modifier.fillMaxSize().background(Color.Black)) {
        BoxWithConstraints(Modifier.fillMaxWidth().weight(1f).clipToBounds(), contentAlignment = Alignment.Center) {
            val ratio = dimensions?.let { (width, height) -> width.toFloat() / height } ?: 16f / 9f
            val desktopWidth = minOf(maxWidth, maxHeight * ratio)
            val canvasSize = with(density) { Size(maxWidth.toPx(), maxHeight.toPx()) }
            LaunchedEffect(canvasSize, dimensions, model.inputMode) {
                if (dimensions != null && model.inputMode == InputMode.TRACKPAD) {
                    viewport = viewport.followPointer(canvasSize,
                        fittedDesktop(canvasSize, dimensions.first, dimensions.second), cursor, cursorMarginPx)
                }
            }
            val area = dimensions?.let { (width, height) -> viewport.bounds(canvasSize, width, height) }
            val viewportBounds by rememberUpdatedState<(Size) -> Rect> { size ->
                val (width, height) = checkNotNull(dimensions)
                viewport.bounds(size, width, height)
            }
            AndroidView(
                factory = { context ->
                    TextureView(context).apply {
                        surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                            private var surface: Surface? = null

                            override fun onSurfaceTextureAvailable(texture: SurfaceTexture, width: Int, height: Int) {
                                val target = Surface(texture)
                                surface = target
                                model.attach(target)
                            }

                            override fun onSurfaceTextureSizeChanged(texture: SurfaceTexture, width: Int, height: Int) = Unit
                            override fun onSurfaceTextureUpdated(texture: SurfaceTexture) = Unit

                            override fun onSurfaceTextureDestroyed(texture: SurfaceTexture): Boolean {
                                surface?.let(model::detach)
                                surface?.release()
                                surface = null
                                return true
                            }
                        }
                    }
                },
                modifier = Modifier.size(desktopWidth, desktopWidth / ratio).graphicsLayer {
                    scaleX = viewport.scale
                    scaleY = viewport.scale
                    translationX = (area?.center?.x ?: canvasSize.width / 2f) - canvasSize.width / 2f
                    translationY = (area?.center?.y ?: canvasSize.height / 2f) - canvasSize.height / 2f
                },
            )
            Box(Modifier.fillMaxSize().remoteInput(model, dimensions, model.inputMode, inputEnabled, keyboardFocus,
                keyboardEnabled, { viewportBounds(it) }, { size, gesture ->
                    if (dimensions != null) {
                        val fit = fittedDesktop(size, dimensions.first, dimensions.second)
                        viewport = viewport.zoom(size, fit, gesture.anchor, gesture.factor, gesture.pan)
                    }
                }, { size, pointer ->
                    if (dimensions != null && model.inputMode == InputMode.TRACKPAD) {
                        viewport = viewport.followPointer(size,
                            fittedDesktop(size, dimensions.first, dimensions.second), pointer, cursorMarginPx)
                    }
                }, { cursor }, { cursor = it }))
            if (keyboard == KeyboardMode.IME) {
                AndroidView(factory = { RemoteImeView(it).also { view -> imeView.value = view } },
                    modifier = Modifier.align(Alignment.BottomCenter).size(1.dp),
                    onRelease = { view -> view.close(); if (imeView.value == view) imeView.value = null },
                    update = { view ->
                        view.onCommit = model::commitText
                        view.onKey = model::key
                        view.onStroke = model::tapKey
                    })
            }
            if (model.inputMode == InputMode.TRACKPAD && dimensions != null && inputEnabled) {
                Canvas(Modifier.fillMaxSize()) {
                    val visibleDesktop = viewport.bounds(size, dimensions.first, dimensions.second)
                    val center = Offset(visibleDesktop.left + visibleDesktop.width * cursor.x,
                        visibleDesktop.top + visibleDesktop.height * cursor.y)
                    drawCircle(Color(0x99000000), 8.dp.toPx(), center, style = Stroke(3.dp.toPx()))
                    drawCircle(Color.White, 8.dp.toPx(), center, style = Stroke(1.dp.toPx()))
                }
            }
            if (dimensions == null) {
                Text(model.status, color = Color.White, modifier = Modifier.safeDrawingPadding().padding(16.dp))
            }
            if (model.connected) DesktopMenus(
                drawerOpen, onRight, verticalPosition, editingQuality || keyboard != null, model,
                place = { right, height -> onRight = right; verticalPosition = height },
                toggle = { drawerOpen = it },
                quality = { drawerOpen = false; editingQuality = true },
                keyboard = {
                    drawerOpen = false
                    setKeyboardMode(if (model.supportsTextInput) preferredKeyboard else KeyboardMode.STANDARD)
                },
                resetZoom = if (viewport.scale > 1f) ({ viewport = DesktopViewport() }) else null,
            )
        }
        keyboard?.let { mode ->
            RemoteKeyboard(model, mode, select = {
                model.releaseInput()
                preferredKeyboard = it
                setKeyboardMode(it)
            }, dismiss = { setKeyboardMode(null) })
        }
    }
    if (editingQuality) QualityDialog(model.quality, { editingQuality = false }) {
        model.quality = it
        model.applyQuality()
    }
}

@Composable
private fun DesktopMenus(
    drawerOpen: Boolean,
    onRight: Boolean,
    verticalPosition: Float,
    hideFloatingButton: Boolean,
    model: ViewerModel,
    place: (Boolean, Float) -> Unit,
    toggle: (Boolean) -> Unit,
    quality: () -> Unit,
    keyboard: () -> Unit,
    resetZoom: (() -> Unit)?,
) {
    Box(Modifier.fillMaxSize()) {
        AnimatedVisibility(drawerOpen, enter = fadeIn(), exit = fadeOut(), modifier = Modifier.fillMaxSize()) {
            Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.52f))
                .clickable(role = Role.Button, onClick = { toggle(false) })
                .semantics { contentDescription = "关闭远程菜单" })
        }
        BoxWithConstraints(Modifier.fillMaxSize().safeDrawingPadding()) {
            if (!drawerOpen && !hideFloatingButton) {
                FloatingMenuButton(onRight, verticalPosition, place) { toggle(true) }
            }
            val direction = if (onRight) 1 else -1
            AnimatedVisibility(drawerOpen,
                modifier = Modifier.align(if (onRight) Alignment.CenterEnd else Alignment.CenterStart),
                enter = slideInHorizontally { direction * it } + fadeIn(),
                exit = slideOutHorizontally { direction * it } + fadeOut(),
            ) {
                RemoteDrawer(model, Modifier.width(minOf(326.dp, (maxWidth - 34.dp).coerceAtLeast(0.dp))).fillMaxHeight(),
                    onRight, { toggle(false) }, quality, keyboard, resetZoom)
            }
        }
    }
}

@Composable
private fun BoxWithConstraintsScope.FloatingMenuButton(
    right: Boolean,
    fraction: Float,
    place: (Boolean, Float) -> Unit,
    open: () -> Unit,
) {
    val ball = 48.dp
    val edge = 10.dp
    val density = LocalDensity.current
    val maxX = with(density) { (maxWidth - ball - edge * 2).coerceAtLeast(0.dp).toPx() }
    val maxY = with(density) { (maxHeight - ball - edge * 2).coerceAtLeast(0.dp).toPx() }
    val margin = with(density) { edge.roundToPx() }
    var dragX by remember { mutableStateOf<Float?>(null) }
    var dragY by remember { mutableStateOf<Float?>(null) }
    val placement by rememberUpdatedState(place)
    val restingX by rememberUpdatedState(if (right) maxX else 0f)
    val restingY by rememberUpdatedState(fraction * maxY)
    val colors = MiuixTheme.colorScheme
    Box(
        Modifier.offset {
            IntOffset((dragX ?: restingX).roundToInt() + margin, (dragY ?: restingY).roundToInt() + margin)
        }
            .size(ball)
            .shadow(8.dp, CircleShape)
            .clip(CircleShape)
            .background(colors.primary)
            .border(1.dp, colors.onPrimary.copy(alpha = 0.30f), CircleShape)
            .clickable(role = Role.Button, onClick = open)
            .semantics { contentDescription = "打开远程菜单" }
            .pointerInput(maxX, maxY) {
                detectDragGestures(
                    onDragStart = { dragX = restingX; dragY = restingY },
                    onDragEnd = {
                        val x = dragX ?: restingX
                        val y = dragY ?: restingY
                        placement(x >= maxX / 2f, if (maxY > 0f) y / maxY else fraction)
                        dragX = null
                        dragY = null
                    },
                    onDragCancel = { dragX = null; dragY = null },
                ) { change, delta ->
                    change.consume()
                    dragX = ((dragX ?: restingX) + delta.x).coerceIn(0f, maxX)
                    dragY = ((dragY ?: restingY) + delta.y).coerceIn(0f, maxY)
                }
            },
        contentAlignment = Alignment.Center,
    ) {
        Canvas(Modifier.size(22.dp)) {
            val width = 2.dp.toPx()
            for (row in 1..3) {
                val y = size.height * row / 4
                drawLine(colors.onPrimary, Offset(3.dp.toPx(), y), Offset(size.width - 3.dp.toPx(), y), width, StrokeCap.Round)
            }
        }
    }
}

@Composable
private fun RemoteDrawer(
    model: ViewerModel,
    modifier: Modifier,
    onRight: Boolean,
    close: () -> Unit,
    quality: () -> Unit,
    keyboard: () -> Unit,
    resetZoom: (() -> Unit)?,
) {
    val colors = MiuixTheme.colorScheme
    val inner = 24.dp
    val shape = if (onRight) RoundedCornerShape(topStart = inner, bottomStart = inner)
        else RoundedCornerShape(topEnd = inner, bottomEnd = inner)
    MiuixSurface(
        modifier = modifier.shadow(12.dp, shape).pointerInput(Unit) {
            awaitPointerEventScope { while (true) awaitPointerEvent() }
        },
        shape = shape,
        color = colors.surface,
    ) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(18.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text("远程控制", fontSize = 22.sp, fontWeight = FontWeight.Bold, modifier = Modifier.semantics { heading() })
                    Text(model.status, color = colors.onSurfaceSecondary, fontSize = 12.sp)
                    if (model.hasAudioError) Text("远程声音不可用", color = colors.error, fontSize = 12.sp)
                }
                Button(onClick = close) { Text("收起") }
            }
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text("操作模式", fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
                    Row(Modifier.fillMaxWidth().selectableGroup(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        InputMode.entries.forEach { mode ->
                            val selected = model.inputMode == mode
                            val background = if (selected) colors.primaryContainer else colors.secondaryContainer
                            val foreground = if (selected) colors.onPrimaryContainer else colors.onSecondaryContainer
                            Column(
                                Modifier.weight(1f).clip(RoundedCornerShape(12.dp)).background(background)
                                    .selectable(selected, role = Role.RadioButton, onClick = { model.chooseInputMode(mode) })
                                    .padding(vertical = 12.dp, horizontal = 4.dp),
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                ModeIcon(mode, foreground)
                                Text(mode.label, color = foreground, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                            }
                        }
                    }
                    Text(model.inputMode.hint, color = colors.onSurfaceSecondary, fontSize = 12.sp)
                    val twoFingerHint = if (model.inputMode == InputMode.TRACKPAD) "双指捏合缩放 · 双指滑动滚动 · 双指轻点右键"
                        else "双指滑动滚动 · 双指轻点右键"
                    Text(twoFingerHint, color = colors.onSurfaceSecondary, fontSize = 12.sp)
                }
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(onClick = keyboard, modifier = Modifier.weight(1f), enabled = model.dimensions != null) { Text("键盘") }
                Button(onClick = quality, modifier = Modifier.weight(1f), enabled = model.dimensions != null) { Text("画质") }
            }
            if (resetZoom != null) Button(onClick = resetZoom, modifier = Modifier.fillMaxWidth()) { Text("重置画面缩放") }
            Button(onClick = model::toggleMute, modifier = Modifier.fillMaxWidth()) {
                Text(if (model.muted) "恢复声音" else "静音")
            }
            Button(onClick = model::disconnect, modifier = Modifier.fillMaxWidth()) {
                Text("断开连接", color = colors.error, fontWeight = FontWeight.Medium)
            }
        }
    }
}

@Composable
private fun ModeIcon(mode: InputMode, color: Color) {
    Canvas(Modifier.size(20.dp)) {
        val stroke = Stroke(1.6.dp.toPx(), cap = StrokeCap.Round)
        val unit = size.width / 20f
        if (mode == InputMode.TOUCH) {
            drawCircle(color, 3.5f * unit, center = Offset(10f, 7f) * unit, style = stroke)
            drawCircle(color, 7f * unit, center = Offset(10f, 7f) * unit, style = stroke)
            drawLine(color, Offset(10f, 9f) * unit, Offset(10f, 18f) * unit, stroke.width, StrokeCap.Round)
        } else {
            val arrow = Path().apply {
                moveTo(3f * unit, 2f * unit)
                lineTo(17f * unit, 11f * unit)
                lineTo(11f * unit, 12f * unit)
                lineTo(8f * unit, 18f * unit)
                close()
            }
            drawPath(arrow, color, style = stroke)
        }
    }
}
