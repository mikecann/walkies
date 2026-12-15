package com.mikecann.walkies.ui

import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathMeasure
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.mikecann.walkies.model.WhatsNewPage
import com.mikecann.walkies.model.WhatsNewTour
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * The What's new tour (WhatsNewSheet.swift): a cream sheet up from the bottom over the
 * dimmed map, a page per change, with its picture, "What's new" between gold sparkles,
 * what changed, and Next (Done on the last). ‹ goes back, Skip, Back, a swipe down or a
 * tap outside close it; swiping sideways turns the page. With animations off nothing moves.
 */
@Composable
fun WhatsNewSheet(tour: WhatsNewTour, startPage: Int = 0, onDismiss: () -> Unit) {
    val context = LocalContext.current
    val density = LocalDensity.current
    val scope = rememberCoroutineScope()
    val reduceMotion = remember {
        Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
    }
    var page by remember { mutableIntStateOf(startPage.coerceIn(0, tour.pages.lastIndex)) }
    var direction by remember { mutableFloatStateOf(1f) }
    var hasTurned by remember { mutableStateOf(false) }
    var isLeaving by remember { mutableStateOf(false) }
    var panelHeight by remember { mutableFloatStateOf(4000f) }
    val offsetY = remember { Animatable(4000f) }
    val veil = remember { Animatable(0f) }
    val sparkles = remember { Animatable(if (reduceMotion) 1f else 0f) }
    val slide = remember { Animatable(0f) }
    val isLast = page == tour.pages.lastIndex

    LaunchedEffect(Unit) {
        if (reduceMotion) {
            offsetY.snapTo(0f); veil.snapTo(1f); return@LaunchedEffect
        }
        delay(16)
        offsetY.snapTo(panelHeight * 1.02f)
        launch { veil.animateTo(1f, tween(300)) }
        launch { delay(260); sparkles.animateTo(1f, spring(dampingRatio = 0.45f, stiffness = Spring.StiffnessMediumLow)) }
        offsetY.animateTo(0f, tween(440, easing = CubicBezierEasing(0.2f, 0.87f, 0.31f, 1.04f)))
    }

    fun close() {
        if (isLeaving) return
        isLeaving = true
        if (reduceMotion) { onDismiss(); return }
        scope.launch {
            launch { offsetY.animateTo(offsetY.value + panelHeight * 0.25f, tween(170)) }
            veil.animateTo(0f, tween(170))
            onDismiss()
        }
    }

    fun turn(to: Int) {
        if (to !in tour.pages.indices || isLeaving) return
        direction = if (to < page) -1f else 1f
        hasTurned = true
        page = to
        if (!reduceMotion) scope.launch {
            slide.snapTo(1f)
            slide.animateTo(0f, tween(240))
        }
    }

    BackHandler { close() }
    Box(Modifier.fillMaxSize().alpha(if (isLeaving) veil.value else 1f), contentAlignment = Alignment.BottomCenter) {
        Box(
            Modifier
                .fillMaxSize()
                .alpha(veil.value)
                .background(Color(17 / 255f, 24 / 255f, 25 / 255f, 0.46f))
                .clickable(remember { MutableInteractionSource() }, indication = null) { close() },
        )
        val shape = RoundedCornerShape(topStart = 35.dp, topEnd = 35.dp)
        Box(Modifier.fillMaxSize().statusBarsPadding().padding(top = 12.dp), contentAlignment = Alignment.BottomCenter) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            modifier = Modifier
                .widthIn(max = 500.dp)
                .fillMaxWidth()
                .onSizeChanged { panelHeight = it.height.toFloat() }
                .offset { IntOffset(0, offsetY.value.roundToInt()) }
                .softShadow(shape, 15.dp, 4.dp, 0.26f, Walkies.cream)
                .background(Walkies.cream, shape)
                .clickable(remember { MutableInteractionSource() }, indication = null) {}
                .pointerInput(page, isLeaving) {
                    var total = Offset.Zero
                    detectDragGestures(
                        onDragStart = { total = Offset.Zero },
                        onDrag = { change, amount ->
                            change.consume()
                            total += amount
                            if (!reduceMotion && total.y > abs(total.x) && total.y > 0) scope.launch { offsetY.snapTo(total.y) }
                        },
                        onDragEnd = {
                            val swipe = with(density) { 35.dp.toPx() }
                            val down = with(density) { 44.dp.toPx() }
                            when {
                                abs(total.x) > abs(total.y) && abs(total.x) > swipe -> turn(page + if (total.x < 0) 1 else -1)
                                total.y > down -> { close(); return@detectDragGestures }
                            }
                            scope.launch { offsetY.animateTo(0f, tween(200)) }
                        },
                    )
                }
                .navigationBarsPadding()
                .padding(start = 22.dp, end = 22.dp, bottom = 12.dp),
        ) {
            Box(Modifier.padding(top = 10.dp).size(39.dp, 5.dp).background(GRAB, RoundedCornerShape(50)))
            // ‹, "1 of 4" and Skip.
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth().padding(horizontal = 0.dp).heightIn(min = 44.dp)) {
                Box(Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                    if (page > 0) {
                        BasicText(
                            "‹",
                            style = Type.title3.copy(fontSize = 31.sp, color = LINK, fontWeight = FontWeight.Medium),
                            modifier = Modifier
                                .clickable(role = Role.Button) { turn(page - 1) }
                                .semantics { contentDescription = "Previous change" }
                                .padding(horizontal = 4.dp),
                        )
                    }
                }
                BasicText(
                    "${page + 1} of ${tour.pages.size}",
                    style = Type.subheadline.copy(fontWeight = FontWeight.SemiBold, color = COUNTER, fontFeatureSettings = "tnum"),
                )
                Box(Modifier.weight(1f), contentAlignment = Alignment.CenterEnd) {
                    if (!isLast) {
                        BasicText(
                            "Skip",
                            style = Type.body.copy(fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = LINK),
                            modifier = Modifier.clickable(role = Role.Button) { close() }.padding(horizontal = 4.dp, vertical = 12.dp),
                        )
                    }
                }
            }
            val slideX = with(density) { 32.dp.toPx() } * direction * slide.value
            // With big text the middle scrolls, so Next or Done is always on screen.
            // Each page starts at its top.
            val scroll = rememberScrollState()
            LaunchedEffect(page) { scroll.scrollTo(0) }
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                modifier = Modifier.weight(1f, fill = false).verticalScroll(scroll),
            ) {
                Box(Modifier.padding(top = 2.dp).graphicsLayer { translationX = slideX; alpha = 1f - slide.value }) {
                    androidx.compose.runtime.key(page) {
                        WhatsNewArt(tour.pages[page].art, seed = page + 1L, delayS = if (hasTurned) 0.11 else 0.31, isAnimated = !reduceMotion)
                    }
                }
                // "What's new" between two pairs of gold sparkles.
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    modifier = Modifier.padding(top = 22.dp, bottom = 10.dp),
                ) {
                    Flourish(sparkles.value, mirrored = false)
                    BasicText(
                        "What’s new",
                        style = Type.title3.copy(fontFamily = roundedFont(), fontSize = 33.sp, fontWeight = FontWeight.Black, letterSpacing = (-1.4).sp),
                        modifier = Modifier.semantics { heading() },
                    )
                    Flourish(sparkles.value, mirrored = true)
                }
                // Every page's words underneath the one showing, so the box is as tall as the longest and Next stays put.
                Box(Modifier.fillMaxWidth().heightIn(min = 99.dp).graphicsLayer { translationX = slideX; alpha = 1f - slide.value }, contentAlignment = Alignment.TopCenter) {
                    for (other in tour.pages) PageWords(other.text, Modifier.alpha(0f))
                    PageWords(tour.pages[page].text, Modifier)
                }
            }
            StickerButton(onClick = { if (isLast) close() else turn(page + 1) }, modifier = Modifier.padding(top = 10.dp)) {
                BasicText(
                    if (isLast) "Done" else "Next",
                    style = Type.title3.copy(fontFamily = roundedFont(), fontWeight = FontWeight.ExtraBold, color = Color.White),
                )
            }
            tour.detailsUrl?.let { url ->
                BasicText(
                    "Full release notes ↗",
                    style = Type.body.copy(fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = LINK),
                    modifier = Modifier
                        .padding(top = 4.dp)
                        .clickable(role = Role.Button) { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                        .padding(12.dp),
                )
            }
        }
        }
    }
}

