/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import Foundation
import VLCKit

/// Quiesce AudioUnit when leaving fast playback so it anchors the audio clock on resume.
final class VlcRateTransition {
    private var timer: Timer?
    var isPending: Bool { timer != nil }

    func apply(_ rate: Float, previousRate: Float, player: VLCMediaPlayer, shouldPlay: @escaping () -> Bool) {
        if isPending {
            cancel()
            player.rate = rate
            if shouldPlay() { player.play() }
            return
        }
        guard previousRate > 1, rate < previousRate, shouldPlay(), player.isPlaying else {
            player.rate = rate
            return
        }

        player.pause()
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self, weak player] timer in
            guard let self, let player else { timer.invalidate(); return }
            guard player.state == .paused || ProcessInfo.processInfo.systemUptime >= deadline else { return }
            self.cancel()
            player.rate = rate
            if shouldPlay() { player.play() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }
}
