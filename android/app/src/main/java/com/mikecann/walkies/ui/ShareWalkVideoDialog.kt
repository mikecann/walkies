package com.mikecann.walkies.ui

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
import androidx.compose.foundation.layout.widthIn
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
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

/**
 * Modal progress dialog while exporting a shareable Walkies walk video on Android.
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
    val rounded = roundedFont()
    var progress by remember { mutableStateOf(WalkVideoExporter.Progress(0.02f, "Preparing your walk…")) }
    var error by remember { mutableStateOf<String?>(null) }
    var attempt by remember { mutableIntStateOf(0) }

    LaunchedEffect(attempt) {
        error = null
        progress = WalkVideoExporter.Progress(0.02f, "Preparing your walk…")
        try {
            val (recap, others) = loadInput()
            val file = WalkVideoExporter.export(
                context = context,
                recap = recap,
                others = others,
                options = WalkVideoExporter.Options(cloudTheme = cloudTheme, celebrationStyle = celebrationStyle),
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
                if (err != null) {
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
                } else {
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
