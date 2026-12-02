/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

enum VlcPlaybackOptions {
    static let originalMedia = [
        "--no-video-title-show", "--network-caching=1000", "--file-caching=1000",
        "--clock-master=audio", "--audio-time-stretch", "--no-sub-autodetect-file",
    ]
}
