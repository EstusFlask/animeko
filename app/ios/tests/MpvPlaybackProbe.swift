/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import AVFoundation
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
        let window = UIWindow(windowScene: scene)
        #if targetEnvironment(simulator)
        let host = UIViewController()
        let viewport = UIView(frame: window.bounds)
        viewport.backgroundColor = .black
        host.view = viewport
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
        Task { @MainActor in await run(in: viewport) }
        #else
        window.rootViewController = MpvLifecycleProbe()
        window.makeKeyAndVisible()
        self.window = window
        #endif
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
            try await verifyAVKitSubtitleRendering(in: viewport)
            player.open(fixture, headers: ["X-Probe": "mpv-range"], playWhenReady: false)
            viewport.addSubview(player.view)
            try await waitFor("Opening a complete timeline", seconds: 45) {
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
            guard let embedded = player.state.tracks.first(where: { $0.type == "sub" }) else {
                throw ProbeFailure("Embedded subtitle is missing")
            }
            player.selectSubtitle(embedded.id)
            try await waitFor("Decoding the selected embedded ASS subtitle") {
                self.player.readSubtitleText(capture: true).contains("mpv probe subtitle")
            }
            _ = player.readSubtitleText(capture: false)
            guard let unnamed = player.state.tracks.first(where: { $0.type == "sub" && $0.id != embedded.id }),
                  player.selectSubtitleForSampling(unnamed.id) else {
                throw ProbeFailure("The second embedded subtitle could not be sampled")
            }
            try await waitFor("Reading an unnamed subtitle without replacing the primary track") {
                self.player.primarySubtitleId() == embedded.id
                    && self.player.readSubtitleSample(unnamed.id).contains("請問這個地方還有什麼問題")
                    && self.player.readSubtitleSample(embedded.id).contains("mpv probe subtitle")
            }
            guard player.selectSubtitleForSampling(-1) else {
                throw ProbeFailure("The background subtitle sample could not be released")
            }
            guard player.addSubtitle(subtitle.absoluteString) else {
                throw ProbeFailure("External subtitle could not be opened")
            }
            try await waitFor("Selecting an external subtitle") {
                self.player.state.tracks.contains { $0.type == "sub" && $0.selected && $0.id != embedded.id }
                    && self.player.readSubtitleText(capture: true).contains("mpv external subtitle")
            }
            _ = player.readSubtitleText(capture: false)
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

            var fastResponse = [Int]()
            var normalResponse = [Int]()
            for _ in 0..<3 {
                player.setSpeed(2.5)
                fastResponse.append(try await waitForPace(2.5))
                player.setSpeed(1)
                normalResponse.append(try await waitForPace(1))
            }
            for _ in 0..<4 {
                player.setSpeed(2.5)
                try await Task.sleep(nanoseconds: 240_000_000)
                player.setSpeed(1)
                try await Task.sleep(nanoseconds: 180_000_000)
            }
            normalResponse.append(try await waitForPace(1))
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
                "fastStartMillis": fastResponse, "normalStartMillis": normalResponse,
                "audioTracks": audio.count,
                "embeddedASSDecoded": true, "externalSubtitleDecoded": true,
                "unnamedSubtitleSampled": true,
                "avkitSubtitleHandoff": true,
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
    private func verifyAVKitSubtitleRendering(in viewport: UIView) async throws {
        guard let url = Bundle.main.url(forResource: "caption-probe", withExtension: "mp4") else {
            throw ProbeFailure("AVKit caption fixture is missing")
        }
        let item = AVPlayerItem(url: url)
        guard let group = try await item.asset.loadMediaSelectionGroup(for: .legible),
              let caption = group.options.first else {
            throw ProbeFailure("AVKit fixture has no selectable caption track")
        }
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.isMuted = true
        let view = EnhancedPlayerView(player: avPlayer) {}
        view.frame = viewport.bounds
        viewport.addSubview(view)
        defer {
            avPlayer.pause()
            view.close()
            view.removeFromSuperview()
        }
        var text = ""
        view.setSubtitleCapture(true) { text = $0 }
        item.select(caption, in: group)
        avPlayer.play()
        try await waitFor("Displaying the selected caption in the app overlay") {
            text.contains("mpv probe subtitle")
        }
        guard let output = item.outputs.compactMap({ $0 as? AVPlayerItemLegibleOutput }).first,
              output.suppressesPlayerRendering else {
            throw ProbeFailure("AVKit native captions must yield to the app overlay inline")
        }
        view.setPictureInPicture(true)
        view.setSubtitleCapture(true) { text = $0 }
        guard !output.suppressesPlayerRendering, text.isEmpty,
              item.currentMediaSelection.selectedMediaOption(in: group) == caption else {
            throw ProbeFailure("Picture in Picture must retain the selected track with native rendering")
        }
        view.setPictureInPicture(false)
        guard output.suppressesPlayerRendering, text.contains("mpv probe subtitle") else {
            throw ProbeFailure("Returning from Picture in Picture must restore the inline caption overlay")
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
