/*
 * Copyright (C) 2026 OpenAni and contributors.
 * Use of this source code is governed by the GNU AGPLv3 license.
 */

import AVFoundation
import AVKit
import Libmpv
import MediaPlayer
import QuartzCore
import UIKit

final class MpvPlayer {
    enum Status: Int32 { case idle, opening, ready, ended, failed }

    struct Track {
        let id: Int32
        let type: String
        let name: String
        let language: String?
        let selected: Bool
    }

    struct State {
        var status = Status.idle
        var paused = true
        var buffering = false
        var position = 0.0
        var duration = 0.0
        var speed = 1.0
        var width: Int32 = 0
        var height: Int32 = 0
        var cacheSpeed: Int64 = -1
        var droppedFrames: Int64 = 0
        var tracks: [Track] = []
        var primarySubtitleId: Int32 = -1
    }

    private struct Seek {
        let position: Int64
        let completion: () -> Void
    }

    let view = UIView()
    private(set) var state = State()
    private(set) var playWhenReady = false
    private var client: OpaquePointer?
    private var surface: MpvMetalView?
    private var sampleBufferOutput: MpvSampleBufferOutput?
    private var timer: Timer?
    private var activeSeek: Seek?
    private var nextSeek: Seek?
    private var sawSeekEvent = false
    private var desiredSpeed: Float = 1
    private var volume: Float = 1
    private var muted = false
    private var aspect: Int32 = 0
    private var hidesNativeSubtitles = false
    private var capturesNativeSubtitles = false
    private var preservesAssLayout = true
    private var primarySubtitleCodec: String?
    private var stripsPrimaryAss = false
    private var subtitleFontScale: Float = 1
    private var subtitleDelay = 0.0
    private let pictureInPictureSubtitleTitle = UUID().uuidString
    private var pictureInPictureSubtitle: (file: URL, id: Int32)?
    private let editedAssTitle = UUID().uuidString
    private var editedAssSubtitle: Int32?
    private var applicationActive = true
    private var needsPausedFrameAfterBackground = false
    private var automaticallyEntersPictureInPicture = false
    private var pictureInPictureTransition: DispatchWorkItem?

    var supportsPictureInPicture: Bool { sampleBufferOutput != nil }
    var isPictureInPicturePossible: Bool { sampleBufferOutput?.isPossible == true }
    var isInPictureInPicture: Bool { sampleBufferOutput?.isActive == true }

    private static let bitmapSubtitleCodecs: Set<String> = ["dvd_subtitle", "hdmv_pgs_subtitle", "dvb_subtitle", "xsub"]
    private static let assSubtitleCodecs: Set<String> = ["ass", "ssa"]
    private static let pictureInPictureSubtitleScale = "1.65"
    private static let subtitleFontOptions: [(String, String)] = {
        guard let font = Bundle.main.url(
            forResource: "NotoSansCJKsc-Regular", withExtension: "otf", subdirectory: "SubtitleFonts/Fonts"
        ) else { return [] }
        return [
            ("sub-fonts-dir", font.deletingLastPathComponent().path),
            ("sub-font", "Noto Sans CJK SC"),
        ]
    }()

    init() {
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
    }

    func open(_ url: URL, headers: [String: String], playWhenReady: Bool) {
        stop()
        state.status = .opening
        self.playWhenReady = playWhenReady
        state.paused = !playWhenReady || !applicationActive
        desiredSpeed = 1
        guard let handle = mpv_create() else {
            state.status = .failed
            return
        }
        client = handle
        let screen = view.window?.screen ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.keyWindow != nil }?.screen ?? UIScreen.main
        let layer: CALayer
        let outputOptions: [(String, String)]
        if UIDevice.current.userInterfaceIdiom == .pad,
           AVPictureInPictureController.isPictureInPictureSupported(),
           mpv_set_option_string(handle, "avfoundation-composite-osd", "yes") >= 0 {
            let hasImmediatePresentation = mpv_set_option_string(handle, "avfoundation-display-immediately", "yes") >= 0
            let output = MpvSampleBufferOutput(player: self, frame: view.bounds, usesPlaybackClock: hasImmediatePresentation)
            output.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(output)
            sampleBufferOutput = output
            layer = output.displayLayer
            outputOptions = [("vo", "avfoundation"), ("hwdec", "videotoolbox")]
        } else {
            let image = MpvMetalView(frame: view.bounds, screen: screen)
            image.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(image)
            surface = image
            layer = image.metalLayer
            outputOptions = [("vo", "gpu-next"), ("gpu-api", "vulkan"), ("gpu-context", "moltenvk"), ("hwdec", "auto-safe")]
        }

