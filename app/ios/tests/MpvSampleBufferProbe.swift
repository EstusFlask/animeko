/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import AVFoundation
import AVKit
import UIKit

@main
final class MpvSampleBufferProbeApp: UIResponder, UIApplicationDelegate {}

final class MpvSampleBufferProbeScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = MpvSampleBufferProbe()
        window.makeKeyAndVisible()
        self.window = window
    }
}

private final class SampleBufferView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var videoLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

@MainActor
private final class MpvSampleBufferProbe: UIViewController, AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate {
    private let video = SampleBufferView()
    private let statusLabel = UILabel()
    private lazy var player = MpvPlayer(sampleBufferLayer: video.videoLayer)
    private var pictureInPicture: AVPictureInPictureController?
    private var immediateFrames = false
    private var fast = false
    private var samples: [[String: Any]] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        video.frame = view.bounds
        video.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(video)
        video.videoLayer.videoGravity = .resizeAspect
        statusLabel.textColor = .white
        statusLabel.backgroundColor = .black
        statusLabel.text = "Original Matroska source"
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        let bar = UIStackView(arrangedSubviews: [
            button("Play MKV", #selector(open)),
            button("Timing mode", #selector(toggleTiming)),
            button("External subtitle", #selector(selectExternalSubtitle)),
            button("1× / 2.5×", #selector(toggleRate)),
            button("Start PiP", #selector(startPictureInPicture)),
            statusLabel,
        ])
        bar.spacing = 14
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
        ])
    }

    private func button(_ title: String, _ action: Selector) -> UIButton {
        let button = UIButton(configuration: .filled())
        button.setTitle(title, for: .normal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    @objc private func open() {
        guard player.state.status == .idle, let url = Bundle.main.url(forResource: "probe", withExtension: "mkv") else { return }
        if !immediateFrames {
            var timebase: CMTimebase?
            CMTimebaseCreateWithSourceClock(
                allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase
            )
            if let timebase {
                video.videoLayer.controlTimebase = timebase
                CMTimebaseSetTime(timebase, time: .zero)
                CMTimebaseSetRate(timebase, rate: 1)
            }
        }
        player.open(url, headers: [:], playWhenReady: true)
        player.setVolume(0.08, muted: false)
        Task { @MainActor in
            for _ in 0..<100 {
                if player.state.position > 0.5, let track = player.state.tracks.first(where: { $0.type == "sub" }) {
                    player.selectSubtitle(track.id)
                    configurePictureInPicture()
                    capture("embedded")
                    return
                }
                if player.state.status == .failed { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            capture("open-incomplete")
        }
    }

    @objc private func toggleTiming() {
        if player.state.status == .idle {
            immediateFrames.toggle()
            statusLabel.text = immediateFrames ? "Immediate frames" : "Timed frames"
        }
    }

    private func configurePictureInPicture() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: video.videoLayer, playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pictureInPicture = controller
        controller.invalidatePlaybackState()
    }

    @objc private func selectExternalSubtitle() {
        guard let url = Bundle.main.url(forResource: "probe", withExtension: "srt") else { return }
        capture(player.addSubtitle(url.absoluteString) ? "external" : "external-failed")
    }

    @objc private func toggleRate() {
        fast.toggle()
        player.setSpeed(fast ? 2.5 : 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.capture("rate") }
    }

    @objc private func startPictureInPicture() {
        guard pictureInPicture?.isPictureInPicturePossible == true else {
            capture("not-possible")
            return
        }
        pictureInPicture?.invalidatePlaybackState()
        pictureInPicture?.startPictureInPicture()
    }

    private func capture(_ event: String) {
        statusLabel.text = event
        let state = player.state
        samples.append([
            "event": event, "position": state.position, "rate": state.speed, "droppedFrames": state.droppedFrames,
            "width": state.width, "height": state.height, "subtitles": state.tracks.filter { $0.type == "sub" }.count,
            "immediateFrames": immediateFrames, "layerStatus": video.videoLayer.status.rawValue,
        ])
        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("sample-buffer-pip.json")
        if let data = try? JSONSerialization.data(withJSONObject: samples) {
            try? data.write(to: path, options: .atomic)
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        capture("did-start")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.capture("pip-two-seconds") }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        capture("did-stop")
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        capture("failed: \(error.localizedDescription)")
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        if playing { player.play() } else { player.pause() }
        controller.invalidatePlaybackState()
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        guard player.state.duration > 0 else { return .invalid }
        let duration: CMTime = immediateFrames ? .positiveInfinity : CMTime(seconds: player.state.duration, preferredTimescale: 1000)
        return CMTimeRange(start: .zero, duration: duration)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        player.state.paused
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}

    func pictureInPictureController(
        _ controller: AVPictureInPictureController, skipByInterval interval: CMTime, completion completionHandler: @escaping () -> Void
    ) {
        guard interval.seconds.isFinite else { completionHandler(); return }
        let position = min(max(0, player.state.position + interval.seconds), player.state.duration)
        player.seek(to: Int64(position * 1000), completion: completionHandler)
    }
}
