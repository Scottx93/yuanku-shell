import SwiftUI
import WebKit
import AVFoundation
import VLCKit

/// VLC / FFmpeg video engine (official VLCKit 4.0.0-b1, LGPL-2.1;
/// FFmpeg codecs
/// inside) for wide format support (MKV/WMV/AVI/FLV/TS/WebM...).
///
/// Realtime AI subtitles stay on the proven v5.6 pipeline: the
/// existing AVPlayer keeps running muted in sync and its
/// MTAudioProcessingTap feeds SpeechAnalyzer exactly as before
/// (watchdog / unlimited auto-recover / opening-audio buffer /
/// 150ms translation throttle unchanged). VLC renders picture +
/// audible sound; this engine only follows the AVPlayer clock.
///
/// v6.0 fix: libVLC does not use iOS cookie storage, so cookies
/// are copied into the VLCMedia cookie jar before play, and
/// drift seeks no longer fire while VLC is opening/buffering.
///
/// v6.1 fix (user 2026-12-21 02:58: picture+sound present but
/// subtitles "一直快速的跑"): AVPlayer starts instantly while
/// VLC spends seconds opening/buffering (plus 2s network
/// caching), so the muted subtitle source ran seconds AHEAD of
/// the audible VLC sound and every subtitle landed early /
/// raced. The old drift correction also gated on
/// player.isPlaying, which apparently never read true on device
/// (v6.0 log: no drift lines at all), so the gap never closed.
/// Now a 0.25s timer owns alignment:
/// - VLC running is judged by state == .playing OR its clock
///   actually advancing, never isPlaying alone.
/// - While VLC is not running yet, or AV is 1.0-3.0s ahead,
///   AVPlayer (the subtitle source) is HELD paused until VLC
///   catches up to within 0.4s, then resumed. Subtitles can
///   therefore never run ahead of the heard audio.
/// - Big jumps (scrub / swipe, |diff| > 3s) seek VLC to the AV
///   clock instead of holding.
/// - network-caching cut 2000 -> 500ms (LAN) so VLC sound
///   itself is not delayed behind the subtitles.
/// - If VLC still has not started after watchdog reloads, the
///   hold is released so playback is never frozen forever.
/// Manual pause/play goes through setUserPlaying so the hold
/// never fights the user; tapping play while held overrides.
///
/// v6.2 fix (user 2026-12-21 05:24, log 03:14): VLC ahead of
/// a FROZEN AV clock (av stuck at 9.3 for ~50s, subtitles
/// stalled) while drift correction seeked VLC back to that
/// frozen av every ~2s forever, and nothing ever resumed AV.
/// AV had stalled (not held: held=false, no hold logs) under
/// dual-stream + precache contention. Now:
/// - VLC ahead by 1-3.5s: NO seek. AV catches up naturally;
///   subtitles lagging heard audio slightly is fine, running
///   ahead is the failure. Seek VLC back only beyond 3.5s
///   AND only while AV is actually advancing -- never seek
///   VLC to a frozen AV clock (that was the loop).
/// - AV frozen >2.5s while userPlaying and not held: force
///   resume AV (throttled, logged); still frozen >8s: seek
///   AV to just behind VLC once per freeze episode (new
///   range request usually unstalls it).
/// - Hold resume (diff < 0.4, incl. VLC ahead) is checked
///   before the VLC-not-running branch, so a buffering VLC
///   can no longer trap the hold.
/// - New-URL sync / manual play always resume AV, so the
///   hold flag can never desync from AV's real state.
final class VLCEngine: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let player = VLCMediaPlayer()
    /// VLCKit 4 owns the AVPictureInPictureController; it hands us
    /// this window controller through the drawable's
    /// pictureInPictureReady block once the video output exists.
    /// Strong: the drawable view only weakly references the
    /// engine, so no retain cycle back here.
    private var pipController: VLCPictureInPictureWindowControlling?
    /// Strong: player.drawable is untyped id; the wrapper must
    /// outlive every host view. It weakly references us back.
    let pipDrawable = VLCPiPDrawable()
    @Published private(set) var isPiPActive = false
    private var lastPiPInvalidateAt = Date.distantPast

    override init() {
        super.init()
        player.delegate = self
        pipDrawable.engine = self
        player.drawable = pipDrawable
    }

    /// Point the drawable wrapper at the host view currently on
    /// screen (called from VLCDrawableView make/update).
    func attachDrawableHost(_ host: UIView) {
        pipDrawable.engine = self
        if pipDrawable.hostView !== host {
            pipDrawable.hostView = host
        }
        if (player.drawable as? VLCPiPDrawable) !== pipDrawable {
            player.drawable = pipDrawable
        }
    }
    /// AVPlayer clock + play/pause, wired by the player view.
    /// The muted AVPlayer is the subtitle source, so holding it
    /// holds the subtitles exactly.
    var avTimeProvider: (() -> Double?)?
    var avSetPlaying: ((Bool, Float) -> Void)?
    var avSeekTo: ((Double) -> Void)?
    private(set) var isHoldingAV = false
    /// AVPlayer cannot open this format (.ts/MKV/...): VLC plays
    /// alone, no alignment holds against a dead AV clock, and
    /// the UI clock is fed from VLC via onClock.
    var avUnsupported = false
    var onClock: ((Double, Double, Bool) -> Void)?
    /// VLC never started after watchdog reloads: view falls back
    /// to the AVPlayer picture instead of a black screen (4K).
    var onFailed: (() -> Void)?
    private var failedNotified = false
    /// True while user scrubs: alignment must not resume AV.
    var alignmentSuspended = false

    private var currentURL: URL?
    private var loadingURL: URL?
    private var loadedAt = Date.distantPast
    private var lastSeekAt = Date.distantPast
    private var lastStateLogAt = Date.distantPast
    private var retries = 0
    private var timer: Timer?
    private var userPlaying = true
    private var holdDisabledUntil = Date.distantPast
    private var lastVlcTime: Double = 0
    private var lastVlcAdvanceAt = Date.distantPast
    private var lastAvTime: Double = -1
    private var lastAvAdvanceAt = Date()
    private var lastAvResumeAt = Date.distantPast
    private var avFrozenSeekDone = false
    // Latest sync parameters, so the async cookie fetch loads
    // with the freshest clock/playing/rate instead of stale ones.
    private var pendingTime: Double = 0
    private var pendingPlaying = false
    private var pendingRate: Float = 1

    func sync(url: URL, time: Double, playing: Bool, rate: Float) {
        pendingTime = time
        pendingPlaying = playing
        pendingRate = rate
        // While AV is held by us its rate reads 0; that is not a
        // user pause, so do not overwrite user intent with it.
        if !isHoldingAV { userPlaying = playing }
        ensureTimer()
        if currentURL != url {
            if loadingURL == url { return } // cookie fetch in flight
            loadingURL = url
            retries = 0
            failedNotified = false
            if isHoldingAV { avSetPlaying?(true, rate) }
            isHoldingAV = false
            lastAvTime = -1
            lastAvAdvanceAt = Date()
            avFrozenSeekDone = false
            holdDisabledUntil = .distantPast
            lastVlcTime = 0
            lastVlcAdvanceAt = .distantPast
            load(url: url)
            return
        }
        if player.rate != rate { player.rate = rate }
        if playing && !player.isPlaying
            && (player.state == .paused || player.state == .stopped
                || player.state == .stopping || player.state == .error) {
            player.play()
        }
        if !playing && !isHoldingAV && player.isPlaying {
            player.pause()
        }
    }

    /// Manual play/pause from the UI. Also drives VLC directly,
    /// since the AVPlayer time observer may not tick while held.
    func setUserPlaying(_ playing: Bool) {
        userPlaying = playing
        pendingPlaying = playing
        if playing {
            if isHoldingAV {
                // Tapping play while held = manual override:
                // release AV and don't re-hold for a while.
                isHoldingAV = false
                holdDisabledUntil = Date().addingTimeInterval(15)
                AppLog.write("player", "vlc hold released by manual play")
            }
            if !player.isPlaying { player.play() }
            avSetPlaying?(true, pendingRate)
        } else {
            isHoldingAV = false
            player.pause()
        }
    }

    private func ensureTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func seek(to seconds: Double) {
        pendingTime = seconds
        player.time = VLCTime(int: Int32(max(seconds, 0) * 1000))
        lastSeekAt = Date()
    }
    func setRate(_ rate: Float) {
        pendingRate = rate
        player.rate = rate
        pipController?.invalidatePlaybackState()
    }

    // MARK: Picture in Picture (VLCKit 4)
    //
    // MobileVLCKit 3.x (the old tylerjonesio package) had no PiP
    // path at all, and in VLC mode the AVPlayerLayer is not in the
    // hierarchy, so the AVPlayer PiP controller had nothing to
    // attach to and the button silently did nothing. VLCKit 4's
    // libVLC vout creates its own AVPictureInPictureController
    // when the drawable conforms to VLCPictureInPictureDrawable;
    // VLCPiPDrawable below does, and forwards the window
    // controller here. PiP shows the VLC picture (no subtitle
    // overlay, same as AVPlayer PiP).
    func attachPiPController(_ controller: VLCPictureInPictureWindowControlling) {
        pipController = controller
        controller.stateChangeEventHandler = { [weak self] started in
            Task { @MainActor in
                guard let self else { return }
                self.isPiPActive = started
                AppLog.write("player", "vlc pip \(started ? "will start" : "did stop")")
                self.pipController?.invalidatePlaybackState()
            }
        }
        controller.invalidatePlaybackState()
        AppLog.write("player", "vlc pip controller ready")
    }

    func togglePiP() {
        guard UserDefaults.standard.object(forKey: "videoPiPEnabled") as? Bool ?? true else {
            AppLog.write("player", "vlc pip toggle ignored: video PiP disabled in settings")
            return
        }
        if isPiPActive {
            pipController?.stopPictureInPicture()
            AppLog.write("player", "vlc pip stop requested")
            return
        }
        guard let pipController else {
            // Controller arrives with the video output; before the
            // first frame there is nothing to float yet.
            AppLog.write("player", "vlc pip toggle ignored: controller not ready state=\(player.state.rawValue) drawable=\(player.drawable != nil)")
            return
        }
        // PiP needs the playback audio session category.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        pipController.invalidatePlaybackState()
        pipController.startPictureInPicture()
        AppLog.write("player", "vlc pip start requested")
    }

    func stopPiP() {
        if isPiPActive { pipController?.stopPictureInPicture() }
        isPiPActive = false
    }

    // VLCMediaPlayerDelegate: keep the PiP overlay's time/state
    // fresh (VideoLAN example does the same).
    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        pipController?.invalidatePlaybackState()
        AppLog.write("player", "vlc state changed state=\(newState.rawValue) time=\(player.time.intValue) length=\(player.media?.length.intValue ?? 0)")
        if newState == .error {
            AppLog.write("player", "vlc ERROR url=\(currentURL?.lastPathComponent ?? "?")")
        }
    }
    func mediaPlayerLengthChanged(_ length: Int64) {
        pipController?.invalidatePlaybackState()
    }

    // PiP overlay controls (called via VLCPiPDrawable, the
    // mediaController). They must drive BOTH engines: VLC is the
    // picture/sound, the muted AVPlayer is the subtitle source,
    // so pausing/seeking only VLC would desync subtitles.
    func pipPlay() {
        setUserPlaying(true)
        pipController?.invalidatePlaybackState()
        AppLog.write("player", "vlc pip play")
    }
    func pipPause() {
        userPlaying = false
        pendingPlaying = false
        isHoldingAV = false
        player.pause()
        avSetPlaying?(false, pendingRate)
        pipController?.invalidatePlaybackState()
        AppLog.write("player", "vlc pip pause")
    }
    func pipSeek(by offsetMs: Int64, completion: @escaping () -> Void) {
        let target = max(Double(player.time.intValue) / 1000 + Double(offsetMs) / 1000, 0)
        seek(to: target)
        avSeekTo?(target)
        pipController?.invalidatePlaybackState()
        AppLog.write("player", "vlc pip seek offsetMs=\(offsetMs) target=\(String(format: "%.1f", target))")
        completion()
    }

    private func tick() {
        if isPiPActive, Date().timeIntervalSince(lastPiPInvalidateAt) > 1 {
            lastPiPInvalidateAt = Date()
            pipController?.invalidatePlaybackState()
        }
        guard let url = currentURL ?? loadingURL else { return }
        let vlcNow = Double(player.time.intValue) / 1000
        let vlcDuration = Double(player.media?.length.intValue ?? 0) / 1000
        onClock?(vlcNow, vlcDuration,
                 player.state == .playing || player.isPlaying)
        if avUnsupported {
            // VLC-only: watchdog reload if it never starts, but
            // never hold/seek against the dead AVPlayer clock.
            guard userPlaying, !alignmentSuspended else { return }
            let sinceLoad = Date().timeIntervalSince(loadedAt)
            if currentURL == url && vlcNow < 0.5 && sinceLoad > 8 && retries < 2
                && player.state != .playing {
                retries += 1
                AppLog.write("player", "vlc-only watchdog reload \(retries) state=\(player.state.rawValue)")
                loadingURL = url
                currentURL = nil
                load(url: url)
            } else if currentURL == url && vlcNow < 0.5 && sinceLoad > 25 && retries >= 2
                        && !failedNotified {
                failedNotified = true
                AppLog.write("player", "vlc-only failed to start state=\(player.state.rawValue)")
                onFailed?()
            }
            return
        }
        guard userPlaying, !alignmentSuspended else { return }
        let av = avTimeProvider?() ?? pendingTime
        guard av.isFinite else { return }
        let vlcTime = Double(player.time.intValue) / 1000
        let now = Date()
        if vlcTime > lastVlcTime + 0.05 { lastVlcAdvanceAt = now }
        lastVlcTime = vlcTime
        // isPlaying alone proved unreliable on device (v6.0 log
        // had picture+sound but zero drift corrections); a
        // playing state or an advancing clock both count.
        let vlcRunning = player.state == .playing
            || (vlcTime > 0.5 && now.timeIntervalSince(lastVlcAdvanceAt) < 1.0)
        let diff = av - vlcTime
        let sinceLoad = now.timeIntervalSince(loadedAt)
        if lastAvTime < 0 || av > lastAvTime + 0.05 {
            lastAvAdvanceAt = now
            avFrozenSeekDone = false
        }
        if abs(av - lastAvTime) > 3.0 { lastAvAdvanceAt = now }
        lastAvTime = av
        let avFrozenFor = now.timeIntervalSince(lastAvAdvanceAt)
        let avAdvancing = avFrozenFor < 1.0

        // Hold resume first: diff < 0.4 includes VLC ahead, and
        // a buffering VLC must not trap the hold (v6.1 bug).
        if isHoldingAV && diff < 0.4 {
            isHoldingAV = false
            avSetPlaying?(true, pendingRate)
            lastAvAdvanceAt = now
            AppLog.write("player", "vlc hold resume av=\(String(format: "%.1f", av)) vlc=\(String(format: "%.1f", vlcTime))")
            return
        }
        // AV stalled/frozen while it should be playing (v6.2:
        // av stuck 9.3 ~50s, subtitles dead, held=false).
        // Force-resume; if that does not unstall it, seek AV
        // to just behind VLC once per freeze episode.
        if !isHoldingAV && sinceLoad > 3 && avFrozenFor > 2.5
            && (vlcRunning || vlcTime > 0.5) {
            if avFrozenFor > 8 && !avFrozenSeekDone && vlcTime > 1 {
                avFrozenSeekDone = true
                lastAvAdvanceAt = now
                avSeekTo?(max(vlcTime - 1.0, 0))
                avSetPlaying?(true, pendingRate)
                AppLog.write("player", "vlc av frozen seek av=\(String(format: "%.1f", av)) vlc=\(String(format: "%.1f", vlcTime)) frozenFor=\(String(format: "%.1f", avFrozenFor))")
            } else if now.timeIntervalSince(lastAvResumeAt) > 3 {
                lastAvResumeAt = now
                avSetPlaying?(true, pendingRate)
                AppLog.write("player", "vlc av frozen resume av=\(String(format: "%.1f", av)) vlc=\(String(format: "%.1f", vlcTime)) frozenFor=\(String(format: "%.1f", avFrozenFor))")
            }
        }

        if !vlcRunning {
            if now.timeIntervalSince(lastStateLogAt) > 5 {
                lastStateLogAt = now
                AppLog.write("player", "vlc state=\(player.state.rawValue) playing=\(player.isPlaying) vlc=\(String(format: "%.1f", vlcTime)) av=\(String(format: "%.1f", av)) diff=\(String(format: "%.1f", diff)) held=\(isHoldingAV) drawable=\(player.drawable != nil)")
            }
            // Watchdog: still not started 8s after load -> reload
            // (fresh cookies + start-time at the AV clock).
            if currentURL == url && vlcTime < 0.5 && sinceLoad > 8
                && retries < 2 {
                retries += 1
                AppLog.write("player", "vlc watchdog reload \(retries) state=\(player.state.rawValue) vlc=\(String(format: "%.1f", vlcTime)) av=\(String(format: "%.1f", av))")
                loadingURL = url
                currentURL = nil
                load(url: url)
                return
            }
            // VLC never came up even after reloads: release the
            // hold so playback/subtitles are not frozen forever.
            if sinceLoad > 25 && retries >= 2 {
                if !failedNotified {
                    failedNotified = true
                    AppLog.write("player", "vlc failed to start, falling back to AVPlayer picture")
                    onFailed?()
                }
                if isHoldingAV {
                    isHoldingAV = false
                    holdDisabledUntil = now.addingTimeInterval(60)
                    avSetPlaying?(true, pendingRate)
                    AppLog.write("player", "vlc hold released (vlc never started) av=\(String(format: "%.1f", av))")
                }
                return
            }
            // Hold the subtitle source near VLC's position while
            // VLC opens/buffers, so subtitles don't race ahead
            // of the sound the user actually hears.
            if diff > 0.8 && !isHoldingAV && now > holdDisabledUntil {
                isHoldingAV = true
                avSetPlaying?(false, pendingRate)
                AppLog.write("player", "vlc hold av (vlc starting) av=\(String(format: "%.1f", av)) vlc=\(String(format: "%.1f", vlcTime))")
            }
            return
        }

        // VLC is running.
        if isHoldingAV {
            if diff > 3.0 && now.timeIntervalSince(lastSeekAt) > 2 {
                // VLC started from 0 despite :start-time; jump it
                // to the held AV clock instead of waiting seconds
                // for it to catch up with subtitles frozen.
                lastSeekAt = now
                player.time = VLCTime(int: Int32(max(av, 0) * 1000))
                AppLog.write("player", "vlc seek to av (held) vlc=\(String(format: "%.1f", vlcTime)) av=\(String(format: "%.1f", av))")
            } else if diff < 0.4 {
                isHoldingAV = false
                avSetPlaying?(true, pendingRate)
                AppLog.write("player", "vlc hold resume av=\(String(format: "%.1f", av)) vlc=\(String(format: "%.1f", vlcTime))")
            }
            return
        }
        if diff > 3.0 {
            // Scrub / swipe jump (AV jumped ahead): move VLC,
            // don't hold AV. Negative side is handled below:
            // VLC ahead must not seek here (v6.1 loop).
            if now.timeIntervalSince(lastSeekAt) > 2 {
                lastSeekAt = now
                player.time = VLCTime(int: Int32(max(av, 0) * 1000))
                AppLog.write("player", "vlc seek to av vlc=\(String(format: "%.1f", vlcTime)) av=\(String(format: "%.1f", av))")
            }
        } else if diff > 1.0 && now > holdDisabledUntil {
            // AV (subtitles) ahead of heard audio: pause AV
            // briefly until VLC catches up. No VLC seek, so no
            // rebuffering.
            isHoldingAV = true
            avSetPlaying?(false, pendingRate)
            AppLog.write("player", "vlc hold av (ahead) av=\(String(format: "%.1f", av)) vlc=\(String(format: "%.1f", vlcTime))")
        } else if diff < -3.5 && avAdvancing
                    && now.timeIntervalSince(lastSeekAt) > 5 {
            // VLC well ahead AND AV advancing: real desync.
            // VLC ahead 1-3.5s needs no seek (AV catches up;
            // subtitles slightly behind sound is fine), and
            // seeking VLC to a frozen AV clock looped forever
            // in v6.1, so avAdvancing is required here.
            lastSeekAt = now
            player.time = VLCTime(int: Int32(max(av, 0) * 1000))
            AppLog.write("player", "vlc drift correct vlc=\(String(format: "%.1f", vlcTime)) av=\(String(format: "%.1f", av))")
        }
    }

    private func load(url: URL) {
        Task { @MainActor in
            let cookies = await Self.cookies(for: url)
            guard self.loadingURL == url else { return }
            self.loadingURL = nil
            self.currentURL = url
            guard let media = VLCMedia(url: url) else {
                AppLog.write("player", "vlc media nil \(url.lastPathComponent)")
                return
            }
            // Login cookies: libVLC has its own cookie jar and
            // ignores iOS/WKWebView storage, so without this the
            // server redirects VLC to the login page.
            if let host = url.host {
                for cookie in cookies {
                    _ = media.storeCookie("\(cookie.name)=\(cookie.value)",
                                          forHost: host,
                                          path: cookie.path.isEmpty ? "/" : cookie.path)
                }
            }
            // Automatic cache (v1.0.3, Infuse-style): 10s on
            // Wi-Fi/LAN rides out dips for 4K (500ms/3s starved
            // it: black screen, length 0, stalls); 3s on
            // cellular so playback starts sooner and less
            // mobile data is buffered ahead. Dual-engine
            // alignment holds the muted AVPlayer subtitle
            // source until VLC sound catches up.
            let cacheMs = PlayerPrecacheManager.shared.isCellular ? 3000 : 10000
            media.addOption(":network-caching=\(cacheMs)")
            media.addOption(":file-caching=\(cacheMs)")
            media.addOption(":live-caching=\(cacheMs)")
            media.addOption(":avcodec-hw=any")
            if self.pendingTime > 1 {
                media.addOption(":start-time=\(Int(self.pendingTime))")
            }
            self.player.media = media
            self.player.rate = self.pendingRate
            self.player.audio?.volume = 100
            self.loadedAt = Date()
            self.lastSeekAt = Date()
            self.lastVlcTime = 0
            self.lastVlcAdvanceAt = .distantPast
            if self.pendingPlaying { self.player.play() }
            AppLog.write("player", "vlc sync load \(url.lastPathComponent) t=\(String(format: "%.1f", self.pendingTime)) cookies=\(cookies.count) drawable=\(self.player.drawable != nil)")
        }
    }

    /// Cookies for this host from the web view's store (where the
    /// login session lives) merged with shared storage (which is
    /// what AVPlayer used). Values are never logged.
    private static func cookies(for url: URL) async -> [HTTPCookie] {
        var byName: [String: HTTPCookie] = [:]
        for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] {
            byName[cookie.name] = cookie
        }
        let webCookies = await WKWebsiteDataStore.default()
            .httpCookieStore.allCookies()
        if let host = url.host {
            for cookie in webCookies
            where cookie.domain == host
                || host.hasSuffix(cookie.domain.hasPrefix(".")
                    ? cookie.domain : "." + cookie.domain) {
                byName[cookie.name] = cookie
            }
        }
        return Array(byName.values)
    }

    func stop() {
        stopPiP()
        pipController = nil
        timer?.invalidate()
        timer = nil
        player.stop()
        currentURL = nil
        loadingURL = nil
        retries = 0
        isHoldingAV = false
        avUnsupported = false
        lastAvTime = -1
        avFrozenSeekDone = false
    }
}

