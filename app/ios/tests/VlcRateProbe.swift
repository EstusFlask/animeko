/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 * https://github.com/open-ani/ani/blob/main/LICENSE
 */

import AVFoundation
import UIKit
import VLCKit

private struct RateChange: Codable {
    let elapsed: Double
    let uptime: Double
    let rate: Float
}

private struct Sample: Codable {
    let elapsed: Double
    let position: Double
    let reportedRate: Float
    let displayedPictures: UInt64?
    let playedAudioBuffers: UInt64?
    let lostAudioBuffers: UInt64?
}

private struct Report: Codable {
    let player: String
    let requests: [RateChange]
    let samples: [Sample]
    let vlcVersion: String?
    let vlcChangeset: String?
}

@main
final class VlcRateProbe: UIResponder, UIApplicationDelegate {}

@objc(VlcRateProbeScene)
final class VlcRateProbeScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let mode = CommandLine.arguments.dropFirst().first ?? "--vlc"
    private var useAVPlayer: Bool { mode == "--avkit" }
    private var library: VLCLibrary?
    private var vlc: VLCMediaPlayer?
    private var media: VLCMedia?
    private var av: AVPlayer?
    private var avLayer: AVPlayerLayer?
    private var timer: Timer?
    private var launchedAt = 0.0
    private var startedAt: Double?
    private var requests: [RateChange] = []
    private var samples: [Sample] = []
    private var nextRate = 0
    // The first press settles. The next two presses overlap the time old-rate audio can remain queued.
    private let schedule: [(Double, Float)] = [
        (2, 2.5), (5, 1), (8, 2.5), (9.15, 1), (9.85, 2.5), (11, 1),
    ]
    private let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let host = UIViewController()
        host.view.backgroundColor = .black
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
        do {
            try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
            guard let fixture = Bundle.main.url(forResource: "fixture", withExtension: "mp4") else {
                fail("Fixture missing from the app bundle")
                return
            }
            if useAVPlayer {
                let player = AVPlayer(url: fixture)
                let layer = AVPlayerLayer(player: player)
                layer.frame = host.view.bounds
                host.view.layer.addSublayer(layer)
                av = player
                avLayer = layer
                player.play()
            } else {
                let source = CommandLine.arguments.dropFirst(2).first.flatMap { URL(string: $0) } ?? fixture
                startVlc(fixture: source, view: host.view)
            }
            if av != nil || vlc != nil {
                launchedAt = ProcessInfo.processInfo.systemUptime
                timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                    self?.recordSample()
                }
            }
        } catch {
            fail("Playback probe setup failed: \(error)")
        }
    }

    private func startVlc(fixture: URL, view: UIView) {
        VLCLibrary.sharedEventsConfiguration = VLCEventsLegacyConfiguration()
        let trace = documents.appendingPathComponent("native-clock.jsonl")
        var options = [
            "--no-video-title-show", "--file-caching=1000", "--network-caching=1000",
            "--clock-master=\(mode.contains("monotonic") ? "monotonic" : "audio")",
            "--audio-time-stretch", "--no-sub-autodetect-file",
            "--tracer=json", "--json-tracer-file=\(trace.path)",
        ]
        if mode.contains("audiounit") { options.append("--aout=audiounit_ios") }
        let library = VLCLibrary(options: options)
        let log = documents.appendingPathComponent("native-audio.log")
        if FileManager.default.createFile(atPath: log.path, contents: nil),
           let handle = try? FileHandle(forWritingTo: log) {
            let logger = VLCFileLogger(fileHandle: handle)
            logger.level = .debug
            library.loggers = [logger]
        }
        let player = VLCMediaPlayer(library: library)
        player.drawable = view
        player.timeChangeUpdateInterval = 0.05
        player.minimalTimePeriod = 50_000
        guard let media = VLCMedia(url: fixture) else {
            fail("VLCKit refused the fixture")
            return
        }
        self.library = library
        self.media = media
        vlc = player
        player.media = media
        player.play()
    }

    private func recordSample() {
        let now = ProcessInfo.processInfo.systemUptime
        let position = av?.currentTime().seconds ?? ((vlc?.time.value?.doubleValue ?? 0) / 1000)
        if startedAt == nil {
            if position.isFinite && position >= 0.3 {
                startedAt = now
            } else if now - launchedAt > 30 {
                fail("Player never reached the starting position")
            }
        }
        guard let startedAt else { return }
        let elapsed = now - startedAt
        if nextRate < schedule.count && elapsed >= schedule[nextRate].0 {
            let target = schedule[nextRate].1
            requests.append(RateChange(elapsed: elapsed, uptime: now, rate: target))
            av?.rate = target
            vlc?.rate = target
            nextRate += 1
        }
        let stats = media?.statistics
        if position.isFinite {
            samples.append(Sample(
                elapsed: elapsed, position: position, reportedRate: av?.rate ?? vlc?.rate ?? 0,
                displayedPictures: stats?.displayedPictures,
                playedAudioBuffers: stats?.playedAudioBuffers,
                lostAudioBuffers: stats?.lostAudioBuffers
            ))
        }
        if elapsed >= 15 {
            timer?.invalidate()
            let report = Report(
                player: useAVPlayer ? "AVPlayer" : "VLCKit",
                requests: requests, samples: samples,
                vlcVersion: library?.version, vlcChangeset: library?.changeset
            )
            vlc?.stop()
            av?.pause()
            do {
                try JSONEncoder().encode(report).write(to: documents.appendingPathComponent("result.json"), options: .atomic)
            } catch {
                fail("Could not write timing results: \(error)")
            }
        }
    }

    private func fail(_ text: String) {
        timer?.invalidate()
        NSLog("VlcRateProbe: %@", text)
        try? Data(text.utf8).write(to: documents.appendingPathComponent("error.txt"), options: .atomic)
    }
}
