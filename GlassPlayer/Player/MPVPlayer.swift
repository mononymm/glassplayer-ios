import Foundation
import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer
import Libmpv

/// A CAMetalLayer that works around MoltenVK quirks (same as the MPVKit demo).
final class MPVMetalLayer: CAMetalLayer {
    // MoltenVK sets drawableSize to 1x1 to force-complete presentation; ignore that.
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }

    // EDR (HDR) mode can only be switched on from the main thread.
    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.sync { super.wantsExtendedDynamicRangeContent = newValue }
            }
        }
    }
}

struct MPVTrack: Identifiable, Hashable {
    let id: Int
    let type: String          // "audio" / "sub" / "video"
    let title: String?
    let lang: String?
    let codec: String?
    let channels: Int?
    let isDefault: Bool
    let isExternal: Bool

    var label: String {
        var parts: [String] = []
        if let lang, !lang.isEmpty { parts.append(Locale.current.localizedString(forLanguageCode: lang) ?? lang.uppercased()) }
        if let title, !title.isEmpty, title != lang { parts.append(title) }
        if parts.isEmpty { parts.append("Track \(id)") }
        var extra: [String] = []
        if let codec, !codec.isEmpty { extra.append(MPVTrack.prettyCodec(codec)) }
        if let channels, channels > 0 { extra.append(MPVTrack.prettyChannels(channels)) }
        if isExternal { extra.append("External") }
        return extra.isEmpty ? parts.joined(separator: " · ") : parts.joined(separator: " · ") + "  (" + extra.joined(separator: " ") + ")"
    }

    static func prettyCodec(_ c: String) -> String {
        switch c.lowercased() {
        case "truehd": return "TrueHD"
        case "eac3": return "DD+"
        case "ac3": return "Dolby Digital"
        case "dts": return "DTS"
        case "dts-hd", "dtshd": return "DTS-HD"
        case "aac": return "AAC"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "hevc", "h265": return "HEVC"
        case "h264", "avc": return "H.264"
        case "av1": return "AV1"
        case "subrip", "srt": return "SRT"
        case "ass", "ssa": return "ASS"
        case "hdmv_pgs_subtitle", "pgs", "pgssub": return "PGS"
        case "dvd_subtitle", "vobsub": return "VobSub"
        default: return c.uppercased()
        }
    }

    static func prettyChannels(_ n: Int) -> String {
        switch n {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(n)ch"
        }
    }
}

/// Owns one libmpv instance. All UI-facing state is published on the main thread.
/// The playback position on its own, so only the views that show it redraw as it changes.
final class PlaybackClock: ObservableObject {
    @Published var position: Double = 0
}

/// Gives `content` the current position and redraws only itself as it changes.
struct LivePosition<Content: View>: View {
    @ObservedObject var clock: PlaybackClock
    @ViewBuilder let content: (Double) -> Content
    var body: some View { content(clock.position) }
}

final class MPVPlayer: ObservableObject {
    /// Changes many times a second, so it is not @Published: that redrew the whole player screen on
    /// every frame, and a menu that was open (subtitles, audio…) lost taps while the video played.
    /// Views that show the time watch `clock` instead.
    var position: Double = 0 { didSet { clock.position = position } }
    let clock = PlaybackClock()
    @Published var duration: Double = 0
    @Published var paused = false
    @Published var buffering = true
    @Published var ended = false
    @Published var loaded = false
    @Published var audioTracks: [MPVTrack] = []
    @Published var subTracks: [MPVTrack] = []
    @Published var aid: Int? = nil
    @Published var sid: Int? = nil
    @Published var mediaInfo: String = ""
    @Published var errorText: String? = nil
    @Published var chapterCount = 0
    @Published var chapterTimes: [Double] = []

    private(set) var mpv: OpaquePointer?
    private let queue = DispatchQueue(label: "glass.mpv", qos: .userInitiated)
    private var pendingURL: URL?
    private var pendingStart: Double = 0

    var hdr: Bool = UserDefaults.standard.object(forKey: "hdr") as? Bool ?? true