@Composable
private fun PageWords(text: String, modifier: Modifier) {
    BasicText(
        text,
        style = Type.body.copy(color = WORDS, textAlign = TextAlign.Center, lineHeight = 23.5.sp),
        modifier = modifier.fillMaxWidth().padding(horizontal = 4.dp),
    )
}

/** A big and a small gold sparkle beside the title, which pop in as the sheet comes up. */
@Composable
private fun Flourish(shown: Float, mirrored: Boolean) {
    Canvas(
        Modifier
            .requiredSize(35.dp, 34.dp)
            .graphicsLayer { scaleX = if (mirrored) -1f else 1f; rotationZ = if (mirrored) -9f else 0f }
            .semantics { },
    ) {
        val popScale = 0.2f + 0.8f * shown
        val pt = density
        fun star(x: Float, y: Float, w: Float) {
            val unit = w / 32f
            withTransform({
                translate(x * pt, y * pt)
                scale(popScale, popScale, pivot = Offset(w * pt / 2, w * 36 / 32 * pt / 2))
                scale(unit * pt, unit * pt, pivot = Offset.Zero)
            }) {
                val path = sparklePath()
                drawPath(path, GOLD.copy(alpha = min(1f, shown)))
                drawPath(path, GOLD_EDGE.copy(alpha = min(1f, shown)), style = Stroke(1.5f, join = StrokeJoin.Round))
            }
        }
        star(0f, 8.6f, 24f)
        star(21f, -2.7f, 13f)
    }
}