        var windowID = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
        let options = outputOptions + Self.subtitleFontOptions + [
            ("config", "no"), ("terminal", "no"), ("input-default-bindings", "no"), ("sub-auto", "no"),
            ("sub-use-margins", "no"),
            ("ao", "audiounit"), ("hr-seek", "yes"),
            // Limit queued audio at the previous rate and smooth video timing corrections as it drains.
            ("audio-buffer", "0.08"), ("autosync", "30"),
            ("cache", "yes"), ("demuxer-max-bytes", "32MiB"), ("demuxer-max-back-bytes", "32MiB"),
            ("pause", state.paused ? "yes" : "no"), ("idle", "yes"), ("keep-open", "yes"),
        ]
        guard mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &windowID) >= 0,
              options.allSatisfy({ mpv_set_option_string(handle, $0.0, $0.1) >= 0 }),
              mpv_initialize(handle) >= 0 else {
            stop()
            state.status = .failed
            return
        }

        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .moviePlayback)
        try? audio.setActive(true)
        setVolume(volume, muted: muted)
        setAspectRatio(aspect)
        applySubtitleFontScale()
        for property in ["pause", "paused-for-cache", "eof-reached"] {
            mpv_observe_property(handle, 0, property, MPV_FORMAT_FLAG)
        }
        for property in ["time-pos", "duration", "speed", "video-out-params/aspect"] {
            mpv_observe_property(handle, 0, property, MPV_FORMAT_DOUBLE)
        }
        for property in ["width", "height", "cache-speed", "frame-drop-count", "current-tracks/sub/id"] {
            mpv_observe_property(handle, 0, property, MPV_FORMAT_INT64)
        }
        mpv_observe_property(handle, 0, "track-list", MPV_FORMAT_NODE)
        mpv_observe_property(handle, 0, "current-tracks/sub/codec", MPV_FORMAT_STRING)
        mpv_request_log_messages(handle, "error")
        setHeaders(headers, on: handle)
        timer = Timer(timeInterval: 0.025, repeats: true) { [weak self] _ in self?.readEvents() }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        if !command(["loadfile", url.absoluteString, "replace"], asyncID: 1) {
            stop()
            state.status = .failed
        }
    }

    func play() {
        playWhenReady = true
        applyPauseState()
    }

    func pause() {
        playWhenReady = false
        applyPauseState()
    }

    func applicationDidEnterBackground() {
        needsPausedFrameAfterBackground = sampleBufferOutput != nil && state.width > 0 &&
            (state.status == .ready || state.status == .ended) && !playWhenReady
    }

    func applicationWillEnterForeground() {
        if needsPausedFrameAfterBackground { sampleBufferOutput?.restoreFrameIfNeeded() }
    }

    func setApplicationActive(_ active: Bool) {
        guard applicationActive != active else { return }
        applicationActive = active
        pictureInPictureTransition?.cancel()
        pictureInPictureTransition = nil
        if active {
            exitPictureInPicture()
        } else if playWhenReady && automaticallyEntersPictureInPicture && isPictureInPicturePossible && !isInPictureInPicture {
            // Keep frames flowing while AVKit begins the system animation.
            let transition = DispatchWorkItem { [weak self] in
                self?.pictureInPictureTransition = nil
                self?.applyPauseState()
            }
            pictureInPictureTransition = transition
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: transition)
        }
        applyPauseState()
        if active {
            let restorePausedFrame = needsPausedFrameAfterBackground
            needsPausedFrameAfterBackground = false
            if let output = sampleBufferOutput, !output.isPresenting {
                let flushed = output.restoreFrameIfNeeded()
                if flushed || restorePausedFrame {
                    // The retained frame stays visible while a seek refreshes decoding after suspension.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak output] in
                        guard let self, let output, self.sampleBufferOutput === output, self.applicationActive,
                              !output.isPresenting, self.activeSeek == nil, self.nextSeek == nil,
                              self.state.position.isFinite else { return }
                        self.seek(to: Int64(max(0, self.state.position) * 1_000)) {}
                    }
                }
            }
        }
    }

    private func applyPauseState() {
        let canRender = applicationActive || pictureInPictureTransition != nil || sampleBufferOutput?.isPresenting == true
        state.paused = !playWhenReady || !canRender
        set("pause", state.paused ? "yes" : "no")
        sampleBufferOutput?.updatePlaybackClock()
    }

    func setPictureInPictureAutomatic(_ enabled: Bool) {
        automaticallyEntersPictureInPicture = enabled
        sampleBufferOutput?.setAutomatic(enabled)
    }

    func enterPictureInPicture() { sampleBufferOutput?.start() }
    func exitPictureInPicture() { sampleBufferOutput?.stop() }

    fileprivate func pictureInPicturePresentationChanged() {
        pictureInPictureTransition?.cancel()
        pictureInPictureTransition = nil
        applySubtitleFontScale()
        _ = readSubtitleText(capture: capturesNativeSubtitles, preserveAssLayout: preservesAssLayout)
        updatePictureInPictureSubtitle()
        applyPauseState()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        activeSeek = nil
        nextSeek = nil
        sawSeekEvent = false
        hidesNativeSubtitles = false
        capturesNativeSubtitles = false
        primarySubtitleCodec = nil
        stripsPrimaryAss = false
        subtitleDelay = 0
        let subtitleFile = pictureInPictureSubtitle?.file
        pictureInPictureSubtitle = nil
        editedAssSubtitle = nil
        needsPausedFrameAfterBackground = false
        pictureInPictureTransition?.cancel()
        pictureInPictureTransition = nil
        state = State()
        playWhenReady = false
        let oldSurface = surface
        oldSurface?.removeFromSuperview()
        surface = nil
        let oldSampleBufferOutput = sampleBufferOutput
        sampleBufferOutput = nil
        oldSampleBufferOutput?.dispose()
        oldSampleBufferOutput?.removeFromSuperview()
        if let handle = client {
            client = nil
            // Keep the layer alive until the native video output releases it.
            DispatchQueue.global(qos: .utility).async {
                withExtendedLifetime((oldSurface, oldSampleBufferOutput)) { mpv_terminate_destroy(handle) }
                if let subtitleFile { try? FileManager.default.removeItem(at: subtitleFile) }
            }
        }
    }

    func seek(to position: Int64, completion: @escaping () -> Void) {
        let shouldSchedule = activeSeek == nil && nextSeek == nil
        nextSeek = Seek(position: max(0, position), completion: completion)
        if shouldSchedule {
            // Requests submitted together share the last target before mpv renders a frame.
            DispatchQueue.main.async { [weak self] in self?.startPendingSeek() }
        }
    }

    func setSpeed(_ speed: Float) {
        guard speed.isFinite, speed > 0, speed != desiredSpeed else { return }
        desiredSpeed = speed
        set("speed", String(speed))
    }

    func setVolume(_ value: Float, muted: Bool) {
        volume = value
        self.muted = muted
        set("volume", String(Double(value) * 100))
        set("mute", muted ? "yes" : "no")
    }

    func setAspectRatio(_ mode: Int32) {
        aspect = mode
        surface?.aspectMode = mode
        sampleBufferOutput?.displayLayer.videoGravity = switch mode {
        case 1: .resize
        case 2: .resizeAspectFill
        default: .resizeAspect
        }
    }

    func selectAudio(_ id: Int32) { set("aid", id >= 0 ? String(id) : "no") }
    func selectSubtitle(_ id: Int32) {
        if editedAssSubtitle != nil && id != primarySubtitleId() {
            _ = setEditedAssSubtitle(nil, trackId: -1)
        }
        set("sid", id >= 0 ? String(id) : "no")
    }
    func setSubtitleDelay(_ seconds: Double) {
        subtitleDelay = seconds
        set("sub-delay", String(seconds))
        if pictureInPictureSubtitle != nil || editedAssSubtitle != nil { set("secondary-sub-delay", String(seconds)) }
    }

    func setSubtitleFontScale(_ scale: Float) {
        subtitleFontScale = scale
        applySubtitleFontScale()
    }

    private func applySubtitleFontScale() {
        set("sub-scale", sampleBufferOutput?.isPresenting == true ? Self.pictureInPictureSubtitleScale : String(subtitleFontScale))
    }

    func primarySubtitleId() -> Int32 {
        guard let client else { return -1 }
        var id: Int64 = -1
        guard mpv_get_property(client, "current-tracks/sub/id", MPV_FORMAT_INT64, &id) >= 0 else { return -1 }
        return Int32(clamping: id)
    }

    func selectSubtitleForSampling(_ id: Int32) -> Bool {
        guard let client else { return false }
        if id == primarySubtitleId(), id >= 0 { return true }
        if editedAssSubtitle != nil { return false }
        if pictureInPictureSubtitle != nil && sampleBufferOutput?.isPresenting == true { return false }
        guard mpv_set_property_string(client, "secondary-sub-visibility", "no") >= 0 else { return false }
        return mpv_set_property_string(client, "secondary-sid", id >= 0 ? String(id) : "no") >= 0
    }

    func readSubtitleSample(_ id: Int32) -> String {
        guard let client else { return "" }
        return stringProperty(id == primarySubtitleId() ? "sub-text" : "secondary-sub-text", on: client) ?? ""
    }

    func readSubtitleText(capture: Bool, preserveAssLayout: Bool) -> String {
        capturesNativeSubtitles = capture
        preservesAssLayout = preserveAssLayout
        guard let client else { return "" }
        let stripAss = !preserveAssLayout && primarySubtitleCodec.map(Self.assSubtitleCodecs.contains) == true
        if stripAss != stripsPrimaryAss {
            stripsPrimaryAss = stripAss
            set("sub-ass-override", stripAss ? "strip" : "scale")
        }
        let canUseTextOverlay = primarySubtitleCodec.map {
            !Self.bitmapSubtitleCodecs.contains($0) && (!preserveAssLayout || !Self.assSubtitleCodecs.contains($0))
        } ?? false
        let readsText = (capture || stripAss) && canUseTextOverlay && sampleBufferOutput?.isPresenting != true
        let shouldHide = editedAssSubtitle != nil || readsText
        if shouldHide != hidesNativeSubtitles {
            guard mpv_set_property_string(client, "sub-visibility", shouldHide ? "no" : "yes") >= 0 else { return "" }
            hidesNativeSubtitles = shouldHide
        }
        return readsText && editedAssSubtitle == nil ? stringProperty("sub-text", on: client) ?? "" : ""
    }

    func isAuxiliarySubtitle(_ id: Int32) -> Bool {
        id == editedAssSubtitle || id == pictureInPictureSubtitle?.id
    }

    func assSubtitleSource(_ trackId: Int32) -> String? {
        guard let client, trackId >= 0, trackId == primarySubtitleId(),
              let codec = stringProperty("current-tracks/sub/codec", on: client),
              Self.assSubtitleCodecs.contains(codec) else { return nil }
        return stringProperty("current-tracks/sub/external-filename", on: client) ?? stringProperty("path", on: client)
    }

    func assSubtitleStreamIndex(_ trackId: Int32) -> Int32 {
        guard let client, trackId == primarySubtitleId(),
              stringProperty("current-tracks/sub/external-filename", on: client) == nil,
              let index = stringProperty("current-tracks/sub/ff-index", on: client) else { return -1 }
        return Int32(index) ?? -1
    }

    func setEditedAssSubtitle(_ script: String?, trackId: Int32) -> Bool {
        guard let client else { return false }
        let previous = editedAssSubtitle
        if let script {
            guard trackId == primarySubtitleId(),
                  command(["sub-add", "memory://" + script, "auto", editedAssTitle]) else { return false }
            var root = mpv_node()
            guard mpv_get_property(client, "track-list", MPV_FORMAT_NODE, &root) >= 0 else { return false }
            defer { mpv_free_node_contents(&root) }
            guard let next = tracks(from: root).last(where: {
                $0.type == "sub" && $0.name == editedAssTitle && $0.id != previous
            }) else { return false }
            editedAssSubtitle = next.id
        } else {
            guard previous != nil else { return true }
            editedAssSubtitle = nil
        }
        updatePictureInPictureSubtitle()
        _ = readSubtitleText(capture: capturesNativeSubtitles, preserveAssLayout: preservesAssLayout)
        if let previous { _ = command(["sub-remove", String(previous)]) }
        return true
    }

    func addSubtitle(_ uri: String) -> Bool {
        let path = URL(string: uri).flatMap { $0.isFileURL ? $0.path : nil } ?? uri
        return command(["sub-add", path, "select"])
    }

    func setPictureInPictureSubtitle(_ contents: Data?, fileExtension: String) {
        guard let client, sampleBufferOutput != nil else { return }
        if let previous = pictureInPictureSubtitle {
            set("secondary-sub-visibility", "no")
            _ = command(["sub-remove", String(previous.id)])
            try? FileManager.default.removeItem(at: previous.file)
            pictureInPictureSubtitle = nil
        }
        guard let contents, !contents.isEmpty else {
            if editedAssSubtitle != nil { updatePictureInPictureSubtitle() }
            return
        }
        let ext = fileExtension.lowercased()
        let format = ["ass", "ssa", "srt", "vtt"].contains(ext) ? ext : "srt"
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(format)
        do {
            try contents.write(to: file, options: .atomic)
        } catch {
            return
        }
        var trackList = mpv_node()
        guard command(["sub-add", file.path, "auto", pictureInPictureSubtitleTitle]),
              mpv_get_property(client, "track-list", MPV_FORMAT_NODE, &trackList) >= 0 else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        defer { mpv_free_node_contents(&trackList) }
        guard let added = tracks(from: trackList).first(where: { $0.type == "sub" && $0.name == pictureInPictureSubtitleTitle }) else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        pictureInPictureSubtitle = (file, added.id)
        set("secondary-sub-pos", "100")
        set("secondary-sub-scale", Self.pictureInPictureSubtitleScale)
        set("secondary-sub-delay", String(subtitleDelay))
        updatePictureInPictureSubtitle()
    }

    private func updatePictureInPictureSubtitle() {
        if let editedAssSubtitle {
            set("secondary-sub-ass-override", "no")
            set("secondary-sub-pos", "100")
            set("secondary-sub-delay", String(subtitleDelay))
            set("secondary-sid", String(editedAssSubtitle))
            set("secondary-sub-visibility", "yes")
            return
        }
        guard let subtitle = pictureInPictureSubtitle else { return }
        set("secondary-sub-ass-override", "strip")
        let presenting = sampleBufferOutput?.isPresenting == true
        // The inline UI owns layout for imported text. The video layer supplies it to AVKit during PiP.
        set("secondary-sid", presenting ? String(subtitle.id) : "no")
        set("secondary-sub-visibility", presenting ? "yes" : "no")
    }

    private func set(_ property: String, _ value: String) {
        if let client { mpv_set_property_string(client, property, value) }
    }

    private func stringProperty(_ property: String, on handle: OpaquePointer) -> String? {
        guard let value = mpv_get_property_string(handle, property) else { return nil }
        defer { mpv_free(value) }
        return String(cString: value)
    }

    private func startPendingSeek() {
        guard activeSeek == nil, let seek = nextSeek else { return }
        nextSeek = nil
        activeSeek = seek
        sawSeekEvent = false
        if !command(["seek", String(Double(seek.position) / 1000), "absolute+exact"], asyncID: 2) {
            finishSeek()
        }
    }

    private func finishSeek() {
        let completion = activeSeek?.completion
        activeSeek = nil
        startPendingSeek()
        completion?()
    }

    private func setHeaders(_ headers: [String: String], on handle: OpaquePointer) {
        let lines = headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        guard !lines.isEmpty else { return }
        let allocated = lines.map { strdup($0) }
        defer { for pointer in allocated { free(pointer) } }
        var entries = allocated.map { field -> mpv_node in
            var node = mpv_node()
            node.format = MPV_FORMAT_STRING
            node.u.string = field
            return node
        }
        entries.withUnsafeMutableBufferPointer { values in
            var list = mpv_node_list(num: Int32(values.count), values: values.baseAddress, keys: nil)
            withUnsafeMutablePointer(to: &list) { listPointer in
                var node = mpv_node()
                node.format = MPV_FORMAT_NODE_ARRAY
                node.u.list = listPointer
                mpv_set_property(handle, "http-header-fields", MPV_FORMAT_NODE, &node)
            }
        }
    }

    private func command(_ arguments: [String], asyncID: UInt64? = nil) -> Bool {
        guard let client else { return false }
        let allocated = arguments.map { strdup($0) }
        defer { for pointer in allocated { free(pointer) } }
        guard allocated.allSatisfy({ $0 != nil }) else { return false }
        var values = allocated.map { $0.map { UnsafePointer($0) } }
        values.append(nil)
        let result = values.withUnsafeMutableBufferPointer { args in
            if let asyncID { return mpv_command_async(client, asyncID, args.baseAddress) }
            return mpv_command(client, args.baseAddress)
        }
        return result >= 0
    }

    private func readEvents() {
        guard let client else { return }
        defer {
            if let output = sampleBufferOutput {
                output.updatePlaybackClock()
                if state.status == .ready && state.width > 0 && state.position > 0.5 {
                    output.prepare(automatic: automaticallyEntersPictureInPicture)
                }
            }
        }
        while self.client == client, let pointer = mpv_wait_event(client, 0) {
            let event = pointer.pointee
            switch event.event_id {
            case MPV_EVENT_NONE:
                return
            case MPV_EVENT_FILE_LOADED:
                state.status = .ready
            case MPV_EVENT_SEEK:
                if activeSeek != nil { sawSeekEvent = true }
            case MPV_EVENT_PLAYBACK_RESTART:
                if sawSeekEvent {
                    var position = state.position
                    if mpv_get_property(client, "time-pos", MPV_FORMAT_DOUBLE, &position) >= 0 {
                        state.position = position
                    }
                    sawSeekEvent = false
                    finishSeek()
                }
            case MPV_EVENT_COMMAND_REPLY:
                if event.error < 0 {
                    if event.reply_userdata == 1 { state.status = .failed }
                    if event.reply_userdata == 2 { finishSeek() }
                }
            case MPV_EVENT_END_FILE:
                if let end = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee {
                    if end.reason == MPV_END_FILE_REASON_EOF { state.status = .ended }
                    if end.reason == MPV_END_FILE_REASON_ERROR { state.status = .failed }
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                if let property = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee {
                    read(property)
                }
            case MPV_EVENT_LOG_MESSAGE:
                if let message = event.data?.assumingMemoryBound(to: mpv_event_log_message.self).pointee {
                    // URLs and request headers can contain credentials.
                    let prefix = String(cString: message.prefix)
                    NSLog("Animeko mpv reported an error from %@", prefix)
                }
            default:
                break
            }
        }
    }

    private func read(_ property: mpv_event_property) {
        guard let name = property.name else { return }
        let key = String(cString: name)
        if key == "current-tracks/sub/id" {
            state.primarySubtitleId = if property.format == MPV_FORMAT_INT64, let data = property.data {
                Int32(clamping: data.load(as: Int64.self))
            } else {
                -1
            }
            return
        }
        if key == "current-tracks/sub/codec" {
            primarySubtitleCodec = nil
            if property.format == MPV_FORMAT_STRING,
               let codec = property.data?.load(as: UnsafePointer<CChar>?.self) {
                primarySubtitleCodec = String(cString: codec)
            }
            return
        }
        guard let data = property.data else { return }
        switch key {
        case "pause": state.paused = data.load(as: Int32.self) != 0
        case "paused-for-cache": state.buffering = data.load(as: Int32.self) != 0
        case "eof-reached":
            if data.load(as: Int32.self) != 0 {
                if state.status == .ready { state.status = .ended }
            } else if state.status == .ended {
                state.status = .ready
            }
        case "time-pos": state.position = data.load(as: Double.self)
        case "duration": state.duration = data.load(as: Double.self)
        case "speed": state.speed = data.load(as: Double.self)
        case "video-out-params/aspect":
            let aspect = data.load(as: Double.self)
            if aspect.isFinite, aspect > 0 { surface?.videoAspect = CGFloat(aspect) }
        case "width": state.width = Int32(clamping: data.load(as: Int64.self))
        case "height": state.height = Int32(clamping: data.load(as: Int64.self))
        case "cache-speed": state.cacheSpeed = data.load(as: Int64.self)
        case "frame-drop-count": state.droppedFrames = data.load(as: Int64.self)
        case "track-list":
            state.tracks = tracks(from: data.load(as: mpv_node.self))
                .filter { $0.type != "sub" || $0.name != pictureInPictureSubtitleTitle }
        default: break
        }
    }

    private func tracks(from root: mpv_node) -> [Track] {
        guard root.format == MPV_FORMAT_NODE_ARRAY, let list = root.u.list?.pointee,
              let rows = list.values else { return [] }
        return (0..<Int(list.num)).compactMap { index in
            let row = rows[index]
            guard row.format == MPV_FORMAT_NODE_MAP, let fields = row.u.list?.pointee,
                  let values = fields.values, let keys = fields.keys else { return nil }
            var id: Int32?
            var type = ""
            var title = ""
            var language = ""
            var selected = false
            for field in 0..<Int(fields.num) {
                guard let key = keys[field] else { continue }
                let value = values[field]
                switch String(cString: key) {
                case "id" where value.format == MPV_FORMAT_INT64: id = Int32(clamping: value.u.int64)
                case "type" where value.format == MPV_FORMAT_STRING: type = String(cString: value.u.string)
                case "title" where value.format == MPV_FORMAT_STRING: title = String(cString: value.u.string)
                case "lang" where value.format == MPV_FORMAT_STRING: language = String(cString: value.u.string)
                case "selected" where value.format == MPV_FORMAT_FLAG: selected = value.u.flag != 0
                default: break
                }
            }
            guard let id else { return nil }
            return Track(id: id, type: type, name: title.isEmpty ? (language.isEmpty ? "#\(id)" : language) : title,
                         language: language.isEmpty ? nil : language, selected: selected)
        }
    }
}

