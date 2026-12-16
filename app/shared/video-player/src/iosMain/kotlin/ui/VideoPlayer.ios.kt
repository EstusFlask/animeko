/*
 * Copyright (C) 2024-2026 OpenAni and contributors.
 *
 * 此源代码的使用受 GNU AFFERO GENERAL PUBLIC LICENSE version 3 许可证的约束, 可以在以下链接找到该许可证.
 * Use of this source code is governed by the GNU AGPLv3 license, which can be found at the following link.
 *
 * https://github.com/open-ani/ani/blob/main/LICENSE
 */

package me.him188.ani.app.videoplayer.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.UIKitView
import kotlinx.cinterop.BetaInteropApi
import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.useContents
import kotlinx.cinterop.usePinned
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import me.him188.ani.app.data.models.preference.SubtitleTextConversion
import me.him188.ani.app.platform.ISwiftMpvPlayer
import me.him188.ani.app.platform.SwiftBridge
import me.him188.ani.app.videoplayer.player.AniAVKitMediampPlayer
import me.him188.ani.app.videoplayer.player.AniIosMediampPlayer
import me.him188.ani.app.videoplayer.player.AniMpvMediampPlayer
import me.him188.ani.app.videoplayer.subtitle.AssSubtitlePresentation
import me.him188.ani.app.videoplayer.subtitle.LocalNativeAssOverlay
import me.him188.ani.app.videoplayer.subtitle.LocalSelectedExternalSubtitle
import me.him188.ani.app.videoplayer.subtitle.LocalSubtitleAppearance
import me.him188.ani.app.videoplayer.subtitle.LocalSubtitleDelayMillis
import me.him188.ani.app.videoplayer.subtitle.LocalSubtitleSafeArea
import me.him188.ani.app.videoplayer.subtitle.LocalSubtitleTextConversion
import me.him188.ani.app.videoplayer.subtitle.MpvAssSource
import me.him188.ani.app.videoplayer.subtitle.SubtitleTextOverlay
import me.him188.ani.app.videoplayer.subtitle.rememberConvertedSubtitleText
import me.him188.ani.app.videoplayer.subtitle.rememberEditedAss
import org.openani.mediamp.MediampPlayer
import org.openani.mediamp.features.AspectRatioMode
import org.openani.mediamp.features.VideoAspectRatio
import org.openani.mediamp.features.subtitleTracks
import platform.Foundation.NSData
import platform.Foundation.create
import platform.UIKit.NSLayoutConstraint

/**
 * Displays a video player itself. There is no control bar or any other UI elements.
 *
 * The size of the video player is undefined by default. It may take the entire screen or vise versa.
 * Please apply a size [Modifier] to control the size of the video player.
 */