/** A four-pointed sparkle with curved sides, in a 32 by 36 box. */
private fun sparklePath() = Path().apply {
    moveTo(16f, 1f)
    quadraticTo(18f, 15f, 31f, 18f)
    quadraticTo(18f, 20f, 16f, 35f)
    quadraticTo(14f, 21f, 1f, 18f)
    quadraticTo(14f, 15f, 16f, 1f)
    close()
}

/**
 * A page's picture: the treasure map with its scene playing over it in the prototype's
 * 340 by 130 units (WhatsNewArt.swift), then the tile-clear sparkle burst from its marker.
 */
@Composable
private fun WhatsNewArt(art: WhatsNewPage.Art, seed: Long, delayS: Double, isAnimated: Boolean) {
    val map = assetImage("progress-cover-map")
    val marker = assetImage(
        when (art) {
            WhatsNewPage.Art.TrailToMap -> "icon-map"
            WhatsNewPage.Art.HexGrid -> "progress-spyglass"
            WhatsNewPage.Art.CloudsClearing -> "icon-walk"
            WhatsNewPage.Art.Request -> "icon-idea"
            WhatsNewPage.Art.TwoPhones -> "icon-map"
        },
    )
    var elapsed by remember { mutableStateOf(if (isAnimated) -delayS else Double.POSITIVE_INFINITY) }
    var startNs by remember { mutableLongStateOf(0L) }
    LaunchedEffect(Unit) {
        if (!isAnimated) return@LaunchedEffect
        while (elapsed < 2.0) {
            withFrameNanos { now ->
                if (startNs == 0L) startNs = now
                elapsed = (now - startNs) / 1e9 - delayS
            }
        }
        elapsed = Double.POSITIVE_INFINITY
    }
    val corner = RoundedCornerShape(20.dp)
    BoxWithConstraints(Modifier.fillMaxWidth().aspectRatio(340f / 130f)) {
        Canvas(
            Modifier
                .fillMaxSize()
                .softShadow(corner, 6.dp, 4.dp, 0.16f, Color.White)
                .clip(corner)
                .background(Color.White),
        ) {
            val unit = size.width / 340f
            scale(unit, unit, pivot = Offset.Zero) {
                if (map != null) {
                    drawImage(map, dstOffset = IntOffset(0, ((130 - 340) * 0.56f).roundToInt()), dstSize = IntSize(340, 340))
                }
                Scene.draw(this, art, elapsed, if (art == WhatsNewPage.Art.TwoPhones) null else marker)
            }
        }
        // The white die-cut edge.
        Box(Modifier.fillMaxSize().border(3.dp, Color.White, corner))
        val room = 120.dp
        Canvas(Modifier.requiredSize(maxWidth + room * 2, maxHeight + room * 2)) {
            val roomPx = room.toPx()
            val unit = (size.width - 2 * roomPx) / 340f
            Scene.listSparks(art).forEachIndexed { i, (point, atS) ->
                val t = elapsed - atS
                if (t >= 0 && t < 0.9) {
                    tileClearSparkles(Offset(point.x * unit + roomPx, point.y * unit + roomPx), t, seed * 31 + i)
                }
            }
        }
    }
}