private final class MpvSampleBufferLayer: AVSampleBufferDisplayLayer {
    // The video output enqueues from its rendering thread. UIKit can replay the last sample on the main thread.
    private let sampleLock = NSLock()
    private var lastSample: CMSampleBuffer?

    override func enqueue(_ sampleBuffer: CMSampleBuffer) {
        sampleLock.withLock {
            lastSample = sampleBuffer
            super.enqueue(sampleBuffer)
        }
    }

    func replayLastSample() {
        sampleLock.withLock {
            if let lastSample { super.enqueue(lastSample) }
        }
    }
}

private final class MpvSampleBufferOutput: UIView, AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate {
    override class var layerClass: AnyClass { MpvSampleBufferLayer.self }

    var displayLayer: MpvSampleBufferLayer { layer as! MpvSampleBufferLayer }
    var isPossible: Bool { controller?.isPictureInPicturePossible == true }
    var isActive: Bool { controller?.isPictureInPictureActive == true }
    private(set) var isPresenting = false
    private weak var player: MpvPlayer?
    private var controller: AVPictureInPictureController?
    private var lastClockRate: Double?
    private var lastDuration: Double?
    private var lastPaused: Bool?
    private var previousSkipIntervals: (forward: [NSNumber], backward: [NSNumber])?

