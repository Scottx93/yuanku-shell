import SwiftUI
import WebKit
import AVFoundation
import VLCKit
#if canImport(Darwin)
import Darwin
#endif

/// VLC picture + independent FFmpeg audio pipeline (v2.0,
/// ddPlayer-style structure, own implementation). VLC renders
/// picture + audible sound; FFmpegAudioPipeline opens the same
/// media (源库 protocol URL + cookies / SMB range / local file),
/// decodes only audio and feeds the recognizer PCM with real
/// PTS, seeking/cancelling independently of the picture. The
/// v1.0.4 sout duplicate FIFO tap remains only as fallback when
/// FFmpeg cannot open the media (it had no PTS and raced ahead
/// of the picture after seeks). Recognizer prewarm retained.
/// AVPlayer remains only as a fallback if VLC fails to open.
final class VLCEngine: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    private(set) var player = VLCMediaPlayer()
    /// VLCKit 4 owns the AVPictureInPictureController; it hands us
    /// this window controller through the drawable's
    /// pictureInPictureReady block once the video output exists.
    /// Strong: the drawable view only weakly references the
    /// engine, so no retain cycle back here.
    private var pipController: VLCPictureInPictureWindowControlling?
    /// Strong: player.drawable is untyped id; the wrapper must
    /// outlive every host view. It weakly references us back.
    let pipDrawable = VLCPiPDrawable()
    /// Build 46: plain (non-PiP) drawable used while the
    /// 退后台启动小窗 switch is off (and no manual start has
    /// armed this session). libVLC only creates its
    /// AVPictureInPictureController -- with automatic
    /// start-from-inline enabled inside VLCKit, which the
    /// window-controlling protocol gives us no switch for --
    /// when the drawable conforms to
    /// VLCPictureInPictureDrawable. That internal auto-start
    /// bypassed the manual toggle guard: switch off, video
    /// still floated by itself on backgrounding (Scott,
    /// build 45). With the plain drawable no controller is
    /// ever created, so auto PiP cannot start; a manual tap
    /// arms the session (manualPiPArmed) and swaps to the
    /// PiP drawable without writing the switch. The task
    /// （任务小窗） PiP is a separate
    /// sample-buffer controller and is unaffected.
    let plainDrawable = VLCPlainDrawable()
    /// Latest engine (stopActiveVideoPiP helper).
    nonisolated(unsafe) private(set) static weak var current: VLCEngine?
    /// 设置「退后台启动小窗」: auto-start on backgrounding
    /// ONLY (Scott 2026-12-24). Never gates manual start.
    static var videoPiPEnabled: Bool {
        UserDefaults.standard.object(forKey: "videoPiPEnabled") as? Bool ?? true
    }
    /// Session-only manual arm: set by a 更多选单 小窗 tap,
    /// cleared when that PiP stops. Lets manual start use
    /// the PiP drawable / pass the auto-start guard while
    /// the switch stays off; never persisted.
    private var manualPiPArmed = false
    /// Build 111: user manually closed PiP this playback
    /// session -- background auto-start must not relaunch
    /// it. Cleared only by a manual PiP tap or stop()
    /// (new playback session).
    private var pipManualCloseSuppressed = false
    private var pipAppStopRequested = false
    /// Build 112 source prevention: automatic PiP may
    /// only exist when the switch is on and the user has
    /// not manually closed PiP this session (or a manual
    /// start is armed). VLCKit's window-controlling
    /// protocol exposes no canStart...FromInline switch,
    /// so the ONLY source-level off is the plain
    /// drawable: libVLC then never creates an
    /// AVPictureInPictureController and nothing can
    /// float on backgrounding -- no start-then-stop
    /// flash (real log 2026-12-27 10:33: auto-start
    /// blocked/stopping after it had already started,
    /// because build 94 always precreated the PiP
    /// drawable). Manual start arms + swaps drawable.
    var pipAutoStartAllowed: Bool {
        manualPiPArmed
            || (Self.videoPiPEnabled
                && !pipManualCloseSuppressed)
    }
    private var pipAutoBlockReason: String {
        if pipManualCloseSuppressed { return "manualClose" }
        if !Self.videoPiPEnabled { return "switch-off" }
        return "none"
    }
    @MainActor static func stopActiveVideoPiP() {
        current?.stopPiP()
    }
    /// Any VLC video PiP currently floating (build 27): the
    /// generation PiP must never steal/conflict with a manually
    /// started video PiP when the app backgrounds.
    nonisolated(unsafe) static var anyPiPActive = false
    @Published private(set) var isPiPActive = false {
        didSet { Self.anyPiPActive = isPiPActive }
    }
    /// Build 97 self-test: PiP controller exists and can
    /// start (ready only -- the automated test never
    /// enters PiP; background endurance stays manual).
    var isPiPReady: Bool { pipController != nil }
    // Build 37: isPiPActive is set true BEFORE start (build
    // 25); if the system silently drops the start and the
    // state-change handler never fires, anyPiPActive would
    // block the generation PiP forever. Confirm-or-reset.
    private var pipStartConfirmed = false
    private var pipStartWatchdog: DispatchWorkItem?
    private var lastPiPInvalidateAt = Date.distantPast

    override init() {
        super.init()
        player.delegate = self
        pipDrawable.engine = self
        plainDrawable.engine = self
        Self.current = self
        // Build 112: drawable per auto-start policy from
        // the start -- switch off means plain drawable,
        // no PiP controller is ever created.
        player.drawable = pipAutoStartAllowed
            ? pipDrawable : plainDrawable
    }

    /// Pick the drawable matching the auto-start switch
    /// (or a manual arm). Only
    /// swapped before a load starts (init / load), never
    /// mid-playback: swapping the drawable under a live vout
    /// could drop the picture. A switch flipped mid-play is
    /// covered by the state-change auto-stop below and by
    /// Settings stopping any floating window immediately.
    private func applyDrawableSelection() {
        Self.current = self
        // Build 112: policy drawable (see
        // pipAutoStartAllowed). Build 94 always used the
        // PiP drawable to precreate the controller and
        // relied on stopping an auto-start after it had
        // already floated -- the flash Scott reported.
        let usePiP = pipAutoStartAllowed
        let wanted: VLCBaseDrawable = usePiP ? pipDrawable : plainDrawable
        if (player.drawable as? VLCBaseDrawable) !== wanted {
            player.drawable = wanted
            if !usePiP {
                // No controller may survive into the
                // blocked state: a stale window controller
                // is exactly what auto-from-inline uses.
                pipController = nil
            }
            AppLog.write("player", "vlc drawable -> \(usePiP ? "pip" : "plain") autoStartAllowed=\(usePiP) reason=\(usePiP ? (manualPiPArmed ? "manual-arm" : "switch-on") : pipAutoBlockReason)")
        } else if !usePiP, pipController != nil, !isPiPActive {
            pipController = nil
            AppLog.write("player", "vlc pip controller cleared autoStartAllowed=false reason=\(pipAutoBlockReason)")
        }
        if let host = pipDrawable.hostView ?? plainDrawable.hostView {
            wanted.hostView = host
        }
    }

    /// Build 112: Settings switch flipped / manual
    /// close -- re-apply the drawable policy now, before
    /// the next backgrounding can auto-start anything.
    /// A manually floating window is left alone; its
    /// stop handler re-applies policy on the way down.
    @MainActor func refreshPiPAutoStartPolicy() {
        guard !isPiPActive else { return }
        applyDrawableSelection()
        AppLog.write("player", "vlc pip autoStartAllowed=\(pipAutoStartAllowed) reason=\(pipAutoStartAllowed ? "switch-on" : pipAutoBlockReason) drawable=\((player.drawable as? VLCBaseDrawable) === pipDrawable ? "pip" : "plain")")
    }
    /// Point the drawable wrapper at the host view currently on
    /// screen (called from VLCDrawableView make/update).
    func attachDrawableHost(_ host: UIView) {
        // While PiP floats (or is starting), SwiftUI rebuilds
        // must not re-point the drawable at the in-app host:
        // didSet would steal the video view back and the PiP
        // window goes black (user 2026-12-22, build 25).
        if isPiPActive { return }
        Self.current = self
        pipDrawable.engine = self
        plainDrawable.engine = self
        // Build 112: re-select per policy on every host
        // attach (identity check inside makes repeats
        // free): a switch flipped in Settings or a
        // manual close must source-block auto-start
        // before the next backgrounding, not at next load.
        applyDrawableSelection()
        let active = (player.drawable as? VLCBaseDrawable) ?? pipDrawable
        // Always assign: didSet re-attaches the retained video
        // view and re-frames it to the host's current bounds.
        active.hostView = host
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
    /// Picture clock frozen while user wants playback
    /// (buffering stall): UI hint + subtitle hold.
    var onPictureStall: ((Bool, Double) -> Void)?
    /// Picture frozen: view auto-downgrades by bandwidth
    /// at this anchor (原画 at 9.7Mbps -> 1080p,
    /// >=2.4Mbps -> 720p, below -> 480p), or rebuilds
    /// media at the same tier when already at the floor.
    /// (anchor, reason) -> handled by view (server item).
    /// Only "seek-mismatch" forces 480p, because position
    /// truth comes before quality there; "true-freeze"
    /// and "black-downgrade" use the bandwidth ladder.
    var onStallAutoDowngrade: ((Double, String) -> Bool)?
    /// Drag/reload black-screen cover (build 85: seek
    /// landed, stall reload, raw clock 0, picture black
    /// until downgrade). View keeps last frame/cover
    /// over the drawable until first frame confirms.
    var onPictureCover: ((Bool, Double) -> Void)?
    /// Cover exceeded its 8s hard cap: view stops the
    /// spinner and shows retry / switch-480 actions.
    var onPictureCoverFailed: ((Bool, Double) -> Void)?
    private(set) var pictureCoverNeeded = false
    private(set) var pictureCoverFailed = false
    // Build 114 (Scott build113 log: original 4K badge
    // 3840x2160 + timeline advancing, no picture, and
    // an earlier original open that never got a size
    // yet only same-tier reloaded): a walking clock is
    // NOT a frame. firstFrameConfirmed is per load /
    // reload and needs real evidence -- videoSize>0
    // AND the vout video view attached to the host
    // (in-window, non-zero, visible; PiP window counts)
    // AND the raw clock advancing near the anchor for
    // 2 ticks. Cover-off and seek-landed both require
    // it. Clock advancing / wall time passing without
    // it triggers ONE same-tier vout rebuild + reload
    // (manual sticky: tier never auto-changed); still
    // no frame after that shows the explicit failed
    // card (retry / user-tapped 480p), never fake landed.
    private(set) var firstFrameConfirmed = false
    private(set) var frameRecoveryCount = 0
    private var frameWatchArmedAt = Date.distantPast
    private var frameWatchAnchor: Double = 0
    private var frameEvidenceTicks = 0
    private var frameFailedLogged = false
    private var preserveFrameRecovery = false
    private var activeDrawable: VLCBaseDrawable {
        (player.drawable as? VLCBaseDrawable) ?? pipDrawable
    }
    var voutAttachedEvidence: Bool {
        activeDrawable.voutEvidence(pipActive: isPiPActive).attached
    }
    private func frameEvidenceLogFields() -> String {
        let ev = activeDrawable.voutEvidence(pipActive: isPiPActive)
        return "quality=\(qualityHint.isEmpty ? "unknown" : qualityHint) kind=\(pictureMediaKind) videoSize=\(Int(player.videoSize.width))x\(Int(player.videoSize.height)) firstFrame=\(firstFrameConfirmed) voutAttached=\(ev.attached) voutInWindow=\(ev.inWindow) voutFrame=\(ev.width)x\(ev.height) voutGen=\(ev.generation) drawable=\(activeDrawable === pipDrawable ? "pip" : "plain") frameRecoveryCount=\(frameRecoveryCount)"
    }
    private func armFrameWatch(anchor: Double, reason: String,
                               resetRecovery: Bool) {
        firstFrameConfirmed = false
        frameEvidenceTicks = 0
        frameFailedLogged = false
        frameWatchArmedAt = Date()
        frameWatchAnchor = anchor
        if resetRecovery, !preserveFrameRecovery {
            frameRecoveryCount = 0
        }
        preserveFrameRecovery = false
        AppLog.write("player", "vlc frame watch armed reason=\(reason) anchor=\(String(format: "%.1f", anchor)) \(frameEvidenceLogFields())")
    }
    /// Public vout rebuild for view-driven same-tier
    /// recovery (manual sticky true-freeze): a plain
    /// media reload can keep a dead vout (build113
    /// original reload stayed size 0). Never while PiP
    /// floats -- that would kill the floating window.
    func rebuildVoutForRecovery(reason: String) {
        guard !isPiPActive else {
            AppLog.write("player", "vlc vout rebuild skipped reason=\(reason) pipActive=true \(frameEvidenceLogFields())")
            return
        }
        // This rebuild IS the one same-tier recovery;
        // the view reload right after must not reset
        // the count and cycle recoveries forever.
        frameRecoveryCount = max(frameRecoveryCount, 1)
        preserveFrameRecovery = true
        rebuildMediaPlayer(reason: reason)
    }
    private var pictureCoverSince = Date.distantPast
    private var pictureCoverAnchor: Double = 0
    private var blackRecoveryStage = 0
    private var blackRecoveryAt = Date.distantPast
    /// Build 87 rollback of the build 85/86 aggressive
    /// recovery (log 2026-12-25 22:09-22:10: seek landed
    /// at 233.8/398.3, raw clock pinned on the anchor
    /// while state=.playing and subtitle audio ran
    /// ahead; stall watchdog still reloaded, downgraded,
    /// rebuilt and re-covered the same anchor in a loop,
    /// so recovery itself became the stutter).
    /// Rules now: 8s grace after seek/landing with no
    /// stall judgement or recovery; .playing with audio
    /// advancing is never a stall; raw pinned on the
    /// anchor while .playing never reloads; one recovery
    /// reload per anchor episode, ladder never cycles.
    private var seekGraceUntil = Date.distantPast
    private var recoveryReloadAnchor: Double?
    private var recoveryReloadAt = Date.distantPast
    private var firstFrameConfirmTicks = 0
    private var lastRawClock: Double = -1
    private var lastRawAdvanceAt = Date.distantPast
    var suppressCoverUntil = Date.distantPast
    func beginPictureCover(anchor: Double, reason: String) {
        // Double-tap jump: no cover (Scott 2026-12-25).
        if reason != "retry", Date() < suppressCoverUntil {
            AppLog.write("player", "picture cover suppressed reason=jump anchor=\(String(format: "%.1f", anchor))")
            return
        }
        // Cover only for a genuinely black / buffering
        // picture. If VLC already has a sized picture at
        // the anchor (playing, or paused on the preview
        // frame), covering it only flickers and arms the
        // recovery ladder against a healthy picture.
        let rawNow = Double(player.time.intValue) / 1000
        let sizeOK = player.videoSize.width > 0
            && player.videoSize.height > 0
        // Build 114: size alone is the PREVIOUS tier's
        // stale size before a quality reload swaps media;
        // only a confirmed frame for the current load may
        // suppress the cover.
        let picturePresent = firstFrameConfirmed && sizeOK && isBoundedClock(rawNow)
            && abs(rawNow - anchor) <= 8
            && player.state != .opening
            && player.state != .error
            && player.state != .stopped
            && player.state != .stopping
        if picturePresent, reason != "retry" {
            AppLog.write("player", "picture cover suppressed reason=\(reason) anchor=\(String(format: "%.1f", anchor)) raw=\(String(format: "%.1f", rawNow)) state=\(Self.stateName(player.state))")
            return
        }
        // Same anchor keeps the original deadline and
        // ladder stage even across cover off/on, so
        // reload -> cover -> reload cannot cycle the
        // ladder (build 86 loop). Only a different
        // anchor, a stale episode, or manual retry
        // starts fresh.
        let newEpisode = reason == "retry"
            || abs(anchor - pictureCoverAnchor) > 2
            || Date().timeIntervalSince(pictureCoverSince) > 30
        if newEpisode {
            pictureCoverSince = Date()
            blackRecoveryStage = 0
            blackRecoveryAt = Date()
            pictureCoverFailed = false
            onPictureCoverFailed?(false, anchor)
        }
        pictureCoverNeeded = true
        pictureCoverAnchor = anchor
        firstFrameConfirmTicks = 0
        // Backward seeks: raw clock is below the old
        // high-water mark, so advance detection must
        // restart or rawFresh never becomes true. The
        // advance timestamp starts now, not distantPast:
        // frozenSec took max() against it and reported
        // absurd freezes (75s) that armed recovery.
        lastRawClock = -1
        lastRawAdvanceAt = Date()
        onPictureCover?(true, anchor)
        AppLog.write("player", "picture cover on reason=\(reason) anchor=\(String(format: "%.1f", anchor))")
    }
    /// One recovery reload per anchor episode (60s):
    /// stall reload, black rebuild and downgrade all
    /// count, so they cannot take turns reloading the
    /// same anchor. Manual retry clears the record.
    private func recoveryReloadAllowed(anchor: Double) -> Bool {
        guard let used = recoveryReloadAnchor,
              abs(used - anchor) <= 2,
              Date().timeIntervalSince(recoveryReloadAt) < 60
        else { return true }
        return false
    }
    private func recordRecoveryReload(anchor: Double) {
        recoveryReloadAnchor = anchor
        recoveryReloadAt = Date()
    }
    /// View already reloaded 480p for this seek anchor
    /// (original remote drag preview): mismatch watchdog
    /// must not reload the same anchor a second time.
    func noteSeekRecovery480(anchor: Double) {
        recordRecoveryReload(anchor: anchor)
    }
    /// A bandwidth downgrade landed on 1080p/720p: if
    /// that tier freezes again, the finite ladder must be
    /// allowed one more step down (720p/480p) rather than
    /// being trapped by the once-per-anchor record. The
    /// view only calls this when a lower tier remains,
    /// and the next trigger still needs a fresh >8s
    /// freeze after the seek grace, so it cannot cycle.
    func allowNextStallDowngrade() {
        recoveryReloadAnchor = nil
    }
    private func endPictureCover(reason: String) {
        guard pictureCoverNeeded else { return }
        pictureCoverNeeded = false
        pictureCoverFailed = false
        // Ladder stage deliberately NOT reset here:
        // same-anchor cover off/on must not re-arm the
        // recovery ladder (build 86 loop).
        onPictureCoverFailed?(false, pictureCoverAnchor)
        onPictureCover?(false, pictureCoverAnchor)
        AppLog.write("player", "picture cover off reason=\(reason) anchor=\(String(format: "%.1f", pictureCoverAnchor))")
    }
    /// Manual retry from the failed-cover card:
    /// fresh 8s episode, rebuild player + reload at
    /// the same anchor, subtitles re-anchor via
    /// reloadPicture.
    func retryPictureCoverRecovery() {
        let anchor = pictureCoverAnchor
        recoveryReloadAnchor = nil
        recordRecoveryReload(anchor: anchor)
        seekGraceUntil = Date().addingTimeInterval(8)
        pictureCoverNeeded = false
        beginPictureCover(anchor: anchor, reason: "retry")
        userPlaying = true
        pendingPlaying = true
        rebuildMediaPlayer(reason: "cover-retry")
        if let url = currentURL {
            reloadPicture(url: url, startTime: anchor,
                          playing: true,
                          audioStreamTemplate: audioStreamTemplate,
                          seekRecovery: true)
        } else {
            player.play()
        }
        AppLog.write("player", "picture cover manual retry anchor=\(String(format: "%.1f", anchor))")
    }
    /// Rebind drawable host + video view without
    /// touching media (black vout after reload).
    func rebindDrawable(reason: String) {
        applyDrawableSelection()
        let active = (player.drawable as? VLCBaseDrawable) ?? pipDrawable
        if let host = active.hostView ?? pipDrawable.hostView ?? plainDrawable.hostView {
            active.hostView = nil
            active.hostView = host
        }
        active.attachPendingVideoView()
        AppLog.write("player", "vlc drawable rebind reason=\(reason)")
    }
    /// Rebuild VLCMediaPlayer itself (first-frame
    /// timeout): old vout can stay black across media
    /// reloads; a fresh player + drawable rebind is
    /// the last local recovery before downgrade.
    private func rebuildMediaPlayer(reason: String) {
        let old = player
        old.stop()
        let fresh = VLCMediaPlayer()
        fresh.delegate = self
        player = fresh
        applyDrawableSelection()
        rebindDrawable(reason: reason)
        AppLog.write("player", "vlc mediaPlayer rebuilt reason=\(reason)")
    }
    private(set) var pictureStalled = false
    private var pauseCount = 0
    private var seekCount = 0
    private var stallCount = 0
    /// VLC never started after watchdog reloads: view falls back
    /// to the AVPlayer picture instead of a black screen (4K).
    var onFailed: (() -> Void)?
    private var failedNotified = false
    /// True while user scrubs: alignment must not resume AV.
    var alignmentSuspended = false

    private var currentURL: URL?
    /// Media actually loaded in VLC (toast stale guard).
    var currentMediaURL: URL? { currentURL }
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
    /// Decoded-PCM box fed by the sout FIFO tail reader; the
    /// subtitle controller consumes it in single-engine mode.
    let subtitleAudioBox = TapBox()
    /// Independent FFmpeg audio pipeline (v2.0).
    let ffmpegAudio = FFmpegAudioPipeline()
    private var ffmpegActive = false
    private var audioFIFOPath: String?
    /// FIFO reader generation, read on the reader thread and
    /// bumped on the main thread (load/stop): lock-protected so a
    /// stale reader can never emit previous-video PCM.
    private let tapGenLock = NSLock()
    private var _audioTapGeneration = 0
    private var audioTapGeneration: Int {
        get { tapGenLock.lock(); defer { tapGenLock.unlock() }
              return _audioTapGeneration }
        set { tapGenLock.lock(); _audioTapGeneration = newValue
              tapGenLock.unlock() }
    }
    /// Seek state machine (v1.0.8): armed by seek(), landed when
    /// the clock advances past the target playing; stalls nudge
    /// play at 4s, re-seek once at 8s, give up at 16s (logged).
    private var seekTarget: Double?
    /// Build 101: HTTP reload/load must seek after the
    /// media opens instead of :start-time. Device log
    /// build 100: :start-time=46 on the full HLS playlist
    /// (and origproxy file) made VLC report length=44.5
    /// (remaining only) and stop at 44.5, so reopen /
    /// quality switch never advanced. Seek keeps the
    /// full timeline and duration.
    private var pendingStartSeek: Double?
    private var pendingStartSeekAt = Date.distantPast
    /// Build 102 pending-start-seek state machine: armed
    /// with the exact URL + generation, applied only when
    /// media length > 0 and playing/buffering(opening),
    /// verified 1.5s later (raw within target+-2 allowing
    /// elapsed, or raw advancing), retried at most 3
    /// times. Every transition logs gen+attempt so log
    /// dedupe cannot hide retries.
    private var pendingStartSeekURL: URL?
    private var pendingStartSeekGen = 0
    private var pendingStartSeekAttempts = 0
    private var pendingStartSeekAppliedAt: Date?
    private var pendingStartSeekVerifyRaw: Double = -1
    private func armPendingStartSeek(_ seconds: Double?,
                                     url: URL) {
        pendingStartSeekGen += 1
        pendingStartSeek = seconds
        pendingStartSeekURL = seconds == nil ? nil : url
        pendingStartSeekAt = Date()
        pendingStartSeekAttempts = 0
        pendingStartSeekAppliedAt = nil
        pendingStartSeekVerifyRaw = -1
        if let seconds {
            AppLog.write("player",
                "vlc pending start seek armed gen=\(pendingStartSeekGen) target=\(String(format: "%.1f", seconds))")
        }
    }
    /// Build 102: subtitle-audio session generation. The
    /// restart closure used to guard on currentURL == the
    /// URL captured at first load; any quality switch
    /// (HLS<->origproxy) changed currentURL and every
    /// later restart was silently dropped as stale.
    /// Session bumps only on a genuinely new video load.
    private var subtitleAudioSession = 0
    /// Latest quality selection, set by the view on every
    /// switch/reload. Stall closures captured in onAppear
    /// read a stale @AppStorage playerQuality (build 100:
    /// switch to original, seek-mismatch still reloaded
    /// manual 720), so recovery reloads use this hint.
    var qualityHint: String = ""
    private var seekArmedAt = Date.distantPast
    private var seekStage = 0
    private var seekStartClock: Double?
    private var seekFirstClock: Double?
    private var seekFirstRawClock: Double?
    private var seekRecoveryDone = false
    private var lastSeekLandedAt = Date.distantPast
    private var lastSeekLandedTarget: Double?
    private var stallRecoveryAnchor: Double?
    private var stallRecoveryStage = 0
    private var stallRecoveryAt = Date.distantPast
    /// Seek target preserved across a user pause: watchdog
    /// is cancelled while paused, re-armed on resume.
    private var pausedSeekTarget: Double?
    /// Build 46: logged once per seek when the tick has to
    /// re-assert play because VLC landed paused after a scrub
    /// release that should have resumed playback.
    private var seekResumeLogged = false
    /// User's play intent (not VLC's transient state): a scrub
    /// begun during a buffering pause must still resume.
    var userWantsPlaying: Bool { userPlaying }
    private var lastClockValue: Double = -1
    private var lastClockAdvanceAt = Date()
    /// Build 104: sliding picture-clock samples for slow-
    /// creep detection. frozenSec only sees a fully frozen
    /// clock; on a weak link with a manual tier above
    /// supported the clock creeps (advance >0.05 resets
    /// frozenSec every tick) while the picture effectively
    /// stalls, so picture-held never engaged and PCM /
    /// recognition raced ahead of the picture into the
    /// display queue. Rate over a ~1.6s window catches it.
    private var clockRateSamples: [(at: Date, value: Double)] = []
    private var pictureSlowCreep = false
    private var lastStallNudgeAt = Date.distantPast
    // Build 50 remote-playback guard (log 2026-12-24:
    // VPN-to-NAS opening froze 24.7s, nudges forever,
    // FFmpeg fed the recognizer against a dead clock).
    private var stallNudgeCount = 0
    /// Build 56: log the ended-skip once per video so a
    /// finished clip sitting at its last frame does not
    /// spam the log every watchdog tick.
    private var stallEndedSkipLogged = false
    private var ffmpegGateGeneration = 0
    private var pendingTime: Double = 0
    private var pendingPlaying = false
    private var pendingRate: Float = 1

    private var pendingSMB: SMBMediaDescriptor?
    // Position-discontinuity guard (build 42, log
    // 2026-12-23 01:49:19: picture clock jumped
    // 22.8 -> 1478.0 in <0.4s with NO seek in the log --
    // no scrub, no step, no PiP seek, no resume applied
    // (load was t=0), FFmpeg audio kept going at ~35s.
    // Root cause is inside VLC/HTTP demux (reconnect /
    // range handling), not an app seek: every app
    // player.time assignment logs, and none fired).
    // Defence: remember the last sane position; every
    // authorized position change (load/resume, seek,
    // preview seek, correction) marks an expected target
    // with a grace window; any other >5s jump from the
    // naturally-advanced expected position is seeked
    // straight back (picture only -- FFmpeg audio and
    // PCM pacing never jumped, so they are not touched)
    // and logged with the state needed to identify the
    // cause. Bounded: max 5 corrections/minute, then
    // the new position is accepted instead of looping.
    private var lastGoodPosition: Double?
    private var lastGoodAt = Date.distantPast
    private var expectedSeekTarget: Double?
    private var expectedSeekMarkedAt = Date.distantPast
    private var expectedSeekUntil = Date.distantPast
    private var expectedSeekIsCorrection = false
    /// Build 79: HLS reload travelling clock reads near 0
    /// (new playlist) while the picture is heading to the
    /// target; report target+elapsed instead of raw so UI
    /// current / quality switch / pacing never collapse to
    /// the playlist-relative clock (log 2026-12-25 15:04:
    /// reload at 2820, current fell to 21, next switch
    /// reloaded at 21 and subtitles chased wrong audio).
    private var expectedSeekReportTarget = false
    /// Latest subtitle-audio seek target, kept even while
    /// FFmpeg is still opening (ffmpegActive false): the
    /// open can take ~60s on a remote AVI and seeks issued
    /// meanwhile were dropped, so audio started at 0
    /// against a picture at 2820 (same log).
    private var latestFFmpegSeekTarget: Double?
    /// Build 81: server audio-stream template
    /// ("/api/audio?rel=...&startSec=__STARTSEC__") for
    /// transcode playback. Non-nil = subtitle audio comes
    /// from server extraction at the seek target instead of
    /// opening the original file over the slow link (71s
    /// open, no PCM, log 2026-12-25 15:54). A seek restarts
    /// the stream at the new startSec (debounced).
    private var audioStreamTemplate: String?
    private var restartSubtitleAudio: ((Double) -> Void)?
    /// Monotonic subtitle-audio start generation: every
    /// seek/switch/catch-up restart supersedes all older
    /// starts, retries and ready callbacks (same URL or
    /// not), so a stale stream can never revive.
    private var subtitleAudioGeneration = 0
    private var audioRestartScheduleGeneration = 0
    /// Build 103 original-tier subtitle diagnostics: last
    /// subtitle-audio source / streamStart / HTTP / reason,
    /// read by the view's original subtitle diag log so a
    /// late cue can be attributed (server-audio vs fallback,
    /// stale startSec) without guessing.
    private(set) var lastSubtitleAudioSource = "none"
    private(set) var lastSubtitleAudioStartSec: Double = -1
    private(set) var lastSubtitleAudioHTTP: Int?
    private(set) var lastSubtitleAudioReason = "none"
    /// Build 103 health counters (session totals; the
    /// view's subtitle-health window reports deltas).
    private(set) var subtitleAudioFallbackCount = 0
    private(set) var subtitleAudioHTTPErrorCount = 0
    private(set) var subtitleAudioStaleRestartCount = 0
    /// Picture kind from the loaded URL (origproxy /
    /// hlsproxy / direct-hls / server-original / smb / file).
    var pictureMediaKind: String {
        guard let url = currentURL else { return "none" }
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        if host == "127.0.0.1", path.hasSuffix(".m3u8") {
            return "hlsproxy"
        }
        if host == "127.0.0.1", path.contains("/original.") {
            return "origproxy"
        }
        if path.contains("/api/hls/") { return "direct-hls" }
        if url.scheme == "smb" { return "smb" }
        if url.isFileURL { return "file" }
        if url.scheme == "http" || url.scheme == "https" {
            return "server-original"
        }
        return url.scheme ?? "other"
    }
    /// Last media duration VLC reported sanely; the bound
    /// every clock/startSec must respect (build 84 log:
    /// raw clock 6186.7s on a 1567s video poisoned
    /// pacing catch-up and server-audio startSec).
    private var trustedDuration: Double = 0
    private var lastInvalidClockLogAt = Date.distantPast
    private var lastInvalidCorrectionAt = Date.distantPast
    private func durationBound() -> Double {
        let media = Double(player.media?.length.intValue ?? 0) / 1000
        if media.isFinite, media > 0 { trustedDuration = media }
        return trustedDuration
    }
    private func clockTolerance() -> Double {
        max(2, durationBound() * 0.005)
    }
    private func isBoundedClock(_ value: Double) -> Bool {
        guard value.isFinite, value >= 0 else { return false }
        let duration = durationBound()
        return duration <= 0 || value <= duration + clockTolerance()
    }
    private func clampedTrusted(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let duration = durationBound()
        return min(max(value, 0), duration > 0 ? duration : value)
    }
    private func invalidClockFallback() -> Double {
        clampedTrusted(expectedSeekTarget ?? seekTarget
            ?? pausedSeekTarget ?? lastSeekLandedTarget
            ?? lastGoodPosition ?? pendingTime)
    }
    /// The only clock subtitle pacing / FFmpeg may read:
    /// raw VLC time when bounded, else the seek anchor.
    func currentTrustedClock() -> Double {
        let raw = Double(player.time.intValue) / 1000
        return isBoundedClock(raw) ? raw : invalidClockFallback()
    }
    private func validatedAudioTarget(_ seconds: Double,
                                      why: String,
                                      allowJump: Bool = false) -> Double {
        if isBoundedClock(seconds) {
            // Giant jump from every trusted anchor (and not
            // an authorized seek/reload) is invalid even
            // when duration is not known yet.
            if !allowJump {
                let fallback = invalidClockFallback()
                let authorized = [expectedSeekTarget, seekTarget,
                                  pausedSeekTarget,
                                  lastSeekLandedTarget]
                    .compactMap { $0 }
                    .contains { abs($0 - seconds) <= 30 }
                if abs(seconds - fallback) > 30, !authorized {
                    AppLog.write("player", "subtitle audio target rejected why=\(why) requested=\(String(format: "%.1f", seconds)) fallback=\(String(format: "%.1f", fallback)) reason=giant-jump")
                    return fallback
                }
            }
            let duration = durationBound()
            return duration > 0 ? min(seconds, duration) : seconds
        }
        let fallback = invalidClockFallback()
        AppLog.write("player", "subtitle audio target rejected why=\(why) requested=\(String(format: "%.1f", seconds)) duration=\(String(format: "%.1f", durationBound())) using=\(String(format: "%.1f", fallback))")
        return fallback
    }
    /// Build 103: fresh subtitle-audio target for a retry /
    /// fallback. The build-102 failure chain reused the
    /// stale seek target (46.0) after ~4s of http-500
    /// retries while the picture had advanced to 51, so
    /// fallback PCM recognised 5s-old speech and aligned
    /// lag hit 3.1/5.8s. Rules: paused -> the seek target
    /// (picture is held there); playing but the raw clock
    /// is still travelling to a seek/reload anchor (far
    /// from it) -> that anchor; otherwise the current
    /// trusted picture clock.
    func freshSubtitleAudioTarget(stale: Double, why: String)
        -> (target: Double, source: String, clock: Double) {
        let clock = currentTrustedClock()
        let raw = Double(player.time.intValue) / 1000
        if !userPlaying {
            let anchor = seekTarget ?? pausedSeekTarget
                ?? pendingStartSeek ?? stale
            return (validatedAudioTarget(
                        anchor, why: why, allowJump: true),
                    "paused-seek-target", clock)
        }
        let anchor = seekTarget ?? pendingStartSeek
            ?? (expectedSeekReportTarget
                ? expectedSeekTarget : nil)
        if let anchor, isBoundedClock(raw),
           abs(raw - anchor) > 3 {
            // Travelling vs landed-and-advanced: raw behind
            // the anchor, or raw far past where the anchor
            // plus elapsed playback could have reached
            // (still reading the pre-seek position), means
            // the picture has not landed -- anchor wins.
            // Raw within anchor+elapsed*rate+3 has landed
            // and advanced; the trusted clock below wins.
            let elapsed = Date().timeIntervalSince(
                max(seekArmedAt, loadedAt, lastSeekAt))
            let reachable = anchor
                + elapsed * Double(max(pendingRate, 0)) + 3
            if elapsed < 10, raw < anchor - 3 || raw > reachable {
                return (validatedAudioTarget(
                            anchor, why: why, allowJump: true),
                        "seek-anchor-travelling", clock)
            }
        }
        return (validatedAudioTarget(
                    clock, why: why, allowJump: true),
                "trusted-clock", clock)
    }
    /// Re-anchor PCM pacing at a fresh retry/fallback
    /// target: drop old-position PCM, seek-boost release,
    /// buffer until the recognizer consumes, and re-hold
    /// when paused (resetPacing clears pictureHeld).
    func reanchorSubtitleAudioPacing(to target: Double,
                                     reason: String) {
        subtitleAudioBox.dropQueuedPCM(reason: reason)
        subtitleAudioBox.resetPacing(baseTime: target,
                                     seekBoost: true)
        subtitleAudioBox.buffering = true
        if !userPlaying {
            subtitleAudioBox.setPictureHeld(true)
        }
        AppLog.write("player",
            "subtitle audio pacing reanchored base=\(String(format: "%.1f", target)) seekBoost=true buffering=true held=\(!userPlaying) reason=\(reason)")
    }
    /// Build 83: external restart request (language-switch
    /// watchdog / pacing catch-up) at the picture clock.
    func restartSubtitleAudioNow(at seconds: Double) {
        guard !fallbackStopped else { return }
        scheduleAudioStreamRestart(
            to: validatedAudioTarget(seconds, why: "restart-now",
                                     allowJump: true))
    }
    private var audioStreamRestartWork: DispatchWorkItem?
    private func scheduleAudioStreamRestart(to seconds: Double) {
        let target = validatedAudioTarget(seconds, why: "schedule")
        audioRestartScheduleGeneration += 1
        let scheduleGen = audioRestartScheduleGeneration
        audioStreamRestartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.fallbackStopped,
                  scheduleGen == self.audioRestartScheduleGeneration
            else { return }
            self.restartSubtitleAudio?(target)
        }
        audioStreamRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05,
                                      execute: work)
    }
    /// First raw clock seen inside the current expected
    /// window, and whether it has moved >1.5s from there.
    /// Grace expiry may only accept the real clock once it
    /// has actually advanced away from where it sat when
    /// the window opened; a frozen clock is a load/seek
    /// still travelling, not a missed one (build 42 audit).
    private var expectedSeekFirstRaw: Double?
    private var expectedSeekClockMoved = false
    private var expectedSeekExtensionLogged = false
    private var jumpCorrections: [Date] = []
    private var lastJumpCorrectionAt = Date.distantPast
    /// Mark an authorized position change. Resume/start
    /// positions are applied exactly once, inside this
    /// load window (media :start-time); after the grace
    /// expires the real clock is accepted as-is -- but
    /// only once it has actually advanced (see the
    /// extension in checkPositionDiscontinuity), so a
    /// resume VLC missed can never land as a late seek
    /// seconds into playback, and a slow SMB open can
    /// never be mistaken for a missed resume (build 42).
    private func markExpectedSeek(to target: Double,
                                  grace: TimeInterval,
                                  correction: Bool = false,
                                  reportTarget: Bool = false) {
        expectedSeekTarget = target
        expectedSeekIsCorrection = correction
        expectedSeekReportTarget = reportTarget
        expectedSeekFirstRaw = nil
        expectedSeekClockMoved = false
        expectedSeekExtensionLogged = false
        expectedSeekMarkedAt = Date()
        expectedSeekUntil = Date().addingTimeInterval(grace)
        lastGoodPosition = target
        lastGoodAt = Date()
    }
    /// Returns the position tick should trust: the raw
    /// clock, or the restored position when an
    /// unauthorized jump was just corrected.
    private func checkPositionDiscontinuity(rawNow: Double,
                                            now: Date) -> Double {
        // Invalid-clock gate FIRST (build 84 log): negative,
        // beyond-duration (+tolerance) or single-tick giant
        // jumps never enter UI / pacing / catch-up /
        // server-audio startSec, whatever window (loading,
        // expected seek, transcode, stopped) is active.
        // The seek anchor is reported instead and the
        // picture is seeked back to it (throttled).
        if !fallbackStopped, !isBoundedClock(rawNow) {
            let fallback = invalidClockFallback()
            if now.timeIntervalSince(lastInvalidClockLogAt) > 2 {
                lastInvalidClockLogAt = now
                AppLog.write("player", "vlc invalid clock rejected raw=\(String(format: "%.1f", rawNow)) duration=\(String(format: "%.1f", durationBound())) using=\(String(format: "%.1f", fallback)) state=\(Self.stateName(player.state))")
            }
            if userPlaying, currentURL != nil,
               now.timeIntervalSince(lastInvalidCorrectionAt) > 2 {
                lastInvalidCorrectionAt = now
                player.time = VLCTime(
                    int: Int32(max(fallback, 0.5) * 1000))
                player.play()
                markExpectedSeek(to: max(fallback, 0.5),
                                 grace: 10, correction: true)
            }
            return fallback
        }
        guard !fallbackStopped,
              rawNow.isFinite, rawNow >= 0 else {
            return invalidClockFallback()
        }
        // 切集/重载加载中 (build 42 audit): the clock still
        // belongs to the previous media (or nothing yet);
        // pass it through untouched -- never correct it
        // against the old anchor, never move the anchor.
        // sync()/load() (re)mark the expected target for
        // the new media around this window.
        if loadingURL != nil {
            // Loading pass-through is for the previous
            // media's sane clock only; a giant reading is
            // invalid even here.
            return abs(rawNow - pendingTime) > 30
                && abs(rawNow - (lastGoodPosition ?? pendingTime)) > 30
                ? invalidClockFallback() : rawNow
        }
        guard currentURL != nil else {
            return abs(rawNow - pendingTime) > 30
                ? invalidClockFallback() : rawNow
        }
        // 片尾归零/停止/出错 (build 42 audit): at end of
        // media VLC stops and its clock resets to 0;
        // correcting that "jump" seeks back to the end,
        // which ends and resets again -- a loop. Skip the
        // guard in stopped/stopping/error without moving
        // the sane anchor (the stall watchdog reloads
        // from it after an error). A genuine end reset
        // (raw 0, anchor near the media length, no
        // expected target pending) re-anchors at 0 so a
        // replay from the start is not corrected back to
        // the end either. The expected-target check
        // protects a slow opening whose resume point is
        // near the end (raw still 0, not yet landed).
        let mediaLength = Double(player.media?.length.intValue ?? 0) / 1000
        let anchorNearEnd = mediaLength > 0
            && (lastGoodPosition ?? -1) >= mediaLength - 10
        let endReset = rawNow == 0 && anchorNearEnd
            && expectedSeekTarget == nil
        if player.state == .stopped || player.state == .stopping
            || player.state == .error {
            // Stopped time must not eat the expected
            // window's 60s cap (paused load played minutes
            // later): slide the mark so the cap runs from
            // when the clock can actually move.
            if expectedSeekTarget != nil {
                expectedSeekMarkedAt = max(expectedSeekMarkedAt,
                                           now.addingTimeInterval(-10))
            }
            if endReset {
                lastGoodPosition = rawNow
                lastGoodAt = now
            }
            return rawNow
        }
        if endReset {
            lastGoodPosition = rawNow
            lastGoodAt = now
            return rawNow
        }
        if let target = expectedSeekTarget {
            if let firstRaw = expectedSeekFirstRaw {
                if abs(rawNow - firstRaw) > 1.5 {
                    expectedSeekClockMoved = true
                }
            } else {
                expectedSeekFirstRaw = rawNow
            }
            let sinceMark = now.timeIntervalSince(expectedSeekMarkedAt)
            let landedCeiling = target
                + max(6, sinceMark * Double(max(pendingRate, 0)) + 3)
            if rawNow >= target - 6, rawNow <= landedCeiling {
                // Landed (or advancing from the target).
                if rawNow >= target - 1 {
                    expectedSeekTarget = nil
                    expectedSeekIsCorrection = false
                    expectedSeekReportTarget = false
                }
                lastGoodPosition = rawNow
                lastGoodAt = now
                return rawNow
            }
            if now < expectedSeekUntil {
                // Bounded but nowhere near the target or the
                // pre-seek origin: a giant jump inside the
                // grace window is still an invalid clock,
                // not travelling (build 84: drag to 0.5,
                // raw 6186.7 on a 1567s video). Report the
                // anchor; never let it reach pacing.
                let origin = seekStartClock ?? lastGoodPosition ?? target
                // Reload placeholder raw~0 heading to a
                // far target is travelling, not invalid
                // (build 85: repeated raw=0 rejections +
                // grace extension dragged recovery past
                // 12s). Report the anchor frozen; black-
                // screen recovery owns the timeout.
                if rawNow <= 1, target > 6 {
                    return target
                }
                if abs(rawNow - target) > 30,
                   abs(rawNow - origin) > 30 {
                    if now.timeIntervalSince(lastInvalidClockLogAt) > 2 {
                        lastInvalidClockLogAt = now
                        AppLog.write("player", "vlc invalid clock rejected raw=\(String(format: "%.1f", rawNow)) target=\(String(format: "%.1f", target)) origin=\(String(format: "%.1f", origin)) duration=\(String(format: "%.1f", durationBound()))")
                    }
                    return target + sinceMark
                        * Double(max(pendingRate, 0))
                }
                // Still travelling/buffering toward the
                // target: do not update the sane anchor,
                // do not correct. A correction reports the
                // restore position so the UI clock does
                // not sit at the jumped position meanwhile.
                return (expectedSeekIsCorrection
                        || expectedSeekReportTarget)
                    ? target + sinceMark
                        * Double(max(pendingRate, 0))
                    : rawNow
            }
            // Grace expired without landing. Accept the
            // real clock ONLY if it has actually advanced
            // far from the target (missed resume/seek must
            // not be applied late; stall watchdog owns
            // retries). If it has not -- still opening
            // (SMB open can take >12s with raw pinned at
            // 0), clock not started (raw ~0, target >6),
            // clock frozen where the window opened (seek
            // still travelling/buffering), or a seek made
            // while paused landing slowly -- accepting
            // would anchor at the pre-landing position,
            // and the eventual landing at the target
            // would then be "corrected" straight back
            // there (build 42 audit). Extend the grace
            // instead, capped at 60s from the mark; a
            // paused seek is exempt from the cap while it
            // stays paused (the clock cannot advance, so
            // expiry could only ever accept the wrong
            // anchor, and the mark slides so paused time
            // does not count -- once playing resumes, the
            // cap applies from there and a missed seek is
            // accepted as soon as the clock advances).
            let pausedSeek = player.state == .paused && !userPlaying
            // Raw~0 far-target reload: grace caps at 3s,
            // not 12/60s -- black-screen recovery
            // (rebind/rebuild/downgrade) takes over.
            if rawNow <= 1, target > 6, sinceMark > 3,
               userPlaying {
                if !expectedSeekExtensionLogged {
                    expectedSeekExtensionLogged = true
                    AppLog.write("player", "vlc reload raw0 grace capped target=\(String(format: "%.1f", target)) sinceMarkSec=\(String(format: "%.1f", sinceMark)); black recovery owns timeout")
                }
                return target
            }
            let notYetLanded = player.state == .opening
                || (rawNow <= 1 && target > 6)
                || !expectedSeekClockMoved
            if pausedSeek || (notYetLanded && sinceMark < 60) {
                if pausedSeek {
                    expectedSeekMarkedAt = max(expectedSeekMarkedAt,
                                               now.addingTimeInterval(-10))
                }
                expectedSeekUntil = pausedSeek
                    ? now.addingTimeInterval(10)
                    : min(now.addingTimeInterval(10),
                          expectedSeekMarkedAt.addingTimeInterval(60))
                if !expectedSeekExtensionLogged {
                    expectedSeekExtensionLogged = true
                    AppLog.write("player", "vlc expected seek grace extended target=\(String(format: "%.1f", target)) actual=\(String(format: "%.1f", rawNow)) state=\(Self.stateName(player.state)) pausedSeek=\(pausedSeek) clockMoved=\(expectedSeekClockMoved) sinceMarkSec=\(String(format: "%.1f", sinceMark))")
                }
                return (expectedSeekIsCorrection
                        || expectedSeekReportTarget)
                    ? target + sinceMark
                        * Double(max(pendingRate, 0))
                    : rawNow
            }
            AppLog.write("player", "vlc expected seek window expired target=\(String(format: "%.1f", target)) actual=\(String(format: "%.1f", rawNow)); accepting actual position")
            expectedSeekTarget = nil
            expectedSeekIsCorrection = false
            expectedSeekReportTarget = false
            lastGoodPosition = rawNow
            lastGoodAt = now
            return rawNow
        }
        guard let last = lastGoodPosition else {
            lastGoodPosition = rawNow
            lastGoodAt = now
            return rawNow
        }
        let elapsed = now.timeIntervalSince(lastGoodAt)
        let playing = userPlaying
            && (player.state == .playing || player.isPlaying)
        let expected = last + (playing
            ? Double(max(pendingRate, 0)) * elapsed : 0)
        let delta = rawNow - expected
        // Build 77 转码seek卡壳: HLS/transcode picture clock
        // may restart near 0 after a seek while the subtitle
        // timeline stays absolute; never seek-back correct
        // those streams (that loop was the 卡壳).
        let isTranscodeStream = currentURL?.path.contains("/api/hls/")
            == true || currentURL?.path.contains("/api/transcode") == true
            // Build 78 loopback HLS prefetch proxy playlist
            // (original-tier Range proxy keeps the strict
            // original clock rules, not the transcode ones).
            || (currentURL?.host == "127.0.0.1"
                && currentURL?.path.hasSuffix(".m3u8") == true)
        if abs(delta) <= 5 || alignmentSuspended
            || (isTranscodeStream && abs(delta) <= 30) {
            // Natural advance / buffering / scrubbing
            // (preview seeks mark expected targets, this
            // is only a belt-and-braces accept).
            lastGoodPosition = rawNow
            lastGoodAt = now
            return rawNow
        }
        // Unauthorized jump.
        jumpCorrections = jumpCorrections.filter {
            now.timeIntervalSince($0) < 60
        }
        if jumpCorrections.count >= 5, abs(delta) <= 30 {
            AppLog.write("player", "vlc position jump NOT corrected (5 corrections in 60s, accepting) expected=\(String(format: "%.1f", expected)) actual=\(String(format: "%.1f", rawNow)) delta=\(String(format: "%.1f", delta))")
            lastGoodPosition = rawNow
            lastGoodAt = now
            return rawNow
        }
        if now.timeIntervalSince(lastJumpCorrectionAt) < 2 {
            // Seek-back already in flight; report the
            // expected position to the UI meanwhile.
            return expected
        }
        let restore = max(expected, 0.5)
        AppLog.write("player", "vlc position jump detected expected=\(String(format: "%.1f", expected)) actual=\(String(format: "%.1f", rawNow)) delta=\(String(format: "%.1f", delta)) state=\(Self.stateName(player.state)) rate=\(pendingRate) userPlaying=\(userPlaying) pip=\(isPiPActive) sinceLoadSec=\(String(format: "%.1f", now.timeIntervalSince(loadedAt))) sinceSeekSec=\(String(format: "%.1f", now.timeIntervalSince(lastSeekAt))) seekTarget=\(seekTarget.map { String(format: "%.1f", $0) } ?? "none"); seeking back to \(String(format: "%.1f", restore)) (picture only, ffmpeg/pacing untouched)")
        lastJumpCorrectionAt = now
        jumpCorrections.append(now)
        player.time = VLCTime(int: Int32(restore * 1000))
        markExpectedSeek(to: restore, grace: 10, correction: true)
        return restore
    }
    /// AVPlayer fallback owns picture+sound: VLC must stay
    /// muted+stopped and no watchdog/PiP/load completion may
    /// restart it (double audio, user 2026-12-22). Cleared by
    /// sync() for a NEW url (next video back in VLC mode).
    private(set) var fallbackStopped = false
    func stopForFallback() {
        fallbackStopped = true
        userPlaying = false
        pendingPlaying = false
        player.audio?.isMuted = true
        player.audio?.volume = 0
        ffmpegAudio.stop()
        ffmpegActive = false
        timer?.invalidate(); timer = nil
        player.stop()
        AppLog.write("player", "vlc stopped+muted for AVPlayer fallback (single audio)")
    }
    /// Build 75 码率选择: url is the picture stream (may be a
    /// server transcode), audioURL is the ORIGINAL file the
    /// FFmpeg subtitle pipeline reads, so subtitle PTS stay
    /// on the original timeline whatever quality plays.
    func sync(url: URL, time: Double, playing: Bool, rate: Float,
              smb: SMBMediaDescriptor? = nil,
              audioURL: URL? = nil,
              audioStreamTemplate: String? = nil) {
        if fallbackStopped {
            // Same video: fallback owns it, never restart VLC.
            // New video: explicit sync re-enters VLC mode.
            guard url != currentURL else { return }
            fallbackStopped = false
            player.audio?.isMuted = false
        }
        pendingSMB = smb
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
            trustedDuration = 0
            subtitleAudioBox.setClockDuration(0)
            retries = 0
            failedNotified = false
            stallNudgeCount = 0
            stallEndedSkipLogged = false
            ffmpegGateGeneration += 1
            // New video: drop any PCM from the previous one,
            // re-anchor PCM pacing at the start position and
            // buffer opening audio until the recognizer attaches.
            subtitleAudioBox.clearPending()
            subtitleAudioBox.resetPacing(baseTime: max(time, 0))
            subtitleAudioBox.buffering = true
            seekTarget = nil; seekStage = 0
            latestFFmpegSeekTarget = max(time, 0)
            self.audioStreamTemplate = audioStreamTemplate
            subtitleAudioSession += 1
            restartSubtitleAudio = nil
            audioStreamRestartWork?.cancel()
            // Resume/start position: authorized once, in
            // this load window only (build 42).
            jumpCorrections = []
            markExpectedSeek(to: max(time, 0), grace: 12)
            lastClockValue = -1; lastClockAdvanceAt = Date()
            if isHoldingAV { avSetPlaying?(true, rate) }
            isHoldingAV = false
            lastAvTime = -1
            lastAvAdvanceAt = Date()
            avFrozenSeekDone = false
            holdDisabledUntil = .distantPast
            lastVlcTime = 0
            lastVlcAdvanceAt = .distantPast
            load(url: url, startTime: max(time, 0), audioURL: audioURL)
            return
        }
        // Same video: sync never seeks (build 42) -- a
        // resume position can only enter through the
        // new-video load above, never late into playback.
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


    /// Build 75 transcode seek / quality switch: the picture
    /// is a live MPEG-TS pipe with no byte Range, so seeking
    /// reloads it from startSec (server restarts ffmpeg,
    /// output_ts_offset keeps the clock absolute). The
    /// FFmpeg subtitle pipeline is NOT restarted -- it seeks
    /// inside the original file exactly like a normal seek,
    /// so recognition/PTS handling is the build-33 path.
    func reloadPicture(url: URL, startTime: Double,
                       playing: Bool,
                       audioStreamTemplate: String? = nil,
                       seekRecovery: Bool = false) {
        guard !fallbackStopped else { return }
        ensureTimer()
        let seconds = max(
            validatedAudioTarget(startTime, why: "reload", allowJump: true), 0.5)
        pendingTime = seconds
        pendingPlaying = playing
        userPlaying = playing
        subtitleAudioBox.resetPacing(baseTime: seconds,
                                     seekBoost: true)
        subtitleAudioBox.buffering = true
        seekTarget = seconds
        pausedSeekTarget = nil
        seekStartClock = Double(player.time.intValue) / 1000
        seekFirstClock = nil
        seekFirstRawClock = nil
        seekRecoveryDone = seekRecovery
        markExpectedSeek(to: seconds, grace: 12,
                         reportTarget: true)
        seekGraceUntil = Date().addingTimeInterval(8)
        armFrameWatch(anchor: seconds, reason: "reload",
                      resetRecovery: !seekRecovery)
        beginPictureCover(anchor: seconds, reason: "reload")
        seekArmedAt = Date(); seekStage = 0
        seekResumeLogged = false
        lastClockValue = -1
        lastClockAdvanceAt = Date()
        loadingURL = nil
        currentURL = url
        let cacheMs = RemoteAdaptive.shared.params.vlcCacheMs
        guard let media = VLCMedia(url: url) else { return }
        if let host = url.host {
            for cookie in Self.cookieCache[host] ?? [] {
                _ = media.storeCookie(
                    "\(cookie.name)=\(cookie.value)",
                    forHost: host,
                    path: cookie.path.isEmpty ? "/" : cookie.path)
            }
        }
        media.addOption(":network-caching=\(cacheMs)")
        media.addOption(":file-caching=\(cacheMs)")
        media.addOption(":live-caching=\(cacheMs)")
        media.addOption(":avcodec-hw=any")
        // Build 101: never :start-time on HTTP (HLS
        // playlist / origproxy / direct file): VLC trims
        // the reported length to the remainder and stops
        // there (build-100 reopen/original). Seek after
        // open via pendingStartSeek instead. Local/SMB
        // keep :start-time (no server timeline offset).
        let isHTTP = ["http", "https"].contains(
            url.scheme?.lowercased() ?? "")
        if isHTTP, seconds > 1 {
            armPendingStartSeek(seconds, url: url)
        } else {
            armPendingStartSeek(nil, url: url)
            if seconds > 1 {
                media.addOption(":start-time=\(Int(seconds))")
            }
        }
        applyDrawableSelection()
        rebindDrawable(reason: "reload")
        player.media = media
        player.rate = pendingRate
        player.audio?.isMuted = false
        player.audio?.volume = 100
        loadedAt = Date()
        lastSeekAt = Date()
        lastRawClock = -1
        lastRawAdvanceAt = Date()
        lastVlcTime = 0
        lastVlcAdvanceAt = .distantPast
        if playing { player.play() } else {
            player.pause()
            subtitleAudioBox.setPictureHeld(true)
        }
        // Always: pendingSeek survives FFmpeg still opening.
        latestFFmpegSeekTarget = seconds
        if audioStreamTemplate != nil {
            // Build 83: EVERY quality switch restarts
            // subtitle audio at the target (log 2026-12-25:
            // switch to 360p left pacing ~35s behind).
            // Debounced, so ABR bursts collapse to one.
            self.audioStreamTemplate = audioStreamTemplate
            scheduleAudioStreamRestart(to: seconds)
        } else if audioStreamTemplate == nil {
            ffmpegAudio.seek(to: seconds)
        }
        AppLog.write("player",
            "vlc reload picture t=\(String(format: "%.1f", seconds)) quality-switch/seek transcode")
    }

    /// Manual play/pause from the UI. Also drives VLC directly,
    /// since the AVPlayer time observer may not tick while held.
    func setUserPlaying(_ playing: Bool) {
        if fallbackStopped && playing { return }
        clockRateSamples = []; pictureSlowCreep = false
        userPlaying = playing
        pendingPlaying = playing
        isHoldingAV = false
        if playing {
            // Build 95: paused duration is not picture
            // freeze. A/B/C resume instantly downgraded with
            // rawFrozenSec equal to the pause length.
            lastRawAdvanceAt = Date()
            lastClockAdvanceAt = Date()
            lastVlcAdvanceAt = Date()
            stallNudgeCount = 0
            subtitleAudioBox.setPictureHeld(false)
            // Re-arm a seek interrupted by pause; watchdog
            // clock starts at resume, not at the seek.
            if seekTarget == nil, let target = pausedSeekTarget {
                seekTarget = target
                pausedSeekTarget = nil
                seekArmedAt = Date(); seekStage = 0
                seekFirstClock = nil
                seekFirstRawClock = nil
                lastClockAdvanceAt = Date()
                AppLog.write("player", "vlc seek watchdog re-armed after pause target=\(String(format: "%.1f", target))")
            } else if seekTarget != nil {
                seekArmedAt = Date(); seekStage = 0
                lastClockAdvanceAt = Date()
            }
            if !player.isPlaying { player.play() }
            avSetPlaying?(true, pendingRate)
            AppLog.write("player", "vlc user play state=\(Self.stateName(player.state)) seekTarget=\(seekTarget.map { String(format: "%.1f", $0) } ?? "none")")
        } else {
            // Pause must win immediately over stall/seek
            // recovery: cancel watchdog + pending audio
            // restart, hold pacing/subtitle clock, and
            // never let tick nudge play while paused.
            pauseCount += 1
            lastRawAdvanceAt = Date()
            lastClockAdvanceAt = Date()
            lastVlcAdvanceAt = Date()
            if let target = seekTarget { pausedSeekTarget = target }
            seekTarget = nil; seekStage = 0
            audioStreamRestartWork?.cancel()
            audioStreamRestartWork = nil
            if pictureStalled {
                pictureStalled = false
                onPictureStall?(false, currentTrustedClock())
            }
            subtitleAudioBox.setPictureHeld(true)
            player.pause()
            avSetPlaying?(false, pendingRate)
            AppLog.write("player", "vlc user pause count=\(pauseCount) state=\(Self.stateName(player.state)) cancelledSeekTarget=\(pausedSeekTarget.map { String(format: "%.1f", $0) } ?? "none") stallCount=\(stallCount)")
        }
        pipController?.invalidatePlaybackState()
    }
    private func ensureTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// resumePlaying (build 46): scrub release passes the
    /// pre-drag state explicitly. Playing before the drag ->
    /// play is re-asserted after the seek is issued (and by
    /// the tick watchdog if VLC lands paused, device log
    /// 2026-12-23 07:19:01 seek state=playing then paused);
    /// paused before -> stays paused. nil keeps current intent
    /// (PiP seek etc.).
    func seek(to seconds: Double, resumePlaying: Bool? = nil) {
        // Seeking to exactly 0 stalls VLC at time 0 (playing
        // state, clock never advances, subtitles held future;
        // user log 2026-12-22). Land at 0.5s instead.
        let seconds = max(validatedAudioTarget(seconds, why: "seek", allowJump: true), 0.5)
        pendingTime = seconds
        // Re-anchor PCM pacing at the target and buffer from now:
        // sout will race ahead into its cache, pacing holds that
        // audio until the picture clock advances from here.
        subtitleAudioBox.resetPacing(baseTime: max(seconds, 0), seekBoost: true)
        subtitleAudioBox.buffering = true
        seekTarget = max(seconds, 0)
        pausedSeekTarget = nil
        seekStartClock = Double(player.time.intValue) / 1000
        seekFirstClock = nil
        seekFirstRawClock = nil
        seekRecoveryDone = false
        seekCount += 1
        markExpectedSeek(to: seconds, grace: 10)
        seekGraceUntil = Date().addingTimeInterval(8)
        beginPictureCover(anchor: seconds, reason: "seek")
        seekArmedAt = Date()
        seekStage = 0
        seekResumeLogged = false
        if let resumePlaying {
            userPlaying = resumePlaying
            pendingPlaying = resumePlaying
        }
        lastClockValue = -1
        lastClockAdvanceAt = Date()
        clockRateSamples = []; pictureSlowCreep = false
        player.time = VLCTime(int: Int32(max(seconds, 0) * 1000))
        // Re-assert AFTER issuing the seek: play() sent before
        // it can be dropped by the seek landing paused.
        if userPlaying { player.play() } else {
            player.pause()
            subtitleAudioBox.setPictureHeld(true)
        }
        // FFmpeg pipeline seeks independently (generation +
        // av_seek_frame on its own thread); it does not wait
        // for the picture to land.
        latestFFmpegSeekTarget = max(seconds, 0)
        if audioStreamTemplate != nil {
            // Stream mode: no in-file seek exists; restart
            // server extraction at the target (debounced so
            // scrub-release + ABR reload don't double-fire).
            scheduleAudioStreamRestart(to: max(seconds, 0))
        } else {
            ffmpegAudio.seek(to: max(seconds, 0))
        }
        lastSeekAt = Date()
        AppLog.write("player", "vlc seek count=\(seekCount) target=\(String(format: "%.1f", seconds)) from=\(String(format: "%.1f", seekStartClock ?? -1)) state=\(Self.stateName(player.state))")
    }
    /// Scrub preview seek (build 33): move the picture only
    /// while the user drags. Playback is already paused by
    /// beginScrub, so VLC shows the frame at the target and
    /// holds it. Deliberately NOT seek(): no FFmpeg seek, no
    /// PCM pacing reset, no seek-stall watchdog — recognition
    /// is stopped during the scrub and endScrub's full seek()
    /// re-anchors everything at the release position. VLCKit
    /// exposes no separate fast/keyframe seek on
    /// VLCMediaPlayer, so this is the same player.time set,
    /// throttled/deduped by the caller.
    func previewSeek(to seconds: Double) {
        guard !fallbackStopped else { return }
        let seconds = max(seconds, 0.5)
        // Old preview seeks cannot be cancelled inside
        // VLC; dedupe near-identical targets so a drag
        // does not queue a seek storm behind buffering.
        if abs(seconds - pendingTime) < 0.5,
           Date().timeIntervalSince(lastSeekAt) < 0.3 { return }
        pendingTime = seconds
        markExpectedSeek(to: seconds, grace: 10)
        lastSeekAt = Date()
        player.time = VLCTime(int: Int32(seconds * 1000))
    }
    static func stateName(_ state: VLCMediaPlayerState) -> String {
        switch state {
        case .stopped: return "stopped"
        case .opening: return "opening"
        case .playing: return "playing"
        case .paused: return "paused"
        case .stopping: return "stopping"
        case .error: return "error"
        @unknown default: return "unknown\(state.rawValue)"
        }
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
        // Build 112: a controller arriving while policy
        // blocks auto-start (stale vout from before a
        // manual close / switch flip) is not retained:
        // no controller, no auto-from-inline, no flash.
        guard pipAutoStartAllowed else {
            AppLog.write("player", "vlc pip controller ignored autoStartAllowed=false reason=\(pipAutoBlockReason)")
            return
        }
        pipController = controller
        controller.stateChangeEventHandler = { [weak self] started in
            Task { @MainActor in
                guard let self else { return }
                // Defence in depth: VLCKit's internal
                // auto-from-inline must never float the
                // video while 退后台启动小窗 is off --
                // unless this start is the manual one the
                // user just tapped (manualPiPArmed).
                if started, self.pipManualCloseSuppressed,
                   !self.manualPiPArmed {
                    AppLog.write("player", "vlc pip autoStart suppressed reason=manualClose")
                    self.isPiPActive = false
                    self.pipStartConfirmed = false
                    self.pipAppStopRequested = true
                    self.pipController?.stopPictureInPicture()
                    self.pipDrawable.attachPendingVideoView()
                    return
                }
                if started, !Self.videoPiPEnabled, !self.manualPiPArmed {
                    AppLog.write("player", "vlc pip auto-start blocked: auto-start switch off, stopping")
                    self.isPiPActive = false
                    self.pipStartConfirmed = false
                    self.pipController?.stopPictureInPicture()
                    self.pipDrawable.attachPendingVideoView()
                    return
                }
                self.isPiPActive = started
                self.pipStartConfirmed = started
                if started { self.pipStartWatchdog?.cancel(); self.pipStartWatchdog = nil }
                if !started {
                    // X-close while floating (app not active)
                    // is a manual close: suppress auto-start
                    // for the rest of this session.
                    if self.isPiPActive, !self.pipAppStopRequested,
                       UIApplication.shared.applicationState != .active {
                        self.pipManualCloseSuppressed = true
                        AppLog.write("player", "vlc pip manualClose suppressed=true reason=system-close")
                    }
                    self.pipAppStopRequested = false
                    self.manualPiPArmed = false
                    self.pipDrawable.attachPendingVideoView()
                    // Build 112: PiP is down; if policy now
                    // blocks auto-start (manualClose /
                    // switch off), swap to the plain
                    // drawable + clear the controller so
                    // backgrounding cannot relaunch it.
                    self.applyDrawableSelection()
                    // Slot released. Build 42: foreground
                    // reconcile does not pop the task PiP
                    // (it opens on backgrounding); this
                    // only refreshes/closes as appropriate.
                    PregenManager.shared.reconcileAutoPiP(reason: "vlc-pip-stopped")
                }
                AppLog.write("player", "vlc pip \(started ? "will start" : "did stop")")
                self.pipController?.invalidatePlaybackState()
            }
        }
        controller.invalidatePlaybackState()
        AppLog.write("player", "vlc pip controller ready")
        if manualPiPArmed, !isPiPActive {
            AppLog.write("player", "vlc pip manual arm controller ready startResult=requesting")
            Task { @MainActor in self.startPiPManually() }
        }
    }

    /// Manual start from 更多选单 -- always allowed,
    /// whatever 退后台启动小窗 says, and never writes it
    /// (Scott 2026-12-24). NOT the sole start path: VLCKit
    /// internally enables automatic start-from-inline and
    /// exposes no switch for it (build 45 bug), so the
    /// auto-off case is handled by the plain drawable at
    /// load plus the state-change auto-stop, which a
    /// manual arm bypasses. AVPlayer PiP drives
    /// canStartPictureInPictureAutomaticallyFromInline
    /// from the switch in PiPManager.attach.
    /// Returns true when a vout rebuild was issued (manual
    /// arm from plain drawable / no controller): the view
    /// must restart the subtitle pipeline anchored at the
    /// same position, because reloadPicture restarts
    /// subtitle audio (build 113 tail-stuck root cause).
    @MainActor @discardableResult func togglePiP() -> Bool {
        if isPiPActive {
            pipManualCloseSuppressed = true
            pipAppStopRequested = true
            manualPiPArmed = false
            pipController?.stopPictureInPicture()
            AppLog.write("player", "vlc pip manualClose suppressed=true reason=toggle autoStartAllowed=false drawable=plain-on-stop")
            return false
        }
        // Build 113 (Scott: 手动无法开启): switch off /
        // manualClose block AUTOMATIC start only, never a
        // manual tap. Arm first, then make libVLC create
        // the controller NOW: swapping the drawable under
        // a live vout never creates one (build 112 manual
        // tap silently did nothing), so rebuild the vout
        // by reloading the current media at the current
        // position with the PiP drawable armed.
        pipManualCloseSuppressed = false
        manualPiPArmed = true
        let wasPlain = (player.drawable as? VLCBaseDrawable) !== pipDrawable
        applyDrawableSelection()
        AppLog.write("player", "vlc pip manual arm switchOn=\(Self.videoPiPEnabled) wasPlainDrawable=\(wasPlain) controllerReady=\(pipController != nil) drawable=\((player.drawable as? VLCBaseDrawable) === pipDrawable ? "pip" : "plain")")
        if pipController != nil, !wasPlain {
            startPiPManually()
            return false
        }
        guard let url = currentURL else {
            AppLog.write("player", "vlc pip manual start result=failed reason=no-current-url armKept=true")
            return false
        }
        let clock = Double(player.time.intValue) / 1000
        let anchor = clock > 0 ? clock : pendingTime
        rebindDrawable(reason: "manual-pip-arm")
        reloadPicture(url: url, startTime: max(anchor, 0.5),
                      playing: userPlaying,
                      audioStreamTemplate: audioStreamTemplate)
        AppLog.write("player", "vlc pip manual arm vout rebuild anchor=\(String(format: "%.1f", anchor)) playing=\(userPlaying) startOnControllerReady=true")
        for delay in [0.4, 1.0, 2.0, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.manualPiPArmed, !self.isPiPActive else { return }
                if self.pipController != nil { self.startPiPManually() }
                else if delay == 4.0 {
                    AppLog.write("player", "vlc pip manual start result=pending reason=controller-not-ready-after-rebuild armKept=true")
                }
            }
        }
        return true
    }

    @MainActor private func startPiPManually() {
        guard let pipController else {
            // Controller arrives with the video output; before the
            // first frame there is nothing to float yet.
            AppLog.write("player", "vlc pip manual pending: controller not ready, auto-start on ready state=\(player.state.rawValue) drawable=\(player.drawable != nil)")
            return
        }
        // Manual video PiP wins (build 28): generation PiP
        // yields first; only then start, so the two never
        // collide (-1001 / flash-and-die).
        PregenPiPManager.shared.yieldToVideoPiP { [weak self] in
            guard let self, let pipController = self.pipController,
                  !self.isPiPActive else { return }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            pipController.invalidatePlaybackState()
            // Set BEFORE start: the state-change handler is async,
            // and any SwiftUI update in between re-attached the
            // video view to the in-app host -> black PiP (build 25).
            self.isPiPActive = true
            self.pipStartConfirmed = false
            pipController.startPictureInPicture()
            AppLog.write("player", "vlc pip manual start result=requested priority=true")
            self.pipStartWatchdog?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self, self.isPiPActive, !self.pipStartConfirmed else { return }
                    AppLog.write("player", "vlc pip manual start result=timeout no-state-change-4s resetting isPiPActive")
                    self.isPiPActive = false
                    self.manualPiPArmed = false
                    self.pipDrawable.attachPendingVideoView()
                    PregenManager.shared.reconcileAutoPiP(reason: "vlc-pip-timeout")
                }
            }
            self.pipStartWatchdog = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        }
    }

    func stopPiP() {
        if isPiPActive {
            pipAppStopRequested = true
            pipController?.stopPictureInPicture()
        }
        isPiPActive = false
        manualPiPArmed = false
        // Build 112: re-apply policy (plain drawable +
        // no controller while blocked).
        applyDrawableSelection()
    }

    // VLCMediaPlayerDelegate: keep the PiP overlay's time/state
    // fresh (VideoLAN example does the same).
    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        pipController?.invalidatePlaybackState()
        AppLog.write("player", "vlc state changed state=\(Self.stateName(newState))(\(newState.rawValue)) time=\(player.time.intValue) length=\(player.media?.length.intValue ?? 0)")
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
        setUserPlaying(false)
        AppLog.write("player", "vlc pip pause")
    }
    func pipSeek(by offsetMs: Int64, completion: @escaping () -> Void) {
        let target = max(currentTrustedClock() + Double(offsetMs) / 1000, 0)
        seek(to: target)
        pipController?.invalidatePlaybackState()
        AppLog.write("player", "vlc pip seek offsetMs=\(offsetMs) target=\(String(format: "%.1f", target))")
        completion()
    }

    private func tick() {
        if fallbackStopped { return }
        if isPiPActive, Date().timeIntervalSince(lastPiPInvalidateAt) > 1 {
            lastPiPInvalidateAt = Date()
            pipController?.invalidatePlaybackState()
        }
        guard let url = currentURL ?? loadingURL else { return }
        // Build 101: apply the deferred start seek once
        // the media is opening/playing. The seek watchdog
        // below (seekTarget) still owns landing/stalls.
        if let startSeek = pendingStartSeek {
            let state = player.state
            let rawPending = Double(player.time.intValue) / 1000
            if pendingStartSeekURL != nil,
               pendingStartSeekURL != (currentURL ?? loadingURL) {
                AppLog.write("player",
                    "vlc pending start seek dropped gen=\(pendingStartSeekGen) reason=url-changed target=\(String(format: "%.1f", startSeek))")
                pendingStartSeek = nil
                pendingStartSeekURL = nil
            } else if let appliedAt = pendingStartSeekAppliedAt {
                // Verify 1.5s after applying: raw near the
                // (elapsed-adjusted) target, or raw truly
                // advancing from the apply-time reading.
                let sinceApply = Date()
                    .timeIntervalSince(appliedAt)
                if sinceApply >= 1.5 {
                    let expected = startSeek
                        + (userPlaying ? sinceApply : 0)
                    let near = abs(rawPending - expected) <= 2
                    let advancing = pendingStartSeekVerifyRaw >= 0
                        && rawPending
                            > pendingStartSeekVerifyRaw + 0.4
                        && rawPending >= startSeek - 2
                    if near || advancing || !userPlaying {
                        AppLog.write("player",
                            "vlc pending start seek verified gen=\(pendingStartSeekGen) attempt=\(pendingStartSeekAttempts) target=\(String(format: "%.1f", startSeek)) raw=\(String(format: "%.1f", rawPending)) near=\(near) advancing=\(advancing)")
                        pendingStartSeek = nil
                        pendingStartSeekURL = nil
                        pendingStartSeekAppliedAt = nil
                    } else if pendingStartSeekAttempts < 3 {
                        pendingStartSeekAppliedAt = nil
                        AppLog.write("player",
                            "vlc pending start seek verify-failed gen=\(pendingStartSeekGen) attempt=\(pendingStartSeekAttempts) target=\(String(format: "%.1f", startSeek)) raw=\(String(format: "%.1f", rawPending)); retrying")
                    } else {
                        AppLog.write("player",
                            "vlc pending start seek gave-up gen=\(pendingStartSeekGen) attempts=\(pendingStartSeekAttempts) target=\(String(format: "%.1f", startSeek)) raw=\(String(format: "%.1f", rawPending))")
                        pendingStartSeek = nil
                        pendingStartSeekURL = nil
                        pendingStartSeekAppliedAt = nil
                    }
                }
            } else {
                let mediaReady = (player.media?.length.intValue
                    ?? 0) > 0
                // Playing/buffering(opening) only, plus the
                // paused-intent case (seek while paused must
                // still land). Never apply against a media
                // with no length yet: VLC dropped it and
                // build 101 never retried.
                let stateReady = state == .playing
                    || state == .opening || player.isPlaying
                    || (state == .paused && !userPlaying)
                if mediaReady, stateReady {
                    pendingStartSeekAttempts += 1
                    pendingStartSeekAppliedAt = Date()
                    pendingStartSeekVerifyRaw = rawPending
                    player.time = VLCTime(
                        int: Int32(startSeek * 1000))
                    if userPlaying { player.play() }
                    lastSeekAt = Date()
                    AppLog.write("player",
                        "vlc pending start seek applied gen=\(pendingStartSeekGen) attempt=\(pendingStartSeekAttempts) target=\(String(format: "%.1f", startSeek)) state=\(Self.stateName(state)) length=\(String(format: "%.1f", Double(player.media?.length.intValue ?? 0) / 1000)) elapsedSec=\(String(format: "%.1f", Date().timeIntervalSince(pendingStartSeekAt)))")
                }
            }
        }
        // Discontinuity guard first (build 42): an
        // unauthorized jump is seeked back before the UI
        // clock / stall watchdog ever see the jumped
        // position as truth.
        let rawNow = Double(player.time.intValue) / 1000
        let vlcNow = checkPositionDiscontinuity(
            rawNow: rawNow, now: Date())
        // Raw-clock advance is first-frame truth, but
        // build 86 cover could spin forever when
        // videoSize stayed 0, raw was offset from the
        // anchor (transcode clock), or a backward seek
        // left raw below its old high-water mark.
        // Any one credible signal confirms the frame:
        // near-anchor advancing raw, OR real videoSize
        // with advancing raw, OR size+near+playing.
        let rawBounded = isBoundedClock(rawNow)
        let rawAdvancing = rawBounded
            && rawNow > lastRawClock + 0.03
        if rawAdvancing {
            lastRawClock = rawNow
            lastRawAdvanceAt = Date()
        } else if rawBounded, lastRawClock < 0 {
            lastRawClock = rawNow
        }
        // Build 114 frame evidence / no-frame watchdog
        // (see firstFrameConfirmed). Runs even with no
        // cover and no seekTarget -- the build113 4K
        // open had neither, so nothing ever judged the
        // missing picture while the timeline walked.
        if currentURL != nil, !alignmentSuspended {
            let ev = activeDrawable.voutEvidence(
                pipActive: isPiPActive)
            let sizeOKNow = player.videoSize.width > 0
                && player.videoSize.height > 0
            let nearWatch = abs(rawNow - frameWatchAnchor) <= 12
                || (frameWatchAnchor < 12 && rawNow <= 24)
            let evidenceNow = rawBounded && sizeOKNow
                && ev.attached && nearWatch
                && (rawAdvancing
                    || (!userPlaying
                        && player.state == .paused))
            if evidenceNow, !firstFrameConfirmed {
                frameEvidenceTicks += 1
                if frameEvidenceTicks >= 2 {
                    firstFrameConfirmed = true
                    AppLog.write("player", "vlc firstFrame confirmed raw=\(String(format: "%.1f", rawNow)) anchor=\(String(format: "%.1f", frameWatchAnchor)) elapsedSec=\(String(format: "%.1f", Date().timeIntervalSince(frameWatchArmedAt))) \(frameEvidenceLogFields())")
                    if pictureCoverNeeded {
                        endPictureCover(
                            reason: "first-frame-confirmed")
                    }
                }
            } else if !evidenceNow {
                frameEvidenceTicks = 0
            }
            // No-frame judgement: user wants playback,
            // VLC claims playing/opening, and either the
            // clock has walked >=2.5s past the anchor
            // (definitive) or 12s wall passed since arm
            // (slow original first frame can exceed 6s),
            // still no frame.
            // Paused/scrubbing/near-end never judge.
            let watchAge = Date().timeIntervalSince(
                frameWatchArmedAt)
            // Build 115: origproxy on a >=300ms link can
            // take >9s to first frame while chunks are
            // still landing; clock-walked threshold 5s
            // there avoids a premature vout rebuild that
            // restarts the very fetch feeding the frame.
            let highLatencyOriginal =
                pictureMediaKind == "origproxy"
                && RemoteAdaptive.shared.latencySnapshot >= 300
            let clockWalked = rawBounded
                && rawNow >= frameWatchAnchor
                    + (highLatencyOriginal ? 5.0 : 2.5)
            let durNow = Double(
                player.media?.length.intValue ?? 0) / 1000
            let nearEndNow = durNow > 0
                && rawNow >= durNow - 1
            if !firstFrameConfirmed, userPlaying,
               !nearEndNow, watchAge > 2.5,
               (clockWalked || watchAge > 12),
               player.state == .playing
                || player.state == .opening {
                if frameRecoveryCount < 1, !isPiPActive,
                   let url = currentURL {
                    frameRecoveryCount += 1
                    let anchor = max(rawBounded ? rawNow
                                     : frameWatchAnchor, 0.5)
                    AppLog.write("player", "vlc no-frame recovery same-tier vout rebuild anchor=\(String(format: "%.1f", anchor)) raw=\(String(format: "%.1f", rawNow)) watchAgeSec=\(String(format: "%.1f", watchAge)) clockWalked=\(clockWalked) state=\(Self.stateName(player.state)) \(frameEvidenceLogFields())")
                    recordRecoveryReload(anchor: anchor)
                    seekGraceUntil = Date()
                        .addingTimeInterval(8)
                    rebuildMediaPlayer(
                        reason: "no-frame-clock-walking")
                    reloadPicture(
                        url: url, startTime: anchor,
                        playing: true,
                        audioStreamTemplate:
                            audioStreamTemplate,
                        seekRecovery: true)
                    return
                } else if frameRecoveryCount >= 1,
                          !frameFailedLogged {
                    // Recovery already spent and still no
                    // frame: explicit failure, no fake
                    // landed, tier unchanged (manual
                    // sticky). Cover failed card offers
                    // retry / user-tapped 480p.
                    frameFailedLogged = true
                    pictureCoverNeeded = true
                    pictureCoverAnchor = frameWatchAnchor
                    pictureCoverFailed = true
                    onPictureCover?(true, frameWatchAnchor)
                    onPictureCoverFailed?(
                        true, frameWatchAnchor)
                    AppLog.write("player", "vlc no-frame failed after same-tier recovery anchor=\(String(format: "%.1f", frameWatchAnchor)) raw=\(String(format: "%.1f", rawNow)) watchAgeSec=\(String(format: "%.1f", watchAge)) \(frameEvidenceLogFields()) action=explicit-failed-card tierUnchanged=true")
                }
            }
        }
        // Build 87 log 22:47:34: seek anchor 16.7, raw
        // stayed 255.5 (paused preview position), expected
        // grace extended and cover only failed at cap8 --
        // 16s after the drag. A bounded raw clock >10s
        // from the seek anchor and not travelling toward
        // it is a missed seek, not buffering: reload
        // transcode 480p at the anchor immediately (1.2s
        // confirmation, once per anchor), whatever the
        // seek grace / paused state says.
        let tickNow0 = Date()
        if !alignmentSuspended, rawBounded, rawNow > 1,
           let anchor = seekTarget ?? pausedSeekTarget,
           abs(rawNow - anchor) > 10,
           tickNow0.timeIntervalSince(seekArmedAt) >= 1.2,
           recoveryReloadAllowed(anchor: anchor) {
            let startRaw = seekStartClock ?? rawNow
            let travelling = abs(rawNow - anchor)
                < abs(startRaw - anchor) - 2
            let openingWait = player.state == .opening
                && tickNow0.timeIntervalSince(seekArmedAt) < 3
            if !travelling, !openingWait {
                recordRecoveryReload(anchor: anchor)
                AppLog.write("player", "vlc seek mismatch reload480 anchor=\(String(format: "%.1f", anchor)) raw=\(String(format: "%.1f", rawNow)) state=\(Self.stateName(player.state)) elapsedSec=\(String(format: "%.1f", tickNow0.timeIntervalSince(seekArmedAt)))")
                seekGraceUntil = tickNow0.addingTimeInterval(8)
                if onStallAutoDowngrade?(anchor,
                                         "seek-mismatch") != true,
                   let url = currentURL {
                    reloadPicture(url: url, startTime: anchor,
                                  playing: userPlaying,
                                  audioStreamTemplate: audioStreamTemplate,
                                  seekRecovery: true)
                }
                return
            }
        }
        // True freeze must not be masked by stall
        // suppression (build 87 log 22:48:18: raw pinned
        // 16.7 frozenSec=8.2, suppressed as
        // playing-raw-at-anchor while audio advanced;
        // picture only moved at 22:48:22). Raw not
        // advancing >8s while the user wants playback --
        // whether subtitle audio is advancing or not --
        // is a genuinely stuck picture (e.g. 原画 on a
        // 9.7Mbps link): downgrade by bandwidth in the
        // view (1080p/720p/480p), once per anchor episode
        // with a finite ladder for repeat stalls. The
        // build-86 loop is still prevented by the 8s
        // threshold + seek grace (not 2.5s reloads).
        if userPlaying, !alignmentSuspended, rawBounded,
           (firstFrameConfirmed || frameRecoveryCount < 1),
           (player.state == .playing
            || player.state == .opening),
           tickNow0.timeIntervalSince(lastRawAdvanceAt) > 8,
           tickNow0.timeIntervalSince(loadedAt) > 8,
           tickNow0 >= seekGraceUntil.addingTimeInterval(-0.5) {
            let anchor = max(rawNow, 0.5)
            let duration0 = Double(player.media?.length.intValue ?? 0) / 1000
            if !(duration0 > 0 && rawNow >= duration0 - 0.5),
               recoveryReloadAllowed(anchor: anchor) {
                recordRecoveryReload(anchor: anchor)
                AppLog.write("player", "vlc true freeze downgrade anchor=\(String(format: "%.1f", anchor)) rawFrozenSec=\(String(format: "%.1f", tickNow0.timeIntervalSince(lastRawAdvanceAt))) audioAdvancing=\(subtitleAudioBox.audioAdvancingRecently(within: 5))")
                seekGraceUntil = tickNow0.addingTimeInterval(8)
                if onStallAutoDowngrade?(anchor,
                                         "true-freeze") != true,
                   let url = currentURL {
                    reloadPicture(url: url, startTime: anchor,
                                  playing: true,
                                  audioStreamTemplate: audioStreamTemplate,
                                  seekRecovery: true)
                }
                return
            }
        }
        if pictureCoverNeeded {
            let coverAge = Date().timeIntervalSince(
                pictureCoverSince)
            let nearAnchor = abs(rawNow - pictureCoverAnchor) <= 8
                || (pictureCoverAnchor < 8 && rawNow <= 16)
            let sizeOK = player.videoSize.width > 0
                && player.videoSize.height > 0
            // Build 102: cover clears only on raw clock
            // TRULY advancing (near anchor or real size).
            // rawFresh/size+near+playing false-confirmed a
            // frozen original frame. Paused intent is the
            // one exception: raw cannot advance while the
            // user holds pause at the anchor.
            // Build 114: raw advancing near the anchor
            // alone false-confirmed build113 original
            // (clock walked, no picture). Cover clears
            // only on confirmed frame evidence.
            _ = sizeOK; _ = nearAnchor
            let frameCredible = firstFrameConfirmed
            if frameCredible {
                firstFrameConfirmTicks += 1
                // After 3s one credible tick is enough;
                // strict 2-tick + size + near + fresh was
                // the never-dismiss path.
                if firstFrameConfirmTicks >= 2 || coverAge > 2 || (firstFrameConfirmTicks >= 1 && rawAdvancing && sizeOK && nearAnchor) {
                    endPictureCover(reason: "first-frame-confirmed")
                }
            } else {
                firstFrameConfirmTicks = 0
            }
            // Recovery ladder, rolled back (build 87):
            // it does not run during the 8s seek grace,
            // and never against a .playing picture whose
            // audio/subtitles are advancing or whose raw
            // clock merely sits on the anchor -- that was
            // the build 86 reload/downgrade/rebuild loop.
            // Ladder age counts from grace end so stages
            // do not all fire at once when grace expires.
            // Each stage once per anchor episode.
            let ladderNow = Date()
            let inSeekGrace = ladderNow < seekGraceUntil
            let audioAdvancing = subtitleAudioBox
                .audioAdvancingRecently(within: 5)
            let rawAtAnchor = abs(rawNow - pictureCoverAnchor) <= 2
            let rawFrozenSec = ladderNow
                .timeIntervalSince(lastRawAdvanceAt)
            // After a seek/cover, subtitle audio advancing
            // does not prove the picture moved. Raw clock
            // frozen >2.5s enters the recovery ladder
            // instead of waiting for the 8s true-freeze
            // downgrade (B log: 8.2s frozen at 1080p).
            let healthyPlaying = player.state == .playing
                && rawFrozenSec <= 2.5
                && (audioAdvancing || rawAtAnchor)
            let ladderAge = ladderNow.timeIntervalSince(
                max(pictureCoverSince, seekGraceUntil))
            if pictureCoverNeeded, !pictureCoverFailed,
               !alignmentSuspended, !inSeekGrace,
               !healthyPlaying {
                let anchor = pictureCoverAnchor
                if ladderAge >= 8 {
                    pictureCoverFailed = true
                    blackRecoveryStage = 4
                    AppLog.write("player", "picture cover failed cap8s anchor=\(String(format: "%.1f", anchor)) raw=\(String(format: "%.1f", rawNow)) size=\(Int(player.videoSize.width))x\(Int(player.videoSize.height))")
                    onPictureCoverFailed?(true, anchor)
                } else if userPlaying, ladderAge >= 4.5,
                          blackRecoveryStage < 3 {
                    blackRecoveryStage = 3
                    blackRecoveryAt = Date()
                    guard recoveryReloadAllowed(anchor: anchor) else {
                        AppLog.write("player", "black screen recovery suppressed reason=one-reload-per-anchor anchor=\(String(format: "%.1f", anchor))")
                        return
                    }
                    recordRecoveryReload(anchor: anchor)
                    AppLog.write("player", "black screen recovery stage=3 downgrade anchor=\(String(format: "%.1f", anchor)) raw=\(String(format: "%.1f", rawNow)) age=\(String(format: "%.1f", coverAge))")
                    if onStallAutoDowngrade?(anchor,
                                             "black-downgrade") == true {
                        return
                    }
                    rebuildMediaPlayer(reason: "black-downgrade-fallback")
                    if let url = currentURL {
                        reloadPicture(url: url, startTime: anchor,
                                      playing: true,
                                      audioStreamTemplate: audioStreamTemplate,
                                      seekRecovery: true)
                        return
                    }
                } else if userPlaying, ladderAge >= 3,
                          blackRecoveryStage < 2 {
                    blackRecoveryStage = 2
                    blackRecoveryAt = Date()
                    guard recoveryReloadAllowed(anchor: anchor) else {
                        AppLog.write("player", "black screen recovery suppressed reason=one-reload-per-anchor anchor=\(String(format: "%.1f", anchor))")
                        return
                    }
                    recordRecoveryReload(anchor: anchor)
                    AppLog.write("player", "black screen recovery stage=2 rebuild anchor=\(String(format: "%.1f", anchor)) raw=\(String(format: "%.1f", rawNow)) age=\(String(format: "%.1f", coverAge))")
                    rebuildMediaPlayer(reason: "black-timeout")
                    if let url = currentURL {
                        reloadPicture(url: url, startTime: anchor,
                                      playing: true,
                                      audioStreamTemplate: audioStreamTemplate,
                                      seekRecovery: true)
                        return
                    }
                } else if userPlaying, ladderAge >= 1.5,
                          blackRecoveryStage < 1 {
                    blackRecoveryStage = 1
                    blackRecoveryAt = Date()
                    AppLog.write("player", "black screen recovery stage=1 rebind anchor=\(String(format: "%.1f", anchor)) raw=\(String(format: "%.1f", rawNow)) age=\(String(format: "%.1f", coverAge))")
                    rebindDrawable(reason: "black-1.5s")
                    player.play()
                }
            }
        }
        let vlcDuration = Double(player.media?.length.intValue ?? 0) / 1000
        // Clock-advance tracking first: VLC can report
        // .playing while its clock is frozen buffering
        // (build 83 original stall, subtitles walked on
        // and pause looked dead). Effective playing =
        // user intent + clock actually advancing; the
        // corrected subtitle clock and pacing hold on
        // a frozen picture instead of extrapolating.
        let tickNow = Date()
        if vlcNow > lastClockValue + 0.05 {
            lastClockValue = vlcNow
            lastClockAdvanceAt = tickNow
        }
        // Scrub/pause time is not a picture freeze: without
        // this the first post-drag tick reported frozenSec
        // 8.3s and recovery waited on a stale clock.
        if alignmentSuspended || !userPlaying {
            lastClockAdvanceAt = tickNow
            lastClockValue = vlcNow
        }
        var frozenSec = tickNow.timeIntervalSince(lastClockAdvanceAt)
        if pictureCoverNeeded || seekTarget != nil {
            frozenSec = max(frozenSec,
                tickNow.timeIntervalSince(lastRawAdvanceAt))
        }
        let nearEnd = vlcDuration > 0 && vlcNow >= vlcDuration - 0.5
        // Build 87 rollback: no stall judgement during
        // the 8s seek grace, and never while VLC is
        // .playing with audio/subtitles advancing --
        // raw clock pinned on the seek anchor is a VLC
        // reporting quirk on this link, not a freeze
        // (build 86 log 233.8/398.3: pacing content ran
        // ~10s ahead while recovery kept reloading).
        let inSeekGrace = tickNow < seekGraceUntil
        let audioAdvancing = subtitleAudioBox
            .audioAdvancingRecently(within: 5)
        let playingWithAudio = player.state == .playing
            && audioAdvancing
        let stalledNow = userPlaying && !alignmentSuspended
            && !nearEnd && frozenSec > 2.5
            && !inSeekGrace && !playingWithAudio
            && (player.state == .playing || player.state == .opening)
            && tickNow.timeIntervalSince(loadedAt) > 2.5
        // Build 104 slow-creep sampling: reset on pause /
        // scrub / seek-travelling / clock jump; otherwise
        // keep ~1.6s of samples and flag creep when the
        // clock advanced <50% of expected (rate-scaled)
        // over a >=1.2s window. Stall RECOVERY judgement
        // (stalledNow) is unchanged -- this only feeds the
        // subtitle picture-held sync below, so no reload /
        // downgrade behaviour changes on a creeping clock.
        if alignmentSuspended || !userPlaying || nearEnd
            || seekTarget != nil {
            clockRateSamples = []
            pictureSlowCreep = false
        } else {
            if let last = clockRateSamples.last,
               abs(vlcNow - last.value) > 3 {
                clockRateSamples = []
                pictureSlowCreep = false
            }
            clockRateSamples.append((at: tickNow, value: vlcNow))
            clockRateSamples.removeAll {
                tickNow.timeIntervalSince($0.at) > 1.6
            }
            if let first = clockRateSamples.first {
                let window = tickNow.timeIntervalSince(first.at)
                if window >= 1.2 {
                    let expected = window
                        * Double(min(max(pendingRate, 0.5), 2))
                    let creep = vlcNow - first.value
                        < expected * 0.5
                    if creep != pictureSlowCreep {
                        pictureSlowCreep = creep
                        AppLog.write("player",
                            "vlc picture slow-creep=\(creep) vlc=\(String(format: "%.1f", vlcNow)) advance=\(String(format: "%.2f", vlcNow - first.value)) windowSec=\(String(format: "%.1f", window))")
                    }
                }
            }
        }
        // Build94: subtitle sync hold is independent of stall
        // recovery suppression. If picture clock frozen >1.5s,
        // hold PCM even while audio advances / seek grace, so
        // subtitles cannot run ahead (original lag -8.8s).
        // Build 104: slow creep holds too -- PCM release and
        // display then stay synced to the stalled picture
        // instead of queueing finals ahead of it.
        let subtitlePictureHeld = frozenSec > 1.5
            || pictureSlowCreep
        if userPlaying, !alignmentSuspended, !nearEnd,
           player.state == .playing || player.state == .opening {
            subtitleAudioBox.setPictureHeld(subtitlePictureHeld)
        }
        if stalledNow != pictureStalled {
            pictureStalled = stalledNow
            // During cover/black recovery the server-
            // audio timeline is already at the anchor;
            // holding pacing only delays subtitle
            // recovery past 3s. Hold only for a plain
            // stall with no recovery in flight.
            // Build 104: keep the frozen/creep hold across
            // the stall transition instead of flapping it
            // off for one tick (burst PCM release).
            subtitleAudioBox.setPictureHeld(
                subtitlePictureHeld
                    || (stalledNow && !pictureCoverNeeded))
            if stalledNow {
                stallCount += 1
                AppLog.write("player", "vlc picture stall start count=\(stallCount) vlc=\(String(format: "%.1f", vlcNow)) frozenSec=\(String(format: "%.1f", frozenSec)) state=\(Self.stateName(player.state)) seekTarget=\(seekTarget.map { String(format: "%.1f", $0) } ?? "none")")
            } else {
                AppLog.write("player", "vlc picture stall end count=\(stallCount) vlc=\(String(format: "%.1f", vlcNow))")
            }
            onPictureStall?(stalledNow, vlcNow)
            if stalledNow, userPlaying, !alignmentSuspended,
               tickNow.timeIntervalSince(lastSeekLandedAt) < 20,
               let landedTarget = lastSeekLandedTarget {
                // Build 87 rollback: raw clock pinned on
                // the anchor while state=.playing NEVER
                // reloads (hint + subtitle hold only).
                // A genuine non-playing freeze gets ONE
                // recovery reload per anchor episode --
                // no stage-2 downgrade taking a second
                // turn at the same anchor.
                let rawAtAnchor = abs(rawNow - landedTarget) <= 2
                if player.state == .playing {
                    AppLog.write("player", "vlc stall recovery suppressed reason=playing\(rawAtAnchor ? "-raw-at-anchor" : "") target=\(String(format: "%.1f", landedTarget)) frozenSec=\(String(format: "%.1f", frozenSec))")
                } else if !recoveryReloadAllowed(anchor: landedTarget) {
                    AppLog.write("player", "vlc stall recovery suppressed reason=one-reload-per-anchor target=\(String(format: "%.1f", landedTarget)) frozenSec=\(String(format: "%.1f", frozenSec))")
                } else {
                    stallRecoveryAnchor = landedTarget
                    stallRecoveryStage = 1
                    stallRecoveryAt = tickNow
                    recordRecoveryReload(anchor: landedTarget)
                    AppLog.write("player", "vlc stall recovery reload target=\(String(format: "%.1f", landedTarget)) frozenSec=\(String(format: "%.1f", frozenSec)) stallCount=\(stallCount)")
                    if let url = currentURL {
                        reloadPicture(
                            url: url, startTime: landedTarget,
                            playing: true,
                            audioStreamTemplate: audioStreamTemplate,
                            seekRecovery: true)
                        return
                    }
                }
            }
            if !stalledNow,
               tickNow.timeIntervalSince(stallRecoveryAt) > 30 {
                stallRecoveryAnchor = nil
                stallRecoveryStage = 0
            }
        }
        let pictureAdvancing = userPlaying
            && (player.state == .playing || player.isPlaying)
            && frozenSec < 1.0
        onClock?(vlcNow, vlcDuration, pictureAdvancing)
        if userPlaying, !alignmentSuspended {
            let now = Date()
            if let target = seekTarget {
                let elapsed = now.timeIntervalSince(seekArmedAt)
                if seekFirstClock == nil { seekFirstClock = vlcNow }
                // Build 102: landed requires the RAW clock
                // advancing, not the corrected/report clock
                // (which reports the target during reload)
                // and not merely elapsed > 2s.
                if seekFirstRawClock == nil {
                    seekFirstRawClock = rawNow
                }
                let seekRawMoved = rawNow
                    > (seekFirstRawClock ?? rawNow) + 0.2
                let seekClockMoved = seekRawMoved
                let nearTarget = rawNow >= target - 2
                    && rawNow <= target + elapsed
                        * Double(max(pendingRate, 0)) + 6
                    && isBoundedClock(rawNow)
                // Landed = near target and (clock moving,
                // or settled there >2s buffering). The old
                // rule required advancing past target+0.3
                // in .playing, so a seek that landed and
                // buffered at the target was misread as
                // stuck and re-seeked/gave up (build 83).
                if nearTarget, elapsed > 0.8,
                   seekClockMoved, firstFrameConfirmed {
                    AppLog.write("player", "vlc seek landed target=\(String(format: "%.1f", target)) vlc=\(String(format: "%.1f", vlcNow)) elapsedSec=\(String(format: "%.1f", elapsed)) \(frameEvidenceLogFields())")
                    seekTarget = nil; seekStage = 0
                    lastSeekLandedAt = now
                    lastSeekLandedTarget = target
                    // At least 8s grace after landing:
                    // no stall judgement / recovery while
                    // VLC's raw clock settles on the anchor.
                    seekGraceUntil = max(seekGraceUntil,
                                         now.addingTimeInterval(8))
                    // Freeze clock starts at landing, so a
                    // landed-then-frozen picture triggers
                    // stall recovery at 2.5s, not 8s.
                    lastClockValue = vlcNow
                    lastClockAdvanceAt = now
                } else if elapsed > 0.35, player.state == .paused {
                    // Build 46: seek landed paused although the
                    // user wants playback (scrub release). The
                    // old watchdog waited 4s, which read as
                    // "dragging pauses playback". Re-assert play
                    // now; seekStage untouched so the 4s/8s
                    // stall ladder still applies if it sticks.
                    player.play()
                    if !seekResumeLogged {
                        seekResumeLogged = true
                        AppLog.write("player", "vlc seek resume play target=\(String(format: "%.1f", target)) vlc=\(String(format: "%.1f", vlcNow)) elapsedSec=\(String(format: "%.1f", elapsed))")
                    }
                } else if seekStage == 0,
                          abs(vlcNow - target) > 30,
                          (elapsed > 2.5 && seekClockMoved
                           && abs(vlcNow - (seekStartClock ?? vlcNow)) > 1.5)
                          || elapsed > 6 {
                    // HLS reload ignored :start-time and is
                    // playing from playlist start: seek now
                    // instead of nudging (build 79).
                    seekStage = 2
                    markExpectedSeek(to: target, grace: 10,
                                     reportTarget: true)
                    player.time = VLCTime(int: Int32(target * 1000))
                    player.play()
                    lastSeekAt = now
                    AppLog.write("player", "vlc seek far-from-target re-seek target=\(String(format: "%.1f", target)) vlc=\(String(format: "%.1f", vlcNow)) elapsedSec=\(String(format: "%.1f", elapsed))")
                } else if elapsed > 2.5, seekStage == 0 {
                    seekStage = 1
                    if !player.isPlaying { player.play() }
                    AppLog.write("player", "vlc seek stall nudge play target=\(String(format: "%.1f", target)) vlc=\(String(format: "%.1f", vlcNow)) state=\(Self.stateName(player.state)) elapsedSec=\(String(format: "%.1f", elapsed))")
                } else if elapsed > 5, seekStage == 1 {
                    seekStage = 2
                    markExpectedSeek(to: target, grace: 10)
                    player.time = VLCTime(int: Int32(target * 1000))
                    player.play()
                    lastSeekAt = now
                    AppLog.write("player", "vlc seek stall re-seek target=\(String(format: "%.1f", target)) vlc=\(String(format: "%.1f", vlcNow)) state=\(Self.stateName(player.state))")
                } else if elapsed > 10, seekStage == 2 {
                    // Timeout recovery, once per seek: a
                    // far/original seek still not landed
                    // reloads the picture at the target
                    // (start-time) instead of giving up on
                    // a frozen clock. Near-target buffering
                    // just waits under the stall hold.
                    if !seekRecoveryDone, abs(vlcNow - target) > 5,
                       let url = currentURL,
                       !url.path.contains("/api/hls/") {
                        seekRecoveryDone = true
                        seekStage = 0
                        seekArmedAt = now
                        seekFirstClock = nil
                        seekFirstRawClock = nil
                        AppLog.write("player", "vlc seek timeout recovery reload target=\(String(format: "%.1f", target)) vlc=\(String(format: "%.1f", vlcNow)) elapsedSec=\(String(format: "%.1f", elapsed)) seekCount=\(seekCount) stallCount=\(stallCount)")
                        reloadPicture(url: url, startTime: target,
                                      playing: true,
                                      audioStreamTemplate: audioStreamTemplate,
                                      seekRecovery: true)
                    } else {
                        seekStage = 3
                        seekTarget = nil
                        AppLog.write("player", "vlc seek stall gave up target=\(String(format: "%.1f", target)) vlc=\(String(format: "%.1f", vlcNow)) state=\(Self.stateName(player.state)) seekCount=\(seekCount) stallCount=\(stallCount)")
                    }
                }
            } else if currentURL != nil,
                      now.timeIntervalSince(lastClockAdvanceAt) > 5,
                      now.timeIntervalSince(loadedAt) > 5,
                      now.timeIntervalSince(lastStallNudgeAt) > 5,
                      player.state != .playing {
                // General stall (not a seek): picture clock frozen
                // while the user wants playback. Nudge play; never
                // reload/seek here (that rebuffers 4K).
                // Build 50: cap the nudges. A remote/VPN
                // opening that never lands escalates the
                // learned network cache for the next load
                // and, past 25s frozen in opening, reports
                // failure once (explicit UI) instead of
                // nudging forever against a dead clock.
                // Build 56: a finished video (clock at the
                // end, VLC stopped) is not a stall. The
                // watchdog used to nudge play 5s after the
                // end, reopening the clip stuck at its last
                // frame until the user exited (log
                // 2026-12-24, IMG_0823.MP4). Skip the nudge
                // entirely; genuine mid-playback freezes
                // (not at the end) keep the ladder below.
                if vlcDuration > 0, vlcNow >= vlcDuration - 0.5 {
                    lastStallNudgeAt = now
                    if !stallEndedSkipLogged {
                        stallEndedSkipLogged = true
                        AppLog.write("player", "vlc stall nudge skipped reason=ended vlc=\(String(format: "%.1f", vlcNow)) length=\(String(format: "%.1f", vlcDuration)) state=\(Self.stateName(player.state))")
                    }
                } else {
                lastStallNudgeAt = now
                stallNudgeCount += 1
                RemoteAdaptive.shared.recordStall()
                let frozen = now.timeIntervalSince(lastClockAdvanceAt)
                // Build 74: no cache escalation. Log 2026-12-25:
                // remote bandwidth saturated, learned 8s cache
                // made every later opening buffer 8s of media
                // before first picture (12-15s black screen).
                // Opening stall is bandwidth/index, not cache
                // shortage; bigger cache only delays first frame.
                if player.state == .opening, frozen > 25, !failedNotified {
                    failedNotified = true
                    AppLog.write("player", "vlc opening failed: frozenSec=\(String(format: "%.1f", frozen)) nudges=\(stallNudgeCount); reporting failure, no more nudges")
                    onFailed?()
                } else if stallNudgeCount <= 4 {
                    if !player.isPlaying { player.play() }
                    AppLog.write("player", "vlc stall nudge play vlc=\(String(format: "%.1f", vlcNow)) state=\(Self.stateName(player.state)) frozenSec=\(String(format: "%.1f", frozen)) nudge=\(stallNudgeCount)/4")
                }
                }
            }
        }
        if avUnsupported {
            // VLC-only: watchdog reload if it never starts, but
            // never hold/seek against the dead AVPlayer clock.
            guard userPlaying, !alignmentSuspended else { return }
            let sinceLoad = Date().timeIntervalSince(loadedAt)
            // False-failure guard (build 17): opening/buffering,
            // a known length, or an advancing clock all mean VLC
            // IS opening the file (SMB/4K can take >8s) -- never
            // reload or declare failure then. Only a dead state
            // (error/stopped, no length, clock frozen) counts.
            let deadState = player.state == .error || player.state == .stopped
            let clockFrozen = Date().timeIntervalSince(lastClockAdvanceAt) > 10
            if currentURL == url && deadState && vlcDuration <= 0
                && clockFrozen && sinceLoad > 12 && retries < 2 {
                retries += 1
                AppLog.write("player", "vlc-only watchdog reload \(retries) state=\(Self.stateName(player.state)) length=\(Int(vlcDuration))")
                loadingURL = url
                currentURL = nil
                // Reload at the last sane/seek position,
                // never a stale pendingTime (build 42).
                load(url: url, startTime: max(
                    seekTarget ?? lastGoodPosition ?? pendingTime, 0))
            } else if currentURL == url && deadState && vlcDuration <= 0
                        && clockFrozen && sinceLoad > 30 && retries >= 2
                        && !failedNotified {
                failedNotified = true
                AppLog.write("player", "vlc-only failed to start state=\(Self.stateName(player.state)) length=\(Int(vlcDuration)) sinceLoad=\(Int(sinceLoad))")
                onFailed?()
            }
            return
        }
        guard userPlaying, !alignmentSuspended else { return }
        let av = avTimeProvider?() ?? pendingTime
        guard av.isFinite else { return }
        let vlcTime = vlcNow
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
            if currentURL == url && (player.state == .error || player.state == .stopped)
                && vlcDuration <= 0
                && Date().timeIntervalSince(lastClockAdvanceAt) > 10
                && sinceLoad > 12 && retries < 2 {
                retries += 1
                AppLog.write("player", "vlc watchdog reload \(retries) state=\(player.state.rawValue) vlc=\(String(format: "%.1f", vlcTime)) av=\(String(format: "%.1f", av))")
                loadingURL = url
                currentURL = nil
                load(url: url, startTime: max(
                    seekTarget ?? lastGoodPosition ?? av, 0))
                return
            }
            // VLC never came up even after reloads: release the
            // hold so playback/subtitles are not frozen forever.
            if sinceLoad > 30 && retries >= 2
                && (player.state == .error || player.state == .stopped)
                && vlcDuration <= 0
                && Date().timeIntervalSince(lastClockAdvanceAt) > 10 {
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
                markExpectedSeek(to: max(av, 0), grace: 10)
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
                markExpectedSeek(to: max(av, 0), grace: 10)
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
            markExpectedSeek(to: max(av, 0), grace: 10)
            player.time = VLCTime(int: Int32(max(av, 0) * 1000))
            AppLog.write("player", "vlc drift correct vlc=\(String(format: "%.1f", vlcTime)) av=\(String(format: "%.1f", av))")
        }
    }

    /// Web-cookie cache by host: parallel startup (build 18)
    /// must not await the WK cookie store before first picture.
    /// First HTTP play of a session may still await (auth cookie
    /// required, 2s cap); every later play starts instantly and
    /// refreshes the cache in the background.
    private static var cookieCache: [String: [HTTPCookie]] = [:]
    /// startTime is captured by the caller at sync/reload
    /// time (build 42): the async cookie fetch must not
    /// pick up a pendingTime some later sync overwrote,
    /// which would apply a resume position late.
    private func load(url: URL, startTime: Double, audioURL: URL? = nil) {
        Task { @MainActor in
            let isHTTP = ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            var cookies: [HTTPCookie] = []
            if isHTTP {
                // Synchronous sources first: cache + shared storage.
                cookies = Self.cookieCache[url.host ?? ""]
                    ?? HTTPCookieStorage.shared.cookies(for: url) ?? []
                if cookies.isEmpty {
                    cookies = await withTaskGroup(of: [HTTPCookie].self) { group in
                        group.addTask { await Self.cookies(for: url) }
                        group.addTask {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            return []
                        }
                        let first = await group.next() ?? []
                        group.cancelAll()
                        return first
                    }
                }
                if !cookies.isEmpty, let host = url.host {
                    Self.cookieCache[host] = cookies
                }
                // Background refresh for the next video; never
                // blocks this play (dd-style parallel startup).
                Task.detached {
                    let fresh = await Self.cookies(for: url)
                    if !fresh.isEmpty, let host = url.host {
                        await MainActor.run { Self.cookieCache[host] = fresh }
                    }
                }
            }
            guard self.loadingURL == url else { return }
            self.loadingURL = nil
            self.currentURL = url
            // Small start cache: 10s network-caching made VLC
            // buffer on a black screen before first picture.
            // 2s LAN / 1.5s cellular starts fast; the stall
            // watchdog + seek boost cover dips.
            // Build 50 adaptive: a previous remote stall
            // (VPN-to-NAS looks like LAN Wi-Fi here)
            // escalates HTTP cache to 8s; fast LAN loads
            // keep the small start cache. Learned value
            // decays back after a clean playing load
            // (tick clock-advance path is untouched).
            // Build 74: first frame first. HTTP start cache
            // capped at 1s (was 2s base, 8s learned): on a
            // saturated remote link VLC must not pre-buffer
            // seconds of media before showing picture.
            // Legacy learned value is cleared, never applied.
            UserDefaults.standard.removeObject(forKey: "vlcAdaptiveCacheMs")
            let baseCacheMs = PlayerPrecacheManager.shared.isCellular ? 1500 : 2000
            // Build 74 adaptive tier: balanced keeps the
            // 1000ms cap above, first-frame tier shaves to
            // 600ms on a measured slow link, deep tier
            // restores 2s on a measured fast LAN. Applies
            // to this load only; a tier change mid-playback
            // never reloads the current video.
            let cacheMs = isHTTP
                ? RemoteAdaptive.shared.params.vlcCacheMs
                : baseCacheMs
            func makeMedia(soutFIFO: String?, startTime: Double) -> VLCMedia? {
                guard let media = VLCMedia(url: url) else { return nil }
                if let host = url.host {
                    for cookie in cookies {
                        _ = media.storeCookie(
                            "\(cookie.name)=\(cookie.value)", forHost: host,
                            path: cookie.path.isEmpty ? "/" : cookie.path)
                    }
                }
                media.addOption(":network-caching=\(cacheMs)")
                media.addOption(":file-caching=\(cacheMs)")
                media.addOption(":live-caching=\(cacheMs)")
                media.addOption(":avcodec-hw=any")
                if let fifo = soutFIFO {
                    media.addOption(":sout=#duplicate{dst=display,dst=\"transcode{vcodec=none,acodec=s16l,channels=1,samplerate=16000}:std{access=file,mux=raw,dst=\(fifo)}\"}")
                }
                // Build 101: same HTTP rule as reloadPicture
                // -- seek after open, never :start-time trim.
                if startTime > 1, !isHTTP {
                    media.addOption(":start-time=\(Int(startTime))")
                }
                return media
            }
            guard let media = makeMedia(soutFIFO: nil,
                                        startTime: startTime) else {
                AppLog.write("player", "vlc media nil \(url.lastPathComponent)")
                return
            }
            guard !self.fallbackStopped else { return }
            if self.pendingSMB != nil {
                // Stop thumbnails/preview loaders before VLC +
                // FFmpeg open (also on swipe/next, not only
                // from the SMB list): competing range reads
                // intermittently broke FFmpeg subtitle open.
                SMBThumbnails.cancelAll()
                SMBStreaming.cancelLoaders()
                AppLog.write("player", "smb thumbnails/loaders cancelled before play")
            }
            // Drawable per auto-start switch / manual arm
            // before the vout is
            // (re)built for this media (build 46).
            self.applyDrawableSelection()
            self.armFrameWatch(anchor: max(startTime, 0),
                               reason: "sync-load",
                               resetRecovery: true)
            // Picture FIRST: VLC plays immediately; the FFmpeg
            // subtitle pipeline opens concurrently instead of
            // blocking first frame for up to 8s (build 17).
            self.player.media = media
            self.player.rate = self.pendingRate
            self.player.audio?.isMuted = false
            self.player.audio?.volume = 100
            self.loadedAt = Date()
            self.lastSeekAt = Date()
            self.lastRawClock = -1
            self.lastRawAdvanceAt = Date()
            self.lastVlcTime = 0
            self.lastVlcAdvanceAt = Date()
            // Re-arm the load window from actual play
            // start (cookie fetch may have eaten part of
            // the sync-time grace); still one application,
            // via :start-time in the media options.
            self.markExpectedSeek(to: startTime, grace: 12)
            if isHTTP, startTime > 1 {
                self.armPendingStartSeek(startTime, url: url)
            } else {
                self.armPendingStartSeek(nil, url: url)
            }
            if self.pendingPlaying { self.player.play() }
            AppLog.write("player", "vlc sync load scheme=\(url.scheme ?? "?") \(url.lastPathComponent) t=\(String(format: "%.1f", startTime)) cookies=\(cookies.count) drawable=\(self.player.drawable != nil) cacheMs=\(cacheMs)")

            self.ffmpegAudio.stop()
            self.ffmpegActive = false
            // Build 79: HLS/transcode picture may come from the
            // loopback prefetch proxy (127.0.0.1, no cookies),
            // while FFmpeg reads the ORIGINAL file on the
            // server host. Headers must carry the audioURL
            // host's cookies, or the original-file request is
            // unauthenticated, returns the login page, and
            // FFmpeg open fails with invalid data (log
            // 2026-12-25 15:14, cookies=0).
            let isTranscodePicture = url.path.contains("/api/hls/")
                || url.path.contains("/api/transcode")
                || url.lastPathComponent == "index.m3u8"
                || (url.host == "127.0.0.1"
                    && !url.path.hasPrefix("/original."))
            var audioCookies = cookies
            if let audioURL, audioURL.host != url.host {
                audioCookies = Self.cookieCache[audioURL.host ?? ""]
                    ?? HTTPCookieStorage.shared.cookies(for: audioURL) ?? []
                if audioCookies.isEmpty {
                    audioCookies = await Self.cookies(for: audioURL)
                }
                if !audioCookies.isEmpty, let host = audioURL.host {
                    Self.cookieCache[host] = audioCookies
                }
            }
            let cookieHeader = audioCookies
                .map { "\($0.name)=\($0.value)" }
                .joined(separator: "; ")
            var headers: [String: String] = [:]
            if !cookieHeader.isEmpty { headers["Cookie"] = cookieHeader }
            let audioSession = self.subtitleAudioSession
            guard audioSession == self.subtitleAudioSession, !self.fallbackStopped else { return }
            self.ffmpegAudio.clockProvider = { [weak self] in
                self?.currentTrustedClock()
            }
            self.ffmpegAudio.playingProvider = { [weak self] in
                self?.userPlaying ?? false
            }
            let box = self.subtitleAudioBox
            self.ffmpegAudio.onPCM = { data, pts in
                box.emitPCM16(data, pts: pts)
            }
            // Build 83: pacing content >5s behind picture ->
            // restart subtitle audio at the picture clock.
            box.onPacingCatchup = { [weak self] clock in
                DispatchQueue.main.async { [weak self] in
                    self?.restartSubtitleAudioNow(at: clock)
                }
            }
            let startAt = startTime
            // Build 83: server-audio stream failure falls back
            // to original-file FFmpeg (never sout picture
            // reload for server items).
            var streamFellBack = false
            var staleReadyRestarts = 0
            // Build 103: third parameter is the fresh
            // retry/fallback target (current trusted clock,
            // or the seek target while paused); nil = fresh
            // start at latestFFmpegSeekTarget as before.
            var startFFmpeg: ((Int, Int?, Double?) -> Void)!
            startFFmpeg = { [weak self] attempt, inheritedGen,
                targetOverride in
                guard let self else { return }
                // Strict generation: a fresh start supersedes
                // every older start/retry/ready callback;
                // retries inherit their generation only.
                let audioGen: Int
                if let inheritedGen {
                    guard inheritedGen == self.subtitleAudioGeneration
                    else {
                        AppLog.write("player", "subtitle audio stale retry dropped gen=\(inheritedGen) current=\(self.subtitleAudioGeneration)")
                        return
                    }
                    audioGen = inheritedGen
                } else {
                    self.subtitleAudioGeneration += 1
                    audioGen = self.subtitleAudioGeneration
                    self.ffmpegAudio.stop()
                }
                let target = self.validatedAudioTarget(
                    targetOverride
                        ?? self.latestFFmpegSeekTarget ?? startAt,
                    why: targetOverride == nil
                        ? "start" : "retry-fresh",
                    allowJump: targetOverride != nil)
                self.latestFFmpegSeekTarget = target
                if targetOverride != nil {
                    // Retry/fallback re-anchor: clear old PCM,
                    // seek-boost pacing at the fresh target.
                    self.reanchorSubtitleAudioPacing(
                        to: target,
                        reason: streamFellBack
                            ? "original-file-fresh-target"
                            : "server-audio-retry-fresh-target")
                }
                let openStart = Date()
                var streamURL: URL?
                if !streamFellBack, let template = self.audioStreamTemplate {
                    streamURL = URL(string: template.replacingOccurrences(
                        of: "__STARTSEC__",
                        with: String(format: "%.1f", max(target, 0))))
                }
                SubtitleAudioPriority.note(seconds: 4)
                self.lastSubtitleAudioSource =
                    streamURL != nil
                        ? "server-audio" : "original-file"
                self.lastSubtitleAudioStartSec = target
                AppLog.write("player",
                    "subtitle audio start source=\(self.lastSubtitleAudioSource) startSec=\(String(format: "%.1f", target)) attempt=\(attempt) gen=\(audioGen) quality=\(self.qualityHint.isEmpty ? "unknown" : self.qualityHint) kind=\(self.pictureMediaKind) clock=\(String(format: "%.1f", self.currentTrustedClock()))")
                self.ffmpegAudio.start(
                    url: streamURL ?? audioURL ?? url,
                    headers: headers,
                    startTime: target,
                    smb: streamURL == nil ? self.pendingSMB : nil,
                    streamStartSec: streamURL == nil ? nil : target
                ) { [weak self] result in
                    Task { @MainActor in
                        guard let self,
                              audioSession
                                == self.subtitleAudioSession,
                              !self.fallbackStopped,
                              audioGen == self.subtitleAudioGeneration
                        else {
                            AppLog.write("player", "subtitle audio stale ready dropped gen=\(audioGen)")
                            return
                        }
                        self.ffmpegActive = result.ok
                        self.lastSubtitleAudioHTTP =
                            result.httpStatus
                        self.lastSubtitleAudioReason =
                            result.reason
                        if !result.ok,
                           (result.httpStatus ?? 0) >= 400 {
                            self.subtitleAudioHTTPErrorCount += 1
                        }
                        AppLog.write("player",
                            "subtitle audio source=\(streamURL != nil ? "server-audio" : "original-file") startSec=\(String(format: "%.1f", target)) ok=\(result.ok) http=\(result.httpStatus.map(String.init) ?? "none") reason=\(result.reason) openMs=\(Int(Date().timeIntervalSince(openStart) * 1000)) attempt=\(attempt) quality=\(self.qualityHint.isEmpty ? "unknown" : self.qualityHint) kind=\(self.pictureMediaKind)")
                        if result.ok {
                            // Build 103: a slow open can land
                            // already stale (picture advanced
                            // >3s past startSec while opening).
                            // Accepting it recognises old
                            // speech -- the same late-subtitle
                            // chain as the stale fallback.
                            // Server-audio restarts at the
                            // fresh clock (bounded); the
                            // opened original file seeks
                            // in-file instead of reopening.
                            let fresh = self
                                .freshSubtitleAudioTarget(
                                    stale: target,
                                    why: "stale-ready")
                            if self.userPlaying,
                               fresh.source == "trusted-clock",
                               fresh.clock - target > 3 {
                                if streamURL != nil,
                                   staleReadyRestarts < 2 {
                                    staleReadyRestarts += 1
                                    self.subtitleAudioStaleRestartCount += 1
                                    AppLog.write("player",
                                        "subtitle audio stale-ready restart source=server-audio startSec=\(String(format: "%.1f", target)) clock=\(String(format: "%.1f", fresh.clock)) freshTarget=\(String(format: "%.1f", fresh.target)) restart=\(staleReadyRestarts)")
                                    startFFmpeg(0, nil,
                                                fresh.target)
                                } else if streamURL == nil {
                                    AppLog.write("player",
                                        "subtitle audio stale-ready seek source=original-file startSec=\(String(format: "%.1f", target)) clock=\(String(format: "%.1f", fresh.clock)) freshTarget=\(String(format: "%.1f", fresh.target))")
                                    self.latestFFmpegSeekTarget =
                                        fresh.target
                                    self.lastSubtitleAudioStartSec =
                                        fresh.target
                                    self.reanchorSubtitleAudioPacing(
                                        to: fresh.target,
                                        reason: "stale-ready-seek")
                                    self.ffmpegAudio.seek(
                                        to: fresh.target)
                                }
                            }
                            return
                        }
                        // Build 103: server-audio failure --
                        // at most ONE fast retry, then
                        // original-file fallback at the
                        // CURRENT clock. Build 102 retried
                        // twice with 1s+2s delays (~7s with
                        // opens) and fell back at the stale
                        // seek target, recognising speech
                        // the picture had already passed.
                        // Deterministic 4xx (auth/not-found)
                        // and non-network open errors fall
                        // back immediately; 5xx and transient
                        // network errors get the one retry.
                        if streamURL != nil {
                            let fresh = self
                                .freshSubtitleAudioTarget(
                                    stale: target,
                                    why: "server-audio-retry")
                            let http = result.httpStatus ?? 0
                            let retryable = attempt < 1
                                && (http >= 500
                                    || result.reason
                                        .hasPrefix("network-"))
                            if retryable {
                                let delay = http >= 500
                                    ? 0.3 : 0.5
                                AppLog.write("player",
                                    "subtitle audio retry decision source=server-audio http=\(http) reason=\(result.reason) attempt=\(attempt) action=retry-fast delayMs=\(Int(delay * 1000)) staleTarget=\(String(format: "%.1f", target)) freshTarget=\(String(format: "%.1f", fresh.target)) targetSource=\(fresh.source) clock=\(String(format: "%.1f", fresh.clock))")
                                DispatchQueue.main.asyncAfter(
                                    deadline: .now() + delay) { [weak self] in
                                    guard let self, audioSession == self.subtitleAudioSession,
                                          !self.fallbackStopped,
                                          audioGen == self.subtitleAudioGeneration else { return }
                                    // Recompute at fire time:
                                    // the picture kept moving.
                                    let atFire = self
                                        .freshSubtitleAudioTarget(
                                            stale: target,
                                            why: "server-audio-retry-fire")
                                    startFFmpeg(attempt + 1,
                                                audioGen,
                                                atFire.target)
                                }
                            } else {
                                streamFellBack = true
                                self.subtitleAudioFallbackCount += 1
                                AppLog.write("player",
                                    "subtitle audio retry decision source=server-audio http=\(http) reason=\(result.reason) attempt=\(attempt) action=fallback-original-file staleTarget=\(String(format: "%.1f", target)) freshTarget=\(String(format: "%.1f", fresh.target)) targetSource=\(fresh.source) clock=\(String(format: "%.1f", fresh.clock))")
                                AppLog.write("player", "subtitle audio server-audio failed, fallback original-file")
                                startFFmpeg(0, audioGen,
                                            fresh.target)
                            }
                            return
                        }
                        // Build 79: transcode/HLS picture must
                        // NEVER take the sout reload below --
                        // reloading index.m3u8 with a sout
                        // duplicate tap killed playback outright
                        // (log 2026-12-25 15:14: playing, then
                        // sout reload, then stopped). Retry the
                        // ORIGINAL file instead (fresh cookies
                        // each time); picture keeps playing
                        // untouched whatever the outcome.
                        if isTranscodePicture
                            || self.audioStreamTemplate != nil {
                            if attempt < 3 {
                                let fresh = self
                                    .freshSubtitleAudioTarget(
                                        stale: target,
                                        why: "original-retry")
                                AppLog.write("player",
                                    "ffmpeg transcode audio retry attempt=\(attempt + 1) http=\(result.httpStatus.map(String.init) ?? "none") reason=\(result.reason) staleTarget=\(String(format: "%.1f", target)) freshTarget=\(String(format: "%.1f", fresh.target)) targetSource=\(fresh.source) picture untouched")
                                DispatchQueue.main.asyncAfter(
                                    deadline: .now()
                                        + [0.5, 1.0, 2.0][attempt]) { [weak self] in
                                    guard let self, audioSession == self.subtitleAudioSession,
                                          !self.fallbackStopped else { return }
                                    Task { @MainActor in
                                        if let audioURL {
                                            let fresh = await Self.cookies(for: audioURL)
                                            if !fresh.isEmpty {
                                                headers["Cookie"] = fresh
                                                    .map { "\($0.name)=\($0.value)" }
                                                    .joined(separator: "; ")
                                                if let host = audioURL.host {
                                                    Self.cookieCache[host] = fresh
                                                }
                                            }
                                        }
                                        guard audioSession == self.subtitleAudioSession,
                                              !self.fallbackStopped,
                                              audioGen == self.subtitleAudioGeneration else { return }
                                        let atFire = self
                                            .freshSubtitleAudioTarget(
                                                stale: target,
                                                why: "original-retry-fire")
                                        startFFmpeg(attempt + 1,
                                                    audioGen,
                                                    atFire.target)
                                    }
                                }
                            } else {
                                AppLog.write("player", "ffmpeg transcode audio unavailable after retries; picture continues without realtime subtitles")
                            }
                            return
                        }
                        // SMB FFmpeg open can lose a race with
                        // thumbnail/loader cancellation: retry
                        // twice (1s/2s) before sout fallback.
                        if self.pendingSMB != nil, attempt < 2 {
                            SMBThumbnails.cancelAll()
                            SMBStreaming.cancelLoaders()
                            AppLog.write("player", "ffmpeg smb open retry attempt=\(attempt + 1) reason=\(result.reason)")
                            DispatchQueue.main.asyncAfter(
                                deadline: .now() + Double(attempt + 1)) { [weak self] in
                                guard let self, audioSession == self.subtitleAudioSession,
                                      !self.fallbackStopped,
                                      audioGen == self.subtitleAudioGeneration,
                                      self.pendingSMB != nil else { return }
                                let atFire = self
                                    .freshSubtitleAudioTarget(
                                        stale: target,
                                        why: "smb-retry-fire")
                                startFFmpeg(attempt + 1,
                                            audioGen,
                                            atFire.target)
                            }
                            return
                        }
                        // FFmpeg could not open: reload once with
                        // the sout tap at the current position so
                        // realtime subtitles still work. Picture
                        // was never held waiting for this decision.
                        guard let fifo = self.makeAudioFIFO(),
                              let soutMedia = makeMedia(
                                soutFIFO: fifo,
                                startTime: max(self.currentTrustedClock(), startAt))
                        else {
                            AppLog.write("player", "vlc audio tap fifo failed; subtitles unavailable in vlc mode")
                            return
                        }
                        self.startAudioTail(path: fifo)
                        // Authorized reload at the current
                        // position (build 42 guard).
                        self.markExpectedSeek(
                            to: max(self.currentTrustedClock(), startAt),
                            grace: 12)
                        self.player.media = soutMedia
                        self.player.rate = self.pendingRate
                        self.player.audio?.isMuted = false
                        self.player.audio?.volume = 100
                        self.loadedAt = Date()
                        if self.pendingPlaying { self.player.play() }
                        AppLog.write("player", "vlc reload with sout tap at t=\(String(format: "%.1f", self.currentTrustedClock()))")
                    }
                }
            }
            // Build 81: seek/mode-change restarts subtitle
            // audio through the same start path (fresh stream
            // at the target, or original file when back on
            // the original tier). Generation bump inside
            // ffmpegAudio.start cancels the old stream.
            self.restartSubtitleAudio = { [weak self] target in
                // Build 102: session guard, not URL -- quality
                // switches change currentURL (HLS/origproxy)
                // and must not stale-drop audio restarts.
                guard let self,
                      audioSession == self.subtitleAudioSession,
                      !self.fallbackStopped else {
                    AppLog.write("player", "subtitle audio restart dropped stale-session")
                    return
                }
                self.latestFFmpegSeekTarget =
                    self.validatedAudioTarget(target, why: "restart")
                self.ffmpegActive = false
                streamFellBack = false // seek/switch retries stream first
                staleReadyRestarts = 0
                startFFmpeg(0, nil, nil)
            }
            // Build 50 gate: do not feed the recognizer
            // until the picture is truly playing. FFmpeg
            // opening ahead of a frozen VLC clock caused
            // clock desync + startup-no-result recovery
            // loops (log 2026-12-24). Paused-intent loads
            // start immediately as before; sync params
            // and recognition logic are untouched.
            if self.audioStreamTemplate != nil {
                // Build 83: server audio stream starts in
                // parallel with picture (buffered by pacing),
                // not after first frame -- remote original
                // first frame took 11.9s and audio then
                // another ~37s (log 2026-12-25).
                AppLog.write("player", "subtitle audio parallel start (server-audio, no picture gate)")
                startFFmpeg(0, nil, nil)
            } else if self.pendingPlaying && self.player.state != .playing {
                let gateGen = self.ffmpegGateGeneration
                let gateStart = Date()
                func waitForPicture() {
                    guard gateGen == self.ffmpegGateGeneration,
                          self.currentURL == url,
                          !self.fallbackStopped else { return }
                    if self.player.state == .playing
                        || !self.userPlaying {
                        AppLog.write("player", "ffmpeg gate open: picture playing after \(String(format: "%.1f", Date().timeIntervalSince(gateStart)))s")
                        RemoteAdaptive.shared.recordFirstFrame(
                            seconds: Date().timeIntervalSince(gateStart))
                        startFFmpeg(0, nil, nil)
                        return
                    }
                    if Date().timeIntervalSince(gateStart) > 20 {
                        AppLog.write("player", "ffmpeg gate timeout 20s: picture still \(Self.stateName(self.player.state)); starting audio anyway")
                        startFFmpeg(0, nil, nil)
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { waitForPicture() }
                }
                AppLog.write("player", "ffmpeg gate: waiting for picture playing before feeding recognizer")
                waitForPicture()
            } else {
                RemoteAdaptive.shared.markFirstFrame()
                startFFmpeg(0, nil, nil)
            }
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

    // MARK: Subtitle PCM FIFO (sout duplicate branch)
    private func makeAudioFIFO() -> String? {
        // Retire the previous FIFO; its reader ends on EOF when
        // the old sout writer closes.
        audioTapGeneration += 1
        if let old = audioFIFOPath { unlink(old) }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanku-vlc-pcm-\(UUID().uuidString).fifo").path
        guard mkfifo(path, 0o600) == 0 else { return nil }
        audioFIFOPath = path
        return path
    }
    private func startAudioTail(path: String) {
        let gen = audioTapGeneration
        let box = subtitleAudioBox
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Opening a FIFO for reading blocks until VLC's sout
            // writer opens it; that is expected and off-main.
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else {
                AppLog.write("player", "vlc audio tap open failed errno=\(errno)")
                return
            }
            AppLog.write("player", "vlc audio tap open (single-engine pcm)")
            var pending = Data()
            var chunk = [UInt8](repeating: 0, count: 16384)
            var total = 0
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n > 0 {
                    // Stale reader (new video / stop bumped the
                    // generation): never emit previous-video PCM
                    // into the current queue.
                    if gen != (self?.audioTapGeneration ?? -1) {
                        AppLog.write("player", "vlc audio tap stale reader dropped gen=\(gen) current=\(self?.audioTapGeneration ?? -1)")
                        break
                    }
                    total += n
                    pending.append(contentsOf: chunk[..<n])
                    // Emit ~0.2s units (6400 bytes @16kHz s16 mono)
                    // so recognition latency stays low.
                    while pending.count >= 6400 {
                        let unit = pending.prefix(6400)
                        pending.removeFirst(6400)
                        box.emitPCM16(Data(unit))
                    }
                } else if n == 0 {
                    break // writer closed (stop / new media / EOF)
                } else if errno != EINTR {
                    break
                }
            }
            if pending.count >= 2 {
                box.emitPCM16(Data(pending.prefix(pending.count - pending.count % 2)))
            }
            close(fd)
            unlink(path)
            AppLog.write("player", "vlc audio tap closed bytes=\(total) gen=\(gen)")
        }
    }

    func stop() {
        firstFrameConfirmed = false
        frameRecoveryCount = 0
        endPictureCover(reason: "stop")
        ffmpegGateGeneration += 1
        ffmpegAudio.stop()
        ffmpegActive = false
        audioTapGeneration += 1
        if let path = audioFIFOPath { unlink(path); audioFIFOPath = nil }
        subtitleAudioBox.clearPending()
        subtitleAudioBox.resetPacing(baseTime: nil)
        seekTarget = nil; seekStage = 0
        lastGoodPosition = nil
        expectedSeekTarget = nil
        expectedSeekIsCorrection = false
        jumpCorrections = []
        stopPiP()
        pipManualCloseSuppressed = false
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

/// VLC drawable base. libVLC adds its video view through
/// addSubview: and reads bounds() (VLCDrawable). This must NOT
/// be a UIView subclass: UIView already has a `bounds`
/// property, and Swift rejects a bounds() method alongside it
/// (the v7.4 build failure). So the drawable is a plain
/// NSObject wrapper holding the host view the video subview
/// is added to.
class VLCBaseDrawable: NSObject, VLCDrawable {
    weak var engine: VLCEngine?
    /// Host view currently on screen; libVLC's video view is
    /// added as its subview. Weak: SwiftUI owns the host.
    weak var hostView: UIView? {
        didSet { attachPendingVideoView() }
    }
    /// Video view libVLC handed us. Retained for the engine's
    /// life and re-attached whenever the host changes (swipe /
    /// SwiftUI rebuild / rotation): dropping the reference
    /// after first attach left the picture in a dead host =
    /// black screen with sound (build 17 fix).
    private var videoView: UIView?
    /// Build 114: each NEW vout view libVLC hands us.
    private(set) var videoViewGeneration = 0

    func addSubview(_ view: UIView) {
        if videoView !== view {
            videoViewGeneration += 1
            AppLog.write("player", "vlc vout view added gen=\(videoViewGeneration) frame=\(Int(view.frame.width))x\(Int(view.frame.height)) hostAttached=\(hostView != nil)")
        }
        videoView = view
        attachPendingVideoView()
    }

    /// Real vout evidence for first-frame judgement:
    /// view exists, sits in the host (or the PiP
    /// window while floating), visible, non-zero.
    func voutEvidence(pipActive: Bool)
        -> (attached: Bool, inWindow: Bool,
            width: Int, height: Int, generation: Int) {
        guard let view = videoView else {
            return (false, false, 0, 0, videoViewGeneration)
        }
        let sized = view.frame.width > 10
            && view.frame.height > 10
        let inHost = hostView != nil
            && view.superview === hostView
        let attached = sized && !view.isHidden
            && view.alpha > 0.01
            && (inHost || (pipActive && view.window != nil))
        return (attached, view.window != nil,
                Int(view.frame.width),
                Int(view.frame.height),
                videoViewGeneration)
    }

    func attachPendingVideoView() {
        // While PiP floats, the system owns the video view:
        // re-adding it to the in-app host (SwiftUI rebuild /
        // bounds() calls) stole it back and PiP went black
        // (user 2026-12-22, video + generation PiP black).
        guard engine?.isPiPActive != true else { return }
        guard let hostView, let view = videoView else { return }
        if view.superview !== hostView {
            hostView.addSubview(view)
        }
        view.frame = hostView.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.isHidden = false
        view.alpha = 1
    }

    func bounds() -> CGRect {
        if engine?.isPiPActive == true { return videoView?.bounds ?? hostView?.bounds ?? .zero }
        // Keep the video view filling the host even when the
        // first attach happened at zero bounds.
        if let hostView, let videoView, videoView.superview === hostView,
           videoView.frame != hostView.bounds {
            videoView.frame = hostView.bounds
        }
        return hostView?.bounds ?? .zero
    }
}

/// Plain drawable while 退后台启动小窗 is OFF and no manual
/// start has armed the session (build 46): no
/// VLCPictureInPictureDrawable conformance, so libVLC never
/// creates an AVPictureInPictureController and the video
/// cannot float automatically.
final class VLCPlainDrawable: VLCBaseDrawable {}

/// PiP-capable drawable (auto-start on, or manually armed):
/// conforming to
/// VLCPictureInPictureDrawable is what makes libVLC create
/// its AVPictureInPictureController (VLCKit 4). It is also
/// the mediaController and forwards the PiP overlay's
/// play/pause/seek to the engine, which keeps the muted
/// AVPlayer subtitle source in sync.
final class VLCPiPDrawable: VLCBaseDrawable,
                            VLCPictureInPictureDrawable,
                            VLCPictureInPictureMediaControlling {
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
        // The video surface itself carries no controls (they are
        // overlaid by the player view); keep it out of the
        // VoiceOver order so the controls stay reachable.
        v.isAccessibilityElement = false
        v.accessibilityElementsHidden = true
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        engine.attachDrawableHost(v)
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        engine.attachDrawableHost(uiView)
        // Re-attach after layout so a zero-bounds first attach
        // cannot leave a black picture.
        DispatchQueue.main.async { engine.attachDrawableHost(uiView) }
    }
}
