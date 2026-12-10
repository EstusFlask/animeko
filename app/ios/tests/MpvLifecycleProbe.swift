/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import UIKit

@MainActor
final class MpvLifecycleProbe: UIViewController {
    private let player = MpvPlayer()
    private var suspendWhenInactive = false
    private var trace = [[String: Any]]()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        player.view.frame = view.bounds
        player.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(player.view)

        let buttons = UIStackView(arrangedSubviews: [
            button("Baseline", action: #selector(playBaseline)),
            button("Pause when inactive", action: #selector(playWithSuspension)),
            button("Play / Pause", action: #selector(togglePlayback)),
        ])
        buttons.spacing = 16
        buttons.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(buttons)
        NSLayoutConstraint.activate([
            buttons.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            buttons.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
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

    private func open(suspendWhenInactive: Bool) {
        guard let fixture = Bundle.main.url(forResource: "probe", withExtension: "mkv") else { return }
        self.suspendWhenInactive = suspendWhenInactive
        trace.removeAll()
        player.setApplicationActive(true)
        player.open(fixture, headers: [:], playWhenReady: true)
        player.setVolume(0.08, muted: false)
        record(suspendWhenInactive ? "suspend" : "baseline")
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
