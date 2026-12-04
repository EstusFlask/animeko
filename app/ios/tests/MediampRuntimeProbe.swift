/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

@_silgen_name("av_version_info")
private func mediampVersionInfo() -> UnsafePointer<CChar>

public func conversionFFmpegVersion() -> String {
    String(cString: mediampVersionInfo())
}