    init(player: MpvPlayer, frame: CGRect, usesPlaybackClock: Bool) {
        self.player = player
        super.init(frame: frame)
        isUserInteractionEnabled = false
        displayLayer.videoGravity = .resizeAspect
        if usesPlaybackClock {
            var timebase: CMTimebase?
            if CMTimebaseCreateWithSourceClock(
                allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase
            ) == noErr {
                displayLayer.controlTimebase = timebase
            }
        }
    }

    required init?(coder: NSCoder) { return nil }

    func prepare(automatic: Bool) {
        guard controller == nil, window != nil else { return }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = automatic
        controller = pip
        if displayLayer.controlTimebase != nil {
            let commands = MPRemoteCommandCenter.shared()
            previousSkipIntervals = (commands.skipForwardCommand.preferredIntervals, commands.skipBackwardCommand.preferredIntervals)
            commands.skipForwardCommand.preferredIntervals = [15]
            commands.skipBackwardCommand.preferredIntervals = [15]
        }
        pip.invalidatePlaybackState()
    }

    func setAutomatic(_ enabled: Bool) {
        controller?.canStartPictureInPictureAutomaticallyFromInline = enabled
    }

    var hasDisplayedFrame: Bool {
        if #available(iOS 17.4, *) { return displayLayer.isReadyForDisplay }
        return displayLayer.status == .rendering
    }

