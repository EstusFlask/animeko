/*
 * Copyright (C) 2024-2025 OpenAni and contributors.
 *
 * 此源代码的使用受 GNU AFFERO GENERAL PUBLIC LICENSE version 3 许可证的约束, 可以在以下链接找到该许可证.
 * Use of this source code is governed by the GNU AGPLv3 license, which can be found at the following link.
 *
 * https://github.com/open-ani/ani/blob/main/LICENSE
 */

package me.him188.ani.app.platform

import platform.AVFoundation.AVPlayer
import platform.Foundation.NSData
import platform.UIKit.UINavigationController
import platform.UIKit.UIView
import platform.UIKit.UIViewController

// This interface is implemented in Swift.
interface ISwiftBridge {
    fun createMpvPlayer(): ISwiftMpvPlayer = error("mpv is unavailable in this Swift host")
    fun createEnhancedPlayerView(player: AVPlayer, onUnavailable: () -> Unit): UIView
    /** mode: off=0, performance=1, quality=2; aspect: fit=0, stretch=1, crop=2. */
    fun updateEnhancedPlayerView(view: UIView, mode: Int, aspect: Int)
    fun releaseEnhancedPlayerView(view: UIView)
    /** 提供当前所选原生文本字幕，capture 为 true 时文本由应用字幕层显示。 */
    fun setPlayerSubtitleCapture(view: UIView, capture: Boolean, onText: (String) -> Unit)
    fun setPlayerSubtitleDelay(view: UIView, delayMillis: Long)
    fun setPlayerPictureInPicture(view: UIView, active: Boolean)

    val UIViewController.navigationController: UINavigationController?

    fun setDeviceOrientation(
        uiViewController: AniHostingUIViewController,
        fullscreen: Boolean
    )
}

interface ISwiftMpvPlayer : MpvPlayback {
    val view: UIView
    fun setPictureInPictureAutomatic(enabled: Boolean)
    fun enterPictureInPicture()
    fun exitPictureInPicture()
    fun setPictureInPictureSubtitle(contents: NSData?, fileExtension: String)
    fun setSubtitleFontScale(scale: Float)
    /** 提供由应用字幕层绘制的对白。位图及保留排版的 ASS/SSA 由 mpv 渲染。 */
    fun readSubtitleText(capture: Boolean, preserveAssLayout: Boolean): String
    fun assSubtitleSource(trackId: Int): String?
    fun assSubtitleStreamIndex(trackId: Int): Int
    fun setEditedAssSubtitle(script: String?, trackId: Int): Boolean
}

lateinit var SwiftBridge: ISwiftBridge // set from Swift

// Expose extensions as top-level in Kotlin. This is lazily-init in Kotlin code.
object SwiftBridgeGlobalHolder : ISwiftBridge by SwiftBridge