/** The scenes, with the prototype's timings (WhatsNewScene in WhatsNewArt.swift). */
private object Scene {
    private val mapMarker = Marker(Offset(263.5f, 59.1f), 71.4f, 10f)
    private val spyglass = Marker(Offset(170f, 64.5f), 95.2f, -7f)
    private val shoe = Marker(Offset(253.3f, 46.9f), 78.2f, -16f)
    private val bulb = Marker(Offset(255f, 50.4f), 74.8f, -8f)
    private val phones = listOf(Offset(89f, 65f) to -8f, Offset(251f, 65f) to 8f)
    private const val MARKER_POP_S = 0.42
    private const val SPARK_S = 0.5

    private data class Marker(val centre: Offset, val width: Float, val degrees: Float)

    private fun pinGoesS(phone: Int) = 0.05 + phone * 0.37
    private fun tickPopS(phone: Int) = 0.16 + phone * 0.37

    private fun phonePoint(phone: Int, local: Offset): Offset {
        val (centre, degrees) = phones[phone]
        val a = Math.toRadians(degrees.toDouble())
        return Offset(
            centre.x + (local.x * cos(a) - local.y * sin(a)).toFloat(),
            centre.y + (local.x * sin(a) + local.y * cos(a)).toFloat(),
        )
    }

    fun listSparks(art: WhatsNewPage.Art): List<Pair<Offset, Double>> = when (art) {
        WhatsNewPage.Art.TrailToMap -> listOf(mapMarker.centre to SPARK_S)
        WhatsNewPage.Art.HexGrid -> listOf(spyglass.centre to SPARK_S)
        WhatsNewPage.Art.CloudsClearing -> listOf(shoe.centre to SPARK_S)
        WhatsNewPage.Art.Request -> listOf(bulb.centre to SPARK_S)
        WhatsNewPage.Art.TwoPhones -> phones.indices.map { phonePoint(it, Offset(0.5f, -8f)) to tickPopS(it) + 0.1 }
    }