    @discardableResult
    func restoreFrameIfNeeded() -> Bool {
        let flushed = flushFailedRenderer()
        if flushed || !hasDisplayedFrame { displayLayer.replayLastSample() }
        return flushed
    }

    private func flushFailedRenderer() -> Bool {
        if #available(iOS 17.0, *) {
            let renderer = displayLayer.sampleBufferRenderer
            guard renderer.requiresFlushToResumeDecoding || renderer.status == .failed else { return false }
            renderer.flush()
        } else {
            guard displayLayer.requiresFlushToResumeDecoding || displayLayer.status == .failed else { return false }
            displayLayer.flush()
        }
        return true
    }

    func updatePlaybackClock(force: Bool = false) {
        guard let player else { return }
        let state = player.state
        if let timebase = displayLayer.controlTimebase, state.position.isFinite {
            let upperBound = state.duration > 0 ? max(0, state.duration - 0.001) : state.position
            let position = max(0, min(upperBound, state.position))
            let isAdvancing = state.status == .ready && !state.paused && !state.buffering
                && (state.duration <= 0 || state.position < upperBound)
            let rate = isAdvancing && state.speed.isFinite ? state.speed : 0
            let clockPosition = CMTimebaseGetTime(timebase).seconds
            if force || lastClockRate != rate || !clockPosition.isFinite || abs(clockPosition - position) > 0.25 {
                CMTimebaseSetRateAndAnchorTime(
                    timebase, rate: rate, anchorTime: CMTime(seconds: position, preferredTimescale: 1_000),
                    immediateSourceTime: CMClockGetTime(CMClockGetHostTimeClock())
                )
                lastClockRate = rate
            }
        }
        if force || lastDuration != state.duration || lastPaused != state.paused {
            lastDuration = state.duration
            lastPaused = state.paused
            controller?.invalidatePlaybackState()
        }
    }

    func start() {
        guard isPossible && !isPresenting else { return }
        controller?.startPictureInPicture()
    }

    func stop() {
        if isActive { controller?.stopPictureInPicture() }
    }

    func dispose() {
        stop()
        controller?.delegate = nil
        controller = nil
        if let intervals = previousSkipIntervals {
            let commands = MPRemoteCommandCenter.shared()
            commands.skipForwardCommand.preferredIntervals = intervals.forward
            commands.skipBackwardCommand.preferredIntervals = intervals.backward
        }
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        _ = flushFailedRenderer()
        displayLayer.replayLastSample()
        isPresenting = true
        player?.pictureInPicturePresentationChanged()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isPresenting = false
        restoreFrameIfNeeded()
        player?.pictureInPicturePresentationChanged()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
    ) {
        isPresenting = false
        player?.pictureInPicturePresentationChanged()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        if playing { player?.play() } else { player?.pause() }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        guard let player, player.state.status == .ready || player.state.status == .ended else { return .invalid }
        if displayLayer.controlTimebase != nil, player.state.duration.isFinite, player.state.duration > 0 {
            return CMTimeRange(start: .zero, duration: CMTime(seconds: player.state.duration, preferredTimescale: 1_000))
        }
        return CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        player?.state.paused ?? true
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    func pictureInPictureController(
        _ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void
    ) {
        let interval = skipInterval.seconds
        guard let player, interval.isFinite, interval != 0, player.state.position.isFinite,
              player.state.duration.isFinite, player.state.duration > 0 else { completionHandler(); return }
        let seconds = min(max(player.state.position + (interval > 0 ? 15 : -15), 0), player.state.duration)
        var completed = false
        let finish = { [weak self] in
            guard !completed else { return }
            completed = true
            self?.updatePlaybackClock(force: true)
            completionHandler()
        }
        // AVKit must leave its seeking state even if the source stops answering during a seek.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: finish)
        player.seek(to: Int64(seconds * 1_000), completion: finish)
    }
}

