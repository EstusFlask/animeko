/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import AVFoundation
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

private final class MpvSampleBufferProbe: UIViewController {
    private let player = MpvPlayer()
    private let status = UILabel()
    private var automatic = true
    private var lastPiP = false
    private var timer: Timer?
    private var preservesAssLayout = true
    private var lastSample = 0.0
    private var samples = [[String: Any]]()

    override func viewDidLoad() {
        super.viewDidLoad()
        player.view.frame = view.bounds
        player.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(player.view)
        status.textColor = .white
        status.text = "Ready"
        let bar = UIStackView(arrangedSubviews: [
            button("Play MKV", #selector(open)),
            button("Preserve ASS", #selector(toggleAssLayout)),
            button("PiP SRT", #selector(useImportedSubtitle)),
            button("Hide Subs", #selector(hideSubtitles)),
            button("1× / 2.5×", #selector(changeSpeed)),
            button("Start PiP", #selector(startPiP)),
            button("Pause / Play", #selector(togglePause)),
            button("Seek", #selector(seek)),
            status,
        ])
        bar.spacing = 10
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
        ])
        NotificationCenter.default.addObserver(
            self, selector: #selector(willResign), name: UIApplication.willResignActiveNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(willEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(didActivate), name: UIApplication.didBecomeActiveNotification, object: nil
        )
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.monitorPlayback() }
    }

    deinit { timer?.invalidate() }

    private func button(_ title: String, _ action: Selector) -> UIButton {
        let button = UIButton(configuration: .filled())
        button.setTitle(title, for: .normal)
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    @objc private func open() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localVideo = documents.appendingPathComponent("source-video.mkv")
        let localSubtitle = documents.appendingPathComponent("source-video.ass")
        let usesLocalFixture = FileManager.default.fileExists(atPath: localVideo.path)
        guard let url = usesLocalFixture ? localVideo : Bundle.main.url(forResource: "probe", withExtension: "mkv") else { return }
        samples = []
        player.open(url, headers: [:], playWhenReady: true)
        player.setVolume(0.06, muted: false)
        player.setPictureInPictureAutomatic(automatic)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            if usesLocalFixture {
                guard self.player.addSubtitle(localSubtitle.absoluteString) else {
                    self.record("source-ass-failed")
                    return
                }
            } else if let track = self.player.state.tracks.first(where: { $0.type == "sub" }) {
                self.player.selectSubtitle(track.id)
            }
            self.record("opened")
        }
    }

    @objc private func toggleAssLayout() {
        preservesAssLayout.toggle()
        record(preservesAssLayout ? "preserve-ass" : "plain-text")
    }

    @objc private func useImportedSubtitle() {
        guard let url = Bundle.main.url(forResource: "probe", withExtension: "srt"),
              let contents = try? Data(contentsOf: url) else { return }
        preservesAssLayout = false
        player.selectSubtitle(-1)
        player.setSubtitleDelay(0)
        player.setPictureInPictureSubtitle(contents, fileExtension: "srt")
        record("imported-subtitle")
    }

    @objc private func hideSubtitles() {
        player.selectSubtitle(-1)
        player.setPictureInPictureSubtitle(nil, fileExtension: "")
        record("subtitles-off")
    }

    @objc private func changeSpeed() {
        player.setSpeed(player.state.speed > 1.5 ? 1 : 2.5)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.record("rate-changed") }
    }

    @objc private func startPiP() { player.enterPictureInPicture() }

    @objc private func seek() {
        let target: Int64 = player.state.position < 20 ? 30_000 : 5_000
        record("seek")
        player.seek(to: target) { [weak self] in self?.record("seek-completed") }
    }

    @objc private func togglePause() {
        if player.playWhenReady { player.pause() } else { player.play() }
        record(player.playWhenReady ? "play" : "pause")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.record("after-toggle") }
    }

    @objc private func willResign() {
        player.setApplicationActive(false)
        record("inactive")
    }

    @objc private func didActivate() {
        player.setApplicationActive(true)
        record("active")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.record("after-active") }
    }

    @objc private func didEnterBackground() {
        player.applicationDidEnterBackground()
        record("background")
    }

    @objc private func willEnterForeground() {
        player.applicationWillEnterForeground()
        record("foreground")
    }

    private func monitorPlayback() {
        guard player.state.status == .ready else { return }
        _ = player.readSubtitleText(capture: true, preserveAssLayout: preservesAssLayout)
        let now = ProcessInfo.processInfo.systemUptime
        if !player.state.paused, now - lastSample >= 1 {
            lastSample = now
            record("playing")
        }
        let active = player.isInPictureInPicture
        guard active != lastPiP else { return }
        lastPiP = active
        record(active ? "pip-start" : "pip-stop")
        if active {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.record("pip-after-two-seconds") }
        }
    }

    private func record(_ event: String) {
        let state = player.state
        let layer = player.view.subviews.compactMap { $0.layer as? AVSampleBufferDisplayLayer }.first
        let timebase = layer?.controlTimebase
        let readyForDisplay: Bool
        if #available(iOS 17.4, *) {
            readyForDisplay = layer?.isReadyForDisplay == true
        } else {
            readyForDisplay = layer?.status == .rendering
        }
        status.text = "\(Int(state.position)) s · \(state.droppedFrames) drops" + (preservesAssLayout ? " · ASS" : " · plain")
        samples.append([
            "event": event, "position": state.position, "rate": state.speed, "paused": state.paused,
            "uptime": ProcessInfo.processInfo.systemUptime, "preservesAssLayout": preservesAssLayout,
            "width": state.width, "height": state.height, "droppedFrames": state.droppedFrames,
            "pictureInPictureSupported": player.supportsPictureInPicture,
            "pictureInPicturePossible": player.isPictureInPicturePossible, "pictureInPictureActive": player.isInPictureInPicture,
            "primarySubtitle": player.primarySubtitleId(),
            "secondaryText": player.readSubtitleSample(-2),
            "subtitleCount": state.tracks.filter { $0.type == "sub" }.count,
            "displayStatus": layer?.status.rawValue ?? -1,
            "displayError": (layer?.error as NSError?)?.code ?? 0,
            "requiresFlush": layer?.requiresFlushToResumeDecoding ?? false,
            "readyForDisplay": readyForDisplay,
            "clockPosition": timebase.map { CMTimebaseGetTime($0).seconds } ?? -1,
            "clockRate": timebase.map { CMTimebaseGetRate($0) } ?? -1,
        ])
        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("sample-buffer-pip.json")
        if let data = try? JSONSerialization.data(withJSONObject: samples) {
            try? data.write(to: path, options: .atomic)
        }
    }
}
