/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import AVKit
import UIKit

@MainActor
final class MpvLifecycleProbe: UIViewController, AVPictureInPictureControllerDelegate {
    private let player = MpvPlayer()
    private var suspendWhenInactive = false
    private var trace = [[String: Any]]()
    private var avPlayer: AVPlayer?
    private var avPlayerView: EnhancedPlayerView?
    private var pictureInPicture: AVPictureInPictureController?
    private let captionLabel = UILabel()
    private var buttons: UIStackView!

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        player.view.frame = view.bounds
        player.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(player.view)

        buttons = UIStackView(arrangedSubviews: [
            button("Baseline", action: #selector(playBaseline)),
            button("Pause when inactive", action: #selector(playWithSuspension)),
            button("Play / Pause", action: #selector(togglePlayback)),
            button("AVKit captions", action: #selector(playAVKit)),
            button("Start PiP", action: #selector(startPictureInPicture)),
            button("Sample tracks", action: #selector(sampleTracks)),
        ])
        buttons.spacing = 16
        buttons.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(buttons)
        NSLayoutConstraint.activate([
            buttons.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            buttons.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
        ])
        captionLabel.font = .boldSystemFont(ofSize: 23)
        captionLabel.backgroundColor = .black
        captionLabel.textColor = .yellow
        captionLabel.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(captionLabel, belowSubview: buttons)
        NSLayoutConstraint.activate([
            captionLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -25),
            captionLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])

        NotificationCenter.default.addObserver(
            self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(didBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil
        )
    }

    private func button(_ title: String, action: Selector) -> UIButton {
        let button = UIButton(configuration: .filled())
        button.setTitle(title, for: .normal)
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    @objc private func playBaseline() { open(suspendWhenInactive: false) }
    @objc private func playWithSuspension() { open(suspendWhenInactive: true) }

    @objc private func sampleTracks() {
        open(suspendWhenInactive: true)
        Task { @MainActor in
            for _ in 0..<100 {
                let tracks = player.state.tracks.filter { $0.type == "sub" }
                if player.state.position > 0.5, tracks.count == 2 {
                    player.selectSubtitle(tracks[0].id)
                    if player.selectSubtitleForSampling(tracks[1].id) {
                        for _ in 0..<30 {
                            let text = player.readSubtitleSample(tracks[1].id)
                            if text.contains("請問這個地方還有什麼問題"),
                               player.primarySubtitleId() == tracks[0].id {
                                captionLabel.text = "PASS · " + text
                                _ = player.selectSubtitleForSampling(-1)
                                record("unnamed-subtitle-sampled")
                                return
                            }
                            try? await Task.sleep(nanoseconds: 100_000_000)
                        }
                    }
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            _ = player.selectSubtitleForSampling(-1)
            captionLabel.text = "FAIL · subtitle sample"
            record("unnamed-subtitle-failed")
        }
    }

    private func open(suspendWhenInactive: Bool) {
        guard let fixture = Bundle.main.url(forResource: "probe", withExtension: "mkv") else { return }
        closeAVKit()
        self.suspendWhenInactive = suspendWhenInactive
        trace.removeAll()
        player.setApplicationActive(true)
        player.open(fixture, headers: [:], playWhenReady: true)
        player.setVolume(0.08, muted: false)
        record(suspendWhenInactive ? "suspend" : "baseline")
    }

    @objc private func playAVKit() {
        guard let url = Bundle.main.url(forResource: "caption-probe", withExtension: "mp4") else { return }
        closeAVKit()
        player.stop()
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .moviePlayback)
        try? audio.setActive(true)
        let item = AVPlayerItem(url: url)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.volume = 0.08
        let videoView = EnhancedPlayerView(player: avPlayer) {}
        videoView.frame = view.bounds
        videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(videoView, aboveSubview: player.view)
        self.avPlayer = avPlayer
        avPlayerView = videoView
        if let layer = videoView.layer as? AVPlayerLayer {
            pictureInPicture = AVPictureInPictureController(playerLayer: layer)
            pictureInPicture?.delegate = self
            pictureInPicture?.canStartPictureInPictureAutomaticallyFromInline = true
        }
        Task { @MainActor [weak self] in
            guard let self, let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                  self.avPlayer === avPlayer, let caption = group.options.first else { return }
            videoView.setSubtitleCapture(true) { [weak self] text in
                self?.captionLabel.text = text.isEmpty ? "" : "Inline: \(text)"
            }
            item.select(caption, in: group)
            avPlayer.play()
        }
    }

    @objc private func startPictureInPicture() {
        if pictureInPicture?.isPictureInPicturePossible == true {
            pictureInPicture?.startPictureInPicture()
        }
    }

    private func closeAVKit() {
        pictureInPicture?.stopPictureInPicture()
        pictureInPicture = nil
        avPlayer?.pause()
        avPlayer = nil
        avPlayerView?.close()
        avPlayerView?.removeFromSuperview()
        avPlayerView = nil
        captionLabel.text = ""
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        avPlayerView?.setPictureInPicture(true)
        recordPiP("will-start")
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        recordPiP("did-start")
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        avPlayerView?.setPictureInPicture(false)
        recordPiP("did-stop")
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
    ) {
        avPlayerView?.setPictureInPicture(false)
        recordPiP("failed: \(error.localizedDescription)")
    }

    private func recordPiP(_ event: String) {
        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("picture-in-picture.txt")
        try? event.write(to: path, atomically: true, encoding: .utf8)
    }

    @objc private func togglePlayback() {
        if player.playWhenReady { player.pause() } else { player.play() }
        record("manual")
    }

    @objc private func willResignActive() {
        record("inactive")
        if suspendWhenInactive { player.setApplicationActive(false) }
        record("inactive-applied")
    }

    @objc private func didBecomeActive() {
        record("active")
        if suspendWhenInactive { player.setApplicationActive(true) }
        record("active-applied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.record("active-plus-one")
        }
    }

    private func record(_ event: String) {
        guard player.state.status != .idle else { return }
        trace.append([
            "event": event,
            "time": ProcessInfo.processInfo.systemUptime,
            "position": player.state.position,
            "paused": player.state.paused,
            "requestedPlaying": player.playWhenReady,
            "tracks": player.state.tracks.filter { $0.type == "sub" }.count,
        ])
        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("lifecycle.json")
        if let data = try? JSONSerialization.data(withJSONObject: trace) {
            try? data.write(to: path, options: .atomic)
        }
    }
}
