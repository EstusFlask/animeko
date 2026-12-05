/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import MediampRuntimeProbe
import QuartzCore
import UIKit

@main
final class MpvPlaybackProbeApp: UIResponder, UIApplicationDelegate {}

final class MpvPlaybackProbeScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let player = MpvPlayer()

    func scene(
        _ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions
    ) {
        guard let scene = scene as? UIWindowScene else { return }
        let host = UIViewController()
        let window = UIWindow(windowScene: scene)
        let viewport = UIView(frame: window.bounds)
        viewport.backgroundColor = .black
        host.view = viewport
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
        Task { @MainActor in await run(in: viewport) }
    }

    @MainActor
    private func run(in viewport: UIView) async {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        do {
            player.view.frame = CGRect(x: 0, y: 0, width: viewport.bounds.width * 0.64, height: viewport.bounds.height)
            let conversionVersion = conversionFFmpegVersion()
            guard !conversionVersion.isEmpty else { throw ProbeFailure("Preparing the conversion runtime failed") }
            let fixture = CommandLine.arguments.dropFirst().first.flatMap(URL.init(string:))
                ?? Bundle.main.url(forResource: "probe", withExtension: "mkv")
            guard let fixture,
                  let subtitle = Bundle.main.url(forResource: "probe", withExtension: "srt") else {
                throw ProbeFailure("Test fixture is missing")
            }
            player.open(fixture, headers: ["X-Probe": "mpv-range"], playWhenReady: false)
            viewport.addSubview(player.view)
            try await waitFor("Opening a complete timeline") {
                self.player.state.status == .ready && self.player.state.duration > 30
            }
            try await waitFor("Video dimensions and embedded tracks") {
                self.player.state.width == 320 && self.player.state.height == 180
                    && self.player.state.tracks.filter { $0.type == "audio" }.count == 2
                    && self.player.state.tracks.contains { $0.type == "sub" }
            }
            guard let screen = viewport.window?.screen,
                  let layer = player.view.subviews.first?.layer.sublayers?.first as? CAMetalLayer else {
                throw ProbeFailure("The playback viewport has no Metal layer")
            }
            let nativePixels = screen.nativeBounds.size
            let drawable = layer.drawableSize
            let expectedWidth = max(nativePixels.width, nativePixels.height)
            let expectedHeight = min(nativePixels.width, nativePixels.height)
            guard drawable.width >= expectedWidth, drawable.height >= expectedHeight else {
                throw ProbeFailure("Drawable \(drawable.width) × \(drawable.height) is below screen \(expectedWidth) × \(expectedHeight)")
            }
            var resumed = false
            player.seek(to: 6_000) { resumed = true }
            try await waitFor("Seeking before saved-position playback") {
                resumed && abs(self.player.state.position - 6) < 0.3 && self.player.state.paused
            }
            player.play()
            try await waitFor("Resuming without a second user action") {
                self.player.state.position > 6.4 && !self.player.state.paused
            }
            guard player.addSubtitle(subtitle.absoluteString) else {
                throw ProbeFailure("External subtitle could not be opened")
            }
            try await waitFor("Selecting an external subtitle") {
                self.player.state.tracks.contains { $0.type == "sub" && $0.selected && $0.name.contains("probe") }
                    || self.player.state.tracks.filter { $0.type == "sub" }.count >= 2
            }
            let audio = player.state.tracks.filter { $0.type == "audio" }
            if let alternate = audio.first(where: { !$0.selected }), let original = audio.first(where: \.selected) {
                player.selectAudio(alternate.id)
                try await waitFor("Selecting a second audio track") {
                    self.player.state.tracks.contains { $0.type == "audio" && $0.id == alternate.id && $0.selected }
                }
                player.selectAudio(original.id)
                try await waitFor("Restoring the original audio track") {
                    self.player.state.tracks.contains { $0.type == "audio" && $0.id == original.id && $0.selected }
                }
            } else {
                throw ProbeFailure("No active audio track")
            }
            player.pause()
            try await Task.sleep(nanoseconds: 400_000_000)
            let resumedPosition = player.state.position
            player.play()
            _ = try await waitForPace(1, startingAt: resumedPosition)
            if fixture.isFileURL { try await Task.sleep(nanoseconds: 2_200_000_000) }

            var rateTransitions = [[String: Any]]()
            for _ in 0..<3 {
                rateTransitions.append(try await measureRateChange(to: 2.5, for: 0.75, checkSettledPace: true))
                rateTransitions.append(try await measureRateChange(to: 1, for: 0.75, checkSettledPace: true))
            }
            for _ in 0..<4 {
                rateTransitions.append(try await measureRateChange(to: 2.5, for: 0.24))
                rateTransitions.append(try await measureRateChange(to: 1, for: 0.18))
            }
            _ = try await waitForPace(1)
            if fixture.isFileURL { try await Task.sleep(nanoseconds: 2_200_000_000) }
            var sought = false
            var supersededSeekCompleted = false
            player.seek(to: 16_000) { supersededSeekCompleted = true }
            player.seek(to: 24_000) { sought = true }
            try await waitFor("Continuing playback after dragging") {
                sought && !self.player.state.paused && self.player.state.position >= 24.35
            }
            guard !supersededSeekCompleted else { throw ProbeFailure("A superseded jump was sent to mpv") }
            _ = try await waitForPace(1, startingAt: 24)
            player.pause()
            try await Task.sleep(nanoseconds: 300_000_000)
            let pausedPosition = player.state.position
            player.view.frame = viewport.bounds
            try await Task.sleep(nanoseconds: 750_000_000)
            guard player.state.paused, abs(player.state.position - pausedPosition) < 0.04 else {
                throw ProbeFailure("Expanding the player changed the paused position")
            }
            let result: [String: Any] = [
                "position": player.state.position, "duration": player.state.duration,
                "width": player.state.width, "height": player.state.height,
                "audioBufferSeconds": ProcessInfo.processInfo.environment["MPV_PROBE_AUDIO_BUFFER"] ?? "0.08",
                "autosync": ProcessInfo.processInfo.environment["MPV_PROBE_AUTOSYNC"] ?? "0",
                "rateTransitions": rateTransitions,
                "audioTracks": audio.count,
                "subtitleTracks": player.state.tracks.filter { $0.type == "sub" }.count,
                "droppedFrames": player.state.droppedFrames,
                "conversionFFmpegVersion": conversionVersion,
                "drawableWidth": drawable.width,
                "drawableHeight": drawable.height,
            ]
            let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: documents.appendingPathComponent("result.json"), options: .atomic)
        } catch {
            try? String(describing: error).write(
                to: documents.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8
            )
        }
    }

    @MainActor
    private func measureRateChange(to rate: Float, for duration: Double, checkSettledPace: Bool = false) async throws -> [String: Any] {
        let start = ProcessInfo.processInfo.systemUptime
        let initialPosition = player.state.position
        var lastPosition = initialPosition
        var furthestPosition = initialPosition
        var lastChange = start
        var longestGap = 0.0
        var furthestBackward = 0.0
        var largestAdvance = 0.0
        var firstAdvance: Double?
        var samples = [(time: start, position: initialPosition)]
        player.setSpeed(rate)
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let position = player.state.position
            furthestBackward = max(furthestBackward, furthestPosition - position)
            furthestPosition = max(furthestPosition, position)
            if position != lastPosition {
                longestGap = max(longestGap, now - lastChange)
                largestAdvance = max(largestAdvance, position - lastPosition)
                lastChange = now
                lastPosition = position
            }
            if firstAdvance == nil && position > initialPosition { firstAdvance = now - start }
            samples.append((now, position))
            if now - start >= duration {
                if checkSettledPace {
                    let recent = samples.last { now - $0.time >= 0.40 } ?? samples[0]
                    let pace = (position - recent.position) / (now - recent.time)
                    guard player.state.speed == Double(rate), abs(pace - Double(rate)) < 0.35 else {
                        throw ProbeFailure("Playback did not settle at \(rate)x (measured \(pace)x)")
                    }
                }
                longestGap = max(longestGap, now - lastChange)
                return [
                    "rate": rate, "holdMillis": Int((duration * 1000).rounded()),
                    "firstAdvanceMillis": Int(((firstAdvance ?? (now - start)) * 1000).rounded()),
                    "longestPositionGapMillis": Int((longestGap * 1000).rounded()),
                    "largestAdvanceMillis": Int((largestAdvance * 1000).rounded()),
                    "backwardMillis": Int((furthestBackward * 1000).rounded()),
                ]
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor
    private func waitForPace(_ target: Double, startingAt positionFloor: Double? = nil) async throws -> Int {
        let start = ProcessInfo.processInfo.systemUptime
        var samples = [(time: Double, position: Double)]()
        var furthestPosition = positionFloor ?? player.state.position
        while ProcessInfo.processInfo.systemUptime - start < 1.4 {
            let now = ProcessInfo.processInfo.systemUptime
            let position = player.state.position
            guard position >= furthestPosition - 0.04 else {
                throw ProbeFailure("Playback moved back from \(furthestPosition) to \(position) at \(target)x")
            }
            furthestPosition = max(furthestPosition, position)
            samples.append((now, position))
            if let left = samples.last(where: { now - $0.time >= 0.32 }),
               player.state.speed == target,
               abs((position - left.position) / (now - left.time) - target) <= 0.28 {
                let response = Int(((left.time - start) * 1000).rounded())
                guard response <= 800 else {
                    throw ProbeFailure("Playback took \(response) ms to reach \(target)x")
                }
                return response
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        throw ProbeFailure("Playback did not reach \(target)x")
    }

    @MainActor
    private func waitFor(_ label: String, seconds: Double = 15, condition: () -> Bool) async throws {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !condition() {
            guard player.state.status != .failed else { throw ProbeFailure("\(label): mpv reported an error") }
            guard ProcessInfo.processInfo.systemUptime < end else { throw ProbeFailure("\(label): timed out") }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }
}

private struct ProbeFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
