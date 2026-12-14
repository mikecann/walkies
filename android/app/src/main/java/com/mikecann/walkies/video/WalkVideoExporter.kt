package com.mikecann.walkies.video

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.location.Geocoder
import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Build
import androidx.core.content.FileProvider
import com.mikecann.walkies.BuildConfig
import com.mikecann.walkies.grid.Coordinate
import com.mikecann.walkies.grid.HexGrid
import com.mikecann.walkies.grid.WorldProjection
import com.mikecann.walkies.lore.LoreLibrary
import com.mikecann.walkies.map.CloudField
import com.mikecann.walkies.map.CloudPainter
import com.mikecann.walkies.map.CloudSprites
import com.mikecann.walkies.map.MapPoints
import com.mikecann.walkies.map.SplitMix64
import com.mikecann.walkies.model.WalkRecap
import com.mikecann.walkies.model.WalkVideoAudio
import com.mikecann.walkies.model.WalkVideoPlan
import com.mikecann.walkies.place.City
import com.mikecann.walkies.place.percentText
import com.mikecann.walkies.ui.Format
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale
import kotlin.coroutines.coroutineContext
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.log2
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Renders a Walkies [WalkRecap] into a shareable 9:16 H.264 + AAC `.mp4` story video
 * completely on-device (mirroring WalkVideoExporter.swift): sky-and-clouds logo intro,
 * country-to-street satellite zoom, clearing clouds, route & sparkles, secret sticker pop,
 * separate top Walkies brand banner, pure walk stats card, and Walkies' synthesized sounds.
 */
object WalkVideoExporter {
    data class Progress(val fraction: Float, val stage: String)

    data class Options(
        val cloudTheme: String = "clouds.classic",
        val celebrationStyle: String = "celebration.confetti",
        val hideStartAndFinish: Boolean = false,
    )

    private data class MapLayer(
        val zoom: Double,
        val bitmap: Bitmap,
        val minX: Double,
        val maxX: Double,
        val minY: Double,
        val maxY: Double,
    )

    private data class CloudHex(
        val key: String,
        val mercX: Double,
        val mercY: Double,
        val dx: Double,
        val dy: Double,
        val radiusMerc: Double,
        val variant: Int,
        val phase: Double,
    )

    private data class RoadLineMerc(
        val isRoad: Boolean,
        val points: List<Pair<Double, Double>>,
    )

    private data class IntroPuff(
        val x: Double,
        val y: Double,
        val size: Double,
        val variant: Int,
        val phase: Double,
        val dirX: Double,
        val dirY: Double,
        val delay: Double,
    )

    private class QueuedSample(val track: Int, val data: ByteArray, val ptsUs: Long, val flags: Int)

    suspend fun export(
        context: Context,
        recap: WalkRecap,
        others: List<City>,
        options: Options = Options(),
        onProgress: (Progress) -> Unit,
    ): File = withContext(Dispatchers.Default) {
        val route = recap.route.ifEmpty { recap.walk.points.map { it.coordinate } }
        require(route.size >= 2) { "This walk doesn't have enough GPS points to make a video." }

        onProgress(Progress(0.03f, "Preparing your walk…"))
        val fallbackPlace = if (recap.places.isEmpty()) {
            reverseGeocodeLabel(context, route[route.size / 2])
        } else {
            null
        }

        ensureActive()
        val plan = WalkVideoPlan.make(recap, fallbackPlaceLabel = fallbackPlace, hideStartAndFinish = options.hideStartAndFinish)

        onProgress(Progress(0.08f, "Loading satellite maps…"))
        val layers = fetchSnapshotPyramid(plan.zoomStops) { done, total ->
            onProgress(Progress(0.08f + 0.27f * done / max(1, total), "Loading satellite maps…"))
        }
        check(layers.isNotEmpty()) { "Couldn't load the satellite map. Check your connection and try again." }
        ensureActive()

        val appIcon = loadAssetBitmap(context, "images/icon-app.png")
        val stickerBitmaps = HashMap<String, Bitmap>()
        for (secret in recap.secrets) {
            loadStickerBitmap(context, secret.entry.id)?.let { stickerBitmaps[secret.entry.id] = it }
        }
        val roundedTypeface = runCatching {
            Typeface.createFromAsset(context.assets, "fonts/Nunito.ttf")
        }.getOrDefault(Typeface.DEFAULT)

        val outDir = File(context.cacheDir, "shared-videos").apply { mkdirs() }
        cleanOldExports(outDir)
        val outFile = File(outDir, "walkies-walk-${recap.walk.id}.mp4")
        if (outFile.exists()) outFile.delete()

        try {
            onProgress(Progress(0.36f, "Rendering video…"))
            renderAndEncode(
                recap = recap,
                others = others,
                plan = plan,
                layers = layers,
                options = options,
                appIcon = appIcon,
                stickerBitmaps = stickerBitmaps,
                roundedTypeface = roundedTypeface,
                outputFile = outFile,
                onProgress = onProgress,
            )
            onProgress(Progress(1f, "Ready to share"))
            outFile
        } catch (t: Throwable) {
            outFile.delete()
            throw t
        } finally {
            layers.forEach { if (!it.bitmap.isRecycled) it.bitmap.recycle() }
            appIcon?.let { if (!it.isRecycled) it.recycle() }
            stickerBitmaps.values.forEach { if (!it.isRecycled) it.recycle() }
        }
    }