    fun draw(scope: DrawScope, art: WhatsNewPage.Art, elapsed: Double, marker: ImageBitmap?) = with(scope) {
        when (art) {
            WhatsNewPage.Art.TrailToMap -> {
                trail(Path().apply {
                    moveTo(-8f, 102f)
                    cubicTo(62f, 119f, 47f, 22f, 104f, 29f)
                    cubicTo(161f, 36f, 145f, 124f, 217f, 86f)
                    quadraticTo(243f, 71f, 264f, 55f)
                }, elapsed)
                drawCircle(DOT, 7f, Offset(104f, 29f))
                drawCircle(Color.White, 7f, Offset(104f, 29f), style = Stroke(3f))
                marker(marker, mapMarker, progress(elapsed, MARKER_POP_S, 0.32))
            }
            WhatsNewPage.Art.HexGrid -> {
                val hex = Path().apply {
                    moveTo(0f, -24f); lineTo(21f, -12f); lineTo(21f, 12f); lineTo(0f, 24f); lineTo(-21f, 12f); lineTo(-21f, -12f); close()
                }
                val walked = setOf(12, 20, 21, 28, 29)
                for (i in 0 until 45) {
                    val row = i / 9
                    val column = i % 9
                    val shown = easeOut(progress(elapsed, 0.024 * column + 0.03 * row, 0.23)).toFloat()
                    val tileScale = 0.6f + 0.4f * shown
                    if (shown <= 0f) continue
                    withTransform({
                        translate(column * 42f + (row % 2) * 21f, row * 36f)
                        scale(tileScale, tileScale, pivot = Offset.Zero)
                    }) {
                        drawPath(hex, if (i in walked) WALKED_TILE else TILE, alpha = 0.7f * shown)
                        drawPath(hex, TILE_EDGE, alpha = 0.7f * shown, style = Stroke(1.4f))
                    }
                }
                marker(marker, spyglass, progress(elapsed, MARKER_POP_S, 0.32))
            }
            WhatsNewPage.Art.CloudsClearing -> {
                val cloud = Path().apply {
                    moveTo(-54f, 14f)
                    quadraticTo(-79f, -2f, -51f, -19f)
                    quadraticTo(-45f, -47f, -19f, -39f)
                    quadraticTo(6f, -76f, 29f, -39f)
                    quadraticTo(55f, -48f, 58f, -14f)
                    quadraticTo(90f, 14f, 44f, 17f)
                    close()
                }
                val away = (1 - easeOut(progress(elapsed, 0.0, 0.53))).toFloat()
                listOf(Triple(Offset(57f, 46f), 1f, 75f), Triple(Offset(306f, 130f), 1.25f, -75f)).forEach { (centre, puffScale, slide) ->
                    withTransform({
                        translate(centre.x + slide * away, centre.y)
                        scale(puffScale, puffScale, pivot = Offset.Zero)
                    }) {
                        drawPath(cloud, CLOUD)
                        drawPath(cloud, CLOUD_EDGE, style = Stroke(3f))
                    }
                }
                trail(Path().apply {
                    moveTo(-8f, 112f)
                    quadraticTo(53f, 61f, 106f, 82f)
                    quadraticTo(159f, 103f, 193f, 60f)
                    quadraticTo(227f, 17f, 248f, 47f)
                }, elapsed)
                marker(marker, shoe, progress(elapsed, MARKER_POP_S, 0.32))
            }
            WhatsNewPage.Art.TwoPhones -> {
                phone(0, elapsed)
                trail(Path().apply { moveTo(130f, 70f); quadraticTo(170f, 19f, 210f, 70f) }, elapsed)
                phone(1, elapsed)
            }
            WhatsNewPage.Art.Request -> {
                trail(Path().apply {
                    moveTo(-8f, 104f)
                    cubicTo(46f, 124f, 66f, 44f, 122f, 52f)
                    cubicTo(178f, 60f, 196f, 108f, 236f, 74f)
                }, elapsed)
                marker(marker, bulb, progress(elapsed, MARKER_POP_S, 0.32))
            }
        }
    }

    private fun DrawScope.phone(index: Int, elapsed: Double) {
        val (centre, degrees) = phones[index]
        withTransform({
            translate(centre.x, centre.y)
            rotate(degrees, pivot = Offset.Zero)
        }) {
            drawRoundRect(PHONE, Offset(-30f, -50f), androidx.compose.ui.geometry.Size(60f, 100f), androidx.compose.ui.geometry.CornerRadius(11f))
            drawRoundRect(SCREEN, Offset(-26f, -46f), androidx.compose.ui.geometry.Size(52f, 92f), androidx.compose.ui.geometry.CornerRadius(8f))
            drawRoundRect(PHONE, Offset(-10f, -44f), androidx.compose.ui.geometry.Size(20f, 5f), androidx.compose.ui.geometry.CornerRadius(3f))
            drawLine(SCREEN_LINES, Offset(-16f, 22f), Offset(16f, 22f), 4f, StrokeCap.Round)
            drawLine(SCREEN_LINES, Offset(-16f, 32f), Offset(6f, 32f), 4f, StrokeCap.Round)
            val pinLeft = (1 - progress(elapsed, pinGoesS(index), 0.175)).toFloat()
            if (pinLeft > 0) {
                drawPath(Path().apply { moveTo(0f, 12f); quadraticTo(-30f, -26f, 0f, -27f); quadraticTo(30f, -26f, 0f, 12f) }, PIN, alpha = pinLeft)
                drawCircle(Color.White, 5f, Offset(0f, -13f), alpha = pinLeft)
            }
            val (tickScale, opacity) = pop(progress(elapsed, tickPopS(index), 0.32))
            if (opacity > 0) {
                withTransform({
                    translate(0.5f, -8f)
                    scale(tickScale.toFloat(), tickScale.toFloat(), pivot = Offset.Zero)
                }) {
                    drawPath(
                        Path().apply { moveTo(-12.5f, 1f); lineTo(-3.5f, 9f); lineTo(12.5f, -9f) },
                        TICK, alpha = opacity.toFloat(), style = Stroke(6f, cap = StrokeCap.Round, join = StrokeJoin.Round),
                    )
                }
            }
        }
    }

