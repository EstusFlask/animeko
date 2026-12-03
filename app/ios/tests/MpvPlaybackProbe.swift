/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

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
        host.view = player.view
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
        Task { @MainActor in await run() }
    }

    @MainActor
    private func run() async {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        do {
            let fixture = CommandLine.arguments.dropFirst().first.flatMap(URL.init(string:))
                ?? Bundle.main.url(forResource: "probe", withExtension: "mkv")
            guard let fixture,
                  let subtitle = Bundle.main.url(forResource: "probe", withExtension: "srt") else {
                throw ProbeFailure("Test fixture is missing")
            }
            player.open(fixture, headers: ["X-Probe": "mpv-range"], playWhenReady: false)
            try await waitFor("Opening a complete timeline") {
                self.player.state.status == .ready && self.player.state.duration > 30
            }
            try await waitFor("Video dimensions and embedded tracks") {
                self.player.state.width == 320 && self.player.state.height == 180
                    && self.player.state.tracks.filter { $0.type == "audio" }.count == 2
                    && self.player.state.tracks.contains { $0.type == "sub" }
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

            var speedChanges = [Double]()
            for _ in 0..<3 {
                let entered = ProcessInfo.processInfo.systemUptime
                player.setSpeed(2.5)
                try await waitFor("Entering fast playback", seconds: 2) {
                    self.player.state.speed == 2.5
                }
                let pace = try await measurePace()
                guard pace > 1.85 else { throw ProbeFailure("Fast playback pace was \(pace)") }
                speedChanges.append(ProcessInfo.processInfo.systemUptime - entered)
                player.setSpeed(1)
                try await waitFor("Returning to normal speed", seconds: 2) {
                    self.player.state.speed == 1
                }
                try await Task.sleep(nanoseconds: 180_000_000)
            }
            for _ in 0..<4 {
                player.setSpeed(2.5)
                try await Task.sleep(nanoseconds: 240_000_000)
                player.setSpeed(1)
                try await Task.sleep(nanoseconds: 180_000_000)
            }
            let normalPace = try await measurePace()
            guard (0.7...1.4).contains(normalPace) else {
                throw ProbeFailure("Normal playback pace after repeated switches was \(normalPace)")
            }
            var sought = false
            player.seek(to: 20_000) { sought = true }
            try await waitFor("Continuing playback after dragging") {
                sought && !self.player.state.paused && self.player.state.position >= 20.35
            }
            player.pause()
            let result: [String: Any] = [
                "position": player.state.position, "duration": player.state.duration,
                "width": player.state.width, "height": player.state.height,
                "normalPace": normalPace, "fastPaceSampleSeconds": speedChanges,
                "audioTracks": player.state.tracks.filter { $0.type == "audio" }.count,
                "subtitleTracks": player.state.tracks.filter { $0.type == "sub" }.count,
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
    private func measurePace() async throws -> Double {
        let start = ProcessInfo.processInfo.systemUptime
        let position = player.state.position
        try await Task.sleep(nanoseconds: 600_000_000)
        return (player.state.position - position) / (ProcessInfo.processInfo.systemUptime - start)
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