    fun shareIntent(context: Context, videoFile: File): Intent {
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", videoFile)
        val send = Intent(Intent.ACTION_SEND).apply {
            type = "video/mp4"
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return Intent.createChooser(send, "Share walk video")
    }

    // MARK: Satellite pyramid

    private suspend fun fetchSnapshotPyramid(
        stops: List<WalkVideoPlan.ZoomStop>,
        onStep: (Int, Int) -> Unit,
    ): List<MapLayer> = coroutineScope {
        val total = stops.size
        var done = 0
        val lock = Any()
        stops.mapIndexed { idx, stop ->
            val isHero = idx == stops.lastIndex
            async(Dispatchers.IO) {
                val layer = fetchMapboxLayer(stop, isHero) ?: fetchEsriLayer(stop)
                val count = synchronized(lock) { ++done }
                onStep(count, total)
                layer
            }
        }.awaitAll().filterNotNull().sortedBy { it.zoom }
    }

    private fun fetchMapboxLayer(stop: WalkVideoPlan.ZoomStop, fullResolution: Boolean): MapLayer? {
        val token = BuildConfig.MAPBOX_ACCESS_TOKEN
        if (token.isBlank()) return null
        // Dive stops use 270x480@2x (540x960) for 4x faster fetches & lower RAM;
        // hero walk stop uses 540x960@2x (1080x1920).
        val reqW = if (fullResolution) 540 else 270
        val reqH = if (fullResolution) 960 else 480
        val zMb = max(0.5, min(20.0, stop.zoom - 1.0 - log2(WalkVideoPlan.WIDTH.toDouble() / reqW) - 0.14))
        val urlStr = String.format(
            Locale.US,
            "https://api.mapbox.com/styles/v1/mapbox/satellite-v9/static/%.6f,%.6f,%.3f,0/%dx%d@2x?access_token=%s&logo=false&attribution=false",
            stop.center.lon, stop.center.lat, zMb, reqW, reqH, token,
        )
        val bmp = downloadBitmap(urlStr) ?: return null
        val worldLogicalPx = 512.0 * 2.0.pow(zMb)
        val cx = WalkVideoPlan.mercatorX(stop.center.lon)
        val cy = WalkVideoPlan.mercatorY(stop.center.lat)
        val halfW = (reqW / worldLogicalPx) / 2.0
        val halfH = (reqH / worldLogicalPx) / 2.0
        return MapLayer(stop.zoom, bmp, cx - halfW, cx + halfW, cy - halfH, cy + halfH)
    }

    /** Tile-stitched Esri World Imagery fallback when Mapbox token is unset or offline for Mapbox. */
    private fun fetchEsriLayer(stop: WalkVideoPlan.ZoomStop): MapLayer? {
        val z = max(3, min(17, floor(stop.zoom).toInt()))
        val n = 1 shl z
        val cx = floor(WalkVideoPlan.mercatorX(stop.center.lon) * n).toInt()
        val cy = floor(WalkVideoPlan.mercatorY(stop.center.lat) * n).toInt()
        val cols = 5
        val rows = 7
        val x0 = cx - cols / 2
        val y0 = cy - rows / 2
        val stitched = Bitmap.createBitmap(cols * 256, rows * 256, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(stitched)
        var fetchedAny = false
        for (r in 0 until rows) {
            for (c in 0 until cols) {
                val tx = ((x0 + c) % n + n) % n
                val ty = max(0, min(n - 1, y0 + r))
                val tile = downloadBitmap("https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/$z/$ty/$tx")
                if (tile != null) {
                    canvas.drawBitmap(tile, (c * 256).toFloat(), (r * 256).toFloat(), null)
                    tile.recycle()
                    fetchedAny = true
                }
            }
        }
        if (!fetchedAny) {
            stitched.recycle()
            return null
        }
        return MapLayer(
            zoom = stop.zoom,
            bitmap = stitched,
            minX = x0.toDouble() / n,
            maxX = (x0 + cols).toDouble() / n,
            minY = y0.toDouble() / n,
            maxY = (y0 + rows).toDouble() / n,
        )
    }

    private fun downloadBitmap(urlStr: String): Bitmap? {
        var conn: HttpURLConnection? = null
        return try {
            conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
                connectTimeout = 10_000
                readTimeout = 15_000
                setRequestProperty("User-Agent", "WalkiesAndroid/1.0")
            }
            if (conn.responseCode != 200) return null
            conn.inputStream.use { BitmapFactory.decodeStream(it) }
        } catch (_: Throwable) {
            null
        } finally {
            conn?.disconnect()
        }
    }

    @Suppress("DEPRECATION")
    private fun reverseGeocodeLabel(context: Context, coord: Coordinate): String? {
        if (!Geocoder.isPresent()) return null
        return try {
            val geocoder = Geocoder(context, Locale.getDefault())
            val addresses = if (Build.VERSION.SDK_INT >= 33) {
                var result: List<android.location.Address>? = null
                val latch = java.util.concurrent.CountDownLatch(1)
                geocoder.getFromLocation(coord.lat, coord.lon, 1) {
                    result = it
                    latch.countDown()
                }
                latch.await(3, java.util.concurrent.TimeUnit.SECONDS)
                result
            } else {
                geocoder.getFromLocation(coord.lat, coord.lon, 1)
            }
            val addr = addresses?.firstOrNull() ?: return null
            val locality = addr.subLocality ?: addr.locality ?: addr.featureName.orEmpty()
            val detail = listOfNotNull(addr.adminArea, addr.countryName).filter { it.isNotBlank() }.joinToString(", ")
            WalkVideoPlan.formatGlobalPlace(locality, detail).takeIf { it.isNotBlank() }
        } catch (_: Throwable) {
            null
        }
    }

    private fun loadAssetBitmap(context: Context, path: String): Bitmap? = runCatching {
        context.assets.open(path).use { BitmapFactory.decodeStream(it) }
    }.getOrNull()

    private fun loadStickerBitmap(context: Context, entryId: String): Bitmap? {
        loadAssetBitmap(context, "images/sticker-$entryId.png")?.let { return it }
        val file = LoreLibrary.serverSticker(entryId) ?: return null
        return runCatching { BitmapFactory.decodeFile(file.path) }.getOrNull()
    }

    private fun cleanOldExports(dir: File) {
        val cutoff = System.currentTimeMillis() - 2 * 3600 * 1000L
        dir.listFiles()?.forEach { f ->
            if (f.name.startsWith("walkies-walk-") && f.extension == "mp4" && f.lastModified() < cutoff) {
                f.delete()
            }
        }
    }

    // MARK: Rendering & MediaCodec / MediaMuxer encoding

    private suspend fun renderAndEncode(
        recap: WalkRecap,
        others: List<City>,
        plan: WalkVideoPlan,
        layers: List<MapLayer>,
        options: Options,
        appIcon: Bitmap?,
        stickerBitmaps: Map<String, Bitmap>,
        roundedTypeface: Typeface,
        outputFile: File,
        onProgress: (Progress) -> Unit,
    ) {
        // Encode at crisp 720x1280 portrait HD (2.25x fewer pixels for YUV conversion & Canvas -> ~2.5x faster on Android!).
        val encWidth = 720
        val encHeight = 1280
        val cloudWidth = 360
        val cloudHeight = 640
        val fps = WalkVideoPlan.FPS

        // Cull distant suburbs, off-screen hexes, and off-screen dashed roads once up front.
        val finWorldPx = 256.0 * 2.0.pow(plan.zFinale)
        val visHalfMercX = (WalkVideoPlan.WIDTH * 1.4) / finWorldPx
        val visHalfMercY = (WalkVideoPlan.HEIGHT * 1.4) / finWorldPx

        fun mercatorBoxOverlapsVisible(west: Double, east: Double, south: Double, north: Double): Boolean {
            val minY = WalkVideoPlan.mercatorY(north)
            val maxY = WalkVideoPlan.mercatorY(south)
            if (maxY < plan.walkMercatorY - visHalfMercY || minY > plan.walkMercatorY + visHalfMercY) return false
            val cx = WalkVideoPlan.mercatorX((west + east) / 2.0)
            val halfSpan = max(0.0, (east - west) / 720.0)
            return abs(WalkVideoPlan.shortestMercatorDeltaX(cx, plan.walkMercatorX)) <= visHalfMercX + halfSpan
        }

        val touchedIds = recap.before.map { it.id }.toSet()
        val untouchedOthers = others.filter { city ->
            if (city.id in touchedIds) return@filter false
            val b = city.boundary.bounds
            mercatorBoxOverlapsVisible(b.west, b.east, b.south, b.north)
        }
        val beforeField = CloudField(untouchedOthers + recap.before)
        val sprites = CloudSprites.forTheme(options.cloudTheme)

        val revealTimeByKey = HashMap<String, Double>(plan.timedReveals.size)
        for (tr in plan.timedReveals) {
            revealTimeByKey["${tr.reveal.hex.q},${tr.reveal.hex.r}"] = tr.time
        }

        val worldSize = MapPoints.WORLD
        fun inVisibleMerc(mx: Double, my: Double): Boolean =
            abs(WalkVideoPlan.shortestMercatorDeltaX(mx, plan.walkMercatorX)) <= visHalfMercX &&
                abs(my - plan.walkMercatorY) <= visHalfMercY

        val cloudHexes = beforeField.puffs.mapNotNull { puff ->
            val mx = puff.x / worldSize
            val my = puff.y / worldSize
            if (!inVisibleMerc(mx, my)) return@mapNotNull null
            val key = "${puff.tile.q},${puff.tile.r}"
            val rng = SplitMix64(CloudField.hash(puff.tile).toLong())
            val radMerc = puff.radius / worldSize
            CloudHex(
                key = key,
                mercX = mx,
                mercY = my,
                dx = (rng.unit() - 0.5) * 0.25 * radMerc,
                dy = (rng.unit() - 0.5) * 0.25 * radMerc,
                radiusMerc = radMerc,
                variant = puff.variant % max(1, sprites.tops.size),
                phase = puff.phase,
            )
        }.toMutableList()
        val preClearings = ArrayList<Triple<Double, Double, Double>>()
        for (clr in beforeField.clearings) {
            val mx = clr.x / worldSize
            val my = clr.y / worldSize
            if (!inVisibleMerc(mx, my)) continue
            val coord = Coordinate(
                WalkVideoPlan.latFromMercatorY(my),
                WalkVideoPlan.lonFromMercatorX(mx),
            )
            if (plan.privacyMasks.isNotEmpty() && plan.isMasked(coord, paddingMeters = 75.0)) {
                val rng = SplitMix64(CloudField.hash(clr.tile).toLong())
                val radMerc = (clr.radius / CloudField.CLEARING * CloudField.SPREAD) / worldSize
                cloudHexes.add(
                    CloudHex(
                        key = "mask-${clr.tile.q},${clr.tile.r}",
                        mercX = mx,
                        mercY = my,
                        dx = (rng.unit() - 0.5) * 0.25 * radMerc,
                        dy = (rng.unit() - 0.5) * 0.25 * radMerc,
                        radiusMerc = radMerc,
                        variant = java.lang.Long.remainderUnsigned(rng.next(), max(1, sprites.tops.size).toLong()).toInt(),
                        phase = rng.unit() * 2.0 * PI,
                    ),
                )
            } else {
                preClearings.add(Triple(mx, my, clr.radius / worldSize))
            }
        }
        val roadLines = beforeField.lines.mapNotNull { line ->
            if (line.kind != com.mikecann.walkies.place.RoadLine.Kind.Road) return@mapNotNull null
            val count = line.points.size / 2
            if (count < 2) return@mapNotNull null
            val pts = (0 until count).map { i -> Pair(line.points[i * 2] / worldSize, line.points[i * 2 + 1] / worldSize) }
            var intersects = false
            for (i in 1 until pts.size) {
                val dx0 = WalkVideoPlan.shortestMercatorDeltaX(pts[i - 1].first, plan.walkMercatorX)
                val dx1 = WalkVideoPlan.shortestMercatorDeltaX(pts[i].first, plan.walkMercatorX)
                val y0 = pts[i - 1].second - plan.walkMercatorY
                val y1 = pts[i].second - plan.walkMercatorY
                if (max(dx0, dx1) >= -visHalfMercX && min(dx0, dx1) <= visHalfMercX &&
                    max(y0, y1) >= -visHalfMercY && min(y0, y1) <= visHalfMercY
                ) {
                    intersects = true
                    break
                }
            }
            if (!intersects) return@mapNotNull null
            RoadLineMerc(true, pts)
        }

        val routeMerc = plan.route.map { Pair(WalkVideoPlan.mercatorX(it.lon), WalkVideoPlan.mercatorY(it.lat)) }
        val routeMasked = if (plan.privacyMasks.isEmpty()) BooleanArray(0) else BooleanArray(plan.route.size) { plan.isMasked(plan.route[it]) }
        val cumDist = DoubleArray(routeMerc.size)
        for (i in 1 until routeMerc.size) {
            val dx = WalkVideoPlan.shortestMercatorDeltaX(routeMerc[i].first, routeMerc[i - 1].first)
            cumDist[i] = cumDist[i - 1] + hypot(dx, routeMerc[i].second - routeMerc[i - 1].second)
        }
        val totalMercLen = cumDist.lastOrNull() ?: 0.0
        val introPuffs = makeIntroPuffs()
        val pcm = WalkVideoAudio.synthesize(plan)
        val totalAudioFrames = pcm.size / WalkVideoAudio.CHANNELS

        var frameBitmap: Bitmap? = null
        var cloudBitmap: Bitmap? = null
        var finaleBgBitmap: Bitmap? = null
        var videoEncoder: MediaCodec? = null
        var audioEncoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false

        try {
            val fb = Bitmap.createBitmap(encWidth, encHeight, Bitmap.Config.ARGB_8888).also { frameBitmap = it }
            val frameCanvas = Canvas(fb)
            val cb = Bitmap.createBitmap(cloudWidth, cloudHeight, Bitmap.Config.ARGB_8888).also { cloudBitmap = it }
            val cloudCanvas = Canvas(cb)
            val argbPixels = IntArray(encWidth * encHeight)

            val vEnc = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC).also { videoEncoder = it }
            val supportedFormats = vEnc.codecInfo.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC).colorFormats
            val chosenColorFormat = when {
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible in supportedFormats ->
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar in supportedFormats ->
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Planar in supportedFormats ->
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Planar
                else -> MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible
            }
            val videoFormat = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, encWidth, encHeight).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, chosenColorFormat)
                setInteger(MediaFormat.KEY_BIT_RATE, 4_500_000)
                setInteger(MediaFormat.KEY_FRAME_RATE, fps)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            }
            vEnc.configure(videoFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            val negotiatedColorFormat = runCatching {
                vEnc.inputFormat.getInteger(MediaFormat.KEY_COLOR_FORMAT)
            }.getOrDefault(chosenColorFormat)
            vEnc.start()

            val audioFormat = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, WalkVideoAudio.SAMPLE_RATE, WalkVideoAudio.CHANNELS).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, 192_000)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
            }
            val aEnc = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC).also { audioEncoder = it }
            aEnc.configure(audioFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            aEnc.start()

            val outMuxer = MediaMuxer(outputFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4).also { muxer = it }
            var videoTrack = -1
            var audioTrack = -1
            val pendingSamples = ArrayList<QueuedSample>()
            val info = MediaCodec.BufferInfo()

            fun maybeStartMuxer() {
                if (!muxerStarted && videoTrack >= 0 && audioTrack >= 0) {
                    outMuxer.start()
                    muxerStarted = true
                    for (q in pendingSamples) {
                        val cleanFlags = q.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM.inv()
                        val bi = MediaCodec.BufferInfo().apply { set(0, q.data.size, q.ptsUs, cleanFlags) }
                        outMuxer.writeSampleData(q.track, ByteBuffer.wrap(q.data), bi)
                    }
                    pendingSamples.clear()
                }
            }

            fun drain(encoder: MediaCodec, isVideo: Boolean, endOfStream: Boolean) {
                while (true) {
                    val outIdx = encoder.dequeueOutputBuffer(info, if (endOfStream) 10_000L else 0L)
                    when {
                        outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> if (!endOfStream) return
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            val fmt = encoder.outputFormat
                            if (isVideo) videoTrack = outMuxer.addTrack(fmt) else audioTrack = outMuxer.addTrack(fmt)
                            maybeStartMuxer()
                        }
                        outIdx >= 0 -> {
                            val outBuf = encoder.getOutputBuffer(outIdx)
                            if (outBuf != null && info.size > 0 && (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                                val track = if (isVideo) videoTrack else audioTrack
                                outBuf.position(info.offset)
                                outBuf.limit(info.offset + info.size)
                                if (muxerStarted) {
                                    outMuxer.writeSampleData(track, outBuf, info)
                                } else if (track >= 0) {
                                    val bytes = ByteArray(info.size)
                                    outBuf.get(bytes)
                                    pendingSamples.add(QueuedSample(track, bytes, info.presentationTimeUs, info.flags))
                                }
                            }
                            encoder.releaseOutputBuffer(outIdx, false)
                            if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) return
                        }
                    }
                }
            }

            var audioOffsetFrames = 0
            val chunkFrames = 2048
            fun feedAudio(upToFrames: Int) {
                val target = min(upToFrames, totalAudioFrames)
                while (audioOffsetFrames < target) {
                    val inIdx = aEnc.dequeueInputBuffer(0L)
                    if (inIdx < 0) {
                        drain(aEnc, isVideo = false, endOfStream = false)
                        break
                    }
                    val buf = aEnc.getInputBuffer(inIdx)!!
                    buf.clear()
                    val maxChunk = min(chunkFrames, min(totalAudioFrames - audioOffsetFrames, buf.capacity() / (WalkVideoAudio.CHANNELS * 2)))
                    val byteBuf = ByteBuffer.allocate(maxChunk * WalkVideoAudio.CHANNELS * 2).order(ByteOrder.LITTLE_ENDIAN)
                    val startSample = audioOffsetFrames * WalkVideoAudio.CHANNELS
                    for (i in 0 until maxChunk * WalkVideoAudio.CHANNELS) {
                        byteBuf.putShort(pcm[startSample + i])
                    }
                    buf.put(byteBuf.array())
                    val ptsUs = audioOffsetFrames * 1_000_000L / WalkVideoAudio.SAMPLE_RATE
                    aEnc.queueInputBuffer(inIdx, 0, maxChunk * WalkVideoAudio.CHANNELS * 2, ptsUs, 0)
                    audioOffsetFrames += maxChunk
                    drain(aEnc, isVideo = false, endOfStream = false)
                }
            }

            val totalFrames = plan.totalFrames
            val finaleCacheTime = plan.walkEnd + 0.90
            val scaleX = encWidth.toFloat() / WalkVideoPlan.WIDTH
            val scaleY = encHeight.toFloat() / WalkVideoPlan.HEIGHT

            for (frame in 0 until totalFrames) {
                coroutineContext.ensureActive()
                val t = frame.toDouble() / fps
                frameCanvas.save()
                frameCanvas.scale(scaleX, scaleY)
                finaleBgBitmap = drawFrame(
                    t = t,
                    canvas = frameCanvas,
                    frameBitmap = fb,
                    cloudCanvas = cloudCanvas,
                    cloudBitmap = cb,
                    recap = recap,
                    plan = plan,
                    layers = layers,
                    cloudHexes = cloudHexes,
                    preClearings = preClearings,
                    roadLines = roadLines,
                    revealTimeByKey = revealTimeByKey,
                    routeMerc = routeMerc,
                    routeMasked = routeMasked,
                    cumDist = cumDist,
                    totalMercLen = totalMercLen,
                    sprites = sprites,
                    introPuffs = introPuffs,
                    appIcon = appIcon,
                    stickerBitmaps = stickerBitmaps,
                    roundedTypeface = roundedTypeface,
                    celebrationStyle = options.celebrationStyle,
                    cachedFinaleBg = finaleBgBitmap,
                    finaleCacheTime = finaleCacheTime,
                )
                frameCanvas.restore()

                val camZ = plan.camera(t).zoom
                for (i in 0 until max(0, layers.size - 2)) {
                    if (!layers[i].bitmap.isRecycled && camZ > layers[i + 1].zoom + 1.0) {
                        layers[i].bitmap.recycle()
                    }
                }

                fb.getPixels(argbPixels, 0, encWidth, 0, 0, encWidth, encHeight)
                var inIdx: Int
                while (true) {
                    coroutineContext.ensureActive()
                    inIdx = vEnc.dequeueInputBuffer(10_000L)
                    if (inIdx >= 0) break
                    drain(vEnc, isVideo = true, endOfStream = false)
                }
                val img = vEnc.getInputImage(inIdx)
                val ptsUs = frame * 1_000_000L / fps
                if (img != null) {
                    fillYuvImageFromArgb(img, argbPixels, encWidth, encHeight)
                    vEnc.queueInputBuffer(inIdx, 0, encWidth * encHeight * 3 / 2, ptsUs, 0)
                } else {
                    val buf = vEnc.getInputBuffer(inIdx)!!
                    if (negotiatedColorFormat == MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Planar) {
                        writeI420BufferFromArgb(buf, argbPixels, encWidth, encHeight)
                    } else {
                        writeNv12BufferFromArgb(buf, argbPixels, encWidth, encHeight)
                    }
                    vEnc.queueInputBuffer(inIdx, 0, encWidth * encHeight * 3 / 2, ptsUs, 0)
                }
                drain(vEnc, isVideo = true, endOfStream = false)

                // Interleave audio chunks in lockstep so muxer starts early and pendingSamples stays tiny.
                val desiredAudio = ((frame + 1).toDouble() / fps * WalkVideoAudio.SAMPLE_RATE).roundToInt()
                feedAudio(desiredAudio)

                if (frame % 8 == 0 || frame == totalFrames - 1) {
                    onProgress(Progress(0.36f + 0.58f * (frame + 1) / totalFrames, "Rendering video…"))
                }
            }

            // Signal end of video stream.
            var eosV: Int
            while (true) {
                coroutineContext.ensureActive()
                eosV = vEnc.dequeueInputBuffer(10_000L)
                if (eosV >= 0) break
                drain(vEnc, isVideo = true, endOfStream = false)
            }
            vEnc.queueInputBuffer(eosV, 0, 0, totalFrames * 1_000_000L / fps, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            drain(vEnc, isVideo = true, endOfStream = true)

            // Flush any remaining audio chunks + EOS.
            onProgress(Progress(0.95f, "Saving video…"))
            while (audioOffsetFrames < totalAudioFrames) {
                coroutineContext.ensureActive()
                var inIdx: Int
                while (true) {
                    coroutineContext.ensureActive()
                    inIdx = aEnc.dequeueInputBuffer(10_000L)
                    if (inIdx >= 0) break
                    drain(aEnc, isVideo = false, endOfStream = false)
                }
                val buf = aEnc.getInputBuffer(inIdx)!!
                buf.clear()
                val maxChunk = min(chunkFrames, min(totalAudioFrames - audioOffsetFrames, buf.capacity() / (WalkVideoAudio.CHANNELS * 2)))
                val byteBuf = ByteBuffer.allocate(maxChunk * WalkVideoAudio.CHANNELS * 2).order(ByteOrder.LITTLE_ENDIAN)
                val startSample = audioOffsetFrames * WalkVideoAudio.CHANNELS
                for (i in 0 until maxChunk * WalkVideoAudio.CHANNELS) {
                    byteBuf.putShort(pcm[startSample + i])
                }
                buf.put(byteBuf.array())
                val ptsUs = audioOffsetFrames * 1_000_000L / WalkVideoAudio.SAMPLE_RATE
                aEnc.queueInputBuffer(inIdx, 0, maxChunk * WalkVideoAudio.CHANNELS * 2, ptsUs, 0)
                audioOffsetFrames += maxChunk
                drain(aEnc, isVideo = false, endOfStream = false)
            }
            var eosA: Int
            while (true) {
                coroutineContext.ensureActive()
                eosA = aEnc.dequeueInputBuffer(10_000L)
                if (eosA >= 0) break
                drain(aEnc, isVideo = false, endOfStream = false)
            }
            aEnc.queueInputBuffer(eosA, 0, 0, totalAudioFrames * 1_000_000L / WalkVideoAudio.SAMPLE_RATE, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            drain(aEnc, isVideo = false, endOfStream = true)
        } catch (e: CancellationException) {
            throw e
        } finally {
            videoEncoder?.let { runCatching { it.stop() }; runCatching { it.release() } }
            audioEncoder?.let { runCatching { it.stop() }; runCatching { it.release() } }
            if (muxerStarted) runCatching { muxer?.stop() }
            muxer?.let { runCatching { it.release() } }
            frameBitmap?.let { if (!it.isRecycled) it.recycle() }
            cloudBitmap?.let { if (!it.isRecycled) it.recycle() }
            finaleBgBitmap?.let { if (!it.isRecycled) it.recycle() }
        }
    }

    /** Copies ARGB pixels into any YUV420Flexible [Image] layout (NV12, NV21, or I420) respecting strides. */
    private fun fillYuvImageFromArgb(image: Image, argb: IntArray, width: Int, height: Int) {
        val yPlane = image.planes[0]
        val uPlane = image.planes[1]
        val vPlane = image.planes[2]
        val yBuf = yPlane.buffer
        val uBuf = uPlane.buffer
        val vBuf = vPlane.buffer
        val yRowStride = yPlane.rowStride
        val yPixelStride = yPlane.pixelStride
        val uRowStride = uPlane.rowStride
        val uPixelStride = uPlane.pixelStride
        val vRowStride = vPlane.rowStride
        val vPixelStride = vPlane.pixelStride

        for (j in 0 until height) {
            val rowOff = j * width
            val yRow = j * yRowStride
            val uvRow = (j ushr 1) * uRowStride
            val vvRow = (j ushr 1) * vRowStride
            for (i in 0 until width) {
                val p = argb[rowOff + i]
                val r = (p ushr 16) and 0xFF
                val g = (p ushr 8) and 0xFF
                val b = p and 0xFF
                val y = ((66 * r + 129 * g + 25 * b + 128) shr 8) + 16
                yBuf.put(yRow + i * yPixelStride, y.coerceIn(0, 255).toByte())
                if ((j and 1) == 0 && (i and 1) == 0) {
                    val u = ((-38 * r - 74 * g + 112 * b + 128) shr 8) + 128
                    val v = ((112 * r - 94 * g - 18 * b + 128) shr 8) + 128
                    val uvCol = (i ushr 1) * uPixelStride
                    val vvCol = (i ushr 1) * vPixelStride
                    uBuf.put(uvRow + uvCol, u.coerceIn(0, 255).toByte())
                    vBuf.put(vvRow + vvCol, v.coerceIn(0, 255).toByte())
                }
            }
        }
    }

    private fun writeI420BufferFromArgb(buf: ByteBuffer, argb: IntArray, width: Int, height: Int) {
        buf.clear()
        val ySize = width * height
        val uOffset = ySize
        val vOffset = ySize + ySize / 4
        var uvIdx = 0
        for (j in 0 until height) {
            val rowOff = j * width
            for (i in 0 until width) {
                val p = argb[rowOff + i]
                val r = (p ushr 16) and 0xFF
                val g = (p ushr 8) and 0xFF
                val b = p and 0xFF
                val y = ((66 * r + 129 * g + 25 * b + 128) shr 8) + 16
                buf.put(rowOff + i, y.coerceIn(0, 255).toByte())
                if ((j and 1) == 0 && (i and 1) == 0) {
                    val u = ((-38 * r - 74 * g + 112 * b + 128) shr 8) + 128
                    val v = ((112 * r - 94 * g - 18 * b + 128) shr 8) + 128
                    buf.put(uOffset + uvIdx, u.coerceIn(0, 255).toByte())
                    buf.put(vOffset + uvIdx, v.coerceIn(0, 255).toByte())
                    uvIdx++
                }
            }
        }
    }

    private fun writeNv12BufferFromArgb(buf: ByteBuffer, argb: IntArray, width: Int, height: Int) {
        buf.clear()
        val uvOffset = width * height
        for (j in 0 until height) {
            val rowOff = j * width
            for (i in 0 until width) {
                val p = argb[rowOff + i]
                val r = (p ushr 16) and 0xFF
                val g = (p ushr 8) and 0xFF
                val b = p and 0xFF
                val y = ((66 * r + 129 * g + 25 * b + 128) shr 8) + 16
                buf.put(rowOff + i, y.coerceIn(0, 255).toByte())
                if ((j and 1) == 0 && (i and 1) == 0) {
                    val u = ((-38 * r - 74 * g + 112 * b + 128) shr 8) + 128
                    val v = ((112 * r - 94 * g - 18 * b + 128) shr 8) + 128
                    val idx = uvOffset + (j ushr 1) * width + i
                    buf.put(idx, u.coerceIn(0, 255).toByte())
                    buf.put(idx + 1, v.coerceIn(0, 255).toByte())
                }
            }
        }
    }

    // MARK: Per-frame Canvas drawing (matching iOS WalkVideoExporter.swift)

    private fun makeIntroPuffs(): List<IntroPuff> {
        val rng = SplitMix64(202_612L)
        val out = ArrayList<IntroPuff>()
        val w = WalkVideoPlan.WIDTH.toDouble()
        val h = WalkVideoPlan.HEIGHT.toDouble()
        for (row in 0 until 7) {
            for (col in 0 until 5) {
                val bx = -60.0 + col * 300.0 + (rng.unit() - 0.5) * 140.0
                val by = -60.0 + row * 330.0 + (rng.unit() - 0.5) * 130.0
                val dx = bx - w / 2.0
                val dy = by - h / 2.0
                val len = max(1.0, hypot(dx, dy))
                val dirX = (if (dx >= 0) 1.0 else -1.0) * (0.7 + 0.5 * abs(dx) / (w / 2.0))
                val dirY = (dy / len) * 0.45
                out.add(
                    IntroPuff(
                        x = bx, y = by,
                        size = 470.0 + rng.unit() * 270.0,
                        variant = java.lang.Long.remainderUnsigned(rng.next(), CloudSprites.COUNT.toLong()).toInt(),
                        phase = rng.unit() * 2.0 * PI,
                        dirX = dirX, dirY = dirY,
                        delay = rng.unit() * 0.14,
                    ),
                )
            }
        }
        return out
    }

    private fun drawFrame(
        t: Double,
        canvas: Canvas,
        frameBitmap: Bitmap,
        cloudCanvas: Canvas,
        cloudBitmap: Bitmap,
        recap: WalkRecap,
        plan: WalkVideoPlan,
        layers: List<MapLayer>,
        cloudHexes: List<CloudHex>,
        preClearings: List<Triple<Double, Double, Double>>,
        roadLines: List<RoadLineMerc>,
        revealTimeByKey: Map<String, Double>,
        routeMerc: List<Pair<Double, Double>>,
        routeMasked: BooleanArray,
        cumDist: DoubleArray,
        totalMercLen: Double,
        sprites: CloudSprites,
        introPuffs: List<IntroPuff>,
        appIcon: Bitmap?,
        stickerBitmaps: Map<String, Bitmap>,
        roundedTypeface: Typeface,
        celebrationStyle: String,
        cachedFinaleBg: Bitmap?,
        finaleCacheTime: Double,
    ): Bitmap? {
        val w = WalkVideoPlan.WIDTH.toFloat()
        val h = WalkVideoPlan.HEIGHT.toFloat()
        val cam = plan.camera(t)
        val progress = plan.routeProgress(t)
        var finaleBg = cachedFinaleBg

        // Skip drawing the underlying map & clouds while the intro sky curtain is 100% opaque.
        val introOpaque = t < plan.introPartStart - 0.02
        if (!introOpaque) {
            if (t >= finaleCacheTime && finaleBg != null && !finaleBg.isRecycled) {
                canvas.drawBitmap(finaleBg, null, RectF(0f, 0f, w, h), Paint(Paint.FILTER_BITMAP_FLAG))
            } else {
                canvas.drawColor(Color.rgb(13, 42, 48))

                // 1. Multi-zoom satellite pyramid.
                val bmpPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
                for ((idx, layer) in layers.withIndex()) {
                    if (layer.bitmap.isRecycled) continue
                    val centerMercX = WalkVideoPlan.wrapMercatorX((layer.minX + layer.maxX) / 2.0)
                    val spanW = (layer.maxX - layer.minX) * cam.worldPixels
                    val cx = cam.screenX(centerMercX)
                    val l = (cx - spanW / 2.0).toFloat()
                    val r = (cx + spanW / 2.0).toFloat()
                    val top = cam.screenY(layer.minY).toFloat()
                    val b = cam.screenY(layer.maxY).toFloat()
                    if (r - l < 80f || b - top < 80f) continue
                    val isCoarsest = idx == 0
                    val isFinest = idx == layers.lastIndex
                    val covers = l <= 4f && top <= 4f && r >= w - 4f && b >= h - 4f
                    if (!isCoarsest && !isFinest && !covers) continue
                    val alpha = if (isCoarsest) {
                        1.0
                    } else {
                        val prevZ = layers[idx - 1].zoom
                        val start = if (isFinest) layer.zoom - 1.2 else prevZ + (layer.zoom - prevZ) * 0.55
                        WalkVideoPlan.clamp((cam.zoom - start) / 0.65, 0.0, 1.0)
                    }
                    if (alpha <= 0.01) continue
                    bmpPaint.alpha = (alpha * 255).roundToInt()
                    canvas.drawBitmap(layer.bitmap, null, RectF(l, top, r, b), bmpPaint)
                }
                bmpPaint.alpha = 255

                // 2. Walkies 2-pass clouds (half-res offscreen bitmap).
                val cloudAlpha = WalkVideoPlan.clamp((cam.zoom - (plan.zWalk - 4.2)) / 1.4, 0.0, 1.0)
                if (cloudAlpha > 0.01 && cloudHexes.isNotEmpty()) {
                    drawClouds(t, cam, canvas, cloudCanvas, cloudBitmap, cloudAlpha, cloudHexes, preClearings, roadLines, revealTimeByKey, plan, sprites)
                }

                // 2b. High-altitude beacon during country/state dive.
                if (cam.zoom < plan.zWalk - 2.3 && t > plan.introPartStart) {
                    val fadeIn = WalkVideoPlan.clamp((t - (plan.introPartStart + 0.12)) / 0.35, 0.0, 1.0)
                    val fadeOut = 1.0 - WalkVideoPlan.clamp((cam.zoom - (plan.zWalk - 3.9)) / 1.4, 0.0, 1.0)
                    val ba = fadeIn * fadeOut
                    if (ba > 0.01) {
                        drawHighAltitudeBeacon(
                            canvas,
                            cam.screenX(plan.walkMercatorX).toFloat(),
                            cam.screenY(plan.walkMercatorY).toFloat(),
                            plan.placeTitle, t, ba, roundedTypeface,
                        )
                    }
                }

                // 3. Route + secret map pins.
                if (progress > 0.001 && routeMerc.size >= 2) {
                    drawRoute(canvas, cam, plan, routeMerc, routeMasked, cumDist, totalMercLen, progress, t, plan.walkEnd)
                }
                for (ts in plan.timedSecrets) {
                    if (t >= ts.end - 0.15) {
                        val pinScale = WalkVideoPlan.springOut((t - (ts.end - 0.15)) / 0.4)
                        drawSecretMapPin(canvas, cam.screenX(ts.secret.coordinate).toFloat(), cam.screenY(ts.secret.coordinate).toFloat(), pinScale.toFloat())
                    }
                }

                // 4. Vignette.
                drawVignette(canvas, w, h)

                if (t >= finaleCacheTime && finaleBg == null) {
                    finaleBg = frameBitmap.copy(Bitmap.Config.ARGB_8888, false)
                }
            }
        }

        // Tile sparkle bursts + tile count.
        var tilesShown = 0
        var lastPopAge = 99.0
        for ((idx, tr) in plan.timedReveals.withIndex()) {
            if (t >= tr.time) {
                tilesShown++
                val age = t - tr.time
                if (age < lastPopAge) lastPopAge = age
                if (!introOpaque && age < 0.9) {
                    drawSparkleBurst(canvas, cam.screenX(tr.reveal.coordinate).toFloat(), cam.screenY(tr.reveal.coordinate).toFloat(), age, (idx + 1).toLong())
                }
            }
        }

        // 5. Live walk HUD.
        val hudIn = WalkVideoPlan.springOut(WalkVideoPlan.clamp((t - (plan.walkStart - 0.35)) / 0.45, 0.0, 1.0))
        val hudInOp = WalkVideoPlan.clamp((t - (plan.walkStart - 0.35)) / 0.25, 0.0, 1.0)
        val hudOutOp = 1.0 - WalkVideoPlan.easeOutCubic(WalkVideoPlan.clamp((t - (plan.walkEnd - 0.05)) / 0.30, 0.0, 1.0))
        val hudOp = hudInOp * hudOutOp
        if (hudOp > 0.01) {
            val liftY = ((1.0 - hudIn) * -28.0 - (1.0 - hudOutOp) * 20.0).toFloat()
            drawTopLiveHud(canvas, plan.placeTitle, tilesShown, lastPopAge, recap.elapsed(progress), liftY, hudOp, roundedTypeface)
            drawBottomWatermark(canvas, appIcon, hudOp, roundedTypeface)
        }

        // 6. Mid-walk Secret Found overlay.
        plan.activeSecret(t)?.let { active ->
            drawSecretPopOverlay(canvas, active, stickerBitmaps[active.secret.entry.id], t, roundedTypeface)
        }

        // 7. Finale: separate top dark-ink Walkies brand banner + pure stats card.
        if (t >= plan.walkEnd + 0.12) {
            val finAge = t - (plan.walkEnd + 0.12)
            drawFinaleTopBrandBanner(canvas, appIcon, finAge, roundedTypeface)
            drawFinaleStatsCard(canvas, recap, plan, stickerBitmaps, finAge, roundedTypeface)
        }

        // 8. Intro cloud curtain + Walkies logo.
        if (t < plan.introPartStart + 0.82) {
            drawIntroCurtain(canvas, t, plan, introPuffs, sprites, appIcon, roundedTypeface)
        }

        // 9. Celebrations (confetti / bubbles / fireworks).
        for ((i, ts) in plan.timedSecrets.withIndex()) {
            if (t >= ts.start && t < ts.start + 2.4) {
                drawCelebrationBurst(canvas, celebrationStyle, t - ts.start, (i + 1).toLong() * 7919L)
            }
        }
        if (t >= plan.walkEnd + 0.15 && t < plan.walkEnd + 2.55) {
            drawCelebrationBurst(canvas, celebrationStyle, t - (plan.walkEnd + 0.15), 42_791L)
        }
        return finaleBg
    }

    private fun drawClouds(
        t: Double,
        cam: WalkVideoPlan.CameraState,
        dest: Canvas,
        cloudCanvas: Canvas,
        cloudBitmap: Bitmap,
        alpha: Double,
        cloudHexes: List<CloudHex>,
        preClearings: List<Triple<Double, Double, Double>>,
        roadLines: List<RoadLineMerc>,
        revealTimeByKey: Map<String, Double>,
        plan: WalkVideoPlan,
        sprites: CloudSprites,
    ) {
        val w = WalkVideoPlan.WIDTH.toDouble()
        val h = WalkVideoPlan.HEIGHT.toDouble()
        val sx = cloudBitmap.width.toFloat() / WalkVideoPlan.WIDTH
        val sy = cloudBitmap.height.toFloat() / WalkVideoPlan.HEIGHT
        val wp = cam.worldPixels
        val revealDur = 0.78

        cloudCanvas.drawColor(Color.TRANSPARENT, PorterDuff.Mode.CLEAR)
        cloudCanvas.save()
        cloudCanvas.scale(sx, sy)
        val p = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)

        class Placed(val variant: Int, val rect: RectF, val fade: Float)
        val placed = ArrayList<Placed>(cloudHexes.size)
        for (hex in cloudHexes) {
            var fade = 1.0
            var expand = 1.0
            val revT = revealTimeByKey[hex.key]
            if (revT != null && t >= revT) {
                val age = t - revT
                if (age >= revealDur) continue
                val e = WalkVideoPlan.easeOutCubic(age / revealDur)
                fade = 1.0 - e
                expand = 1.0 + 0.52 * e
            }
            val cx = cam.screenX(hex.mercX + hex.dx)
            val cy = cam.screenY(hex.mercY + hex.dy)
            val rad = hex.radiusMerc * wp * expand
            if (cx + rad < -80 || cx - rad > w + 80 || cy + rad < -80 || cy - rad > h + 80) continue
            val driftX = sin(t * 0.55 + hex.phase) * 0.05 * rad
            val driftY = cos(t * 0.45 + hex.phase * 1.7) * 0.045 * rad
            val swell = 1.0 + 0.035 * sin(t * 0.75 + hex.phase * 2.3)
            val sz = (rad * 2.1 * swell).toFloat()
            val left = (cx + driftX - sz / 2f).toFloat()
            val top = (cy + driftY - sz / 2f).toFloat()
            placed.add(Placed(hex.variant, RectF(left, top, left + sz, top + sz), fade.toFloat()))
        }

        // Pass 1: shadows + undersides.
        for (item in placed) {
            p.alpha = (item.fade * 165).roundToInt()
            val sr = RectF(item.rect).apply { offset(width() * 0.12f, height() * 0.14f) }
            cloudCanvas.drawBitmap(sprites.shadows[item.variant], null, sr, p)
        }
        for (item in placed) {
            p.alpha = (item.fade * 255).roundToInt()
            cloudCanvas.drawBitmap(sprites.bases[item.variant], null, item.rect, p)
        }
        // Pass 2: sunlit tops.
        for (item in placed) {
            p.alpha = (item.fade * 255).roundToInt()
            cloudCanvas.drawBitmap(sprites.tops[item.variant], null, item.rect, p)
        }

        // Pass 3: faint dashed hidden roads clipped to clouds, strictly culled to screen bounds.
        val roadAlpha = 0.34 * WalkVideoPlan.clamp((cam.zoom - (plan.zWalk - 2.0)) / 1.2, 0.0, 1.0)
        if (roadAlpha > 0.01 && roadLines.isNotEmpty()) {
            val rp = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                style = Paint.Style.STROKE
                strokeCap = Paint.Cap.ROUND
                strokeWidth = 3.2f
                color = Color.argb((roadAlpha * 255).roundToInt(), 92, 115, 153)
                pathEffect = DashPathEffect(floatArrayOf(12f, 14f), 0f)
                xfermode = PorterDuffXfermode(PorterDuff.Mode.SRC_ATOP)
            }
            val roadPath = Path()
            var segCount = 0
            for (road in roadLines) {
                if (!road.isRoad || road.points.size < 2) continue
                var px = cam.screenX(road.points[0].first).toFloat()
                var py = cam.screenY(road.points[0].second).toFloat()
                for (i in 1 until road.points.size) {
                    val cx = cam.screenX(road.points[i].first).toFloat()
                    val cy = cam.screenY(road.points[i].second).toFloat()
                    if (max(px, cx) >= -40f && min(px, cx) <= w + 40f && max(py, cy) >= -40f && min(py, cy) <= h + 40f) {
                        roadPath.moveTo(px, py)
                        roadPath.lineTo(cx, cy)
                        segCount++
                    }
                    px = cx; py = cy
                }
            }
            if (segCount > 0) cloudCanvas.drawPath(roadPath, rp)
        }

        // Pass 4: soft radial erasers (DST_OUT).
        val erasePaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply {
            xfermode = PorterDuffXfermode(PorterDuff.Mode.DST_OUT)
        }
        for ((cxM, cyM, rM) in preClearings) {
            val cx = cam.screenX(cxM).toFloat()
            val cy = cam.screenY(cyM).toFloat()
            val r = (rM * wp * 1.12).toFloat()
            if (cx + r < -40 || cx - r > w + 40 || cy + r < -40 || cy - r > h + 40) continue
            cloudCanvas.drawBitmap(sprites.eraser, null, RectF(cx - r, cy - r, cx + r, cy + r), erasePaint)
        }
        val hexRadiusMerc = HexGrid.SIZE / (2.0 * PI * WorldProjection.radius)
        for (tr in plan.timedReveals) {
            if (t < tr.time) continue
            val grow = 0.32 + 0.68 * WalkVideoPlan.easeOutCubic((t - tr.time) / 0.52)
            val cx = cam.screenX(tr.reveal.coordinate).toFloat()
            val cy = cam.screenY(tr.reveal.coordinate).toFloat()
            val r = (hexRadiusMerc * CloudField.CLEARING * wp * 1.15 * grow).toFloat()
            cloudCanvas.drawBitmap(sprites.eraser, null, RectF(cx - r, cy - r, cx + r, cy + r), erasePaint)
        }
        cloudCanvas.restore()

        val compPaint = Paint(Paint.FILTER_BITMAP_FLAG).apply { this.alpha = (alpha * 255).roundToInt() }
        dest.drawBitmap(cloudBitmap, null, RectF(0f, 0f, w.toFloat(), h.toFloat()), compPaint)
    }

    private fun drawRoute(
        canvas: Canvas,
        cam: WalkVideoPlan.CameraState,
        plan: WalkVideoPlan,
        routeMerc: List<Pair<Double, Double>>,
        routeMasked: BooleanArray,
        cumDist: DoubleArray,
        totalMercLen: Double,
        progress: Double,
        t: Double,
        walkEnd: Double,
    ) {
        val target = progress * totalMercLen
        val path = Path()
        val hasMasks = routeMasked.isNotEmpty()
        var headX = 0f
        var headY = 0f
        var hasHead = false
        var penDown = false

        if (!hasMasks || !routeMasked[0]) {
            headX = cam.screenX(routeMerc[0].first).toFloat()
            headY = cam.screenY(routeMerc[0].second).toFloat()
            path.moveTo(headX, headY)
            hasHead = true
            penDown = true
        }

        for (i in 1 until routeMerc.size) {
            if (cumDist[i] <= target || totalMercLen <= 0.0) {
                if (hasMasks && routeMasked[i]) {
                    penDown = false
                    hasHead = false
                    continue
                }
                headX = cam.screenX(routeMerc[i].first).toFloat()
                headY = cam.screenY(routeMerc[i].second).toFloat()
                if (penDown) path.lineTo(headX, headY) else { path.moveTo(headX, headY); penDown = true }
                hasHead = true
            } else {
                val seg = cumDist[i] - cumDist[i - 1]
                val f = if (seg > 0) (target - cumDist[i - 1]) / seg else 0.0
                val dx = WalkVideoPlan.shortestMercatorDeltaX(routeMerc[i].first, routeMerc[i - 1].first)
                val mx = WalkVideoPlan.wrapMercatorX(routeMerc[i - 1].first + dx * f)
                val my = routeMerc[i - 1].second + (routeMerc[i].second - routeMerc[i - 1].second) * f
                val interpCoord = Coordinate(WalkVideoPlan.latFromMercatorY(my), WalkVideoPlan.lonFromMercatorX(mx))
                if (hasMasks && plan.isMasked(interpCoord)) {
                    hasHead = false
                } else {
                    headX = cam.screenX(mx).toFloat()
                    headY = cam.screenY(my).toFloat()
                    if (penDown) path.lineTo(headX, headY) else path.moveTo(headX, headY)
                    hasHead = true
                }
                break
            }
        }
        if (path.isEmpty) return

        val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        stroke.color = Color.argb(230, 255, 255, 255)
        stroke.strokeWidth = 22f
        canvas.drawPath(path, stroke)

        stroke.color = Color.argb(158, 13, 31, 41)
        stroke.strokeWidth = 15.5f
        canvas.drawPath(path, stroke)

        stroke.color = CloudPainter.TEAL
        stroke.strokeWidth = 11.5f
        canvas.drawPath(path, stroke)

        if (hasHead && t < walkEnd + 0.25) {
            val dotFade = if (t <= walkEnd) 1.0 else 1.0 - WalkVideoPlan.clamp((t - walkEnd) / 0.25, 0.0, 1.0)
            val pulse = (t * 1.1) % 1.0
            val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                style = Paint.Style.STROKE
                strokeWidth = 6f
                color = Color.argb(((0.55 * (1.0 - pulse) * dotFade) * 255).roundToInt(), 255, 120, 46)
            }
            canvas.drawCircle(headX, headY, (22.0 + pulse * 36.0).toFloat(), ringPaint)

            val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.argb((dotFade * 255).roundToInt(), 255, 255, 255)
                setShadowLayer(12f, 0f, 4f, Color.argb(80, 0, 0, 0))
            }
            canvas.drawCircle(headX, headY, 22f, dotPaint)
            dotPaint.clearShadowLayer()
            dotPaint.color = Color.argb((dotFade * 255).roundToInt(), 255, 120, 46)
            canvas.drawCircle(headX, headY, 14.5f, dotPaint)
        }
    }

    private fun drawSparkleBurst(canvas: Canvas, ox: Float, oy: Float, age: Double, seed: Long) {
        val life = 0.9
        if (age < 0 || age >= life) return
        val rng = SplitMix64(seed * 2_654_435_761L)
        val fade = 1.0 - age / life
        val ring = (22.0 + 135.0 * (1.0 - (1.0 - age / life).pow(3.0))).toFloat()
        val rp = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = max(1f, (6.0 * fade).toFloat())
            color = Color.argb((0.78 * fade * 255).roundToInt(), 255, 255, 255)
        }
        canvas.drawOval(RectF(ox - ring, oy - ring * 0.72f, ox + ring, oy + ring * 0.72f), rp)

        val fp = Paint(Paint.ANTI_ALIAS_FLAG)
        for (i in 0 until 16) {
            val angle = rng.unit() * 2.0 * PI
            val speed = 110.0 + rng.unit() * 195.0
            val x = ox + (cos(angle) * speed * age).toFloat()
            val y = oy + (sin(angle) * speed * age * 0.76 + 90.0 * age * age).toFloat()
            val r = ((if (i < 6) 10.0 + rng.unit() * 9.0 else 5.5 + rng.unit() * 5.5) * (0.6 + 0.4 * fade)).toFloat()
            val a = (fade * 255).roundToInt()
            fp.color = when {
                i < 6 -> Color.argb(a, 255, 255, 255)
                i % 2 == 0 -> Color.argb(a, 255, 120, 46)
                else -> Color.argb(a, 255, 209, 77)
            }
            canvas.drawCircle(x, y, r, fp)
        }
    }

    private fun drawSecretMapPin(canvas: Canvas, x: Float, y: Float, scale: Float) {
        if (scale <= 0.01f) return
        canvas.save()
        canvas.translate(x, y)
        canvas.scale(scale, scale)
        val p = Paint(Paint.ANTI_ALIAS_FLAG)
        p.color = Color.WHITE
        p.setShadowLayer(12f, 0f, 4f, Color.argb(72, 0, 0, 0))
        canvas.drawCircle(0f, 0f, 26f, p)
        p.clearShadowLayer()
        p.color = ORANGE
        canvas.drawCircle(0f, 0f, 19f, p)
        val star = Path()
        for (i in 0 until 10) {
            val a = i * PI / 5.0 - PI / 2.0
            val r = if (i % 2 == 0) 11.5 else 5.2
            val sx = (cos(a) * r).toFloat()
            val sy = (sin(a) * r).toFloat()
            if (i == 0) star.moveTo(sx, sy) else star.lineTo(sx, sy)
        }
        star.close()
        p.color = Color.WHITE
        canvas.drawPath(star, p)
        canvas.restore()
    }

    private fun drawHighAltitudeBeacon(canvas: Canvas, x: Float, y: Float, label: String, t: Double, alpha: Double, tf: Typeface) {
        val aInt = (alpha * 255).roundToInt()
        val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
        for (k in 0 until 2) {
            val pulse = (t * 0.95 + k * 0.5) % 1.0
            ringPaint.strokeWidth = (6.0 * (1.0 - pulse * 0.4)).toFloat()
            ringPaint.color = Color.argb(((0.72 * (1.0 - pulse) * alpha) * 255).roundToInt(), 255, 120, 46)
            canvas.drawCircle(x, y, (22.0 + pulse * 86.0).toFloat(), ringPaint)
        }
        drawHexPin(canvas, x, y, 28f, 6f, aInt)

        val tp = textPaint(tf, 30f, INK, bold = true).apply { this.alpha = aInt }
        val tw = tp.measureText(label)
        val pw = min(WalkVideoPlan.WIDTH - 96f, tw + 48f)
        val ph = 64f
        val px = max(48f, min(WalkVideoPlan.WIDTH - pw - 48f, x - pw / 2f))
        val py = max(120f, y - 114f)
        val rect = RectF(px, py, px + pw, py + ph)
        drawStickerCard(canvas, rect, ph / 2f, CREAM, 5f, aInt)
        canvas.drawText(label, rect.centerX() - tw / 2f, rect.centerY() - (tp.descent() + tp.ascent()) / 2f, tp)
    }

    private fun drawIntroCurtain(
        canvas: Canvas,
        t: Double,
        plan: WalkVideoPlan,
        introPuffs: List<IntroPuff>,
        sprites: CloudSprites,
        appIcon: Bitmap?,
        tf: Typeface,
    ) {
        val w = WalkVideoPlan.WIDTH.toFloat()
        val h = WalkVideoPlan.HEIGHT.toFloat()
        val partP = WalkVideoPlan.clamp((t - plan.introPartStart) / 0.82, 0.0, 1.0)
        val skyAlpha = 1.0 - WalkVideoPlan.easeOutCubic(partP / 0.52)
        if (skyAlpha > 0.005) {
            val sp = Paint().apply {
                shader = LinearGradient(
                    0f, 0f, 0f, h,
                    intArrayOf(Color.rgb(94, 185, 245), Color.rgb(157, 215, 250), Color.rgb(212, 238, 255)),
                    floatArrayOf(0f, 0.52f, 1f),
                    Shader.TileMode.CLAMP,
                )
                alpha = (skyAlpha * 255).roundToInt()
            }
            canvas.drawRect(0f, 0f, w, h, sp)
        }

        class Placed(val variant: Int, val rect: RectF, val fade: Float)
        val placed = ArrayList<Placed>()
        for (p in introPuffs) {
            val localP = WalkVideoPlan.easeInOutCubic(WalkVideoPlan.clamp((partP - p.delay) / max(0.01, 1.0 - p.delay), 0.0, 1.0))
            val fade = 1.0 - localP.pow(1.35)
            if (fade <= 0.01) continue
            val dx = sin(t * 0.8 + p.phase) * 18.0 + p.dirX * localP * 760.0
            val dy = cos(t * 0.65 + p.phase * 1.4) * 12.0 + p.dirY * localP * 540.0
            val sz = (p.size * (1.0 + 0.42 * localP)).toFloat()
            val left = (p.x + dx - sz / 2f).toFloat()
            val top = (p.y + dy - sz / 2f).toFloat()
            placed.add(Placed(p.variant % max(1, sprites.tops.size), RectF(left, top, left + sz, top + sz), fade.toFloat()))
        }
        val cp = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        for (item in placed) {
            cp.alpha = (item.fade * 210).roundToInt()
            canvas.drawBitmap(sprites.bases[item.variant], null, item.rect, cp)
        }
        for (item in placed) {
            cp.alpha = (item.fade * 255).roundToInt()
            canvas.drawBitmap(sprites.tops[item.variant], null, item.rect, cp)
        }

        val popIn = WalkVideoPlan.springOut(WalkVideoPlan.clamp(t / 0.48, 0.0, 1.0))
        val fadeOut = 1.0 - WalkVideoPlan.easeOutCubic(WalkVideoPlan.clamp((t - (plan.introPartStart - 0.06)) / 0.42, 0.0, 1.0))
        val op = WalkVideoPlan.clamp(t / 0.16, 0.0, 1.0) * fadeOut
        if (op <= 0.01) return
        val aInt = (op * 255).roundToInt()
        val sc = ((0.78 + 0.22 * popIn) * (1.0 + 0.14 * (1.0 - fadeOut))).toFloat()

        canvas.save()
        canvas.translate(w / 2f, h / 2f - 40f)
        canvas.scale(sc, sc)
        drawRoundedIcon(canvas, appIcon, RectF(-112f, -230f, 112f, -6f), 54f, 10f, aInt)
        val wm = textPaint(tf, 112f, INK, bold = true).apply { alpha = aInt }
        val wmW = wm.measureText("Walkies")
        canvas.drawText("Walkies", -wmW / 2f, 118f, wm)
        drawPlacePill(canvas, 0f, 170f, plan.placeTitle, 33f, aInt, tf)
        canvas.restore()
    }

    private fun drawTopLiveHud(
        canvas: Canvas,
        placeTitle: String,
        tilesShown: Int,
        lastPopAge: Double,
        elapsed: Double,
        liftY: Float,
        alpha: Double,
        tf: Typeface,
    ) {
        val w = WalkVideoPlan.WIDTH.toFloat()
        val aInt = (alpha * 255).roundToInt()
        canvas.save()
        canvas.translate(0f, liftY)
        drawPlacePill(canvas, w / 2f, 124f, placeTitle, 34f, aInt, tf)

        val rowY = 224f
        val pillH = 94f
        val numP = textPaint(tf, 52f, ORANGE, bold = true).apply { this.alpha = aInt }
        val lblP = textPaint(tf, 32f, Color.argb((alpha * 175).roundToInt(), 59, 49, 43), bold = true)
        val numStr = "+$tilesShown "
        val lblStr = if (tilesShown == 1) "tile" else "tiles"
        val tileTextW = numP.measureText(numStr) + lblP.measureText(lblStr)
        val tileW = tileTextW + 68f

        val clkP = textPaint(tf, 52f, INK, bold = true).apply { this.alpha = aInt }
        val clkStr = Format.duration(elapsed)
        val clkTextW = clkP.measureText(clkStr)
        val clkW = clkTextW + 68f

        val gap = 20f
        val startX = (w - (tileW + gap + clkW)) / 2f
        val bump = if (lastPopAge < 0.24) sin(lastPopAge / 0.24 * PI) * 0.11 else 0.0

        val tileRect = RectF(startX, rowY, startX + tileW, rowY + pillH)
        canvas.save()
        canvas.translate(tileRect.centerX(), tileRect.centerY())
        canvas.scale((1.0 + bump).toFloat(), (1.0 + bump).toFloat())
        val localTile = RectF(-tileW / 2f, -pillH / 2f, tileW / 2f, pillH / 2f)
        drawStickerCard(canvas, localTile, pillH / 2f, CREAM, 7f, aInt)
        val baseY = -(numP.descent() + numP.ascent()) / 2f
        canvas.drawText(numStr, -tileTextW / 2f, baseY, numP)
        canvas.drawText(lblStr, -tileTextW / 2f + numP.measureText(numStr), baseY, lblP)
        canvas.restore()

        val clkRect = RectF(startX + tileW + gap, rowY, startX + tileW + gap + clkW, rowY + pillH)
        drawStickerCard(canvas, clkRect, pillH / 2f, CREAM, 7f, aInt)
        canvas.drawText(clkStr, clkRect.centerX() - clkTextW / 2f, clkRect.centerY() - (clkP.descent() + clkP.ascent()) / 2f, clkP)
        canvas.restore()
    }

    private fun drawBottomWatermark(canvas: Canvas, appIcon: Bitmap?, alpha: Double, tf: Typeface) {
        val w = WalkVideoPlan.WIDTH.toFloat()
        val h = WalkVideoPlan.HEIGHT.toFloat()
        val aInt = (alpha * 255).roundToInt()
        val tp = textPaint(tf, 30f, INK, bold = true).apply { this.alpha = aInt }
        val tw = tp.measureText("Walkies")
        val pw = 46f + 14f + tw + 44f
        val ph = 72f
        val rect = RectF((w - pw) / 2f, h - 112f - ph, (w + pw) / 2f, h - 112f)
        drawStickerCard(canvas, rect, ph / 2f, CREAM, 5f, aInt)
        drawRoundedIcon(canvas, appIcon, RectF(rect.left + 14f, rect.centerY() - 23f, rect.left + 60f, rect.centerY() + 23f), 12f, 0f, aInt)
        canvas.drawText("Walkies", rect.left + 74f, rect.centerY() - (tp.descent() + tp.ascent()) / 2f, tp)
    }

    private fun drawSecretPopOverlay(canvas: Canvas, secret: WalkVideoPlan.TimedSecret, sticker: Bitmap?, t: Double, tf: Typeface) {
        val w = WalkVideoPlan.WIDTH.toFloat()
        val h = WalkVideoPlan.HEIGHT.toFloat()
        val inP = WalkVideoPlan.springOut((t - secret.start) / 0.42)
        val outP = if (t > secret.end - 0.28) WalkVideoPlan.easeInOutCubic((t - (secret.end - 0.28)) / 0.32) else 0.0
        val sc = ((0.35 + 0.65 * inP) * (1.0 - 0.45 * outP)).toFloat()
        val op = WalkVideoPlan.clamp((t - secret.start) / 0.16, 0.0, 1.0) * (1.0 - outP)
        if (op <= 0.01) return
        val aInt = (op * 255).roundToInt()

        canvas.drawColor(Color.argb((0.32 * op * 255).roundToInt(), 16, 26, 30))
        canvas.save()
        canvas.translate(w / 2f, h / 2f - 60f)
        canvas.scale(sc, sc)

        // Rotating sunburst.
        canvas.save()
        canvas.translate(0f, -90f)
        canvas.rotate(((t - secret.start) * 24.0).toFloat())
        val rayPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb((0.42 * op * 255).roundToInt(), 255, 214, 108) }
        val rays = 16
        for (i in 0 until rays) {
            val a0 = i.toDouble() / rays * 2.0 * PI
            val a1 = (i + 0.46) / rays * 2.0 * PI
            val r = 330f
            val path = Path().apply {
                moveTo(0f, 0f)
                lineTo((cos(a0) * r).toFloat(), (sin(a0) * r).toFloat())
                lineTo((cos(a1) * r).toFloat(), (sin(a1) * r).toFloat())
                close()
            }
            canvas.drawPath(path, rayPaint)
        }
        canvas.restore()

        val artRect = RectF(-215f, -305f, 215f, 125f)
        if (sticker != null) {
            val bp = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply { alpha = aInt }
            canvas.drawBitmap(sticker, null, aspectFit(sticker.width, sticker.height, artRect), bp)
        } else {
            val cp = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(aInt, 255, 120, 46) }
            canvas.drawCircle(artRect.centerX(), artRect.centerY(), 150f, cp)
        }

        val ebP = textPaint(tf, 27f, BURNT, bold = true).apply { alpha = aInt; letterSpacing = 0.08f }
        val titleP = textPaint(tf, 46f, INK, bold = true).apply { alpha = aInt }
        val ebW = ebP.measureText("SECRET FOUND")
        val tW = min(720f, titleP.measureText(secret.secret.entry.title))
        val cardW = max(ebW, tW) + 96f
        val cardH = 148f
        val cardRect = RectF(-cardW / 2f, 155f, cardW / 2f, 155f + cardH)
        drawStickerCard(canvas, cardRect, 40f, CREAM, 7f, aInt)
        canvas.drawText("SECRET FOUND", -ebW / 2f, cardRect.top + 52f, ebP)
        val clippedTitle = ellipsize(secret.secret.entry.title, titleP, 720f)
        canvas.drawText(clippedTitle, -titleP.measureText(clippedTitle) / 2f, cardRect.top + 114f, titleP)
        canvas.restore()
    }

    private fun drawFinaleTopBrandBanner(canvas: Canvas, appIcon: Bitmap?, finAge: Double, tf: Typeface) {
        val w = WalkVideoPlan.WIDTH.toFloat()
        val drop = WalkVideoPlan.springOut(finAge / 0.56)
        val op = WalkVideoPlan.clamp(finAge / 0.24, 0.0, 1.0)
        if (op <= 0.01) return
        val aInt = (op * 255).roundToInt()

        canvas.save()
        canvas.translate(0f, ((1.0 - drop) * -80.0).toFloat())
        val bannerRect = RectF(62f, 112f, w - 62f, 238f)
        drawStickerCard(canvas, bannerRect, 40f, Color.rgb(44, 36, 32), 7f, aInt)

        val iconRect = RectF(bannerRect.left + 22f, bannerRect.centerY() - 42f, bannerRect.left + 106f, bannerRect.centerY() + 42f)
        drawRoundedIcon(canvas, appIcon, iconRect, 20f, 4f, aInt)

        val titleP = textPaint(tf, 42f, Color.WHITE, bold = true).apply { alpha = aInt }
        val urlP = textPaint(tf, 24f, Color.rgb(255, 147, 87), bold = true).apply { alpha = aInt }
        val textX = iconRect.right + 20f
        canvas.drawText("Walkies", textX, bannerRect.top + 58f, titleP)
        canvas.drawText("walkies.mikecann.app", textX, bannerRect.top + 98f, urlP)

        // Right badge: clean crisp white pill ("Free · No ads" / "iOS & Android").
        val badgeW = 228f
        val badgeH = 74f
        val badgeRect = RectF(bannerRect.right - 24f - badgeW, bannerRect.centerY() - badgeH / 2f, bannerRect.right - 24f, bannerRect.centerY() + badgeH / 2f)
        val bp = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(aInt, 255, 255, 255) }
        canvas.drawRoundRect(badgeRect, 22f, 22f, bp)

        val smallP = textPaint(tf, 17f, Color.argb((op * 185).roundToInt(), 29, 29, 31), bold = true)
        val bigP = textPaint(tf, 26f, Color.argb(aInt, 29, 29, 31), bold = true)
        val s1 = "Free · No ads"
        val s2 = "iOS & Android"
        canvas.drawText(s1, badgeRect.centerX() - smallP.measureText(s1) / 2f, badgeRect.top + 28f, smallP)
        canvas.drawText(s2, badgeRect.centerX() - bigP.measureText(s2) / 2f, badgeRect.top + 58f, bigP)
        canvas.restore()
    }

    private fun drawFinaleStatsCard(
        canvas: Canvas,
        recap: WalkRecap,
        plan: WalkVideoPlan,
        stickerBitmaps: Map<String, Bitmap>,
        finAge: Double,
        tf: Typeface,
    ) {
        val w = WalkVideoPlan.WIDTH.toFloat()
        val h = WalkVideoPlan.HEIGHT.toFloat()
        val rise = WalkVideoPlan.springOut(finAge / 0.62)
        val op = WalkVideoPlan.clamp(finAge / 0.24, 0.0, 1.0)
        if (op <= 0.01) return
        val aInt = (op * 255).roundToInt()

        val hasSecret = recap.secrets.isNotEmpty()
        val primaryPlace = recap.places.firstOrNull()
        val hasPlace = primaryPlace != null

        var cardH = 340f
        if (hasSecret) cardH += 136f
        if (hasPlace) cardH += 134f
        val cardRect = RectF(62f, h - 92f - cardH, w - 62f, h - 92f)

        canvas.save()
        canvas.translate(0f, ((1.0 - rise) * 180.0).toFloat())
        drawStickerCard(canvas, cardRect, 56f, CREAM, 8f, aInt)

        var y = cardRect.top + 58f
        val innerX = cardRect.left + 42f
        val innerW = cardRect.width() - 84f

        val ebP = textPaint(tf, 23f, BURNT, bold = true).apply { alpha = aInt; letterSpacing = 0.05f }
        val ebText = ellipsize("${plan.placeTitle.uppercase(Locale.getDefault())} · ${plan.timeOfDayLabel.uppercase(Locale.getDefault())}", ebP, innerW)
        canvas.drawText(ebText, cardRect.centerX() - ebP.measureText(ebText) / 2f, y, ebP)
        y += 82f

        val countP = WalkVideoPlan.easeOutCubic((finAge - 0.14) / 0.55)
        val shownNum = (countP * recap.newTiles).roundToInt()
        val heroP = textPaint(tf, 80f, INK, bold = true).apply { alpha = aInt }
        if (recap.newTiles == 0) {
            val s = "Walk done"
            canvas.drawText(s, cardRect.centerX() - heroP.measureText(s) / 2f, y, heroP)
        } else {
            val plusP = textPaint(tf, 80f, ORANGE, bold = true).apply { alpha = aInt }
            val rest = "$shownNum new ${if (recap.newTiles == 1) "tile" else "tiles"}"
            val totalW = plusP.measureText("+") + heroP.measureText(rest)
            val sx = cardRect.centerX() - totalW / 2f
            canvas.drawText("+", sx, y, plusP)
            canvas.drawText(rest, sx + plusP.measureText("+"), y, heroP)
        }
        y += 42f

        val subP = textPaint(tf, 28f, Color.argb((op * 166).roundToInt(), 59, 49, 43), bold = false)
        val subText = ellipsize(plan.headline, subP, innerW)
        canvas.drawText(subText, cardRect.centerX() - subP.measureText(subText) / 2f, y, subP)
        y += 32f

        val divP = Paint().apply { color = Color.argb((op * 24).roundToInt(), 59, 49, 43) }
        canvas.drawRect(innerX, y, innerX + innerW, y + 2f, divP)
        y += 18f

        val thirdVal = recap.walk.steps?.let { java.text.NumberFormat.getIntegerInstance().format(it) } ?: "${recap.secrets.size}"
        val thirdLbl = if (recap.walk.steps != null) "Steps" else if (recap.secrets.size == 1) "Secret" else "Secrets"
        val cols = listOf(
            Format.distance(recap.walk.distance) to "Distance",
            Format.duration(recap.walk.duration()) to "Time",
            thirdVal to thirdLbl,
        )
        val colW = innerW / 3f
        val valP = textPaint(tf, 44f, INK, bold = true).apply { alpha = aInt }
        val lblP = textPaint(tf, 24f, Color.argb((op * 145).roundToInt(), 59, 49, 43), bold = false)
        for ((i, col) in cols.withIndex()) {
            val cx = innerX + i * colW + colW / 2f
            canvas.drawText(col.first, cx - valP.measureText(col.first) / 2f, y + 42f, valP)
            canvas.drawText(col.second, cx - lblP.measureText(col.second) / 2f, y + 76f, lblP)
            if (i < 2) canvas.drawRect(innerX + (i + 1) * colW, y + 10f, innerX + (i + 1) * colW + 2f, y + 76f, divP)
        }
        y += 96f
        canvas.drawRect(innerX, y, innerX + innerW, y + 2f, divP)
        y += 22f

        val firstSecret = recap.secrets.firstOrNull()
        if (firstSecret != null) {
            val chipRect = RectF(innerX, y, innerX + innerW, y + 112f)
            val cp = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb((op * 138).roundToInt(), 234, 219, 192) }
            canvas.drawRoundRect(chipRect, 28f, 28f, cp)
            val artRect = RectF(chipRect.left + 22f, chipRect.centerY() - 42f, chipRect.left + 106f, chipRect.centerY() + 42f)
            stickerBitmaps[firstSecret.entry.id]?.let { bmp ->
                val bp = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply { alpha = aInt }
                canvas.drawBitmap(bmp, null, aspectFit(bmp.width, bmp.height, artRect), bp)
            }
            val sEbP = textPaint(tf, 21f, BURNT, bold = true).apply { alpha = aInt; letterSpacing = 0.06f }
            val sTiP = textPaint(tf, 32f, INK, bold = true).apply { alpha = aInt }
            val extra = if (recap.secrets.size > 1) " (+${recap.secrets.size - 1} more)" else ""
            val titleTxt = ellipsize(firstSecret.entry.title + extra, sTiP, chipRect.right - artRect.right - 40f)
            canvas.drawText("SECRET FOUND", artRect.right + 20f, chipRect.top + 44f, sEbP)
            canvas.drawText(titleTxt, artRect.right + 20f, chipRect.top + 84f, sTiP)
            y += 136f
        }

        if (primaryPlace != null) {
            val barP = WalkVideoPlan.easeOutCubic((finAge - 0.35) / 0.95)
            val shown = primaryPlace.before + (primaryPlace.after - primaryPlace.before) * barP
            val pNameP = textPaint(tf, 33f, INK, bold = true).apply { alpha = aInt }
            val pPctP = textPaint(tf, 37f, ORANGE, bold = true).apply { alpha = aInt }
            val pctStr = shown.percentText
            canvas.drawText(primaryPlace.name, innerX, y + 32f, pNameP)
            canvas.drawText(pctStr, innerX + innerW - pPctP.measureText(pctStr), y + 32f, pPctP)
            y += 50f

            val trackP = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(aInt, 234, 219, 192) }
            canvas.drawRoundRect(RectF(innerX, y, innerX + innerW, y + 18f), 9f, 9f, trackP)
            val fillW = max(18f, innerW * WalkVideoPlan.clamp(shown, 0.0, 1.0).toFloat())
            val fillP = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(aInt, 255, 120, 46) }
            canvas.drawRoundRect(RectF(innerX, y, innerX + fillW, y + 18f), 9f, 9f, fillP)
            y += 46f

            val delta = String.format(Locale.US, "%.1f", max(0.0, (primaryPlace.after - primaryPlace.before) * 100.0))
            val footP = textPaint(tf, 24f, Color.argb((op * 148).roundToInt(), 59, 49, 43), bold = false)
            canvas.drawText("+$delta% this walk · ${primaryPlace.tilesLeft} tiles left", innerX, y, footP)
        }
        canvas.restore()
    }

    private fun drawCelebrationBurst(canvas: Canvas, style: String, age: Double, seed: Long) {
        val w = WalkVideoPlan.WIDTH.toDouble()
        val h = WalkVideoPlan.HEIGHT.toDouble()
        val life = 2.4
        if (age < 0 || age >= life) return
        val rng = SplitMix64(seed)
        val p = Paint(Paint.ANTI_ALIAS_FLAG)
        val fade = min(1.0, (life - age) / 0.55)

        when (style) {
            "celebration.bubbles" -> {
                val cols = intArrayOf(Color.WHITE, Color.rgb(74, 148, 148), Color.rgb(158, 196, 148), Color.rgb(242, 115, 153))
                for (i in 0 until 36) {
                    val delay = rng.unit() * 0.55
                    val bLife = 1.1 + rng.unit() * 0.85
                    val a = age - delay
                    val x = w * rng.unit() + sin(a * 2.0 + i) * 36.0
                    val bottom = h * (0.76 + rng.unit() * 0.2)
                    val speed = 260.0 + rng.unit() * 340.0
                    val radius = 16.0 + rng.unit() * 38.0
                    if (a < 0 || a >= bLife + 0.18) continue
                    val pop = max(0.0, (a - bLife) / 0.18)
                    val r = (radius * (1.0 + pop * 0.5)).toFloat()
                    val y = (bottom - speed * min(a, bLife)).toFloat()
                    val bf = min(1.0, a * 6.0) * (1.0 - pop)
                    p.style = Paint.Style.STROKE
                    p.strokeWidth = 3.5f
                    p.color = cols[i % cols.size]
                    p.alpha = (bf * 180).roundToInt()
                    canvas.drawCircle(x.toFloat(), y, r, p)
                }
            }
            "celebration.fireworks" -> {
                val cols = intArrayOf(ORANGE, Color.rgb(74, 148, 148), Color.rgb(242, 115, 153), Color.rgb(255, 209, 77), Color.WHITE)
                p.style = Paint.Style.STROKE
                p.strokeWidth = 5f
                p.strokeCap = Paint.Cap.ROUND
                for (burst in 0 until 3) {
                    val ox = w * (0.2 + burst * 0.3)
                    val oy = h * (0.22 + rng.unit() * 0.2)
                    val a = age - burst * 0.35
                    for (i in 0 until 32) {
                        val angle = i / 32.0 * 2.0 * PI + rng.unit() * 0.1
                        val speed = 180.0 + rng.unit() * 320.0
                        if (a < 0 || a >= 1.5) continue
                        val ff = min(1.0, a * 12.0) * max(0.0, 1.0 - a / 1.5)
                        val t0 = max(0.0, a - 0.08)
                        p.color = cols[(i + burst) % cols.size]
                        p.alpha = (ff * 255).roundToInt()
                        canvas.drawLine(
                            (ox + cos(angle) * speed * t0).toFloat(),
                            (oy + sin(angle) * speed * t0 + 180.0 * t0 * t0).toFloat(),
                            (ox + cos(angle) * speed * a).toFloat(),
                            (oy + sin(angle) * speed * a + 180.0 * a * a).toFloat(),
                            p,
                        )
                    }
                }
            }
            else -> {
                val cols = intArrayOf(ORANGE, Color.rgb(255, 209, 77), CloudPainter.TEAL, Color.rgb(158, 196, 148), Color.rgb(242, 115, 153), Color.WHITE)
                for (i in 0 until 72) {
                    val fromLeft = i % 2 == 0
                    val startX = if (fromLeft) w * 0.12 else w * 0.88
                    val angle = (if (fromLeft) -1.16 else -1.98) + (rng.unit() - 0.5) * 0.92
                    val speed = 1250.0 + rng.unit() * 950.0
                    val x = (startX + cos(angle) * speed * age).toFloat()
                    val y = (h * 0.78 + sin(angle) * speed * age + 1350.0 * age * age).toFloat()
                    val spin = (rng.unit() * 11.0 * age * 180.0 / PI).toFloat()
                    val col = cols[java.lang.Long.remainderUnsigned(rng.next(), cols.size.toLong()).toInt()]
                    val cw = (18.0 + rng.unit() * 10.0).toFloat()
                    val ch = (10.0 + rng.unit() * 6.0).toFloat()
                    p.color = col
                    p.alpha = (fade * 255).roundToInt()
                    canvas.save()
                    canvas.translate(x, y)
                    canvas.rotate(spin)
                    canvas.drawRect(-cw / 2f, -ch / 2f, cw / 2f, ch / 2f, p)
                    canvas.restore()
                }
            }
        }
    }

    // MARK: Drawing helpers

    private val CREAM = Color.rgb(251, 244, 230)
    private val INK = Color.rgb(59, 49, 43)
    private val ORANGE = Color.rgb(255, 120, 46)
    private val BURNT = Color.rgb(201, 87, 59)

    private fun textPaint(tf: Typeface, size: Float, color: Int, bold: Boolean) = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        typeface = Typeface.create(tf, if (bold) Typeface.BOLD else Typeface.NORMAL)
        textSize = size
        this.color = color
    }

    private fun drawVignette(canvas: Canvas, w: Float, h: Float) {
        val topP = Paint().apply {
            shader = LinearGradient(0f, 0f, 0f, h * 0.28f, Color.argb(86, 12, 24, 28), Color.TRANSPARENT, Shader.TileMode.CLAMP)
        }
        canvas.drawRect(0f, 0f, w, h * 0.28f, topP)
        val botP = Paint().apply {
            shader = LinearGradient(0f, h * 0.70f, 0f, h, Color.TRANSPARENT, Color.argb(96, 12, 24, 28), Shader.TileMode.CLAMP)
        }
        canvas.drawRect(0f, h * 0.70f, w, h, botP)
    }

    private fun drawStickerCard(canvas: Canvas, rect: RectF, radius: Float, fill: Int, borderWidth: Float, alpha: Int) {
        val fillP = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = fill
            this.alpha = alpha
            setShadowLayer(26f, 0f, 12f, Color.argb((alpha * 0.26f).roundToInt(), 0, 0, 0))
        }
        canvas.drawRoundRect(rect, radius, radius, fillP)
        if (borderWidth > 0f) {
            val borderP = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                style = Paint.Style.STROKE
                strokeWidth = borderWidth
                color = Color.WHITE
                this.alpha = alpha
            }
            val inset = borderWidth / 2f
            canvas.drawRoundRect(RectF(rect.left + inset, rect.top + inset, rect.right - inset, rect.bottom - inset), max(0f, radius - inset), max(0f, radius - inset), borderP)
        }
    }

    private fun drawPlacePill(canvas: Canvas, centerX: Float, y: Float, title: String, fontSize: Float, alpha: Int, tf: Typeface) {
        val parts = title.split(",", limit = 2).map { it.trim() }
        val p1 = textPaint(tf, fontSize, INK, bold = true).apply { this.alpha = alpha }
        val p2 = textPaint(tf, fontSize - 2f, Color.argb((alpha * 0.70f).roundToInt(), 59, 49, 43), bold = true)
        val maxTextW = WalkVideoPlan.WIDTH - 210f
        val textW = if (parts.size == 2) {
            min(maxTextW, p1.measureText("${parts[0]}, ") + p2.measureText(parts[1]))
        } else {
            min(maxTextW, p1.measureText(title))
        }
        val ph = 80f
        val pw = 24f + 42f + 14f + textW + 32f
        val rect = RectF(centerX - pw / 2f, y, centerX + pw / 2f, y + ph)
        drawStickerCard(canvas, rect, ph / 2f, CREAM, 7f, alpha)
        drawHexPin(canvas, rect.left + 44f, rect.centerY(), 21f, 3.5f, alpha)
        val baseY = rect.centerY() - (p1.descent() + p1.ascent()) / 2f
        val textX = rect.left + 78f
        if (parts.size == 2) {
            val first = "${parts[0]}, "
            val firstW = p1.measureText(first)
            canvas.drawText(first, textX, baseY, p1)
            val rest = ellipsize(parts[1], p2, max(20f, maxTextW - firstW))
            canvas.drawText(rest, textX + firstW, baseY, p2)
        } else {
            canvas.drawText(ellipsize(title, p1, maxTextW), textX, baseY, p1)
        }
    }

    private fun drawHexPin(canvas: Canvas, cx: Float, cy: Float, radius: Float, strokeW: Float, alpha: Int) {
        val path = Path()
        for (i in 0 until 6) {
            val a = (i * 60.0 - 90.0) * PI / 180.0
            val px = cx + radius * cos(a).toFloat()
            val py = cy + radius * sin(a).toFloat()
            if (i == 0) path.moveTo(px, py) else path.lineTo(px, py)
        }
        path.close()
        val fillP = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = ORANGE; this.alpha = alpha }
        val strokeP = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE; strokeWidth = strokeW; strokeJoin = Paint.Join.ROUND; color = Color.WHITE; this.alpha = alpha
        }
        canvas.drawPath(path, fillP)
        canvas.drawPath(path, strokeP)
        val dotP = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; this.alpha = alpha }
        canvas.drawCircle(cx, cy, radius * 0.27f, dotP)
    }

    private fun drawRoundedIcon(canvas: Canvas, bmp: Bitmap?, rect: RectF, radius: Float, borderWidth: Float, alpha: Int) {
        val clip = Path().apply { addRoundRect(rect, radius, radius, Path.Direction.CW) }
        val bg = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = CREAM; this.alpha = alpha
            setShadowLayer(24f, 0f, 10f, Color.argb((alpha * 0.25f).roundToInt(), 0, 0, 0))
        }
        canvas.drawRoundRect(rect, radius, radius, bg)
        canvas.save()
        canvas.clipPath(clip)
        if (bmp != null) {
            val bp = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply { this.alpha = alpha }
            canvas.drawBitmap(bmp, null, rect, bp)
        } else {
            val fp = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = ORANGE; this.alpha = alpha }
            canvas.drawRect(rect, fp)
        }
        canvas.restore()
        if (borderWidth > 0f) {
            val bp = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                style = Paint.Style.STROKE; strokeWidth = borderWidth; color = Color.WHITE; this.alpha = alpha
            }
            val inset = borderWidth / 2f
            canvas.drawRoundRect(RectF(rect.left + inset, rect.top + inset, rect.right - inset, rect.bottom - inset), max(0f, radius - inset), max(0f, radius - inset), bp)
        }
    }

    private fun aspectFit(srcW: Int, srcH: Int, bounds: RectF): RectF {
        if (srcW <= 0 || srcH <= 0) return bounds
        val scale = min(bounds.width() / srcW, bounds.height() / srcH)
        val w = srcW * scale
        val h = srcH * scale
        return RectF(bounds.centerX() - w / 2f, bounds.centerY() - h / 2f, bounds.centerX() + w / 2f, bounds.centerY() + h / 2f)
    }

    private fun ellipsize(text: String, paint: Paint, maxWidth: Float): String {
        if (paint.measureText(text) <= maxWidth) return text
        var end = text.length
        while (end > 1 && paint.measureText(text.substring(0, end) + "…") > maxWidth) end--
        return text.substring(0, max(1, end)) + "…"
    }
}
