package org.animeko.danmakuprobe

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.UIKitView
import androidx.compose.ui.window.ComposeUIViewController
import kotlinx.cinterop.ExperimentalForeignApi
import platform.UIKit.UIView
import platform.UIKit.UIViewController

@OptIn(ExperimentalComposeUiApi::class, ExperimentalForeignApi::class)
fun makeDanmakuProbeViewController(video: UIView, parallel: Boolean): UIViewController =
    ComposeUIViewController(configure = { parallelRendering = parallel }) {
        val elapsed = remember { mutableLongStateOf(0L) }
        val measurer = rememberTextMeasurer()
        val comments = remember(measurer) {
            listOf("Frame pacing", "Scrolling comment", "Native ASS", "Sample-buffer video").map {
                measurer.measure(it, TextStyle(color = Color.White, fontSize = 16.sp), maxLines = 1)
            }
        }
        LaunchedEffect(Unit) {
            val start = withFrameNanos { it }
            while (true) withFrameNanos { elapsed.longValue = maxOf(elapsed.longValue, it - start) }
        }

        Box(Modifier.fillMaxSize().background(Color.Black)) {
            UIKitView(factory = { video }, modifier = Modifier.matchParentSize())
            Canvas(Modifier.matchParentSize().clipToBounds().graphicsLayer { alpha = 0.8f }) {
                val seconds = elapsed.longValue / 1_000_000_000.0
                val markerWidth = 18.dp.toPx()
                val trackWidth = size.width + 200.dp.toPx()
                val distance = seconds * 88.dp.toPx()
                fun x(origin: Float): Float = (trackWidth - (distance + origin) % trackWidth).toFloat() - 200.dp.toPx()

                // This marker moves with the text and identifies frame reversals in screen captures.
                drawRect(Color.Magenta, Offset(x(0f), size.height * 0.075f), Size(markerWidth, 8.dp.toPx()))
                for (row in 0 until 6) {
                    for ((index, comment) in comments.withIndex()) {
                        val origin = (index * 0.25f + row * 0.035f) * trackWidth
                        drawText(comment, topLeft = Offset(x(origin), size.height * 0.10f + row * 23.dp.toPx()))
                    }
                }
            }
        }
    }