    /** A trail drawing itself from its start. */
    private fun DrawScope.trail(path: Path, elapsed: Double) {
        val drawn = easeInOut(progress(elapsed, 0.0, 0.52)).toFloat()
        if (drawn <= 0f) return
        val measure = PathMeasure().apply { setPath(path, false) }
        val part = Path()
        measure.getSegment(0f, measure.length * drawn, part, true)
        drawPath(part, TRAIL, style = Stroke(5f, cap = StrokeCap.Round, join = StrokeJoin.Round))
    }

    /** One of Walkies' illustrated icons, tilted, with a soft shadow, popping in. */
    private fun DrawScope.marker(image: ImageBitmap?, marker: Marker, progress: Double) {
        image ?: return
        val (popScale, opacity) = pop(progress)
        if (opacity <= 0) return
        val w = marker.width.roundToInt()
        withTransform({
            translate(marker.centre.x, marker.centre.y)
            rotate(marker.degrees, pivot = Offset.Zero)
            scale(popScale.toFloat(), popScale.toFloat(), pivot = Offset.Zero)
        }) {
            drawImage(image, dstOffset = IntOffset(-w / 2, -w / 2 + 3), dstSize = IntSize(w, w), alpha = 0.3f * opacity.toFloat(), colorFilter = ColorFilter.tint(MARKER_SHADOW))
            drawImage(image, dstOffset = IntOffset(-w / 2, -w / 2), dstSize = IntSize(w, w), alpha = opacity.toFloat())
        }
    }

    private fun progress(elapsed: Double, start: Double, duration: Double) = min(1.0, max(0.0, (elapsed - start) / duration))
    private fun easeOut(x: Double) = 1 - (1 - x).pow(3)
    private fun easeInOut(x: Double) = if (x < 0.5) 4 * x * x * x else 1 - (-2 * x + 2).pow(3) / 2

    /** A pop: from small and clear, a little too big, then settling at full size. */
    private fun pop(x: Double): Pair<Double, Double> = when {
        x <= 0 -> 0.2 to 0.0
        x >= 1 -> 1.0 to 1.0
        x < 0.68 -> (0.2 + 0.94 * easeOut(x / 0.68)) to x / 0.68
        else -> (1.14 - 0.14 * easeInOut((x - 0.68) / 0.32)) to 1.0
    }
}

private val GRAB = Color(0.839f, 0.792f, 0.733f)
private val LINK = Color(0.631f, 0.235f, 0.153f)
private val COUNTER = Color(0.439f, 0.361f, 0.294f)
private val WORDS = Color(0.4f, 0.337f, 0.286f)
private val GOLD = Color(1f, 0.765f, 0.267f)
private val GOLD_EDGE = Color(0.796f, 0.471f, 0.133f)
private val TRAIL = Color(0.667f, 0.275f, 0.165f)
private val DOT = Color(0.659f, 0.298f, 0.173f)
private val TILE_EDGE = Color(0.459f, 0.255f, 0.11f)
private val WALKED_TILE = Color(1f, 0.945f, 0.745f)
private val TILE = Color(0.937f, 0.682f, 0.282f, 0.2f)
private val CLOUD = Color(1f, 0.988f, 0.949f)
private val CLOUD_EDGE = Color(0.957f, 0.902f, 0.784f)
private val PHONE = Color(0.341f, 0.224f, 0.137f)
private val SCREEN = Color(1f, 0.965f, 0.875f)
private val SCREEN_LINES = Color(0.8f, 0.722f, 0.6f)
private val PIN = Color(0.796f, 0.341f, 0.22f)
private val TICK = Color(0.133f, 0.471f, 0.392f)
private val MARKER_SHADOW = Color(0.416f, 0.267f, 0.012f)
