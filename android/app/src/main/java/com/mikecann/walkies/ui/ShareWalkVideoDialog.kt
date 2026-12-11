package com.mikecann.walkies.ui

import android.content.Context
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.mikecann.walkies.model.WalkRecap
import com.mikecann.walkies.place.City
import com.mikecann.walkies.video.WalkVideoExporter
import kotlinx.coroutines.CancellationException

private const val VIDEO_PREFS = "walkies_video"
private const val KEY_HIDE_ENDPOINTS = "hide_start_and_finish"

/**
 * Modal options + progress dialog while exporting a shareable Walkies walk video on Android.
 * Hosted in a full-screen [Dialog] so it covers the tab bar and intercepts Back cleanly,
 * automatically opening the system Share Sheet once the MP4 is ready.
 */
@Composable
fun ShareWalkVideoDialog(
    loadInput: suspend () -> Pair<WalkRecap, List<City>>,
    cloudTheme: String,
    celebrationStyle: String,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current
    val prefs = remember(context) { context.getSharedPreferences(VIDEO_PREFS, Context.MODE_PRIVATE) }
    val rounded = roundedFont()
    var hideStartAndFinish by remember { mutableStateOf(prefs.getBoolean(KEY_HIDE_ENDPOINTS, false)) }
    var started by remember { mutableStateOf(false) }
    var progress by remember { mutableStateOf(WalkVideoExporter.Progress(0.02f, "Preparing your walk…")) }
    var error by remember { mutableStateOf<String?>(null) }
    var attempt by remember { mutableIntStateOf(0) }

    LaunchedEffect(started, attempt) {
        if (!started) return@LaunchedEffect
        error = null
        progress = WalkVideoExporter.Progress(0.02f, "Preparing your walk…")
        try {
            val (recap, others) = loadInput()
            val file = WalkVideoExporter.export(
                context = context,
                recap = recap,
                others = others,
                options = WalkVideoExporter.Options(
                    cloudTheme = cloudTheme,
                    celebrationStyle = celebrationStyle,
                    hideStartAndFinish = hideStartAndFinish,
                ),
                onProgress = { progress = it },
            )
            context.startActivity(WalkVideoExporter.shareIntent(context, file))
            onDismiss()
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            error = t.message ?: "Couldn't make the video."
        }
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            dismissOnBackPress = true,
            dismissOnClickOutside = false,
        ),
    ) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black.copy(alpha = 0.42f))
                .clickable(remember { MutableInteractionSource() }, indication = null) {}
                .padding(24.dp),
        ) {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(18.dp),
                modifier = Modifier
                    .widthIn(max = 360.dp)
                    .fillMaxWidth()
                    .stickerCard(RoundedCornerShape(28.dp))
                    .padding(24.dp),
            ) {
                val err = error
                when {
                    err != null -> {
                        BasicText(
                            "Couldn't make the video",
                            style = Type.headline.copy(fontFamily = rounded, fontWeight = FontWeight.Black, fontSize = 20.sp, textAlign = TextAlign.Center),
                        )
                        BasicText(
                            err,
                            style = Type.subheadline.copy(color = Walkies.ink.copy(alpha = 0.7f), textAlign = TextAlign.Center),
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.fillMaxWidth()) {
                            StickerButton(onClick = onDismiss, modifier = Modifier.weight(1f), fill = Color.White) {
                                BasicText("Close", style = Type.headline)
                            }
                            StickerButton(onClick = { attempt++ }, modifier = Modifier.weight(1f)) {
                                BasicText("Try again", style = Type.headline.copy(color = Color.White))
                            }
                        }
                    }
                    !started -> {
                        AssetIcon("icon-app", 64.dp)
                        BasicText(
                            "Share walk video",
                            style = Type.headline.copy(fontFamily = rounded, fontWeight = FontWeight.Black, fontSize = 22.sp),
                        )
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(14.dp),
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(18.dp))
                                .background(Walkies.sand.copy(alpha = 0.45f))
                                .toggleable(value = hideStartAndFinish, role = Role.Switch) { next ->
                                    hideStartAndFinish = next
                                    prefs.edit().putBoolean(KEY_HIDE_ENDPOINTS, next).apply()
                                }
                                .padding(14.dp),
                        ) {
                            Column(verticalArrangement = Arrangement.spacedBy(2.dp), modifier = Modifier.weight(1f)) {
                                BasicText("Hide start & finish", style = Type.headline)
                                BasicText(
                                    "Hides up to 150 m around your start and finish on walks over 350 m.",
                                    style = Type.caption.copy(color = Walkies.ink.copy(alpha = 0.65f)),
                                )
                            }
                            WalkiesTogglePill(checked = hideStartAndFinish)
                        }
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.fillMaxWidth()) {
                            StickerButton(onClick = onDismiss, modifier = Modifier.weight(1f), fill = Color.White) {
                                BasicText("Cancel", style = Type.headline)
                            }
                            StickerButton(onClick = { started = true }, modifier = Modifier.weight(1f)) {
                                BasicText("Create video", style = Type.headline.copy(color = Color.White))
                            }
                        }
                    }
                    else -> {
                        AssetIcon("icon-app", 64.dp)
                        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            BasicText(
                                "Making your video",
                                style = Type.headline.copy(fontFamily = rounded, fontWeight = FontWeight.Black, fontSize = 22.sp),
                            )
                            BasicText(
                                progress.stage,
                                style = Type.subheadline.copy(color = Walkies.ink.copy(alpha = 0.65f)),
                            )
                        }
                        ProgressBar(progress.fraction.toDouble(), Modifier.fillMaxWidth())
                        StickerButton(onClick = onDismiss, fill = Color.White, modifier = Modifier.widthIn(min = 160.dp)) {
                            BasicText("Cancel", style = Type.headline)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun WalkiesTogglePill(checked: Boolean) {
    Box(
        contentAlignment = if (checked) Alignment.CenterEnd else Alignment.CenterStart,
        modifier = Modifier
            .size(width = 50.dp, height = 30.dp)
            .clip(RoundedCornerShape(50))
            .background(if (checked) Walkies.orange else Walkies.ink.copy(alpha = 0.22f))
            .padding(3.dp),
    ) {
        Box(Modifier.size(24.dp).clip(CircleShape).background(Color.White))
    }
}