@OptIn(BetaInteropApi::class, ExperimentalForeignApi::class)
@Composable
actual fun VideoPlayer(
    player: MediampPlayer,
    modifier: Modifier
) {
    if (player is AniIosMediampPlayer) {
        val active by player.currentPlayer.collectAsState()
        VideoPlayer(active, modifier)
        return
    }
    if (player is AniMpvMediampPlayer) {
        val native = player.impl as ISwiftMpvPlayer
        val media by player.mediaData.collectAsState()
        val importedSubtitle = LocalSelectedExternalSubtitle.current?.takeIf { it.media === media }
        val supportsPictureInPicture by remember(player) {
            player.nativeSnapshot.map { it?.supportsPictureInPicture == true }.distinctUntilChanged()
        }.collectAsState(false)
        LaunchedEffect(native, importedSubtitle, supportsPictureInPicture) {
            if (!supportsPictureInPicture) return@LaunchedEffect
            val contents = importedSubtitle?.let { subtitle ->
                withContext(Dispatchers.Default) {
                    subtitle.bytes.usePinned { bytes ->
                        NSData.create(bytes = bytes.addressOf(0), length = subtitle.bytes.size.toULong())
                    }
                }
            }
            native.setPictureInPictureSubtitle(contents, importedSubtitle?.name?.substringAfterLast('.', "").orEmpty())
        }
        val subtitleDelay = LocalSubtitleDelayMillis.current
        val selectedSubtitle by player.subtitleTracks!!.selected.collectAsState()
        val appearance = LocalSubtitleAppearance.current
        val conversion = LocalSubtitleTextConversion.current
        val presentation = AssSubtitlePresentation(appearance, conversion)
        val trackId = selectedSubtitle?.id?.toIntOrNull() ?: -1
        val source = remember(native, media, trackId, presentation.needsEditedScript) {
            if (!presentation.needsEditedScript || trackId < 0) null
            else native.assSubtitleSource(trackId)?.let { locator ->
                MpvAssSource(locator, native.assSubtitleStreamIndex(trackId).takeIf { it >= 0 })
            }
        }
        val editedAss = rememberEditedAss(media, source, presentation, importedSubtitle)
        val nativeOverlay = LocalNativeAssOverlay.current
        val fontScale = appearance.effectiveFontScale
        val capture = appearance.requiresTextOverlay || conversion != SubtitleTextConversion.ORIGINAL
        var text by remember(native) { mutableStateOf("") }
        LaunchedEffect(native, subtitleDelay, selectedSubtitle) { native.setSubtitleDelay(subtitleDelay) }
        LaunchedEffect(native, fontScale) { native.setSubtitleFontScale(fontScale) }
        DisposableEffect(native) {
            onDispose {
                nativeOverlay?.subtitle = null
                native.setEditedAssSubtitle(null, -1)
            }
        }
        LaunchedEffect(native, capture, selectedSubtitle, importedSubtitle, presentation.keepsScript, editedAss) {
            val nativeEdited = native.setEditedAssSubtitle(editedAss, trackId)
            nativeOverlay?.subtitle = importedSubtitle.takeIf { nativeEdited && editedAss != null }
            if ((nativeEdited && editedAss != null) || (!capture && presentation.keepsScript) || selectedSubtitle == null) {
                text = native.readSubtitleText(capture = false, preserveAssLayout = presentation.keepsScript)
                return@LaunchedEffect
            }
            try {
                while (isActive) {
                    text = native.readSubtitleText(capture = capture, preserveAssLayout = presentation.keepsScript)
                    delay(50)
                }
            } finally {
                text = ""
                native.readSubtitleText(capture = false, preserveAssLayout = presentation.keepsScript)
            }
        }
        Box(modifier) {
            UIKitView(factory = { native.view }, modifier = Modifier.fillMaxSize())
            if (selectedSubtitle != null) SubtitleTextOverlay(text)
        }
        return
    }
    check(player is AniAVKitMediampPlayer) { "MediampPlayer in iOS must be AniAVKitMediampPlayer, but got $player" }

    val avPlayer = player.impl
    val subtitleText by player.subtitleText.collectAsState()
    val selectedSubtitle by checkNotNull(player.subtitleTracks).selected.collectAsState()
    var nativeText by remember(player) { mutableStateOf("") }
    val subtitleAppearance = LocalSubtitleAppearance.current
    val subtitleDelay = LocalSubtitleDelayMillis.current
    LaunchedEffect(player, subtitleDelay) { player.subtitleDelayMillis.value = subtitleDelay }
    val capture = LocalSubtitleTextConversion.current != SubtitleTextConversion.ORIGINAL || subtitleAppearance.requiresTextOverlay || subtitleDelay != 0L
    val displayedText = rememberConvertedSubtitleText(when {
        selectedSubtitle == null -> ""
        selectedSubtitle?.id?.startsWith("file:") == true -> subtitleText
        else -> nativeText
    })
    val subtitleSafeArea = LocalSubtitleSafeArea.current
    val subtitleOverlay = remember(player) { IosSubtitleOverlay() }
    val nativeSubtitleStyle = remember(player) { IosNativeSubtitleStyle(avPlayer) }
    val enhancementMode by IosVideoLayerRegistry.enhancementMode(player).collectAsState()
    val aspectRatioMode by produceState(AspectRatioMode.FIT, player) {
        val feature = player.features[VideoAspectRatio.Key] ?: return@produceState
        feature.mode.collect { value = it }
    }

    key(player) {
        UIKitView(
            factory = {
                val view = SwiftBridge.createEnhancedPlayerView(avPlayer) {
                    IosVideoLayerRegistry.enhancementFailures(player).tryEmit(Unit)
                }
                view.addSubview(subtitleOverlay)
                NSLayoutConstraint.activateConstraints(
                    listOf(
                        subtitleOverlay.leadingAnchor.constraintEqualToAnchor(view.leadingAnchor, 0.0),
                        subtitleOverlay.trailingAnchor.constraintEqualToAnchor(view.trailingAnchor, 0.0),
                        subtitleOverlay.topAnchor.constraintEqualToAnchor(view.topAnchor),
                        subtitleOverlay.bottomAnchor.constraintEqualToAnchor(view.bottomAnchor, 0.0),
                    ),
                )
                IosVideoLayerRegistry.register(player, view)
                view
            },
            modifier = modifier,
            update = { view ->
                SwiftBridge.setPlayerSubtitleCapture(view, capture) { nativeText = it }
                SwiftBridge.setPlayerSubtitleDelay(view, subtitleDelay)
                subtitleOverlay.update(displayedText, subtitleAppearance, subtitleSafeArea)
                nativeSubtitleStyle.update(subtitleAppearance, subtitleSafeArea, view.bounds.useContents { size.height })
                SwiftBridge.updateEnhancedPlayerView(
                    view,
                    enhancementMode.ordinal,
                    when (aspectRatioMode) {
                        AspectRatioMode.FIT -> 0
                        AspectRatioMode.STRETCH -> 1
                        AspectRatioMode.CROP -> 2
                    },
                )
                view.bringSubviewToFront(subtitleOverlay)
            },
            onRelease = { view ->
                IosVideoLayerRegistry.unregister(player, view)
                SwiftBridge.releaseEnhancedPlayerView(view)
            },
        )
    }
}