    // Observed property ids
    private var interruptObserver: NSObjectProtocol?
    private var keeperObservers: [NSObjectProtocol] = []

    /// mpv switches the app's audio off whenever it closes its audio output (a new episode, another
    /// audio track, after an interruption) and tells other apps they may resume. Music then started,
    /// took the audio (pausing the next episode) and the headphone buttons with it. A silent engine runs
    /// while the player is open: iOS won't switch off audio that's still running, so it stays ours.
    private let keeper = AVAudioEngine()
    private var keeperReady = false
    private var keeperWanted = false   // between start() and stop()

    // Now playing: headphone buttons, Lock Screen and Control Center.
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var nowPlayingTitle = ""
    private var nowPlayingSubtitle: String?
    private var npPosition = 0.0
    private var npAt = Date.distantPast

    private enum Obs: UInt64 {
        case timePos = 1, duration, pause, cache, trackCount, aid, sid, eof, idle, chapters
    }

    deinit {
        if let mpv {
            mpv_set_wakeup_callback(mpv, nil, nil)
            mpv_terminate_destroy(mpv)
        }
    }

    // MARK: lifecycle

    func start(layer: MPVMetalLayer) {
        guard mpv == nil else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        interruptObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in self?.audioInterrupted(note) }
        UIApplication.shared.beginReceivingRemoteControlEvents()
        enableRemoteCommands()
        keeperWanted = true
        startKeeper()
        let nc = NotificationCenter.default
        keeperObservers = [
            // a route change (headphones in or out) stops the engine
            nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: keeper, queue: .main) { [weak self] _ in
                self?.startKeeper()
            },
            // paused in the background: let the app sleep; it starts again on play or on return
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                if self?.paused == true { self?.keeper.stop() }
            },
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.startKeeper()
            },
        ]

        guard let handle = mpv_create() else {
            errorText = "Couldn't start the player."
            return
        }
        mpv = handle

        var wid = layer
        check(mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid))
        set("vo", "gpu-next")
        set("gpu-api", "vulkan")
        set("gpu-context", "moltenvk")
        set("hwdec", "videotoolbox")
        set("video-rotate", "no")
        set("keep-open", "yes")
        set("idle", "yes")
        set("cache", "yes")
        set("demuxer-max-bytes", "200MiB")
        set("demuxer-max-back-bytes", "50MiB")
        set("subs-match-os-language", "yes")
        set("subs-fallback", "yes")
        set("sub-auto", "fuzzy")
        set("sub-font-size", "46")
        set("sub-border-size", "2.5")
        set("sub-shadow-offset", "1")
        set("audio-channels", "auto-safe")
        // Without this mpv's iOS audio mixes with other apps: iOS then never makes Glass the "now
        // playing" app, so the headphone buttons went to (and started) the last music app, over the show.
        set("audio-exclusive", "yes")
        set("user-agent", "Glass/0.1 (iOS)")
        if hdr { set("target-colorspace-hint", "yes") }
        #if DEBUG
        mpv_request_log_messages(handle, "info")
        #endif

        check(mpv_initialize(handle))

        mpv_observe_property(handle, Obs.timePos.rawValue, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, Obs.duration.rawValue, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, Obs.pause.rawValue, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, Obs.cache.rawValue, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, Obs.trackCount.rawValue, "track-list/count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, Obs.aid.rawValue, "aid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, Obs.sid.rawValue, "sid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, Obs.eof.rawValue, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, Obs.chapters.rawValue, "chapter-list/count", MPV_FORMAT_INT64)

        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx else { return }
            let player = Unmanaged<MPVPlayer>.fromOpaque(ctx).takeUnretainedValue()
            player.readEvents()
        }, Unmanaged.passUnretained(self).toOpaque())

        if let url = pendingURL {
            pendingURL = nil
            load(url, start: pendingStart, pick: pick)   // keep Plex's track choice for this first file
        }
    }

    func stop() {
        guard let handle = mpv else { return }
        mpv = nil
        if let o = interruptObserver { NotificationCenter.default.removeObserver(o); interruptObserver = nil }
        for o in keeperObservers { NotificationCenter.default.removeObserver(o) }
        keeperObservers = []
        keeperWanted = false
        keeper.stop()     // before letting the audio go, so Music can pick up again once we're done
        disableRemoteCommands()
        UIApplication.shared.endReceivingRemoteControlEvents()
        mpv_set_wakeup_callback(handle, nil, nil)
        queue.async {
            mpv_terminate_destroy(handle)
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: control

    /// Audio and subtitles to turn on when the next file opens (what Plex has picked).
    struct TrackPick {
        enum Sub { case leave, off, embedded(Int), sidecar(URL) }
        var audio: Int?       // stream index in the file
        var sub: Sub = .leave
    }
    private var pick: TrackPick?
    /// Set by load(): un-pause once the new file has opened (see MPV_EVENT_FILE_LOADED).
    private let playOnLoad = NSLock()
    private var playOnLoadFlag = false

    func load(_ url: URL, start: Double = 0, pick: TrackPick? = nil) {
        self.pick = pick
        guard mpv != nil else {
            pendingURL = url
            pendingStart = start
            return
        }
        DispatchQueue.main.async {
            self.loaded = false
            self.ended = false
            self.duration = 0
            self.chapterCount = 0
            self.chapterTimes = []
            self.buffering = true
            self.position = start
        }
        set("start", start > 1 ? String(format: "%.3f", start) : "none")
        // keep-open pauses at the end of a file; a newly loaded file should always play. Un-pausing
        // here isn't enough: the finished file can reach its end again and re-pause before the new one
        // opens, so the pause is lifted again once it has opened.
        playOnLoad.lock(); playOnLoadFlag = true; playOnLoad.unlock()
        setProperty("pause", "no")
        let target = url.isFileURL ? url.path : url.absoluteString
        command(["loadfile", target, "replace"])
    }

    func togglePause() { setPaused(!paused) }
    func setPaused(_ p: Bool) {
        // After an interruption iOS may not say it's over, so take the audio back on resume.
        if !p { try? AVAudioSession.sharedInstance().setActive(true); startKeeper() }
        setProperty("pause", p ? "yes" : "no")
    }

    // MARK: - now playing (headphone buttons, Lock Screen, Control Center)

    /// Title and episode line shown on the Lock Screen and in Control Center.
    func setNowPlaying(title: String, subtitle: String?) {
        nowPlayingTitle = title
        nowPlayingSubtitle = subtitle
        updateNowPlaying()
    }

    private func enableRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        func add(_ cmd: MPRemoteCommand, _ handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
            cmd.isEnabled = true
            remoteTargets.append((cmd, cmd.addTarget(handler: handler)))
        }
        add(c.playCommand) { [weak self] _ in self?.setPaused(false); return .success }
        add(c.pauseCommand) { [weak self] _ in self?.setPaused(true); return .success }
        add(c.togglePlayPauseCommand) { [weak self] _ in self?.togglePause(); return .success }
        c.skipForwardCommand.preferredIntervals = [30]
        add(c.skipForwardCommand) { [weak self] _ in self?.seek(by: 30); return .success }
        c.skipBackwardCommand.preferredIntervals = [10]
        add(c.skipBackwardCommand) { [weak self] _ in self?.seek(by: -10); return .success }
        add(c.changePlaybackPositionCommand) { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.seek(to: e.positionTime)
            return .success
        }
    }

    private func disableRemoteCommands() {
        for (cmd, target) in remoteTargets { cmd.removeTarget(target) }
        remoteTargets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func updateNowPlaying() {
        guard mpv != nil else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: nowPlayingTitle,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : 1.0,
        ]
        if let s = nowPlayingSubtitle, !s.isEmpty { info[MPMediaItemPropertyArtist] = s }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        npPosition = position
        npAt = Date()
    }

    /// iOS runs the Lock Screen clock on its own; only resend after a jump (seek, chapter).
    private func nowPlayingTimeChanged() {
        let expected = npPosition + (paused ? 0 : Date().timeIntervalSince(npAt))
        if abs(position - expected) > 2 { updateNowPlaying() }
    }

    /// An alarm, timer or call takes the audio, which stalls mpv without pausing it, so the
    /// play button still said "playing" and the first tap only paused. Pause mpv as well, so
    /// one tap resumes; when the interruption ends, reconnect mpv's audio output.
    private func audioInterrupted(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            // iOS also sends a stale "began" when the app returns from being suspended: not a real one
            if let r = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt,
               r == AVAudioSession.InterruptionReason.appWasSuspended.rawValue { return }
            setPaused(true)
        case .ended:
            try? AVAudioSession.sharedInstance().setActive(true)
            startKeeper()      // first, so mpv reopening its output can't switch the audio off
            command(["ao-reload"])
        @unknown default:
            break
        }
    }

    /// Starts the silent engine (see `keeper`). Cheap: it renders zeros at volume 0.
    private func startKeeper() {
        guard keeperWanted else { return }
        if !keeperReady {
            guard let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else { return }
            let silence = AVAudioSourceNode(format: fmt) { silent, _, _, buffers -> OSStatus in
                silent.pointee = true
                for b in UnsafeMutableAudioBufferListPointer(buffers) {
                    if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
                }
                return noErr
            }
            keeper.attach(silence)
            keeper.connect(silence, to: keeper.mainMixerNode, format: fmt)
            keeper.mainMixerNode.outputVolume = 0
            keeperReady = true
        }
        if !keeper.isRunning { try? keeper.start() }
    }

    func seek(to seconds: Double) {
        command(["seek", String(format: "%.3f", max(0, seconds)), "absolute+exact"])
        DispatchQueue.main.async { self.position = max(0, seconds) }
    }

    func seek(by seconds: Double) {
        command(["seek", String(format: "%.3f", seconds), "relative"])
    }

    func chapter(_ delta: Int) {
        command(["add", "chapter", String(delta)])
    }

    func selectAudio(_ id: Int?) { setProperty("aid", id.map(String.init) ?? "no") }
    func selectSub(_ id: Int?) { setProperty("sid", id.map(String.init) ?? "no") }

    func setVideoEnabled(_ on: Bool) { setProperty("vid", on ? "auto" : "no") }

    /// The MoltenVK renderer doesn't watch for size changes, so re-open the video output
    /// (briefly switching the video track off and on) to make it pick up the new size.
    private var resizeWork: DispatchWorkItem?
    func surfaceResized() {
        guard mpv != nil else { return }
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.mpv != nil, self.loaded else { return }
            let vid = self.getString("vid") ?? "auto"
            guard vid != "no" else { return }
            self.setProperty("vid", "no")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.setProperty("vid", vid) }
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    // MARK: low level

    private func set(_ name: String, _ value: String) {
        guard let mpv else { return }
        check(mpv_set_option_string(mpv, name, value))
    }

    func setProperty(_ name: String, _ value: String) {
        guard let mpv else { return }
        check(mpv_set_property_string(mpv, name, value))
    }

    func command(_ args: [String]) {
        guard let mpv else { return }
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cargs.append(nil)
        defer {
            for p in cargs { if let p { free(UnsafeMutablePointer(mutating: p)) } }
        }
        cargs.withUnsafeMutableBufferPointer { buf in
            _ = check(mpv_command(mpv, buf.baseAddress))
        }
    }

    func getString(_ name: String) -> String? {
        guard let mpv, let c = mpv_get_property_string(mpv, name) else { return nil }
        defer { mpv_free(c) }
        return String(cString: c)
    }

    func getInt(_ name: String) -> Int? {
        guard let mpv else { return nil }
        var v: Int64 = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_INT64, &v) >= 0 ? Int(v) : nil
    }

    func getDouble(_ name: String) -> Double? {
        guard let mpv else { return nil }
        var v: Double = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &v) >= 0 ? v : nil
    }

    func getFlag(_ name: String) -> Bool {
        guard let mpv else { return false }
        var v: Int32 = 0
        mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &v)
        return v != 0
    }

    @discardableResult
    private func check(_ status: Int32) -> Int32 {
        if status < 0 {
            print("mpv error: \(String(cString: mpv_error_string(status)))")
        }
        return status
    }

    // MARK: events

    fileprivate func readEvents() {
        queue.async { [weak self] in
            guard let self else { return }
            while let mpv = self.mpv {
                guard let event = mpv_wait_event(mpv, 0) else { break }
                let id = event.pointee.event_id
                if id == MPV_EVENT_NONE { break }
                self.handle(event.pointee)
                if id == MPV_EVENT_SHUTDOWN { break }
            }
        }
    }

    private func handle(_ event: mpv_event) {
        switch event.event_id {
        case MPV_EVENT_PROPERTY_CHANGE:
            guard let raw = event.data else { return }
            let prop = raw.assumingMemoryBound(to: mpv_event_property.self).pointee
            handleProperty(id: event.reply_userdata, prop: prop)
        case MPV_EVENT_FILE_LOADED:
            playOnLoad.lock()
            let play = playOnLoadFlag
            playOnLoadFlag = false
            playOnLoad.unlock()
            if play { setProperty("pause", "no") }
            let info = buildMediaInfo()
            DispatchQueue.main.async {
                self.loaded = true
                self.buffering = false
                self.mediaInfo = info
            }
            applyPick()
            refreshTracks()
            // the chapter count is watched for changes, so an episode with the same number of chapters
            // as the last one wouldn't update the marks on the scrub bar: read them for every file
            refreshChapters()
        case MPV_EVENT_END_FILE:
            if let raw = event.data {
                let end = raw.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                if end.reason == MPV_END_FILE_REASON_ERROR {
                    let msg = String(cString: mpv_error_string(end.error))
                    DispatchQueue.main.async { self.errorText = "Couldn't play this file (\(msg))." }
                }
            }
        case MPV_EVENT_VIDEO_RECONFIG, MPV_EVENT_AUDIO_RECONFIG:
            let info = buildMediaInfo()
            let audio = event.event_id == MPV_EVENT_AUDIO_RECONFIG
            DispatchQueue.main.async {
                self.mediaInfo = info
                if audio { self.updateNowPlaying() }   // keep the Lock Screen and headphone buttons ours
            }
        case MPV_EVENT_LOG_MESSAGE:
            if let raw = event.data {
                let m = raw.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                print("[mpv \(String(cString: m.prefix))] \(String(cString: m.text))", terminator: "")
            }
        default:
            break
        }
    }

    private func handleProperty(id: UInt64, prop: mpv_event_property) {
        guard let obs = Obs(rawValue: id) else { return }
        let data = prop.data
        func dbl() -> Double? {
            guard prop.format == MPV_FORMAT_DOUBLE, let data else { return nil }
            return data.assumingMemoryBound(to: Double.self).pointee
        }
        func flag() -> Bool? {
            guard prop.format == MPV_FORMAT_FLAG, let data else { return nil }
            return data.assumingMemoryBound(to: Int32.self).pointee != 0
        }
        func str() -> String? {
            guard prop.format == MPV_FORMAT_STRING, let data,
                  let c = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee else { return nil }
            return String(cString: c)
        }
        switch obs {
        case .timePos:
            if let v = dbl() { DispatchQueue.main.async { self.position = v; self.nowPlayingTimeChanged() } }
        case .duration:
            if let v = dbl() { DispatchQueue.main.async { self.duration = v; self.updateNowPlaying() } }
        case .pause:
            if let v = flag() { DispatchQueue.main.async { self.paused = v; self.updateNowPlaying() } }
        case .cache:
            if let v = flag() { DispatchQueue.main.async { self.buffering = v } }
        case .eof:
            if let v = flag() { DispatchQueue.main.async { self.ended = v } }
        case .trackCount:
            refreshTracks()
        case .aid:
            let v = str().flatMap { Int($0) }
            DispatchQueue.main.async { self.aid = v }
            let info = buildMediaInfo()
            DispatchQueue.main.async { self.mediaInfo = info }
        case .sid:
            let v = str().flatMap { Int($0) }
            DispatchQueue.main.async { self.sid = v }
        case .chapters:
            refreshChapters()
        case .idle:
            break
        }
    }

    private func refreshChapters() {
        let n = getInt("chapter-list/count") ?? 0
        let times = (0..<n).compactMap { getDouble("chapter-list/\($0)/time") }
        DispatchQueue.main.async {
            self.chapterCount = n
            self.chapterTimes = times
        }
    }

    /// Follows Plex: its audio track, and its subtitle track (or none) for this account.
    private func applyPick() {
        guard let p = pick else { return }
        pick = nil
        let count = getInt("track-list/count") ?? 0
        func track(_ type: String, ffIndex: Int) -> Int? {
            for i in 0..<count {
                let q = "track-list/\(i)/"
                guard getString(q + "type") == type, getString(q + "external") != "yes",
                      getInt(q + "ff-index") == ffIndex else { continue }
                return getInt(q + "id")
            }
            return nil
        }
        if let a = p.audio, let id = track("audio", ffIndex: a) { setProperty("aid", String(id)) }
        switch p.sub {
        case .leave: break
        case .off: setProperty("sid", "no")
        case .embedded(let n): if let id = track("sub", ffIndex: n) { setProperty("sid", String(id)) }
        case .sidecar(let url): command(["sub-add", url.absoluteString, "select"])
        }
    }

    private func refreshTracks() {
        let count = getInt("track-list/count") ?? 0
        var audio: [MPVTrack] = []
        var subs: [MPVTrack] = []
        for i in 0..<count {
            let p = "track-list/\(i)/"
            guard let type = getString(p + "type"), let tid = getInt(p + "id") else { continue }
            let t = MPVTrack(
                id: tid,
                type: type,
                title: getString(p + "title"),
                lang: getString(p + "lang"),
                codec: getString(p + "codec"),
                channels: getInt(p + "demux-channel-count"),
                isDefault: getString(p + "default") == "yes",
                isExternal: getString(p + "external") == "yes"
            )
            if type == "audio" { audio.append(t) } else if type == "sub" { subs.append(t) }
        }
        DispatchQueue.main.async {
            self.audioTracks = audio
            self.subTracks = subs
        }
    }

    /// "2160p · HEVC · HDR10 · TrueHD 7.1" — same idea as the desktop Glass panel.
    func buildMediaInfo() -> String {
        var parts: [String] = []
        if let h = getInt("video-params/h"), h > 0 {
            let w = getInt("video-params/w") ?? 0
            let label: String
            if w >= 3200 || h >= 1800 { label = "2160p" }
            else if w >= 1800 || h >= 1000 { label = "1080p" }
            else if w >= 1200 || h >= 700 { label = "720p" }
            else { label = "\(h)p" }
            parts.append(label)
        }
        if let v = getString("video-format") ?? getString("video-codec-name") {
            parts.append(MPVTrack.prettyCodec(v))
        }
        if let gamma = getString("video-params/gamma") {
            if gamma == "pq" { parts.append("HDR10") }
            else if gamma == "hlg" { parts.append("HLG") }
        }
        // average bitrate of the whole file, like Plex shows it
        if let size = getInt("file-size"), let dur = getDouble("duration"), size > 0, dur > 1 {
            let mbps = Double(size) * 8 / dur / 1_000_000
            parts.append(mbps >= 10 ? String(format: "%.0f Mbps", mbps) : String(format: "%.1f Mbps", mbps))
        }
        if let a = getString("audio-codec-name") {
            var s = MPVTrack.prettyCodec(a)
            if let ch = getInt("audio-params/channel-count"), ch > 0 { s += " " + MPVTrack.prettyChannels(ch) }
            parts.append(s)
        }
        return parts.joined(separator: " · ")
    }
}
