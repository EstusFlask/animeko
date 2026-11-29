/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import AVFoundation
import Darwin
import MobileVLCKit
import UIKit
import application

/// VLC owns demuxing, decoding, audio time stretching and the original media buffer.
final class VlcPlayerBridge: NSObject, ISwiftVlcPlayer {
    private static let configureEvents: Void = {
        VLCLibrary.sharedEventsConfiguration = VLCEventsLegacyConfiguration()
    }()
    private let player: VLCMediaPlayer
    private let container = VlcVideoView(frame: .zero)
    private var requestedPlay = false
    private var ready = false
    private var closed = false
    private var openError = false
    private var desiredRate: Float = 1
    private var volume: Float = 1
    private var muted = false
    private var aspect = 0
    private var aspectString: UnsafeMutablePointer<CChar>?
    private var pendingSeek: (() -> Void)?
    private var seekTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var source: (uri: String, headers: [String: String])?
    private var previousSnapshotStatus: Int32 = -1

    var view: UIView { container }

    override init() {
        _ = Self.configureEvents
        player = VLCMediaPlayer(options: [
            "--no-video-title-show", "--network-caching=1500", "--file-caching=300",
            "--audio-time-stretch", "--no-sub-autodetect-file"
        ])
        super.init()
        player.drawable = container.drawable
        container.isUserInteractionEnabled = false
        container.onLayout = { [weak self] in self?.updateVideoLayout() }
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard self?.source != nil else { return }
            guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  type == AVAudioSession.InterruptionType.began.rawValue else { return }
            self?.pause()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard self?.source != nil else { return }
            guard let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            self?.pause()
        })
    }

    func open(uri: String, headers: [String: String], startPositionMillis: Int64, playWhenReady: Bool) {
        stop()
        openError = false
        guard !closed, let url = URL(string: uri) else { openError = true; return }
        source = (uri, headers)
        requestedPlay = playWhenReady
        ready = false
        previousSnapshotStatus = -1
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let media = VLCMedia(url: url)
        for (name, value) in headers {
            switch name.lowercased() {
            case "user-agent": media.addOption(":http-user-agent=\(value)")
            case "referer": media.addOption(":http-referrer=\(value)")
            default: break // Other HTTP headers are handled by the authenticated byte relay.
            }
        }
        if startPositionMillis > 0 {
            media.addOption(":start-time=\(Double(startPositionMillis) / 1000)")
        }
        player.media = media
        player.play()
        player.rate = desiredRate
        setVolume(volume: volume, muted: muted)
    }

    func snapshot() -> VlcPlaybackSnapshot {
        let state = player.state
        let nativePlaying = player.isPlaying
        if nativePlaying || state == .playing || state == .paused {
            if !ready { container.setNeedsLayout() }
            ready = true
        }
        if nativePlaying && !requestedPlay { player.pause() }
        let status: Int32
        if closed { status = 0 }
        else if openError || state == .error { status = 4 }
        else if player.media == nil { status = 0 }
        else if state == .ended { status = 3 }
        else { status = ready ? 2 : 1 }
        let stats = player.media?.statistics
        let size = player.videoSize
        let positionMillis = Int64(player.time.intValue)
        let durationMillis = Int64(player.media?.length.intValue ?? 0)
        if status != previousSnapshotStatus {
            NSLog("Animeko VLC snapshot status=%d cachedState=%ld nativePlaying=%d position=%lld duration=%lld",
                  status, state.rawValue, nativePlaying ? 1 : 0, positionMillis, durationMillis)
            previousSnapshotStatus = status
        }
        return VlcPlaybackSnapshot(
            status: status,
            playWhenReady: requestedPlay,
            buffering: state == .opening || state == .buffering,
            positionMillis: positionMillis,
            durationMillis: durationMillis,
            rate: player.rate,
            videoWidth: Int32(size.width), videoHeight: Int32(size.height),
            readBytes: Int64(UInt32(truncatingIfNeeded: stats?.readBytes ?? 0)),
            decodedVideoFrames: Int64(stats?.decodedVideo ?? 0),
            decodedAudioFrames: Int64(stats?.decodedAudio ?? 0),
            droppedVideoFrames: Int64(stats?.lostPictures ?? 0),
            droppedAudioBuffers: Int64(stats?.lostAudioBuffers ?? 0),
            audioTracks: tracks(player.audioTrackIndexes, player.audioTrackNames),
            subtitleTracks: tracks(player.videoSubTitlesIndexes, player.videoSubTitlesNames),
            selectedAudioTrack: player.currentAudioTrackIndex,
            selectedSubtitleTrack: player.currentVideoSubTitleIndex,
            nativePlaying: nativePlaying
        )
    }

    func play() {
        requestedPlay = true
        player.play()
        player.rate = desiredRate
    }

    func pause() {
        requestedPlay = false
        player.pause()
    }

    func stop() {
        finishSeek()
        requestedPlay = false
        ready = false
        player.stop()
        player.media = nil
        source = nil
    }

    func close() {
        guard !closed else { return }
        closed = true
        stop()
        player.drawable = nil
        container.onLayout = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        player.videoAspectRatio = nil
        free(aspectString)
        aspectString = nil
    }

    func seekTo(positionMillis: Int64, completion: @escaping () -> Void) {
        finishSeek()
        guard !closed, player.media != nil else { completion(); return }
        if player.state == .ended, let currentSource = source {
            let intent = requestedPlay
            open(uri: currentSource.uri, headers: currentSource.headers,
                 startPositionMillis: positionMillis, playWhenReady: intent)
        } else if player.isSeekable {
            player.time = VLCTime(int: Int32(clamping: positionMillis))
        } else {
            completion()
            return
        }
        pendingSeek = completion
        let started = Date()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let elapsed = Date().timeIntervalSince(started)
            let position = Int64(self.player.time.intValue)
            if self.player.state == .error || elapsed >= 5 ||
                (elapsed >= 0.15 && abs(position - positionMillis) <= 1500) {
                self.finishSeek()
            }
        }
        seekTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishSeek() {
        seekTimer?.invalidate()
        seekTimer = nil
        let completion = pendingSeek
        pendingSeek = nil
        completion?()
    }

    func setRate(rate: Float) {
        desiredRate = rate
        player.rate = rate
    }

    func setVolume(volume: Float, muted: Bool) {
        self.volume = volume
        self.muted = muted
        player.audio?.volume = Int32((volume * 100).rounded())
        player.audio?.isMuted = muted
    }

    func setAspectRatio(mode: Int32) {
        aspect = Int(mode)
        updateVideoLayout()
    }

    private func updateVideoLayout() {
        let bounds = container.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        player.videoAspectRatio = nil
        free(aspectString)
        aspectString = nil
        if aspect == 1 {
            aspectString = strdup("\(Int(bounds.width * 100)):\(Int(bounds.height * 100))")
            player.videoAspectRatio = aspectString
        }
        var frame = bounds
        let size = player.videoSize
        if aspect == 2, size.width > 0, size.height > 0 {
            let scale = max(bounds.width / size.width, bounds.height / size.height)
            frame = CGRect(x: (bounds.width - size.width * scale) / 2,
                           y: (bounds.height - size.height * scale) / 2,
                           width: size.width * scale, height: size.height * scale)
        }
        container.drawable.frame = frame
    }

    func selectAudioTrack(id: Int32) { player.currentAudioTrackIndex = id }
    func selectSubtitleTrack(id: Int32) { player.currentVideoSubTitleIndex = id }
    func setSubtitleDelay(delayMillis: Int64) { player.currentVideoSubTitleDelay = Int(clamping: delayMillis * 1000) }

    func addSubtitle(uri: String) -> Bool {
        guard let url = URL(string: uri) else { return false }
        return player.addPlaybackSlave(url, type: .subtitle, enforce: false) == 0
    }

    private func tracks(_ indexes: [Any]?, _ names: [Any]?) -> [VlcTrack] {
        zip(indexes ?? [], names ?? []).compactMap { id, name in
            guard let value = id as? NSNumber, value.int32Value >= 0 else { return nil }
            return VlcTrack(id: value.int32Value, name: String(describing: name))
        }
    }
}

private final class VlcVideoView: UIView {
    let drawable = UIView()
    var onLayout: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        addSubview(drawable)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}
