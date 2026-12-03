/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

enum VlcPlaybackOptions {
    // A short network preroll limits the old-rate audio already queued at each rate change.
    static let originalMedia = [
        "--no-video-title-show", "--network-caching=100", "--file-caching=1000",
        "--aout=avsamplebuffer,audiounit_ios",
        "--clock-master=audio", "--audio-time-stretch", "--no-sub-autodetect-file",
    ]
}