/// PiP-capable VLC drawable. libVLC adds its video view through
/// addSubview: and reads bounds() (VLCDrawable); conforming to
/// VLCPictureInPictureDrawable is what makes libVLC create its
/// AVPictureInPictureController (VLCKit 4). This must NOT be a
/// UIView subclass: UIView already has a `bounds` property, and
/// Swift rejects a bounds() method alongside it (the v7.4 build
/// failure). So the drawable is a plain NSObject wrapper holding
/// the host view the video subview is added to. It is also the
/// mediaController and forwards the PiP overlay's
/// play/pause/seek to the engine, which keeps the muted
/// AVPlayer subtitle source in sync.
final class VLCPiPDrawable: NSObject, VLCDrawable,
                            VLCPictureInPictureDrawable,
                            VLCPictureInPictureMediaControlling {
    weak var engine: VLCEngine?
    /// Host view currently on screen; libVLC's video view is
    /// added as its subview. Weak: SwiftUI owns the host.
    weak var hostView: UIView? {
        didSet { attachPendingVideoView() }
    }
    /// Video view libVLC handed us before a host existed (or
    /// between hosts on swipe/rebuild); attached as soon as a
    /// host is set. Strong so libVLC's view is never dropped.
    private var pendingVideoView: UIView?

    func addSubview(_ view: UIView) {
        pendingVideoView = view
        attachPendingVideoView()
    }

    private func attachPendingVideoView() {
        guard let hostView, let view = pendingVideoView else { return }
        if view.superview !== hostView {
            view.frame = hostView.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hostView.addSubview(view)
        }
        pendingVideoView = nil
    }

    func bounds() -> CGRect { hostView?.bounds ?? .zero }

    func mediaController() -> VLCPictureInPictureMediaControlling { self }

    func pictureInPictureReady() -> (((any VLCPictureInPictureWindowControlling)?) -> Void)! {
        { [weak self] controller in
            guard let controller else { return }
            Task { @MainActor in self?.engine?.attachPiPController(controller) }
        }
    }

    // VLCPictureInPictureMediaControlling (times in milliseconds)
    func play() { Task { @MainActor in engine?.pipPlay() } }
    func pause() { Task { @MainActor in engine?.pipPause() } }
    func seek(by offset: Int64, completion: @escaping () -> Void) {
        Task { @MainActor in
            if let engine { engine.pipSeek(by: offset, completion: completion) }
            else { completion() }
        }
    }
    func mediaLength() -> Int64 {
        Int64(engine?.player.media?.length.intValue ?? 0)
    }
    func mediaTime() -> Int64 {
        Int64(engine?.player.time.intValue ?? 0)
    }
    func isMediaSeekable() -> Bool { engine?.player.isSeekable ?? false }
    func isMediaPlaying() -> Bool {
        guard let engine else { return false }
        return engine.player.state == .playing || engine.player.isPlaying
    }
}

struct VLCDrawableView: UIViewRepresentable {
    let engine: VLCEngine
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .black
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        engine.attachDrawableHost(v)
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        engine.attachDrawableHost(uiView)
    }
}
