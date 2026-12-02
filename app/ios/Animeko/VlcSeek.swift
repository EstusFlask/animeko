/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import Foundation
import VLCKit

/// Pauses the native audio output before flushing it and restores the current play intent after the seek.
final class VlcSeek {
    private var timer: Timer?
    private var completion: (() -> Void)?

    var isPending: Bool { completion != nil }

    func start(player: VLCMediaPlayer, position: Int64, shouldPlay: @escaping () -> Bool, completion: @escaping () -> Void) {
        cancel()
        self.completion = completion
        let started = ProcessInfo.processInfo.systemUptime
        var issuedAt: Double?
        var requestedPause = false
        let timer = Timer(timeInterval: 0.025, repeats: true) { [weak self, weak player] _ in
            guard let self, let player else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if issuedAt == nil && !requestedPause && player.state == .playing {
                requestedPause = true
                player.pause()
            }
            if issuedAt == nil && player.state == .paused && player.isSeekable {
                player.time = VLCTime(number: NSNumber(value: position))
                issuedAt = now
            }

            let actual = player.time.value?.int64Value ?? 0
            let landed = issuedAt.map { now - $0 >= 0.15 && abs(actual - position) <= 1500 } ?? false
            let failed = player.state == .error
            if landed || failed || now - started >= 5 {
                NSLog("Animeko VLC seek target=%lld actual=%lld elapsed=%.2f landed=%d",
                      position, actual, now - started, landed ? 1 : 0)
                if shouldPlay() && !failed { player.play() }
                self.cancel()
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        let notify = completion
        completion = nil
        notify?()
    }
}