private final class MpvMetalView: UIView {
    let metalLayer = CAMetalLayer()
    var videoAspect: CGFloat = 16.0 / 9.0 {
        didSet { if oldValue != videoAspect { setNeedsLayout() } }
    }
    var aspectMode: Int32 = 0 {
        didSet { if oldValue != aspectMode { setNeedsLayout() } }
    }

    init(frame: CGRect, screen: UIScreen) {
        super.init(frame: frame)
        clipsToBounds = true
        // MoltenVK samples the drawable dimensions during video reconfiguration.
        // Scale the fixed render surface in Core Animation for viewport changes.
        let nativeSize = screen.nativeBounds.size
        let size = CGSize(width: max(nativeSize.width, nativeSize.height), height: min(nativeSize.width, nativeSize.height))
        let scale = screen.nativeScale
        metalLayer.bounds = CGRect(x: 0, y: 0, width: size.width / scale, height: size.height / scale)
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = size
        layer.addSublayer(metalLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("MpvMetalView requires a screen") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty else { return }
        let picture = AVMakeRect(aspectRatio: CGSize(width: videoAspect, height: 1), insideRect: metalLayer.bounds)
        let widthScale = bounds.width / picture.width
        let heightScale = bounds.height / picture.height
        let transform: CGAffineTransform
        switch aspectMode {
        case 1:
            transform = CGAffineTransform(scaleX: widthScale, y: heightScale)
        case 2:
            let scale = max(widthScale, heightScale)
            transform = CGAffineTransform(scaleX: scale, y: scale)
        default:
            let scale = min(widthScale, heightScale)
            transform = CGAffineTransform(scaleX: scale, y: scale)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        metalLayer.setAffineTransform(transform)
        CATransaction.commit()
    }
}
