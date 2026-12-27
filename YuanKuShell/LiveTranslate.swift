import SwiftUI
import UIKit
import PhotosUI
import Photos
import AVFoundation
import AVKit
import MediaToolbox
import CoreMedia
import VLCKit
import Speech
#if canImport(Translation)
import Translation
#endif

/// One side of the build 34 SMB language probe (ja vs en).
/// Both sides consume the same PCM (TapBox onBuffer + tee);
/// results only score until lock, then the winner's side flips
/// isMain and its results drive updateOriginal like the normal
/// single pipeline. lastEvent is replayed at lock so the
/// opening sentence displays instead of being dropped.
final class ProbeSide {
    let lang: String
    var feed: ((AVAudioPCMBuffer, Double) -> Void)?
    var stop: (() -> Void)?
    var isMain = false
    var finalChars = 0
    var volatileChars = 0
    var finals = 0
    var lastEvent: (raw: String, final: Bool, start: Double, end: Double)?
    var score: Int { finalChars + volatileChars }
    init(lang: String) { self.lang = lang }
}

/// Live on-device speech translation: MTAudioProcessingTap -> SFSpeechRecognizer
/// (on-device when supported) -> Translation framework -> subtitle overlay.
@MainActor
final class LiveTranslateController: ObservableObject {
    @Published var original = ""
    @Published var translated = ""
    @Published var status = ""
    /// Build 40 (user asked): realtime subtitles and subtitle
    /// generation contend for the Neural Engine / translation
    /// service (log 2026-12-23: Medium batch pushed realtime
    /// lag median 0.1s -> 1.7s), so while realtime recognition
    /// is on, generation pauses at chunk/batch boundaries and
    /// resumes when realtime turns off / playback exits.
    /// didSet catches every on/off path (start, stop, language
    /// switch, auth denial, recognizer failure) in one place;
    /// the realtime pipeline itself is untouched.
    @Published var enabled = false {
        didSet {
            if enabled != oldValue {
                PregenManager.shared.setLiveSubtitlesActive(enabled)
            }
        }
    }
    /// True from the moment subtitles are requested until the first
    /// recognised text arrives; drives the 字幕启动中… indicator.
    @Published var isStarting = false
    /// Startup exceeded the timeout with no first subtitle yet.
    @Published var startupTimedOut = false
    /// Specific startup stage/reason shown in the pill instead of a
    /// generic 字幕启动较慢: authorization / model / tap / waiting
    /// for audio / waiting for speech are different problems.
    @Published var startupStage = ""
    @Published var audioReceived = false
    @Published var speechDetected = false
    private var autoRetried = false
    /// Build 81: startup checks that found no PCM yet
    /// (FFmpeg still opening / stream still connecting).
    /// Rechecked instead of one-shot timing out, so the
    /// ready-waiting state still lands when audio arrives.
    private var startupAudioWaits = 0
    /// Auto self-correction: audio energy present but no result
    /// for >12s -> restart analyzer/tap. Unlimited (user: keep
    /// subtitles alive mid-video), but each restart tears down
    /// the tap/audioMix and rebuilds the analyzer, which stutters
    /// playback when it loops (log 2026-12-21 16:54: stream-ended
    /// + startup/stall triggers restarted every ~10s, no result
    /// ever arrived). So the cooldown backs off exponentially
    /// while recoveries keep failing -- 12/24/48s, capped 60s --
    /// and resets as soon as a result arrives: a pipeline that
    /// recovers keeps the fast first retry, a dead one stops
    /// hammering playback.
    private var autoRecoverCount = 0
    /// Recoveries since the last recognised result (drives the
    /// exponential cooldown; autoRecoverCount stays cumulative
    /// for log diagnostics).
    private var consecutiveAutoRecovers = 0
    private var lastAutoRecoverAt = Date.distantPast
    /// At most one cooldown-deferred recovery may be pending;
    /// startup/stall/stream-ended triggers used to each schedule
    /// their own deferred restart for the same dead pipeline.
    private var deferredRecoverTask: Task<Void, Never>?
    private var deferredRecoverGeneration = -1
    private var autoRecoverCooldown: TimeInterval {
        min(12.0 * pow(2.0, Double(min(consecutiveAutoRecovers, 3))), 60.0)
    }
    private var lastResultAt = Date.distantPast
    private var lastEnergyAt = Date.distantPast
    private var startedAt = Date.distantPast
    /// Elapsed no-result time for stall/stream-ended recovery.
    /// Once a result exists it runs from that result; before
    /// the first result it runs from the first PCM buffer, so
    /// picture-gate / audio-connect waiting before any audio
    /// cannot consume the no-result budget (build 81 log
    /// 2026-12-25 16:48: 5.7s gate wait + 8.1s audio was
    /// counted as 15.2s and stall-recovered early). nil while
    /// no audio has arrived: no-result recovery must not fire
    /// yet (startup waiting-for-audio owns that phase).
    private var noResultElapsed: TimeInterval? {
        if lastResultAt != .distantPast {
            return Date().timeIntervalSince(lastResultAt)
        }
        guard let firstAudioAt else { return nil }
        return Date().timeIntervalSince(firstAudioAt)
    }
    private var stallWatchdogTask: Task<Void, Never>?
    private var seekFirstResultWatchdogTask: Task<Void, Never>?
    @Published var audioEnergyDetected = false
    private weak var lastPlayer: AVPlayer?
    /// Single-engine VLC mode (v1.0.4): audio comes from the VLC
    /// engine's own decoded PCM (sout duplicate -> 16kHz mono),
    /// not from a second muted AVPlayer streaming the same file.
    /// The box is owned by VLCEngine and reused across restarts;
    /// prewarm (warmUp) is unchanged.
    private var externalBox: TapBox?
    private var externalMode = false
    /// Recognizer pipeline ready (tap attached, analyzer/recognition
    /// task running) — not waiting for the first sentence. Drives
    /// 字幕就绪再播放 together with translation-session readiness.
    @Published var isReady = false
    @Published var sourceLang = "ja"
    /// Build 34 SMB audio language probe: when set before
    /// start(), ja + en Apple analyzers run in parallel on the
    /// same PCM, scoring recognised text; the winner locks and
    /// continues as the single main pipeline (no restart, so
    /// opening speech is not lost). nil = normal single start
    /// (源库 path unchanged). Consumed by begin().
    var probeGuessLang: String? = nil
    /// Called on the main actor when the probe locks a language.
    var onProbeLocked: ((String) -> Void)? = nil
    @Published var probingLanguage = false
    private var probeSides: [String: ProbeSide] = [:]
    private var probeGuess: String = "ja"
    private var probeStartedAt = Date.distantPast
    private var probeTimeoutTask: Task<Void, Never>?
    /// True when `original` is a complete sentence: recognizer final
    /// result, terminal punctuation, or a ~0.8s pause in speech
    /// (断句). Provisional (volatile/partial) text has this false;
    /// the view translates provisionals throttled and re-translates
    /// the completed sentence immediately, replacing the provisional.
    @Published var originalIsFinal = false
    /// VLC clock (seconds) of the audio the current original
    /// sentence came from, stamped from the analyzer's
    /// audioTimeRange against the VLC-clock-stamped input
    /// buffers (v1.0.6 timing alignment). -1 = unknown.
    @Published var originalAudioEnd: Double = -1
    /// VLC clock (seconds) where the current sentence STARTS
    /// (build 31 sentence-start alignment). Estimated in
    /// updateOriginal from the analyzer range + first-appearance
    /// audio end, capped by a speaking-rate duration estimate so
    /// a cumulative result range cannot pull it too early.
    /// The view displays the translation when the VLC clock
    /// reaches this time (minus ~0.25s), never on recognition
    /// landing -- that was the 1.2-2.3s-early bug in build 30.
    /// -1 = unknown (display immediately).
    @Published var originalAudioStart: Double = -1
    /// Raw analyzer range.start for the current sentence (build 32
    /// logging/calibration). May be the cumulative segment start,
    /// i.e. earlier than this sentence; never used unbounded.
    @Published var originalRawRangeStart: Double = -1
    /// FFmpeg PTS vs VLC audible-clock offset. Both are media
    /// time (VLC cacheMs only buffers, its clock is media time),
    /// so no fixed offset is applied; logged to prove it.
    let timingOffsetSec: Double = 0
    private var sentenceFirstAudioEnd: Double = -1
    private var sentenceFirstChars: Int = 0
    private var prevFinalAudioEnd: Double = -1
    /// Build 101: a cumulative recognizer result can contain
    /// an already-completed sentence before the current tail
    /// ("A. B"); currentSentence alone discarded A, so its
    /// final never displayed (steady final coverage loss).
    /// Earlier completed chunks are emitted here as finals
    /// with estimated timing; the view queues their
    /// translation behind any unconsumed final.
    var onCompletedSentence: ((String, Double, Double, Double) -> Void)? = nil
    private var emittedCompletedTexts: [String] = []
    private var prevRawForChunks: String = ""
    /// Playback clock provider wired by the player view (VLC
    /// single engine): stamps input buffers so recognised text
    /// carries the position of the sound it came from.
    var clockProvider: (() -> Double?)?
    private var firstAudioAt: Date?
    /// Bumped on every original-text change and on finalisation;
    /// stale provisional translations are discarded by revision.
    private(set) var sentenceRevision = 0
    /// Bumped on every start/stop/clear; stale recognition/translation
    /// results from a previous video or seek position are ignored.
    private(set) var generation = 0

    func clearSubtitles() {
        // NOTE: do NOT bump generation here. Clearing the overlay
        // (seek preview, rate change) must not invalidate the live
        // pipeline: the analyzer results loop and tap callbacks are
        // generation-guarded, so bumping here silently killed all
        // further results (analyzer ready + audio flowing +
        // speech=false forever). Generation bumps in start()/stop().
        // A ready/waiting hint must not outlive a clear (seek, rate
        // change, swipe): its hide timer is generation-guarded.
        hintHideTask?.cancel(); hintHideTask = nil
        if startupStage.hasPrefix("字幕已就绪") {
            startupStage = ""; isStarting = false; startupTimedOut = false
        }
        sentenceRevision += 1
        pauseFinalizeTask?.cancel(); pauseFinalizeTask = nil
        originalIsFinal = false
        originalAudioStart = -1
        originalRawRangeStart = -1
        sentenceFirstAudioEnd = -1
        sentenceFirstChars = 0
        original = ""
        translated = ""
    }

    private var startupTimeoutTask: Task<Void, Never>?
    private var hintHideTask: Task<Void, Never>?
    /// Pipeline ready + audio flowing but no speech yet (music /
    /// silence): show 字幕已就绪，等待语音… only briefly, then hide
    /// the capsule instead of leaving it on screen indefinitely.
    /// Recognition keeps running; first speech shows subtitles
    /// normally. Also ends the 字幕启动中… capsule in this case.
    private func noteReadyWaitingForSpeech() {
        // No ready/waiting hint is displayed (user): only actual
        // translated subtitles appear on screen. Pipeline ready +
        // audio flowing + no speech simply ends the startup pill;
        // recognition keeps running and the first translated
        // sentence shows normally.
        guard enabled, isReady, audioReceived, !speechDetected,
              original.isEmpty else { return }
        startupStage = ""
        isStarting = false
        startupTimedOut = false
        hintHideTask?.cancel(); hintHideTask = nil
        AppLog.write("subtitle", "ready, waiting for speech (no hint shown)")
    }
    /// Tap reports audible energy (peak above threshold), throttled
    /// by the box to ~1/s. Distinguishes real audio/speech from
    /// silence so no-result recovery does not fire on quiet scenes.
    func noteAudioEnergy() {
        lastEnergyAt = Date()
        if !audioEnergyDetected {
            audioEnergyDetected = true
            AppLog.write("subtitle", "audio energy detected")
        }
    }
    /// Restart analyzer + tap once when audio is present but no
    /// result arrives for >12s. Drops any prepared analyzer (stale
    /// sessions after pregeneration produced no results) and
    /// rebuilds fresh, matching the v4.5 baseline fast path.
    /// Hint shows briefly, then auto-hides via ready/first-result.
    private func autoRecover(reason: String) {
        guard enabled, externalMode || lastPlayer != nil else { return }
        // Held PCM (pause/background/stall) cannot produce
        // results; restarting the recognizer then only
        // clears cues. Hard errors still recover.
        if externalBox?.isPictureHeld == true,
           !reason.contains("error") {
            AppLog.write("subtitle",
                "auto-recover suppressed picture-held reason=\(reason)")
            return
        }
        let player = lastPlayer
        // Cooldown only: recovery itself is unlimited, but the
        // interval between restarts backs off exponentially while
        // no result arrives (see autoRecoverCooldown), so a dead
        // pipeline cannot restart-loop against playback.
        let cooldown = autoRecoverCooldown
        let sinceRecover = Date().timeIntervalSince(lastAutoRecoverAt)
        guard sinceRecover > cooldown else {
            // v7.2 log: stream-ended right after a recover was
            // suppressed by cooldown and NOTHING retried later --
            // dead pipeline, subtitles gone until manual toggle.
            // Schedule ONE recovery for when the cooldown expires.
            let gen = generation
            if deferredRecoverTask != nil, deferredRecoverGeneration == gen {
                return // already scheduled; watchdog/startup/stream
                       // triggers must not log-spam every poll
            }
            let retryIn = max(cooldown + 0.2 - sinceRecover, 0.2)
            AppLog.write("subtitle", "auto-recover suppressed cooldown reason=\(reason) count=\(autoRecoverCount) consecutive=\(consecutiveAutoRecovers) cooldownSec=\(Int(cooldown)) retryIn=\(String(format: "%.1f", retryIn))s")
            deferredRecoverTask?.cancel()
            deferredRecoverGeneration = gen
            // Hard errors (results/start/legacy) mean the stream
            // is dead: retry unconditionally. No-result triggers
            // must re-validate at fire time -- results may have
            // resumed during the cooldown, and restarting a
            // working pipeline is exactly the stutter to avoid.
            let hardError = reason.contains("error")
            deferredRecoverTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(retryIn * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    self.deferredRecoverTask = nil
                    guard self.enabled, self.generation == gen else { return }
                    if !hardError {
                        let now = Date()
                        // -1 = no audio yet: never revalidate
                        // into a no-result recovery.
                        let sinceResult = self.noResultElapsed ?? -1
                        let energyRecent = now.timeIntervalSince(self.lastEnergyAt) < 6
                        guard sinceResult > 12, energyRecent else {
                            AppLog.write("subtitle", "auto-recover deferred cancelled reason=\(reason) sinceResultSec=\(String(format: "%.1f", sinceResult)) energyRecent=\(energyRecent)")
                            return
                        }
                    }
                    self.autoRecover(reason: reason + "-deferred")
                }
            }
            return
        }
        lastAutoRecoverAt = Date()
        autoRecoverCount += 1
        consecutiveAutoRecovers += 1
        let lang = sourceLang
        AppLog.write("subtitle", "auto-recover reason=\(reason) count=\(autoRecoverCount) consecutive=\(consecutiveAutoRecovers) nextCooldownSec=\(Int(autoRecoverCooldown)) lang=\(lang) ready=\(isReady) audio=\(audioReceived) energy=\(audioEnergyDetected) speech=\(speechDetected) sinceResultMs=\(noResultElapsed.map { Int($0 * 1000) } ?? -1)")
        stop()
        // Keep buffering VLC audio during the restart pause so
        // speech in the gap is replayed, not lost.
        if externalMode { externalBox?.buffering = true }
        discardPreparedAnalyzers()
        sourceLang = lang
        // Brief pause so the old analyzer cancel finishes before
        // the fresh session starts on the same language model.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            await MainActor.run {
                guard let self, !self.enabled else { return }
                self.start(player: player,
                           externalBox: self.externalMode ? self.externalBox : nil,
                           autoRecoverRestart: true)
                self.startupStage = "字幕自动恢复中…"
            }
        }
    }
    /// Build 112 seek first-result watchdog (real log
    /// 2026-12-27 10:33: rapid double seek while paused,
    /// analyzer restarted at 20.5 but first result took
    /// 10.4s / recovery 11.9s; startup 20s speech grace
    /// and the 12s stall watchdog both stood down).
    /// After a seek restart, 4.5s of ACTIVE time (audio
    /// received, energy recent, picture not held) with
    /// no result at all means the fresh analyzer session
    /// is not producing -- recover once (autoRecover
    /// cooldown/backoff still paces repeats; the recovery
    /// restart does not re-arm this watchdog, so a truly
    /// speechless stretch cannot loop). Paused/held time
    /// does not count: seek-while-paused then play gets
    /// its full budget from resume. Wall cap 25s.
    private func armSeekFirstResultWatchdog() {
        seekFirstResultWatchdogTask?.cancel()
        let gen = generation
        AppLog.write("subtitle",
            "seek first-result watchdog armed gen=\(gen) budgetActiveSec=4.5")
        seekFirstResultWatchdogTask = Task { [weak self] in
            var activeSec = 0.0
            var wallSec = 0.0
            while !Task.isCancelled, wallSec < 25 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                wallSec += 0.5
                // Snapshot on the main actor; mutate the
                // counters here so no captured var crosses
                // into concurrently-executing code.
                let snap = await MainActor.run {
                    () -> (done: Bool, countActive: Bool,
                           ready: Bool, audio: Bool) in
                    guard let self, self.enabled,
                          self.generation == gen,
                          !self.probingLanguage else {
                        return (true, false, false, false)
                    }
                    if self.speechDetected
                        || self.lastResultAt != .distantPast {
                        return (true, false, self.isReady,
                                self.audioReceived)
                    }
                    let energyRecent = Date()
                        .timeIntervalSince(self.lastEnergyAt) < 6
                    let held = self.externalBox?
                        .isPictureHeld == true
                    return (false,
                            self.audioReceived && energyRecent
                                && !held,
                            self.isReady, self.audioReceived)
                }
                if snap.done { return }
                if snap.countActive { activeSec += 0.5 }
                // Ready analyzer + 4.5s active silence
                // from the recognizer = dead session.
                // Not-ready past 9s active = stuck
                // prepare; recover either way.
                let fire = (snap.ready && activeSec >= 4.5)
                    || activeSec >= 9
                if fire {
                    await MainActor.run {
                        guard let self, self.enabled,
                              self.generation == gen,
                              !self.speechDetected,
                              self.lastResultAt == .distantPast
                        else { return }
                        AppLog.write("subtitle",
                            "seek first-result watchdog fire gen=\(gen) activeSec=\(String(format: "%.1f", activeSec)) ready=\(snap.ready) audio=\(snap.audio)")
                        self.autoRecover(
                            reason: "seek-first-result-timeout")
                    }
                    return
                }
            }
        }
    }
    /// Mid-stream stall watchdog: energy flowing but no result
    /// for >12s (initial startup is also covered by the 8s check,
    /// but its recovery is cooldown-paced like this one).
    private func armStallWatchdog() {
        stallWatchdogTask?.cancel()
        let gen = generation
        stallWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                let shouldRecover = await MainActor.run { () -> Bool in
                    guard let self, self.enabled, self.generation == gen,
                          self.isReady, !self.probingLanguage,
                          self.audioEnergyDetected else { return false }
                    let now = Date()
                    let energyRecent = now.timeIntervalSince(self.lastEnergyAt) < 6
                    guard let sinceResult = self.noResultElapsed else { return false }
                    // Build 82: before the first result, energy
                    // without detected speech gets the startup
                    // ~20s grace (quiet intro), so the 12s stall
                    // watchdog must not pre-empt it.
                    if self.lastResultAt == .distantPast,
                       !self.speechDetected, sinceResult < 20 {
                        return false
                    }
                    return energyRecent && sinceResult > 12
                }
                if shouldRecover {
                    await MainActor.run { self?.autoRecover(reason: "stall-no-result") }
                    // Keep watching: if that recovery was cooldown-
                    // suppressed, a later pass must still fire.
                    continue
                }
            }
        }
    }
    /// Show the waiting indicator immediately and arm the timeout that
    /// swaps it for a retry hint if no subtitle arrives in time.
    private func beginStartupWait() {
        isStarting = true
        startupTimedOut = false
        hintHideTask?.cancel(); hintHideTask = nil
        startupTimeoutTask?.cancel()
        let gen = generation
        startupTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            // Timing alignment (v1.0.6): the no-result deadline
            // runs from the FIRST AUDIO buffer, not from start().
            // VLC's opening cache delayed first PCM ~4s in the
            // 22:27 log, so 8s-from-start fired auto-recover after
            // only ~4s of audio, replayed stale buffered speech
            // and put subtitles ~8s behind the sound. Wait until
            // 8s of actual audio has flowed (cap +8s extra).
            for _ in 0..<16 {
                let waitMore = await MainActor.run { () -> Bool in
                    guard let self, self.enabled, self.generation == gen,
                          self.original.isEmpty else { return false }
                    guard let first = self.firstAudioAt else { return true }
                    return Date().timeIntervalSince(first) < 8
                }
                if !waitMore { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
            }
            await MainActor.run {
                guard let self, self.enabled, self.generation == gen,
                      self.original.isEmpty else { return }
                // Probe suppresses display until lock; original
                // staying empty is expected, not a stuck pipeline.
                if self.probingLanguage { return }
                AppLog.write("subtitle", "startup check ready=\(self.isReady) audio=\(self.audioReceived) speech=\(self.speechDetected) stage=\(self.startupStage)")
                if self.isReady && self.audioReceived && !self.speechDetected {
                    if self.audioEnergyDetected {
                        // Build 82 (Scott 2026-12-25 17:05 log):
                        // energy without detected speech may just
                        // be a quiet/music intro (13s before the
                        // first speech), not a stuck pipeline.
                        // Wait until ~20s of actual audio before
                        // judging; speech-detected-but-no-result
                        // keeps the fast ~8s recovery below.
                        let elapsed = self.noResultElapsed ?? 0
                        if elapsed < 20 {
                            AppLog.write("subtitle", "startup waiting for speech elapsedSec=\(String(format: "%.1f", elapsed))")
                            let gen2 = self.generation
                            let remain = 20 - elapsed
                            Task { [weak self] in
                                try? await Task.sleep(nanoseconds: UInt64(remain * 1_000_000_000))
                                await MainActor.run {
                                    guard let self, self.enabled,
                                          self.generation == gen2,
                                          self.original.isEmpty,
                                          !self.probingLanguage,
                                          self.isReady, self.audioReceived,
                                          !self.speechDetected,
                                          self.audioEnergyDetected
                                    else { return }
                                    self.autoRecover(reason: "startup-no-result")
                                }
                            }
                            return
                        }
                        // ~20s of audio energy, still no speech
                        // or result: pipeline is stuck (seen
                        // after pregeneration / stale prepared
                        // analyzer). Restart (unlimited,
                        // exponential-cooldown-paced).
                        self.autoRecover(reason: "startup-no-result")
                        return
                    }
                    // No speech energy yet (music/silence): not
                    // a failure.
                    // Show the ready hint ~3s, then auto-hide.
                    self.noteReadyWaitingForSpeech()
                    return
                }
                if !self.audioReceived {
                    // Build 81: no PCM yet is the FFmpeg
                    // open / audio-stream connect still in
                    // flight (71s on a remote AVI, log
                    // 2026-12-25 15:54), NOT a dead
                    // recognizer -- restarting the analyzer
                    // cannot fix it and the one-shot check
                    // then never re-ran, so subtitles stayed
                    // absent with no recovery. Wait and
                    // recheck (10s x 9) until PCM lands;
                    // energy/result flow then proceeds as
                    // build 33. Only after ~90s with still
                    // no audio fall through to the retry
                    // hint below.
                    self.startupAudioWaits += 1
                    AppLog.write("subtitle", "startup waiting for audio wait=\(self.startupAudioWaits) energy=\(self.audioEnergyDetected)")
                    if self.startupAudioWaits <= 9 {
                        self.startupStage = "等待字幕音频…"
                        let gen2 = self.generation
                        Task { [weak self] in
                            try? await Task.sleep(nanoseconds: 10_000_000_000)
                            await MainActor.run {
                                guard let self, self.enabled,
                                      self.generation == gen2,
                                      self.original.isEmpty
                                else { return }
                                self.beginStartupWait()
                            }
                        }
                        return
                    }
                    self.startupStage = "未收到音频（视频未播放或音轨未接入）"
                } else if !self.isReady {
                    self.startupStage = self.startupStage.isEmpty
                        ? "识别管线未就绪" : self.startupStage
                }
                // Auto-retry once before asking the user to tap.
                if !self.autoRetried, let player = self.lastPlayer {
                    self.autoRetried = true
                    self.startupStage = "字幕启动异常，自动重试中…"
                    let lang = self.sourceLang
                    self.stop()
                    self.sourceLang = lang
                    self.start(player: player)
                    return
                }
                self.isStarting = false
                self.startupTimedOut = true
            }
        }
    }
    /// First recognised text: waiting indicator disappears at once.
    private func noteFirstSubtitle() {
        lastResultAt = Date()
        // Pipeline is producing results again: forget the failure
        // streak so a later stall gets the fast first retry, and
        // drop any cooldown-deferred restart -- firing it now
        // would tear down a working pipeline.
        consecutiveAutoRecovers = 0
        if deferredRecoverTask != nil {
            deferredRecoverTask?.cancel(); deferredRecoverTask = nil
            AppLog.write("subtitle", "auto-recover deferred cancelled by result")
        }
        if !speechDetected {
            let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
            AppLog.write("subtitle", "first result chars=\(original.count) latencyMs=\(ms) gen=\(generation)")
        }
        speechDetected = true
        autoRetried = false
        hintHideTask?.cancel(); hintHideTask = nil
        startupStage = ""
        if isStarting || startupTimedOut {
            isStarting = false
            startupTimedOut = false
            startupTimeoutTask?.cancel(); startupTimeoutTask = nil
        }
    }

    /// Sentence segmentation (断句): returns only the current
    /// sentence — never accumulated history — plus whether it is
    /// complete. A terminal punctuation mark at the end completes
    /// the sentence; text after the last terminal mark is the next
    /// (still provisional) sentence. "." between digits (3.5) is
    /// not a sentence end. Capped so the overlay stays
    /// subtitle-sized (complete sentences get a little more room).
    static func currentSentence(_ raw: String) -> (text: String, isComplete: Bool) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ("", false) }
        let separators: Set<Character> = ["。", "！", "？", ".", "!", "?", "…", "\n"]
        func isTerminal(_ idx: String.Index) -> Bool {
            let ch = text[idx]
            guard separators.contains(ch) else { return false }
            if ch == "." {
                let prev: Character = idx > text.startIndex ? text[text.index(before: idx)] : " "
                let nextIdx = text.index(after: idx)
                let next: Character = nextIdx < text.endIndex ? text[nextIdx] : " "
                if prev.isNumber && next.isNumber { return false }
            }
            return true
        }
        let terminals = text.indices.filter(isTerminal)
        guard let last = terminals.last else {
            return (cap(text, 64), false)
        }
        if last == text.index(before: text.endIndex) {
            // Ends with terminal punctuation: the last complete
            // sentence (from the previous terminal mark, if any).
            let start = terminals.count > 1
                ? text.index(after: terminals[terminals.count - 2]) : text.startIndex
            let sentence = String(text[start...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (cap(sentence, 96), true)
        }
        // New sentence already started after the last terminal mark.
        let tail = String(text[text.index(after: last)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cap(tail, 64), false)
    }
    private static func cap(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.suffix(limit)) : text
    }
    /// All sentence chunks in a cumulative result, in order.
    /// Every chunk except the last ends with terminal
    /// punctuation by construction. Same terminal rules as
    /// currentSentence ("." between digits is not terminal).
    static func splitSentences(_ raw: String) -> [String] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let separators: Set<Character> = ["。", "！", "？", ".", "!", "?", "…", "\n"]
        var chunks: [String] = []
        var chunkStart = text.startIndex
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            var terminal = separators.contains(ch)
            if terminal, ch == "." {
                let prev: Character = idx > text.startIndex
                    ? text[text.index(before: idx)] : " "
                let nextIdx = text.index(after: idx)
                let next: Character = nextIdx < text.endIndex
                    ? text[nextIdx] : " "
                if prev.isNumber && next.isNumber { terminal = false }
            }
            if terminal {
                let chunk = String(text[chunkStart...idx])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !chunk.isEmpty { chunks.append(cap(chunk, 96)) }
                chunkStart = text.index(after: idx)
            }
            idx = text.index(after: idx)
        }
        if chunkStart < text.endIndex {
            let tail = String(text[chunkStart...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { chunks.append(cap(tail, 96)) }
        }
        return chunks
    }
    /// Last sentence chunk only (translation output side).
    static func latestUtterance(_ raw: String) -> String {
        currentSentence(raw).text
    }

    private var pauseFinalizeTask: Task<Void, Never>?
    /// Single entry point for recognised text from both pipelines.
    /// Volatile/partial updates replace the provisional sentence;
    /// a recognizer-final result or terminal punctuation completes
    /// it; otherwise a ~0.8s pause with no new speech finalises it
    /// as a sentence (pause-based 断句 for languages/results that
    /// rarely emit punctuation). The overlay only ever holds the
    /// latest sentence — nothing accumulates.
    func updateOriginal(raw: String, recognizerFinal: Bool,
                        audioStart: Double = -1, audioEnd: Double = -1) {
        let (text, punctuated) = Self.currentSentence(raw)
        // Build 111: empty recognizer result must not
        // pollute originalAudioEnd (gate duration) or
        // count as speech (EN seek first result empty).
        guard !text.isEmpty else { return }
        if audioEnd >= 0 { originalAudioEnd = audioEnd }
        let complete = recognizerFinal || punctuated
        // Sentence-start estimate (build 33 recalibration).
        // Build 32 log (13:59 segment): 38 cues, lagSec
        // 0.5-5.8, displayVlc ~= sentenceEnd. Two causes:
        // (a) provisional updates of one sentence queued
        // serially in the view (fixed there: in-place), and
        // (b) estimatedStart drifted LATER on every update
        // (46.5 -> 48.0 -> 49.5) because a recognizer text
        // revision that is not a strict prefix was treated
        // as a new sentence and re-stamped from the grown
        // audioEnd. Same-sentence identity therefore uses
        // common-prefix relatedness (not only strict prefix)
        // plus extension-after-pause-final, and a same
        // sentence's start only ever moves EARLIER.
        //
        // Estimate: start = audioEnd - chars/rate - trail.
        // ja/zh/ko ~4.5 chars/s (build 32/33 calibration,
        // unchanged). Build 101: other languages 9 -> 15
        // chars/s. Build-100 fixture evidence: English
        // sentences of ~38-43 chars span ~2.2-2.4s
        // (~17 chars/s); rate 9 doubled estDur, stamped
        // starts ~1.4-1.8s early, provisionals displayed
        // well before speech onset, and self-test identity
        // shifted to the previous cue, masking the error.
        // 15 chars/s is ordinary English dialogue pace
        // (~150wpm incl. spaces), below the fixture's TTS
        // rate, so real dialogue is not stamped late.
        // trail is the analyzer-end overshoot past the
        // voice: recognizer-final/punctuated ends are near
        // the voice end (pause-finalise keeps the
        // provisional estimate, it does not re-stamp), so
        // final trail 1.0 -> 0.5, provisional 0.4 -> 0.15.
        // rawRangeStart is the CUMULATIVE segment start
        // (35.6/46.5 unchanged across many sentences in the
        // log): it is NOT the sentence start and is used
        // only as a lower bound when the segment is short
        // enough to plausibly be this sentence; otherwise
        // ignored. prevFinalAudioEnd is likewise only a
        // lower bound. First-appearance (chars, audioEnd)
        // gives an independent candidate; take the earliest
        // candidate that respects the lower bounds.
        let charsRate = ["ja", "zh", "yue", "ko"].contains(sourceLang)
            ? 4.5 : 15.0
        func estimatedStart(chars: Int, end: Double,
                            isFinal: Bool) -> Double {
            let estDur = min(8.5, max(0.35, Double(chars) / charsRate))
            var start = end - estDur - (isFinal ? 0.5 : 0.15)
            if audioStart >= 0, audioStart < end,
               end - audioStart <= estDur + 2.0 {
                start = max(start, audioStart) // lower bound only
            }
            // Build 95 (C log): first segment after a seek /
            // tier-switch audio restart has no previous
            // final, and its raw range start is the actual
            // speech onset (25.8s), while chars/rate stamped
            // 29.3-30.4s and display landed >5s late. Trust
            // raw start for that bounded first segment only;
            // continuous cumulative segments keep build-33
            // lower-bound behaviour. Build 101 bound: only
            // trust raw for a genuinely long first sentence
            // (estDur >= 2s). A short first sentence after
            // head silence has raw = feed/seek anchor, not
            // onset; trusting it stamped build-100's first
            // cue 1.8s early and it displayed before onset.
            if prevFinalAudioEnd < 0, audioStart >= 0,
               end - audioStart <= estDur + 2.0, estDur >= 2.0 {
                start = min(start, audioStart + 0.5)
            }
            if prevFinalAudioEnd >= 0, prevFinalAudioEnd <= end,
               end - prevFinalAudioEnd <= estDur + 2.5 {
                start = max(start, prevFinalAudioEnd)
            }
            // Build 102: non-CJK steady estimates ran early
            // (build-101 steady median -0.23, min -0.62 vs
            // expected onset; identity shifted to the
            // previous cue, hurting coverage attribution).
            // With a previous final as anchor (steady state,
            // not first-after-seek), shift +0.65 after the
            // lower-bound clamps; prevFinal+0.35 floor keeps
            // it after the previous sentence. CJK/ja rate,
            // trail and pacing lead unchanged.
            let isCJK = ["ja", "zh", "yue", "ko"]
                .contains(sourceLang)
            if !isCJK, prevFinalAudioEnd >= 0 {
                start = max(start + 0.10,
                            prevFinalAudioEnd + 0.35)
            }
            return max(0, min(start, end - 0.3))
        }
        // Build 101 cumulative split: emit completed chunks
        // before the current tail as finals (once each per
        // cumulative segment), timed backwards from audioEnd
        // by chars/rate. Without this a merged result
        // ("A. B") silently dropped A's final.
        let chunks = Self.splitSentences(raw)
        let rawTrimmed = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !prevRawForChunks.isEmpty,
           !rawTrimmed.hasPrefix(prevRawForChunks),
           !prevRawForChunks.hasPrefix(rawTrimmed) {
            emittedCompletedTexts = []
        }
        prevRawForChunks = rawTrimmed
        if chunks.count > 1, audioEnd >= 0 {
            for i in 0..<(chunks.count - 1) {
                let chunk = chunks[i]
                // Build 102: dedupe by text+end-bucket, not
                // text alone -- a repeated identical sentence
                // later in the video was suppressed forever,
                // a real final-coverage loss.
                let laterDur0 = (i + 1..<chunks.count).reduce(0.0) {
                    $0 + Double(chunks[$1].count) / charsRate + 0.3
                }
                let dedupeKey = chunk + "|"
                    + String(Int((audioEnd - laterDur0) / 2))
                guard chunk.count >= 3,
                      !emittedCompletedTexts.contains(dedupeKey)
                else { continue }
                emittedCompletedTexts.append(dedupeKey)
                if emittedCompletedTexts.count > 8 {
                    emittedCompletedTexts.removeFirst(
                        emittedCompletedTexts.count - 8)
                }
                var laterDur = 0.0
                for j in (i + 1)..<chunks.count {
                    laterDur += Double(chunks[j].count) / charsRate
                        + 0.3
                }
                let chunkEnd = audioEnd - laterDur
                // Build 110: same non-CJK +0.10 steady offset
                // as estimatedStart, capped before chunkEnd.
                let chunkOffset = ["ja", "zh", "yue", "ko"]
                    .contains(sourceLang) ? 0.0 : 0.10
                let chunkStart = max(0, min(
                    chunkEnd - Double(chunk.count) / charsRate
                        - 0.3 + chunkOffset,
                    chunkEnd - 0.3))
                AppLog.write("subtitle",
                    "completed sentence emitted chars=\(chunk.count) start=\(String(format: "%.1f", chunkStart)) end=\(String(format: "%.1f", chunkEnd)) cumulativeSplit=true")
                onCompletedSentence?(chunk, chunkStart, chunkEnd,
                                     audioStart)
            }
        }
        let commonPrefix = zip(text, original)
            .prefix(while: { $0 == $1 }).count
        let prefixRelated = !original.isEmpty
            && (text.hasPrefix(original) || original.hasPrefix(text))
        let related = prefixRelated
            || (commonPrefix >= 3
                && commonPrefix * 2 >= min(text.count, original.count))
        let sameSentence = !original.isEmpty && related
            && (!originalIsFinal
                || (prefixRelated && text.count > original.count
                    && (audioEnd < 0 || prevFinalAudioEnd < 0
                        || audioEnd - prevFinalAudioEnd < 3.0)))
        if !sameSentence {
            sentenceFirstAudioEnd = audioEnd
            sentenceFirstChars = text.count
            originalRawRangeStart = audioStart
            originalAudioStart = audioEnd >= 0
                ? estimatedStart(chars: text.count, end: audioEnd,
                                 isFinal: complete) + timingOffsetSec
                : -1
        } else {
            if audioStart >= 0 { originalRawRangeStart = audioStart }
            if audioEnd >= 0 {
                var candidate = estimatedStart(
                    chars: text.count, end: audioEnd, isFinal: complete)
                if sentenceFirstAudioEnd >= 0, sentenceFirstChars > 0 {
                    candidate = min(candidate, estimatedStart(
                        chars: sentenceFirstChars,
                        end: sentenceFirstAudioEnd, isFinal: false))
                }
                // Same sentence: refine earlier only, never
                // drift later as audioEnd grows (build 32 bug).
                originalAudioStart = originalAudioStart >= 0
                    ? min(originalAudioStart, candidate)
                    : candidate
                // Build 111 (real JA log): CJK recognizers
                // often emit one unpunctuated cumulative
                // result for 10s+ (chars 10 -> 43, estimated
                // start stuck at 23.1, lag 0.6 -> 6.9). That
                // is several clauses, not one sentence: once
                // the tail has grown >=8 chars past the
                // anchor and spans >4s, re-anchor the start
                // to the recent tail so in-place updates do
                // not keep displaying against the old start.
                // Non-CJK steady behaviour is unchanged.
                let isCJK111 = ["ja", "zh", "yue", "ko"]
                    .contains(sourceLang)
                if isCJK111, originalAudioStart >= 0,
                   audioEnd - originalAudioStart > 4.0,
                   text.count - sentenceFirstChars >= 8 {
                    let tailChars = min(18, max(8,
                        text.count - sentenceFirstChars))
                    let reanchored = max(originalAudioStart,
                        audioEnd - Double(tailChars) / charsRate
                            - 0.15)
                    if reanchored > originalAudioStart + 0.5 {
                        AppLog.write("subtitle",
                            "cjk cumulative reanchor chars=\(text.count) start=\(String(format: "%.1f", originalAudioStart))->\(String(format: "%.1f", reanchored)) audioEnd=\(String(format: "%.1f", audioEnd))")
                        originalAudioStart = reanchored
                        sentenceFirstChars = text.count
                        sentenceFirstAudioEnd = audioEnd
                    }
                }
            }
        }
        // Same text re-reported as volatile after pause-finalising:
        // keep it final, do not flip back to provisional.
        if text == original && originalIsFinal && !complete { return }
        noteFirstSubtitle()
        // Repeated identical volatile text must not bump the
        // revision, or the in-flight provisional translation of
        // that same text would be discarded as stale.
        let changed = text != original || complete != originalIsFinal
        // Set final flag before text so onChange(of: original)
        // already sees the correct provisional/final state.
        originalIsFinal = complete
        if text != original { original = text }
        if changed { sentenceRevision += 1 }
        if complete, audioEnd >= 0 { prevFinalAudioEnd = audioEnd }
        pauseFinalizeTask?.cancel(); pauseFinalizeTask = nil
        scheduleSilenceClear(after: 2.5)
        if !complete {
            let gen = generation
            let shown = text
            pauseFinalizeTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.enabled, self.generation == gen,
                          self.original == shown, !self.originalIsFinal else { return }
                    self.originalIsFinal = true
                    self.sentenceRevision += 1
                    self.scheduleSilenceClear(after: 2.5)
                }
            }
        }
    }

    /// Clear the overlay after ~2.5s without new speech.
    private func scheduleSilenceClear(after seconds: Double = 2.5) {
        // Build 31: a sentence recognised ahead of playback is
        // displayed at its sentence start, which may be after
        // the plain 2.5s silence window; do not clear it before
        // it has had its display time.
        var seconds = seconds
        if originalAudioStart >= 0, let clock = clockProvider?(),
           originalAudioStart > clock {
            seconds = min(8, originalAudioStart - clock + 2.5)
        }
        clearTask?.cancel()
        let gen = generation
        let shown = original
        clearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.generation == gen, self.original == shown else { return }
                self.originalIsFinal = false
                self.original = ""
                self.translated = ""
            }
        }
    }

    nonisolated static func localeId(for lang: String) -> String {
        switch lang {
        case "ja": return "ja_JP"
        case "ko": return "ko_KR"
        case "zh": return "zh_CN"
        case "yue": return "zh_HK"
        case "fr": return "fr_FR"
        case "de": return "de_DE"
        case "es": return "es_ES"
        case "it": return "it_IT"
        case "pt": return "pt_BR"
        case "ru": return "ru_RU"
        default: return "en_US"
        }
    }

    /// Legacy recognizers cached per language (old-iOS fallback path).
    private var legacyRecognizers: [String: SFSpeechRecognizer] = [:]
    /// Prepared iOS 26 analyzer sessions cached per language, built by
    /// prewarm() before playback so start() skips locale lookup, asset
    /// checks and prepareToAnalyze on the hot path. Stored as Any
    /// because the wrapper type is iOS 26-only.
    private var preparedAnalyzers: [String: Any] = [:]
    private var prewarmingLangs: Set<String> = []
    /// Code 16 (recognizer limit) backoff: after a prewarm/prepare
    /// hits the limit, do not claim another slot for a while --
    /// repeated immediate retries kept the limit saturated and
    /// subtitles never recovered (log 2026-12-21 14:32).
    private var recognizerBackoffUntil = Date.distantPast
    /// When the last analyzer was stopped; a fresh one started
    /// immediately can hit SFSpeechErrorDomain 16 (maximum
    /// recognizers) while the old cancel is still in flight.
    private var lastAnalyzerStopAt = Date.distantPast
    /// Discard prepared analyzers WITH cancel: dropping them from
    /// the dictionary alone leaked recognizer slots until every
    /// start failed with code 16 and subtitles died (v6.2 log).
    private func discardPreparedAnalyzers(except keep: String? = nil) {
        for (lang, value) in preparedAnalyzers where lang != keep {
            preparedAnalyzers.removeValue(forKey: lang)
            if #available(iOS 26, *), let prepared = value as? PreparedAnalyzer {
                Task { await prepared.analyzer.cancelAndFinishNow() }
            }
        }
    }

    /// Pre-warm recognition for a language (model load + analyzer
    /// prepare) so enabling translation / swiping to the next video
    /// starts without cold delay. Safe to call repeatedly.
    func warmUp(lang: String? = nil) {
         let target = lang ?? sourceLang
        // Already running this language: prewarming another
        // analyzer for it only burns a recognizer slot (running +
        // same-lang prepared + next-lang prepared hit the system
        // maximum and killed subtitles, v6.2 log code 16).
        // Any prewarm while running burns a second recognizer
        // slot (running + prepared + still-cancelling = code 16).
        if enabled { return }
        if Date() < recognizerBackoffUntil {
            AppLog.write("subtitle", "prewarm skipped code16 backoff lang=\(target)")
            return
        }
        if legacyRecognizers[target] == nil {
            let rec = SFSpeechRecognizer(locale: Locale(identifier: Self.localeId(for: target)))
            _ = rec?.supportsOnDeviceRecognition
            legacyRecognizers[target] = rec
            if target == sourceLang { recognizer = rec }
        }
        if #available(iOS 26, *), SpeechTranscriber.isAvailable {
            prewarmAnalyzer(lang: target)
        }
    }

    @available(iOS 26, *)
    private func prewarmAnalyzer(lang: String) {
        if let existing = preparedAnalyzers[lang] as? PreparedAnalyzer,
           Date().timeIntervalSince(existing.createdAt) > 60 {
            preparedAnalyzers.removeValue(forKey: lang)
            Task { await existing.analyzer.cancelAndFinishNow() }
        }
        // Keep at most one prepared analyzer (the next video's);
        // each one holds a recognizer slot.
        discardPreparedAnalyzers(except: lang)
        guard preparedAnalyzers[lang] == nil, !prewarmingLangs.contains(lang) else { return }
        prewarmingLangs.insert(lang)
        Task { [weak self] in
            defer { Task { @MainActor in self?.prewarmingLangs.remove(lang) } }
            guard let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale(identifier: Self.localeId(for: lang))) else { return }
            // Reserve off the hot path so the model is not evicted;
            // never block subtitle startup on it.
            _ = try? await AssetInventory.reserve(locale: locale)
            let transcriber = SpeechTranscriber(
                locale: locale, transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            if let format {
                do { try await analyzer.prepareToAnalyze(in: format) }
                catch {
                    // e.g. code 16 recognizer limit: never cache a
                    // broken prepared analyzer for start() to trip on.
                    let ns = error as NSError
                    AppLog.write("subtitle", "prewarm prepare error domain=\(ns.domain) code=\(ns.code) lang=\(lang)")
                    if ns.code == 16 {
                        await MainActor.run {
                            self?.recognizerBackoffUntil = Date().addingTimeInterval(10)
                            self?.discardPreparedAnalyzers()
                        }
                    }
                    await analyzer.cancelAndFinishNow()
                    return
                }
            }
            await MainActor.run {
                guard let self else {
                    Task { await analyzer.cancelAndFinishNow() }
                    return
                }
                if self.preparedAnalyzers[lang] == nil, !self.enabled {
                    self.preparedAnalyzers[lang] = PreparedAnalyzer(
                        locale: locale, transcriber: transcriber,
                        analyzer: analyzer, format: format)
                } else {
                    // Duplicate / playback already running: cancel
                    // instead of leaking the recognizer slot.
                    Task { await analyzer.cancelAndFinishNow() }
                }
            }
        }
    }

    private var clearTask: Task<Void, Never>?
    private var analyzerStop: (() -> Void)?
    private var tapStorage: TapBox?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
 
    /// Single-recognizer clean (user 2026-12-21): cancel the
    /// active task, end its audio request, release the old
    /// analyzer stream and drop buffered tap audio, so exactly
    /// one recognizer ever holds a system slot. Prepared
    /// analyzers for other languages are discarded (cancelled);
    /// a same-language prepared analyzer may be reused.
    func cleanRecognizer(reason: String, keepPreparedLang: String? = nil) {
        AppLog.write("subtitle", "clean recognizer reason=\(reason) lang=\(sourceLang) keepPrepared=\(keepPreparedLang ?? "none")")
        recognitionTask?.cancel(); recognitionTask = nil
        recognitionRequest?.endAudio(); recognitionRequest = nil
        if analyzerStop != nil { lastAnalyzerStopAt = Date() }
        analyzerStop?(); analyzerStop = nil
        tapStorage?.clearPending(); tapStorage = nil
        lastPlayer?.currentItem?.audioMix = nil
        discardPreparedAnalyzers(except: keepPreparedLang)
        // Legacy recognizer objects are reused (single instance
        // per language) but never with a live task attached.
        recognizer = keepPreparedLang.flatMap { legacyRecognizers[$0] }
    }

    /// Full pipeline reset on exiting playback / switching
    /// language: nothing recognizer-shaped survives into the
    /// next video or language (prepared analyzers included).
    func resetPipeline(reason: String) {
        AppLog.write("subtitle", "reset pipeline reason=\(reason) lang=\(sourceLang)")
        stop()
        cleanRecognizer(reason: reason)
        legacyRecognizers.removeAll()
        recognizer = nil
        lastPlayer = nil
        externalMode = false
        externalBox = nil
        autoRecoverCount = 0
        consecutiveAutoRecovers = 0
        lastAutoRecoverAt = .distantPast
    }

    func start(player: AVPlayer?, externalBox: TapBox? = nil,
               autoRecoverRestart: Bool = false,
               seekRestart: Bool = false) {
        if let externalBox {
            self.externalBox = externalBox
            externalMode = true
            externalBox.onPictureHeldReleased = { [weak self] duration in
                Task { @MainActor in
                    guard let self else { return }
                    // Pause/background/stall held PCM: that
                    // wall time produced no recognizer input
                    // and must not consume no-result budget.
                    let now = Date()
                    if self.lastResultAt != .distantPast {
                        self.lastResultAt = min(
                            now,
                            self.lastResultAt
                                .addingTimeInterval(duration))
                    }
                    if let first = self.firstAudioAt {
                        self.firstAudioAt = min(
                            now,
                            first.addingTimeInterval(duration))
                    }
                    if self.lastEnergyAt != .distantPast {
                        self.lastEnergyAt = min(
                            now,
                            self.lastEnergyAt
                                .addingTimeInterval(duration))
                    }
                    AppLog.write("subtitle",
                        "auto-recover clock shifted heldSec=\(String(format: "%.1f", duration))")
                }
            }
            // Buffer from now: analyzer preparation must not lose
            // opening speech (same ~12s opening buffer as the tap).
            externalBox.buffering = true
        }
        guard !enabled else { return }
        generation += 1
        if !autoRecoverRestart { autoRecoverCount = 0; consecutiveAutoRecovers = 0; lastAutoRecoverAt = .distantPast; autoRetried = false; startupAudioWaits = 0 }
        startedAt = Date()
        firstAudioAt = nil
        originalAudioEnd = -1
        originalAudioStart = -1
        originalRawRangeStart = -1
        sentenceFirstAudioEnd = -1
        sentenceFirstChars = 0
        prevFinalAudioEnd = -1
        emittedCompletedTexts = []
        prevRawForChunks = ""
        lastResultAt = .distantPast
        lastEnergyAt = .distantPast
        audioEnergyDetected = false
        lastPlayer = player
        audioReceived = false
        speechDetected = false
        startupStage = "启动端侧识别…"
        AppLog.write("subtitle", "start engine=\(AISubtitleEngine.current.rawValue) lang=\(sourceLang) source=\(externalMode ? "vlc-single" : "avplayer-tap") model=\(WhisperModel.selected.rawValue) auth=\(SFSpeechRecognizer.authorizationStatus().rawValue) gen=\(generation) seekRestart=\(seekRestart)")
        clearSubtitles()
        // Single recognizer: any remnant from a previous session
        // (stream not yet cancelled) is cleaned before claiming
        // a new slot, instead of stacking recognizers to code 16.
        if analyzerStop != nil || recognitionTask != nil {
            cleanRecognizer(reason: "start-remnant", keepPreparedLang: sourceLang)
        }
        isReady = false
        enabled = true
        beginStartupWait()
        armStallWatchdog()
        if seekRestart { armSeekFirstResultWatchdog() }
        status = "正在启动本地语音翻译…"
        // Capture generation + language: a swipe/language change while
        // authorization is pending must not start the old session.
        let gen = generation
        let lang = sourceLang
        // Fast path: already authorized (the common case) starts
        // synchronously so the audio tap attaches before playback;
        // only a first-run prompt goes through requestAuthorization.
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            begin(player: player)
        case .denied, .restricted:
            status = "未授权语音识别"; startupStage = status; enabled = false; isReady = false
            isStarting = false; startupTimeoutTask?.cancel()
        default:
            SFSpeechRecognizer.requestAuthorization { [weak self] auth in
                Task { @MainActor in
                    guard let self, self.enabled, self.generation == gen,
                          self.sourceLang == lang else { return }
                    guard auth == .authorized else {
                        self.status = "未授权语音识别"; self.startupStage = self.status; self.enabled = false; self.isReady = false
                        self.isStarting = false; self.startupTimeoutTask?.cancel()
                        return
                    }
                    self.begin(player: player)
                }
            }
        }
    }
    func stop() {
        generation += 1
        if probingLanguage {
            AppLog.write("subtitle", "probe cancelled scores=\(probeScoreText()) guess=\(probeGuess)")
        }
        probeTimeoutTask?.cancel(); probeTimeoutTask = nil
        probingLanguage = false
        probeSides = [:]
        probeGuessLang = nil
        deferredRecoverTask?.cancel(); deferredRecoverTask = nil
        stallWatchdogTask?.cancel(); stallWatchdogTask = nil
        seekFirstResultWatchdogTask?.cancel()
        seekFirstResultWatchdogTask = nil
        pauseFinalizeTask?.cancel(); pauseFinalizeTask = nil
        startupTimeoutTask?.cancel(); startupTimeoutTask = nil
        hintHideTask?.cancel(); hintHideTask = nil
        isStarting = false; startupTimedOut = false; isReady = false
        clearTask?.cancel(); clearTask = nil
        if analyzerStop != nil { lastAnalyzerStopAt = Date() }
        analyzerStop?(); analyzerStop = nil
         clearSubtitles()
        enabled = false
        recognitionTask?.cancel(); recognitionTask = nil
        recognitionRequest?.endAudio(); recognitionRequest = nil
        tapStorage?.clearPending(); tapStorage = nil
        // Remove the tap from the item: leaving a dead audioMix
        // attached after pregeneration/stop meant the next start
        // raced a stale tap on the same item.
        lastPlayer?.currentItem?.audioMix = nil
        status = ""
    }
    private func begin(player: AVPlayer?) {
        // Build 31 (user): realtime subtitles are Apple
        // streaming only; Whisper/hybrid streaming removed.
        if #available(iOS 26, *), SpeechTranscriber.isAvailable {
            if let guess = probeGuessLang {
                probeGuessLang = nil
                beginAnalyzerProbe(player: player, guess: guess)
                return
            }
            beginAnalyzer(player: player)
            return
        }
        if probeGuessLang != nil {
            // No SpeechAnalyzer on this OS: single pipeline on
            // the filename guess (manual switch still available).
            AppLog.write("subtitle", "probe unavailable pre-iOS26, single lang=\(sourceLang)")
            probeGuessLang = nil
        }
        beginLegacy(player: player)
    }

    // MARK: Build 34 SMB audio language probe (ja vs en)

    private func probeScoreText() -> String {
        ["ja", "en"].map { lang in
            let s = probeSides[lang]
            return "\(lang):\(s?.score ?? 0)(finals=\(s?.finals ?? 0))"
        }.joined(separator: " ")
    }

    /// Build one probe analyzer. Limited code-16 backoff
    /// (1.5/3/6s): if a side cannot claim a recognizer slot the
    /// probe falls back to the single guess pipeline instead of
    /// retrying forever like the main path.
    @available(iOS 26, *)
    private func buildProbeAnalyzer(lang: String)
        async -> (SpeechTranscriber, SpeechAnalyzer, AVAudioFormat?)? {
        guard let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: Self.localeId(for: lang))) else {
            AppLog.write("subtitle", "probe locale unsupported lang=\(lang)")
            return nil
        }
        var transcriber = SpeechTranscriber(
            locale: locale, transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange])
        let installed = await SpeechTranscriber.installedLocales
        if !installed.contains(where: {
            $0.identifier(.bcp47) == locale.identifier(.bcp47)
        }) {
            do {
                if let request = try await AssetInventory
                    .assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
            } catch {
                let ns = error as NSError
                AppLog.write("subtitle", "probe asset install error lang=\(lang) domain=\(ns.domain) code=\(ns.code)")
            }
        }
        for attempt in 1...3 {
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let format = await SpeechAnalyzer
                .bestAvailableAudioFormat(compatibleWith: [transcriber])
            guard let fmt = format else { return (transcriber, analyzer, nil) }
            do {
                try await analyzer.prepareToAnalyze(in: fmt)
                return (transcriber, analyzer, format)
            } catch {
                let ns = error as NSError
                AppLog.write("subtitle", "probe prepare error lang=\(lang) domain=\(ns.domain) code=\(ns.code) attempt=\(attempt)")
                await analyzer.cancelAndFinishNow()
                if ns.code == 16 {
                    recognizerBackoffUntil = Date()
                        .addingTimeInterval(min(1.5 * pow(2.0, Double(attempt - 1)), 6))
                }
                if attempt == 3 { return nil }
                try? await Task.sleep(nanoseconds: UInt64(
                    min(1.5 * pow(2.0, Double(attempt - 1)), 6) * 1_000_000_000))
                transcriber = SpeechTranscriber(
                    locale: locale, transcriptionOptions: [],
                    reportingOptions: [.volatileResults, .fastResults],
                    attributeOptions: [.audioTimeRange])
            }
        }
        return nil
    }

    /// SMB auto subtitles (build 34, user): ja + en analyzers in
    /// parallel on the same PCM; display is suppressed until
    /// lock (steadier than showing the filename guess, which
    /// may be the wrong language), then the winner continues as
    /// the main pipeline and its latest sentence is replayed
    /// through the build 33 alignment, so opening speech shows
    /// instead of being lost. No speech / music / breathing:
    /// scores stay near zero and the probe simply waits for the
    /// first real sentence, capped at 45s so the second
    /// recognizer slot is not held indefinitely (then the
    /// leader, else the filename guess, locks).
    @available(iOS 26, *)
    private func beginAnalyzerProbe(player: AVPlayer?, guess: String) {
        let gen = generation
        probeGuess = guess
        probingLanguage = true
        probeStartedAt = Date()
        startupStage = "判断语言中（日语/英语）…"
        AppLog.write("subtitle", "probe start guess=\(guess) langs=ja,en")
        // Free every other recognizer slot first: probe holds
        // two, and a prepared analyzer on top is what used to
        // trip code 16.
        discardPreparedAnalyzers()
        let box: TapBox
        if externalMode, let externalBox {
            box = externalBox; box.buffering = true; tapStorage = box
        } else {
            guard player?.currentItem != nil else {
                probingLanguage = false
                status = "播放器未就绪"; enabled = false; isReady = false; isStarting = false; return
            }
            box = TapBox(); box.buffering = true; tapStorage = box
        }
        box.onSpeechEnergy = { [weak self] in
            Task { @MainActor in self?.noteAudioEnergy() }
        }
        box.onFirstBuffer = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.audioReceived { AppLog.write("subtitle", "first audio buffer") }
                self.audioReceived = true
                if self.firstAudioAt == nil { self.firstAudioAt = Date() }
            }
        }
        if !externalMode {
            guard let item = player?.currentItem,
                  attachTap(item: item, box: box) else {
                AppLog.write("subtitle", "probe attach tap failed, fallback single lang=\(guess)")
                probingLanguage = false
                beginAnalyzer(player: player)
                return
            }
        }
        Task { [weak self] in
            guard let self else { return }
            let sinceStop = Date().timeIntervalSince(self.lastAnalyzerStopAt)
            if sinceStop < 0.6 {
                try? await Task.sleep(nanoseconds: UInt64((0.6 - sinceStop) * 1_000_000_000))
                guard self.enabled, self.generation == gen else { return }
            }
            // Build both before attaching consumers: the box
            // buffers opening PCM meanwhile and replays it to
            // both sides (setOnBuffer replay also feeds tee).
            var built: [String: (SpeechTranscriber, SpeechAnalyzer, AVAudioFormat?)] = [:]
            for lang in ["ja", "en"] {
                if let side = await self.buildProbeAnalyzer(lang: lang) {
                    built[lang] = side
                }
                guard self.enabled, self.generation == gen else {
                    for (_, s) in built { await s.1.cancelAndFinishNow() }
                    return
                }
            }
            guard built.count == 2 else {
                for (_, s) in built { await s.1.cancelAndFinishNow() }
                guard self.enabled, self.generation == gen else { return }
                AppLog.write("subtitle", "probe build failed built=\(built.keys.sorted()) fallback single lang=\(guess)")
                self.probingLanguage = false
                self.sourceLang = guess
                self.beginAnalyzer(player: player)
                return
            }
            var sides: [String: ProbeSide] = [:]
            for lang in ["ja", "en"] {
                let (transcriber, analyzer, format) = built[lang]!
                let side = ProbeSide(lang: lang)
                let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
                let stampGate = MonotonicAudioStamp()
                side.feed = { buffer, rawStamp in
                    let out = (format.flatMap { convert(buffer, to: $0) }) ?? buffer
                    let startTime = stampGate.stamp(raw: rawStamp, buffer: out)
                    continuation.yield(AnalyzerInput(buffer: out, bufferStartTime: startTime))
                }
                let resultsTask = Task { [weak self] in
                    do {
                        for try await result in transcriber.results {
                            guard let self, self.enabled,
                                  self.generation == gen else { break }
                            let audioEnd = result.range.end.seconds.isFinite
                                ? result.range.end.seconds : -1
                            let audioStart = result.range.start.seconds.isFinite
                                ? result.range.start.seconds : -1
                            self.probeResult(side: side,
                                             raw: String(result.text.characters),
                                             recognizerFinal: result.isFinal,
                                             audioStart: audioStart,
                                             audioEnd: audioEnd, gen: gen)
                        }
                    } catch {
                        let ns = error as NSError
                        AppLog.write("subtitle", "probe results error lang=\(lang) domain=\(ns.domain) code=\(ns.code)")
                        await MainActor.run {
                            self?.probeSideFailed(lang: lang, gen: gen)
                        }
                    }
                }
                side.stop = {
                    continuation.finish()
                    resultsTask.cancel()
                    Task { await analyzer.cancelAndFinishNow() }
                }
                sides[lang] = side
                Task { [weak self] in
                    do {
                        try await analyzer.start(inputSequence: stream)
                    } catch {
                        let ns = error as NSError
                        AppLog.write("subtitle", "probe analyzer start error lang=\(lang) domain=\(ns.domain) code=\(ns.code)")
                        await MainActor.run {
                            self?.probeSideFailed(lang: lang, gen: gen)
                        }
                    }
                }
            }
            self.probeSides = sides
            self.analyzerStop = {
                for side in sides.values { side.stop?() }
            }
            // Guess side on the main consumer, other side on tee;
            // setOnBuffer replays buffered opening audio to both.
            let other = guess == "ja" ? "en" : "ja"
            box.teeOnBuffer = sides[other]?.feed
            if let feed = sides[guess]?.feed { box.setOnBuffer(feed) }
            self.status = ""
            self.isReady = true
            AppLog.write("subtitle", "probe ready guess=\(guess)")
            self.probeTimeoutTask?.cancel()
            self.probeTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.enabled, self.generation == gen,
                          self.probingLanguage else { return }
                    let ja = self.probeSides["ja"]?.score ?? 0
                    let en = self.probeSides["en"]?.score ?? 0
                    let winner = ja == en ? self.probeGuess : (ja > en ? "ja" : "en")
                    self.lockProbe(winner: winner, reason: "timeout45s")
                }
            }
        }
    }

    private func probeResult(side: ProbeSide, raw: String,
                             recognizerFinal: Bool,
                             audioStart: Double, audioEnd: Double,
                             gen: Int) {
        if side.isMain {
            updateOriginal(raw: raw, recognizerFinal: recognizerFinal,
                           audioStart: audioStart, audioEnd: audioEnd)
            return
        }
        guard probingLanguage, generation == gen else { return }
        let sentence = Self.currentSentence(raw).text
        let chars = sentence.filter { $0.isLetter || $0.isNumber }.count
        side.lastEvent = (raw, recognizerFinal, audioStart, audioEnd)
        if recognizerFinal {
            side.finalChars += chars
            side.volatileChars = 0
            side.finals += 1
        } else {
            side.volatileChars = max(side.volatileChars, chars)
        }
        if chars > 0 {
            // Speech is arriving: keep stall/startup recovery
            // from tearing the probe down mid-judgement.
            lastResultAt = Date()
            speechDetected = true
        }
        evaluateProbeLock()
    }

    private func evaluateProbeLock() {
        guard probingLanguage,
              let ja = probeSides["ja"], let en = probeSides["en"] else { return }
        let leader = ja.score >= en.score ? ja : en
        let other = leader === ja ? en : ja
        let elapsed = Date().timeIntervalSince(probeStartedAt)
        // Clear winner: enough recognised text and at least
        // double the other side (wrong-language recognizers
        // still emit some garbage, hence the margin).
        if leader.score >= 10, leader.score >= other.score * 2 + 6 {
            lockProbe(winner: leader.lang, reason: "clear-leader")
        } else if leader.finals >= 1, leader.score >= 8,
                  leader.score > other.score + 4 {
            // First complete sentence already separates them.
            lockProbe(winner: leader.lang, reason: "first-final")
        } else if elapsed >= 5, leader.score >= 5,
                  leader.score >= other.score + 3 {
            // Build 83: score leader locks early (log
            // 2026-12-25: ja=5 en=2 at ~8s still unlocked,
            // swipe cancelled probe and guess=en stood).
            lockProbe(winner: leader.lang, reason: "leader5s")
        } else if elapsed >= 12, leader.score >= 6,
                  leader.score != other.score {
            lockProbe(winner: leader.lang, reason: "elapsed12s")
        }
    }

    private func probeSideFailed(lang: String, gen: Int) {
        guard enabled, generation == gen else { return }
        if probingLanguage {
            // One side died: the survivor is the language.
            lockProbe(winner: lang == "ja" ? "en" : "ja",
                      reason: "side-error-\(lang)")
        } else if probeSides[lang]?.isMain == true {
            autoRecover(reason: "probe-winner-results-error")
        }
    }

    private func lockProbe(winner: String, reason: String) {
        guard probingLanguage, let winSide = probeSides[winner] else { return }
        probingLanguage = false
        probeTimeoutTask?.cancel(); probeTimeoutTask = nil
        let elapsedMs = Int(Date().timeIntervalSince(probeStartedAt) * 1000)
        AppLog.write("subtitle", "probe locked lang=\(winner) reason=\(reason) elapsedMs=\(elapsedMs) scores=\(probeScoreText()) guess=\(probeGuess)")
        // Loser releases its recognizer slot; winner continues
        // as the single main pipeline without restart.
        for (lang, side) in probeSides where lang != winner {
            side.stop?()
        }
        tapStorage?.teeOnBuffer = nil
        if let feed = winSide.feed { tapStorage?.replaceOnBuffer(feed) }
        analyzerStop = { winSide.stop?() }
        probeSides = [winner: winSide]
        sourceLang = winner
        winSide.isMain = true
        onProbeLocked?(winner)
        // Replay the winner's latest sentence through the build
        // 33 alignment so opening speech is not lost.
        if let ev = winSide.lastEvent {
            updateOriginal(raw: ev.raw, recognizerFinal: ev.final,
                           audioStart: ev.start, audioEnd: ev.end)
        } else {
            startupStage = ""; isStarting = false
            noteReadyWaitingForSpeech()
        }
    }

    /// Apple official on-device path (iOS 26+): SpeechAnalyzer +
    /// SpeechTranscriber, assets via AssetInventory, volatile results
    /// replace (never accumulate), final results are the latest utterance.
    @available(iOS 26, *)
    private func beginAnalyzer(player: AVPlayer?, retriedTrackLoad: Bool = false) {
        let gen = generation
        let lang = sourceLang
        // Single-engine VLC: reuse the engine's audio box (already
        // buffering decoded PCM); no AVPlayer item / tap involved.
        // Otherwise attach the tap first and buffer audio while the
        // analyzer is prepared, so speech during startup is not lost.
        let box: TapBox
        if externalMode, let externalBox {
            box = externalBox; box.buffering = true; tapStorage = box
        } else {
            guard player?.currentItem != nil else {
                status = "播放器未就绪"; enabled = false; isReady = false; isStarting = false; return
            }
            box = TapBox(); box.buffering = true; tapStorage = box
        }
        let item = player?.currentItem
        box.onSpeechEnergy = { [weak self] in
            Task { @MainActor in self?.noteAudioEnergy() }
        }
        box.onFirstBuffer = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.audioReceived { AppLog.write("subtitle", "first audio buffer") }
                self.audioReceived = true
                if self.firstAudioAt == nil { self.firstAudioAt = Date() }
                if self.original.isEmpty && !self.speechDetected {
                    if self.isReady { self.noteReadyWaitingForSpeech() }
                    else { self.startupStage = "已收到音频，识别启动中…" }
                }
            }
        }
        if !externalMode {
        guard let item, attachTap(item: item, box: box) else {
            // Audio track may simply not be loaded yet at player
            // open (opening speech was lost this way): load tracks
            // and retry once instead of giving up.
            if !retriedTrackLoad {
                AppLog.write("subtitle", "attach tap failed, loading tracks and retrying")
                let gen0 = gen, lang0 = lang
                Task { [weak self] in
                    _ = try? await item?.asset.loadTracks(withMediaType: .audio)
                    await MainActor.run {
                        guard let self, self.enabled, self.generation == gen0,
                              self.sourceLang == lang0 else { return }
                        self.beginAnalyzer(player: player, retriedTrackLoad: true)
                    }
                }
                return
            }
            AppLog.write("subtitle", "attach tap failed after track load")
            status = "无法接入音频（无音轨或音轨未加载）"; startupStage = status; enabled = false; isReady = false; isStarting = false; return
        }
        }
        Task { [weak self] in
            guard let self else { return }
            // Let a just-stopped analyzer finish cancelling before
            // claiming a new recognizer slot (seek restarts hit
            // code 16 otherwise). Tap already buffers opening audio.
            let sinceStop = Date().timeIntervalSince(self.lastAnalyzerStopAt)
            if sinceStop < 0.6 {
                try? await Task.sleep(nanoseconds: UInt64((0.6 - sinceStop) * 1_000_000_000))
                guard self.enabled, self.generation == gen, self.sourceLang == lang else { return }
            }
            var transcriber: SpeechTranscriber
            var analyzer: SpeechAnalyzer
            var format: AVAudioFormat?
            let prepared = self.preparedAnalyzers.removeValue(forKey: lang) as? PreparedAnalyzer
            if let prepared, Date().timeIntervalSince(prepared.createdAt) <= 60 {
                // Prewarmed before playback: no locale/asset/prepare
                // work left on the hot path. Sessions older than
                // 60s (e.g. prepared before a long pregeneration)
                // are discarded: reusing them yielded analyzer
                // ready + audio flowing but no results at all.
                transcriber = prepared.transcriber
                analyzer = prepared.analyzer
                format = prepared.format
            } else {
                if prepared != nil {
                    AppLog.write("subtitle", "prepared analyzer expired, building fresh lang=\(lang)")
                    Task { await prepared!.analyzer.cancelAndFinishNow() }
                }
                guard let locale = await SpeechTranscriber.supportedLocale(
                    equivalentTo: Locale(identifier: Self.localeId(for: lang))) else {
                    await MainActor.run {
                        self.status = "此设备不支持该语言端侧转录"
                        self.enabled = false; self.isReady = false; self.isStarting = false
                    }
                    return
                }
                transcriber = SpeechTranscriber(
                    locale: locale, transcriptionOptions: [],
                    reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
                // Fast path: model already installed -> skip reserve and
                // installation-request checks entirely (prewarm handles
                // reservation in the background).
                let installed = await SpeechTranscriber.installedLocales
                if !installed.contains(where: {
                    $0.identifier(.bcp47) == locale.identifier(.bcp47)
                }) {
                    do {
                        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                            try await request.downloadAndInstall()
                        }
                    } catch {
                        let ns = error as NSError
                        AppLog.write("subtitle", "asset install error domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription)")
                    }
                }
                // Prepare with unlimited backoff retry (v7.2 log
                // 10:41: code 16 twice -> enabled=false "识别器繁忙"
                // and subtitles never came back). Code 16 means
                // leaked/still-cancelling analyzers; slots free up
                // as cancels land, so keep rebuilding fresh with
                // growing delay instead of giving up. Tap buffers
                // opening audio meanwhile.
                var prepareAttempt = 0
                while true {
                    prepareAttempt += 1
                    analyzer = SpeechAnalyzer(modules: [transcriber])
                    format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
                    // NB: do not write `if let format` here: it
                    // shadows the outer var with a let.
                    guard let fmt = format else { break }
                    do {
                        try await analyzer.prepareToAnalyze(in: fmt)
                        break
                    } catch {
                        let ns = error as NSError
                        AppLog.write("subtitle", "prepareToAnalyze error domain=\(ns.domain) code=\(ns.code) attempt=\(prepareAttempt) \(error.localizedDescription)")
                        await analyzer.cancelAndFinishNow()
                        self.discardPreparedAnalyzers()
                        // Code 16: exponential backoff (1.5/3/6/12s)
                        // so cancelling recognizers actually free
                        // their slots instead of being re-claimed
                        // instantly in a retry loop.
                        let delay = ns.code == 16
                            ? min(1.5 * pow(2.0, Double(prepareAttempt - 1)), 12)
                            : min(1.5 * Double(prepareAttempt), 8)
                        if ns.code == 16 {
                            self.recognizerBackoffUntil = Date().addingTimeInterval(delay)
                            AppLog.write("subtitle", "code16 backoff attempt=\(prepareAttempt) delaySec=\(delay)")
                        }
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        guard self.enabled, self.generation == gen, self.sourceLang == lang else { return }
                        transcriber = SpeechTranscriber(
                            locale: locale, transcriptionOptions: [],
                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
                    }
                }
            }
            guard self.enabled, self.generation == gen, self.sourceLang == lang else {
                // Superseded while preparing (swipe/seek/reopen):
                // cancel or this analyzer leaks its recognizer
                // slot and later starts die with code 16.
                await analyzer.cancelAndFinishNow()
                return
            }
            // Immutable bindings for the escaping closures below
            // (capturing the vars above is a concurrency error).
            let finalTranscriber = transcriber
            let finalAnalyzer = analyzer
            let finalFormat = format
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            // Per-session monotonic stamp gate (code 17 fix):
            // SpeechAnalyzer kills the results stream when an
            // input's bufferStartTime overlaps or precedes the
            // previous input. The raw VLC clock does exactly
            // that -- it sits at 0 / updates coarsely while the
            // sout PCM already flows in 0.2s units, and buffered
            // replay stamps are older than live ones. The gate
            // clamps every stamp to >= previous start+duration,
            // so the timeline is strictly non-overlapping while
            // still following the VLC clock whenever it is ahead.
            let stampGate = MonotonicAudioStamp()
            box.setOnBuffer { buffer, rawStamp in
                // Stamp each buffer with the VLC playback clock so
                // result audioTimeRanges are in video time, not
                // analyzer-feed time (replayed opening audio would
                // otherwise look current). Buffered replay keeps
                // the stamp of when it was emitted (TapBox).
                let out = (finalFormat.flatMap { convert(buffer, to: $0) }) ?? buffer
                let startTime = stampGate.stamp(raw: rawStamp, buffer: out)
                continuation.yield(AnalyzerInput(buffer: out, bufferStartTime: startTime))
            }
            let resultsTask = Task { [weak self] in
                do {
                    for try await result in finalTranscriber.results {
                        guard let self, self.enabled, self.generation == gen else { break }
                        // Volatile = provisional sentence, final =
                        // completed sentence; punctuation/pause
                        // segmentation happens in updateOriginal.
                        // Result.range is on the bufferStartTime
                        // timeline = VLC clock (stamped above).
                        let audioEnd = result.range.end.seconds.isFinite
                            ? result.range.end.seconds : -1
                        let audioStart = result.range.start.seconds.isFinite
                            ? result.range.start.seconds : -1
                        self.updateOriginal(raw: String(result.text.characters),
                                            recognizerFinal: result.isFinal,
                                            audioStart: audioStart,
                                            audioEnd: audioEnd)
                    }
                } catch {
                    let ns = error as NSError
                    AppLog.write("subtitle", "analyzer results error domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription)")
                    await MainActor.run {
                        guard let self, self.enabled, self.generation == gen else { return }
                        self.autoRecover(reason: "analyzer-results-error")
                    }
                }
            }
            self.analyzerStop = {
                continuation.finish()
                resultsTask.cancel()
                Task { await finalAnalyzer.cancelAndFinishNow() }
            }
            self.status = ""
            AppLog.write("subtitle", "analyzer ready lang=\(lang) gen=\(gen)")
            self.isReady = true
            self.noteReadyWaitingForSpeech()
            do {
                try await finalAnalyzer.start(inputSequence: stream)
                // Stream ended without error while still enabled.
                // Do NOT restart immediately: log 2026-12-21 showed
                // stream-ended -> restart -> stream-ended every
                // ~10s, each restart stuttering playback, and the
                // stream often ends right after ready while results
                // still arrive. Give results a full 8s to prove the
                // pipeline alive, and only recover if they really
                // stopped (>10s) while speech energy is present
                // (stall watchdog is the backstop for quiet scenes;
                // autoRecover's exponential cooldown paces repeats).
                if self.enabled, self.generation == gen {
                    AppLog.write("subtitle", "analyzer start returned, delayed liveness check in 8s")
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 8_000_000_000)
                        await MainActor.run {
                            guard let self, self.enabled, self.generation == gen else { return }
                            // -1 = no audio yet: stream-ended
                            // alone must not recover before PCM.
                            let sinceResult = self.noResultElapsed ?? -1
                            let energyRecent = Date().timeIntervalSince(self.lastEnergyAt) < 6
                            if sinceResult > 10 && energyRecent {
                                self.autoRecover(reason: "analyzer-stream-ended-delayed")
                            } else {
                                AppLog.write("subtitle", "stream-ended check ok sinceResultSec=\(String(format: "%.1f", sinceResult)) energyRecent=\(energyRecent), no restart")
                            }
                        }
                    }
                }
            } catch {
                let ns = error as NSError
                AppLog.write("subtitle", "analyzer start error domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription)")
                if self.enabled, self.generation == gen {
                    self.autoRecover(reason: "analyzer-start-error")
                }
            }
        }
    }

    /// Fallback for older iOS / unsupported hardware only.
    private func beginLegacy(player: AVPlayer?) {
        let localeId = Self.localeId(for: sourceLang)
        let cached = legacyRecognizers[sourceLang]
        guard let rec = cached ?? SFSpeechRecognizer(locale: Locale(identifier: localeId)),
              rec.isAvailable else {
            status = "此设备不支持该语言本地转录"; enabled = false; isReady = false; isStarting = false; return
        }
        recognizer = rec
        let box: TapBox
        if externalMode, let externalBox {
            box = externalBox; box.buffering = true; tapStorage = box
        } else {
            guard player?.currentItem != nil else {
                status = "播放器未就绪"; enabled = false; isReady = false; isStarting = false; return
            }
            box = TapBox(); box.buffering = true; tapStorage = box
        }
        box.onSpeechEnergy = { [weak self] in
            Task { @MainActor in self?.noteAudioEnergy() }
        }
        box.onFirstBuffer = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.audioReceived { AppLog.write("subtitle", "first audio buffer") }
                self.audioReceived = true
                if self.firstAudioAt == nil { self.firstAudioAt = Date() }
                if self.original.isEmpty && !self.speechDetected {
                    if self.isReady { self.noteReadyWaitingForSpeech() }
                    else { self.startupStage = "已收到音频，识别启动中…" }
                }
            }
        }
        if !externalMode {
            guard let item = player?.currentItem, attachTap(item: item, box: box) else {
                status = "无法接入音频（无音轨或音轨未加载）"; startupStage = status; enabled = false; isReady = false; isStarting = false; return
            }
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        recognitionRequest = request
        box.setOnBuffer { buffer, _ in request.append(buffer) }
        status = ""
        let gen = generation
        recognitionTask = rec.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.generation == gen, self.enabled else { return }
                if let result {
                    // Rolling subtitles: only the latest utterance.
                    // Take segments from the last ~3.5s of audio, then
                    // keep only the final sentence chunk; never show
                    // accumulated transcription history.
                    let segments = result.bestTranscription.segments
                    var text = result.bestTranscription.formattedString
                    if let last = segments.last {
                        let end = last.timestamp + last.duration
                        let recent = segments.filter { $0.timestamp + $0.duration > end - 3.5 }
                        if !recent.isEmpty {
                            text = recent.map(\.substring).joined(separator: " ")
                        }
                    }
                    // Partial = provisional, final/punctuation/
                    // pause = completed sentence (updateOriginal).
                    self.updateOriginal(raw: text, recognizerFinal: result.isFinal)
                }
                if let error, self.enabled {
                    let ns = error as NSError
                    AppLog.write("subtitle", "legacy recognition error domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription)")
                    self.status = "转录结束：\(error.localizedDescription)"
                    self.autoRecover(reason: "legacy-recognition-error")
                }
            }
        }
        isReady = true
        noteReadyWaitingForSpeech()
    }

    private func attachTap(item: AVPlayerItem, box: TapBox) -> Bool {
        // tracks may load async; use asset tracks (LAN mp4 usually ready)
        guard let track = item.asset.tracks(withMediaType: .audio).first else { return false }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(box).toOpaque(),
            init: { _, clientInfo, storageOut in storageOut.pointee = clientInfo },
            finalize: { tap in
                Unmanaged<TapBox>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                Unmanaged<TapBox>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().format = format.pointee
            },
            unprepare: nil,
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, _ in
                let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, nil, nil, numberFramesOut)
                guard status == noErr else { return }
                Unmanaged<TapBox>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    .emit(bufferList: bufferListInOut, frames: numberFramesOut.pointee)
            })
        var tap: MTAudioProcessingTap?
        let createStatus = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard createStatus == noErr, let tap = tap else { return false }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix(); mix.inputParameters = [params]
        item.audioMix = mix
        return true
    }
}

/// iOS 26 analyzer session prepared ahead of playback by prewarm.
@available(iOS 26, *)
final class PreparedAnalyzer {
    let createdAt = Date()
    let locale: Locale
    let transcriber: SpeechTranscriber
    let analyzer: SpeechAnalyzer
    let format: AVAudioFormat?
    init(locale: Locale, transcriber: SpeechTranscriber,
         analyzer: SpeechAnalyzer, format: AVAudioFormat?) {
        self.locale = locale; self.transcriber = transcriber
        self.analyzer = analyzer; self.format = format
    }
}

/// Monotonic bufferStartTime gate for one SpeechAnalyzer
/// session. Raw stamps come from the VLC playback clock, which
/// freezes at 0 during initial buffering and updates coarsely
/// while PCM arrives every ~0.2s, so consecutive raw stamps
/// repeat or go backwards; SpeechAnalyzer then fails the whole
/// results stream with SFSpeechErrorDomain code 17 ("Audio
/// input timestamp overlaps or precedes prior audio input") and
/// subtitles never start. Clamp each stamp to at least the
/// previous stamp + that buffer's exact duration (CMTime
/// rational arithmetic, no rounding overlap); a raw clock ahead
/// of the floor (normal playback, forward seek into a fresh
/// session) is used as-is, so result ranges stay in video time.
final class MonotonicAudioStamp {
    private let lock = NSLock()
    private var nextStart: CMTime?
    private var corrections = 0
    func stamp(raw: Double, buffer: AVAudioPCMBuffer) -> CMTime {
        lock.lock()
        defer { lock.unlock() }
        var start = raw >= 0 && raw.isFinite
            ? CMTime(seconds: raw, preferredTimescale: 60000)
            : (nextStart ?? .zero)
        if let floor = nextStart, CMTimeCompare(start, floor) < 0 {
            corrections += 1
            if corrections == 1 || corrections % 50 == 0 {
                AppLog.write("subtitle", "timestamp monotonic correction count=\(corrections) raw=\(String(format: "%.3f", raw)) used=\(String(format: "%.3f", floor.seconds))")
            }
            start = floor
        }
        let rate = buffer.format.sampleRate
        let duration = rate > 0
            ? CMTime(value: Int64(buffer.frameLength),
                     timescale: CMTimeScale(rate.rounded()))
            : CMTime(seconds: 0.2, preferredTimescale: 60000)
        nextStart = CMTimeAdd(start, duration)
        return start
    }
}

/// Audio buffer box between a producer (VLC sout PCM FIFO reader,
/// or the AVPlayer tap fallback) and the recognizer.
///
/// PCM pacing (v1.0.8): the VLC sout duplicate branch is NOT a
/// synchronous tap -- log 2026-12-21 23:07 showed it delivering
/// PCM at 4-5x realtime (the ~10s network cache decoded ahead)
/// while the picture was still buffering after a seek, so
/// subtitles ran 6-11s AHEAD of the picture. Buffers therefore
/// enter a pacing queue stamped on a content timeline (anchor =
/// load/seek target, then cumulative frames) and are released to
/// the recognizer only once their content end is within 2s ahead
/// of the VLC picture clock. The recognizer still works ~2s
/// ahead of the picture, so subtitles land on time; a buffering
/// or paused picture simply holds the queue (bounded, oldest
/// dropped past 15s) instead of letting subtitles race ahead.
/// The content timeline survives recognizer restarts (queue
/// cleared, timeline kept) so post-restart PCM keeps its true
/// position; only load/seek re-anchor it.
final class TapBox {
    /// Playback-clock provider (VLC seconds). Non-nil enables
    /// pacing; the AVPlayer tap fallback leaves it nil and
    /// delivers immediately with stamp -1 (realtime tap).
    var clockProvider: (() -> Double?)?
    var format: AudioStreamBasicDescription?
    /// (buffer, content-timeline start stamp). Passed explicitly,
    /// never via shared mutable state (code 17, v1.0.7).
    var onBuffer: ((AVAudioPCMBuffer, Double) -> Void)?
    /// Second consumer (hybrid engine: Whisper correction runs
    /// alongside Apple on the same PCM).
    var teeOnBuffer: ((AVAudioPCMBuffer, Double) -> Void)?
    /// Serializes handler delivery: buffered replay and live
    /// emits can never interleave. Lock order: pacing -> pending
    /// for checks; delivery -> pending for delivery.
    private let deliveryLock = NSLock()
    var onFirstBuffer: (() -> Void)? {
        didSet {
            // PCM may arrive before the recognizer session wires
            // this up (external box buffers from load); fire
            // immediately instead of losing the first-audio mark.
            if sawBuffer, let onFirstBuffer { onFirstBuffer() }
        }
    }
    var onSpeechEnergy: (() -> Void)?
    /// Build 83: PCM content lagging picture clock >5s
    /// (late audio open): stale buffers are dropped here
    /// and the engine is asked to restart subtitle audio
    /// at the picture clock instead of recognising ~35s
    /// old speech (log 2026-12-25 lag 10.2/8.8s).
    var onPacingCatchup: ((Double) -> Void)?
    /// Media duration bound for clock/catch-up trust;
    /// 0 = unknown (anchor-displacement check still runs).
    private var clockDuration: Double = 0
    func setClockDuration(_ value: Double) {
        guard value.isFinite, value >= 0 else { return }
        pacingLock.lock(); clockDuration = value; pacingLock.unlock()
    }
    private func boundedClockLocked(_ value: Double) -> Bool {
        value.isFinite && value >= 0
            && (clockDuration <= 0
                || value <= clockDuration
                    + max(2, clockDuration * 0.005))
    }
    private var catchupDropped = 0
    private var preAnchorDropped = 0
    /// Picture frozen (stall) or user-paused: hold PCM
    /// release so subtitles cannot walk ahead of a
    /// stuck picture (build 83). Seek-boost wall-clock
    /// estimate is also gated by this.
    private var pictureHeld = false
    private var pictureHeldSince: Date?
    /// Fired on held -> released with held duration so the
    /// controller can exclude pause/background/stall time
    /// from no-result auto-recover budgets (build 95).
    var onPictureHeldReleased: ((TimeInterval) -> Void)?
    var isPictureHeld: Bool {
        pacingLock.lock(); defer { pacingLock.unlock() }
        return pictureHeld
    }
    /// Last wall-clock moment audio actually advanced:
    /// PCM accepted into pacing, or released to the
    /// recognizer. VLCEngine reads this so a .playing
    /// picture whose audio/subtitles are flowing is
    /// never judged stalled just because VLC's raw
    /// clock sits on the seek anchor (build 86 log:
    /// raw pinned at 233.8/398.3 while pacing content
    /// ran 10s ahead, yet stall recovery reloaded
    /// repeatedly and made playback worse).
    private let audioAdvanceLock = NSLock()
    private var lastAudioAdvanceAt = Date.distantPast
    func noteAudioAdvance() {
        audioAdvanceLock.lock()
        lastAudioAdvanceAt = Date()
        audioAdvanceLock.unlock()
    }
    func audioAdvancingRecently(within seconds: Double) -> Bool {
        audioAdvanceLock.lock()
        defer { audioAdvanceLock.unlock() }
        return Date().timeIntervalSince(lastAudioAdvanceAt) <= seconds
    }
    func setPictureHeld(_ held: Bool) {
        pacingLock.lock()
        let changed = pictureHeld != held
        var heldDuration: TimeInterval = 0
        if changed, held {
            pictureHeldSince = Date()
        } else if changed, !held {
            if let since = pictureHeldSince {
                heldDuration = Date().timeIntervalSince(since)
            }
            pictureHeldSince = nil
        }
        pictureHeld = held
        let releasable = held ? [] : collectReleasableLocked()
        if !held { ensurePacingTimerLocked() }
        let callback = onPictureHeldReleased
        pacingLock.unlock()
        if changed {
            AppLog.write("subtitle", "pcm pacing picture held=\(held)")
        }
        if heldDuration > 0.5 { callback?(heldDuration) }
        for item in releasable { deliver(item.buffer, stamp: item.start) }
    }
    private var lastCatchupAt = Date.distantPast
    private var lastEnergyReport = Date.distantPast
    private var sawBuffer = false
    /// While true and no consumer is attached yet, keep up to
    /// ~12s of opening audio so speech during analyzer startup
    /// is replayed instead of lost. Flushed by setOnBuffer.
    var buffering = false
    private var pending: [AVAudioPCMBuffer] = []
    private var pendingStamps: [Double] = []
    private var pendingFrames = 0
    private let pendingLock = NSLock()
    // Pacing queue (content timeline).
    private let pacingLock = NSLock()
    private var pacingQueue: [(buffer: AVAudioPCMBuffer, start: Double, end: Double)] = []
    private var pacingNextContent: Double?
    private var pacingTimer: DispatchSourceTimer?
    private var pacingReceived = 0
    private var pacingDropped = 0
    /// Release audio whose content end is at most this far ahead
    /// of the picture clock.
    /// Build 93 single-variable weak-network test: 1.2 -> 2.5s.
    /// Build 91 log: server audio content ran ~12s ahead in the
    /// pacing queue, but the recognizer only received clock+1.2s,
    /// so recognition+translation (~0.8s median lag) started too
    /// late. Display stays gated by the future-subtitle hold
    /// (start - 0.3s), so earlier release should not show early.
    /// Seek boost lead (4.0s) and all other subtitle parameters
    /// unchanged. Revert to 1.2 if lag/dropped do not improve.
    private let pacingLeadSec = 2.5
    /// Seek boost (build 17, 拖动后字幕慢): for ~12s after a
    /// seek, release up to 8s ahead of the picture (display is
    /// still gated by the future-subtitle hold) and treat the
    /// seek target as the clock floor while VLC's clock is
    /// still travelling from the old position. Without this the
    /// recognizer only ever got audio 2s ahead, so the first
    /// post-seek sentence took realtime + translation to land.
    private var pacingBase: Double?
    private var pacingBaseAt = Date.distantPast
    private var seekBoostUntil = Date.distantPast
    /// Hard bound on held audio; beyond it the oldest is dropped
    /// (picture stalled far longer than any cache).
    // Build 112: held-queue span cap 15 -> 10s. With the
    // FFmpeg ahead limit at 8s (build 112) the queue span
    // stays ~5.5s steady / ~8s paused-seek, so 10 never
    // drop-newests in normal flow; it only bounds the
    // sout-fallback path. Content ahead of the picture
    // clock is bounded by the producer ahead limit, not
    // by dropping queued audio (a drop is a content gap).
    private let pacingCapSec = 10.0
    /// Clock-discontinuity clamp (build 42, log 2026-12-23
    /// 01:49: VLC picture clock jumped 22.8 -> 1478 with no
    /// seek; pacing instantly released the whole held queue
    /// and FFmpeg PCM raced minutes ahead into the
    /// recognizer). The release clock may not move more
    /// than natural playback advance + 5s from the last
    /// sane reading; beyond that it is clamped to the
    /// expected position so the queue stays held while
    /// VLCEngine's discontinuity guard seeks the picture
    /// back. Authorized position changes re-anchor via
    /// resetPacing (load/seek), so user seeks are never
    /// clamped. If the clock stays displaced >10s (guard
    /// could not restore), the new position is accepted
    /// rather than starving subtitles forever. 10s
    /// matches VLCEngine's correction grace (build 42
    /// audit): at the old 3s, a correction landing
    /// slowly let pacing accept the jumped clock and
    /// release misaligned audio first. While clamped
    /// the release clock still advances at 1x from the
    /// anchor, so subtitles keep flowing on the sane
    /// timeline; only a displacement sustained past
    /// the full window is accepted. All fields
    /// are touched only under pacingLock.
    private var clockAnchor: Double?
    private var clockAnchorAt = Date.distantPast
    private var clockDisplacedSince: Date?
    /// Anchor came from resetPacing (load/seek) and the
    /// picture clock has not landed near it yet: readings
    /// far from the anchor are the clock travelling, not
    /// a discontinuity -- use them raw (seek boost covers
    /// release) and never clamp UP to a resume position
    /// the picture has not reached. Clears on the first
    /// sane reading, or after 15s (resume/seek missed:
    /// follow the real clock).
    private var clockAnchorPending = false

    /// Re-anchor the content timeline (new video / seek target)
    /// and drop everything queued from the old position.
    func resetPacing(baseTime: Double?, seekBoost: Bool = false) {
        pacingLock.lock()
        pacingQueue = []
        pacingNextContent = baseTime
        pacingBase = baseTime
        pacingBaseAt = Date()
        // Authorized re-anchor (load/seek): the clamp
        // anchor moves with it, so a user seek is never
        // treated as a discontinuity.
        clockAnchor = baseTime
        clockAnchorAt = Date()
        clockDisplacedSince = nil
        clockAnchorPending = baseTime != nil
        // Boost (8s lead) only after a seek; initial load uses
        // the normal 2s lead or subtitles race ahead of a
        // still-buffering picture (build 18).
        seekBoostUntil = seekBoost
            ? Date().addingTimeInterval(12) : .distantPast
        pacingReceived = 0
        pacingDropped = 0
        catchupDropped = 0
        preAnchorDropped = 0
        pictureHeld = false
        pictureHeldSince = nil
        // Old-position audio must not count as advancing
        // at the new anchor.
        audioAdvanceLock.lock()
        lastAudioAdvanceAt = .distantPast
        audioAdvanceLock.unlock()
        sawBuffer = false
        pacingTimer?.cancel(); pacingTimer = nil
        pacingLock.unlock()
        if let baseTime {
            AppLog.write("subtitle", "pcm pacing reset base=\(String(format: "%.1f", baseTime))")
        }
    }
    /// Drop buffered opening audio + callbacks (pipeline clean:
    /// stale buffers from the previous video/language must never
    /// replay into a fresh recognizer). The pacing timeline is
    /// kept: PCM arriving after a recognizer restart is still at
    /// its cumulative content position, not at the picture clock.
    func clearPending() {
        // Keep the pacing queue (build 39, log 2026-12-23):
        // it holds already-decoded future audio of the current
        // position that FFmpeg will never resend. Dropping it
        // on language switch / auto-recover starved the new
        // analyzer for ~8-10s (queue head sat ahead of
        // clock+lead), startup-no-result then recovered into
        // the same starvation. Position/video changes still
        // clear it via resetPacing (load/seek/stop).
        pacingLock.lock()
        sawBuffer = false
        pacingTimer?.cancel(); pacingTimer = nil
        pacingLock.unlock()
        deliveryLock.lock()
        pendingLock.lock()
        pending = []; pendingFrames = 0; buffering = false
        pendingStamps = []
        onBuffer = nil; teeOnBuffer = nil; onFirstBuffer = nil; onSpeechEnergy = nil
        pendingLock.unlock()
        deliveryLock.unlock()
    }
    /// Build 103: drop queued PCM (pacing queue + opening
    /// buffer) WITHOUT detaching the recognizer handlers --
    /// clearPending() nils onBuffer/tee, which would starve
    /// a live recognizer. Used when subtitle-audio retry /
    /// original-file fallback re-anchors at the current
    /// picture clock: old-position PCM must never enter the
    /// recognizer behind the fresh stream.
    func dropQueuedPCM(reason: String) {
        pacingLock.lock()
        let pacingCount = pacingQueue.count
        pacingQueue = []
        pacingTimer?.cancel(); pacingTimer = nil
        pacingLock.unlock()
        pendingLock.lock()
        let pendingCount = pending.count
        pending = []; pendingStamps = []; pendingFrames = 0
        pendingLock.unlock()
        if pacingCount > 0 || pendingCount > 0 {
            AppLog.write("subtitle",
                "pcm queue dropped reason=\(reason) pacing=\(pacingCount) pending=\(pendingCount)")
        }
    }
    func setOnBuffer(_ handler: @escaping (AVAudioPCMBuffer, Double) -> Void) {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        pendingLock.lock()
        var queued = pending; pending = []; buffering = false
        var stamps = pendingStamps; pendingStamps = []
        pendingFrames = 0
        onBuffer = handler
        pendingLock.unlock()
        // Replay the freshest ~6s of buffered audio (build 17):
        // FFmpeg decodes ahead after a seek while the recognizer
        // restarts; trimming to 2s threw away the first post-seek
        // sentence. Display stays gated by the future hold.
        let rate = queued.first?.format.sampleRate ?? 0
        if rate > 0 {
            // Build 102: after a seek, retain buffered audio
            // stamped >= seek target (pacingBase) up to 10s
            // instead of trimming to the freshest 3s, which
            // threw away the dialogue at the drag point
            // while the recognizer cold-restarted. Pre-target
            // audio is dropped first.
            pacingLock.lock()
            let seekTargetBase = pacingBase
            pacingLock.unlock()
            if let seekTargetBase,
               stamps.contains(where: { $0 >= 0 }) {
                var droppedOld = 0
                while queued.count > 1,
                      let firstStamp = stamps.first,
                      firstStamp >= 0,
                      firstStamp < seekTargetBase - 0.5 {
                    queued.removeFirst(); stamps.removeFirst()
                    droppedOld += 1
                }
                if droppedOld > 0 {
                    AppLog.write("subtitle", "trimmed pre-seek buffered audio dropped=\(droppedOld) seekTarget=\(String(format: "%.1f", seekTargetBase))")
                }
            }
            var total = queued.reduce(0) { $0 + Int($1.frameLength) }
            let keep = Int(rate * (seekTargetBase != nil
                ? 10.0 : 3.0))
            var dropped = 0
            while total > keep, queued.count > 1 {
                total -= Int(queued.removeFirst().frameLength)
                if !stamps.isEmpty { stamps.removeFirst() }
                dropped += 1
            }
            if dropped > 0 {
                AppLog.write("subtitle", "trimmed stale buffered audio dropped=\(dropped) keptSeconds=\(String(format: "%.2f", Double(total) / rate))")
            }
        }
        if !queued.isEmpty {
            let secs = rate > 0
                ? Double(queued.reduce(0) { $0 + Int($1.frameLength) }) / rate : 0
            AppLog.write("subtitle", "replaying buffered opening audio buffers=\(queued.count) seconds=\(String(format: "%.2f", secs))")
        }
        // Replay reaches the tee consumer too (build 34 probe:
        // both language analyzers must hear the opening audio,
        // not only the main consumer).
        let tee = teeOnBuffer
        for (i, buffer) in queued.enumerated() {
            let stamp = i < stamps.count ? stamps[i] : -1
            handler(buffer, stamp)
            tee?(buffer, stamp)
        }
        // Restart pacing release for audio held across a
        // recognizer restart (build 39): without this, kept
        // queue only moves on the next PCM emit.
        pacingLock.lock()
        let releasable = collectReleasableLocked()
        ensurePacingTimerLocked()
        pacingLock.unlock()
        // Inline delivery: setOnBuffer already holds
        // deliveryLock, deliver() would deadlock on it.
        for item in releasable {
            handler(item.buffer, item.start)
            tee?(item.buffer, item.start)
        }
    }
    /// Swap the main consumer without replay (build 34 probe
    /// lock: winner side takes over the live PCM feed).
    func replaceOnBuffer(_ handler: @escaping (AVAudioPCMBuffer, Double) -> Void) {
        deliveryLock.lock()
        pendingLock.lock()
        onBuffer = handler
        pendingLock.unlock()
        deliveryLock.unlock()
    }
    private func hasConsumer() -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return onBuffer != nil || buffering
    }
    /// Deliver one released buffer to the handler, or into the
    /// opening-audio pending buffer while no handler is attached.
    private func deliver(_ buffer: AVAudioPCMBuffer, stamp: Double) {
        noteAudioAdvance()
        deliveryLock.lock()
        pendingLock.lock()
        let handler = onBuffer
        if handler == nil && buffering {
            pending.append(buffer)
            pendingStamps.append(stamp)
            pendingFrames += Int(buffer.frameLength)
            let cap = Int(buffer.format.sampleRate * 12)
            while pendingFrames > cap, !pending.isEmpty {
                pendingFrames -= Int(pending.removeFirst().frameLength)
                if !pendingStamps.isEmpty { pendingStamps.removeFirst() }
            }
        }
        let tee = teeOnBuffer
        pendingLock.unlock()
        handler?(buffer, stamp)
        tee?(buffer, stamp)
        deliveryLock.unlock()
    }
    /// Collect buffers releasable at the current picture clock.
    /// Caller holds pacingLock.
    private func collectReleasableLocked()
        -> [(buffer: AVAudioPCMBuffer, start: Double, end: Double)] {
        if pictureHeld { return [] }
        var clock = clockProvider?() ?? .infinity
        if clock.isFinite, !boundedClockLocked(clock) {
            // Invalid clock: release against the anchor /
            // seek base only, never the raw reading.
            clock = clockAnchor ?? pacingBase ?? 0
        }
        // Discontinuity clamp (build 42): see clockAnchor.
        // Rate is at most 2x, so natural advance between
        // readings is bounded; +5s absorbs clock jitter
        // and buffering catch-up. A displaced clock is
        // clamped to the expected 1x position (releases a
        // little conservatively at 2x for at most 10s,
        // matching the guard's correction grace).
        if clock.isFinite {
            let now = Date()
            if let anchor = clockAnchor {
                let elapsed = now.timeIntervalSince(clockAnchorAt)
                let maxAdvance = elapsed * 2.5 + 5
                if clockAnchorPending {
                    if clock >= anchor - 5,
                       clock <= anchor + maxAdvance {
                        clockAnchorPending = false
                        clockAnchor = clock
                        clockAnchorAt = now
                    } else if elapsed > 15,
                              boundedClockLocked(clock),
                              abs(clock - anchor) <= 30 {
                        AppLog.write("subtitle", "pcm pacing clock anchor pending expired anchor=\(String(format: "%.1f", anchor)) clock=\(String(format: "%.1f", clock)); following real clock")
                        clockAnchorPending = false
                        clockAnchor = clock
                        clockAnchorAt = now
                    } else if elapsed > 15 {
                        // Giant/invalid displacement is never
                        // accepted, however long it persists;
                        // only an authorized resetPacing
                        // (load/seek) moves the anchor.
                        clock = anchor + elapsed
                    }
                    // Travelling: raw clock stands (boost
                    // estimate below may raise it on seek).
                } else if clock > anchor + maxAdvance || clock < anchor - 5 {
                    if clockDisplacedSince == nil {
                        clockDisplacedSince = now
                        AppLog.write("subtitle", "pcm pacing clock discontinuity anchor=\(String(format: "%.1f", anchor)) clock=\(String(format: "%.1f", clock)); clamping release clock")
                    }
                    if let since = clockDisplacedSince,
                       now.timeIntervalSince(since) > 10,
                       boundedClockLocked(clock),
                       abs(clock - anchor) <= 30 {
                        AppLog.write("subtitle", "pcm pacing clock discontinuity accepted after 10s anchor=\(String(format: "%.1f", anchor)) clock=\(String(format: "%.1f", clock))")
                        clockAnchor = clock
                        clockAnchorAt = now
                        clockDisplacedSince = nil
                    } else {
                        clock = anchor + elapsed
                    }
                } else {
                    clockAnchor = clock
                    clockAnchorAt = now
                    clockDisplacedSince = nil
                }
            } else {
                clockAnchor = clock
                clockAnchorAt = now
            }
        }
        let boosting = Date() < seekBoostUntil
        if boosting, let pacingBase {
            // Drag point is the new start baseline (build 28):
            // estimate the clock as target + elapsed wall time
            // instead of a static floor, so post-seek audio is
            // released/displayed immediately even while VLC's
            // reported clock is still travelling/buffering.
            // Build 104: once the real clock has landed near
            // the base, the wall estimate must not outrun a
            // frozen/creeping picture (weak-net manual tier
            // above supported: estimate kept releasing PCM at
            // wall pace while the picture stalled, finals
            // piled into the display queue to depth 6 and the
            // overflow/backlog paths dropped finals). Cap the
            // estimate at real clock + 0.5 in that state; the
            // travelling state (clock still >2s before base)
            // keeps the full estimate for the first cue.
            let estimate = pacingBase
                + Date().timeIntervalSince(pacingBaseAt)
            if clock >= pacingBase - 2 {
                clock = max(clock, min(estimate, clock + 0.5))
            } else {
                clock = max(clock, estimate)
            }
        }
        // Boost lead 3s (was 8s): 8s-ahead audio produced
        // translations held so long the next seek superseded
        // them and no subtitle ever showed (log 2026-12-22).
        let lead = boosting ? 4.0 : pacingLeadSec // seek recovery <=3s target (build 89: 9.736s at 2.5s lead)
        var out: [(buffer: AVAudioPCMBuffer, start: Double, end: Double)] = []
        while let head = pacingQueue.first, head.end <= clock + lead {
            out.append(head)
            pacingQueue.removeFirst()
        }
        if pacingQueue.isEmpty {
            pacingTimer?.cancel(); pacingTimer = nil
        }
        return out
    }
    private func ensurePacingTimerLocked() {
        guard pacingTimer == nil, !pacingQueue.isEmpty else { return }
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05) // tighter release: lag/recovery target (83 benchmark)
        timer.setEventHandler { [weak self] in self?.releasePaced() }
        pacingTimer = timer
        timer.resume()
    }
    /// Timer path: release held PCM as the picture clock catches
    /// up, even when no new PCM is arriving (pause -> play).
    private func releasePaced() {
        guard hasConsumer() else {
            // No consumer yet (recognizer restarting): keep
            // held audio, just stop the timer; setOnBuffer /
            // next emit restarts release. Dropping it here
            // starved the next analyzer (build 39).
            pacingLock.lock()
            pacingTimer?.cancel(); pacingTimer = nil
            pacingLock.unlock()
            return
        }
        pacingLock.lock()
        let releasable = collectReleasableLocked()
        pacingLock.unlock()
        for item in releasable { deliver(item.buffer, stamp: item.start) }
    }
    func emit(bufferList: UnsafeMutablePointer<AudioBufferList>, frames: CMItemCount) {
        guard var format else { return }
        guard let avFormat = AVAudioFormat(streamDescription: &format) else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: avFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        // Copy (tap buffers are reused)
        let src = UnsafeMutableAudioBufferListPointer(bufferList)
        let dst = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for i in 0..<min(src.count, dst.count) {
            if let s = src[i].mData, let d = dst[i].mData {
                memcpy(d, s, min(Int(src[i].mDataByteSize), Int(dst[i].mDataByteSize)))
            }
        }
        emit(buffer: buffer)
    }
    /// Single-engine VLC audio: raw 16kHz mono s16le PCM decoded
    /// by the same VLC instance that renders picture+sound.
    func emitPCM16(_ data: Data) {
        let frames = data.count / 2
        guard frames > 0,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                      sampleRate: 16000, channels: 1,
                                      interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: fmt,
                                            frameCapacity: AVAudioFrameCount(frames)),
              let dst = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(dst, base, frames * 2)
            }
        }
        emit(buffer: buffer)
    }
    /// FFmpeg pipeline PCM (v2.0): same 16kHz mono s16le, but
    /// stamped with the frame's real PTS instead of the
    /// cumulative content timeline the sout tap had to guess.
    func emitPCM16(_ data: Data, pts: Double) {
        let frames = data.count / 2
        guard frames > 0,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                      sampleRate: 16000, channels: 1,
                                      interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: fmt,
                                            frameCapacity: AVAudioFrameCount(frames)),
              let dst = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(dst, base, frames * 2)
            }
        }
        emit(buffer: buffer, pts: pts)
    }
    func emit(buffer: AVAudioPCMBuffer) { emit(buffer: buffer, pts: nil) }
    func emit(buffer: AVAudioPCMBuffer, pts: Double?) {
        // No consumer and not buffering (scrub isolation, stopped
        // pipeline): drop instead of queueing stale-position PCM,
        // but still advance the content timeline so PCM after a
        // recognizer restart keeps its true position.
        guard hasConsumer() else {
            if clockProvider != nil {
                let rate = buffer.format.sampleRate
                let duration = rate > 0
                    ? Double(buffer.frameLength) / rate : 0.2
                pacingLock.lock()
                if pacingNextContent != nil {
                    pacingNextContent! += duration
                }
                pacingLock.unlock()
            }
            return
        }
        if !sawBuffer {
            sawBuffer = true
            onFirstBuffer?()
        }
        // Audible-energy check (peak, strided) throttled to ~1/s:
        // lets the controller tell speech/music from silence when
        // deciding whether no-result means a stuck pipeline.
        if Date().timeIntervalSince(lastEnergyReport) > 1 {
            var peak: Float = 0
            if let channels = buffer.floatChannelData, buffer.frameLength > 0 {
                let samples = channels[0]
                var i = 0
                while i < Int(buffer.frameLength) {
                    peak = max(peak, abs(samples[i])); i += 32
                }
            } else if let channels = buffer.int16ChannelData, buffer.frameLength > 0 {
                let samples = channels[0]
                var i = 0
                while i < Int(buffer.frameLength) {
                    peak = max(peak, abs(Float(samples[i])) / 32768); i += 32
                }
            }
            if peak > 0.015 {
                lastEnergyReport = Date()
                onSpeechEnergy?()
            }
        }
        guard clockProvider != nil else {
            deliver(buffer, stamp: -1) // AV tap fallback: realtime
            return
        }
        let rate = buffer.format.sampleRate
        let duration = rate > 0 ? Double(buffer.frameLength) / rate : 0.2
        pacingLock.lock()
        // Build 103: pre-anchor PCM inside the seek-boost
        // window is stale (old pipeline still emitting after
        // a scrub / retry / fallback re-anchor, or keyframe
        // audio before the target). Server-audio starts at
        // the target and original-file seek discards before
        // it, so pts < base-0.5 can only be old-position
        // speech; feeding it re-poisons the recognizer
        // behind the fresh stream.
        if let pts, let base = pacingBase,
           pts < base - 0.5, Date() < seekBoostUntil {
            preAnchorDropped += 1
            let dropped = preAnchorDropped
            pacingLock.unlock()
            if dropped == 1 || dropped % 25 == 0 {
                AppLog.write("subtitle",
                    "pcm pacing pre-anchor drop pts=\(String(format: "%.1f", pts)) base=\(String(format: "%.1f", base)) dropped=\(dropped)")
            }
            return
        }
        if let pts, let next = pacingNextContent,
           abs(pts - next) > 20 {
            // Build 79: stale-position PCM (FFmpeg opened
            // late at 0 while pacing was anchored at a seek
            // target, log 2026-12-25 15:05) must never enter
            // the recognizer: it poisoned timestamps and lag
            // grew 2s -> 7s. Drop until the FFmpeg seek
            // lands near the anchored timeline. Normal PTS
            // is sequential (== next), so build-33 flow is
            // untouched.
            pacingLock.unlock()
            return
        }
        // Build 102: catch-up exemption inside the seek
        // boost window for audio at/after the seek target:
        // cold-restart PCM legitimately lags the travelling
        // picture clock; dropping it + restarting audio
        // again was the scrub-to-dialogue first-cue loss.
        let seekCatchupExempt = Date() < seekBoostUntil
            && (pacingBase.map { (pts ?? -1) >= $0 - 0.5 }
                ?? false)
        if let pts, let clock = clockProvider?(),
           clock.isFinite, clock - (pts + duration) > 5,
           !seekCatchupExempt,
           !clockAnchorPending,
           // Catch-up only on a TRUSTED clock: bounded by
           // duration, content inside duration, and not
           // displaced from the pacing anchor. An invalid
           // clock (6186.7s on 1567s) must neither drop
           // PCM nor restart server-audio at that startSec;
           // the buffer falls through to normal pacing.
           boundedClockLocked(clock),
           boundedClockLocked(pts),
           clockAnchor.map({ anchor in
               clock <= anchor
                   + Date().timeIntervalSince(clockAnchorAt) * 2.5 + 5
           }) ?? true {
            // Build 83 catch-up: content >5s behind picture
            // is stale; never feed it to the recognizer.
            // Ask engine (throttled) to restart audio at
            // the picture clock; sequential decode alone
            // cannot close a 35s gap on a slow link.
            catchupDropped += 1
            let now = Date()
            let fire = now.timeIntervalSince(lastCatchupAt) > 5
            if fire { lastCatchupAt = now }
            let dropped = catchupDropped
            pacingLock.unlock()
            if fire || dropped % 25 == 0 {
                AppLog.write("subtitle", "pcm pacing catchup lagSec=\(String(format: "%.1f", clock - pts)) clock=\(String(format: "%.1f", clock)) dropped=\(dropped) restart=\(fire)")
            }
            if fire { onPacingCatchup?(clock) }
            return
        }
        if let pts {
            // Real PTS: trust it over the cumulative timeline.
            // A backward jump means a seek the queue has not
            // seen; drop held audio from the old position.
            if let next = pacingNextContent, pts < next - 1.0 {
                pacingQueue = []
            }
            pacingNextContent = pts
        }
        if pacingNextContent == nil {
            // First PCM of an epoch without an explicit anchor
            // (should not happen: load/seek reset): anchor at the
            // picture clock.
            pacingNextContent = max(clockProvider?() ?? 0, 0)
        }
        // Build 83 backpressure: queue at cap (picture clock
        // travelling/stalled, e.g. swipe-back resume) pauses
        // the producer instead of dropping the OLDEST audio
        // (log 2026-12-25: 30 buffers dropped). Release timer
        // drains meanwhile; wait outside pacingLock, bounded
        // 3s, then drop the NEWEST buffer only.
        let expectedNext = pacingNextContent
        let waitDeadline = Date().addingTimeInterval(3)
        while let first = pacingQueue.first,
              let last = pacingQueue.last,
              last.end - first.start > pacingCapSec,
              Date() < waitDeadline {
            pacingLock.unlock()
            Thread.sleep(forTimeInterval: 0.05)
            pacingLock.lock()
            // Timeline re-anchored while waiting: this buffer
            // belongs to the old position, drop it.
            if pacingNextContent != expectedNext {
                pacingLock.unlock()
                return
            }
        }
        if let first = pacingQueue.first,
           let last = pacingQueue.last,
           last.end - first.start > pacingCapSec + duration {
            pacingDropped += 1
            let dropped = pacingDropped
            pacingLock.unlock()
            AppLog.write("subtitle", "pcm pacing backpressure drop-newest totalDropped=\(dropped) queueSec=\(String(format: "%.1f", last.end - first.start))")
            return
        }
        let start = pacingNextContent!
        let end = start + duration
        pacingNextContent = end
        pacingQueue.append((buffer, start, end))
        pacingReceived += 1
        noteAudioAdvance()
        if pacingReceived % 25 == 0 {
            let queueSec = (pacingQueue.last?.end ?? end)
                - (pacingQueue.first?.start ?? end)
            let clockNow = clockProvider?() ?? -1
            AppLog.write("subtitle", "pcm pacing received=\(pacingReceived) queueSec=\(String(format: "%.1f", max(queueSec, 0))) clock=\(String(format: "%.1f", clockNow)) nextContent=\(String(format: "%.1f", end)) lagSec=\(String(format: "%.1f", clockNow - end))")
        }
        let releasable = collectReleasableLocked()
        ensurePacingTimerLocked()
        pacingLock.unlock()
        for item in releasable { deliver(item.buffer, stamp: item.start) }
    }
}
func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
    if buffer.format == format { return buffer }
    guard let converter = AVAudioConverter(from: buffer.format, to: format) else { return nil }
    let ratio = format.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
    guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
    var error: NSError?; var fed = false
    converter.convert(to: out, error: &error) { _, status in
        if fed { status.pointee = .noDataNow; return nil }
        fed = true; status.pointee = .haveData; return buffer
    }
    return error == nil && out.frameLength > 0 ? out : nil
}


/// Build 49 PiP arbitration (Scott confirmed 2026-12-24):
/// ONE entry point records who owns the single system PiP
/// slot (video / task / none); only one window at a time.
/// Manual video PiP has priority: task PiP never auto-opens
/// while video PiP is starting/floating, and a manual video
/// start first yields (stops) the task PiP, then starts.
/// When video PiP closes while the app is in the background
/// and a download/generation task is still active, the task
/// PiP takes over (handoff); returning to the foreground
/// never pops it. A manual task-PiP close is honoured for
/// the whole task round (see PregenManager suppression).
/// The two settings switches stay independent: videoPiP
/// Enabled off = no video PiP at all, manual included;
/// pregenPiPEnabled off = no automatic task PiP. Downloads
/// keep their background URLSession and generation its
/// background-audio keep-alive either way, so losing the
/// PiP slot never loses the task itself.
@MainActor
final class PiPArbiter {
    static let shared = PiPArbiter()
    enum Owner: String { case none, video, task }
    /// Last recorded owner (transitions are logged).
    private(set) var recordedOwner: Owner = .none
    /// Live owner derived from the two controllers; video
    /// wins ties because a manual video start yields the
    /// task window before floating.
    var owner: Owner {
        if PiPManager.shared.isStartingOrActive || VLCEngine.anyPiPActive {
            return .video
        }
        if PregenPiPManager.shared.isStartingOrActive { return .task }
        return .none
    }
    private func record(_ next: Owner, _ why: String) {
        guard recordedOwner != next else { return }
        AppLog.write("pip", "arbiter owner \(recordedOwner.rawValue) -> \(next.rawValue) (\(why))")
        recordedOwner = next
    }
    /// Task PiP may start only when video PiP does not own
    /// (or is not claiming) the slot.
    var canStartTaskPiP: Bool { owner != .video }
    /// Unified manual-video entry: yield the task window
    /// first (both AVPlayer and VLC toggles land here via
    /// PregenPiPManager.yieldToVideoPiP), record ownership,
    /// then run the engine's own start.
    func requestVideoPiP(start: @escaping () -> Void) {
        PregenPiPManager.shared.yieldToVideoPiP { [weak self] in
            self?.record(.video, "manual video start")
            start()
        }
    }
    func noteTaskPiPStarting() { record(.task, "task start") }
    func noteTaskPiPStopped() {
        if owner != .video { record(.none, "task stopped") }
    }
    /// Video PiP released the slot (closed / failed /
    /// timed out, either engine). Background + active
    /// task = task PiP handoff; foreground = no pop.
    func videoPiPReleased(reason: String) {
        record(owner == .task ? .task : .none, reason)
        PregenManager.shared.reconcileAutoPiP(reason: reason)
    }
}

/// 小窗播放 (PiP): retains the player layer's view + controller so
/// the floating window survives leaving the app. Scott
/// 2026-12-24 semantics: 设置「退后台启动小窗」only controls
/// automatic start-from-inline on backgrounding
/// (canStartPictureInPictureAutomaticallyFromInline = switch in
/// attach()). Manual start from 更多选单 (toggle) always works,
/// switch on or off, and never writes the switch. Explicit
/// close (✕) stops PiP first — closing means ending playback.
@MainActor
final class PiPManager: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    static let shared = PiPManager()
    @Published var isActive = false
    private var startRequested = false
    /// Build 111: manual PiP close suppresses background
    /// auto-start this session; manual tap / stopIfActive
    /// (session end) clears it.
    private var pipManualCloseSuppressed = false
    private var pipAppStopRequested = false
    // Build 37: same silent-drop guard as PregenPiPManager --
    // a startRequested stuck true here would block the
    // generation PiP forever via arbitration.
    private var startWatchdog: DispatchWorkItem?
    var isStartingOrActive: Bool { startRequested || isActive || controller?.isPictureInPictureActive == true }
    private var controller: AVPictureInPictureController?
    private weak var playerView: PlayerUIView?
    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    /// Attach to the on-screen player view (called when it appears).
    func attach(view: PlayerUIView) {
        playerView = view
        // Controller always attached (manual start must work
        // with the switch off); the switch only drives
        // automatic start-from-inline on backgrounding.
        guard isSupported, let layer = view.layer as? AVPlayerLayer else { return }
        if controller?.playerLayer !== layer {
            controller = AVPictureInPictureController(playerLayer: layer)
            controller?.delegate = self
        }
        refreshAutoStartSetting()
    }
    /// 设置「退后台启动小窗」-> auto-from-inline only.
    /// Called from attach() and live from Settings onChange.
    private var lastAutoFromInline: Bool?
    func refreshAutoStartSetting() {
        // Build 112 source prevention (AVPlayer path):
        // canStart...FromInline is false whenever the
        // switch is off or PiP was manually closed this
        // session, so the system never auto-starts (and
        // never flashes) the window on backgrounding.
        // Manual toggle startPictureInPicture is explicit
        // and unaffected. Logged on change so the log
        // distinguishes source-blocked from the old
        // start-then-stop defence in willStart.
        let allowed = (UserDefaults.standard
            .object(forKey: "videoPiPEnabled") as? Bool ?? true)
            && !pipManualCloseSuppressed
        controller?.canStartPictureInPictureAutomaticallyFromInline =
            allowed
        if lastAutoFromInline != allowed {
            lastAutoFromInline = allowed
            let reason = pipManualCloseSuppressed
                ? "manualClose"
                : (allowed ? "switch-on" : "switch-off")
            AppLog.write("player", "pip autoFromInline=\(allowed) reason=\(reason)")
        }
    }
    func toggle() {
        // Manual start: always allowed, whatever the
        // 退后台启动小窗 switch says; never writes it.
        if controller == nil, let playerView {
            // Build 113: manual tap must arm now, not fail
            // silently because attach never ran / layer
            // changed. Auto switch never blocks manual.
            attach(view: playerView)
            AppLog.write("player", "pip manual arm reattached controllerReady=\(controller != nil) supported=\(isSupported)")
        }
        guard let controller else {
            AppLog.write("player", "pip manual start result=failed reason=no-controller supported=\(isSupported)")
            return
        }
        if controller.isPictureInPictureActive || startRequested {
            startRequested = false
            pipManualCloseSuppressed = true
            pipAppStopRequested = true
            refreshAutoStartSetting()
            controller.stopPictureInPicture()
            AppLog.write("player", "pip manualClose suppressed=true reason=toggle")
        } else {
            pipManualCloseSuppressed = false
            refreshAutoStartSetting()
            // Manual video PiP wins (build 28): if the generation
            // PiP is starting/floating it yields first, then the
            // video PiP starts -- never two PiPs, never -1001.
            PiPArbiter.shared.requestVideoPiP { [weak self] in
                guard let self, let controller = self.controller,
                      !controller.isPictureInPictureActive, !self.startRequested
                else { return }
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                self.startRequested = true
                controller.startPictureInPicture()
                AppLog.write("player", "pip manual start result=requested possible=\(controller.isPictureInPicturePossible) priority=true")
                self.startWatchdog?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    Task { @MainActor in
                        guard let self, self.startRequested, !self.isActive,
                              self.controller?.isPictureInPictureActive != true else { return }
                        AppLog.write("player", "pip start timeout: no willStart in 4s, resetting startRequested")
                        self.startRequested = false
                    PiPArbiter.shared.videoPiPReleased(reason: "video-pip-timeout")
                    }
                }
                self.startWatchdog = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
            }
        }
        AppLog.write("player", "pip toggle active=\(controller.isPictureInPictureActive)")
    }
    func stopIfActive() {
        pipAppStopRequested = true
        pipManualCloseSuppressed = false
        refreshAutoStartSetting()
        if controller?.isPictureInPictureActive == true || startRequested {
            startRequested = false
            controller?.stopPictureInPicture()
        }
    }
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            // Defence in depth: block only an AUTOMATIC
            // start (no manual request in flight) while
            // 退后台启动小窗 is off; manual starts pass.
            if self.pipManualCloseSuppressed, !self.startRequested {
                AppLog.write("player", "pip autoStart suppressed reason=manualClose")
                self.isActive = false
                self.pipAppStopRequested = true
                pictureInPictureController.stopPictureInPicture()
                return
            }
            guard (UserDefaults.standard.object(forKey: "videoPiPEnabled") as? Bool ?? true)
                    || self.startRequested else {
                AppLog.write("player", "pip auto-start blocked: auto-start switch off, stopping")
                self.isActive = false; self.startRequested = false
                pictureInPictureController.stopPictureInPicture()
                return
            }
            self.isActive = true
            self.startWatchdog?.cancel(); self.startWatchdog = nil
            AppLog.write("player", "pip will start")
        }
    }
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = true
            self.startWatchdog?.cancel(); self.startWatchdog = nil
            AppLog.write("player", "pip did start")
        }
    }
    nonisolated func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in AppLog.write("player", "pip will stop") }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            if self.isActive, !self.pipAppStopRequested,
               UIApplication.shared.applicationState != .active {
                self.pipManualCloseSuppressed = true
                self.refreshAutoStartSetting()
                AppLog.write("player", "pip manualClose suppressed=true reason=system-close")
            }
            self.pipAppStopRequested = false
            self.isActive = false; self.startRequested = false
            self.startWatchdog?.cancel(); self.startWatchdog = nil
            AppLog.write("player", "pip did stop")
            // Video PiP released the single PiP slot.
            // Build 42: foreground reconcile does not pop
            // the task PiP (it opens on backgrounding);
            // this only refreshes/closes as appropriate.
            PiPArbiter.shared.videoPiPReleased(reason: "video-pip-stopped")
        }
    }
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        let desc = "\((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)"
        Task { @MainActor in
            self.isActive = false; self.startRequested = false
            self.startWatchdog?.cancel(); self.startWatchdog = nil
            AppLog.write("player", "pip failed to start \(desc)")
            PiPArbiter.shared.videoPiPReleased(reason: "video-pip-failed")
        }
    }
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        // The player cover is still presented underneath (PiP was
        // started from it / auto-started on leaving the app), so
        // the interface is already restored.
        completionHandler(true)
    }
}


/// 任务小窗：16:9（Scott 2026-12-24）。Build 51 改
/// dummy AVPlayer 循环视频层：进度卡（片名 / 总进度 /
/// 速度）烧进 640x360 H.264 帧，AVPlayerLayer 真视频
/// 播放 + canStartPictureInPictureAutomaticallyFromInline，
/// 系统对真视频的自动小窗可靠得多。此前 sample-buffer
/// 层 resign 时 12/12 被 -1001 拒绝（log 2026-12-24
/// 04:59，prepared+possible=true 仍拒，手动开成功）。
/// 下载与生成共用（PregenManager.taskPiP* 汇总）；PiP
/// 活跃 + 后台音频会话使 App 切到其他 App 时不被挂起。
/// 启动只发一次（删重复硬启动）：显式 start 失败且正
/// 在退后台时保留 controller 等 auto-inline 浮起，宽限
/// 期满仍未浮起才报失败，不再后台硬重试。
@MainActor
final class PregenPiPManager: NSObject, AVPictureInPictureControllerDelegate {
    static let shared = PregenPiPManager()
    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var hostView: UIView?
    private var controller: AVPictureInPictureController?
    private var percent = 0
    private var title = ""
    private var detail = ""
    /// Pre-created while foreground (host parked on top at
    /// alpha 0.01, dummy playing muted) so resign-active /
    /// auto-inline can float instantly. Prepared alone
    /// never pops in the foreground; it floats only on
    /// backgrounding (auto-inline) or explicit start().
    /// Manual close / toggle off / task end destroy the
    /// controller, so suppression still holds.
    private var prepared = false
    var isPrepared: Bool { prepared && controller != nil }
    private var pendingStart = false
    private var startRequested = false
    private var startRequestedAt: Date?
    private var willStartReceived = false
    private var startIsAuto = false
    private var startWatchdog: DispatchWorkItem?
    private var autoGraceWork: DispatchWorkItem?
    private var possibleObservation: NSKeyValueObservation?
    private weak var lastWindow: UIWindow?
    private var endObserver: NSObjectProtocol?
    /// Dummy-frame regeneration: throttled, alternating
    /// files so the playing item's file is never rewritten
    /// under it.
    private var dummyToken = 0
    private var dummyFlip = false
    private var dummyDirty = false
    private var dummyWork: DispatchWorkItem?
    private var lastDummyRender: Date = .distantPast
    /// Report auto-start failure / user closing the window
    /// back to PregenManager for the task-page hint.
    /// Failure never cancels the task itself.
    var onFailure: ((String) -> Void)?
    var onUserClosed: (() -> Void)?
    var isActive: Bool { controller?.isPictureInPictureActive == true }
    var isStartingOrActive: Bool { pendingStart || startRequested || isActive }
    var stateDescription: String {
        "pending=\(pendingStart) requested=\(startRequested) active=\(isActive) possible=\(controller?.isPictureInPicturePossible ?? false) willStart=\(willStartReceived) rate=\(player?.rate ?? -1) itemStatus=\(player?.currentItem?.status.rawValue ?? -1)"
    }

    /// Pre-create everything while foreground; does NOT
    /// float the window in the foreground.
    func prepare(percent: Int, title: String = "", detail: String = "", in window: UIWindow?) {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              !isStartingOrActive else { return }
        if isPrepared {
            self.percent = percent
            if !title.isEmpty { self.title = title }
            self.detail = detail
            scheduleDummyUpdate()
            return
        }
        build(percent: percent, title: title, detail: detail, in: window, autoStart: false)
    }

    func start(percent: Int, title: String = "", detail: String = "", in window: UIWindow?, auto: Bool = false) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        // Single claim (build 51): resign + background
        // reconcile + failure retry used to hard-start
        // repeatedly (log 2026-12-24 04:59:50 background
        // re-start after auto failed). One start in
        // flight; repeat calls only refresh content. A
        // manual tap claims the in-flight start so
        // foreground return will not cancel it.
        if isStartingOrActive && !recoverStuckStart() {
            if !auto { startIsAuto = false }
            self.percent = percent
            if !title.isEmpty { self.title = title }
            self.detail = detail
            scheduleDummyUpdate()
            AppLog.write("pregen", "pregen pip start deduped: already starting/active \(stateDescription)")
            return
        }
        startIsAuto = auto
        self.percent = percent
        if !title.isEmpty { self.title = title }
        self.detail = detail
        if isPrepared {
            prepared = false
            lastWindow = window ?? lastWindow
            if let host = hostView, let win = window ?? host.window {
                host.frame = CGRect(x: (win.bounds.width - 320) / 2,
                                    y: win.safeAreaInsets.top + 12,
                                    width: 320, height: 180)
                host.alpha = 1
                playerLayer?.frame = host.bounds
                win.addSubview(host)
            }
            activateAudioSession()
            player?.play()
            pendingStart = true
            scheduleDummyUpdate()
            AppLog.write("pregen", "pregen pip start from prepared dummy player percent=\(percent) possible=\(controller?.isPictureInPicturePossible ?? false) appState=\(UIApplication.shared.applicationState.rawValue)")
            tryStart()
            armStartWatchdog()
            return
        }
        build(percent: percent, title: title, detail: detail, in: window, autoStart: true)
    }

    private func build(percent: Int, title: String, detail: String = "", in window: UIWindow?, autoStart: Bool) {
        self.percent = percent
        if !title.isEmpty { self.title = title }
        self.detail = detail
        if isStartingOrActive {
            if recoverStuckStart() {
                AppLog.write("pregen", "pregen pip stuck start recovered, retrying percent=\(percent)")
            } else {
                scheduleDummyUpdate()
                AppLog.write("pregen", "pregen pip start ignored: already starting/active percent=\(percent) \(stateDescription)")
                return
            }
        }
        lastWindow = window
        let player = AVPlayer()
        player.isMuted = true
        player.actionAtItemEnd = .none
        player.automaticallyWaitsToMinimizeStalling = false
        if let url = Self.existingDummyURL() {
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
        }
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        layer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        let host = UIView(frame: layer.frame)
        host.backgroundColor = .black
        host.isUserInteractionEnabled = false
        host.layer.addSublayer(layer)
        if let window {
            // Visible 320x180 card at the top for the start
            // transition (never over the subtitle bar);
            // prepared host stays on top at alpha 0.01 --
            // invisible in practice, not occluded, so
            // isPictureInPicturePossible turns true and
            // auto-inline can float it on backgrounding.
            host.frame = CGRect(x: (window.bounds.width - 320) / 2,
                                y: window.safeAreaInsets.top + 12,
                                width: 320, height: 180)
            host.alpha = autoStart ? 1 : 0.01
            host.layer.cornerRadius = 16
            host.clipsToBounds = true
            layer.frame = host.bounds
            window.addSubview(host)
        }
        self.player = player
        playerLayer = layer
        hostView = host
        registerEndObserver()
        guard let controller = AVPictureInPictureController(playerLayer: layer) else {
            AppLog.write("pregen", "pregen pip dummy controller init failed (PiP unsupported for layer)")
            player.pause(); player.replaceCurrentItem(with: nil)
            self.player = nil; playerLayer = nil
            host.removeFromSuperview(); hostView = nil
            onFailure?("pip-controller-init-failed")
            return
        }
        controller.delegate = self
        controller.requiresLinearPlayback = true
        // Build 54 (Scott 2026-12-24): no system timeline
        // bar on the task window -- the dummy loop's 2s
        // duration is not task progress (that is burned
        // into the card). requiresLinearPlayback only
        // hides skip buttons; the timeline + play/pause
        // overlay still shows. controlsStyle 1 hides
        // timeline/play/pause/skip, keeps close/restore.
        // Guarded: if a future iOS drops the key, skip
        // silently instead of crashing on KVC.
        if controller.responds(to: NSSelectorFromString("setControlsStyle:")) {
            controller.setValue(1, forKey: "controlsStyle")
        }
        // The whole point of the dummy player: a genuinely
        // playing AVPlayerLayer floats automatically on
        // backgrounding, like any video app.
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        self.controller = controller
        activateAudioSession()
        player.play()
        pendingStart = autoStart
        prepared = !autoStart
        possibleObservation?.invalidate()
        possibleObservation = controller.observe(\.isPictureInPicturePossible,
                                                 options: [.initial, .new]) { [weak self] _, change in
            let possible = change.newValue ?? false
            Task { @MainActor in
                AppLog.write("pregen", "pregen pip possible=\(possible) prepared=\(self?.prepared ?? false) appState=\(UIApplication.shared.applicationState.rawValue)")
                self?.tryStart()
            }
        }
        scheduleDummyUpdate(force: true)
        AppLog.write("pregen", "pregen pip \(autoStart ? "start" : "prepared") dummy percent=\(percent) possible=\(controller.isPictureInPicturePossible) appState=\(UIApplication.shared.applicationState.rawValue) window=\(window != nil) hostInWindow=\(host.window != nil)")
        if autoStart {
            tryStart()
            armStartWatchdog()
        }
    }

    private func activateAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            let ns = error as NSError
            AppLog.write("pregen", "pregen pip audio session failed domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription)")
        }
    }

    func update(percent: Int, detail: String? = nil) {
        let changed = percent != self.percent
            || (detail != nil && detail != self.detail)
        self.percent = percent
        if let detail { self.detail = detail }
        if changed && (isActive || isPrepared || isStartingOrActive) {
            scheduleDummyUpdate()
        }
    }

    /// Refresh an already-floating window's title/percent
    /// WITHOUT any start path.
    func refresh(percent: Int, title: String, detail: String = "") {
        self.percent = percent
        if !title.isEmpty { self.title = title }
        self.detail = detail
        if isActive || isPrepared { scheduleDummyUpdate() }
    }

    private func tryStart() {
        // A merely prepared controller must never float in
        // the foreground via the explicit path; auto-inline
        // handles backgrounding.
        guard !prepared, pendingStart, !startRequested, let controller,
              !controller.isPictureInPictureActive else { return }
        guard controller.isPictureInPicturePossible else { return }
        // Arbitration gate: never claim the slot while a
        // manual video PiP owns it.
        guard PiPArbiter.shared.canStartTaskPiP else {
            pendingStart = false
            AppLog.write("pregen", "pregen pip start deferred: video pip owns slot (arbiter)")
            return
        }
        PiPArbiter.shared.noteTaskPiPStarting()
        pendingStart = false
        startRequested = true
        willStartReceived = false
        startRequestedAt = Date()
        player?.play()
        controller.startPictureInPicture()
        AppLog.write("pregen", "pregen pip startPictureInPicture called (single) \(stateDescription)")
    }

    /// One watchdog, no hard retries: if willStart never
    /// arrives, an auto start that is already leaving the
    /// foreground gets a short grace for auto-inline to
    /// float it; anything else tears down and reports.
    private func armStartWatchdog() {
        startWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, !self.willStartReceived, !self.isActive,
                      self.pendingStart || self.startRequested else { return }
                AppLog.write("pregen", "pregen pip start watchdog: no willStart in 4s \(self.stateDescription) appState=\(UIApplication.shared.applicationState.rawValue)")
                if self.startIsAuto && UIApplication.shared.applicationState != .active {
                    self.armAutoGrace(reason: "watchdog")
                } else if self.startIsAuto {
                    // Back in foreground: re-prepare, never pop.
                    self.resetToPrepared()
                } else {
                    self.teardown()
                    self.onFailure?("start-timeout")
                }
            }
        }
        startWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    /// Explicit start refused while leaving: keep the
    /// controller alive briefly so auto-inline can still
    /// float the dummy layer on backgrounding. No second
    /// hard start is issued. Grace expiry = real failure.
    private func armAutoGrace(reason: String, failure: String = "auto-inline-timeout") {
        guard autoGraceWork == nil else { return }
        AppLog.write("pregen", "pregen pip auto-inline grace (\(reason)): waiting for system float, no hard retry")
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.autoGraceWork = nil
                guard !self.willStartReceived, !self.isActive else { return }
                if UIApplication.shared.applicationState == .active {
                    self.resetToPrepared()
                    return
                }
                AppLog.write("pregen", "pregen pip auto-inline grace expired, reporting failure; task continues")
                self.teardown()
                self.onFailure?(failure)
            }
        }
        autoGraceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    /// Foreground return with an auto start still pending:
    /// park back to prepared instead of popping or
    /// destroying; next resign starts from prepared.
    private func resetToPrepared() {
        startWatchdog?.cancel(); startWatchdog = nil
        autoGraceWork?.cancel(); autoGraceWork = nil
        pendingStart = false
        startRequested = false
        startRequestedAt = nil
        prepared = controller != nil
        hostView?.alpha = 0.01
        PiPArbiter.shared.noteTaskPiPStopped()
        AppLog.write("pregen", "pregen pip reset to prepared (foreground return)")
    }

    /// Manual-tap recovery: a requested start stale >4s
    /// with no confirmation is torn down so the caller
    /// falls through to a fresh start. An auto start in
    /// its auto-inline grace is NOT stuck.
    @discardableResult
    func recoverStuckStart() -> Bool {
        guard startRequested, !willStartReceived, !isActive,
              autoGraceWork == nil,
              let at = startRequestedAt,
              Date().timeIntervalSince(at) > 4 else { return false }
        AppLog.write("pregen", "pregen pip stuck start force-reset age=\(String(format: "%.1f", Date().timeIntervalSince(at)))s \(stateDescription)")
        teardown()
        return true
    }

    private func teardown() {
        startWatchdog?.cancel(); startWatchdog = nil
        autoGraceWork?.cancel(); autoGraceWork = nil
        dummyWork?.cancel(); dummyWork = nil
        dummyToken += 1
        pendingStart = false; startRequested = false
        prepared = false
        // Every teardown path releases the arbiter slot.
        PiPArbiter.shared.noteTaskPiPStopped()
        willStartReceived = false; startRequestedAt = nil
        possibleObservation?.invalidate(); possibleObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if isActive { controller?.stopPictureInPicture() }
        controller = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil; playerLayer = nil
        hostView?.removeFromSuperview(); hostView = nil
    }

    func stop() { teardown() }

    /// Foreground return cancels a pending AUTOMATIC
    /// start (manual starts stay). Parks to prepared so
    /// the next resign is instant.
    func cancelAutoRetryOnForegroundReturn() {
        guard startIsAuto, pendingStart || startRequested, !isActive else { return }
        resetToPrepared()
    }

    /// Manual video PiP takeover: stop the task PiP and
    /// run `startVideo` once the system has had a beat to
    /// release the single PiP slot. The task itself is
    /// untouched.
    func yieldToVideoPiP(_ startVideo: @escaping () -> Void) {
        guard isStartingOrActive || isPrepared else {
            PiPArbiter.shared.noteTaskPiPStopped()
            startVideo(); return
        }
        AppLog.write("pregen", "pregen pip yielding to manual video pip")
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            startVideo()
        }
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.controller else { return }
            // Never fade the host: PiP mirrors its alpha.
            self.hostView?.alpha = 1
            if let host = self.hostView, let win = host.window {
                win.insertSubview(host, at: 0)
            }
            self.willStartReceived = true
            self.prepared = false
            self.pendingStart = false
            self.startWatchdog?.cancel(); self.startWatchdog = nil
            self.autoGraceWork?.cancel(); self.autoGraceWork = nil
            PiPArbiter.shared.noteTaskPiPStarting()
            self.player?.play()
            AppLog.write("pregen", "pregen pip will start (dummy player)")
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.controller else { return }
            self.willStartReceived = true
            self.startRequested = true
            if let host = self.hostView, let win = host.window {
                win.insertSubview(host, at: 0)
            }
            self.startWatchdog?.cancel(); self.startWatchdog = nil
            self.autoGraceWork?.cancel(); self.autoGraceWork = nil
            self.player?.play()
            // No forced item swap during the float
            // transition; throttled updates follow.
            self.scheduleDummyUpdate()
            AppLog.write("pregen", "pregen pip did start active=\(pictureInPictureController.isPictureInPictureActive)")
        }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.controller else { return }
            AppLog.write("pregen", "pregen pip will stop")
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.controller else { return }
            AppLog.write("pregen", "pregen pip did stop")
            // Controller still ours = user (or restore)
            // closed it; our own stop() nils it first.
            // Report so auto-reopen respects the manual
            // close for this task round.
            let cb = self.onUserClosed
            self.stop()
            PiPArbiter.shared.noteTaskPiPStopped()
            cb?()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        let desc = "\((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)"
        Task { @MainActor in
            guard pictureInPictureController === self.controller else { return }
            AppLog.write("pregen", "pregen pip failed to start \(desc) appState=\(UIApplication.shared.applicationState.rawValue) auto=\(self.startIsAuto); task continues")
            if self.startIsAuto && UIApplication.shared.applicationState != .active {
                // Refused during the resign transition:
                // keep the controller for auto-inline,
                // issue NO second hard start (build 50
                // log: background re-start also -1001).
                self.armAutoGrace(reason: "explicit-start-refused", failure: desc)
            } else {
                self.teardown()
                self.onFailure?(desc)
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }

    // MARK: - Dummy loop video (progress burned into frames)

    private func registerEndObserver() {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem,
                      item === self.player?.currentItem else { return }
                self.player?.seek(to: .zero)
                self.player?.play()
            }
        }
    }

    private static func dummyURL(flip: Bool) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent(flip ? "taskpip-dummy-b.mp4" : "taskpip-dummy-a.mp4")
    }

    private static func existingDummyURL() -> URL? {
        [dummyURL(flip: false), dummyURL(flip: true)]
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .max { a, b in
                let da = (try? FileManager.default.attributesOfItem(atPath: a.path)[.modificationDate] as? Date) ?? .distantPast
                let db = (try? FileManager.default.attributesOfItem(atPath: b.path)[.modificationDate] as? Date) ?? .distantPast
                return da < db
            }
    }

    /// Regenerate the burned-progress loop, throttled to
    /// at most one write per 1.5s; percent/title/detail
    /// changes coalesce into the next write.
    private func scheduleDummyUpdate(force: Bool = false) {
        guard controller != nil else { return }
        let elapsed = Date().timeIntervalSince(lastDummyRender)
        if force || elapsed >= 1.5 {
            renderDummy()
            return
        }
        dummyDirty = true
        guard dummyWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.dummyWork = nil
                if self.dummyDirty { self.renderDummy() }
            }
        }
        dummyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (1.5 - elapsed), execute: work)
    }

    private func renderDummy() {
        guard controller != nil else { return }
        dummyDirty = false
        lastDummyRender = Date()
        dummyToken += 1
        let token = dummyToken
        dummyFlip.toggle()
        let url = Self.dummyURL(flip: dummyFlip)
        let image = Self.renderCardImage(percent: percent, title: title, detail: detail)
        let pct = percent
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ok = Self.writeDummyVideo(image: image, to: url)
            Task { @MainActor in
                guard let self, ok, token == self.dummyToken,
                      let player = self.player else {
                    if !ok { AppLog.write("pregen", "pregen pip dummy write failed percent=\(pct)") }
                    return
                }
                player.replaceCurrentItem(with: AVPlayerItem(url: url))
                self.registerEndObserver()
                player.play()
                AppLog.write("pregen", "pregen pip dummy frame swapped percent=\(pct) active=\(self.isActive)")
                self.tryStart()
            }
        }
    }

    /// 2s, 12fps, 640x360 H.264 loop of the progress card.
    nonisolated private static func writeDummyVideo(image: UIImage, to url: URL) -> Bool {
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return false }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 640,
            AVVideoHeightKey: 360,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 400_000,
                AVVideoMaxKeyFrameIntervalKey: 12,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 640,
                kCVPixelBufferHeightKey as String: 360,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<24 {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { return false }
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard let buffer = pixelBuffer(from: image) else { return false }
            let pts = CMTime(value: CMTimeValue(frame), timescale: 12)
            if !adaptor.append(buffer, withPresentationTime: pts) { return false }
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        return writer.status == .completed
    }

    nonisolated private static func pixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferCGImageCompatibilityKey as String: true,
                                    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, 640, 360,
                                  kCVPixelFormatType_32BGRA, attrs as CFDictionary,
                                  &pb) == kCVReturnSuccess, let buffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 640, height: 360,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: 360); ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        image.draw(in: CGRect(x: 0, y: 0, width: 640, height: 360))
        UIGraphicsPopContext()
        return buffer
    }

    private static func appIconImage() -> UIImage? {
        if let img = UIImage(named: "AppIcon") { return img }
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let last = files.last,
           let img = UIImage(named: last) { return img }
        return nil
    }

    /// 16:9 progress card: app icon left, 片名 / 总进度% /
    /// 速度 right, progress line along the bottom. Burned
    /// into the dummy loop frames.
    private static func renderCardImage(percent: Int, title: String, detail: String) -> UIImage {
        let size = CGSize(width: 640, height: 360)
        return UIGraphicsImageRenderer(size: size).image { renderer in
            let ctx = renderer.cgContext
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let iconSide: CGFloat = 120
            let iconRect = CGRect(x: 36, y: (size.height - iconSide) / 2 - 20,
                                  width: iconSide, height: iconSide)
            if let icon = appIconImage() {
                let clip = UIBezierPath(roundedRect: iconRect, cornerRadius: 20)
                ctx.saveGState(); clip.addClip()
                icon.draw(in: iconRect)
                ctx.restoreGState()
            } else {
                let bg = UIBezierPath(roundedRect: iconRect, cornerRadius: 20)
                UIColor.white.setFill(); bg.fill()
                let y = "Y" as NSString
                let yFont = UIFont.systemFont(ofSize: 58, weight: .bold)
                let ySize = y.size(withAttributes: [.font: yFont])
                y.draw(at: CGPoint(x: iconRect.midX - ySize.width / 2,
                                   y: iconRect.midY - ySize.height / 2),
                       withAttributes: [.font: yFont, .foregroundColor: UIColor.black])
            }
            let textX = iconRect.maxX + 28
            let textW = size.width - textX - 28
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let titleText = (title.isEmpty ? "任务进行中" : title) as NSString
            titleText.draw(in: CGRect(x: textX, y: 72, width: textW, height: 88),
                           withAttributes: [.font: UIFont.systemFont(ofSize: 34, weight: .semibold),
                                            .foregroundColor: UIColor.white,
                                            .paragraphStyle: style])
            let pctText = "\(percent)%" as NSString
            pctText.draw(at: CGPoint(x: textX, y: 176),
                         withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 44, weight: .bold),
                                          .foregroundColor: UIColor.systemYellow])
            if !detail.isEmpty {
                (detail as NSString).draw(
                    in: CGRect(x: textX, y: 240, width: textW, height: 40),
                    withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 28, weight: .medium),
                                     .foregroundColor: UIColor(white: 0.85, alpha: 1),
                                     .paragraphStyle: style])
            }
            UIColor.systemYellow.setFill()
            ctx.fill(CGRect(x: 0, y: size.height - 10,
                            width: size.width * CGFloat(max(0, min(100, percent))) / 100,
                            height: 10))
        }
    }
}

/// Background pregeneration (build 17, user 2026-12-22):
/// generation lives in this singleton, not in the player view,
/// so leaving the player / playing another video with realtime
/// subtitles does not cancel it. Whisper transcription runs in
/// its task; cue translation runs on a SEPARATE translationTask
/// attached at the app root (ContentView), never hijacking the
/// playing video's realtime translation session. One job at a
/// time; the finished track is saved to the local cache and
/// any open player for that video picks it up via
/// completedRevision.
@MainActor
final class PregenManager: ObservableObject {
    static let shared = PregenManager()
    @Published private(set) var generating = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var phase = ""
    @Published private(set) var title = ""
    @Published private(set) var videoID = ""
    @Published private(set) var completedRevision = 0
    @Published private(set) var errorText = ""
    /// Failed/interrupted generation retained for the user to
    /// continue / regenerate / cancel (build 27). Persisted, so
    /// an unexpected end (app killed mid-generation) also comes
    /// back as a retained task instead of vanishing.
    @Published private(set) var retainedFailed = false
    /// Build 40 (user asked), timing revised build 42:
    /// the generation PiP is background keep-alive only.
    /// Foreground generation never pops it (job start,
    /// batch cross-item and foreground reconciles do not
    /// open it); leaving the app (willResignActive /
    /// scene inactive) with an active task opens it
    /// automatically. Returning to the foreground does
    /// not force it closed -- the user may close it
    /// manually, and it then stays closed for that
    /// foreground session and reopens on the next
    /// backgrounding. It still auto-closes when no task
    /// is active (finished / cancelled / failed).
    /// pipNotice explains on the task page when it could
    /// not open (video PiP occupying the slot, start
    /// failure, user closed it, auto disabled).
    @Published private(set) var pipNotice = ""
    /// Build 51 (user): first time the user taps 生成字幕 --
    /// never picked a model, or the picked model is not
    /// downloaded -- present the model choice sheet instead of
    /// silently downloading the default tier. The pending
    /// action runs with the chosen model (remembered, synced
    /// with Settings); cancelling generates nothing. Already
    /// chosen + downloaded (or downloading) proceeds directly.
    /// Host distinguishes the player fullScreenCover from the
    /// root tab view so exactly one sheet presents.
    enum ModelChoiceHost { case root, player }
    @Published private(set) var modelChoiceHost: ModelChoiceHost?
    @Published private(set) var modelChoiceInitial: WhisperModel = .base
    private var pendingModelChoice: ((WhisperModel) -> Void)?

    private func modelReady(_ model: WhisperModel) -> Bool {
        switch WhisperKitModelManager.shared.states[model] {
        case .downloaded, .downloading: return true
        default:
            // State cache may not have refreshed yet; a folder
            // on disk is downloaded whatever the cache says.
            return !WhisperKitModelManager.modelFolders(for: model).isEmpty
        }
    }

    /// Returns true when generation may proceed now (action
    /// already run with the intended model); false when the
    /// choice sheet is being presented and the action is held.
    @discardableResult
    func gateModelChoice(intended: WhisperModel,
                         host: ModelChoiceHost,
                         forcePresent: Bool = false,
                         action: @escaping (WhisperModel) -> Void) -> Bool {
        if !forcePresent && WhisperModel.hasChosen && modelReady(intended) {
            action(intended)
            return true
        }
        if pendingModelChoice != nil {
            AppLog.write("pregen", "model choice pending action replaced")
        }
        pendingModelChoice = action
        modelChoiceInitial = intended
        WhisperKitModelManager.shared.refresh()
        AppLog.write("pregen", "model choice presented intended=\(intended.rawValue) hasChosen=\(WhisperModel.hasChosen) ready=\(modelReady(intended))")
        // The player 字幕 menu sheet is dismissing as this is
        // tapped; presenting in the same beat is dropped by
        // SwiftUI, so present after the dismissal settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.pendingModelChoice != nil else { return }
            self.modelChoiceHost = host
        }
        return false
    }

    func confirmModelChoice(_ model: WhisperModel) {
        guard let action = pendingModelChoice else { return }
        pendingModelChoice = nil
        modelChoiceHost = nil
        WhisperModel.choose(model)
        AppLog.write("pregen", "model choice confirmed model=\(model.rawValue) downloaded=\(modelReady(model))")
        action(model)
    }

    func cancelModelChoice() {
        guard pendingModelChoice != nil else { return }
        pendingModelChoice = nil
        modelChoiceHost = nil
        AppLog.write("pregen", "model choice cancelled, nothing generated")
    }
    /// Job (generation id) whose auto PiP failed or was
    /// closed by the user: do not auto-reopen for that
    /// job in this foreground session; manual tap or the
    /// next backgrounding (appWillResignActive clears it)
    /// retries.
    private var pipSuppressedGeneration: Int?
    /// Build 48 manual priority: job the user manually
    /// closed the task PiP for. Unlike a failure
    /// suppression, resign-active must NOT lift this --
    /// auto-open never fights an explicit manual close
    /// for the same job; only a manual tap reopens it.
    private var pipManualClosedGeneration: Int?
    private var pipWindowRetry: DispatchWorkItem?
    /// Build 45: resign-active starts the keep-alive
    /// PiP IMMEDIATELY (build 43's 1.2s leave
    /// confirmation landed the start after
    /// backgrounding, appState=2, and AVKit refused it
    /// -1001). Control Centre / Face ID false alarms
    /// are undone by appDidBecomeActive auto-closing
    /// the auto-opened window on foreground return.
    /// True from resign-active until active again;
    /// lets the deferred no-key-window retry run while
    /// backgrounded in that leave.
    private var pipLeaveConfirmed = false
    /// Build 43 source mark: the floating task PiP was
    /// opened automatically (background keep-alive) vs
    /// by the user's manual tap. Returning to the
    /// foreground auto-closes only the automatic one;
    /// a manually opened window stays until the user
    /// closes it (or the task ends).
    private var pipOpenedAutomatically = false
    var hasActiveTask: Bool { generating || batchActive }
    /// Build 49: downloads share this keep-alive PiP.
    /// Generation and downloads are one task surface:
    /// foreground never pops it, resign-active opens it
    /// immediately (no waiting), a manual close is never
    /// auto-reopened for the same job, and it auto-closes
    /// only when BOTH are done. The frame is 16:9 and
    /// shows 片名 / 总进度 / 速度 (taskPiPDetail).
    var taskPiPActive: Bool {
        generating || DownloadManager.shared.hasActiveDownloads
    }
    /// Total progress: batch generation counts finished
    /// items, not just the current one; downloads use
    /// their aggregate bytes; both running shows the
    /// generation total with download speed in detail.
    var taskPiPPercent: Int {
        if generating {
            if batchActive, batchTotal > 0 {
                let done = Double(batchDone + batchSkipped + batchFailed)
                return Int(min(100, (done + progress)
                               / Double(batchTotal) * 100))
            }
            return Int(progress * 100)
        }
        return DownloadManager.shared.pipPercent
    }
    var taskPiPTitle: String {
        generating ? title : DownloadManager.shared.pipTitle
    }
    var taskPiPDetail: String {
        let dl = DownloadManager.shared
        var parts: [String] = []
        if generating {
            parts.append(batchActive
                ? "生成 \(batchPosition)/\(batchTotal)" : "生成字幕中")
        }
        if dl.hasActiveDownloads {
            parts.append("下载 \(dl.activeCount) 部 · \(dl.pipPercent)%")
            if dl.totalSpeed > 0 {
                parts.append(DownloadManager.sizeText(
                    Int64(dl.totalSpeed)) + "/s")
            }
        }
        return parts.joined(separator: " · ")
    }
    /// Download progress tick -> refresh a floating /
    /// prepared task PiP frame (never starts one).
    func refreshTaskPiPFrame() {
        guard taskPiPActive else { return }
        PregenPiPManager.shared.update(
            percent: taskPiPPercent, detail: taskPiPDetail)
        if PregenPiPManager.shared.isActive {
            PregenPiPManager.shared.refresh(
                percent: taskPiPPercent, title: taskPiPTitle,
                detail: taskPiPDetail)
        }
    }
    /// Build 40 (user asked): generation paused because
    /// realtime subtitles are using the Neural Engine /
    /// translation service. True only while a job is actually
    /// waiting at a chunk / translation-batch boundary (the
    /// current chunk or batch always finishes first); the
    /// task page and the player subtitle bar explain it.
    /// Progress, queue and the keep-alive PiP are untouched:
    /// generating stays true the whole pause.
    @Published private(set) var pausedForLive = false
    /// Build 42 (user asked): generation paused because the
    /// player is open -- playback wins over generation even
    /// with realtime subtitles off, and even when the job
    /// is generating subtitles for the very video being
    /// played. Same boundary semantics as pausedForLive;
    /// both flags can be true at once (realtime on inside
    /// the player). The realtime pipeline itself is
    /// untouched: this is only a gate signal into the same
    /// waitWhilePausedForLive boundary wait.
    @Published private(set) var pausedForPlayback = false
    private var liveSubtitlesActive = false
    private var playbackActive = false
    private var appInBackground = false
    /// Resume debounce: language switch / swipe stops and
    /// restarts realtime within a second; generation must
    /// not flap resume->pause (and burn a chunk) in between.
    /// Playback exit/reopen gets the same 1.2s debounce.
    private var liveResumeNotBefore = Date.distantPast
    private var playbackResumeNotBefore = Date.distantPast
    private var livePauseWaiters = 0
    /// Effective pause gates. Backgrounded with playback
    /// paused (no manual video PiP) realtime consumes
    /// nothing and the video is not playing, so generation
    /// resumes there -- that is the batch keep-alive case.
    /// Manual video PiP playing in the background keeps
    /// both gates closed (stay paused); returning to the
    /// foreground player re-pauses until playback exits.
    private var videoPiPActive: Bool {
        PiPManager.shared.isActive || VLCEngine.anyPiPActive
    }
    private var liveGateActive: Bool {
        liveSubtitlesActive && (!appInBackground || videoPiPActive)
    }
    private var playbackGateActive: Bool {
        playbackActive && (!appInBackground || videoPiPActive)
    }
    func setLiveSubtitlesActive(_ active: Bool) {
        guard liveSubtitlesActive != active else { return }
        liveSubtitlesActive = active
        if active {
            AppLog.write("pregen", "realtime subtitles on: generation pauses at next chunk/batch boundary")
        } else {
            liveResumeNotBefore = Date().addingTimeInterval(1.2)
            AppLog.write("pregen", "realtime subtitles off: generation resumes after debounce")
        }
    }
    /// Player opened / closed (build 42): opening the
    /// player pauses generation at the next chunk/batch
    /// boundary regardless of realtime subtitles; exiting
    /// playback resumes it after the 1.2s debounce (a
    /// quick reopen must not flap). Idempotent: the player
    /// view reports on appear / disappear / close, and
    /// episode swipes inside one player session never
    /// toggle it. Backgrounding is handled by the gate
    /// itself (no video PiP -> resume in background;
    /// manual video PiP playing -> stay paused).
    func setPlaybackActive(_ active: Bool) {
        guard playbackActive != active else { return }
        playbackActive = active
        // Build 74: same open/close signal drives the
        // adaptive playback gate -- downloads suspend,
        // image prefetch pauses, precache waits for stable
        // playback (yielding tiers only).
        RemoteAdaptive.shared.setPlaybackActive(active)
        DownloadManager.shared.playbackYieldChanged()
        if active {
            AppLog.write("pregen", "playback open: generation pauses at next chunk/batch boundary")
        } else {
            playbackResumeNotBefore = Date().addingTimeInterval(1.2)
            AppLog.write("pregen", "playback closed: generation resumes after debounce")
        }
    }
    /// Wait at a chunk / translation-batch boundary while
    /// realtime subtitles (build 40) or an open player
    /// (build 42) hold the gate. Returns false when the
    /// job was cancelled / superseded while waiting.
    /// Polling (250ms) keeps every state change -- realtime
    /// off, exit playback, backgrounding, video PiP ending,
    /// cancel -- on one simple path with no continuation
    /// bookkeeping to leak. The published reason flags are
    /// recomputed from the gates on every poll, so a reason
    /// ending mid-wait (realtime off, player still open)
    /// clears only its own flag.
    func waitWhilePausedForLive(gen: Int) async -> Bool {
        var counted = false
        while !Task.isCancelled, gen == generation, generating,
              liveGateActive || playbackGateActive
                || Date() < liveResumeNotBefore
                || Date() < playbackResumeNotBefore {
            let live = liveGateActive
            let playback = playbackGateActive
            if live || playback {
                if !counted {
                    counted = true
                    livePauseWaiters += 1
                    AppLog.write("pregen", "generation paused: \(playback ? "playback open" : "realtime subtitles in use") (progress kept, pip kept)")
                }
                if pausedForLive != live { pausedForLive = live }
                if pausedForPlayback != playback {
                    pausedForPlayback = playback
                }
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if counted {
            livePauseWaiters = max(livePauseWaiters - 1, 0)
            if livePauseWaiters == 0 {
                if pausedForLive { pausedForLive = false }
                if pausedForPlayback { pausedForPlayback = false }
                AppLog.write("pregen", "generation resumed after pause")
            }
        }
        return !Task.isCancelled && gen == generation && generating
    }
    #if canImport(Translation)
    @Published var translationConfig: TranslationSession.Configuration?
    #endif
    private var task: Task<Void, Never>?
    // Read from transcription threads via isCancelled.
    nonisolated(unsafe) private var generation = 0
    // Pipeline state (build 33): cues stream in chunk by chunk
    // during recognition and are batch-translated as they
    // arrive, instead of serial translation after Whisper.
    // pipelineCues holds every produced cue (translated filled
    // in place, empty = pending); translationQueue holds the
    // indices awaiting translation. pipelineSeen dedupes cues
    // re-emitted by a transcription retry attempt.
    private var pipelineCues: [PregenCue] = []
    private var pipelineSeen: Set<String> = []
    /// Build 43 checkpoint resume: furthest recognised
    /// second of the running job (restored checkpoint's
    /// recognisedThroughSec, then max cue end as chunks
    /// land). Monotonic within a job; saved with every
    /// chunk / translation batch so a kill or failure
    /// resumes instead of restarting recognition.
    private var checkpointThroughSec: Double = 0
    private var translationQueue: [Int] = []
    private var transcriptionDone = false
    private var translationGivenUp = false
    private var needsTranslation = false
    /// Build 45: Chinese source with a Chinese target needs
    /// no translation in principle, but Whisper (base/small,
    /// greedy, no prompt) often transcribes Chinese speech
    /// straight into English. Those Latin-only cues go
    /// through an en->target fallback session so the track
    /// still comes out Chinese; Chinese cues pass through.
    private var chineseFallback = false
    private static func looksEnglish(_ text: String) -> Bool {
        var latin = 0
        for scalar in text.unicodeScalars {
            if (0x3400...0x9FFF).contains(scalar.value) { return false }
            if (65...90).contains(scalar.value)
                || (97...122).contains(scalar.value) { latin += 1 }
        }
        return latin >= 3
    }
    private var consumerToken = 0
    private var transcribeProgress: Double = 0
    private var jobStartedAt = Date.distantPast
    private var transcribeStartedAt = Date.distantPast
    private var transcribeEndedAt: Date?
    private var translateStartedAt: Date?
    private var translateEndedAt: Date?
    private var batchCount = 0
    private var batchSeconds: Double = 0
    private var pendingLang = ""
    private var pendingTarget = ""
    private var pendingModel: WhisperModel = .base
    private var pendingItem: PlaylistItem?
    // Translation watchdog (build 29, pipeline-aware in 33):
    // translation used to hang forever with no progress (log
    // 2026-12-22 cues=454). If translated count stalls while
    // work is queued, invalidate the session config to
    // retrigger (bounded retries), then give up translating
    // and keep original text instead of hanging.
    private var translationDoneCount = 0
    private var translationRetries = 0
    private var translationWatchdog: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Keep generation (esp. its download) alive briefly in the
    /// background even if PiP fails to float (build 28); PiP is
    /// the long-lived keeper, this covers the transition.
    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "yuanku-pregen") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private struct RetainedTask: Codable {
        var url: String; var title: String; var region: String?
        var studio: String?; var actors: [String]
        var smbServerID: String?; var smbShare: String?
        var smbPath: String?; var smbSize: Int64; var rel: String?
        var videoID: String; var lang: String; var target: String
        var model: String; var progress: Double; var error: String
    }
    private static let retainedKey = "pregenRetainedTask"

    init() {
        PregenPiPManager.shared.onFailure = { [weak self] reason in
            self?.pipAutoFailed(reason)
        }
        PregenPiPManager.shared.onUserClosed = { [weak self] in
            self?.pipUserClosed()
        }
        loadRecentTasks()
        // A persisted task at launch means generation ended
        // unexpectedly (or failed earlier): retain it for the
        // user to continue / regenerate / cancel.
        guard let data = UserDefaults.standard.data(forKey: Self.retainedKey),
              let saved = try? JSONDecoder().decode(RetainedTask.self, from: data),
              let url = URL(string: saved.url) else {
            restoreBatch()
            if batchActive {
                Task { @MainActor [weak self] in self?.advanceBatch() }
            }
            return
        }
        var item = PlaylistItem(url: url, title: saved.title)
        item.region = saved.region; item.studio = saved.studio
        item.actors = saved.actors
        item.smbServerID = saved.smbServerID.flatMap(UUID.init(uuidString:))
        item.smbShare = saved.smbShare; item.smbPath = saved.smbPath
        item.smbSize = saved.smbSize; item.rel = saved.rel
        pendingItem = item; pendingLang = saved.lang
        pendingTarget = saved.target
        pendingModel = WhisperModel(rawValue: saved.model) ?? .base
        videoID = saved.videoID; title = saved.title
        progress = saved.progress
        errorText = saved.error.isEmpty ? "生成意外结束，任务已保留" : saved.error
        // Build 43: a checkpoint on disk means 继续生成
        // resumes recognition where it stopped instead
        // of restarting from zero; say so on the task page.
        if let cp = PregenCheckpointStore.load(
            videoID: saved.videoID, lang: saved.lang,
            target: saved.target, modelRaw: saved.model) {
            checkpointThroughSec = cp.recognizedThroughSec
            phase = "生成未完成（可断点续，已识别至 \(Int(cp.recognizedThroughSec)) 秒）"
            AppLog.write("pregen", "retained task checkpoint found cues=\(cp.cues.count) throughSec=\(String(format: "%.1f", cp.recognizedThroughSec)) title=\(saved.title)")
        } else {
            phase = "生成未完成"
        }
        retainedFailed = true
        AppLog.write("pregen", "retained task restored title=\(saved.title)")
        restoreBatch()
    }

    private func persistRetained(error: String) {
        guard let item = pendingItem else { return }
        let saved = RetainedTask(
            url: item.url.absoluteString, title: item.title,
            region: item.region, studio: item.studio, actors: item.actors,
            smbServerID: item.smbServerID?.uuidString,
            smbShare: item.smbShare, smbPath: item.smbPath,
            smbSize: item.smbSize, rel: item.rel,
            videoID: videoID, lang: pendingLang, target: pendingTarget,
            model: pendingModel.rawValue, progress: progress, error: error)
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.retainedKey)
        }
    }
    private func clearRetained() {
        retainedFailed = false
        UserDefaults.standard.removeObject(forKey: Self.retainedKey)
    }

    /// Continue the retained task (retry, reusing any local
    /// track) / regenerate from scratch (force overwrite) /
    /// cancel and drop it. User chooses (build 27).
    func continueRetained(fromPlayer: Bool = false) {
        restartRetained(force: false, fromPlayer: fromPlayer)
    }
    func regenerateRetained(fromPlayer: Bool = false) {
        restartRetained(force: true, fromPlayer: fromPlayer)
    }
    private func restartRetained(force: Bool, fromPlayer: Bool) {
        guard retainedFailed, !generating, let item = pendingItem else { return }
        let vid = videoID, lang = pendingLang, target = pendingTarget
        gateModelChoice(intended: pendingModel,
                        host: fromPlayer ? .player : .root) { [weak self] model in
            guard let self else { return }
            AppLog.write("pregen", "retained task \(force ? "regenerate" : "continue") model=\(model.rawValue) title=\(self.title)")
            _ = self.start(item: item, videoID: vid, lang: lang,
                           target: target, model: model, force: force)
        }
    }
    func dismissRetained() {
        guard retainedFailed, !generating else { return }
        // Build 43: user cancelling the retained task
        // drops its checkpoint too (failure keeps it,
        // explicit cancel does not).
        PregenCheckpointStore.delete(
            videoID: videoID, lang: pendingLang,
            target: pendingTarget, modelRaw: pendingModel.rawValue)
        checkpointThroughSec = 0
        clearRetained(); errorText = ""; phase = ""; progress = 0
        AppLog.write("pregen", "retained task cancelled by user")
        advanceBatch()
    }


    // MARK: - Batch pregeneration (build 38, user asked)
    /// Queue from the 资源库 list multi-select: items generate
    /// one by one through the same start() pipeline (same
    /// model/target settings, server language rules asia=ja /
    /// west=en), each saved locally as it finishes. Videos
    /// that already have a local track are skipped. Cancel
    /// cancels the whole batch. The queue persists, so an app
    /// kill mid-batch resumes the remaining items (the
    /// in-flight one comes back via the retained task first).
    struct BatchItem: Codable {
        var url: String; var title: String
        var region: String?; var rel: String?
        /// Redo of a failed record (build 40): keep the
        /// original model tier / languages / SMB source
        /// instead of falling back to current settings.
        var model: String? = nil
        var lang: String? = nil; var target: String? = nil
        var smbServerID: String? = nil; var smbShare: String? = nil
        var smbPath: String? = nil; var smbSize: Int64 = 0
        var studio: String? = nil; var actors: [String] = []
    }
    @Published private(set) var batchActive = false
    @Published private(set) var batchTotal = 0
    @Published private(set) var batchDone = 0
    @Published private(set) var batchSkipped = 0
    @Published private(set) var batchFailed = 0
    @Published private(set) var batchQueue: [BatchItem] = []
    @Published private(set) var batchCurrent: BatchItem?
    /// Model tier of the job generating now (task list).
    var currentModelName: String { pendingModel.displayName }
    /// Recent finished/failed/skipped jobs (task list,
    /// build 38): newest first, persisted, capped at 20.
    struct TaskRecord: Codable, Identifiable {
        var id: String { "\(date)-\(title)" }
        var title: String; var model: String
        var status: String; var date: Double
        var videoID: String? = nil
        /// Source snapshot for the failed-row redo button
        /// (build 40). Optional so pre-40 records (title /
        /// model / status only) still decode; those have no
        /// video address and cannot be redone directly.
        var url: String? = nil; var region: String? = nil
        var rel: String? = nil; var lang: String? = nil
        var target: String? = nil; var modelRaw: String? = nil
        var smbServerID: String? = nil; var smbShare: String? = nil
        var smbPath: String? = nil; var smbSize: Int64? = nil
        var studio: String? = nil; var actors: [String]? = nil
    }
    /// Inline note under the task list (e.g. a legacy failed
    /// record that cannot be redone for lack of an address).
    @Published private(set) var taskListMessage = ""
    @Published private(set) var recentTasks: [TaskRecord] = []
    private static let recentKey = "pregenRecentTasks"
    /// Identity keys of a record (build 42): any overlap
    /// means same video. videoID alone was not enough --
    /// the same video can be recorded as videoID="rel:..."
    /// by the batch and with only rel/url by another path,
    /// which stacked duplicate failed rows.
    private func recordIdentityKeys(videoID: String?, rel: String?,
                                    url: String?) -> Set<String> {
        var keys: Set<String> = []
        if let videoID, !videoID.isEmpty { keys.insert(videoID) }
        if let rel, !rel.isEmpty { keys.insert("rel:" + rel) }
        if let url, !url.isEmpty { keys.insert(url) }
        return keys
    }
    private func loadRecentTasks() {
        guard let data = UserDefaults.standard.data(forKey: Self.recentKey),
              let list = try? JSONDecoder().decode([TaskRecord].self, from: data)
        else { return }
        // Build 42: collapse duplicates already persisted
        // by older builds (newest first, keep the first =
        // latest row per video; keyless legacy rows are
        // never collapsed by title alone).
        var seen: Set<String> = []
        var deduped: [TaskRecord] = []
        for rec in list {
            let keys = recordIdentityKeys(videoID: rec.videoID,
                                          rel: rec.rel, url: rec.url)
            if !keys.isEmpty, !keys.isDisjoint(with: seen) {
                continue
            }
            seen.formUnion(keys)
            deduped.append(rec)
        }
        recentTasks = Array(deduped.prefix(20))
        if deduped.count != list.count {
            AppLog.write("pregen", "task records deduped on load \(list.count)->\(deduped.count)")
            persistRecentTasks()
        }
    }
    private func persistRecentTasks() {
        if let data = try? JSONEncoder().encode(recentTasks) {
            UserDefaults.standard.set(data, forKey: Self.recentKey)
        }
    }
    private func recordTask(title: String, model: String, status: String,
                            videoID: String? = nil,
                            item: PlaylistItem? = nil,
                            lang: String? = nil, target: String? = nil,
                            modelRaw: String? = nil) {
        // One row per video: a redo that finishes/fails
        // again replaces its old failed row instead of
        // stacking duplicates (build 40; build 42 matches
        // on ANY shared identity key -- videoID / rel /
        // url -- so repeated failures of the same video
        // keep only the latest row however each attempt
        // was addressed). Keyless legacy rows fall back
        // to the title match as before.
        let newKeys = recordIdentityKeys(
            videoID: videoID, rel: item?.rel,
            url: item?.url.absoluteString)
        recentTasks.removeAll { rec in
            let keys = recordIdentityKeys(videoID: rec.videoID,
                                          rel: rec.rel, url: rec.url)
            if !newKeys.isEmpty, !keys.isEmpty {
                return !keys.isDisjoint(with: newKeys)
            }
            return rec.title == title
        }
        recentTasks.insert(TaskRecord(
            title: title, model: model, status: status,
            date: Date().timeIntervalSince1970, videoID: videoID,
            url: item?.url.absoluteString, region: item?.region,
            rel: item?.rel, lang: lang, target: target,
            modelRaw: modelRaw,
            smbServerID: item?.smbServerID?.uuidString,
            smbShare: item?.smbShare, smbPath: item?.smbPath,
            smbSize: item?.smbSize, studio: item?.studio,
            actors: item?.actors), at: 0)
        recentTasks = Array(recentTasks.prefix(20))
        persistRecentTasks()
    }

    /// Failed-row redo (build 40, user asked): re-queue the
    /// video through the batch pipeline with its original
    /// model tier / languages / source, and drop the failed
    /// row (the outcome records a fresh row, deduped above).
    /// Legacy records stored no video address: recover from
    /// the retained task when it is the same title, else
    /// say so instead of silently doing nothing.
    func redoFailed(_ rec: TaskRecord) {
        guard rec.status == "失败" else { return }
        let intended = rec.modelRaw.flatMap(WhisperModel.init(rawValue:))
            ?? WhisperModel.allCases.first {
                rec.model.hasPrefix($0.rawValue.capitalized)
            } ?? WhisperModel.selected
        // Gate before any record mutation: cancelling the
        // choice sheet must leave the failed row untouched.
        if generating {
            performRedo(rec, model: intended)
            return
        }
        gateModelChoice(intended: intended, host: .root) { [weak self] model in
            self?.performRedo(rec, model: model)
        }
    }
    private func performRedo(_ rec: TaskRecord, model: WhisperModel) {
        var item: BatchItem?
        if let url = rec.url {
            item = BatchItem(
                url: url, title: rec.title, region: rec.region,
                rel: rec.rel, model: model.rawValue,
                lang: rec.lang, target: rec.target,
                smbServerID: rec.smbServerID, smbShare: rec.smbShare,
                smbPath: rec.smbPath, smbSize: rec.smbSize ?? 0,
                studio: rec.studio, actors: rec.actors ?? [])
        } else if retainedFailed, title == rec.title,
                  let pending = pendingItem {
            item = BatchItem(
                url: pending.url.absoluteString, title: rec.title,
                region: pending.region, rel: pending.rel,
                model: model.rawValue, lang: pendingLang,
                target: pendingTarget,
                smbServerID: pending.smbServerID?.uuidString,
                smbShare: pending.smbShare, smbPath: pending.smbPath,
                smbSize: pending.smbSize, studio: pending.studio,
                actors: pending.actors)
            // The retained copy is superseded by the queue.
            clearRetained(); errorText = ""; phase = ""; progress = 0
        }
        guard let redo = item else {
            taskListMessage = "「\(rec.title)」是旧失败记录，没存视频地址，无法直接重做；请在视频列表重新勾选批量生成。之后的失败记录可直接点重做。"
            AppLog.write("pregen", "redo unavailable (legacy record, no url) title=\(rec.title)")
            return
        }
        taskListMessage = ""
        recentTasks.removeAll { $0.id == rec.id }
        persistRecentTasks()
        let already = batchCurrent?.url == redo.url
            || batchQueue.contains { $0.url == redo.url }
            || (generating && title == redo.title)
        if already {
            AppLog.write("pregen", "redo already queued/generating title=\(redo.title)")
            return
        }
        AppLog.write("pregen", "redo failed task queued model=\(model.rawValue) title=\(redo.title)")
        startBatch([redo], modelChoiceResolved: true)
    }
    /// Clear-completed icon beside the 生成任务 title
    /// (build 40, user asked): removes only 已完成 rows.
    /// Failed rows stay (redo button), skipped rows stay,
    /// and generated subtitle files are untouched.
    var completedTaskCount: Int {
        recentTasks.filter { $0.status == "已完成" }.count
    }
    /// Build 43: deleting a task record also drops its
    /// generation checkpoint (exact key when the record
    /// carries videoID+lang+target+modelRaw, else every
    /// checkpoint for the video). Subtitle files stay.
    private func deleteCheckpoint(for rec: TaskRecord) {
        if let vid = rec.videoID, !vid.isEmpty,
           let lang = rec.lang, !lang.isEmpty,
           let target = rec.target, !target.isEmpty,
           let modelRaw = rec.modelRaw, !modelRaw.isEmpty {
            PregenCheckpointStore.delete(
                videoID: vid, lang: lang, target: target,
                modelRaw: modelRaw)
        } else if let vid = rec.videoID, !vid.isEmpty {
            PregenCheckpointStore.deleteAll(videoID: vid)
        } else if let rel = rec.rel, !rel.isEmpty {
            PregenCheckpointStore.deleteAll(videoID: "rel:" + rel)
        }
    }
    func clearCompletedTasks() {
        let before = recentTasks.count
        // Build 43: completed rows' checkpoints go too
        // (normally already deleted at finish).
        recentTasks.filter { $0.status == "已完成" }
            .forEach { deleteCheckpoint(for: $0) }
        recentTasks.removeAll { $0.status == "已完成" }
        let removed = before - recentTasks.count
        guard removed > 0 else { return }
        persistRecentTasks()
        taskListMessage = "已清除 \(removed) 条已完成记录；失败记录保留，可点重做。"
        AppLog.write("pregen", "cleared \(removed) completed task records")
    }
    /// Failed-row count for the task page clear button
    /// (build 42), mirroring completedTaskCount.
    var failedTaskCount: Int {
        recentTasks.filter { $0.status == "失败" }.count
    }
    /// Delete one task record by its existing id
    /// (TaskRecord.id is a String, "\(date)-\(title)" --
    /// not a UUID; build 42, task page swipe/button).
    /// Only the record row goes: generated subtitle
    /// files and any retained 未完成 task are untouched.
    func deleteRecord(id: String) {
        let before = recentTasks.count
        // Build 43: the record's checkpoint goes with it.
        recentTasks.filter { $0.id == id }
            .forEach { deleteCheckpoint(for: $0) }
        recentTasks.removeAll { $0.id == id }
        let removed = before - recentTasks.count
        guard removed > 0 else { return }
        persistRecentTasks()
        AppLog.write("pregen", "deleted \(removed) task record(s) id=\(id)")
    }
    /// Clear every failed record (build 42, task page).
    /// Completed/skipped rows and subtitle files stay;
    /// a retained 未完成 task is separate and untouched.
    func clearFailedRecords() {
        let before = recentTasks.count
        // Build 43: failed rows' checkpoints go with them
        // (clearing the row gives up the resume point).
        recentTasks.filter { $0.status == "失败" }
            .forEach { deleteCheckpoint(for: $0) }
        recentTasks.removeAll { $0.status == "失败" }
        let removed = before - recentTasks.count
        guard removed > 0 else { return }
        persistRecentTasks()
        taskListMessage = "已清除 \(removed) 条失败记录；已完成记录保留。"
        AppLog.write("pregen", "cleared \(removed) failed task records")
    }
    /// Cancel one queued (not yet generating) batch item.
    func cancelQueued(at index: Int) {
        guard batchQueue.indices.contains(index) else { return }
        let removed = batchQueue.remove(at: index)
        batchTotal = max(batchTotal - 1, 0)
        AppLog.write("pregen", "batch queued item cancelled title=\(removed.title) remaining=\(batchQueue.count)")
        if batchQueue.isEmpty && batchCurrent == nil && !generating {
            batchActive = false
            batchTotal = 0; batchDone = 0; batchSkipped = 0; batchFailed = 0
        }
        persistBatch()
        reconcileAutoPiP(reason: "queued-cancelled")
    }
    private static let batchKey = "pregenBatchQueue"
    /// 1-based position of the item generating now.
    var batchPosition: Int {
        min(batchDone + batchSkipped + batchFailed + 1, max(batchTotal, 1))
    }
    var batchLabel: String {
        batchActive ? "批量生成 \(batchPosition)/\(batchTotal)" : ""
    }
    /// Bottom-nav badge for the 任务 tab (build 40):
    /// batch position/total while a batch runs, 1/1 for a
    /// single job, nil (no badge) when nothing is running.
    var taskBadgeText: String? {
        if batchActive { return "\(batchPosition)/\(batchTotal)" }
        if generating { return "1/1" }
        let dl = DownloadManager.shared
        if dl.hasActiveDownloads { return "\(dl.pipPercent)%" }
        return nil
    }

    private func persistBatch() {
        if batchQueue.isEmpty && batchCurrent == nil {
            UserDefaults.standard.removeObject(forKey: Self.batchKey)
            return
        }
        let saved: [String: Any] = [
            "queue": batchQueue.map {
                ["url": $0.url, "title": $0.title,
                 "region": $0.region ?? "", "rel": $0.rel ?? "",
                 "model": $0.model ?? "", "lang": $0.lang ?? "",
                 "target": $0.target ?? "",
                 "smbServerID": $0.smbServerID ?? "",
                 "smbShare": $0.smbShare ?? "",
                 "smbPath": $0.smbPath ?? "",
                 "smbSize": String($0.smbSize),
                 "studio": $0.studio ?? "",
                 "actors": $0.actors.joined(separator: "\u{1f}")]
            },
            "total": batchTotal, "done": batchDone,
            "skipped": batchSkipped, "failed": batchFailed,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: saved) {
            UserDefaults.standard.set(data, forKey: Self.batchKey)
        }
    }
    private func restoreBatch() {
        guard let data = UserDefaults.standard.data(forKey: Self.batchKey),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["queue"] as? [[String: Any]], !raw.isEmpty
        else { return }
        batchQueue = raw.compactMap { d in
            guard let url = d["url"] as? String,
                  let title = d["title"] as? String else { return nil }
            func opt(_ k: String) -> String? {
                (d[k] as? String).flatMap { $0.isEmpty ? nil : $0 }
            }
            return BatchItem(
                url: url, title: title, region: opt("region"),
                rel: opt("rel"), model: opt("model"),
                lang: opt("lang"), target: opt("target"),
                smbServerID: opt("smbServerID"),
                smbShare: opt("smbShare"), smbPath: opt("smbPath"),
                smbSize: Int64(d["smbSize"] as? String ?? "") ?? 0,
                studio: opt("studio"),
                actors: (d["actors"] as? String)
                    .map { $0.isEmpty ? [] : $0.components(separatedBy: "\u{1f}") } ?? [])
        }
        guard !batchQueue.isEmpty else { return }
        batchTotal = obj["total"] as? Int ?? batchQueue.count
        batchDone = obj["done"] as? Int ?? 0
        batchSkipped = obj["skipped"] as? Int ?? 0
        batchFailed = obj["failed"] as? Int ?? 0
        batchActive = true
        AppLog.write("pregen", "batch restored remaining=\(batchQueue.count) total=\(batchTotal)")
    }

    /// Entry from the list bridge. Appends to a running batch;
    /// waits behind a single generation / retained task.
    /// Returns false when held for the first-generation model
    /// choice (nothing queued yet; cancelling queues nothing).
    @discardableResult
    func startBatch(_ items: [BatchItem],
                    modelChoiceResolved: Bool = false) -> Bool {
        guard !items.isEmpty else { return false }
        if !modelChoiceResolved {
            let intended = items.first?.model
                .flatMap(WhisperModel.init(rawValue:))
                ?? WhisperModel.selected
            let distinct = Set(items.map {
                $0.model.flatMap(WhisperModel.init(rawValue:))
                    ?? WhisperModel.selected
            })
            if !WhisperModel.hasChosen
                || distinct.contains(where: { !modelReady($0) }) {
                // forcePresent: a mixed-model batch can need the
                // sheet even when the intended tier is ready.
                gateModelChoice(intended: intended, host: .root,
                                forcePresent: true) { [weak self] model in
                    guard let self else { return }
                    var resolved = items
                    for i in resolved.indices {
                        resolved[i].model = model.rawValue
                    }
                    self.startBatch(resolved, modelChoiceResolved: true)
                }
                return false
            }
        }
        batchQueue.append(contentsOf: items)
        batchTotal += items.count
        batchActive = true
        persistBatch()
        AppLog.write("pregen", "batch queued +\(items.count) total=\(batchTotal) remaining=\(batchQueue.count)")
        advanceBatch()
        return true
    }

    private func batchLang(for item: BatchItem) -> String {
        if item.region == "asia" { return "ja" }
        if item.region == "west" { return "en" }
        if item.title.range(of: "[\\u{3040}-\\u{30ff}]",
                            options: .regularExpression) != nil { return "ja" }
        return "en"
    }

    /// Build 43: batch identity must match the player's
    /// pregenVideoID -- SMB items key on smb:<id>|<share>|<path>,
    /// not the yuanku-smb:// placeholder URL, or batch-generated
    /// tracks are invisible at playback.
    private func batchVideoID(_ item: BatchItem) -> String {
        if let rel = item.rel { return "rel:" + rel }
        if let id = item.smbServerID, let share = item.smbShare,
           let path = item.smbPath {
            return "smb:\(id)|\(share)|\(path)"
        }
        return item.url
    }

    /// Start the next queued item when nothing else is running.
    /// Skips (counted) items that already have a local track.
    private func advanceBatch() {
        guard batchActive, !generating, !retainedFailed else { return }
        while let next = batchQueue.first {
            batchQueue.removeFirst()
            let videoID = batchVideoID(next)
            let itemModel = next.model.flatMap(WhisperModel.init(rawValue:))
                ?? WhisperModel.selected
            if PregenSubtitleCache.hasLocalTrack(videoID: videoID) {
                batchSkipped += 1
                var skipItem = PlaylistItem(
                    url: URL(string: next.url) ?? URL(fileURLWithPath: "/"),
                    title: next.title)
                skipItem.region = next.region; skipItem.rel = next.rel
                recordTask(title: next.title, model: itemModel.displayName,
                           status: "已跳过（已有字幕）", videoID: videoID,
                           item: skipItem, lang: next.lang ?? batchLang(for: next),
                           target: next.target, modelRaw: itemModel.rawValue)
                AppLog.write("pregen", "batch skip existing title=\(next.title)")
                continue
            }
            guard let url = URL(string: next.url) else {
                batchFailed += 1
                continue
            }
            var item = PlaylistItem(url: url, title: next.title)
            item.region = next.region; item.rel = next.rel
            item.studio = next.studio; item.actors = next.actors
            item.smbServerID = next.smbServerID.flatMap(UUID.init(uuidString:))
            item.smbShare = next.smbShare; item.smbPath = next.smbPath
            item.smbSize = next.smbSize
            let target = next.target
                ?? UserDefaults.standard.string(forKey: "aiSubtitleTarget") ?? "zh-Hans"
            batchCurrent = next
            persistBatch()
            let ok = start(item: item, videoID: videoID,
                           lang: next.lang ?? batchLang(for: next),
                           target: target,
                           model: itemModel, force: false)
            if !ok {
                // Model missing etc.: stop the batch, keep the
                // rest queued so fixing the cause and tapping
                // again resumes instead of losing the list.
                batchQueue.insert(next, at: 0)
                batchCurrent = nil
                persistBatch()
                phase = "批量生成暂停：" + errorText
                AppLog.write("pregen", "batch paused: \(errorText)")
                // Paused waiting for the user (e.g. model
                // missing): no keep-alive PiP floating forever.
                reconcileAutoPiP(reason: "batch-paused")
                return
            }
            if !generating {
                // Exact-key local hit inside start().
                batchDone += 1
                batchCurrent = nil
                persistBatch()
                continue
            }
            return
        }
        // Queue drained.
        batchCurrent = nil
        batchActive = false
        persistBatch()
        AppLog.write("pregen", "batch finished total=\(batchTotal) done=\(batchDone) skipped=\(batchSkipped) failed=\(batchFailed)")
        batchTotal = 0; batchDone = 0; batchSkipped = 0; batchFailed = 0
        reconcileAutoPiP(reason: "batch-finished")
    }

    /// One batch item finished/failed: count it and move on.
    /// Batch failures do not become retained tasks (the batch
    /// continues); the failed count is in the log/label.
    private func batchItemEnded(success: Bool) {
        guard batchActive else { return }
        if batchCurrent != nil {
            if success { batchDone += 1 } else { batchFailed += 1 }
            batchCurrent = nil
            // Batch failure: no retained task, batch continues.
            if !success { clearRetained() }
            persistBatch()
            advanceBatch()
        } else if success {
            // A single generation (or a restored retained item
            // from a killed batch) finished ahead of the queue.
            advanceBatch()
        }
        // Single failure ahead of the queue: retained task
        // waits for the user; dismiss/continue drives advance.
    }

    /// Returns false (with errorText set) when another video is
    /// already generating. A local-track
    /// hit completes immediately via completedRevision.
    @discardableResult
    func start(item: PlaylistItem, videoID: String, lang: String,
               target: String, model: WhisperModel, force: Bool) -> Bool {
        if generating {
            errorText = videoID == self.videoID
                ? "这部视频正在后台生成字幕"
                : "已有视频在后台生成字幕：\(title)"
            return false
        }
        errorText = ""
        let cacheKey = PregenSubtitleCache.key(
            videoID: videoID, lang: lang, target: target, model: model)
        if !force, PregenSubtitleCache.load(key: cacheKey) != nil {
            // Build 43: track already complete; any stale
            // checkpoint for this exact key is obsolete.
            PregenCheckpointStore.delete(
                videoID: videoID, lang: lang, target: target,
                modelRaw: model.rawValue)
            clearRetained()
            self.videoID = videoID; title = item.title
            completedRevision += 1
            AppLog.write("pregen", "local track hit (background manager) title=\(item.title)")
            return true
        }
        // Build 50: WhisperKit only; its model auto-downloads
        // on first generation (HF official/mirror), so there is
        // no model-missing pre-check here any more.
        generation += 1
        let gen = generation
        generating = true; progress = 0; phase = "准备生成字幕"
        title = item.title; self.videoID = videoID
        pendingLang = lang; pendingTarget = target
        pendingModel = model; pendingItem = item
        pipelineCues = []; pipelineSeen = []; translationQueue = []
        transcriptionDone = false; translationGivenUp = false
        translationDoneCount = 0; translationRetries = 0
        batchCount = 0; batchSeconds = 0; transcribeProgress = 0
        jobStartedAt = Date(); transcribeStartedAt = Date()
        transcribeEndedAt = nil
        translateStartedAt = nil; translateEndedAt = nil
        needsTranslation =
            AIModelStatus.translationSourceId(for: lang) != target
        chineseFallback = !needsTranslation
            && ["zh", "yue", "zh-Hans", "zh-Hant"].contains(lang)
        #if !canImport(Translation)
        needsTranslation = false
        chineseFallback = false
        #endif
        // Build 43 checkpoint resume: a stored checkpoint
        // for this exact video+lang+target+model prefills
        // the pipeline (translated cues count as done,
        // empty translations rejoin the queue) and
        // recognition resumes at recognizedThroughSec.
        // force (重新生成) discards the checkpoint and
        // starts from zero, as the user asked.
        checkpointThroughSec = 0
        var resumeFromSec: Double = 0
        if force {
            PregenCheckpointStore.delete(
                videoID: videoID, lang: lang, target: target,
                modelRaw: model.rawValue)
        } else if let cp = PregenCheckpointStore.load(
            videoID: videoID, lang: lang, target: target,
            modelRaw: model.rawValue) {
            resumeFromSec = max(cp.recognizedThroughSec, 0)
            checkpointThroughSec = resumeFromSec
            for cue in cp.cues {
                // Same dedupe key as ingestCues, so cues
                // re-emitted around the resume point (or
                // by the final safety-net ingest) are
                // no-ops, never duplicates.
                let key = "\(Int((cue.start * 10).rounded()))|\(cue.original)"
                guard pipelineSeen.insert(key).inserted else { continue }
                var c = cue
                if chineseFallback, Self.looksEnglish(c.original),
                   c.translated == c.original {
                    // Checkpoint from before the fallback:
                    // English whisper output filled as its
                    // own translation; requeue it.
                    c.translated = ""
                    translationQueue.append(pipelineCues.count)
                } else if !c.translated.isEmpty {
                    translationDoneCount += 1
                } else if !needsTranslation
                            && !(chineseFallback
                                 && Self.looksEnglish(c.original)) {
                    c.translated = c.original
                    translationDoneCount += 1
                } else {
                    translationQueue.append(pipelineCues.count)
                }
                pipelineCues.append(c)
            }
            if resumeFromSec > 0 || !pipelineCues.isEmpty {
                phase = "断点续生成（已识别至 \(Int(resumeFromSec)) 秒）"
            }
            AppLog.write("pregen", "checkpoint resume cues=\(pipelineCues.count) translated=\(translationDoneCount) queued=\(translationQueue.count) throughSec=\(String(format: "%.1f", resumeFromSec)) title=\(item.title)")
        }
        // Persist from the start: if the app dies mid-generation
        // the task is retained for continue/regenerate/cancel.
        retainedFailed = false
        persistRetained(error: "")
        beginBackgroundTask()
        // Build 42: foreground job start must NOT pop the
        // task PiP; reconcile only refreshes an already
        // floating window (batch cross-item) and the
        // window opens when the app leaves the foreground.
        reconcileAutoPiP(reason: "job-started")
        AppLog.write("pregen", "background start lang=\(lang) target=\(target) model=\(model.rawValue) force=\(force) title=\(item.title)")
        armTranslationWatchdog(gen: gen)
        #if canImport(Translation)
        if needsTranslation || chineseFallback {
            // Session up front (build 33 pipeline): the root
            // consumer waits on the queue and batch-translates
            // cues as recognition produces them. This is the
            // separate root session; the playing video's
            // realtime session is never shared or starved.
            translationConfig = TranslationSession.Configuration(
                source: Locale.Language(
                    identifier: needsTranslation
                        ? AIModelStatus.translationSourceId(for: lang)
                        : "en"),
                target: Locale.Language(identifier: target))
        }
        #endif
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let cues = try await PregenTranscriber.transcribe(
                    sourceURL: item.url,
                    makeAsset: { SMBStreaming.makeAsset(for: item) ?? AVURLAsset(url: item.url) },
                    lang: lang, model: model,
                    isCancelled: { [weak self] in
                        guard let self else { return true }
                        return gen != self.generation
                    },
                    progress: { p in
                        Task { @MainActor [weak self] in
                            guard let self, gen == self.generation else { return }
                            self.transcribeProgress = p
                            self.updatePipelineProgress()
                        }
                    },
                    phase: { text in
                        Task { @MainActor [weak self] in
                            guard let self, gen == self.generation else { return }
                            self.phase = text
                        }
                    },
                    onCues: { newCues in
                        Task { @MainActor [weak self] in
                            self?.ingestCues(newCues, gen: gen)
                        }
                    },
                    waitIfPaused: { [weak self] in
                        guard let self else { return false }
                        return await self.waitWhilePausedForLive(gen: gen)
                    },
                    // Build 43: serverRel lets the transcriber
                    // ask the server for the track / resume
                    // point; resumeFromSec skips audio the
                    // checkpoint already recognised. The
                    // waitIfPaused gate above also covers the
                    // transcriber's own IO pause points.
                    serverRel: item.rel,
                    resumeFromSec: resumeFromSec,
                    onRecognized: { throughSec in
                        Task { @MainActor [weak self] in
                            guard let self, gen == self.generation else { return }
                            if throughSec > self.checkpointThroughSec {
                                self.checkpointThroughSec = throughSec
                                self.saveCheckpoint(gen: gen)
                            }
                        }
                    })
                guard gen == generation, !Task.isCancelled else { return }
                transcribeEndedAt = Date()
                transcriptionDone = true
                // Safety net: ingest the full returned list too;
                // dedupe makes already-streamed cues no-ops, so
                // nothing a retry path produced can be lost.
                ingestCues(cues, gen: gen)
                if pipelineCues.isEmpty { fail("未识别到语音", gen: gen); return }
                AppLog.write("pregen", "whisper done cues=\(pipelineCues.count) translated=\(translationDoneCount) queued=\(translationQueue.count) transcribeSec=\(String(format: "%.1f", Date().timeIntervalSince(transcribeStartedAt)))")
                updatePipelineProgress()
                maybeFinishPipeline(gen: gen)
            } catch {
                guard gen == generation else { return }
                if (error as? PregenError) == .cancelled { return }
                fail("预生成失败：\(error.localizedDescription)", gen: gen)
                AppLog.write("pregen", "background failed domain=\((error as NSError).domain) code=\((error as NSError).code) \(error.localizedDescription)")
            }
        }
        return true
    }

    /// Build 43: persist the running job's checkpoint
    /// (full cue list + furthest recognised second).
    /// Called after every recognition chunk lands and
    /// after every translation batch fills, so a kill /
    /// failure loses at most the in-flight chunk/batch.
    /// Completion and user cancel delete it; failure
    /// keeps it for 继续生成.
    private func saveCheckpoint(gen: Int) {
        guard gen == generation, generating,
              !pipelineCues.isEmpty else { return }
        // Build 45: throughSec is the recognised point
        // (onRecognized), NOT the furthest cue end --
        // sparse dialogue made cue-end jump (997->1054s
        // in one chunk, log 2026-12-23) and resume then
        // skipped/re-did audio. Cue end is only a
        // fallback before any recognised report.
        if checkpointThroughSec <= 0 {
            checkpointThroughSec = pipelineCues.map(\.end).max() ?? 0
        }
        PregenCheckpointStore.save(.init(
            videoID: videoID, lang: pendingLang,
            target: pendingTarget,
            modelRaw: pendingModel.rawValue, title: title,
            cues: pipelineCues,
            recognizedThroughSec: checkpointThroughSec,
            updatedAt: Date().timeIntervalSince1970))
    }

    /// Ingest cues streamed from recognition (build 33).
    /// Dedupes retry re-emissions by start+text; queues new
    /// cues for batch translation (or fills original text
    /// directly when no translation is needed / given up).
    private func ingestCues(_ newCues: [PregenCue], gen: Int) {
        guard gen == generation, generating else { return }
        var added = 0
        for cue in newCues {
            let key = "\(Int((cue.start * 10).rounded()))|\(cue.original)"
            guard pipelineSeen.insert(key).inserted else { continue }
            var c = cue
            if translationGivenUp
                || (!needsTranslation
                    && !(chineseFallback
                         && Self.looksEnglish(c.original))) {
                c.translated = c.original
                translationDoneCount += 1
            } else {
                translationQueue.append(pipelineCues.count)
            }
            pipelineCues.append(c)
            added += 1
        }
        guard added > 0 else { return }
        // Build 43: chunk landed -> checkpoint it before
        // anything else can end the job.
        saveCheckpoint(gen: gen)
        updatePipelineProgress()
        maybeFinishPipeline(gen: gen)
    }

    /// Combined recognition+translation progress (build 33):
    /// recognition owns 0-0.85 as before, translation adds up
    /// to 0.15 scaled by recognition progress while streaming
    /// and by translated fraction once recognition is done.
    /// Monotonic: a fresh chunk dropping the translated
    /// fraction never moves the bar (or PiP percent) backwards.
    private func updatePipelineProgress() {
        let produced = pipelineCues.count
        let frac = produced > 0
            ? Double(translationDoneCount) / Double(produced) : 0
        let combined: Double
        if transcriptionDone {
            combined = 0.85 + 0.15 * frac
        } else {
            let r = min(max(transcribeProgress / 0.85, 0), 1)
            combined = transcribeProgress + 0.15 * frac * r
        }
        progress = max(progress, min(combined, 0.99))
        if transcriptionDone {
            phase = "翻译字幕中 \(translationDoneCount)/\(produced)"
        } else if produced > 0 {
            phase = "识别字幕中 · 已翻译 \(translationDoneCount)/\(produced) 句"
        }
        PregenPiPManager.shared.update(percent: taskPiPPercent, detail: taskPiPDetail)
    }

    /// Fill one cue's translation (idempotent; stale
    /// consumers from a watchdog retrigger may still write
    /// the batch they took, indices are never double-queued).
    private func fillTranslated(index: Int, text: String, gen: Int) {
        guard gen == generation,
              pipelineCues.indices.contains(index),
              pipelineCues[index].translated.isEmpty else { return }
        pipelineCues[index].translated = text
        translationDoneCount += 1
    }

    /// Finish once recognition is done and the translation
    /// queue has drained (or translation was given up on:
    /// remaining cues keep original text, never hang).
    private func maybeFinishPipeline(gen: Int) {
        // translationDoneCount must cover every cue: the
        // consumer removes a batch from the queue before
        // translating it, so an empty queue alone does not
        // mean translation finished -- with the realtime
        // pause (build 40) that batch can sit held for
        // minutes while transcription completes, and
        // finishing then would save originals as translations.
        guard gen == generation, generating, transcriptionDone,
              translationGivenUp
                || translationDoneCount >= pipelineCues.count,
              !pipelineCues.isEmpty else { return }
        var cues = pipelineCues.sorted { $0.start < $1.start }
        for i in cues.indices where cues[i].translated.isEmpty {
            cues[i].translated = cues[i].original
        }
        translateEndedAt = Date()
        let tEnd = transcribeEndedAt ?? Date()
        let overlap = translateStartedAt.map {
            max(0, tEnd.timeIntervalSince($0))
        } ?? 0
        AppLog.write("pregen", "pipeline done cues=\(cues.count) batches=\(batchCount) batchSumSec=\(String(format: "%.1f", batchSeconds)) transcribeSec=\(String(format: "%.1f", tEnd.timeIntervalSince(transcribeStartedAt))) translateWallSec=\(String(format: "%.1f", translateStartedAt.map { Date().timeIntervalSince($0) } ?? 0)) overlapSec=\(String(format: "%.1f", overlap)) totalSec=\(String(format: "%.1f", Date().timeIntervalSince(jobStartedAt))) givenUp=\(translationGivenUp)")
        pipelineCues = []; translationQueue = []
        finish(cues: cues, gen: gen)
    }

    /// Stall watchdog for the translation stage (build 33):
    /// only counts stalls while translation work is actually
    /// queued/remaining, so long audio extraction or model
    /// loading before the first cue never trips it.
    private func armTranslationWatchdog(gen: Int) {
        translationWatchdog?.cancel()
        translationWatchdog = Task { @MainActor [weak self] in
            var lastDone = -1
            var stalls = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, gen == self.generation,
                      self.generating else { return }
                // Paused for realtime subtitles (build 40)
                // or an open player (build 42): translation
                // is intentionally held, not stalled --
                // never retrigger or give up.
                if self.pausedForLive || self.pausedForPlayback {
                    lastDone = self.translationDoneCount
                    stalls = 0
                    continue
                }
                let hasWork = !self.translationQueue.isEmpty
                    || (self.transcriptionDone
                        && self.translationDoneCount
                            < self.pipelineCues.count)
                guard hasWork, !self.translationGivenUp else {
                    lastDone = self.translationDoneCount
                    stalls = 0
                    continue
                }
                if self.translationDoneCount != lastDone {
                    lastDone = self.translationDoneCount
                    stalls = 0
                    continue
                }
                stalls += 1
                guard stalls >= 2 else { continue }
                stalls = 0
                self.translationRetries += 1
                AppLog.write("pregen", "translation stall done=\(self.translationDoneCount)/\(self.pipelineCues.count) queue=\(self.translationQueue.count) retry=\(self.translationRetries)")
                if self.translationRetries > 3 {
                    // Give up translating, never hang: queued
                    // cues keep original text at finish.
                    self.translationGivenUp = true
                    AppLog.write("pregen", "translation gave up after retries; remaining cues keep original")
                    self.maybeFinishPipeline(gen: gen)
                    return
                }
                #if canImport(Translation)
                // Retrigger the root translationTask session;
                // the new consumer claims a fresh token and
                // the stale one exits after its current batch.
                if self.translationConfig == nil {
                    self.translationConfig = TranslationSession.Configuration(
                        source: Locale.Language(
                            identifier: self.needsTranslation
                                ? AIModelStatus.translationSourceId(for: self.pendingLang)
                                : "en"),
                        target: Locale.Language(identifier: self.pendingTarget))
                } else {
                    self.translationConfig?.invalidate()
                }
                #endif
            }
        }
    }

    #if canImport(Translation)
    /// One cue with a hard timeout + one retry; nil = keep
    /// original text for that cue (never blocks the batch).
    nonisolated private func translateOne(
        _ session: TranslationSession, _ text: String) async -> String? {
        for attempt in 0..<2 {
            let result: String? = await withTaskGroup(of: String?.self) { group in
                group.addTask { (try? await session.translate(text))?.targetText }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let result { return result }
            AppLog.write("pregen", "translation cue timeout attempt=\(attempt) chars=\(text.count)")
        }
        return nil
    }

    /// Batch-translate up to 25 cues in one
    /// TranslationSession.translations(from:) call (build 33;
    /// signature verified against Apple docs: [Request] ->
    /// [Response] in request order, clientIdentifier echoed).
    /// Returns nil on throw / timeout / count mismatch so the
    /// caller falls back to per-cue translation for the batch.
    nonisolated private func translateBatch(
        _ session: TranslationSession, _ texts: [String]) async -> [String?]? {
        let requests = texts.enumerated().map {
            TranslationSession.Request(sourceText: $0.element,
                                       clientIdentifier: String($0.offset))
        }
        let timeoutSec = max(30.0, Double(texts.count) * 2)
        let responses: [TranslationSession.Response]? =
            await withTaskGroup(
                of: [TranslationSession.Response]?.self) { group in
                group.addTask {
                    try? await session.translations(from: requests)
                }
                group.addTask {
                    try? await Task.sleep(
                        nanoseconds: UInt64(timeoutSec * 1_000_000_000))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        guard let responses, responses.count == texts.count else {
            AppLog.write("pregen", "translation batch failed/timeout cues=\(texts.count) responses=\(responses?.count ?? -1); serial fallback")
            return nil
        }
        var out: [String?] = Array(repeating: nil, count: texts.count)
        for (i, r) in responses.enumerated() {
            let idx = r.clientIdentifier.flatMap(Int.init) ?? i
            if out.indices.contains(idx) { out[idx] = r.targetText }
        }
        return out
    }

    /// Root-view translationTask handler (build 33 pipeline
    /// consumer): waits on the cue queue and batch-translates
    /// cues as recognition produces them, on its own root
    /// session — the playing video's realtime session is a
    /// different session and is never shared; a short sleep
    /// between batches also yields the translation service.
    /// A watchdog retrigger claims a new consumer token; the
    /// stale consumer exits after writing its current batch.
    nonisolated func translatePending(_ session: TranslationSession) async {
        let claim = await MainActor.run {
            () -> (gen: Int, token: Int, active: Bool) in
            consumerToken += 1
            return (generation, consumerToken,
                    generating && (needsTranslation || chineseFallback))
        }
        guard claim.active else { return }
        let gen = claim.gen
        let token = claim.token
        try? await session.prepareTranslation()
        while true {
            // Take the next batch (nil = stale/cancelled/given
            // up; empty = queue drained, wait for more cues).
            let batch: [(index: Int, text: String)]? =
                await MainActor.run {
                    () -> [(index: Int, text: String)]? in
                    guard gen == generation, token == consumerToken,
                          generating, !translationGivenUp
                    else { return nil }
                    if translationQueue.isEmpty { return [] }
                    let take = Array(translationQueue.prefix(25))
                    translationQueue.removeFirst(take.count)
                    if translateStartedAt == nil {
                        translateStartedAt = Date()
                        AppLog.write("pregen", "translation pipeline start queued=\(take.count)")
                    }
                    return take.map {
                        (index: $0, text: pipelineCues[$0].original)
                    }
                }
            guard let batch else { return }
            if batch.isEmpty {
                let done = await MainActor.run { () -> Bool in
                    maybeFinishPipeline(gen: gen)
                    return !generating || gen != generation
                }
                if done { return }
                try? await Task.sleep(nanoseconds: 250_000_000)
                continue
            }
            // Batch boundary pause (build 40): realtime
            // subtitles hold the translation service; this
            // batch waits intact (indices already claimed,
            // fillTranslated stays idempotent) and translates
            // when realtime turns off / playback exits.
            let proceed = await waitWhilePausedForLive(gen: gen)
            guard proceed else { return }
            let t0 = Date()
            var mode = "batch"
            if let results = await translateBatch(
                session, batch.map { $0.text }) {
                await MainActor.run {
                    for (offset, item) in batch.enumerated() {
                        let text = offset < results.count
                            ? results[offset] : nil
                        fillTranslated(index: item.index,
                                       text: text ?? item.text,
                                       gen: gen)
                    }
                }
            } else {
                // Whole-batch failure/timeout: per-cue retry;
                // a single failed cue keeps its original text
                // and never blocks the rest. Write back per
                // cue so progress/watchdog see movement.
                mode = "serial-fallback"
                for item in batch {
                    let text = await translateOne(session, item.text)
                    await MainActor.run {
                        guard gen == generation else { return }
                        fillTranslated(index: item.index,
                                       text: text ?? item.text,
                                       gen: gen)
                        updatePipelineProgress()
                    }
                    await Task.yield()
                }
            }
            let elapsed = Date().timeIntervalSince(t0)
            await MainActor.run {
                guard gen == generation else { return }
                batchCount += 1
                batchSeconds += elapsed
                // Build 43: batch translations landed ->
                // checkpoint them with the cue list.
                saveCheckpoint(gen: gen)
                updatePipelineProgress()
                AppLog.write("pregen", "translation batch mode=\(mode) cues=\(batch.count) sec=\(String(format: "%.2f", elapsed)) done=\(translationDoneCount)/\(pipelineCues.count) queue=\(translationQueue.count)")
                maybeFinishPipeline(gen: gen)
            }
            // Yield between batches so realtime translation
            // on the same device is never starved.
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }
    #endif

    private func finish(cues: [PregenCue], gen: Int) {
        guard gen == generation else { return }
        translationWatchdog?.cancel(); translationWatchdog = nil
        PregenSubtitleCache.save(
            cues,
            key: PregenSubtitleCache.key(videoID: videoID, lang: pendingLang,
                                         target: pendingTarget, model: pendingModel),
            meta: .init(title: title, videoID: videoID, lang: pendingLang,
                        target: pendingTarget, model: pendingModel.rawValue,
                        cues: cues.count,
                        updatedAt: Date().timeIntervalSince1970))
        generating = false; progress = 1; phase = "生成完成"
        pipelineCues = []; translationQueue = []
        // Build 43: completed -> checkpoint obsolete.
        PregenCheckpointStore.delete(
            videoID: videoID, lang: pendingLang,
            target: pendingTarget, modelRaw: pendingModel.rawValue)
        checkpointThroughSec = 0
        clearRetained()
        #if canImport(Translation)
        translationConfig = nil
        #endif
        endBackgroundTask()
        completedRevision += 1
        recordTask(title: title, model: pendingModel.displayName, status: "已完成", videoID: videoID, item: pendingItem, lang: pendingLang, target: pendingTarget, modelRaw: pendingModel.rawValue)
        AppLog.write("pregen", "background generated cues=\(cues.count) saved local only title=\(title)")
        batchItemEnded(success: true)
        // Next batch item already generating -> a floating
        // PiP stays up (title/percent refresh only, no new
        // foreground pop); nothing active -> it closes.
        reconcileAutoPiP(reason: "job-finished")
    }

    private func fail(_ message: String, gen: Int) {
        guard gen == generation else { return }
        // Build 43: failure KEEPS the checkpoint for
        // 继续生成; one final save captures any cues /
        // translations since the last chunk/batch save
        // (must run while generating is still true).
        saveCheckpoint(gen: gen)
        translationWatchdog?.cancel(); translationWatchdog = nil
        // Retain the task: user chooses continue / regenerate /
        // cancel (build 27), it never just disappears.
        generating = false; phase = "生成未完成"; errorText = message
        pipelineCues = []; translationQueue = []
        consumerToken += 1
        retainedFailed = true
        persistRetained(error: message)
        recordTask(title: title, model: pendingModel.displayName, status: "失败", videoID: videoID, item: pendingItem, lang: pendingLang, target: pendingTarget, modelRaw: pendingModel.rawValue)
        AppLog.write("pregen", "task retained after failure: \(message)")
        #if canImport(Translation)
        translationConfig = nil
        #endif
        endBackgroundTask()
        batchItemEnded(success: false)
        reconcileAutoPiP(reason: "job-failed")
    }

    func cancel() {
        // Build 43: user cancel drops checkpoints --
        // the running job's exact key plus every queued
        // batch item's (deleteAll: queued items may not
        // carry lang/target/model yet). Failure, by
        // contrast, keeps them for resume.
        if generating || retainedFailed {
            PregenCheckpointStore.delete(
                videoID: videoID, lang: pendingLang,
                target: pendingTarget,
                modelRaw: pendingModel.rawValue)
        }
        for queued in batchQueue + (batchCurrent.map { [$0] } ?? []) {
            PregenCheckpointStore.deleteAll(
                videoID: batchVideoID(queued))
        }
        checkpointThroughSec = 0
        if batchActive {
            AppLog.write("pregen", "batch cancelled by user remaining=\(batchQueue.count) total=\(batchTotal)")
            batchQueue = []; batchCurrent = nil; batchActive = false
            batchTotal = 0; batchDone = 0; batchSkipped = 0; batchFailed = 0
            persistBatch()
        }
        translationWatchdog?.cancel(); translationWatchdog = nil
        generation += 1
        consumerToken += 1
        task?.cancel(); task = nil
        pipelineCues = []; translationQueue = []
        generating = false; phase = ""
        clearRetained()
        #if canImport(Translation)
        translationConfig = nil
        #endif
        if !DownloadManager.shared.hasActiveDownloads {
            PregenPiPManager.shared.stop()
        }
        pipNotice = ""; pipSuppressedGeneration = nil
        pipWindowRetry?.cancel(); pipWindowRetry = nil
        pipLeaveConfirmed = false
        pipOpenedAutomatically = false
        endBackgroundTask()
        AppLog.write("pregen", "background generation cancelled by user")
    }

    /// Build 42 timing (user asked): the task PiP is
    /// background keep-alive ONLY. It auto-opens solely
    /// when the app is leaving the foreground
    /// (willResignActive / scene inactive) with an active
    /// task -- AVKit refuses new PiP once backgrounded
    /// (-1001, log 2026-12-23), so that transition is the
    /// last chance to float it. Foreground reconciles
    /// (job start, batch cross-item, scene-active, video
    /// PiP ending, toggle-on) never pop a new window:
    /// they only refresh an already-floating one, and
    /// returning to the foreground never force-closes it.
    /// No active task (finished / cancelled / failed /
    /// batch drained or paused) still auto-closes it.
    /// The settings toggle (default on) only gates the
    /// automatic open; the manual task-page button always
    /// works. Auto-open never steals a manually started
    /// video PiP (build 27). Failure never cancels
    /// generation.
    func reconcileAutoPiP(reason: String) {
        guard taskPiPActive else {
            pipWindowRetry?.cancel(); pipWindowRetry = nil
                pipOpenedAutomatically = false
            // Task round ended: manual-close / failure
            // suppression belongs to that round only.
            pipManualClosedGeneration = nil
            pipSuppressedGeneration = nil
            PiPArbiter.shared.noteTaskPiPStopped()
            if PregenPiPManager.shared.isStartingOrActive {
                AppLog.write("pregen", "pregen pip auto-close (\(reason)): no active task")
            }
            PregenPiPManager.shared.stop()
            if !batchActive { pipNotice = "" }
            return
        }
        // Build 45: the automatic-open moment is
        // resign-active itself. Its deferred
        // no-key-window retry may run while still
        // non-active in that leave; if the user already
        // came back to the foreground, it must not pop
        // the window.
        // Build 49 handoff: video PiP (either engine)
        // closed/failed while the app is backgrounded
        // and a task is still active -> task PiP takes
        // over the slot. Foreground release never pops
        // it (applicationState == .active falls through
        // to refresh/prepare below). Manual-close and
        // toggle suppression still apply inside enterPiP.
        let videoHandoff = (reason == "video-pip-stopped"
            || reason == "vlc-pip-stopped"
            || reason == "video-pip-failed"
            || reason == "video-pip-timeout"
            || reason == "vlc-pip-timeout")
            && UIApplication.shared.applicationState != .active
        if videoHandoff { pipLeaveConfirmed = true }
        let leavingForeground = reason == "leave-confirmed"
            || videoHandoff
            || (reason == "window-retry" && pipLeaveConfirmed
                && UIApplication.shared.applicationState != .active)
        if leavingForeground {
            enterPiP(auto: true)
        } else if PregenPiPManager.shared.isStartingOrActive {
            // Already floating (opened on backgrounding or
            // manually): keep it, refresh title/percent
            // for the current batch item. No start path.
            PregenPiPManager.shared.refresh(
                percent: taskPiPPercent, title: taskPiPTitle,
                detail: taskPiPDetail)
        } else {
            // Build 45: foreground never pops the window,
            // but pre-create the controller now so the
            // resign-active start is instant.
            prepareAutoPiP()
            AppLog.write("pregen", "pregen pip auto-open skipped (\(reason)): foreground generation does not pop task pip; controller prepared=\(PregenPiPManager.shared.isPrepared)")
        }
    }
    /// Build 45: pre-create the keep-alive PiP
    /// controller while foreground (toggle on, no
    /// manual video PiP, key window present). Never
    /// floats anything by itself.
    private func prepareAutoPiP() {
        // Build 51: the dummy player auto-floats on
        // backgrounding (auto-inline), so a manually
        // closed window must not even be prepared --
        // preparing would reopen it against the manual
        // close. Failure suppression still prepares: it
        // lifts at resign and enterPiP re-checks.
        guard taskPiPActive,
              pipManualClosedGeneration != generation,
              UserDefaults.standard.object(forKey: "pregenPiPEnabled") as? Bool ?? true,
              !PregenPiPManager.shared.isStartingOrActive,
              !PiPManager.shared.isStartingOrActive,
              !VLCEngine.anyPiPActive,
              UIApplication.shared.applicationState == .active,
              let window = UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { return }
        PregenPiPManager.shared.prepare(
            percent: taskPiPPercent, title: taskPiPTitle,
            detail: taskPiPDetail, in: window)
    }
    /// Settings toggle flipped mid-job: on -> arm the
    /// background auto-open (foreground still does not
    /// pop it; manual button remains); off -> close the
    /// floating window now (explicit user action).
    func autoPiPToggleChanged(enabled: Bool) {
        if enabled {
            pipSuppressedGeneration = nil
            pipNotice = ""
            reconcileAutoPiP(reason: "toggle-on")
        } else if taskPiPActive {
                pipOpenedAutomatically = false
            PregenPiPManager.shared.stop()
            pipNotice = "任务小窗已关闭（设置里可开）；切到后台无法保持任务持续运行，任务可能被系统挂起/中断，也可点小窗图标手动开启保活。"
            AppLog.write("pregen", "pregen pip auto-close (toggle-off)")
        }
    }
    func appDidBackground() {
        // Pause gates (build 40/42): backgrounded playback
        // pauses unless manual video PiP keeps it playing,
        // so a generation paused for realtime/playback
        // resumes here (the gates re-check video PiP while
        // waiting).
        appInBackground = true
        guard taskPiPActive else { return }
        // Build 45: resign-active already started the
        // keep-alive PiP; reaching background only
        // retries if that start never happened (e.g.
        // no key window at resign time). A refusal here
        // lands in the normal failure path.
        pipLeaveConfirmed = true
        if !PregenPiPManager.shared.isStartingOrActive {
            AppLog.write("pregen", "pregen pip leave confirmed (background reached, not yet starting)")
            reconcileAutoPiP(reason: "leave-confirmed")
        }
    }
    func appDidBecomeActive() {
        appInBackground = false
        // Build 45: Control Centre / Face ID false
        // alarm -- the auto-opened window closes below
        // on foreground return.
        pipLeaveConfirmed = false
        // Build 47: a pending automatic failure retry
        // must not fire now that we are foreground.
        PregenPiPManager.shared.cancelAutoRetryOnForegroundReturn()
        // Build 43: an AUTOMATICALLY opened task PiP
        // closes on return to the foreground (its
        // keep-alive job is done while the app is up; the
        // next confirmed leave reopens it). A manually
        // opened one is the user's and stays. No new
        // window is popped here either way.
        if pipOpenedAutomatically,
           PregenPiPManager.shared.isStartingOrActive {
            pipOpenedAutomatically = false
            PregenPiPManager.shared.stop()
            pipNotice = ""
            AppLog.write("pregen", "pregen pip auto-close on foreground return (auto-opened; manual windows stay)")
            // Build 47: fall through to re-prepare.
            // stop()/failure teardown destroys the
            // prepared controller; without re-preparing
            // here the next resign logged prepared=false
            // (2026-12-23 07:38:37) and had to build
            // fresh at resign time.
        }
        pipOpenedAutomatically = false
        reconcileAutoPiP(reason: "scene-active")
    }
    /// Build 45: resigning active starts the
    /// keep-alive PiP IMMEDIATELY, from the prepared
    /// controller. Waiting to confirm a real leave
    /// (build 43, 1.2s) put startPictureInPicture
    /// after backgrounding (appState=2) and AVKit
    /// refused it (-1001, log 2026-12-23); manual
    /// foreground starts always worked. Control
    /// Centre / Face ID false alarms auto-close on
    /// foreground return (appDidBecomeActive).
    /// Manual-close / failure suppression from this
    /// foreground session is lifted here, so leaving
    /// reopens it. Video PiP stays manual-only.
    func appWillResignActive() {
        guard taskPiPActive else { return }
        // Build 48: lift failure suppression only; a
        // manual close stays honoured (manual priority).
        pipSuppressedGeneration = nil
        pipLeaveConfirmed = true
        beginBackgroundTask()
        AppLog.write("pregen", "pregen pip auto-open at resign-active (immediate, prepared=\(PregenPiPManager.shared.isPrepared))")
        reconcileAutoPiP(reason: "leave-confirmed")
    }
    private func pipAutoFailed(_ reason: String) {
        guard taskPiPActive else { return }
        pipSuppressedGeneration = generation
        pipNotice = "任务小窗自动开启失败，任务继续进行；回到 App 后可在任务页点小窗图标手动开启保活，下次切到后台也会再自动尝试。"
        AppLog.write("pregen", "pregen pip auto failed (\(reason)); generation continues, manual hint shown")
    }
    private func pipUserClosed() {
        guard taskPiPActive else { return }
        pipOpenedAutomatically = false
        pipSuppressedGeneration = generation
        pipManualClosedGeneration = generation
        pipNotice = "小窗已关闭，任务继续进行；手动关闭后不会自动再开，点小窗图标可手动开启。"
        AppLog.write("pregen", "pregen pip closed by user; manual priority, auto-reopen suppressed for this job")
    }
    func enterPiP(auto: Bool = false) {
        guard taskPiPActive else { return }
        if auto {
            guard UserDefaults.standard.object(forKey: "pregenPiPEnabled") as? Bool ?? true else {
                pipNotice = "任务小窗已关闭（设置里可开）；切到后台无法保持任务持续运行，任务可能被系统挂起/中断，也可点小窗图标手动开启保活。"
                return
            }
            guard pipSuppressedGeneration != generation,
                  pipManualClosedGeneration != generation else {
                AppLog.write("pregen", "pregen pip auto-open skipped: manual close honoured for this job")
                return
            }
        } else {
            pipSuppressedGeneration = nil
            pipManualClosedGeneration = nil
            // Build 43: a manual tap claims the window
            // (even if it is already floating from an
            // auto-open): foreground return must not
            // close what the user explicitly asked for.
            pipOpenedAutomatically = false
        }
        if PregenPiPManager.shared.isStartingOrActive
            && !PregenPiPManager.shared.recoverStuckStart() {
            // Already up (e.g. next batch item): refresh the
            // frame title/percent instead of restarting.
            PregenPiPManager.shared.refresh(
                percent: taskPiPPercent, title: taskPiPTitle,
                detail: taskPiPDetail)
            pipNotice = ""
            return
        }
        beginBackgroundTask()
        if UIApplication.shared.applicationState == .background
            && !pipLeaveConfirmed {
            // Starting PiP from the background is refused
            // (-1001); do not burn attempts or suppress.
            // The next confirmed leave retries (build 43:
            // foreground return alone does not pop it).
            // A CONFIRMED leave (build 43) still attempts
            // the start: it fires the moment background
            // is reached / the inactive check passes, and
            // not trying guarantees no keep-alive at all;
            // a refusal lands in the existing failure
            // path (notice + suppression, generation
            // continues).
            pipNotice = "任务小窗未能开启（切后台时启动被系统拒绝），生成继续进行；下次切到后台时会再自动尝试，或回 App 在任务页点小窗图标手动开启保活。"
            AppLog.write("pregen", "pregen pip deferred: app backgrounded, start would be refused")
            return
        }
        if !PiPArbiter.shared.canStartTaskPiP {
            pipNotice = "视频小窗占用中，任务小窗未开启；视频小窗关闭后下次切到后台会自动开启，或在任务页点小窗图标手动开启。"
            AppLog.write("pregen", "pregen pip skipped: manual video pip active (priority)")
            return
        }
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else {
            // No key window at the resign-active moment:
            // starting with no window can never become
            // possible. Retry briefly -- reconcile only
            // honours the retry while still inactive, so
            // coming back to the foreground cannot pop it.
            // Not a failure, no suppression.
            AppLog.write("pregen", "pregen pip deferred: no key window yet")
            pipWindowRetry?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.reconcileAutoPiP(reason: "window-retry")
            }
            pipWindowRetry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
            return
        }
        pipNotice = ""
        // Build 43: mark the source of this start so
        // foreground return closes only auto-opened
        // windows. (Already-floating refresh paths above
        // return earlier and keep the existing mark,
        // except a manual tap claims it.)
        pipOpenedAutomatically = auto
        PregenPiPManager.shared.start(
            percent: taskPiPPercent, title: taskPiPTitle,
            detail: taskPiPDetail, in: window, auto: auto)
        AppLog.write("pregen", "pregen pip enter auto=\(auto) (keep-alive, playback untouched)")
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView(); v.player = player
        Task { @MainActor in PiPManager.shared.attach(view: v) }
        return v
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        uiView.player = player
        Task { @MainActor in PiPManager.shared.attach(view: uiView) }
    }
}
final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var player: AVPlayer? {
        get { (layer as? AVPlayerLayer)?.player }
        set { (layer as? AVPlayerLayer)?.player = newValue; (layer as? AVPlayerLayer)?.videoGravity = .resizeAspect }
    }
}
struct AirPlayButton: UIViewRepresentable {
    /// Set when the picker is hidden behind another control
    /// (top-bar slot): the owner keeps a weak ref and fires
    /// the picker's own button on tap, so the system route
    /// picker still anchors at that spot. Panel use leaves
    /// this nil and overlays the picker directly.
    var onMake: ((AVRoutePickerView) -> Void)? = nil
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView(); v.tintColor = .white; v.activeTintColor = UIColor(red: 0.96, green: 0.71, blue: 0.01, alpha: 1)
        onMake?(v)
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
/// Weak holder for the hidden top-bar route picker.
final class RoutePickerBox {
    weak var view: AVRoutePickerView?
}

/// Build 43: guard-corrected playback clock, shared by
/// the subtitle display gate, the PCM pacing release
/// and the FFmpeg ahead-limit. VLCEngine's position-
/// discontinuity guard (build 42, VLCPlayer tick)
/// already computes the corrected position and reports
/// it via onClock -- but the display clock and the
/// clock providers read the RAW VLC clock, so during a
/// jump-correction window they saw the jumped position
/// (22.8 -> 1478): display cues looked minutes behind
/// and were dropped as backlog, FFmpeg's ahead-limit
/// let decoding race ahead -- a subtitle gap until the
/// picture was seeked back. This box simply republishes
/// the guard's corrected value (extrapolated at the
/// playback rate between the 0.25s ticks); no sync
/// parameter changes. Stale (>2s, tick stopped /
/// fallback) falls back to the raw clock, so a dead
/// tick can never freeze subtitles (the build 29
/// frozen-`current` lesson). Thread-safe: providers are
/// read from the pacing / FFmpeg threads.
final class CorrectedPlaybackClock {
    private let lock = NSLock()
    private var corrected: Double?
    private var correctedAt = Date.distantPast
    private var playing = false
    private var rate: Double = 1
    private var duration: Double = 0
    func setDuration(_ value: Double) {
        guard value.isFinite, value >= 0 else { return }
        lock.lock(); duration = value; lock.unlock()
    }
    private func bounded(_ value: Double) -> Bool {
        value.isFinite && value >= 0
            && (duration <= 0
                || value <= duration + max(2, duration * 0.005))
    }
    func update(corrected: Double, playing: Bool, rate: Double) {
        lock.lock()
        defer { lock.unlock() }
        // Beyond-duration readings never become the anchor
        // (build 84: raw 6186.7s on a 1567s video).
        guard bounded(corrected) else { return }
        self.corrected = corrected
        correctedAt = Date()
        self.playing = playing
        self.rate = rate > 0 ? rate : 1
    }
    /// Corrected now. Raw is only a fallback when it is
    /// bounded AND not a giant jump from the anchor; an
    /// invalid raw can never reach pacing/catch-up.
    func now(raw: Double?) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let corrected else {
            return raw.flatMap { bounded($0) ? $0 : nil }
        }
        let age = Date().timeIntervalSince(correctedAt)
        var extrapolated = corrected + (playing ? age * rate : 0)
        if duration > 0 { extrapolated = min(extrapolated, duration) }
        guard age >= 2 else { return extrapolated }
        guard let raw, bounded(raw),
              abs(raw - extrapolated) <= 30 else {
            return extrapolated
        }
        return raw
    }
}

/// Wrapping chip flow for the 影片详情 actor/tag chips
/// (build 57): left-aligned rows, 8pt gaps, each chip at
/// its natural size.
private struct DetailChipFlow: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize,
                      subviews: Subviews,
                      cache: inout ()) -> CGSize {
        // Width is always the panel inner width: an
        // unspecified/infinite proposal must not lay all
        // chips on one overflowing row (Scott 2026-12-24
        // 影片详情出错：内容比面板宽左右溢出).
        let maxWidth = proposal.width ?? 320
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sub in subviews {
            let natural = sub.sizeThatFits(.unspecified)
            let size = sub.sizeThatFits(ProposedViewSize(
                width: min(natural.width, maxWidth),
                height: natural.height))
            if x > 0, x + size.width > maxWidth {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }
    func placeSubviews(in bounds: CGRect,
                       proposal: ProposedViewSize,
                       subviews: Subviews,
                       cache: inout ()) {
        var x = bounds.minX, y = bounds.minY
        var rowHeight: CGFloat = 0
        for sub in subviews {
            let natural = sub.sizeThatFits(.unspecified)
            let size = sub.sizeThatFits(ProposedViewSize(
                width: min(natural.width, bounds.width),
                height: natural.height))
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX; y += rowHeight + spacing
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y),
                      proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Build 61 影片详情编辑候选 (Scott 2026-12-24「这个编辑
/// 和资源库里不一致」): the player edit form mirrors the
/// library video-edit modal (server/index.html
/// openVideoEdit) field for field, so its candidate rows
/// are decoded from the page's own DATA.actors /
/// buildStudios() through the bridge -- the same lists,
/// counts, ratings and region judgement the modal shows,
/// never a native re-derivation.
private struct DetailEditActorCandidate: Decodable, Identifiable {
    let name: String
    let display: String
    let count: Int
    let rating: Int
    let region: String
    let photo: String?
    var id: String { name }
}
private struct DetailEditStudioCandidate: Decodable, Identifiable {
    let name: String
    let region: String
    let count: Int
    var id: String { region + ":" + name }
}
private struct DetailEditSaveResult: Decodable {
    struct Studio: Decodable {
        let name: String
        let region: String
    }
    let ok: Bool
    let mp4Queued: Bool?
    let actors: [String]?
    let studio: Studio?
    let error: String?
    enum CodingKeys: String, CodingKey {
        case ok, actors, studio, error
        case mp4Queued = "mp4_queued"
    }
}
private struct DetailEditPayload: Decodable {
    let admin: Bool
    let studioName: String
    let studioRegion: String
    let actors: [String]
    let remark: String?
    let actorCandidates: [DetailEditActorCandidate]
    let studioCandidates: [DetailEditStudioCandidate]
    let tagPool: [String]
    let hasCover: Bool
}
private struct FaceCapturePayload: Decodable {
    let admin: Bool
    let actors: [String]
    let actorCandidates: [FaceActorCandidate]
}
private struct FaceFrameFetchItem: Decodable {
    let t: Double
    let ok: Bool
    let b64: String?
    let error: String?
}

private struct FaceCaptureSaveResult: Decodable {
    let ok: Bool
    let actors: [String]?
    let path: String?
    let error: String?
    let partial: Bool?
}

/// Resolution label + gold rule (Scott 2026-12-24
/// 「4k 以上不管什么 都给4k金标」): 4K-and-above is gold
/// no matter the dynamic range (HDR or SDR), codec, or
/// source; below 4K stays plain white/grey. Judged on
/// both dimensions, not height alone, so a cropped 4K
/// (3840x1600), DCI 4K (4096x2160) and vertical 4K
/// (2160x3840) all count -- the old height-only ladder
/// labelled cropped 4K as 2K/1600P and missed the gold.
/// 8K likewise (long side >= 7680 or short side >= 4320).
/// Below 4K the ladder is long/short-side aware too, so
/// cropped 2560x1080 reads 2K and vertical 1080x1920
/// reads 1080, matching the web badge injection in
/// ContentView (same thresholds, keep them in sync).
private enum ResolutionLabel {
    static func label(width: Int, height: Int,
                      uppercaseP: Bool) -> String? {
        let dims = [width, height].filter { $0 > 0 }
        guard let long = dims.max(), let short = dims.min()
        else { return nil }
        let p = uppercaseP ? "P" : "p"
        if long >= 7680 || short >= 4320 { return "8K" }
        if long >= 3840 || short >= 2160 { return "4K" }
        if long >= 2560 || short >= 1440 { return "2K" }
        if long >= 1920 || short >= 1080 { return "1080" + p }
        if long >= 1280 || short >= 720 { return "720" + p }
        if long >= 854 || short >= 480 { return "480" + p }
        return "\(short)" + p
    }
    /// Gold applies to the 4K/8K labels only; HDR/SDR and
    /// codec never enter this check, so 4K SDR is gold
    /// and a lone sub-4K HDR stays plain.
    static func isGold(_ label: String) -> Bool {
        label == "4K" || label == "8K"
    }
}

/// Gold label with a slowly flowing highlight （金标溢彩，
/// Scott 2026-12-24): used for 4K-and-above (any HDR/SDR,
/// codec or source) and 高精字幕 only. Reduce Motion
/// keeps a static gold gradient.
private struct GoldShimmerText: View {
    let text: String
    let font: Font
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = 0
    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(LinearGradient(
                colors: [Color(red: 0.72, green: 0.48, blue: 0.08),
                         Color(red: 1, green: 0.84, blue: 0.35),
                         Color(red: 1, green: 0.96, blue: 0.72),
                         Color(red: 1, green: 0.78, blue: 0.22),
                         Color(red: 0.72, green: 0.48, blue: 0.08)],
                startPoint: UnitPoint(x: -1 + phase * 2, y: 0.5),
                endPoint: UnitPoint(x: phase * 2, y: 0.5)))
            // Scott 2026-12-24 14:00「光让图标发糊」:
            // glow 收紧（半径 6→2、透明度 .55→.22），
            // 流光保留，字边保持锐利不糊。
            .shadow(color: Color(red: 1, green: 0.72, blue: 0.2)
                        .opacity(0.22),
                    radius: 2)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 2.8)
                    .repeatForever(autoreverses: false)) {
                    phase = 1
                }
            }
    }
}

struct LivePlayerView: View {
    let url: URL
    var playlist: [PlaylistItem] = []
    var bridge: WebBridge? = nil
    /// Build 97 automated self-test: when set, the runner
    /// drives this exact player (seek/play/quality/close)
    /// and reads snapshots/events back. Nil in normal use;
    /// every self-test guard below keys off this.
    var selfTest: SelfTestPlaybackSession? = nil
    var initialPosition: Double = 0
    @ObservedObject private var selfTestObserver:
        SelfTestPlaybackSession
    init(url: URL, playlist: [PlaylistItem] = [],
         bridge: WebBridge? = nil,
         selfTest: SelfTestPlaybackSession? = nil,
         initialPosition: Double = 0) {
        self.url = url
        self.playlist = playlist
        self.bridge = bridge
        self.selfTest = selfTest
        self.initialPosition = initialPosition
        _selfTestObserver = ObservedObject(
            wrappedValue: selfTest ?? .inactive)
    }
    private var isSelfTest: Bool { selfTest != nil }
    @State private var index = 0
    // Build 82 album swipe: album-grid neighbours
    // arrive as yuanku-photo:// placeholders (only
    // the tapped asset was resolved in the grid).
    // Switching onto one lazily requestAVAssets it;
    // resolved URLs backfill here so swiping back
    // is instant. Generation + target index guard
    // rapid swipes: only the last target loads.
    @State private var photoResolvedURLs: [String: URL] = [:]
    @State private var photoResolveGeneration = 0
    @State private var photoResolvingIndex: Int? = nil
    @State private var photoRequestID: PHImageRequestID? = nil
    @State private var showReport = false
    @State private var reportIssue = "无法播放"
    @State private var reportNote = ""
    @State private var reportStatus = ""
    @State private var showControls = true
    @State private var vlcFallbackToAV = false
    @State private var playbackError = ""
    @State private var lastItemStatusLog = "" 
    @State private var isPlaying = true
    @State private var current: Double = 0
    @State private var duration: Double = 0
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    /// One endScrub per drag/jump session; duration
    /// frozen at drag start so preview/end targets
    /// cannot drift when VLC reports length late.
    @State private var scrubSessionActive = false
    @State private var scrubDuration: Double = 0
    @State private var pictureStalled = false
    /// Drag/reload black-screen cover: last cover image
    /// stays over the drawable until the engine
    /// confirms the first frame (incl. after 480p
    /// downgrade reload). Never a bare black screen.
    @State private var pictureCoverShown = false
    @State private var pictureCoverFailed = false
    @State private var pictureCoverAnchor: Double = 0
    @State private var pictureCoverImage: UIImage? = nil
    /// Seek anchor (Scott 2026-12-25 拖动回弹/时间不对):
    /// after release the target is the clock until VLC
    /// actually lands there. Old-position ticks must
    /// not overwrite progress/time; a stalled picture
    /// stops at the target and resumes from it.
    @State private var seekAnchorTarget: Double?
    @State private var seekAnchorFrom: Double = 0
    private var displayCurrent: Double {
        let raw = scrubbing ? scrubValue
            : (seekAnchorTarget ?? current)
        let clamped = max(raw, 0)
        return duration > 0 ? min(clamped, duration)
            : clamped
    }
    @State private var stallHintAt = Date.distantPast
    @State private var wasPlayingBeforeScrub = false
    @State private var wasSubtitleEnabledBeforeScrub = false
    @State private var seekGeneration = 0
    // Build 50 seek debounce: log 2026-12-24 04:12:02
    // scrub begin/end toggled 6x in 50ms at the same
    // target, restarting the subtitle pipeline each
    // time. Same-target endScrub inside 600ms is one.
    @State private var lastSeekEndAt = Date.distantPast
    @State private var lastSeekEndTarget = -1.0
    @State private var scrubSkipIsolation = false
    @State private var lastPreviewSeek = Date.distantPast
    // Build 33 scrub preview: throttled VLC picture seeks while
    // dragging so the frame follows the thumb (was frozen until
    // release). Target/count reset in beginScrub.
    @State private var lastPreviewSeekTarget: Double = 0
    @State private var previewSeekCount = 0
    @State private var previewSeekWork: DispatchWorkItem?
    @State private var speed: Float = 1
    @State private var resolution = ""
    /// Build 54 dd-style playback info toast (Scott's dd
    /// screenshot): on playback start (open / episode
    /// switch) a translucent card at the top-right shows
    /// left "720P SDR" / "H.264 8-bit · 3.0 Mbps", right
    /// "AAC" / "2.0", plus a gold 高精字幕 line when a
    /// Medium track exists, then fades out on its own.
    /// Fields that cannot be probed are omitted, never
    /// guessed. Pure overlay, never intercepts touches.
    @State private var infoToastPending = false
    @State private var infoToastLabel = ""
    @State private var infoToastDynamicRange = ""
    @State private var infoToastVideoCodec = ""
    @State private var infoToastBitDepth = 0
    @State private var infoToastMbps = 0.0
    @State private var infoToastAudioCodec = ""
    @State private var infoToastAudioChannels = 0
    @State private var infoToastHighSubtitle = false
    @State private var infoToastVisible = false
    @State private var infoToastSeq = 0
    /// Build 96: exact picture URL handed to VLC for the
    /// current item/tier. Server playback uses origproxy/HLS
    /// loopback URLs, so comparing currentMediaURL with the
    /// original item URL never matched and the resolution
    /// badge never fired. This expected URL + generation is
    /// the stale guard against previous-episode videoSize.
    @State private var expectedPictureURL: URL?
    @State private var infoBadgeGeneration = 0
    @State private var infoBadgeBlockedLogKey = ""
    /// Scott 2026-12-24: after ~3s the info card does not
    /// just fade -- it shrinks into the abbreviation
    /// badges in the top bar itself, right-aligned in the
    /// gap between the title and the aspect icon. The
    /// badges are display-only: no Button, no tap
    /// gesture, hit testing off, so it can never reopen
    /// the card. While the card is up the badge is hidden
    /// (opacity 0, layout kept) so two "720P" never show
    /// at once; it fades in as the card shrinks into it.
    @State private var infoToastShrinking = false
    /// Global frames of badge / card, read via
    /// onGeometryChange, so the shrink can aim the card
    /// at the badge's real position (title length and
    /// orientation vary). matchedGeometryEffect was not
    /// used: card and badge live in different conditional
    /// hierarchies (overlay vs showControls top bar), so
    /// a matched pair would pop whenever the chrome is
    /// hidden; scale+offset+opacity is the safe route.
    @State private var infoBadgeFrame: CGRect = .zero
    @State private var infoToastFrame: CGRect = .zero
    @State private var rating = 0
    // Default translation ON, language follows video region
    // (west = English, asia = Japanese). Manual off lasts for this
    // player session; manual language lasts until the next swipe.
    @AppStorage("defaultTranslateEnabled") private var defaultTranslateEnabled: Bool = true
    @AppStorage("aiSubtitleLanguages") private var aiSubtitleLanguages: String = "en,ja,ko,zh"
    /// 字幕就绪再播放 (default off, set in 设置 › AI 字幕翻译):
    /// opening/switching/scrubbing holds playback until the first
    /// translated subtitle is displayed — no timeout; only that
    /// subtitle or manual play starts playback.
    /// Translation target script: zh-Hans / zh-Hant, chosen in the
    /// player 字幕 menu or 设置 › AI 字幕管理, persisted. Recognition
    /// language (auto EN/JA by region) is unaffected.
    @AppStorage("aiSubtitleTarget") private var targetLanguage: String = "zh-Hans"
    /// 原文对照 (default on): off shows only translated Chinese.
    @AppStorage("showOriginalSubtitle") private var showOriginalSubtitle: Bool = true
    /// 显示识别启动提示 (设置 › 日志与反馈, default off,
    /// Scott 2026-12-25): off = no recognizer startup/ready
    /// pill, only real subtitles/errors; on = stage pill shown
    /// for diagnostics. Key/default mirror SettingsTabView.
    @AppStorage("showRecognizerStartupHint") private var showRecognizerStartupHint: Bool = false
    // Build 55 player chrome (设置 › 播放): seek step for
    // double-tap + 快转/倒转 buttons, and per-button visibility.
    // Keys/defaults mirror SettingsTabView exactly; all on.
    // Build 56 split (Scott 2026-12-24 拆分): separate
    // 快进/快退 steps. New keys default 0 = unset, in
    // which case the legacy combined key's stored value
    // is the initial for both (migration); once a picker
    // writes a new key that direction is independent.
    @AppStorage("playerSeekStepSeconds") private var playerSeekStepSeconds: Int = 10
    @AppStorage("playerSeekForwardSeconds") private var playerSeekForwardSeconds: Int = 0
    @AppStorage("playerSeekBackwardSeconds") private var playerSeekBackwardSeconds: Int = 0
    @AppStorage("playerShowAirPlay") private var playerShowAirPlay: Bool = true
    @AppStorage("playerShowAspect") private var playerShowAspect: Bool = true
    @AppStorage("playerShowSubtitleButton") private var playerShowSubtitleButton: Bool = true
    @AppStorage("playerShowEpisodes") private var playerShowEpisodes: Bool = true
    @AppStorage("playerShowSpeed") private var playerShowSpeed: Bool = true
    @AppStorage("playerShowNext") private var playerShowNext: Bool = true
    // No side seek buttons at all (Scott 2026-12-24):
    // double-tap left/right half seeks, YouTube style.
    @AppStorage("playerShowLock") private var playerShowLock: Bool = true
    @AppStorage("playerShowRotate") private var playerShowRotate: Bool = true
    @AppStorage("playerShowMore") private var playerShowMore: Bool = true
    /// Stored value outside the offered steps falls back
    /// to the legacy combined value, then to 10s.
    private func seekStep(_ stored: Int) -> Int {
        let steps = [3, 5, 10, 15, 20, 30, 45, 60]
        if steps.contains(stored) { return stored }
        return steps.contains(playerSeekStepSeconds)
            ? playerSeekStepSeconds : 10
    }
    private var seekForwardSeconds: Int {
        seekStep(playerSeekForwardSeconds)
    }
    private var seekBackwardSeconds: Int {
        seekStep(playerSeekBackwardSeconds)
    }
    /// Build 55: controls locked (only the unlock button shows;
    /// taps / double-tap seek / swipe episode are inert).
    @State private var controlsLocked = false
    /// 画面适配 (dd menu, Scott 2026-12-24): 0 适应画面 /
    /// 1 填满画面 / 2 拉伸填满 / 3 双指缩放, persisted.
    /// Old session values 0/1/2 map onto the same modes.
    @AppStorage("playerAspectMode") private var aspectMode = 0
    /// Top-bar slot occupant (Scott 2026-12-24 13:26):
    /// long-press the 画面适配 button to replace that spot
    /// with 投屏 / 小窗, or back to 画面适配. Persisted;
    /// default 画面适配. The … panel top row rotates
    /// with the slot (Scott 2026-12-24 16:13): it shows
    /// the other two of 适配/投屏/小窗, never a repeat. 设置「画面适配按钮」switch shows/
    /// hides the slot itself, whatever occupies it; 设置
    /// 「投屏入口」only governs the … panel entry, so an
    /// explicitly chosen 投屏 slot stays even if that is off.
    @AppStorage("playerTopSlotAction") private var topSlotAction = "aspect"
    @State private var routePickerBox = RoutePickerBox()
    /// 画面比例 submenu: original / 4:3 / 5:4 / 16:9 /
    /// 16:10 / 18:9 / 21:9 / 2.35:1, persisted.
    @AppStorage("playerAspectRatio") private var aspectRatio = "original"
    /// Build 75 码率选择 (Scott 2026-12-25「原画 1080 720
    /// 480」+ 360 保底档), build 76 adds 「自动」on top
    /// (Scott 2026-12-25「没有自动选项」): playerQuality is
    /// the user's selection -- "auto" or a manual tier --
    /// persisted, default original.
    @AppStorage("playerQuality") private var playerQuality = "auto"
    // Build 108: @AppStorage can read stale inside closures
    // after switchQuality (scrub-original fell back to 720);
    // this in-memory mirror is the current selection truth.
    @State private var selectedQualityOverride: String? = nil
    private var selectedQuality: String {
        selectedQualityOverride ?? playerQuality
    }
    /// Build 76 锁定推荐码率 (Scott 2026-12-25): a lock
    /// OVERLAY, highest priority -- while on, playback is
    /// pinned to the latest network-test recommendation and
    /// the panel is disabled. It never overwrites
    /// playerQuality, so turning it off restores the prior
    /// auto/manual selection exactly.
    @AppStorage("netTestLockRecommendedQuality")
    private var lockRecommendedQuality = false
    @AppStorage("netTestRecommendedQuality")
    private var storedRecommendedQuality = ""
    @AppStorage("netTestDownloadMbps")
    private var storedNetTestDownloadMbps = 0.0
    @AppStorage("netTestLatencyMs")
    private var storedNetTestLatencyMs = 0.0
    /// Stored recommendations are re-derived under the
    /// current thresholds (原画 >=25Mbps), so an old
    /// 9.7Mbps -> 原画 result immediately becomes 1080p
    /// for both 自动 and 锁定推荐码率.
    private var recommendedQuality: String {
        NetQualityPolicy.normalizedKey(
            storedKey: storedRecommendedQuality,
            storedMbps: storedNetTestDownloadMbps,
            storedLatencyMs: storedNetTestLatencyMs)
    }
    private static let qualityTiers =
        ["original", "1080", "720", "480", "360"]
    private var qualityLocked: Bool {
        lockRecommendedQuality
            && Self.qualityTiers.contains(recommendedQuality)
    }
    /// 自动 resolves to: latest speed-test recommendation,
    /// else the adaptive engine's measured-throughput tier,
    /// else original (a background speed test then refines
    /// it -- see maybeStartAutoNetTest).
    private var autoQuality: String {
        let candidate: String
        if let abrQuality,
           Self.qualityTiers.contains(abrQuality) {
            candidate = abrQuality
        } else if Self.qualityTiers
            .contains(recommendedQuality) {
            candidate = recommendedQuality
        } else {
            candidate = RemoteAdaptive.shared
                .suggestedQualityKey ?? "original"
        }
        // Build 95 (B log): stale nettest recommendation
        // 1080p must not override live 1.55Mbps/supported
        // 360p at playback start. Auto is capped by the
        // live latency-discounted supported tier; manual
        // and locked selections are untouched.
        guard let supported = RemoteAdaptive.shared
                .suggestedQualityKey,
              let candIdx = Self.qualityTiers
                .firstIndex(of: candidate),
              let supIdx = Self.qualityTiers
                .firstIndex(of: supported)
        else { return candidate }
        return Self.qualityTiers[max(candIdx, supIdx)]
    }
    /// Scott 2026-12-26: a manually selected tier is
    /// sticky. Seek/stall/freeze recovery may rebuild at
    /// that tier, but must never auto-change it. Only an
    /// explicit user tap (quality menu / 切480p) changes it.
    private var isManualQuality: Bool {
        selectedQuality != "auto" && !qualityLocked
            && Self.qualityTiers.contains(selectedQuality)
    }
    private var effectiveQuality: String {
        if isManualQuality { return selectedQuality }
        // Seek-recovery 480p preview overrides even a
        // locked original tier until picture lands and
        // bandwidth supports upgrading again.
        if let seekPreviewQuality { return seekPreviewQuality }
        if qualityLocked { return recommendedQuality }
        return selectedQuality == "auto" ? autoQuality
            : selectedQuality
    }
    /// Stall auto-downgrade target by measured bandwidth:
    /// >=3.9Mbps -> 1080p (so the 9.7Mbps link leaves
    /// 原画 for 1080p, not straight to 480p), >=2.4Mbps
    /// -> 720p, below that 480p. With no live throughput
    /// sample use the normalized speed-test Mbps/tier.
    /// Always at least one tier below the current tier,
    /// so a repeated stall walks 原画 -> 1080 -> 720 ->
    /// 480 instead of rebuilding the stalled tier.
    private var stallDowngradeQuality: String {
        // Latency-discounted live tier first: 1.55Mbps at
        // high RTT supports 360p, not the old raw-threshold
        // 480p floor that froze repeatedly in A/B/C logs.
        let supported = RemoteAdaptive.shared
            .suggestedQualityKey
            ?? (Self.qualityTiers.contains(recommendedQuality)
                ? recommendedQuality : "480")
        let tiers = Self.qualityTiers
        guard let curIdx = tiers.firstIndex(of: effectiveQuality),
              let supIdx = tiers.firstIndex(of: supported)
        else { return supported }
        return tiers[min(max(supIdx, curIdx + 1),
                         tiers.count - 1)]
    }
    /// Background speed test for 自动 with no recommendation
    /// yet; cooldown stops a failing test looping per episode.
    @StateObject private var autoNetTestRunner = NetTestRunner()
    // Build 78 ABR: live auto tier during playback.
    @State private var abrQuality: String? = nil
    /// Original-tier remote drag / seek mismatch / true
    /// freeze: 480p first to get a picture, then upgrade
    /// back toward the prior tier once landed + stable
    /// and bandwidth supports it (build 87 log: original
    /// seek 164.5 raw pinned, subtitle recovery 15.06s;
    /// seek 16.7 raw stuck 255.5 to cover cap8 fail).
    @State private var seekPreviewQuality: String? = nil
    @State private var seekPreviewRestoreQuality: String? = nil
    @State private var seekPreviewUpgradeWork: DispatchWorkItem? = nil
    @State private var abrCandidate: String? = nil
    @State private var abrCandidateCount = 0
    @State private var abrLastSwitch = Date.distantPast
    @State private var autoNetTestLastStart = Date.distantPast
    @State private var pinchScale: CGFloat = 1
    @State private var pinchLastScale: CGFloat = 1
    @State private var pinchOffset: CGSize = .zero
    @State private var pinchLastOffset: CGSize = .zero
    @State private var videoPixelSize: CGSize = .zero
    /// YouTube-style double-tap seek feedback (Scott
    /// 2026-12-24): half-screen ripple + accumulated
    /// "+N秒"/"-N秒" + target time, fades in ~0.7s.
    /// Rapid repeats in one direction accumulate from
    /// the previous target; switching direction resets.
    @State private var airPlayActive = false
    @State private var showVideoDetail = false
    @State private var detailEditing = false
    /// Build 61 edit form state, mirroring the library
    /// modal's locals: manual studio input (overrides the
    /// picked existing studio), picked studio, region,
    /// actor chips + search/filter/sort, studio
    /// search/filter. Candidate lists come from the page
    /// (DetailEditPayload) when 修改 is tapped.
    @State private var detailStudio = ""
    @State private var detailRegion = "asia"
    @State private var detailEditActors: [String] = []
    @State private var detailRemark = ""
    @State private var detailActorInput = ""
    @State private var detailActorRegionFilter = "all"
    @AppStorage("veActorSort") private var detailActorSort = "count"
    @State private var detailActorCandidates:
        [DetailEditActorCandidate] = []
    @State private var detailStudioCandidates:
        [DetailEditStudioCandidate] = []
    @State private var detailSelectedStudioName = ""
    @State private var detailSelectedStudioRegion = ""
    @State private var detailStudioSearch = ""
    @State private var detailStudioRegionFilter = "all"
    @State private var detailEditLoading = false
    @State private var detailEditMsg = ""
    @State private var detailCoverMsg = ""
    @State private var detailHasCover = false
    @State private var detailCoverBusy = false
    @State private var detailCoverDeleteArmed = false
    @State private var detailCoverPicking = false
    @State private var detailCoverPickerItem: PhotosPickerItem? = nil
    @State private var detailFramePicking = false
    @State private var detailFrameTime = 0.0
    @State private var detailFrameDuration = 0.0
    @State private var detailFrameImage: UIImage? = nil
    @State private var detailFrameMsg = ""
    @State private var detailFrameSeq = 0
    @State private var detailSaving = false
    @State private var detailError = ""
    @State private var detailSavedStudio: String? = nil
    @State private var detailSavedActors: [String]? = nil
    @State private var detailSavedRegion: String? = nil
    @State private var detailCoverImage: UIImage? = nil
    /// Build 70 pause-frame face capture (Scott
    /// 2026-12-25): paused top-right button grabs the
    /// current server frame, Vision detects face
    /// rectangles/crops only, then the user manually
    /// binds a crop to a new or existing actor. No
    /// identity recognition and no playback-pipeline
    /// changes; saving reuses /api/video/edit +
    /// /api/photo + userdata photoOverrides.
    @State private var showFaceCapture = false
    @State private var faceFrameCandidates:
        [FaceFrameCandidate] = []
    @State private var faceCandidates:
        [FaceActorCandidate] = []
    @State private var faceCurrentActors: [String] = []
    @State private var faceLoading = false
    @State private var faceSaving = false
    @State private var faceMessage = ""
    @State private var faceCaptureSeq = 0
    /// Build 57 detail-page tags: local copy of userdata
    /// videoTags[rel] (seeded from PlaylistItem.tags), edited
    /// in place and saved back through /api/userdata.
    @State private var detailTagList: [String] = []
    @State private var detailTagRel: String? = nil
    @State private var detailTagInput = ""
    @State private var detailTagSaving = false
    /// False until the page's real videoTags[rel] has been
    /// read back: entries that carry no tags (downloads /
    /// resume) must not overwrite the server list with a
    /// locally-empty one, so add/remove stay disabled.
    @State private var detailTagsLoaded = false
    /// Video-tag candidate pool (page allVideoTags()),
    /// refreshed with the tag list / edit payload; the
    /// inline ＋标签 input offers it like the web pop menu.
    @State private var detailTagPool: [String] = []
    @FocusState private var detailTagInputFocused: Bool
    @State private var seekFeedbackForward = true
    @State private var seekFeedbackTotal = 0
    @State private var seekFeedbackTarget: Double = 0
    @State private var seekFeedbackSeq = 0
    @State private var seekFeedbackLastAt: Date? = nil
    private var aspectModeLabel: String {
        let labels = ["适应画面", "填满画面", "拉伸填满", "双指缩放"]
        return labels[min(max(aspectMode, 0), 3)]
    }
    /// 画面适配图标随模式变（顶栏槽位与更多选单轮换
    /// 入口共用同一份，Scott 2026-12-24 16:13 轮换）。
    private var aspectSymbol: String {
        aspectMode == 1
            ? "arrow.up.left.and.arrow.down.right.circle"
            : aspectMode == 2
            ? "arrow.left.and.right.circle"
            : aspectMode == 3
            ? "arrow.up.left.and.arrow.down.right.magnifyingglass"
            : "arrow.down.right.and.arrow.up.left.circle"
    }
    private var forcedAspectRatio: CGFloat? {
        switch aspectRatio {
        case "4:3": return 4.0 / 3.0
        case "5:4": return 5.0 / 4.0
        case "16:9": return 16.0 / 9.0
        case "16:10": return 16.0 / 10.0
        case "18:9": return 2.0
        case "21:9": return 21.0 / 9.0
        case "2.35:1": return 2.35
        default: return nil
        }
    }
    /// 预生成字幕 is manual only: generated solely when the user
    /// taps 生成字幕. Normal playback always uses Apple streaming
    /// realtime subtitles; nothing auto-generates on open.
    @State private var pregenCues: [PregenCue] = []
    /// Background generation (build 17): owned by PregenManager,
    /// survives leaving this player / watching another video.
    @ObservedObject private var pregenManager = PregenManager.shared
    private var pregenGenerating: Bool { pregenManager.generating }
    private var pregenProgress: Double { pregenManager.progress }
    private var pregenPhase: String { pregenManager.phase }
    @State private var pregenTrackModel = ""
    /// Bumped when a generated/local track lands so the overlay
    /// re-evaluates immediately, without waiting for a scrub.
    @State private var pregenTrackRevision = 0
    /// VLC-only formats (WMV/TS/...): AVPlayer has no audio to
    /// tap, so subtitles come from background pregeneration
    /// (VLC extracts the audio, Whisper transcribes) while VLC
    /// keeps playing. Attempted once per video+language per
    /// session so a failure/cancel cannot restart-loop; the
    /// manual 生成字幕 button always remains available.
    @State private var vlcAutoPregenAttempted: Set<String> = []
    @State private var showDeleteSubtitleConfirm = false
    @State private var waitingForSubtitles = false
    @State private var waitGeneration = 0
    /// Seek -> first translated subtitle recovery timing.
    @State private var seekSubtitleStartAt: Date? = nil
    @State private var seekSubtitleTarget: Double = 0
    /// Build 28: drag point = subtitle start baseline. For a
    /// short window after a seek the display clock is estimated
    /// as target + elapsed wall time, so the first post-seek
    /// subtitles show directly instead of sitting in the
    /// future-subtitle hold while VLC's clock catches up.
    @State private var seekBaselineAt: Date? = nil
    /// Build 97: bounded first-cue window after playback
    /// open / seek / restart. The first long sentence may
    /// only produce a short final before its provisional
    /// continuation; that continuation must not be treated
    /// as stale merely because the short final landed first.
    @State private var seekFirstCueStartedAt: Date? = nil
    @State private var seekFirstCueShown = false
    @State private var seekFirstCueTarget: Double = 0
    @State private var lastProvisionalGateLogKey = ""
    @State private var lastDisplayGateLogKey = ""
    @State private var provisionalGateRetryTask: Task<Void, Never>? = nil
    @State private var waitHint = ""
    /// Build 40 (user asked), build 42 reason-aware: when
    /// generation pauses (player open / realtime
    /// subtitles), say so once in the subtitle bar,
    /// briefly, above the subtitle box so it never covers
    /// a line for long. Shown once per pause episode;
    /// re-armed when generation resumes.
    @State private var pregenPauseHint = false
    @State private var pregenPauseHintShown = false
    @State private var pregenPauseHintSeq = 0
    @State private var translationReadyLangs: Set<String> = []
    @Environment(\.scenePhase) private var scenePhase
    @State private var manualOff = false
    @State private var manualLang: String? = nil   // nil = 自动辨识
    /// Build 34: non-server language locked by the audio probe (or by
    /// an existing local pregen track). nil while probing /
    /// not SMB. Manual pick always wins over this.
    @State private var probeLockedLang: String? = nil
    @State private var showSubtitleMenu = false
    /// Subtitle panel page: 0 选项主页 / 1 AI 字幕 /
    /// 2 字幕设定，同浮动毛玻璃面板内切换。
    @State private var subtitlePanelPage = 0
    // 字幕设定 style (dd panel, Scott 2026-12-24), all
    // persisted, presentation-layer only.
    @AppStorage("subtitleSizeMode") private var subtitleSizeMode = 1
    @AppStorage("subtitleCustomSize") private var subtitleCustomSize = 20.0
    @AppStorage("subtitleBackground") private var subtitleBackground = true
    @AppStorage("subtitleBold") private var subtitleBold = true
    @AppStorage("subtitleOpacity") private var subtitleOpacity = 1.0
    @AppStorage("subtitlePreset") private var subtitlePreset = 2
    @AppStorage("subtitleOutlineSize") private var subtitleOutlineSize = 2.0
    @AppStorage("subtitleOutlineColor") private var subtitleOutlineColor = "black"
    @AppStorage("subtitleShadowSize") private var subtitleShadowSize = 2.0
    @AppStorage("subtitleShadowColor") private var subtitleShadowColor = "black"
    @AppStorage("subtitleShadowOffset") private var subtitleShadowOffset = 1.0
    @AppStorage("subtitleTextColor") private var subtitleTextColor = "white"
    @AppStorage("subtitleCustomColorHex") private var subtitleCustomColorHex = "FFFFFF"
    @AppStorage("subtitleFontDesign") private var subtitleFontDesign = "default"
    @AppStorage("subtitleVerticalOffset") private var subtitleVerticalOffset = 0.0
    @AppStorage("subtitleDelay") private var subtitleDelay = 0.0
    @State private var delayedLiveTranslated = ""
    @State private var delayedLiveOriginal = ""
    @State private var subtitleDelaySeq = 0
    /// Bottom-bar 字幕/选集 button frames (global): their
    /// panels float narrowed above the finger, right edge
    /// at the screen edge (Scott 2026-12-24 13:14/13:17
    /// 「缩窄靠右边 选项浮现在手指下/手指范围内」).
    @State private var subtitleButtonFrame: CGRect = .zero
    @State private var showTargetOptions = false
    /// 选项弹出统一浮动毛玻璃面板（Scott 2026-12-24
    /// 13:59「那都不用原生 保持风格一致」，撤销系统
    /// 原生 Menu）：…/画面适配/顶栏长按替换从顶栏按钮
    /// 下方浮出，选集/倍速从底栏按钮上方浮出，缩窄、
    /// 手指范围、按内容自适应高度。同一时间只开一个。
    private enum PlayerOptionPanel {
        case more, aspect, topSlot, episodes, speed, quality
    }
    @State private var optionPanel: PlayerOptionPanel? = nil
    @State private var moreButtonFrame: CGRect = .zero
    @State private var topSlotFrame: CGRect = .zero
    @State private var episodesButtonFrame: CGRect = .zero
    @State private var speedButtonFrame: CGRect = .zero
    @State private var showAspectRatioOptions = false
    @State private var showFontOptions = false
    @State private var showReportIssueOptions = false
    /// Any floating panel / modal choice currently open.
    /// The root vertical-swipe episode switch must stay
    /// inert while one is up, so scrolling a panel list
    /// (e.g. AI 字幕 language choices) never switches
    /// video underneath it (Scott 2026-12-25).
    private var anyPlayerPanelOpen: Bool {
        showSubtitleMenu
            || optionPanel != nil
            || showReport
            || showVideoDetail
            || showFaceCapture
            || pregenManager.modelChoiceHost == .player
            || showDeleteSubtitleConfirm
            || detailCoverPicking
    }
    /// 长按顶栏按钮开替换面板后，松手那一下不触发按钮
    /// 本身的点按动作（长按先于松手触发，置抑制窗口）。
    @State private var suppressTopSlotTapUntil = Date.distantPast
    @State private var translateGeneration = 0
    @Environment(\.dismiss) var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// HIG chrome metrics, single source for the player overlay.
    /// Bottom offsets are measured above the bottom safe-area
    /// inset (added back at each use site, overlays ignore the
    /// bottom safe area), so landscape never presses the Home
    /// indicator and positions match the pre-HIG layout.
    private enum PlayerChrome {
        static let minTouchTarget: CGFloat = 44
        static let topPadding: CGFloat = 8
        static let controlsBottomPadding: CGFloat = 10
        /// Subtitle box bottom with controls hidden.
        static let subtitleBottom: CGFloat = 40
        /// Subtitle box bottom with controls shown: bottom bar
        /// (time row + slider + 52pt dd button row + padding)
        /// plus a gap.
        static let subtitleAboveControls: CGFloat = 150
        /// Landscape (build 66, Scott 2026-12-24 22:40
        /// 「是控件应该下移 字幕位于画面下方合理位置」):
        /// do NOT raise the subtitle -- compact the bottom
        /// chrome and anchor it to the screen bottom
        /// (44pt row, 4pt spacing, 12pt scrim, 6pt bottom
        /// padding; time row top ~122pt from the bottom),
        /// and keep the subtitle low in the picture, just
        /// clear of the time row. Absolute from the screen
        /// bottom (no safe-area inset added: the compact
        /// chrome already sits inside it, Home indicator
        /// overlays the empty centre of the button row).
        /// Hidden controls fall back to subtitleBottom.
        static let subtitleAboveControlsLandscape: CGFloat = 128
        static let controlsBottomPaddingLandscape: CGFloat = 6
        static let bottomRowHeightLandscape: CGFloat = 44
        /// Pause hint sits this far above the subtitle box.
        static let hintAboveSubtitle: CGFloat = 76
        static let errorBottom: CGFloat = 140
        /// Scrim/capsule opacity over arbitrary video frames.
        static let overlayOpacity: Double = 0.75
    }
    /// Chrome show/hide + sheet-internal expansion animation,
    /// suppressed under Reduce Motion.
    private var chromeAnimation: Animation? { reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.9) } // build 62: panel pop at system-menu speed (Scott 15:49)
    /// Info-card shrink-into-badge animation (Scott
    /// 2026-12-24), suppressed under Reduce Motion.
    private var infoToastShrinkAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.45)
    }
    /// Offset that carries the info card's centre onto
    /// the resolution badge's centre during the shrink.
    private var infoToastShrinkOffset: CGSize {
        guard infoBadgeFrame != .zero, infoToastFrame != .zero
        else { return CGSize(width: -120, height: -40) }
        return CGSize(width: infoBadgeFrame.midX - infoToastFrame.midX,
                      height: infoBadgeFrame.midY - infoToastFrame.midY)
    }
    /// Gold label （金标）: every 4K-and-above video, HDR
    /// or SDR, any codec/source (Scott 2026-12-24
    /// 「4k 以上不管什么 都给4k金标」); below 4K --
    /// including a lone sub-4K HDR -- stays plain white.
    /// The label already encodes the both-dimensions
    /// 4K test (ResolutionLabel), so dynamic range is
    /// deliberately not consulted here.
    private var infoToastIsGoldResolution: Bool {
        // Gold only for original-quality playback (Scott
        // 2026-12-25 「不是原画就不要显示金标」): a
        // transcode tier shows its own plain badge instead.
        !transcodeActive
            && ResolutionLabel.isGold(infoToastLabel)
    }
    /// Badge text actually shown: original = source
    /// resolution (+ dynamic range); transcode tier =
    /// current tier label (e.g. 720p), plain, no HDR.
    private var infoBadgeText: String {
        if transcodeActive { return qualityLabel }
        return infoToastDynamicRange.isEmpty
            ? infoToastLabel
            : "\(infoToastLabel) \(infoToastDynamicRange)"
    }
    private var infoGoldGradient: LinearGradient {
        LinearGradient(
            colors: [Color(red: 0.72, green: 0.48, blue: 0.08),
                     Color(red: 1, green: 0.84, blue: 0.35),
                     Color(red: 1, green: 0.96, blue: 0.72),
                     Color(red: 1, green: 0.78, blue: 0.22)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    private func tapHaptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    /// Right-edge rotate (dd layout, kept Scott 2026-12-24):
    /// toggles only the playback interface between portrait
    /// and landscape via OrientationManager.playerOverride;
    /// leaving playback clears the override and restores the
    /// 设置 › 外观 界面方向 (see close()/onDisappear).
    private func rotate() {
        tapHaptic()
        let scene = UIApplication.shared.connectedScenes
            .first(where: { $0 is UIWindowScene }) as? UIWindowScene
        let isLandscape = scene?.interfaceOrientation.isLandscape
            ?? (OrientationManager.playerOverride == .landscape)
        OrientationManager.setPlayerOverride(
            isLandscape ? .portrait : .landscape)
        announce(isLandscape ? "已切换竖屏" : "已切换横屏")
    }
    private func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
    @StateObject private var controller = LiveTranslateController()
    @StateObject private var vlcEngine = VLCEngine()
    /// Build 43: guard-corrected clock (see
    /// CorrectedPlaybackClock), fed by vlcEngine.onClock.
    @State private var correctedClock = CorrectedPlaybackClock()
    @State private var player: AVPlayer?
    @State private var timeObserver: Any?
    #if canImport(Translation)
    @State private var translationConfig: TranslationSession.Configuration?
    #endif
    @State private var lastSent = ""
    /// Exact text/revision/finality handed to the translation
    /// session; the task translates this (not whatever `original`
    /// has since become) and stale results are discarded.
    @State private var pendingTranslationText = ""
    @State private var pendingTranslationRevision = -1
    @State private var pendingTranslationFinal = false
    @State private var modelStatuses: [String: AIModelStatus] = [:]
    @State private var downloadingLangs: Set<String> = []
    @State private var prepareTranslationLang: String? = nil
    @State private var translateDebounce: Task<Void, Never>?
    @State private var translateSeq = 0
    /// Translation scheduling only (Apple recognition pipeline is
    /// the v4.5 baseline, unchanged): repeated phrases hit this
    /// cache instead of re-running the session; provisional sends
    /// are throttled harder so complete sentences get priority.
    @State private var translationCache: [String: String] = [:]
    @State private var lastProvisionalSentText = ""
    /// Build 112: first-after-seek translation failures
    /// this seek (original-fallback + bounded retry).
    /// Build 115: count is per retained failed cue (reset
    /// on success / clear / unrelated failure), retry is
    /// scheduled with the cue retained -- never dropped
    /// silently, never shown as original.
    @State private var firstCueTranslationFailures = 0
    @State private var translationRetryTask: Task<Void, Never>?
    @State private var retainedTranslationRetryText = ""
    /// Seq currently inside session.translate (snapshot
    /// taken). Sends defer behind it instead of
    /// invalidating the session and cancelling a final.
    @State private var translationInFlightSeq = 0
    @State private var pendingTranslationControllerGen = 0
    @State private var lastProvisionalSentAt = Date.distantPast
    @State private var provisionalScheduled = false
    @State private var pendingTranslationSentAt = Date.distantPast
    /// Build 31 sentence-start display scheduling: a translated
    /// sentence recognised early waits here until the VLC clock
    /// reaches its sentence start (minus 0.25s). Superseded by
    /// any newer sentence / seek / clear.
    @State private var pendingDisplayTask: Task<Void, Never>?
    @State private var pendingDisplaySeq = 0
    /// Build 33 display scheduling (build 32 log root fix):
    /// build 32 queued EVERY provisional update of a sentence
    /// behind the previous update's minimum display time --
    /// same estimatedStart, sentenceEnd growing, displayVlc
    /// stepping +1.0s per update (46.5 segment: 47/48/49/50/
    /// 52/53), lagSec median ~2.0, max 5.8, 1 expired drop.
    /// Now: (1) a provisional / same-sentence update replaces
    /// the on-screen cue IN PLACE, never queues; at most one
    /// pending provisional slot exists, overwritten by newer
    /// provisionals. The queue holds only distinct final
    /// sentences. (2) A cue already behind (clock past
    /// start+0.5) waives the minimum display time, shows
    /// immediately and can be replaced at once; backlog of
    /// behind cues drops expired intermediates, showing only
    /// the latest. (3) A not-behind cue keeps its minimum
    /// reading time so short sentences are not skipped
    /// (build 31 showed 11 of 23).
    struct DisplayCue {
        var text: String; var source: String
        var start: Double; var end: Double
        var rawStart: Double; var offset: Double
        var gen: Int; var final: Bool
        var seq: Int = 0
        /// Build 102: future-gate hold captured at cue
        /// creation (non-CJK start+0.25, CJK start-0.1) so
        /// a language switch mid-queue cannot re-gate a cue
        /// under the wrong language.
        var gateHold: Double = -0.1
        /// Build 115: first cue after seek/restart, its
        /// start reanchored to the landing clock when
        /// pacing fed speech seconds ahead of a stalled
        /// picture. Same-sentence updates of it ignore
        /// the 1.6s start-distance identity check (their
        /// raw estimatedStart is the unclamped future
        /// stamp) so the final replaces it in place.
        var firstCue: Bool = false
    }
    @State private var displayQueue: [DisplayCue] = []
    @State private var displayedCue: DisplayCue? = nil
    @State private var pendingProvisional: DisplayCue? = nil
    /// Build 103: scrub display generation. Bumped at
    /// scrub begin/end (when isolation actually runs);
    /// deferred/in-flight translations captured under an
    /// older generation are dropped, so an old-position
    /// cue can never land after the drag. Queued/displayed
    /// cues are cleared outright by
    /// clearSubtitleDisplayState -- build 102 cleared only
    /// the controller + deferred list, leaving displayQueue
    /// / displayedCue / pendingProvisional to resurface.
    @State private var subtitleDisplayGeneration = 0
    /// Build 103 subtitle-health window: aggregated every
    /// 20 aligned cues or 60s (whichever first), grouped
    /// by source/quality/lang, so real-playback logs can
    /// attribute a late-2s complaint without per-cue spam.
    /// No text/filename/rel ever enters the summary.
    @State private var healthKey = ""
    @State private var healthWindowStart = Date()
    @State private var healthLags: [Double] = []
    @State private var healthDropped = 0
    @State private var healthQueueBuckets = [0, 0, 0, 0]
    @State private var healthQueueMax = 0
    @State private var healthFallbackBase = 0
    @State private var healthHTTPErrorBase = 0
    @State private var displayShownAt = Date.distantPast
    /// Build 113: wall time of the last cue actually put
    /// on screen (in-place updates count); logged as
    /// lastCueAgeSec so a stuck subtitle is attributable.
    @State private var lastCueShownAt = Date.distantPast
    /// Build 115 clock-jump reanchor: last onClock tick
    /// value/wall time. A non-seek raw jump >3s beyond
    /// wall-clock expectation (build114 log raw 40.1->56.9
    /// while subtitle audio stayed at 35.3, lag 15.9-17s)
    /// reanchors subtitle audio+recognizer immediately.
    @State private var lastClockTickValue: Double? = nil
    @State private var lastClockTickAt = Date.distantPast
    @State private var lastClockJumpAt = Date.distantPast
    @State private var abandonedTranslationSeq = 0
    @State private var lastStuckLogAt = Date.distantPast
    @State private var displayMinSec: Double = 0
    @State private var pendingTranslationStart: Double = -1
    @State private var pendingTranslationEnd: Double = -1
    @State private var pendingTranslationRawStart: Double = -1
    /// Build 101 translation dispatch queue. The session
    /// task snapshots ONE pending slot; a provisional send
    /// overwriting an unconsumed final (or a second final
    /// overwriting the first) silently lost that final --
    /// a steady final-coverage loss. Sends now carry a
    /// sequence; an unconsumed final is never overwritten:
    /// later provisionals/finals queue behind it (finals
    /// FIFO, at most one deferred provisional) and drain
    /// as each translation lands. The sequence also lets
    /// presentTranslated tell a provisional sent BEFORE
    /// the shown final (superseded) from a genuine
    /// provisional extension sent after it.
    struct DeferredTranslation {
        var text: String; var final: Bool
        var start: Double; var end: Double
        var rawStart: Double; var seq: Int
        /// Build 102: first-after-seek provisional gets
        /// translation priority -- never overwritten in the
        /// pending slot, never dropped as superseded in
        /// the deferred drain before it has displayed.
        var firstCue: Bool = false
        /// Build 103: scrub display generation at send time.
        var displayGen: Int = 0
        /// Build 115: recognizer generation at send time.
        /// A deferred cue whose displayGen is still current
        /// survives an auto-recover generation bump (same
        /// position); a stale displayGen never dispatches.
        var gen: Int = 0
    }
    @State private var pendingTranslationFirstCue = false
    @State private var pendingTranslationDisplayGen = 0
    @State private var translationSendSeq = 0
    @State private var pendingTranslationSeq = 0
    @State private var consumedTranslationSeq = 0
    @State private var deferredTranslations: [DeferredTranslation] = []
    /// Future-subtitle hold (v1.0.8): a translation whose audio
    /// ends >1.5s ahead of the picture clock is stashed here and
    /// shown when the picture catches up, never early. Pacing
    /// should make this rare; it is the display-side backstop.
    /// Language the current translationConfig/session was built for;
    /// same-language swipes reuse the warm session instead of
    /// recreating it (a cold session delays the first translation).
    @State private var translationLang: String? = nil
    /// Languages whose translation session was already prewarmed.
    @State private var warmedTranslationLangs: Set<String> = []
    @State private var warmTranslationLang: String? = nil

    private var items: [PlaylistItem] {
        let base = playlist.isEmpty
            ? [PlaylistItem(url: url, title: url.lastPathComponent)]
            : playlist
        guard !photoResolvedURLs.isEmpty else { return base }
        return base.map { it in
            guard let id = it.photoAssetID,
                  let resolved = photoResolvedURLs[id],
                  it.url.scheme == "yuanku-photo"
            else { return it }
            var copy = it
            copy.url = resolved
            return copy
        }
    }
    /// Album item whose real file URL is not known
    /// yet; never hand its placeholder to VLC,
    /// FFmpeg, precache or resolution probes.
    private func isPhotoPlaceholder(
        _ it: PlaylistItem) -> Bool {
        it.photoAssetID != nil
            && it.url.scheme == "yuanku-photo"
    }
    private var item: PlaylistItem { items[min(max(index, 0), items.count - 1)] }
    private func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "00:00" }
        let t = Int(s); return t >= 3600 ? String(format: "%d:%02d:%02d", t/3600, (t%3600)/60, t%60)
                                          : String(format: "%02d:%02d", t/60, t%60)
    }

    /// Formats AVPlayer cannot open at all (no tracks, tap attach
    /// fails, clock never advances): VLC must play these alone,
    /// whatever engine the user picked, or they simply don't play
    /// (user 2026-12-21 .ts 完全无法播放).
    private var avUnsupportedFormat: Bool {
        ["ts", "m2ts", "mts", "mkv", "wmv", "avi", "flv", "webm",
         "rm", "rmvb", "mpg", "mpeg", "vob", "asf", "divx"]
            .contains(item.url.pathExtension.lowercased())
    }
    private var useVLC: Bool {
        // v1.0.5: VLC is the ONLY playback engine (like ddPlayer);
        // the system-player option is gone. Source library (http),
        // SMB (smb:// via SMBStreaming.vlcURL) and local files all
        // play through VLC single-engine. AVPlayer remains only as
        // an internal fallback if VLC fails to open a file.
        !vlcFallbackToAV
    }
    /// URL handed to VLC: SMB items carry a yuanku-smb://
    /// placeholder, translated to a real smb:// URL here.
    private func vlcURL(for it: PlaylistItem) -> URL {
        if let url = SMBStreaming.vlcURL(for: it) { return url }
        if it.smbServerID != nil {
            AppLog.write("player", "smb vlc url FAILED, placeholder would error name=\(it.title)")
        }
        return it.url
    }
    /// VLC single-engine (v1.0.4): VLC alone decodes picture,
    /// sound AND the PCM fed to the recognizer (sout duplicate);
    /// AVPlayer is not played/streamed at all in VLC mode, so
    /// there is no second clock to align and no dual-stream
    /// contention. UI clock comes from VLC. vlcOnly now only
    /// marks formats AVPlayer could not open as a fallback.
    private var vlcOnly: Bool { useVLC && avUnsupportedFormat }

    // MARK: - Build 75 码率选择 (原画/1080/720/480/360)
    /// Server items only (rel + http): SMB/local have no
    /// transcode endpoint and always play original.
    private func isServerItem(_ it: PlaylistItem) -> Bool {
        it.rel != nil
            && ["http", "https"].contains(
                it.url.scheme?.lowercased() ?? "")
    }
    private func label(forQuality quality: String) -> String {
        switch quality {
        case "1080": return "1080p"
        case "720": return "720p"
        case "480": return "480p"
        case "360": return "360p"
        default: return "原画"
        }
    }
    private var qualityLabel: String {
        label(forQuality: effectiveQuality)
    }
    /// 更多选单码率副标题: locked shows the pinned tier,
    /// 自动 shows the tier it currently resolves to.
    private var qualityMenuSubtitle: String {
        if qualityLocked { return "\(qualityLabel) · 已锁定" }
        if playerQuality == "auto" {
            return "自动 · \(qualityLabel)"
        }
        return qualityLabel
    }
    /// Strict query-value encoding for rel: URLComponents
    /// .queryItems leaves '&' (and '+', '#') unencoded, so a
    /// filename containing '&' truncated rel server-side and
    /// transcode 404ed (build 75 log 2026-12-25 13:41).
    /// Encode everything except unreserved + '/' path sep.
    private func encodedRelQuery(_ rel: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        return rel.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? rel
    }
    private var transcodeActive: Bool {
        effectiveQuality != "original" && isServerItem(item)
    }
    /// Build 81/83: subtitle-audio stream template for
    /// server playback at EVERY tier, original included
    /// (Scott 2026-12-25: remote original AVI took ~46s
    /// to first PCM and pacing lagged picture ~35s, lag
    /// 10.2/8.8s). Server extracts 32kbps mono AAC
    /// starting at __STARTSEC__ (protocol 0.3 /api/audio);
    /// the engine substitutes the seek target and restarts
    /// the stream on seek/quality switch. Original-file
    /// FFmpeg is fallback only if the stream fails.
    /// SMB / local / album keep the build-33 original-file
    /// pipeline untouched (no rel -> nil template).
    private func audioStreamTemplate(for it: PlaylistItem,
                                     quality: String) -> String? {
        guard isServerItem(it),
              let rel = it.rel,
              var comp = URLComponents(
                url: it.url, resolvingAgainstBaseURL: false)
        else { return nil }
        comp.path = "/api/audio"
        comp.percentEncodedQuery =
            "rel=\(encodedRelQuery(rel))&startSec=__STARTSEC__"
        return comp.string
    }
    /// Picture URL for a quality at a start position.
    /// Original = the file itself; tiers = server HLS
    /// transcode (protocol 0.5, VOD playlist + on-demand
    /// segments; seek is a segment request, no restart).
    private func pictureURL(for it: PlaylistItem,
                            quality: String,
                            startSec: Double) -> URL {
        // Scott 2026-12-26: server 原画 goes through the
        // loopback Range proxy (4 parallel prefetch lanes)
        // -- one VLC connection at 455ms RTT stalls far
        // below the 11.5Mbps parallel-aggregate nettest.
        // Subtitle server-audio template is unchanged;
        // SMB/local/album originals stay direct.
        if quality == "original", isServerItem(it),
           let rel = it.rel {
            var fnv: UInt64 = 1469598103934665603
            for b in "\(rel)|original".utf8 {
                fnv = (fnv ^ UInt64(b)) &* 1099511628211
            }
            if let local = OriginalRangeProxy.shared.prepare(
                remote: it.url,
                cacheKey: String(format: "%016x", fnv)) {
                AppLog.write("player",
                    "original via origproxy \(local.lastPathComponent)")
                return local
            }
            // Force-proxy: never silent direct original
            // (build 89 stall source). Proxy down -> 480p
            // HLS picture at same anchor, subtitles unchanged.
            AppLog.write("player",
                "original proxy unavailable -> 480p HLS (no direct)")
            return pictureURL(for: it, quality: "480",
                              startSec: startSec)
        }
        guard quality != "original", isServerItem(it),
              let rel = it.rel,
              var comp = URLComponents(
                url: it.url, resolvingAgainstBaseURL: false)
        else { return vlcURL(for: it) }
        comp.path = "/api/hls/index.m3u8"
        comp.percentEncodedQuery =
            "rel=\(encodedRelQuery(rel))"
            + "&quality=\(quality)"
            + "&startSec=\(String(format: "%.1f", max(startSec, 0)))"
        guard let remote = comp.url else {
            return vlcURL(for: it)
        }
        // Build 78: hand VLC the loopback prefetch proxy
        // (parallel segment lanes); direct URL if the
        // proxy listener is not up yet.
        var segComp = comp
        segComp.path = "/api/hls/seg"
        segComp.percentEncodedQuery =
            "rel=\(encodedRelQuery(rel))&quality=\(quality)"
        var fnv: UInt64 = 1469598103934665603
        for b in "\(rel)|\(quality)".utf8 {
            fnv = (fnv ^ UInt64(b)) &* 1099511628211
        }
        if let local = HLSPrefetchProxy.shared.prepare(
            remotePlaylist: remote, segBase: segComp,
            cacheKey: String(format: "%016x", fnv),
            startSec: startSec) {
            return local
        }
        // Never silent: direct HLS is last-resort picture
        // only after prepare waited for listener readiness.
        AppLog.write("player",
            "hls proxy unavailable -> direct playlist quality=\(quality) (logged fallback)")
        return remote
    }
    private func mediaKind(for url: URL?) -> String {
        guard let url else { return "none" }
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
    private func noteExpectedPictureURL(_ url: URL,
                                        reason: String) {
        expectedPictureURL = url
        infoBadgeGeneration += 1
        infoBadgeBlockedLogKey = ""
        AppLog.write("player",
            "info badge pending generation=\(infoBadgeGeneration) kind=\(mediaKind(for: url)) label=\(infoToastLabel.isEmpty ? "none" : infoToastLabel) videoSize=\(Int(videoPixelSize.width))x\(Int(videoPixelSize.height)) reason=\(reason)")
    }
    /// Build 113: picture reload (quality switch / manual
    /// PiP vout rebuild) restarts subtitle audio at
    /// `current`; recognition must restart anchored there
    /// too or re-fed speech is stamped seconds late and
    /// the previous cue sticks. Shown Chinese is preserved
    /// until the first new Chinese cue lands.
    private func restartSubtitlesAnchored(reason: String,
                                          quality: String = "",
                                          preserveChinese: Bool = true) {
        guard controller.enabled, pregenCues.isEmpty,
              !manualOff else { return }
        let savedTranslated = preserveChinese
            ? controller.translated : ""
        let savedCue = preserveChinese ? displayedCue : nil
        let savedShownAt = displayShownAt
        seekFirstCueStartedAt = Date()
        seekFirstCueShown = false
        seekFirstCueTarget = current
        seekSubtitleTarget = current
        seekBaselineAt = Date()
        translateSeq += 1; translateDebounce?.cancel()
        clearSubtitleDisplayState(reason: reason)
        AppLog.write("subtitle",
            "\(reason) subtitle restart quality=\(quality) anchor=\(String(format: "%.1f", current)) lastCueAgeSec=\(String(format: "%.1f", Date().timeIntervalSince(lastCueShownAt))) preservedChinese=\(preserveChinese && !savedTranslated.isEmpty)")
        applyTranslation(force: true, seekRestart: true)
        if !savedTranslated.isEmpty {
            controller.translated = savedTranslated
            displayedCue = savedCue
            displayShownAt = savedShownAt
        }
    }
    /// Manual PiP tap (both entries): auto switch /
    /// manualClose never block it. VLC vout rebuild also
    /// restarts subtitle audio, so re-anchor recognition.
    private func manualPiPToggle() {
        if useVLC {
            if vlcEngine.togglePiP() {
                restartSubtitlesAnchored(reason: "manual-pip-rebuild")
            }
        } else {
            PiPManager.shared.toggle()
        }
    }
    /// Reload the picture stream for a resolved tier at the
    /// current position (transcode restart / back to file);
    /// subtitle pipeline keeps reading the original file.
    private func reloadPictureQuality(_ quality: String,
                                      playing playingOverride: Bool? = nil) {
        guard useVLC, isServerItem(item) else { return }
        let playing = playingOverride ?? vlcEngine.userWantsPlaying
        vlcEngine.qualityHint = quality
        let picURL = pictureURL(for: item, quality: quality,
                                startSec: current)
        noteExpectedPictureURL(picURL,
                               reason: "quality-\(quality)")
        vlcEngine.reloadPicture(
            url: picURL,
            startTime: current, playing: playing,
            audioStreamTemplate: audioStreamTemplate(
                for: item, quality: quality))
        // Build 113 (self-test tail stuck): reloadPicture
        // restarts subtitle audio at `current` and resets
        // pacing, but the recognizer kept its old timeline
        // (already fed ~8s ahead). Re-fed speech was stamped
        // ~3.5s late, the future gate held cue-steady-13
        // until 56.2 and the previous cue stuck for 6.9s.
        // Restart recognition anchored at the switch point
        // exactly like a seek, preserving the Chinese cue
        // on screen until the first new Chinese cue lands.
        restartSubtitlesAnchored(reason: "quality-reload",
                                 quality: quality)
        if quality != "original" {
            fetchTranscodeDuration()
        }
    }
    /// Bandwidth-supported tier (same thresholds as
    /// RemoteAdaptive.suggestedQualityKey); 480p floor
    /// for seek preview when nothing measured.
    private var bandwidthSupportedQuality: String {
        if let suggested = RemoteAdaptive.shared
            .suggestedQualityKey { return suggested }
        return Self.qualityTiers.contains(recommendedQuality)
            ? recommendedQuality : "480"
    }
    /// For 原画, anything measured below the 25Mbps
    /// original threshold is a remote/constrained link,
    /// including a 9.7Mbps chain that is fine for 1080p.
    private var isRemoteLink: Bool {
        let liveMbps = RemoteAdaptive.shared.abrSnapshot.mbps
        return RemoteAdaptive.shared.currentTier == .firstFrame
            || (liveMbps > 0 && liveMbps < 25)
            || (storedNetTestDownloadMbps > 0
                && storedNetTestDownloadMbps < 25)
    }
    /// Enter 480p seek preview, remembering the tier to
    /// upgrade back toward. Auto mode uses abrQuality so
    /// the ABR tick owns the upgrade; manual/locked uses
    /// the preview override + scheduled upgrade.
    /// Seek-recovery picture tier: 480p ceiling, but never
    /// above what the live link supports (360p on the
    /// 1.55Mbps chain). Latched until ABR/upgrade checks
    /// prove a higher tier, instead of stay480 loops.
    private var seekRecoveryQuality: String {
        let supported = bandwidthSupportedQuality
        let tiers = Self.qualityTiers
        guard let supIdx = tiers.firstIndex(of: supported),
              let capIdx = tiers.firstIndex(of: "480")
        else { return "480" }
        return tiers[max(supIdx, capIdx)]
    }
    private func enterSeek480Preview(prior: String) {
        if isManualQuality {
            AppLog.write("player", "manual quality sticky reason=seek-preview tier=\(playerQuality)")
            return
        }
        if seekPreviewQuality == nil,
           seekPreviewRestoreQuality == nil {
            seekPreviewRestoreQuality = prior
        }
        let target = seekRecoveryQuality
        if playerQuality == "auto", !qualityLocked {
            abrQuality = target
            abrLastSwitch = Date()
        } else {
            seekPreviewQuality = target
        }
    }
    /// Apply a stall downgrade without fighting the
    /// selection mode: 自动 moves abrQuality and 锁定
    /// uses the preview override. Manual is sticky and
    /// never enters preview/downgrade here.
    private func enterQualityPreview(target: String,
                                     prior: String) {
        if isManualQuality {
            AppLog.write("player", "manual quality sticky reason=quality-preview tier=\(playerQuality) target=\(target)")
            return
        }
        if seekPreviewQuality == nil,
           seekPreviewRestoreQuality == nil {
            seekPreviewRestoreQuality = prior
        }
        if playerQuality == "auto", !qualityLocked {
            abrQuality = target
            abrLastSwitch = Date()
        } else if qualityLocked {
            seekPreviewQuality = target
        }
    }
    private func scheduleSeekPreviewUpgrade(delay: Double = 10) {
        if isManualQuality {
            seekPreviewUpgradeWork?.cancel()
            seekPreviewUpgradeWork = nil
            seekPreviewQuality = nil
            seekPreviewRestoreQuality = nil
            AppLog.write("player", "manual quality sticky reason=preview-upgrade tier=\(playerQuality)")
            return
        }
        guard seekPreviewQuality != nil else { return }
        seekPreviewUpgradeWork?.cancel()
        let work = DispatchWorkItem { [self] in
            guard !isManualQuality,
                  seekPreviewQuality != nil,
                  useVLC, isServerItem(item) else { return }
            guard isPlaying, !pictureStalled else {
                scheduleSeekPreviewUpgrade(delay: 10)
                return
            }
            let tiers = Self.qualityTiers
            let preview = seekPreviewQuality ?? "480"
            let prior = seekPreviewRestoreQuality ?? "original"
            let supported = bandwidthSupportedQuality
            guard let priorIdx = tiers.firstIndex(of: prior),
                  let supIdx = tiers.firstIndex(of: supported),
                  let curIdx = tiers.firstIndex(of: preview)
            else { return }
            // Upgrade only as far as bandwidth supports,
            // never past the prior tier; below 25Mbps that
            // means stay at 1080p/480p and re-check, not
            // bounce back to frozen original.
            let targetIdx = max(priorIdx, supIdx)
            if targetIdx >= curIdx {
                AppLog.write("player", "seek preview stay\(preview) mbps=\(String(format: "%.2f", RemoteAdaptive.shared.abrSnapshot.mbps)) supported=\(supported) prior=\(prior)")
                scheduleSeekPreviewUpgrade(delay: 30)
                return
            }
            let target = tiers[targetIdx]
            seekPreviewQuality = nil
            seekPreviewRestoreQuality = nil
            seekPreviewUpgradeWork = nil
            AppLog.write("player", "seek preview upgrade \(preview) -> \(target) mbps=\(String(format: "%.2f", RemoteAdaptive.shared.abrSnapshot.mbps)) t=\(String(format: "%.1f", current))")
            announce("画面已恢复，码率：\(label(forQuality: target))")
            reloadPictureQuality(target)
        }
        seekPreviewUpgradeWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay, execute: work)
    }
    /// Original-tier remote drag: reload 480p HLS at the
    /// anchor first (picture + server audio restart at
    /// anchor, subtitle recovery not held by original
    /// buffering), upgrade after landing. Returns true
    /// when the seek was handled by the reload.
    private func beginOriginalRemoteSeek480(
        target: Double, playing: Bool) -> Bool {
        guard useVLC, isServerItem(item),
              effectiveQuality == "original",
              isRemoteLink else { return false }
        if isManualQuality {
            AppLog.write("player", "manual quality sticky reason=original-seek tier=\(playerQuality) anchor=\(String(format: "%.1f", target))")
            return false
        }
        let prior = effectiveQuality
        current = target
        enterSeek480Preview(prior: prior)
        vlcEngine.noteSeekRecovery480(anchor: target)
        AppLog.write("player", "original remote seek480 first anchor=\(String(format: "%.1f", target)) mbps=\(String(format: "%.2f", RemoteAdaptive.shared.abrSnapshot.mbps)) tier=\(RemoteAdaptive.shared.currentTier.key) playing=\(playing)")
        let targetQuality = seekRecoveryQuality
        announce("正在恢复画面 · \(targetQuality)p")
        reloadPictureQuality(targetQuality, playing: playing)
        return true
    }
    /// Switch selection mid-playback: "auto" or a manual
    /// tier. Picture reloads only when the RESOLVED tier
    /// changes (manual 480 -> 自动 resolving to 480 is a
    /// no-op for the stream).
    private func switchQuality(_ quality: String) {
        guard !qualityLocked else {
            announce("码率已锁定为\(qualityLabel)，在设置 › 网络测试关闭锁定")
            AppLog.write("player",
                "quality switch blocked: locked -> \(effectiveQuality)")
            return
        }
        guard quality != selectedQuality else {
            if quality == "auto" { maybeStartAutoNetTest() }
            closeOptionPanel(); return
        }
        let before = effectiveQuality
        seekPreviewUpgradeWork?.cancel()
        seekPreviewUpgradeWork = nil
        seekPreviewQuality = nil
        seekPreviewRestoreQuality = nil
        selectedQualityOverride = quality
        playerQuality = quality
        vlcEngine.qualityHint = quality
        if quality == "auto" { maybeStartAutoNetTest() }
        closeOptionPanel()
        announce(quality == "auto"
                 ? "码率：自动 · \(qualityLabel)"
                 : "码率：\(qualityLabel)")
        AppLog.write("player",
            "quality switch -> \(quality) effective=\(effectiveQuality) supported=\(bandwidthSupportedQuality) mbps=\(String(format: "%.2f", RemoteAdaptive.shared.abrSnapshot.mbps)) recommended=\(recommendedQuality) t=\(String(format: "%.1f", current))")
        selfTest?.record(SelfTestPlaybackEvent(
            kind: .qualitySwitch, current: current,
            detail: "quality=\(quality) effective=\(effectiveQuality) supported=\(bandwidthSupportedQuality) mbps=\(String(format: "%.2f", RemoteAdaptive.shared.abrSnapshot.mbps)) recommended=\(recommendedQuality) kind=\(mediaKind(for: expectedPictureURL))"))
        if effectiveQuality != before {
            reloadPictureQuality(effectiveQuality)
        }
        if isSelfTest {
            // Build 99: @AppStorage playerQuality may still
            // read stale in this call stack, so the snapshot
            // published right after a switch can carry the
            // old manual tier (build-98 auto judged 720).
            // Republish next runloop turn once it settles.
            DispatchQueue.main.async { [self] in
                publishSelfTestSnapshot()
            }
        }
    }
    /// 自动 with no speed-test recommendation yet: play at
    /// the adaptive/original tier now, measure in the
    /// background, then switch to the recommended tier at
    /// the current position. No-op when locked (lock wins),
    /// when a recommendation exists, or within cooldown.
    /// Build 78 ABR tick (10s): downgrade fast on stalls,
    /// upgrade slow with debounce. HLS reload at position.
    private func abrTick() {
        guard playerQuality == "auto", !qualityLocked,
              isServerItem(item), useVLC, isPlaying else { return }
        let snap = RemoteAdaptive.shared.abrSnapshot
        guard snap.mbps > 0,
              let target = RemoteAdaptive.shared.suggestedQualityKey
        else { return }
        let tiers = Self.qualityTiers
        guard let curIdx = tiers.firstIndex(of: effectiveQuality),
              let tgtIdx = tiers.firstIndex(of: target)
        else { return }
        let since = Date().timeIntervalSince(abrLastSwitch)
        func apply(_ q: String, _ why: String) {
            let before = effectiveQuality
            abrQuality = q; abrLastSwitch = Date()
            abrCandidate = nil; abrCandidateCount = 0
            AppLog.write("player",
                "abr \(why) \(before) -> \(q) mbps=\(String(format: "%.1f", snap.mbps)) stalls=\(snap.stallsPerMin) t=\(String(format: "%.1f", current))")
            announce("码率：自动 · \(qualityLabel)")
            reloadPictureQuality(q)
        }
        if snap.stallsPerMin >= 2, curIdx < tiers.count - 1,
           since > 20 {
            apply(tiers[curIdx + 1], "stall-downgrade"); return
        }
        if tgtIdx == curIdx {
            abrCandidate = nil; abrCandidateCount = 0; return
        }
        if abrCandidate == target { abrCandidateCount += 1 }
        else { abrCandidate = target; abrCandidateCount = 1 }
        if tgtIdx > curIdx {
            // Leaving 原画 below 25Mbps is immediate:
            // waiting two ABR ticks is exactly the stall
            // Scott saw at 9.7Mbps. Other downgrades keep
            // the 2-tick confirmation.
            if effectiveQuality == "original" {
                apply(target, "original-below-25mbps")
            } else if abrCandidateCount >= 2, since > 20 {
                apply(target, "throughput-downgrade")
            }
        } else {
            // Upgrade: 3 ticks + 60s dwell, one tier at a time.
            if abrCandidateCount >= 3, since > 60 {
                apply(tiers[curIdx - 1], "upgrade")
            }
        }
    }
    private func maybeStartAutoNetTest() {
        // Self-test: auto must resolve from the seeded /
        // stored recommendation only -- a background speed
        // test mid-run would move the goalposts.
        guard !isSelfTest else { return }
        guard playerQuality == "auto", !qualityLocked,
              !Self.qualityTiers.contains(recommendedQuality),
              isServerItem(item), useVLC,
              !autoNetTestRunner.running,
              Date().timeIntervalSince(autoNetTestLastStart) > 300,
              var comp = URLComponents(
                url: item.url, resolvingAgainstBaseURL: false)
        else { return }
        comp.path = "/"
        comp.query = nil
        guard let origin = comp.url else { return }
        autoNetTestLastStart = Date()
        let relKey = item.rel
        let before = effectiveQuality
        AppLog.write("player",
            "auto quality: no recommendation, background nettest start effective=\(before)")
        Task {
            await autoNetTestRunner.run(
                serverURL: origin.absoluteString)
            // Runner persists via UserDefaults; re-read so
            // @AppStorage state is certain, then switch if
            // still on 自动 for the same video.
            if let rec = UserDefaults.standard.string(
                forKey: "netTestRecommendedQuality"),
               Self.qualityTiers.contains(rec) {
                storedRecommendedQuality = rec
            }
            guard playerQuality == "auto", !qualityLocked,
                  item.rel == relKey,
                  effectiveQuality != before else { return }
            AppLog.write("player",
                "auto quality: nettest done \(before) -> \(effectiveQuality) t=\(String(format: "%.1f", current))")
            announce("码率：自动 · \(qualityLabel)")
            reloadPictureQuality(effectiveQuality)
        }
    }
    /// Transcode TS has no duration; fetch it from meta so
    /// the scrub bar spans the whole film.
    private func fetchTranscodeDuration() {
        guard isServerItem(item), let rel = item.rel,
              var comp = URLComponents(
                url: item.url, resolvingAgainstBaseURL: false)
        else { return }
        comp.path = "/api/transcode"
        comp.percentEncodedQuery =
            "rel=\(encodedRelQuery(rel))&meta=1"
        guard let url = comp.url else { return }
        let relKey = rel
        Task {
            guard let (data, _) = try? await URLSession.shared
                    .data(from: url),
                  let obj = try? JSONSerialization
                    .jsonObject(with: data) as? [String: Any],
                  let tc = obj["transcode"] as? [String: Any],
                  let dur = (tc["durationSec"] as? NSNumber)?
                    .doubleValue, dur > 0
            else { return }
            await MainActor.run {
                if item.rel == relKey, duration <= 0 {
                    duration = dur
                }
            }
        }
    }
    private var qualityPanel: some View {
        FloatingPanel(title: "码率",
                      maxWidth: 320, widthFraction: 0.58,
                      trailingAnchored: true, topAnchored: true,
                      anchorFrame: moreButtonFrame,
                      preferredContentHeight: 440,
                      onClose: { optionPanel = nil }) {
            ScrollView {
                VStack(spacing: 0) {
                    if qualityLocked {
                        HStack(spacing: 8) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 14,
                                              weight: .semibold))
                            Text("已锁定推荐码率：\(qualityLabel)，在设置 › 网络测试关闭锁定")
                                .font(.caption)
                        }
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                    } else if playerQuality != "auto",
                       RemoteAdaptive.shared.currentTier
                        == .firstFrame,
                       effectiveQuality == "original" {
                        Text("当前链路较慢，建议切 480p 或 360p 保底")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity,
                                   alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 8)
                    }
                    optionRow(
                        title: "自动",
                        subtitle: Self.qualityTiers.contains(
                            recommendedQuality)
                            ? "按测速建议 · 当前\(label(forQuality: autoQuality))"
                            : "按链路自动选档 · 当前\(label(forQuality: autoQuality))",
                        checked: qualityLocked
                            ? false : playerQuality == "auto",
                        disabled: qualityLocked) {
                        switchQuality("auto")
                    }
                    ForEach([("original", "原画", "原始文件"),
                             ("1080", "1080p",
                              "转码 · 约 3.1Mbps"),
                             ("720", "720p",
                              "转码 · 约 1.9Mbps"),
                             ("480", "480p",
                              "转码 · 约 750kbps"),
                             ("360", "360p",
                              "转码 · 约 430kbps 保底")],
                            id: \.0) { q, label, sub in
                        optionRow(title: label, subtitle: sub,
                                  checked: qualityLocked
                                      ? effectiveQuality == q
                                      : playerQuality == q,
                                  disabled: qualityLocked) {
                            switchQuality(q)
                        }
                    }
                    Text("转码为单路，切换/拖动需重新起播几秒；字幕仍按原文件同步。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                }
                .padding(.bottom, 8)
            }
        }
    }
    var body: some View {
        GeometryReader { proxy in
        let topInset = proxy.safeAreaInsets.top
        let bottomInset = proxy.safeAreaInsets.bottom
        let isLandscape = proxy.size.width > UIScreen.main.bounds.height
        let subtitleBottom = showControls && isLandscape
            ? PlayerChrome.subtitleAboveControlsLandscape
            : bottomInset + (showControls
                ? PlayerChrome.subtitleAboveControls
                : PlayerChrome.subtitleBottom)
        let bottomRowHeight = isLandscape
            ? PlayerChrome.bottomRowHeightLandscape : 52
        ZStack {
            Color.black.ignoresSafeArea()
                .contentShape(Rectangle())
                // Build 55: double-tap left/right half = 倒转/快转
                // by the 设置 › 播放 step; single tap still toggles
                // the chrome (exclusive, so a double-tap never also
                // toggles). Locked: both inert.
                .gesture(
                    SpatialTapGesture(count: 2).onEnded { v in
                        guard !controlsLocked else { return }
                        jump(by: v.location.x < proxy.size.width / 2
                             ? -Double(seekBackwardSeconds)
                             : Double(seekForwardSeconds))
                    }
                    .exclusively(before: TapGesture(count: 1).onEnded {
                        guard !controlsLocked else { return }
                        withAnimation(chromeAnimation) { showControls.toggle() }
                    })
                )
                // 双指缩放 mode: pinch zooms the picture,
                // one-finger drag pans while zoomed. Double-
                // tap seek is untouched (arbitration: reset
                // zoom by re-picking 适应画面/双指缩放 in the
                // 画面适配 menu, never by double-tap).
                .simultaneousGesture(
                    MagnifyGesture()
                        .onChanged { v in
                            guard aspectMode == 3, !controlsLocked
                            else { return }
                            pinchScale = min(max(
                                pinchLastScale * v.magnification,
                                1), 4)
                        }
                        .onEnded { _ in
                            pinchLastScale = pinchScale
                            if pinchScale <= 1.01 {
                                pinchScale = 1; pinchLastScale = 1
                                pinchOffset = .zero
                                pinchLastOffset = .zero
                            }
                        })
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { v in
                            guard aspectMode == 3, pinchScale > 1.01,
                                  !controlsLocked else { return }
                            let maxX = proxy.size.width
                                * (pinchScale - 1) / 2
                            let maxY = UIScreen.main.bounds.height
                                * (pinchScale - 1) / 2
                            pinchOffset = CGSize(
                                width: min(max(pinchLastOffset.width
                                    + v.translation.width, -maxX), maxX),
                                height: min(max(pinchLastOffset.height
                                    + v.translation.height, -maxY), maxY))
                        }
                        .onEnded { _ in
                            pinchLastOffset = pinchOffset
                        })
            // Build 55 画面适配 scale, applied to the picture only
            // (chrome/subtitles unscaled): 填充 zooms the fitted
            // picture until the screen is covered, 拉伸 stretches
            // it to the screen. Unknown video size = no-op.
            let aspectScale = pictureAspectScale(in: proxy.size)
            let pinchZoom = aspectMode == 3 ? pinchScale : 1
            if useVLC {
                // VLC single engine: picture + sound + subtitle PCM.
                VLCDrawableView(engine: vlcEngine).ignoresSafeArea()
                    .scaleEffect(x: aspectScale.width * pinchZoom,
                                 y: aspectScale.height * pinchZoom)
                    .offset(pinchOffset)
                    .allowsHitTesting(false)
                if pictureCoverShown {
                    // Recovery cover: same cover blurred +
                    // dark frosted backdrop, foreground
                    // cover aspectFit at original ratio,
                    // centred and small -- never stretched,
                    // never cropped, never full-screen
                    // poster (build 86 ratio feedback).
                    // Card follows picture orientation:
                    // landscape video -> wide card,
                    // portrait -> tall card.
                    let coverImg = pictureCoverImage
                        ?? detailCoverImage
                    let landscape = proxy.size.width
                        > proxy.size.height
                    let cardW = min(proxy.size.width * 0.62,
                                    landscape ? 340 : 240)
                    let cardH = min(proxy.size.height * 0.52,
                                    landscape ? 220 : 340)
                    ZStack {
                        Color.black.opacity(0.45)
                        if let img = coverImg {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFill()
                                .frame(width: proxy.size.width,
                                       height: proxy.size.height)
                                .clipped()
                                .blur(radius: 36)
                                .opacity(0.55)
                        }
                        VStack(spacing: 12) {
                            if let img = coverImg {
                                Image(uiImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(maxWidth: cardW - 32,
                                           maxHeight: cardH)
                                    .clipShape(RoundedRectangle(
                                        cornerRadius: 14,
                                        style: .continuous))
                            }
                            if pictureCoverFailed {
                                Text("画面恢复失败")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(.white)
                                HStack(spacing: 10) {
                                    Button("重试") {
                                        pictureCoverFailed = false
                                        vlcEngine.retryPictureCoverRecovery()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(Color(red: 1, green: 0.62, blue: 0.04))
                                    Button("切 480p") {
                                        pictureCoverFailed = false
                                        current = max(pictureCoverAnchor, 0.5)
                                        seekAnchorFrom = current
                                        seekAnchorTarget = current
                                        if isServerItem(item) {
                                            selectedQualityOverride = "480"
                                            playerQuality = "480"
                                            announce("已切 480p 恢复画面")
                                            reloadPictureQuality("480")
                                        } else {
                                            vlcEngine.retryPictureCoverRecovery()
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(.white)
                                }
                                .font(.footnote.weight(.semibold))
                            } else {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                        .tint(.white)
                                        .scaleEffect(0.85)
                                    Text("正在恢复画面…")
                                        .font(.footnote)
                                        .foregroundColor(.white)
                                }
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: cardW)
                        .background(.ultraThinMaterial.opacity(0.92),
                                    in: RoundedRectangle(
                                        cornerRadius: 24,
                                        style: .continuous))
                        .overlay(RoundedRectangle(
                            cornerRadius: 24, style: .continuous)
                            .stroke(.white.opacity(0.14),
                                    lineWidth: 1))
                        .shadow(color: .black.opacity(0.35),
                                radius: 18, y: 8)
                    }
                    .frame(width: proxy.size.width,
                           height: proxy.size.height)
                    .ignoresSafeArea()
                    .transition(.opacity)
                }
            } else if let player {
                PlayerLayerView(player: player).ignoresSafeArea()
                    .scaleEffect(x: aspectScale.width * pinchZoom,
                                 y: aspectScale.height * pinchZoom)
                    .offset(pinchOffset)
                    .allowsHitTesting(false)
            }
            // No recognizer startup/ready pill by default (user
            // rule): only actual translated subtitles show during
            // startup. 设置 › 日志与反馈 › 显示识别启动提示
            // (default off) restores the stage pill for
            // diagnostics. The pill otherwise appears only for a
            // real hint/error after the startup timeout
            // (e.g. 未收到音频), as a retry.
            if !waitHint.isEmpty
                || (controller.enabled && controller.original.isEmpty && controller.translated.isEmpty
                    && (controller.startupTimedOut
                        || (showRecognizerStartupHint && controller.isStarting
                            && !controller.startupStage.isEmpty))) {
                VStack {
                    Spacer()
                    Button {
                        if waitingForSubtitles {
                            AppLog.write("subtitle", "wait released: manual tap")
                            finishSubtitleWait(hint: nil)
                        }
                        else if !waitHint.isEmpty || controller.startupTimedOut {
                            applyTranslation(force: true)
                        }
                        // Startup-stage pill (diagnostic toggle on)
                        // is display-only: tapping it must not
                        // restart a recognizer that is starting.
                    } label: {
                        HStack(spacing: 8) {
                            if !waitHint.isEmpty {
                                Text(waitHint).font(.footnote)
                            } else if showRecognizerStartupHint
                                        && !controller.startupTimedOut {
                                ProgressView()
                                    .progressViewStyle(.circular)
                                    .tint(.white)
                                    .scaleEffect(0.8)
                                Text(controller.startupStage)
                                    .font(.footnote)
                            } else {
                                Image(systemName: "arrow.clockwise").font(.footnote)
                                // Internal startup stages (启动端侧识别…,
                                // 判断语言中…, 已收到音频…) are log-only
                                // unless the diagnostic toggle is on;
                                // only real errors name themselves in
                                // the retry pill by default.
                                let stage = controller.startupStage
                                let isRealError = ["未收到音频", "无法接入音频",
                                                   "未授权", "不支持", "未就绪"]
                                    .contains { stage.hasPrefix($0) }
                                Text(showRecognizerStartupHint && !stage.isEmpty
                                     ? stage + "，点此重试"
                                     : (isRealError
                                        ? stage + "，点此重试"
                                        : "字幕启动较慢，点此重试"))
                                    .font(.footnote)
                            }
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.black.opacity(PlayerChrome.overlayOpacity), in: Capsule())
                    }
                    .padding(.bottom, subtitleBottom)
                }
                .ignoresSafeArea(.container, edges: .bottom)
            }
            if pregenPauseHint {
                VStack {
                    Spacer()
                    // Build 42: playback-open pause is the
                    // reason inside the player (realtime may
                    // also be on); exiting playback is what
                    // resumes generation.
                    Text(pregenManager.pausedForPlayback
                         ? "字幕生成已暂停，退出播放后自动恢复"
                         : "字幕生成已暂停，关闭实时字幕后自动恢复")
                        .font(.footnote).foregroundColor(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.black.opacity(PlayerChrome.overlayOpacity), in: Capsule())
                        .padding(.bottom, subtitleBottom + PlayerChrome.hintAboveSubtitle)
                }
                .ignoresSafeArea(.container, edges: .bottom)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            // Generation progress/options live folded inside
            // the 字幕 menu only (user 2026-12-22): no overlay
            // card over the video. Completion/error handlers
            // stay attached invisibly.
            if pregenGenerating {
                Color.clear.frame(width: 0, height: 0)
                .onChange(of: pregenManager.completedRevision) { _, _ in
                    if pregenManager.videoID == pregenVideoID, !manualOff {
                        _ = loadLocalPregenIfExists()
                    }
                }
                .onChange(of: pregenManager.errorText) { _, msg in
                    if !msg.isEmpty { waitHint = msg }
                }
            }
            // subtitle overlay (pre-generated cue wins over live)
            if let cue = currentPregenCue {
                VStack {
                    Spacer()
                    VStack(spacing: 4) {
                        // Build 113 (Scott: 字幕跳英文字幕):
                        // translation on -> never flash the
                        // original as primary when the
                        // translation is missing; blank until
                        // Chinese exists. Translation off ->
                        // original is the subtitle.
                        let translationOn113 = !manualOff
                            && defaultTranslateEnabled
                        let primary = cue.translated.isEmpty
                            ? (translationOn113 ? "" : cue.original)
                            : cue.translated
                        if !primary.isEmpty {
                            styledSubtitleText(primary, primary: true)
                                .multilineTextAlignment(.center).lineLimit(2)
                        }
                        if showOriginalSubtitle && !primary.isEmpty && !cue.original.isEmpty && cue.original != primary {
                            styledSubtitleText(cue.original, primary: false)
                                .multilineTextAlignment(.center).lineLimit(1)
                        }
                    }.padding(12)
                        .background(subtitleBackground
                                    ? .black.opacity(PlayerChrome.overlayOpacity)
                                    : .clear,
                                    in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 16)
                        .padding(.bottom, subtitleBottom)
                        .offset(y: subtitleVerticalOffset)
                }
                .ignoresSafeArea(.container, edges: .bottom)
            } else if controller.enabled && !delayedLiveTranslated.isEmpty {
                VStack {
                    Spacer()
                    VStack(spacing: 4) {
                        if !delayedLiveTranslated.isEmpty {
                            styledSubtitleText(delayedLiveTranslated, primary: true)
                                .multilineTextAlignment(.center)
                                .lineLimit(2).truncationMode(.head)
                        }
                        // Only actual translated subtitles are
                        // shown; provisional original text is not
                        // displayed while translation is in flight
                        // (150ms throttle + provisional landing keep
                        // that gap minimal).
                        if showOriginalSubtitle && !delayedLiveTranslated.isEmpty && !delayedLiveOriginal.isEmpty && delayedLiveOriginal != delayedLiveTranslated {
                            styledSubtitleText(delayedLiveOriginal, primary: false)
                                .multilineTextAlignment(.center)
                                .lineLimit(1).truncationMode(.head)
                        }
                    }.padding(12)
                        .background(subtitleBackground
                                    ? .black.opacity(PlayerChrome.overlayOpacity)
                                    : .clear,
                                    in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 16)
                        .padding(.bottom, subtitleBottom)
                        .offset(y: subtitleVerticalOffset)
                }
                .ignoresSafeArea(.container, edges: .bottom)
            }
            if !playbackError.isEmpty {
                VStack {
                    Spacer()
                    Text(playbackError)
                        .font(.footnote).foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(12)
                        .background(.black.opacity(PlayerChrome.overlayOpacity), in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 24).padding(.bottom, bottomInset + PlayerChrome.errorBottom)
                }
                .ignoresSafeArea(.container, edges: .bottom)
            }
            if pictureStalled, effectiveQuality == "original",
               isServerItem(item) {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        Text("原画卡顿，字幕已暂停推进")
                            .font(.footnote).foregroundColor(.white)
                        Button("切 \(stallDowngradeQuality)p") {
                            tapHaptic()
                            pictureStalled = false
                            switchQuality(stallDowngradeQuality)
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color(red: 0.96, green: 0.71, blue: 0.01),
                                    in: Capsule())
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.black.opacity(PlayerChrome.overlayOpacity),
                                in: Capsule())
                    .padding(.bottom, bottomInset + PlayerChrome.errorBottom + 44)
                }
                .ignoresSafeArea(.container, edges: .bottom)
            }
            if photoResolvingIndex != nil {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .scaleEffect(0.85)
                        Text("正在打开相册视频…")
                            .font(.footnote)
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(.black.opacity(PlayerChrome.overlayOpacity), in: Capsule())
                    .padding(.bottom, bottomInset + PlayerChrome.errorBottom)
                }
                .ignoresSafeArea(.container, edges: .bottom)
                .allowsHitTesting(false)
            }
            if infoToastVisible {
                // Build 56 fix: Divider has no intrinsic height,
                // so inside the full-height VStack+Spacer it
                // stretched the card to near full screen (Scott
                // 2026-12-24 screenshot). Fixed divider height +
                // fixedSize keeps the toast a small top-right card.
                VStack(alignment: .trailing) {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            if infoToastIsGoldResolution {
                                // 4K+ gold: "4K HDR" and
                                // "4K SDR" alike.
                                GoldShimmerText(
                                    text: infoBadgeText,
                                    font: .system(size: 13, weight: .semibold))
                            } else {
                                Text(infoBadgeText)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                            if !infoToastVideoDetail.isEmpty {
                                Text(infoToastVideoDetail)
                                    .font(.system(size: 10))
                                    .foregroundColor(.white.opacity(0.75))
                            }
                            if infoToastHighSubtitle {
                                GoldShimmerText(
                                    text: "高精字幕",
                                    font: .system(size: 10, weight: .semibold))
                            }
                        }
                        if !infoToastAudioCodec.isEmpty {
                            Divider().frame(width: 1, height: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(infoToastAudioCodec)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.white)
                                if !infoToastChannelLabel.isEmpty {
                                    Text(infoToastChannelLabel)
                                        .font(.system(size: 10))
                                        .foregroundColor(.white.opacity(0.75))
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.black.opacity(0.55),
                                in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .stroke(infoToastIsGoldResolution
                                    || infoToastHighSubtitle
                                ? AnyShapeStyle(infoGoldGradient)
                                : AnyShapeStyle(.white.opacity(0.25)),
                                lineWidth: infoToastIsGoldResolution
                                    || infoToastHighSubtitle ? 1.2 : 1))
                    .shadow(color: infoToastIsGoldResolution
                                || infoToastHighSubtitle
                            ? Color(red: 1, green: 0.72, blue: 0.2)
                                .opacity(0.2)
                            : .clear,
                            radius: 4)
                    .fixedSize(horizontal: true, vertical: true)
                    .onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .global)
                    } action: { infoToastFrame = $0 }
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 16)
                // Scott 2026-12-24 13:54 「位置往上调」: this
                // overlay did not ignore the top safe area
                // (the chrome VStack does), so topInset was
                // counted twice and the card sat ~59pt too
                // low with a big gap under the top bar. Now
                // same coordinate space as the bar: bar top
                // = topInset + topPadding, bar height 44,
                // card 10pt below it, right-aligned. The
                // shrink badge in the bar is unchanged.
                .padding(.top, topInset + PlayerChrome.topPadding
                         + PlayerChrome.minTouchTarget + 10)
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)
                .transition(.asymmetric(
                    insertion: .opacity.combined(
                        with: .scale(scale: 0.95,
                                     anchor: .topTrailing)),
                    // Shrink into the top-bar badges: scale down
                    // toward its centre and fade, 0.45s
                    // easeInOut (see showInfoToast). Falls
                    // back to a fixed up-left drift when the
                    // badge frame is unknown (chrome hidden).
                    removal: .scale(scale: 0.18, anchor: .center)
                        .combined(with: .offset(infoToastShrinkOffset))
                        .combined(with: .opacity)))
            }
            if seekFeedbackTotal != 0 {
                HStack(spacing: 0) {
                    if seekFeedbackForward { Spacer(minLength: 0) }
                    ZStack {
                        VStack(spacing: 2) {
                            Text(seekFeedbackForward
                                 ? "+\(seekFeedbackTotal)秒"
                                 : "-\(seekFeedbackTotal)秒")
                                .font(.system(size: 22, weight: .bold))
                            Text(fmt(seekFeedbackTarget))
                                .font(.subheadline.weight(.medium))
                                .opacity(0.85)
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.45),
                                    in: Capsule())
                    }
                    .frame(width: proxy.size.width / 2)
                    .clipped()
                    if !seekFeedbackForward { Spacer(minLength: 0) }
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if controlsLocked {
                // Build 55 lock: the unlock button is the only
                // chrome and stays visible regardless of the
                // 锁定按钮 switch, so locking can never trap.
                HStack {
                    Button {
                        tapHaptic()
                        controlsLocked = false
                        withAnimation(chromeAnimation) { showControls = true }
                        announce("已解锁")
                    } label: {
                        Image(systemName: "lock.fill").font(.title3.weight(.semibold))
                            .foregroundColor(.white)
                            .frame(width: PlayerChrome.minTouchTarget,
                                   height: PlayerChrome.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("解锁播放器控件")
                    Spacer()
                }
                .padding(.horizontal, 10)
            } else if showControls
                        && (playerShowLock || playerShowRotate) {
                // dd layout (Scott 2026-12-24): mid-edge pure
                // icons, no circle background, no text -- lock
                // on the left edge, rotate on the right edge.
                // No side seek buttons: double-tap seeks.
                HStack(alignment: .center) {
                    VStack(spacing: 18) {
                        if playerShowLock {
                            Button {
                                tapHaptic()
                                controlsLocked = true
                                withAnimation(chromeAnimation) {
                                    showControls = false
                                }
                                announce("已锁定播放器控件")
                            } label: {
                                Image(systemName: "lock.open")
                                    .font(.title3.weight(.semibold)).foregroundColor(.white)
                                    .frame(width: PlayerChrome.minTouchTarget,
                                           height: PlayerChrome.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("锁定播放器控件")
                        }
                    }
                    Spacer()
                    VStack(spacing: 18) {
                        if playerShowRotate {
                            Button {
                                rotate()
                            } label: {
                                Image(systemName: "rectangle.portrait.rotate")
                                    .font(.title3.weight(.semibold)).foregroundColor(.white)
                                    .frame(width: PlayerChrome.minTouchTarget,
                                           height: PlayerChrome.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("横竖屏切换")
                        }
                    }
                }
                .padding(.horizontal, 10)
            }
            if showControls && !controlsLocked {
                VStack(spacing: 0) {
                    // Top bar (dd proportions, Scott 2026-12-24):
                    // X  badges  aspect  ... (投屏/小窗
                    // in panel; abbreviation badges sit
                    // beside aspect icon)
                    // No 弹幕 (源库 has none); PiP kept between
                    // aspect and AirPlay. 44pt targets with 2pt
                    // gaps give dd-like ~46pt icon centres.
                    HStack(spacing: 2) {
                        Button { close() } label: {
                            Image(systemName: "xmark").font(.title2.weight(.semibold))
                                .frame(width: PlayerChrome.minTouchTarget,
                                       height: PlayerChrome.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("关闭播放器")
                        // Filename hidden (Scott 2026-12-25):
                        // top bar keeps only close, badges and
                        // tools; filename stays in 影片详情.
                        Spacer(minLength: 8)
                        if !infoToastLabel.isEmpty {
                            // Abbreviation badges (Scott
                            // 2026-12-24): after the info card
                            // shrinks, "4K HDR" (+ "高精字幕"
                            // when present) stays here in the
                            // top bar, beside the
                            // aspect icon, right-aligned.
                            // Display-only, never opens the
                            // card; hidden while the card is
                            // up so labels never double. Long
                            // titles truncate first (badges
                            // keep their size, icons stay).
                            HStack(spacing: 6) {
                                Group {
                                    if infoToastIsGoldResolution {
                                        GoldShimmerText(
                                            text: infoBadgeText,
                                            font: .caption.weight(.semibold)
                                                .monospacedDigit())
                                    } else {
                                        Text(infoBadgeText)
                                            .font(.caption.weight(.semibold)
                                                .monospacedDigit())
                                            .foregroundColor(.white)
                                    }
                                }
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(.black.opacity(0.5),
                                            in: RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7)
                                    .stroke(infoToastIsGoldResolution
                                            ? AnyShapeStyle(infoGoldGradient)
                                            : AnyShapeStyle(.white.opacity(0.55)),
                                            lineWidth: infoToastIsGoldResolution
                                                ? 1.2 : 1))
                                .shadow(color: infoToastIsGoldResolution
                                        ? Color(red: 1, green: 0.72, blue: 0.2)
                                            .opacity(0.25)
                                        : .clear,
                                        radius: 3)
                                if infoToastHighSubtitle {
                                    GoldShimmerText(
                                        text: "高精字幕",
                                        font: .caption.weight(.semibold))
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .background(.black.opacity(0.5),
                                                    in: RoundedRectangle(cornerRadius: 7))
                                        .overlay(RoundedRectangle(cornerRadius: 7)
                                            .stroke(AnyShapeStyle(infoGoldGradient),
                                                    lineWidth: 1.2))
                                        .shadow(color: Color(red: 1, green: 0.72, blue: 0.2)
                                                    .opacity(0.25),
                                                radius: 3)
                                }
                            }
                            .fixedSize(horizontal: true, vertical: true)
                            .layoutPriority(1)
                            .opacity(infoToastVisible
                                     && !infoToastShrinking ? 0 : 1)
                            .scaleEffect(infoToastVisible
                                         && !infoToastShrinking ? 0.92 : 1)
                            .animation(infoToastShrinkAnimation,
                                       value: infoToastShrinking)
                            .onGeometryChange(for: CGRect.self) {
                                $0.frame(in: .global)
                            } action: { infoBadgeFrame = $0 }
                            .allowsHitTesting(false)
                            .accessibilityLabel(infoToastHighSubtitle
                                ? "分辨率 \(infoBadgeText)，高精字幕"
                                : "分辨率 \(infoBadgeText)")
                        }
                        if !isPlaying, item.rel != nil,
                           bridge != nil {
                            Button {
                                tapHaptic()
                                openFaceCapture()
                            } label: {
                                Image(systemName:
                                        "person.crop.rectangle")
                                    .font(.title2
                                        .weight(.semibold))
                                    .frame(
                                        width: PlayerChrome
                                            .minTouchTarget,
                                        height: PlayerChrome
                                            .minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("识别人脸")
                            .accessibilityHint(
                                "取当前暂停帧，检测并裁切人脸")
                        }
                        if playerShowAspect {
                            topSlotButton
                        }
                        if playerShowMore {
                        // Scott 2026-12-24 13:59「那都不用
                        // 原生 保持风格一致」：… 选项是浮动
                        // 毛玻璃面板（morePanel），从 … 下方
                        // 浮出、缩窄靠边，不用系统原生 Menu。
                        Button {
                            tapHaptic()
                            withAnimation(chromeAnimation) {
                                showSubtitleMenu = false
                                optionPanel = optionPanel == .more
                                    ? nil : .more
                            }
                        } label: {
                            Image(systemName: "ellipsis").font(.title2.weight(.semibold))
                                .frame(width: PlayerChrome.minTouchTarget,
                                       height: PlayerChrome.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("更多选单")
                        .background {
                            // Hidden system route picker anchored
                            // at the … so the panel 投屏 entry can
                            // fire it (same trick as the top slot).
                            // 路由选择器是系统级表面，保持系统。
                            AirPlayButton { routePickerBox.view = $0 }
                                .frame(width: 1, height: 1)
                                .opacity(0.01)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .onGeometryChange(for: CGRect.self) {
                            $0.frame(in: .global)
                        } action: { moreButtonFrame = $0 }
                        .onAppear { refreshAirPlayActive() }
                        }
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.top, topInset + PlayerChrome.topPadding)
                    // Extra bottom padding is scrim fade room only;
                    // the bar itself stays at the top.
                    .padding(.bottom, 24)
                    .background(LinearGradient(colors: [.black.opacity(0.7), .clear],
                                               startPoint: .top, endPoint: .bottom))
                    Spacer()
                    // Bottom: time / progress / controls.
                    // Landscape compacts + anchors to the
                    // bottom (Scott 22:40 控件下移) so the
                    // subtitle stays low, unoccluded.
                    VStack(spacing: isLandscape ? 4 : 8) {
                        HStack {
                            Text(fmt(displayCurrent)).font(.subheadline.monospacedDigit())
                            Spacer()
                            Text("-" + fmt(max(duration - displayCurrent, 0))).font(.subheadline.monospacedDigit())
                        }
                        .foregroundColor(.white.opacity(0.85))
                        scrubBar
                        // dd bottom row: big play + next only
                        // (no 上一集 button, Scott 2026-12-24;
                        // episode switching stays in 选集).
                        HStack(spacing: 14) {
                            Button { tapHaptic(); togglePlay() } label: {
                                Image(systemName: isPlaying ? "pause.fill" : "play.fill").font(.title.weight(.semibold))
                                    .frame(width: PlayerChrome.minTouchTarget,
                                           height: bottomRowHeight)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(isPlaying ? "暂停" : "播放")
                            if playerShowNext {
                            Button { tapHaptic(); step(1) } label: {
                                Image(systemName: "forward.end.fill").font(.title2.weight(.semibold))
                                    .frame(width: PlayerChrome.minTouchTarget,
                                           height: bottomRowHeight)
                                    .contentShape(Rectangle())
                            }.disabled(index >= items.count - 1).opacity(index >= items.count - 1 ? 0.35 : 1)
                            .accessibilityLabel("下一集")
                            }
                            Spacer()
                            if playerShowSubtitleButton {
                            // 浮动面板主页（同上）：选项主页/
                            // AI 字幕/字幕设定同面板内切换。
                            Button {
                                tapHaptic()
                                subtitlePanelPage = 0
                                withAnimation(chromeAnimation) {
                                    optionPanel = nil
                                    showSubtitleMenu.toggle()
                                }
                            } label: {
                                // dd layout: pure text, no
                                // glass circle (Scott screenshot).
                                Text("字幕")
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(subtitlesOnUI ? .white : .white.opacity(0.75))
                                    .frame(minWidth: PlayerChrome.minTouchTarget,
                                           minHeight: bottomRowHeight)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("AI字幕")
                            .accessibilityValue(subtitlesOnUI ? "已开启" : "已关闭")
                            .onGeometryChange(for: CGRect.self) {
                                $0.frame(in: .global)
                            } action: { subtitleButtonFrame = $0 }
                            }
                            if playerShowEpisodes {
                            Button {
                                tapHaptic()
                                withAnimation(chromeAnimation) {
                                    showSubtitleMenu = false
                                    optionPanel = optionPanel == .episodes
                                        ? nil : .episodes
                                }
                            } label: {
                                Text("选集")
                                    .font(.body.weight(.semibold))
                                    .frame(minWidth: PlayerChrome.minTouchTarget,
                                           minHeight: bottomRowHeight)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("选集")
                            .onGeometryChange(for: CGRect.self) {
                                $0.frame(in: .global)
                            } action: { episodesButtonFrame = $0 }
                            }
                            if playerShowSpeed {
                            Button {
                                tapHaptic()
                                withAnimation(chromeAnimation) {
                                    showSubtitleMenu = false
                                    optionPanel = optionPanel == .speed
                                        ? nil : .speed
                                }
                            } label: {
                                Text(String(format: "%g×", speed))
                                    .font(.body.weight(.semibold).monospacedDigit())
                                    .frame(minWidth: PlayerChrome.minTouchTarget,
                                           minHeight: bottomRowHeight)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("播放速度")
                            .accessibilityValue(String(format: "%g×", speed))
                            .onGeometryChange(for: CGRect.self) {
                                $0.frame(in: .global)
                            } action: { speedButtonFrame = $0 }
                            }
                        }
                        .foregroundColor(.white).font(.body)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 20)
                    // Landscape:贴底 (6pt, inside the Home-
                    // indicator inset) instead of inset+10.
                    .padding(.bottom, isLandscape
                        ? PlayerChrome.controlsBottomPaddingLandscape
                        : bottomInset + PlayerChrome.controlsBottomPadding)
                    // Extra top padding is scrim fade room only;
                    // controls stay anchored to the bottom.
                    .padding(.top, isLandscape ? 12 : 28)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                }
                .ignoresSafeArea(.container, edges: [.top, .bottom])
            }
            if showSubtitleMenu {
                subtitlePanelOverlay
            }
            // Build 58 (Scott 2026-12-24 13:59「那都不用
            // 原生 保持风格一致」): 选项类弹出（…/字幕/
            // 选集/倍速/画面适配/顶栏长按替换）与大面积
            // 面板（报告问题/影片详情/模型选择/AI 字幕/
            // 字幕设定）统一浮动毛玻璃，同一时间只开
            // 一个，不叠层。系统级只保留投屏路由选择器/
            // 取色器/分享。
            if let optionPanel {
                switch optionPanel {
                case .more: morePanel
                case .aspect: aspectPanel
                case .topSlot: topSlotReplacePanel
                case .episodes: episodesPanel
                case .speed: speedPanel
                case .quality: qualityPanel
                }
            }
            if showReport {
                reportPanel
            }
            if showVideoDetail {
                videoDetailPanel
            }
            if showFaceCapture {
                FaceCapturePanel(
                    frames: faceFrameCandidates,
                    candidates: faceCandidates,
                    currentActors: faceCurrentActors,
                    defaultRegion: item.region ?? "asia",
                    loading: faceLoading,
                    saving: faceSaving,
                    message: faceMessage,
                    onSave: { name, region, isNew,
                              addToCast, crop in
                        saveFaceActor(
                            name: name, region: region,
                            isNew: isNew,
                            addToCast: addToCast,
                            crop: crop)
                    },
                    onClose: {
                        guard !faceSaving else { return }
                        faceCaptureSeq += 1
                        showFaceCapture = false
                    })
                .id(faceLoading ? "face-loading" : "face-ready")
            }
            if pregenManager.modelChoiceHost == .player {
                modelChoicePanel
            }
        }
        }
        // Build 79: vertical swipe switches episode (album
        // added list order). Root simultaneous gesture so
        // chrome overlay cannot swallow it; scrub area /
        // panels / pinch-zoom / locked excluded.
        .simultaneousGesture(DragGesture(minimumDistance: 60).onEnded { v in
            guard !controlsLocked, !scrubbing, !anyPlayerPanelOpen else { return }
            guard !(aspectMode == 3 && pinchScale > 1.01) else { return }
            guard v.startLocation.y < UIScreen.main.bounds.height - 150 else { return }
            guard abs(v.translation.height) > abs(v.translation.width) * 1.5,
                  abs(v.translation.height) > 60 else { return }
            AppLog.write("player", "swipe switch dy=\(Int(v.translation.height)) index=\(index)/\(items.count)")
            step(v.translation.height < 0 ? 1 : -1)
        })
        .overlay(alignment: .top) {
            if let selfTest = selfTest {
                HStack(spacing: 12) {
                    Image(systemName: "stethoscope")
                    Text(selfTestObserver.phaseText)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button(role: .destructive) {
                        selfTest.requestCancel()
                    } label: {
                        Text("取消自测")
                            .font(.footnote.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .background(.black.opacity(0.72),
                            in: RoundedRectangle(
                                cornerRadius: 14,
                                style: .continuous))
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .contentShape(Rectangle())
                // Swallow taps/drags on the banner so they
                // never reach double-tap seek / swipe-step.
                .onTapGesture {}
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in })
                .accessibilityElement(children: .contain)
            }
        }
        .onChange(of: selfTestObserver.commandSeq) { _, _ in
            executeSelfTestCommand()
        }
        .onChange(of: controller.speechDetected) { _, detected in
            if detected {
                selfTest?.record(SelfTestPlaybackEvent(
                    kind: .firstResult, current: current,
                    start: controller.originalAudioStart,
                    end: controller.originalAudioEnd,
                    chars: controller.original.count))
            }
        }
        .task(id: isSelfTest) {
            guard isSelfTest else { return }
            while !Task.isCancelled {
                publishSelfTestSnapshot()
                try? await Task.sleep(
                    nanoseconds: 250_000_000)
            }
        }
        .onAppear {
            // Build 42: playback wins -- opening the player
            // pauses generation at the next chunk/batch
            // boundary even with realtime subtitles off
            // (and even for the video being generated).
            PregenManager.shared.setPlaybackActive(true)
            start()
            // Generation already paused when playback opens
            // (e.g. previous video's pause carried over):
            // explain once, right at playback start.
            maybeShowPregenPauseHint()
        }
        .onChange(of: pregenManager.pausedForLive) { _, paused in
            if paused {
                maybeShowPregenPauseHint()
            } else if !pregenManager.pausedForPlayback {
                // Episode over: next pause explains again.
                pregenPauseHintShown = false
            }
        }
        .onChange(of: pregenManager.pausedForPlayback) { _, paused in
            if paused {
                maybeShowPregenPauseHint()
            } else if !pregenManager.pausedForLive {
                pregenPauseHintShown = false
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Backgrounding pauses playback (user 2026-12-22)
            // unless the user manually entered video PiP.
            // Generation PiP does not exempt the video: it
            // pauses while generation continues floating.
            guard phase == .background else { return }
            if vlcEngine.isPiPActive || PiPManager.shared.isActive {
                AppLog.write("player", "background with manual pip, keep playing")
                return
            }
            if isPlaying {
                // Build 50: pausing VLC in the same beat
                // as the task-PiP start raced AVKit
                // (log 2026-12-24 04:11:54 background
                // pause + -1001 together; audio session
                // churn). Let the PiP claim settle first,
                // then pause if still backgrounded.
                if PregenPiPManager.shared.isStartingOrActive
                    && !PregenPiPManager.shared.isActive {
                    AppLog.write("player", "background pause deferred 1.2s: task pip starting")
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        guard UIApplication.shared.applicationState == .background,
                              !vlcEngine.isPiPActive,
                              !PiPManager.shared.isActive else { return }
                        AppLog.write("player", "background pause (no manual pip, deferred)")
                        vlcEngine.setUserPlaying(false)
                        player?.pause()
                        isPlaying = false
                    }
                } else {
                    AppLog.write("player", "background pause (no manual pip)")
                    vlcEngine.setUserPlaying(false)
                    player?.pause()
                    isPlaying = false
                }
            }
        }
        .task { while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000_000); abrTick() } }
        .onDisappear { OrientationManager.setPlayerOverride(nil); PregenManager.shared.setPlaybackActive(false); waitingForSubtitles = false; clearDisplayQueue(); translateGeneration += 1; controller.resetPipeline(reason: "exit-playback"); player?.pause(); vlcEngine.stop(); PlayerPrecacheManager.shared.clearAll() }
        .onChange(of: controller.original) { text in
            guard !text.isEmpty else { return }
            if controller.originalIsFinal {
                // Completed sentence: translate at once, replacing
                // any provisional translation of the same sentence.
                translateSeq += 1; translateDebounce?.cancel()
                sendForTranslation(text, final: true)
                return
            }
            // Build 33: provisional gate lowered 2.5s -> 1.1s
            // of sentence audio. PCM pacing releases audio
            // ~1.2s ahead of the picture, so a provisional
            // whose audioEnd is start+1.1 lands (translate
            // ~0.2s) at lag ~0.1-0.5s, while the old 2.5s
            // gate guaranteed lag >=1.5s (build 32 log:
            // first provisionals lagSec 1.5-2.1). Updates
            // replace the on-screen cue in place (never
            // queue), so earlier provisionals no longer
            // pile up; the final replaces them the same way.
            // Short sentences (<1.1s) still show final-only.
            // Build 101: duration estimate must not depend
            // only on estimatedStart (a late start stamp
            // shrank the duration and gate-blocked the long
            // sentence's provisional in build 100, so its
            // final landed first). Floor it by chars/rate,
            // and a genuinely long provisional passes the
            // gate on length alone. Steady short sentences
            // keep the 1.1s gate + 700ms throttle.
            let gateRate = ["ja", "zh", "yue", "ko"]
                .contains(controller.sourceLang) ? 4.5 : 15.0
            let sentenceAudioDur = max(
                controller.originalAudioEnd >= 0
                    && controller.originalAudioStart >= 0
                    ? controller.originalAudioEnd
                        - controller.originalAudioStart : 0,
                Double(text.count) / gateRate)
            let longProvisional = text.count
                >= (gateRate < 10 ? 12 : 24)
            let firstCueWindow = seekFirstCueStartedAt.map {
                Date().timeIntervalSince($0) < 20
            } ?? false
            let firstCuePending = firstCueWindow && !seekFirstCueShown
            // Build 97 bounded exception: steady state keeps
            // 1.1s gate + 700ms throttle. Only the first cue
            // after open/seek/restart uses 0.35s + 250ms, so a
            // long first sentence can show provisional before
            // its late final; pacing lead stays 2.5s.
            let gateSec = firstCuePending ? 0.35 : 1.1
            let throttleSec = (firstCuePending || longProvisional)
                ? 0.25 : 0.7
            let gatePass = (sentenceAudioDur > gateSec
                || longProvisional) && text.count >= 3
            let gateKey = "\(gateSec)|\(firstCuePending)|\(gatePass)"
            if firstCuePending || !gatePass,
               gateKey != lastProvisionalGateLogKey {
                lastProvisionalGateLogKey = gateKey
                AppLog.write("subtitle",
                    "provisional gate chars=\(text.count) sentenceDuration=\(String(format: "%.1f", sentenceAudioDur)) gateSec=\(gateSec) firstAfterSeek=\(firstCuePending) pass=\(gatePass)")
            }
            guard gatePass else {
                // Retry once shortly after: volatile text may
                // stop changing while audioEnd grows past the
                // gate, and onChange would never re-fire.
                // First-cue retry keeps its bounded blind
                // send; other retries re-check the gate with
                // fresh values so short steady sentences are
                // not promoted to provisional by the retry.
                if firstCuePending || text.count >= 8 {
                    provisionalGateRetryTask?.cancel()
                    provisionalGateRetryTask = Task { [self] in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            let latest = controller.original
                            guard !latest.isEmpty,
                                  !controller.originalIsFinal,
                                  latest != lastProvisionalSentText
                            else { return }
                            let dur = max(
                                controller.originalAudioEnd >= 0
                                    && controller.originalAudioStart >= 0
                                    ? controller.originalAudioEnd
                                        - controller.originalAudioStart
                                    : 0,
                                Double(latest.count) / gateRate)
                            guard firstCuePending || dur > gateSec
                                || latest.count
                                    >= (gateRate < 10 ? 12 : 24)
                            else { return }
                            AppLog.write("subtitle",
                                "provisional gate retry firstAfterSeek=\(firstCuePending) chars=\(latest.count)")
                            lastProvisionalSentText = latest
                            lastProvisionalSentAt = Date()
                            sendForTranslation(latest, final: false)
                        }
                    }
                }
                return
            }
            provisionalGateRetryTask?.cancel()
            provisionalGateRetryTask = nil
            let sinceLast = Date().timeIntervalSince(lastProvisionalSentAt)
            if sinceLast >= throttleSec {
                lastProvisionalSentText = text
                lastProvisionalSentAt = Date()
                sendForTranslation(text, final: false)
            } else if !provisionalScheduled {
                provisionalScheduled = true
                let wait = throttleSec - sinceLast
                translateDebounce?.cancel()
                translateDebounce = Task { [self] in
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        provisionalScheduled = false
                        let latest = controller.original
                        guard !latest.isEmpty, !controller.originalIsFinal,
                              latest != lastProvisionalSentText else { return }
                        lastProvisionalSentText = latest
                        lastProvisionalSentAt = Date()
                        sendForTranslation(latest, final: false)
                    }
                }
            }
        }
        .onChange(of: controller.originalIsFinal) { isFinal in
            // Pause-based 断句 finalised the sentence without the
            // text changing: send the completed sentence now.
            guard isFinal, !controller.original.isEmpty else { return }
            translateSeq += 1; translateDebounce?.cancel()
            sendForTranslation(controller.original, final: true)
        }
        .onChange(of: targetLanguage) { _ in
            // New target script: drop the old session/readiness and
            // re-translate the current sentence into the new target.
            translationLang = nil
            translationReadyLangs = []
            warmedTranslationLangs = []
            warmTranslationLang = nil
            #if canImport(Translation)
            translationConfig = nil
            #endif
            lastSent = ""; pendingTranslationText = ""; deferredTranslations = []; consumedTranslationSeq = pendingTranslationSeq
            controller.translated = ""
            if controller.enabled, !controller.original.isEmpty {
                sendForTranslation(controller.original, final: controller.originalIsFinal)
            }
            if waitingForSubtitles { beginSubtitleWait() }
            Task { await refreshModelStatuses() }
        }
        .onChange(of: controller.isReady) { _ in checkSubtitleReady() }
        .onChange(of: controller.translated) { text in
            if !text.isEmpty, let t0 = seekSubtitleStartAt {
                AppLog.write("subtitle", "seek subtitle recoveryMs=\(Int(Date().timeIntervalSince(t0) * 1000)) target=\(String(format: "%.1f", seekSubtitleTarget)) vlc=\(String(format: "%.1f", current)) rawRangeStart=\(String(format: "%.1f", controller.originalRawRangeStart)) estimatedStart=\(String(format: "%.1f", controller.originalAudioStart)) sentenceEnd=\(String(format: "%.1f", controller.originalAudioEnd)) offset=\(String(format: "%.2f", controller.timingOffsetSec)) source=live")
                selfTest?.record(SelfTestPlaybackEvent(
                    kind: .seekRecovery, current: current,
                    start: controller.originalAudioStart,
                    end: controller.originalAudioEnd,
                    recoveryMs: Int(Date().timeIntervalSince(t0) * 1000),
                    detail: "target=\(String(format: "%.1f", seekSubtitleTarget)) source=live"))
                seekSubtitleStartAt = nil
            }
            checkSubtitleReady()
        }
        .onChange(of: controller.status) { status in
            // Subtitle startup failed while holding playback: play
            // anyway instead of hanging until the timeout. (Not
            // keyed on enabled: restart toggles it false->true.)
            if waitingForSubtitles && !controller.enabled && !status.isEmpty {
                finishSubtitleWait(hint: nil)
            }
        }
        .onChange(of: controller.translated) { _ in
            // 延迟显示 (presentation only): hold the live
            // line for subtitleDelay seconds before showing.
            // Recognition/sync pipeline untouched.
            subtitleDelaySeq += 1
            let seq = subtitleDelaySeq
            let translated = controller.translated
            let original = controller.original
            if subtitleDelay <= 0 {
                delayedLiveTranslated = translated
                delayedLiveOriginal = original
            } else {
                Task {
                    try? await Task.sleep(nanoseconds:
                        UInt64(subtitleDelay * 1_000_000_000))
                    await MainActor.run {
                        guard subtitleDelaySeq == seq else { return }
                        delayedLiveTranslated = translated
                        delayedLiveOriginal = original
                    }
                }
            }
        }
        .onChange(of: speed) { _ in
            // Rate change resync: drop in-flight subtitle/translation.
            translateSeq += 1; translateDebounce?.cancel()
            clearDisplayQueue()
            controller.clearSubtitles(); lastSent = ""
        }
        .bottomConfirmationDialog("删除本视频的全部本机字幕？",
                            isPresented: $showDeleteSubtitleConfirm,
                            titleVisibility: .visible) {
            Button("删除字幕", role: .destructive) {
                deletePregenTrack()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除当前视频在本机保存的全部预生成字幕（所有语言/模型），其他视频的本机字幕不受影响，也不影响服务端。")
        }
        // Build 57: model choice / detail / episodes / report are
        // floating panels in the overlay above, not sheets.
        // Opening model choice closes the subtitle/more menus so
        // panels never stack.
        .onChange(of: pregenManager.modelChoiceHost) { _, host in
            if host == .player {
                showSubtitleMenu = false
            }
        }
        #if canImport(Translation)
        .translationTask(translationConfig) { session in
            // Tapping a 未下载 language asks the system to download the
            // translation model (prepareTranslation shows its prompt).
            let prepareLang = await MainActor.run { prepareTranslationLang }
            let warmLang = await MainActor.run { warmTranslationLang }
            let holding = await MainActor.run { waitingForSubtitles }
            if holding && warmLang == nil && prepareLang == nil {
                // 字幕就绪再播放: readiness means the translation
                // model is actually prepared, not just a session
                // object existing (that was why the wait felt like
                // it never happened). Only prepare when installed,
                // so no download prompt pops uninvited; otherwise
                // the wait holds until the first subtitle or the
                // user manually starts playback (no timeout).
                let langNow = await MainActor.run { translationLang }
                if let langNow {
                    let status = await LanguageAvailability().status(
                        from: Locale.Language(identifier: AIModelStatus.translationSourceId(for: langNow)),
                        to: Locale.Language(identifier: targetLanguage))
                    if status == .installed {
                        try? await session.prepareTranslation()
                    }
                }
            }
            if warmLang != nil {
                // Prewarm only (model already installed, checked by
                // prewarmTranslation): loads the session so the first
                // subtitle translates without cold-start delay.
                try? await session.prepareTranslation()
                await MainActor.run {
                    if let warmLang { warmedTranslationLangs.insert(warmLang) }
                    warmTranslationLang = nil
                }
            }
            if prepareLang != nil {
                try? await session.prepareTranslation()
                await MainActor.run {
                    prepareTranslationLang = nil
                    if let prepareLang { downloadingLangs.remove(prepareLang) }
                }
                await refreshModelStatuses()
            }
            // A live session for this language = translation ready
            // (prepare/warm above already completed if requested).
            await MainActor.run {
                if let lang = translationLang {
                    translationReadyLangs.insert(lang)
                    warmedTranslationLangs.insert(lang)
                }
                checkSubtitleReady()
            }
            let (text, gen, revision, isFinal, sentAt, tStart, tEnd, tRaw, tSeq, tDisplayGen, tFirstCue) = await MainActor.run { () -> (String, Int, Int, Bool, Date, Double, Double, Double, Int, Int, Bool) in
                // Mark the pending slot consumed and this seq
                // in-flight: sends defer behind it instead of
                // invalidating the session over it (build
                // 115). Generation is the dispatch-time one,
                // never re-snapshotted after a restart.
                consumedTranslationSeq = max(
                    consumedTranslationSeq, pendingTranslationSeq)
                if !pendingTranslationText.isEmpty {
                    translationInFlightSeq = pendingTranslationSeq
                }
                return (pendingTranslationText,
                 pendingTranslationControllerGen,
                 pendingTranslationRevision, pendingTranslationFinal,
                 pendingTranslationSentAt, pendingTranslationStart,
                 pendingTranslationEnd, pendingTranslationRawStart,
                 pendingTranslationSeq,
                 pendingTranslationDisplayGen,
                 pendingTranslationFirstCue)
            }
            guard !text.isEmpty else {
                await MainActor.run { drainDeferredTranslations() }
                return
            }
            let translateStart = Date()
            if let response = try? await session.translate(text) {
                let sessionMs = Int(Date().timeIntervalSince(translateStart) * 1000)
                let totalMs = Int(Date().timeIntervalSince(sentAt) * 1000)
                AppLog.write("translate", "latencyMs=\(totalMs) sessionMs=\(sessionMs) chars=\(text.count) final=\(isFinal)")
                await MainActor.run {
                    if translationInFlightSeq == tSeq {
                        translationInFlightSeq = 0
                    }
                    // Cache by source lang + target + exact text
                    // (bounded; repeated phrases are common).
                    if translationCache.count > 300 { translationCache.removeAll() }
                    translationCache["\(controller.sourceLang)|\(targetLanguage)|\(text)"] =
                        LiveTranslateController.latestUtterance(response.targetText)
                    // Discard stale results: swipe/seek/language
                    // change (generation), newer provisional text
                    // (revision/original moved on). A final-sentence
                    // result only lands while that sentence is
                    // still the one on screen — rolling, no pile-up.
                    // Provisional: land even if the sentence has
                    // since grown (current original has the sent
                    // text as prefix) — a slightly behind
                    // translation beats a blank overlay; the next
                    // provisional/final replaces it. Final results
                    // still require the exact sentence on screen.
                    // Build 32: a final sentence whose original
                    // has already moved on still enters the
                    // display queue (timing snapshot taken at
                    // send time); the queue drops it only if
                    // genuinely expired. Provisional still must
                    // belong to the current sentence.
                    // Build 101: provisional relatedness uses
                    // the same common-prefix identity as the
                    // display layer; strict-prefix only
                    // silently discarded provisionals whose
                    // volatile text was revised in flight
                    // (long-sentence provisional never landed).
                    // Build 103: scrub display generation --
                    // a translation sent before the drag must
                    // never land at the new position, even
                    // when the recognizer generation survived
                    // (AV path / deduped re-begin).
                    if tSeq <= abandonedTranslationSeq {
                        AppLog.write("translate",
                            "translation dropped abandoned-stuck chars=\(text.count) final=\(isFinal) seq=\(tSeq)")
                        drainDeferredTranslations()
                        return
                    }
                    if tDisplayGen
                        != subtitleDisplayGeneration {
                        AppLog.write("translate",
                            "translation dropped stale-display-gen chars=\(text.count) final=\(isFinal) gen=\(tDisplayGen) current=\(subtitleDisplayGeneration)")
                        drainDeferredTranslations()
                        return
                    }
                    guard controller.generation == gen,
                          isFinal || controller.original == text
                            || controller.original.hasPrefix(text)
                            || isRelatedSource(controller.original,
                                               text)
                    else {
                        // Build 104: log it -- a final lost
                        // here was previously invisible in
                        // both log and dropped-final count.
                        AppLog.write("translate",
                            "translation dropped stale-gen-or-unrelated chars=\(text.count) final=\(isFinal)")
                        drainDeferredTranslations()
                        return
                    }
                    presentTranslated(
                        LiveTranslateController.latestUtterance(response.targetText),
                        source: text, start: tStart, end: tEnd,
                        rawStart: tRaw, final: isFinal, seq: tSeq)
                    // Build 115: a landed translation ends
                    // the retained-failure episode for it.
                    firstCueTranslationFailures = 0
                    if retainedTranslationRetryText == text {
                        translationRetryTask?.cancel()
                        translationRetryTask = nil
                        retainedTranslationRetryText = ""
                    }
                    drainDeferredTranslations()
                }
            } else {
                await MainActor.run {
                    if translationInFlightSeq == tSeq {
                        translationInFlightSeq = 0
                    }
                    AppLog.write("translate",
                        "translation failed chars=\(text.count) final=\(isFinal)")
                    // Build 113 (Scott: 字幕跳英文字幕):
                    // never present original while
                    // translation is on; keep the previous
                    // Chinese cue (or brief blank), only
                    // Chinese ever lands.
                    // Build 115 (17:18 log: final failed
                    // twice, retry churned through the
                    // pending slot, cue future-gated then
                    // cleared by the next seek): retain the
                    // failed cue with its timing and retry
                    // fast (120ms起, max 5) instead of the
                    // old max-2 re-send that could defer /
                    // be overwritten / silently drop. A
                    // stale generation (continuous seek)
                    // is dropped, latest generation wins.
                    guard tSeq > abandonedTranslationSeq,
                          tDisplayGen
                            == subtitleDisplayGeneration,
                          gen == controller.generation else {
                        AppLog.write("translate",
                            "translation failed stale-generation dropped chars=\(text.count) seq=\(tSeq) gen=\(tDisplayGen) current=\(subtitleDisplayGeneration)")
                        drainDeferredTranslations()
                        return
                    }
                    // A deferred final of the same sentence
                    // supersedes a failed provisional: the
                    // cue is not lost, do not spend a retry
                    // slot ahead of it.
                    if !isFinal,
                       deferredTranslations.contains(where: {
                           $0.final
                               && isRelatedSource($0.text, text)
                       }) {
                        AppLog.write("translate",
                            "translation failed provisional superseded-by-deferred-final chars=\(text.count)")
                        drainDeferredTranslations()
                        return
                    }
                    if retainedTranslationRetryText.isEmpty
                        || !isRelatedSource(
                            retainedTranslationRetryText, text) {
                        firstCueTranslationFailures = 0
                    }
                    firstCueTranslationFailures += 1
                    // Retry the latest related recognizer
                    // text (fuller sentence) with the
                    // failed cue's clamped timing; an
                    // unrelated newer sentence does not
                    // steal the retained cue.
                    var retryText = text
                    var retryFinal = isFinal
                    var retryEnd = tEnd
                    if !controller.original.isEmpty,
                       isRelatedSource(controller.original,
                                       text),
                       controller.original.count >= text.count {
                        retryText = controller.original
                        retryFinal = isFinal
                            || controller.originalIsFinal
                        retryEnd = max(tEnd,
                                       controller.originalAudioEnd)
                    }
                    AppLog.write("translate",
                        "translation failed no-original-flash chars=\(retryText.count) failures=\(firstCueTranslationFailures) lastCueAgeSec=\(String(format: "%.1f", Date().timeIntervalSince(lastCueShownAt))) retained=true")
                    scheduleTranslationRetry(
                        DeferredTranslation(
                            text: retryText, final: retryFinal,
                            start: tStart, end: retryEnd,
                            rawStart: tRaw, seq: tSeq,
                            firstCue: tFirstCue
                                || (firstCuePending()
                                    && belongsToFirstCue(tStart)),
                            displayGen: tDisplayGen,
                            gen: gen),
                        attempt: firstCueTranslationFailures)
                    drainDeferredTranslations()
                }
            }
        }
        #endif
    }

    /// Display gate for every translated subtitle (session,
    /// cache hit, same-script): stale (>6s behind picture) is
    /// dropped; future subtitles show IMMEDIATELY (build 29,
    /// user: drag point is the start baseline, no hold).
    /// Gate clock: the guard-corrected VLC clock (build
    /// 43; raw engine time only as the stale fallback),
    /// never the UI `current` state -- a false fallback
    /// froze `current` while VLC kept playing, so every
    /// subtitle looked 80s in the future and was held
    /// (log 2026-12-22 07:28). Reading raw time here made
    /// cues look minutes behind during a jump-correction
    /// window and dropped them, leaving a subtitle gap.
    private func playbackClock() -> Double {
        if useVLC && !vlcFallbackToAV {
            let raw = Double(vlcEngine.player.time.intValue) / 1000
            if let t = correctedClock.now(raw: raw > 0 ? raw : nil),
               t > 0 { return t }
        }
        return current
    }
    /// Build 115 first-cue reanchor (17:18 log: seek 13,
    /// pacing fed ~5s ahead while the picture clock sat
    /// frozen at 13.0, first cue candidateStart=17.1 was
    /// future-gated, next seek cleared it unseen; same
    /// at 23 -> candidateStart=26.1 clock=23.3). The
    /// first cue after a seek/restart must not carry an
    /// estimatedStart far beyond the landing point plus
    /// the speech actually reached: clamp it to the
    /// picture clock at send/present time (end shifted
    /// by the same delta, duration preserved). Steady
    /// cues and cues already due are untouched, so the
    /// build-112 ahead-of-voice bound (gateHold -0.5)
    /// still governs normal first cues.
    private func firstCuePending() -> Bool {
        !seekFirstCueShown
            && (seekFirstCueStartedAt.map {
                Date().timeIntervalSince($0) < 20
            } ?? false)
    }
    private func belongsToFirstCue(_ start: Double) -> Bool {
        start < 0 || start >= seekFirstCueTarget - 2.5
    }
    private func reanchoredFirstCueTiming(
        start: Double, end: Double, now: Double,
        context: String
    ) -> (start: Double, end: Double) {
        guard start >= 0, start > now + 0.5 else {
            return (start, end)
        }
        let delta = start - now
        AppLog.write("subtitle",
            "first-cue reanchor context=\(context) estimatedStart=\(String(format: "%.1f", start))->\(String(format: "%.1f", now)) seekTarget=\(String(format: "%.1f", seekFirstCueTarget)) clock=\(String(format: "%.1f", now))")
        return (now, end > 0 ? max(now + 0.35, end - delta) : end)
    }
    /// Same-sentence identity for display: same generation,
    /// source related (strict prefix either way, or common
    /// prefix >= half the shorter text), and estimated starts
    /// within 1.6s (build 32 same-sentence starts drifted in
    /// ~1.5s steps; distinct consecutive sentences start at
    /// least a sentence apart and are not source-related, so
    /// they are not merged). A final cue followed by a cue
    /// starting at/after its end with unrelated source is a
    /// different sentence even if starts are close.
    private func isRelatedSource(_ a: String, _ b: String) -> Bool {
        if a.isEmpty || b.isEmpty { return false }
        if a.hasPrefix(b) || b.hasPrefix(a) { return true }
        let common = zip(a, b).prefix(while: { $0 == $1 }).count
        return common >= 3
            && common * 2 >= min(a.count, b.count)
    }
    private func isSameSentence(_ a: DisplayCue, _ b: DisplayCue) -> Bool {
        guard a.gen == b.gen else { return false }
        // Build 115: a reanchored first cue's start is the
        // landing clock, its same-sentence final carries
        // the raw future stamp; source relatedness alone
        // decides identity for that pair.
        if !a.firstCue, !b.firstCue,
           a.start >= 0, b.start >= 0, abs(a.start - b.start) > 1.6 {
            return false
        }
        if a.source == b.source { return true }
        if a.source.hasPrefix(b.source) || b.source.hasPrefix(a.source) {
            return true
        }
        let common = zip(a.source, b.source)
            .prefix(while: { $0 == $1 }).count
        return common >= 3
            && common * 2 >= min(a.source.count, b.source.count)
    }
    private var displayQueueDepth: Int {
        displayQueue.count + (pendingProvisional == nil ? 0 : 1)
    }
    /// Build 103: dimension fields appended to aligned /
    /// dropped / first-cue logs so a late cue is
    /// attributable from the log alone: audio source,
    /// quality, language, clock offset (display-estimated),
    /// streamStart, raw vs display clock, estimatedStart,
    /// queueDepth. Sanitized tokens/numbers only.
    private func subtitleDiagFields(_ cue: DisplayCue,
                                    now: Double) -> String {
        let raw = useVLC
            ? Double(vlcEngine.player.time.intValue) / 1000 : -1
        return "source=\(vlcEngine.lastSubtitleAudioSource)"
            + " quality=\(effectiveQuality)"
            + " lang=\(controller.sourceLang)"
            + " clockOffsetSec=\(String(format: "%.1f", cue.start >= 0 ? now - cue.start : -1))"
            + " streamStart=\(String(format: "%.1f", vlcEngine.lastSubtitleAudioStartSec))"
            + " http=\(vlcEngine.lastSubtitleAudioHTTP.map(String.init) ?? "none")"
            + " vlcRaw=\(String(format: "%.1f", raw))"
            + " displayVlc=\(String(format: "%.1f", now))"
            + " estimatedStart=\(String(format: "%.1f", cue.start))"
            + " queueDepth=\(displayQueueDepth)"
    }
    private func healthPercentile(_ sorted: [Double],
                                  _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return -1 }
        let idx = min(sorted.count - 1,
                      max(0, Int((fraction
                          * Double(sorted.count)).rounded(.up)) - 1))
        return sorted[idx]
    }
    private func flushSubtitleHealth(reason: String) {
        guard !healthLags.isEmpty || healthDropped > 0
        else { return }
        let sorted = healthLags.sorted()
        let early = sorted.filter { $0 < -0.5 }.count
        let late = sorted.filter { $0 > 0.5 }.count
        AppLog.write("subtitle",
            "subtitle health reason=\(reason) group=\(healthKey) cues=\(sorted.count) dropped=\(healthDropped) lagP50=\(String(format: "%.1f", healthPercentile(sorted, 0.5))) lagP90=\(String(format: "%.1f", healthPercentile(sorted, 0.9))) lagMax=\(String(format: "%.1f", sorted.max() ?? -1)) early=\(early) late=\(late) fallback=\(vlcEngine.subtitleAudioFallbackCount - healthFallbackBase) httpErrors=\(vlcEngine.subtitleAudioHTTPErrorCount - healthHTTPErrorBase) queueDepthMax=\(healthQueueMax) queueDepthDist=0:\(healthQueueBuckets[0]),1:\(healthQueueBuckets[1]),2:\(healthQueueBuckets[2]),3+:\(healthQueueBuckets[3]) windowSec=\(Int(Date().timeIntervalSince(healthWindowStart))) lastCueAgeSec=\(String(format: "%.1f", Date().timeIntervalSince(lastCueShownAt)))")
        healthLags = []
        healthDropped = 0
        healthQueueBuckets = [0, 0, 0, 0]
        healthQueueMax = 0
        healthWindowStart = Date()
        healthFallbackBase =
            vlcEngine.subtitleAudioFallbackCount
        healthHTTPErrorBase =
            vlcEngine.subtitleAudioHTTPErrorCount
    }
    private func noteSubtitleHealth(_ cue: DisplayCue,
                                    now: Double,
                                    dropped: Bool) {
        let key = "\(vlcEngine.lastSubtitleAudioSource)"
            + "/\(effectiveQuality)/\(controller.sourceLang)"
        if key != healthKey {
            flushSubtitleHealth(reason: "group-change")
            healthKey = key
            healthWindowStart = Date()
            healthFallbackBase =
                vlcEngine.subtitleAudioFallbackCount
            healthHTTPErrorBase =
                vlcEngine.subtitleAudioHTTPErrorCount
        }
        if dropped {
            healthDropped += 1
        } else if cue.start >= 0 {
            healthLags.append(now - cue.start)
        }
        let depth = displayQueueDepth
        healthQueueMax = max(healthQueueMax, depth)
        healthQueueBuckets[min(depth, 3)] += 1
        if healthLags.count >= 20 {
            flushSubtitleHealth(reason: "20-cues")
        } else if Date().timeIntervalSince(
                    healthWindowStart) >= 60,
                  !healthLags.isEmpty {
            flushSubtitleHealth(reason: "60s")
        }
    }
    private func logAligned(_ cue: DisplayCue, now: Double,
                            inPlace: Bool) {
        AppLog.write("subtitle", "subtitle aligned rawRangeStart=\(String(format: "%.1f", cue.rawStart)) estimatedStart=\(String(format: "%.1f", cue.start)) sentenceEnd=\(String(format: "%.1f", cue.end)) offset=\(String(format: "%.2f", cue.offset)) displayVlc=\(String(format: "%.1f", now)) lagSec=\(String(format: "%.1f", cue.start >= 0 ? now - cue.start : -1)) dropped=false provisional=\(!cue.final) inPlace=\(inPlace) queueDepth=\(displayQueueDepth) chars=\(cue.source.count) seq=\(cue.seq) \(subtitleDiagFields(cue, now: now))")
        if !inPlace {
            noteSubtitleHealth(cue, now: now, dropped: false)
        }
        // Build 103 original-tier diagnostics only (no
        // timing change: no global advance, HLS/JA pacing
        // 2.5 untouched). Attributes a late original cue
        // to clock offset vs audio streamStart vs source.
        if effectiveQuality == "original" {
            let raw = useVLC
                ? Double(vlcEngine.player.time.intValue) / 1000
                : -1
            AppLog.write("subtitle",
                "original subtitle diag quality=original kind=\(mediaKind(for: expectedPictureURL)) source=\(vlcEngine.lastSubtitleAudioSource) streamStart=\(String(format: "%.1f", vlcEngine.lastSubtitleAudioStartSec)) http=\(vlcEngine.lastSubtitleAudioHTTP.map(String.init) ?? "none") reason=\(vlcEngine.lastSubtitleAudioReason) vlcRaw=\(String(format: "%.1f", raw)) displayVlc=\(String(format: "%.1f", now)) rawDisplayDelta=\(String(format: "%.1f", raw - now)) estimatedStart=\(String(format: "%.1f", cue.start)) clockOffsetSec=\(String(format: "%.1f", cue.start >= 0 ? now - cue.start : -1)) offset=\(String(format: "%.2f", cue.offset)) provisional=\(!cue.final) queueDepth=\(displayQueueDepth)")
        }
    }
    private func logDropped(_ cue: DisplayCue, reason: String,
                            now: Double) {
        selfTest?.record(SelfTestPlaybackEvent(
            kind: .dropped, current: now, start: cue.start,
            end: cue.end, rawStart: cue.rawStart,
            lagSec: cue.start >= 0 ? now - cue.start : -1,
            provisional: !cue.final, final: cue.final,
            chars: cue.source.count, detail: "reason=\(reason)",
            source: vlcEngine.lastSubtitleAudioSource,
            quality: effectiveQuality,
            lang: controller.sourceLang,
            queueDepth: displayQueueDepth))
        AppLog.write("subtitle", "dropped subtitle reason=\(reason) rawRangeStart=\(String(format: "%.1f", cue.rawStart)) estimatedStart=\(String(format: "%.1f", cue.start)) sentenceEnd=\(String(format: "%.1f", cue.end)) offset=\(String(format: "%.2f", cue.offset)) displayVlc=\(String(format: "%.1f", now)) lagSec=\(String(format: "%.1f", cue.start >= 0 ? now - cue.start : -1)) provisional=\(!cue.final) queueDepth=\(displayQueueDepth) \(subtitleDiagFields(cue, now: now))")
        noteSubtitleHealth(cue, now: now, dropped: true)
    }
    /// Put a cue on screen now. Behind cues (clock past
    /// start+0.5) get no minimum display time and can be
    /// replaced immediately; not-behind cues keep the
    /// minimum reading time (build 31 anti-skip). In-place
    /// same-sentence updates keep the original shown-at so
    /// they never extend the hold against the next sentence.
    private func showCue(_ cue: DisplayCue, now: Double,
                         inPlace: Bool) {
        controller.translated = cue.text
        displayedCue = cue
        lastCueShownAt = Date()
        if !inPlace { displayShownAt = Date() }
        let behind = cue.start >= 0 && now > cue.start + 0.5
        // Build 104: a cue shown while >=2 more cues are
        // already queued gets no minimum either -- holding
        // it only serializes the backlog into late display
        // (queueDepth stayed at the cap under weak net).
        displayMinSec = behind || displayQueueDepth >= 1
            ? 0 : min(2.0, max(0.8, Double(cue.text.count) / 12.0))
        let firstCueWindow = seekFirstCueStartedAt.map {
            Date().timeIntervalSince($0) < 20
        } ?? false
        let belongsToSeek = cue.start < 0
            || cue.start >= seekFirstCueTarget - 2.5
        if firstCueWindow, !seekFirstCueShown, belongsToSeek {
            seekFirstCueShown = true
            let latencyMs = seekFirstCueStartedAt.map {
                Int(Date().timeIntervalSince($0) * 1000)
            } ?? -1
            AppLog.write("subtitle",
                "first-after-seek cue displayed provisional=\(!cue.final) latencyMs=\(latencyMs) sentenceDuration=\(String(format: "%.1f", max(0, cue.end - cue.start))) seekTarget=\(String(format: "%.1f", seekFirstCueTarget)) \(subtitleDiagFields(cue, now: now))")
        }
        if !cue.final {
            if !inPlace || (firstCueWindow && !seekFirstCueShown) {
                AppLog.write("subtitle",
                    "provisional displayed chars=\(cue.source.count) sentenceDuration=\(String(format: "%.1f", max(0, cue.end - cue.start))) firstAfterSeek=\(firstCueWindow && belongsToSeek) inPlace=\(inPlace)")
            }
            selfTest?.record(SelfTestPlaybackEvent(
                kind: .provisionalDisplayed, current: now,
                start: cue.start, end: cue.end,
                rawStart: cue.rawStart,
                lagSec: cue.start >= 0 ? now - cue.start : -1,
                provisional: true, final: false,
                inPlace: inPlace, chars: cue.source.count,
                detail: "firstAfterSeek=\(firstCueWindow && belongsToSeek) inPlace=\(inPlace)",
                source: vlcEngine.lastSubtitleAudioSource,
                quality: effectiveQuality,
                lang: controller.sourceLang,
                queueDepth: displayQueueDepth))
        }
        selfTest?.record(SelfTestPlaybackEvent(
            kind: .aligned, current: now, start: cue.start,
            end: cue.end, rawStart: cue.rawStart,
            lagSec: cue.start >= 0 ? now - cue.start : -1,
            provisional: !cue.final, final: cue.final,
            inPlace: inPlace, chars: cue.source.count,
            detail: "inPlace=\(inPlace) queueDepth=\(displayQueueDepth)",
            source: vlcEngine.lastSubtitleAudioSource,
            quality: effectiveQuality,
            lang: controller.sourceLang,
            queueDepth: displayQueueDepth))
        logAligned(cue, now: now, inPlace: inPlace)
    }

    private func presentTranslated(_ text: String, source: String,
                                   start: Double, end: Double,
                                   rawStart: Double, final: Bool,
                                   seq: Int = 0) {
        let cueIsCJK = ["ja", "zh", "yue", "ko"]
            .contains(controller.sourceLang)
        // Build 111/112 (real EN seek logs): first cue
        // after seek was held by the future gate while
        // pacing had already fed future audio (recovery
        // 7.7s), but gateHold -2.5 then showed it 1.3s
        // BEFORE the voice (estimatedStart 32.2, display
        // 30.9; Scott: first subtitle ahead of sound).
        // Show the first belonging cue at most 0.5s
        // before its estimated start; steady cues keep
        // their hold.
        let now = playbackClock()
        // Build 115: also reanchor a same-sentence update
        // of an already-shown reanchored first cue (its
        // raw stamp is still seconds in the future; left
        // alone it would queue behind its own provisional
        // and future-gate instead of replacing in place).
        let relatedFirstCue = ([displayedCue, pendingProvisional]
            .compactMap { $0 } + displayQueue).contains {
                $0.firstCue && $0.gen == controller.generation
                    && isRelatedSource($0.source, source)
            }
        let firstCue111 = (firstCuePending()
            && belongsToFirstCue(start)) || relatedFirstCue
        var cueStart = start
        var cueEnd = end
        if firstCue111 {
            (cueStart, cueEnd) = reanchoredFirstCueTiming(
                start: start, end: end, now: now,
                context: "present")
        }
        let cue = DisplayCue(text: text, source: source, start: cueStart,
                             end: cueEnd, rawStart: rawStart,
                             offset: controller.timingOffsetSec,
                             gen: controller.generation, final: final,
                             seq: seq,
                             gateHold: firstCue111 ? -0.5
                                 : (cueIsCJK ? -0.1 : 0.05),
                             firstCue: firstCue111)
        // (1) Same sentence as on screen: replace in place,
        // never queue (the build 32 serial-queue bug). This
        // covers provisional updates and the final landing.
        if let shown = displayedCue, isSameSentence(shown, cue),
           !controller.translated.isEmpty {
            // A provisional translation landing after the
            // final of the same sentence must not downgrade it.
            if shown.final, !cue.final {
                // Build 101: a provisional SENT before the
                // shown final is superseded by construction,
                // not a stale extension candidate; only a
                // provisional sent after the final (recognizer
                // kept going) can extend the sentence.
                if cue.seq > 0, shown.seq > 0, cue.seq < shown.seq {
                    logDropped(
                        cue,
                        reason: "provisional-superseded-by-final",
                        now: now)
                    return
                }
                // Build 97: a longer provisional continuation
                // of the same long sentence is newer evidence,
                // not stale, when the short final landed first
                // (build96: final chars=4, then provisional
                // chars=28/49 dropped, final chars=55 late).
                let extendsSentence = cue.source.count > shown.source.count
                    || cue.end > shown.end + 0.5
                let firstCueWindow = seekFirstCueStartedAt.map {
                    Date().timeIntervalSince($0) < 20
                } ?? false
                if extendsSentence,
                   firstCueWindow || cue.end - cue.start > 6 {
                    AppLog.write("subtitle",
                        "provisional extension accepted after-final chars=\(cue.source.count) shownChars=\(shown.source.count) sentenceDuration=\(String(format: "%.1f", max(0, cue.end - cue.start))) firstAfterSeek=\(firstCueWindow)")
                    showCue(cue, now: now, inPlace: true)
                    return
                }
                logDropped(cue,
                           reason: "stale-provisional-after-final",
                           now: now)
                return
            }
            if pendingProvisional.map({ isSameSentence($0, cue) }) == true {
                pendingProvisional = nil
            }
            showCue(cue, now: now, inPlace: true)
            return
        }
        // Same sentence still waiting: update it in its slot.
        if let pending = pendingProvisional,
           isSameSentence(pending, cue) {
            pendingProvisional = final ? nil : cue
            if final {
                displayQueue.append(cue)
                displayQueue.sort { $0.start < $1.start }
            }
            runDisplayQueue()
            return
        }
        if let i = displayQueue.firstIndex(where: {
            isSameSentence($0, cue)
        }) {
            if displayQueue[i].final, !cue.final {
                if cue.seq > 0, displayQueue[i].seq > 0,
                   cue.seq < displayQueue[i].seq {
                    logDropped(
                        cue,
                        reason: "provisional-superseded-by-final",
                        now: now)
                    return
                }
                let extendsSentence = cue.source.count
                    > displayQueue[i].source.count
                    || cue.end > displayQueue[i].end + 0.5
                let firstCueWindow = seekFirstCueStartedAt.map {
                    Date().timeIntervalSince($0) < 20
                } ?? false
                guard extendsSentence,
                      firstCueWindow || cue.end - cue.start > 6
                else {
                    logDropped(cue,
                               reason: "stale-provisional-after-final",
                               now: now)
                    return
                }
                AppLog.write("subtitle",
                    "provisional extension accepted queued-final chars=\(cue.source.count) sentenceDuration=\(String(format: "%.1f", max(0, cue.end - cue.start))) firstAfterSeek=\(firstCueWindow)")
            }
            displayQueue[i] = cue
            runDisplayQueue()
            return
        }
        if !final {
            // Provisional of a new sentence: single slot,
            // overwritten by the next provisional -- never a
            // queue of provisionals. Shown by runDisplayQueue
            // once due / minimum-display allows / behind.
            if let old = pendingProvisional {
                // Build 102: first-after-seek provisional is
                // shown before it may be overwritten; a newer
                // distinct provisional waits for its own
                // final/re-send instead of evicting it.
                let firstPending = !seekFirstCueShown
                    && (seekFirstCueStartedAt.map {
                        Date().timeIntervalSince($0) < 20
                    } ?? false)
                if firstPending {
                    logDropped(
                        cue,
                        reason: "provisional-held-first-cue",
                        now: now)
                    runDisplayQueue()
                    return
                }
                logDropped(old, reason: "provisional-superseded",
                           now: now)
            }
            pendingProvisional = cue
            runDisplayQueue()
            return
        }
        // Build 101: a final for a sentence already passed
        // on screen (newer cue shown, this sentence ended
        // before it started) must not queue behind the newer
        // cue and flash late / inflate queueDepth; it is
        // superseded. Counted separately from dropped
        // finals in the self-test, never hidden.
        if let shown = displayedCue, cue.start >= 0,
           shown.start >= 0, cue.start < shown.start - 0.5,
           cue.end > 0, cue.end <= shown.start + 1.0,
           !controller.translated.isEmpty {
            logDropped(cue, reason: "final-superseded-by-newer",
                       now: now)
            return
        }
        // Distinct final sentence: the only thing that queues.
        // A pending provisional of an older sentence is stale
        // once a newer final exists.
        if let pending = pendingProvisional,
           pending.start >= 0, cue.start > pending.start {
            logDropped(pending, reason: "provisional-superseded",
                       now: now)
            pendingProvisional = nil
        }
        displayQueue.append(cue)
        displayQueue.sort { $0.start < $1.start }
        // Build 104: overflow never drops a final. The old
        // cap-6 removeFirst was a dropped-final path exactly
        // when weak-net stalls saturated the queue
        // (queueDepth=6, dropped final=3 in the build-104
        // report). Expired provisionals queued in a final's
        // slot go first; finals are kept and drained in
        // order by runDisplayQueue (backlog drain, min-
        // duration exempt), so depth falls instead of the
        // oldest sentence silently vanishing. PCM picture-
        // held sync bounds how far recognition can race
        // ahead, so keeping finals cannot grow unboundedly
        // outside a seek/scrub (which clears the queue).
        if displayQueue.count > 6 {
            var kept: [DisplayCue] = []
            for queued in displayQueue {
                if !queued.final, kept.count >= 6 {
                    logDropped(queued,
                               reason: "queue-overflow-provisional",
                               now: now)
                } else {
                    kept.append(queued)
                }
            }
            displayQueue = kept
            if displayQueue.count > 6 {
                AppLog.write("subtitle",
                    "display queue backlog kept finals depth=\(displayQueueDepth)")
            }
        }
        runDisplayQueue()
    }

    private func runDisplayQueue() {
        guard pendingDisplayTask == nil else { return }
        pendingDisplaySeq += 1
        let seq = pendingDisplaySeq
        pendingDisplayTask = Task { [self] in
            while !Task.isCancelled {
                let done = await MainActor.run { () -> Bool in
                    guard pendingDisplaySeq == seq else { return true }
                    let now = playbackClock()
                    // Build 95: reload/downgrade/auto-recover
                    // bumps recognizer generation, but a cue
                    // already translated for the current
                    // position must survive and flush when
                    // picture held releases. Only stale cues
                    // (>6s behind clock) are dropped.
                    // Build 104: only stale PROVISIONALS are
                    // purged here. The old purge also removed
                    // finals >6s behind after a generation
                    // bump, silently (no dropped log/event) --
                    // a hidden dropped-final path. Finals are
                    // kept and drained in order below.
                    var keptQueue: [DisplayCue] = []
                    for queued in displayQueue {
                        if !queued.final,
                           queued.gen != controller.generation,
                           queued.start >= 0,
                           now > queued.start + 6 {
                            logDropped(
                                queued,
                                reason: "stale-provisional-gen",
                                now: now)
                        } else {
                            keptQueue.append(queued)
                        }
                    }
                    displayQueue = keptQueue
                    if let pending = pendingProvisional,
                       pending.gen != controller.generation,
                       pending.start >= 0,
                       now > pending.start + 6 {
                        logDropped(
                            pending,
                            reason: "stale-provisional-gen",
                            now: now)
                        pendingProvisional = nil
                    }
                    // Build 104: expired provisional skip. A
                    // pending provisional whose sentence has
                    // already ended on the picture clock and
                    // which a later final has overtaken is
                    // stale evidence, not a first display;
                    // showing it ahead of queued finals only
                    // delays them. Finals are never skipped.
                    if let pending = pendingProvisional,
                       pending.start >= 0,
                       now > pending.start + 0.5,
                       pending.end > 0,
                       now > pending.end + 0.5,
                       displayQueue.contains(where: {
                           $0.final && $0.start > pending.start
                       }) {
                        logDropped(
                            pending,
                            reason: "provisional-expired-backlog",
                            now: now)
                        pendingProvisional = nil
                    }
                    // Candidate = earliest final, unless the
                    // pending provisional starts earlier.
                    var cue: DisplayCue?
                    var cueIsProvisional = false
                    if let head = displayQueue.first {
                        cue = head
                    }
                    if let pending = pendingProvisional,
                       cue == nil || pending.start < cue!.start {
                        cue = pending; cueIsProvisional = true
                    }
                    guard var cue else { return true }
                    let seekInside = seekBaselineAt != nil
                        && cue.start <= seekSubtitleTarget
                        && (cue.end < 0
                            || seekSubtitleTarget <= cue.end + 1)
                    let behind = cue.start >= 0
                        && now > cue.start + 0.5
                    // Backlog: >=2 behind cues waiting.
                    // Build 104: drain EARLIEST first, never
                    // drop intermediate finals. The old
                    // latest-only branch (backlog-intermediate)
                    // was a dropped-final path under weak-net
                    // stalls, and build 102's earliest-first
                    // exemption covered only the first
                    // post-seek cue. Each drained cue gets a
                    // 0.25s floor (poll is 80ms) so finals
                    // flash readably in order and queueDepth
                    // falls one per floor instead of staying
                    // pinned at the cap; min-duration and the
                    // future gate do not apply to behind cues.
                    // Build 115: never display expired cues
                    // after a clock jump (cue end >3s behind
                    // picture clock = stale speech).
                    let expiredCount = displayQueue.filter {
                        $0.end > 0 && now - $0.end > 3
                    }.count + ((pendingProvisional.map {
                        $0.end > 0 && now - $0.end > 3
                    } ?? false) ? 1 : 0)
                    if expiredCount > 0 {
                        displayQueue.removeAll {
                            $0.end > 0 && now - $0.end > 3
                        }
                        if let pending = pendingProvisional,
                           pending.end > 0,
                           now - pending.end > 3 {
                            pendingProvisional = nil
                        }
                        AppLog.write("subtitle",
                            "display gate reason=expired-cue-dropped count=\(expiredCount) clock=\(String(format: \"%.1f\", now)) queueDepth=\(displayQueueDepth)")
                        if displayQueue.isEmpty
                            && pendingProvisional == nil {
                            return true
                        }
                        // Candidate itself was expired and
                        // removed: re-poll for the next cue
                        // instead of showing the stale one.
                        if cue.end > 0, now - cue.end > 3 {
                            return false
                        }
                    }
                    // Build 115 future-gate backstop: the
                    // first cue after seek/restart is never
                    // future-held (picture may be frozen at
                    // the landing point while pacing already
                    // fed its speech; holding it meant the
                    // next seek cleared it unseen). Reanchor
                    // a far-future stamp to the clock and
                    // write it back to its container.
                    let candidateFirstCue = cue.firstCue
                        || (firstCuePending()
                            && belongsToFirstCue(cue.start))
                    if candidateFirstCue, cue.start > now + 0.5 {
                        (cue.start, cue.end) =
                            reanchoredFirstCueTiming(
                                start: cue.start, end: cue.end,
                                now: now, context: "display-gate")
                        cue.firstCue = true
                        if cueIsProvisional {
                            pendingProvisional = cue
                        } else if let idx = displayQueue
                            .firstIndex(where: {
                                $0.seq == cue.seq
                            }) {
                            displayQueue[idx] = cue
                        }
                    }
                    let behindFinals = displayQueue.filter {
                        $0.start >= 0 && now > $0.start + 0.5
                    }
                    let provisionalBehind = pendingProvisional.map {
                        $0.start >= 0 && now > $0.start + 0.5
                    } ?? false
                    let backlogDepth = displayQueueDepth
                    let pictureHeldNow =
                        vlcEngine.subtitleAudioBox.isPictureHeld
                    let firstCueExempt = candidateFirstCue
                    if behindFinals.count
                        + (provisionalBehind ? 1 : 0) >= 2 {
                        let shownElapsed = Date()
                            .timeIntervalSince(displayShownAt)
                        if let shown = displayedCue,
                           shown.start >= 0,
                           now > shown.start + 0.5,
                           shownElapsed < 0.25,
                           !controller.translated.isEmpty {
                            return false // drain floor
                        }
                        var earliest: DisplayCue?
                        var earliestIsProvisional = false
                        if let head = behindFinals.first {
                            earliest = head
                        }
                        if provisionalBehind,
                           let pending = pendingProvisional,
                           earliest == nil
                            || pending.start < earliest!.start {
                            earliest = pending
                            earliestIsProvisional = true
                        }
                        if let earliest {
                            if earliestIsProvisional {
                                pendingProvisional = nil
                            } else if let idx = displayQueue
                                .firstIndex(where: {
                                    $0.seq == earliest.seq
                                        && $0.start
                                            == earliest.start
                                }) {
                                displayQueue.remove(at: idx)
                            }
                            AppLog.write("subtitle",
                                "display gate reason=backlog-drain firstCueExempt=\(firstCueExempt) provisional=\(!earliest.final) pictureHeld=\(pictureHeldNow) queueDepth=\(displayQueueDepth)")
                            showCue(earliest, now: now,
                                    inPlace: false)
                            return displayQueue.isEmpty
                                && pendingProvisional == nil
                        }
                    }
                    // Minimum reading time protects the cue on
                    // screen only when the next cue is NOT
                    // behind and the shown cue is not itself
                    // provisional (build 31 anti-skip, without
                    // the build 32 serial delay).
                    let shownIsProvisional =
                        displayedCue.map { !$0.final } ?? false
                    // Build 101: a due cue (clock reached its
                    // start) waives the rest of the minimum
                    // once the shown cue had 0.8s; holding due
                    // cues for the full minimum built queue
                    // depth behind catch-up bursts.
                    let shownElapsed = Date()
                        .timeIntervalSince(displayShownAt)
                    // Build 104 min-duration exemption: any
                    // backlog (>=2 queued) or a due cue while
                    // the picture is held (its speech is at
                    // the frozen frame already) waives the
                    // minimum outright. Non-backlog steady
                    // display keeps build 101's 0.8s rule.
                    let dueWaivesMin = cue.start >= 0
                        && now >= cue.start
                        && (shownElapsed >= 0.8
                            || backlogDepth >= 2
                            || pictureHeldNow)
                    if shownElapsed < displayMinSec,
                       !dueWaivesMin, backlogDepth < 2,
                       !seekInside, !behind, !shownIsProvisional,
                       !candidateFirstCue,
                       !controller.translated.isEmpty {
                        if seekFirstCueStartedAt.map({
                            Date().timeIntervalSince($0) < 20
                        }) ?? false,
                           lastDisplayGateLogKey != "min|\(!cue.final)" {
                            lastDisplayGateLogKey = "min|\(!cue.final)"
                            AppLog.write("subtitle",
                                "display gate reason=min-duration provisional=\(!cue.final) sentenceDuration=\(String(format: "%.1f", max(0, cue.end - cue.start)))")
                        }
                        return false
                    }
                    // Build 102: future hold per cue gateHold
                    // (non-CJK start+0.25, CJK start-0.1),
                    // captured at creation; with the +0.65
                    // estimate offset this targets steady
                    // median ~0 instead of -0.23.
                    // Build 104: a DUE cue (clock reached its
                    // start) with a backlog behind it waives
                    // only the remaining gateHold (<=0.25s,
                    // backlog-only, not a global advance);
                    // a not-yet-due cue still waits for its
                    // start. While the picture is held the
                    // gate never goes negative, so no cue
                    // shows ahead of the frozen frame.
                    let gateWaivedBacklog = backlogDepth >= 2
                        && cue.start >= 0 && now >= cue.start
                    let effectiveGateHold = pictureHeldNow
                        ? max(cue.gateHold, 0) : cue.gateHold
                    if cue.start >= 0, !seekInside,
                       !gateWaivedBacklog, !candidateFirstCue,
                       now < cue.start + effectiveGateHold {
                        if seekFirstCueStartedAt.map({
                            Date().timeIntervalSince($0) < 20
                        }) ?? false,
                           lastDisplayGateLogKey != "future|\(!cue.final)" {
                            lastDisplayGateLogKey = "future|\(!cue.final)"
                            AppLog.write("subtitle",
                                "display gate reason=future provisional=\(!cue.final) gateHold=\(String(format: "%.2f", cue.gateHold)) sentenceDuration=\(String(format: "%.1f", max(0, cue.end - cue.start))) candidateStart=\(String(format: "%.1f", cue.start)) clock=\(String(format: "%.1f", now)) lastCueAgeSec=\(String(format: "%.1f", Date().timeIntervalSince(lastCueShownAt))) queueDepth=\(displayQueueDepth) deferred=\(deferredTranslations.count)")
                        }
                        return false // future: wait for its start
                    }
                    if cueIsProvisional {
                        pendingProvisional = nil
                    } else {
                        displayQueue.removeFirst()
                    }
                    showCue(cue, now: now, inPlace: false)
                    if seekBaselineAt != nil,
                       Date().timeIntervalSince(seekBaselineAt!) > 20 {
                        seekBaselineAt = nil
                    }
                    return displayQueue.isEmpty
                        && pendingProvisional == nil
                }
                if done { break }
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            await MainActor.run {
                if pendingDisplaySeq == seq { pendingDisplayTask = nil }
            }
            // Cues may have arrived while finishing.
            await MainActor.run {
                if !displayQueue.isEmpty
                    || pendingProvisional != nil {
                    runDisplayQueue()
                }
            }
        }
    }

    private func clearDisplayQueue() {
        displayQueue = []
        displayedCue = nil
        pendingProvisional = nil
        deferredTranslations = []
        pendingDisplayTask?.cancel(); pendingDisplayTask = nil
        pendingDisplaySeq += 1
        displayMinSec = 0
        // Build 115 continuous-seek isolation: abandon
        // every translation seq issued so far (pending +
        // in-flight) and cancel scheduled retries/gate
        // re-sends, so only the latest generation can
        // land after this clear. The next send gets a
        // higher seq and a fresh displayGen.
        abandonedTranslationSeq = max(
            abandonedTranslationSeq,
            pendingTranslationSeq, translationInFlightSeq)
        consumedTranslationSeq = max(
            consumedTranslationSeq, pendingTranslationSeq)
        pendingTranslationText = ""
        pendingTranslationFirstCue = false
        translationRetryTask?.cancel()
        translationRetryTask = nil
        retainedTranslationRetryText = ""
        provisionalGateRetryTask?.cancel()
        provisionalGateRetryTask = nil
        lastProvisionalSentText = ""
    }

    /// Build 103 scrub isolation for the display layer:
    /// clear EVERY cue container (queue, on-screen,
    /// pending provisional, deferred translations), cancel
    /// the display task, invalidate the pending translation
    /// slot, and bump the display generation so in-flight
    /// translations from the old position are dropped on
    /// landing. Counts are logged so the clear is provable
    /// in the exported log.
    private func clearSubtitleDisplayState(reason: String) {
        let queued = displayQueue.count
        let shown = displayedCue == nil ? 0 : 1
        let provisional = pendingProvisional == nil ? 0 : 1
        let deferred = deferredTranslations.count
        subtitleDisplayGeneration += 1
        clearDisplayQueue()
        firstCueTranslationFailures = 0
        lastSent = ""
        pendingTranslationText = ""
        pendingTranslationFirstCue = false
        consumedTranslationSeq = pendingTranslationSeq
        AppLog.write("subtitle",
            "subtitle display clear reason=\(reason) gen=\(subtitleDisplayGeneration) queued=\(queued) shown=\(shown) provisional=\(provisional) deferred=\(deferred)")
    }

    private func sendForTranslation(
        _ text: String, final: Bool,
        startOverride: Double? = nil,
        endOverride: Double? = nil,
        rawOverride: Double? = nil
    ) {
        // Final re-send of the same text is allowed: it replaces
        // the provisional translation with the sentence translation.
        let key = (final ? "F:" : "P:") + text
        guard key != lastSent else { return }
        lastSent = key
        translationSendSeq += 1
        var itemStart = startOverride
            ?? controller.originalAudioStart
        var itemEnd = endOverride ?? controller.originalAudioEnd
        // Build 115: first cue (provisional or final)
        // timing snapshot is clamped at send time too, so
        // a retained/retry/deferred copy never carries
        // the far-future stamp into the display queue.
        let isFirstCue = firstCuePending()
            && belongsToFirstCue(itemStart)
        if isFirstCue {
            (itemStart, itemEnd) = reanchoredFirstCueTiming(
                start: itemStart, end: itemEnd,
                now: playbackClock(), context: "send")
        }
        let item = DeferredTranslation(
            text: text, final: final,
            start: itemStart,
            end: itemEnd,
            rawStart: rawOverride
                ?? controller.originalRawRangeStart,
            seq: translationSendSeq,
            firstCue: isFirstCue,
            displayGen: subtitleDisplayGeneration,
            gen: controller.generation)
        // Build 101: never overwrite an unconsumed final in
        // the session's single pending slot. Queue behind it
        // (finals FIFO; one deferred provisional, latest
        // wins) and drain as translations land.
        // Build 115: "busy" also covers a translation
        // already inside session.translate (snapshot taken,
        // consumed == its seq). Dispatching over it
        // invalidated the session config and cancelled
        // that final (17:18 log failure churn); every send
        // now defers behind the in-flight one and drains
        // in order. An abandoned in-flight seq (seek
        // clear) does not block the latest generation.
        let translationBusy =
            (pendingTranslationSeq > consumedTranslationSeq
                && !pendingTranslationText.isEmpty)
            || (translationInFlightSeq != 0
                && translationInFlightSeq
                    > abandonedTranslationSeq)
        if translationBusy {
            if final {
                deferredTranslations.append(item)
                // Build 104: queue-full never drops a final.
                // The old cap-4 removeFirst discarded the
                // oldest deferred final exactly in the
                // weak-net burst that created the backlog.
                // Deferred provisionals go first; finals are
                // kept (final-priority drain below empties
                // the queue one session round-trip at a
                // time, and scrub/seek clears it).
                if deferredTranslations.count > 4 {
                    var kept: [DeferredTranslation] = []
                    for queued in deferredTranslations {
                        if !queued.final, !queued.firstCue,
                           kept.count >= 4 {
                            AppLog.write("translate",
                                "deferred provisional dropped queue-full chars=\(queued.text.count) seq=\(queued.seq)")
                        } else {
                            kept.append(queued)
                        }
                    }
                    deferredTranslations = kept
                    if deferredTranslations.count > 4 {
                        AppLog.write("translate",
                            "deferred backlog kept finals depth=\(deferredTranslations.count)")
                    }
                }
            } else if !item.firstCue,
                      deferredTranslations.contains(
                        where: { $0.final }) {
                // Build 104: a provisional arriving while
                // finals are already deferred is expired
                // evidence -- its own final will follow, and
                // spending a serial session slot on it only
                // delays every queued final. Skip it.
                AppLog.write("translate",
                    "deferred provisional skipped final-backlog chars=\(text.count) depth=\(deferredTranslations.count) seq=\(item.seq)")
                return
            } else {
                deferredTranslations.removeAll { !$0.final && !$0.firstCue }
                deferredTranslations.append(item)
            }
            AppLog.write("translate",
                "deferred behind final chars=\(text.count) final=\(final) depth=\(deferredTranslations.count) seq=\(item.seq)")
            return
        }
        dispatchTranslation(item)
    }

    private func dispatchTranslation(_ item: DeferredTranslation) {
        pendingTranslationSentAt = Date()
        pendingTranslationStart = item.start
        pendingTranslationEnd = item.end
        pendingTranslationRawStart = item.rawStart
        pendingTranslationText = item.text
        pendingTranslationRevision = controller.sentenceRevision
        pendingTranslationFinal = item.final
        pendingTranslationSeq = item.seq
        pendingTranslationFirstCue = item.firstCue
        pendingTranslationDisplayGen = item.displayGen
        // Build 115: generation captured at dispatch, not
        // at session-task snapshot (a task starting after
        // a restart used to snapshot the NEW generation
        // for an OLD text and pass the stale check).
        // Deferred survival across auto-recover keeps the
        // current generation: same position, same cue.
        pendingTranslationControllerGen = controller.generation
        if !needsTranslation(controller.sourceLang) {
            // Same script: show original (中文原声→简体 / 粤语→繁体).
            consumedTranslationSeq = max(
                consumedTranslationSeq, item.seq)
            presentTranslated(item.text, source: item.text,
                              start: item.start, end: item.end,
                              rawStart: item.rawStart,
                              final: item.final, seq: item.seq)
            drainDeferredTranslations()
            return
        }
        // Repeated phrase: serve from cache, no session round-trip.
        let cacheKey = "\(controller.sourceLang)|\(targetLanguage)|\(item.text)"
        if let cached = translationCache[cacheKey] {
            AppLog.write("translate", "cache hit chars=\(item.text.count) final=\(item.final) latencyMs=0")
            consumedTranslationSeq = max(
                consumedTranslationSeq, item.seq)
            presentTranslated(cached, source: item.text,
                              start: item.start, end: item.end,
                              rawStart: item.rawStart,
                              final: item.final, seq: item.seq)
            drainDeferredTranslations()
            return
        }
        #if canImport(Translation)
        if translationConfig == nil || translationLang != controller.sourceLang {
            translationLang = controller.sourceLang
            translationConfig = makeTranslationConfig(lang: controller.sourceLang)
        } else { translationConfig?.invalidate() }
        // Build 113: a hung session must not wedge every
        // deferred final behind it (tail cue stuck).
        // 4s unconsumed -> retrigger session; 8s -> abandon
        // this seq and drain deferred finals. Late results
        // for abandoned seqs are dropped on landing.
        // Build 115: the watchdog also covers a snapshot
        // already inside session.translate (in-flight),
        // since sends now serialize behind it; abandoning
        // clears in-flight so the queue drains, and the
        // failure/retry path retains the cue if the
        // retrigger cancels it.
        let watchdogSeq = item.seq
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard pendingTranslationSeq == watchdogSeq,
                  consumedTranslationSeq < watchdogSeq
                    || translationInFlightSeq == watchdogSeq
            else { return }
            AppLog.write("translate",
                "translation stuck watchdog retrigger seq=\(watchdogSeq) deferred=\(deferredTranslations.count) lastCueAgeSec=\(String(format: "%.1f", Date().timeIntervalSince(lastCueShownAt)))")
            // In-flight: do not cancel a merely slow
            // session at 4s; only an unconsumed slot is
            // retriggered. At 8s in-flight is cancelled
            // and the failure path retains/retries it.
            if translationInFlightSeq != watchdogSeq {
                translationConfig?.invalidate()
            }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard pendingTranslationSeq == watchdogSeq,
                  consumedTranslationSeq < watchdogSeq
                    || translationInFlightSeq == watchdogSeq
            else { return }
            if translationInFlightSeq == watchdogSeq {
                AppLog.write("translate",
                    "translation stuck watchdog cancel-inflight seq=\(watchdogSeq) deferred=\(deferredTranslations.count)")
                translationConfig?.invalidate()
                try? await Task.sleep(
                    nanoseconds: 2_000_000_000)
                guard translationInFlightSeq == watchdogSeq
                else { return }
                // Cancellation produced no landing: abandon
                // and retain the cue for fast retry.
                abandonedTranslationSeq = max(
                    abandonedTranslationSeq, watchdogSeq)
                translationInFlightSeq = 0
                if !pendingTranslationText.isEmpty,
                   pendingTranslationDisplayGen
                    == subtitleDisplayGeneration {
                    scheduleTranslationRetry(
                        DeferredTranslation(
                            text: pendingTranslationText,
                            final: pendingTranslationFinal,
                            start: pendingTranslationStart,
                            end: pendingTranslationEnd,
                            rawStart: pendingTranslationRawStart,
                            seq: watchdogSeq,
                            firstCue: pendingTranslationFirstCue,
                            displayGen: pendingTranslationDisplayGen,
                            gen: controller.generation),
                        attempt: firstCueTranslationFailures + 1)
                }
                drainDeferredTranslations()
                return
            }
            abandonedTranslationSeq = max(
                abandonedTranslationSeq, watchdogSeq)
            consumedTranslationSeq = max(
                consumedTranslationSeq, watchdogSeq)
            AppLog.write("translate",
                "translation stuck watchdog abandon seq=\(watchdogSeq) deferred=\(deferredTranslations.count) lastCueAgeSec=\(String(format: "%.1f", Date().timeIntervalSince(lastCueShownAt)))")
            drainDeferredTranslations()
        }
        #else
        // No translation session on this OS: do not wedge
        // the deferred queue behind an unconsumed final.
        consumedTranslationSeq = max(
            consumedTranslationSeq, item.seq)
        drainDeferredTranslations()
        #endif
    }

    /// Dispatch the next deferred translation, if any. A
    /// deferred provisional whose sentence has completed or
    /// moved on is dropped here (logged), never sent.
    private func drainDeferredTranslations() {
        // Build 115: never dispatch over an unconsumed
        // pending slot or an in-flight translation (the
        // failure path used to retry-dispatch and then
        // drain over it, cancelling the retry). Abandoned
        // in-flight seqs (seek clear) do not block.
        if (pendingTranslationSeq > consumedTranslationSeq
                && !pendingTranslationText.isEmpty)
            || (translationInFlightSeq != 0
                && translationInFlightSeq
                    > abandonedTranslationSeq) {
            return
        }
        while !deferredTranslations.isEmpty {
            // Build 104 final priority: dispatch the
            // earliest deferred FINAL before any deferred
            // provisional. FIFO let a stale provisional
            // consume the serial session slot ahead of
            // finals that were already complete, building
            // the very backlog that dropped finals.
            let pick = deferredTranslations.firstIndex(
                where: { $0.final }) ?? 0
            var next = deferredTranslations.remove(at: pick)
            if next.displayGen != subtitleDisplayGeneration {
                AppLog.write("translate",
                    "deferred dropped stale-display-gen chars=\(next.text.count) seq=\(next.seq) gen=\(next.displayGen) current=\(subtitleDisplayGeneration)")
                continue
            }
            if !next.final, !next.firstCue,
               controller.originalIsFinal
                || !isRelatedSource(controller.original,
                                    next.text)
                || (next.start >= 0
                    && playbackClock() > next.start + 6) {
                // Superseded, or expired on the picture
                // clock (>6s behind): never spend a session
                // slot on it ahead of finals.
                AppLog.write("translate",
                    "deferred provisional dropped superseded chars=\(next.text.count) seq=\(next.seq)")
                continue
            }
            // Build 115: a deferred provisional that waited
            // behind an in-flight translation dispatches
            // with the latest related recognizer text, not
            // the stale shorter snapshot.
            if !next.final, !controller.original.isEmpty,
               !controller.originalIsFinal,
               controller.original != next.text,
               isRelatedSource(controller.original, next.text) {
                next.text = controller.original
                if next.firstCue {
                    (next.start, next.end) =
                        reanchoredFirstCueTiming(
                            start: controller.originalAudioStart,
                            end: controller.originalAudioEnd,
                            now: playbackClock(),
                            context: "deferred-provisional")
                }
            }
            dispatchTranslation(next)
            return
        }
    }

    /// Build 115 translation-failure retention: the failed
    /// cue is kept (text + timing + firstCue + displayGen)
    /// and retried fast with bounded backoff; the original
    /// text is never presented while translation is on.
    /// A seek/clear cancels the task and bumps displayGen,
    /// so a retry from an old position can never land --
    /// only the latest generation retries. If the session
    /// is busy at fire time the retry re-queues at the
    /// front of the deferred list instead of overwriting
    /// the pending slot.
    private func scheduleTranslationRetry(
        _ item: DeferredTranslation, attempt: Int
    ) {
        guard attempt >= 1, attempt <= 5,
              item.displayGen == subtitleDisplayGeneration,
              !item.text.isEmpty else {
            if attempt > 5 {
                AppLog.write("translate",
                    "translation retry exhausted chars=\(item.text.count) final=\(item.final) attempts=\(attempt - 1) retained=false")
                retainedTranslationRetryText = ""
                firstCueTranslationFailures = 0
            }
            return
        }
        retainedTranslationRetryText = item.text
        let delayMs = [120, 300, 600, 1000, 1500][attempt - 1]
        AppLog.write("translate",
            "translation retry scheduled chars=\(item.text.count) final=\(item.final) attempt=\(attempt) delayMs=\(delayMs) firstCue=\(item.firstCue) retained=true")
        translationRetryTask?.cancel()
        let gen = item.displayGen
        translationRetryTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(delayMs) * 1_000_000)
            guard !Task.isCancelled,
                  gen == subtitleDisplayGeneration else { return }
            var retry = item
            translationSendSeq += 1
            retry.seq = translationSendSeq
            retry.gen = controller.generation
            // Dedupe must not block the retry, and a later
            // identical send must not duplicate it.
            lastSent = (retry.final ? "F:" : "P:") + retry.text
            let busy =
                (pendingTranslationSeq > consumedTranslationSeq
                    && !pendingTranslationText.isEmpty)
                || (translationInFlightSeq != 0
                    && translationInFlightSeq
                        > abandonedTranslationSeq)
            if busy {
                deferredTranslations.insert(retry, at: 0)
                AppLog.write("translate",
                    "translation retry deferred busy chars=\(retry.text.count) seq=\(retry.seq) depth=\(deferredTranslations.count)")
            } else {
                dispatchTranslation(retry)
            }
        }
    }

    // MARK: AI 字幕 menu (matches system AI subtitles sheet)
    private func langName(_ lang: String) -> String {
        AISubtitleLanguage.name(for: lang)
    }
    /// Languages enabled in 设置 › AI 字幕 (canonical order).
    private var enabledSubtitleLanguages: [String] {
        // Only languages downloaded AND checked (已启用) in
        // 设置 › AI 字幕 show in the player menu (user
        // 2026-12-22). Downloaded-but-unchecked and
        // checked-but-not-downloaded both stay hidden; before
        // statuses load, checked languages show so the menu is
        // never empty on first open.
        var enabled = Set(aiSubtitleLanguages.split(separator: ",").map(String.init))
        if enabled.contains("zh-Hans") || enabled.contains("zh-Hant") { enabled.insert("zh") }
        let ordered = AISubtitleLanguage.all.map(\.id).filter { lang in
            guard enabled.contains(lang) else { return false }
            guard let status = modelStatuses[lang] else { return true }
            return status.isReady || (controller.enabled && controller.sourceLang == lang)
        }
        return ordered
    }
    /// 自动辨识 row: always shown for every source (single
    /// global switch model). 资源库 language follows the
    /// server-issued rules; other sources (SMB/本机档案)
    /// use the audio probe.
    /// 自动辨识: west -> English, asia -> Japanese (actor/studio
    /// classification already baked into item.region by the scrape).
    private func autoLang(for it: PlaylistItem) -> String {
        if it.region == "asia" { return "ja" }
        if it.region == "west" { return "en" }
        let path = it.url.path.removingPercentEncoding ?? it.url.path
        if path.contains("/亚洲/") { return "ja" }
        if path.contains("/欧美/") { return "en" }
        if it.title.range(of: "[\u{3040}-\u{30ff}]", options: .regularExpression) != nil { return "ja" }
        return "en"
    }
    private var effectiveLang: String {
        if let manualLang { return manualLang }
        if let probeLockedLang { return probeLockedLang }
        return autoLang(for: item)
    }
    /// Build 34 model (user): 默认开启翻译 is the global
    /// switch for every source. 资源库 (server item, rel set)
    /// language follows the server-issued rules and never
    /// probes; every other source (SMB/本机档案/…) judges
    /// language from the audio (ja/en probe). Manual pick/off
    /// always win.
    private var isServerItem: Bool { item.rel != nil }
    /// Non-server item whose language the probe has not locked.
    private var audioProbing: Bool {
        !isServerItem
            && manualLang == nil && probeLockedLang == nil
    }
    private var subtitlesOnUI: Bool {
        controller.enabled || !pregenCues.isEmpty
            || (!manualOff && defaultTranslateEnabled)
    }
    private var targetName: String { targetLanguage == "zh-Hant" ? "繁体中文" : "简体中文" }
    /// No translation session needed when source script == target
    /// (中文原声→简体, 粤语→繁体 show the original directly;
    /// 中文原声→繁体 goes through zh-Hans→zh-Hant translation).
    private func needsTranslation(_ lang: String) -> Bool {
        AIModelStatus.translationSourceId(for: lang) != targetLanguage
    }
    #if canImport(Translation)
    private func makeTranslationConfig(lang: String) -> TranslationSession.Configuration {
        TranslationSession.Configuration(
            source: Locale.Language(identifier: AIModelStatus.translationSourceId(for: lang)),
            target: Locale.Language(identifier: targetLanguage))
    }
    #endif

    // MARK: dd subtitle panel (Scott 2026-12-24)
    /// Bottom frosted panel, three pages switched in
    /// place: main rows / AI 字幕 / 字幕设定. Mapping:
    /// 字幕 row = on/off status, 副字幕 = 原文对照,
    /// AI 字幕 = existing menu (toggle, target, pregen,
    /// recognition languages), 字幕设定 = style panel.
    /// No 搜寻字幕 row: 源库 has no online subtitle search.
    @ViewBuilder
    // MARK: - Build 57 floating panels (选集/报告/详情/模型)
    // 同字幕设定浮动毛玻璃，替代全屏 sheet；详情/选集两档
    // （上拉全屏、下拉缩回），报告/模型浮动一档。

    @State private var detailAtTop = true



    // MARK: - 选项浮动面板（Scott 13:59 不用原生）
    /// 统一选项行：图标 + 名称 + 灰副标 + 勾选/箭头，
    /// 与大面积面板同毛玻璃风格，44pt+ 触控。
    private func optionRow(icon: String? = nil,
                           title: String,
                           subtitle: String? = nil,
                           checked: Bool = false,
                           chevron: Bool = false,
                           destructive: Bool = false,
                           disabled: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button {
            tapHaptic(); action()
        } label: {
            HStack(spacing: 12) {
                if let icon {
                    Image(systemName: icon).font(.title3)
                        .foregroundColor(destructive ? .red
                                         : checked ? AppTheme.accent
                                         : .primary)
                        .frame(width: 26)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body)
                        .foregroundColor(destructive ? .red
                                         : checked ? .white
                                         : .primary)
                    if let subtitle {
                        Text(subtitle).font(.caption)
                            .foregroundColor(checked
                                ? .white.opacity(0.75)
                                : .secondary)
                    }
                }
                Spacer()
                if checked {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundColor(AppTheme.accent)
                }
                if chevron {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 52)
            .background(checked ? Color.panelSelection
                                : .clear,
                        in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
            .opacity(disabled ? 0.4 : 1)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    private func closeOptionPanel() {
        withAnimation(chromeAnimation) { optionPanel = nil }
    }

    /// 更多选单顶部轮换入口：与顶栏槽位同动作同图标，
    /// 只是位置在选单里（适配开适配面板、投屏开系统
    /// 路由选择器、小窗手动启动不受退后台开关限制）。
    @ViewBuilder
    private func moreTopEntry(_ action: String) -> some View {
        Button {
            tapHaptic()
            switch action {
            case "airplay":
                closeOptionPanel()
                presentRoutePicker()
            case "pip":
                guard PiPManager.shared.isSupported else {
                    announce("小窗不支持"); return
                }
                closeOptionPanel()
                manualPiPToggle()
            default:
                withAnimation(chromeAnimation) {
                    optionPanel = .aspect
                }
            }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: action == "airplay"
                      ? "airplayvideo"
                      : action == "pip" ? "pip.enter"
                      : aspectSymbol)
                    .font(.title2)
                    .foregroundColor(.primary)
                Text(action == "airplay" ? "投屏"
                     : action == "pip" ? "小窗" : "画面适配")
                    .font(.subheadline)
                    .foregroundColor(.primary)
                Text(action == "airplay"
                     ? (airPlayActive ? "已连接" : "未连接")
                     : action == "pip"
                     ? (PiPManager.shared.isSupported
                        ? "画中画" : "不支持")
                     : aspectModeLabel)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 76)
            .contentShape(Rectangle())
            .opacity(action == "pip"
                     && !PiPManager.shared.isSupported
                     ? 0.4 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action == "airplay" ? "投屏"
                            : action == "pip" ? "小窗播放"
                            : "画面适配")
        .accessibilityValue(action == "airplay"
                            ? (airPlayActive ? "已连接" : "未连接")
                            : action == "pip"
                            ? (PiPManager.shared.isSupported
                               ? "画中画" : "不支持")
                            : aspectModeLabel)
    }

    /// … 更多选单：缩窄约屏宽 58%、右边缘与 … 对齐、
    /// 从 … 下方浮出。顶部两项与顶栏槽位轮换（剩下
    /// 两个）、五星居中、
    /// 影片详情/报告问题行（dd 式，build 57 设计）。
    private var morePanel: some View {
        FloatingPanel(title: "更多选单",
                      maxWidth: 320, widthFraction: 0.58,
                      trailingAnchored: true, topAnchored: true,
                      anchorFrame: moreButtonFrame,
                      preferredContentHeight: 264,
                      onClose: { optionPanel = nil }) {
            ScrollView {
                VStack(spacing: 0) {
                    // 轮换（Scott 2026-12-24 16:13「这里
                    // 长按选择后...里面要跟着轮换」）：
                    // 顶栏槽位选谁，选单顶部就显示剩下
                    // 两个，适配/投屏/小窗三者不重复。
                    // 「投屏入口」开关仍只管选单里的投屏。
                    HStack(spacing: 0) {
                        // 槽位被设置隐藏时按适配占用算，
                        // 选单恢复投屏+小窗，不丢入口。
                        ForEach(["aspect", "airplay", "pip"]
                                    .filter { $0 != (playerShowAspect
                                        ? topSlotAction : "aspect")
                                        && ($0 != "airplay"
                                            || playerShowAirPlay) },
                                id: \.self) { action in
                            moreTopEntry(action)
                        }
                    }
                    HStack(spacing: 4) {
                        ForEach(1...5, id: \.self) { star in
                            Button {
                                tapHaptic(); setRating(star)
                                announce(rating == 0
                                         ? "已清除评分"
                                         : "已评\(rating)星")
                            } label: {
                                Image(systemName: star <= rating
                                      ? "star.fill" : "star")
                                    .font(.title3)
                                    .foregroundColor(star <= rating
                                        ? Color(red: 0.96,
                                                green: 0.71,
                                                blue: 0.01)
                                        : .secondary)
                                    .frame(width: 40, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(star) 星")
                            .accessibilityAddTraits(
                                rating == star ? .isSelected : [])
                        }
                    }
                    .frame(maxWidth: .infinity)
                    Divider().padding(.horizontal, 20)
                    if isServerItem(item) {
                        optionRow(icon: "speedometer",
                                  title: "码率",
                                  subtitle: qualityMenuSubtitle,
                                  chevron: true) {
                            withAnimation(chromeAnimation) {
                                optionPanel = .quality
                            }
                        }
                    }
                    optionRow(icon: "info.circle",
                              title: "影片详情",
                              chevron: true) {
                        closeOptionPanel()
                        withAnimation(chromeAnimation) {
                            showVideoDetail = true
                        }
                    }
                    // 报告问题 posts to the server repair
                    // queue keyed by rel; album/local/SMB
                    // items have no rel, so the row is
                    // hidden rather than faking a submit.
                    if item.rel != nil {
                    optionRow(icon: "exclamationmark.bubble",
                              title: "报告问题",
                              chevron: true) {
                        closeOptionPanel()
                        withAnimation(chromeAnimation) {
                            showReport = true
                        }
                    }
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    /// 画面适配：模式勾选行 + 画面比例展开行，
    /// 从顶栏适配按钮下方浮出、缩窄靠右。
    private var aspectPanel: some View {
        FloatingPanel(title: "画面适配",
                      maxWidth: 300, widthFraction: 0.56,
                      trailingAnchored: true, topAnchored: true,
                      // 顶栏是适配时锚顶栏按钮；适配在
                      // 更多选单里时锚 … 按钮（轮换）。
                      anchorFrame: playerShowAspect
                          && topSlotAction == "aspect"
                          ? topSlotFrame : moreButtonFrame,
                      preferredContentHeight:
                        showAspectRatioOptions ? 640 : 272,
                      onClose: { optionPanel = nil }) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(["适应画面", "填满画面",
                                   "拉伸填满", "双指缩放"]
                                    .enumerated()),
                            id: \.offset) { mode, label in
                        optionRow(title: label,
                                  checked: aspectMode == mode) {
                            aspectMode = mode
                            closeOptionPanel()
                        }
                    }
                    Divider().padding(.horizontal, 20)
                    Button {
                        tapHaptic()
                        withAnimation(chromeAnimation) {
                            showAspectRatioOptions.toggle()
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Text("画面比例").font(.body)
                                .foregroundColor(.primary)
                            Spacer()
                            Text(aspectRatio == "original"
                                 ? "原始比例" : aspectRatio)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(
                                    showAspectRatioOptions
                                    ? 90 : 0))
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 20)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if showAspectRatioOptions {
                        ForEach([("original", "原始比例"),
                                 ("4:3", "4:3"), ("5:4", "5:4"),
                                 ("16:9", "16:9"),
                                 ("16:10", "16:10"),
                                 ("18:9", "18:9"),
                                 ("21:9", "21:9"),
                                 ("2.35:1", "2.35:1")],
                                id: \.0) { value, label in
                            optionRow(title: label,
                                      checked:
                                        aspectRatio == value) {
                                aspectRatio = value
                                closeOptionPanel()
                            }
                        }
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    /// 顶栏按钮长按替换：同浮动面板，勾选当前占用。
    private var topSlotReplacePanel: some View {
        FloatingPanel(title: "替换为",
                      maxWidth: 280, widthFraction: 0.52,
                      trailingAnchored: true, topAnchored: true,
                      anchorFrame: topSlotFrame,
                      preferredContentHeight: 164,
                      onClose: {
                          // Same-touch release after the
                          // long-press (see topSlotButton):
                          // the dimmer tap landing when the
                          // finger lifts must not close the
                          // panel it just opened. Option
                          // rows close via closeOptionPanel,
                          // unaffected; an outside tap after
                          // the 0.6s window closes as usual.
                          guard Date() > suppressTopSlotTapUntil
                          else { return }
                          optionPanel = nil
                      }) {
            VStack(spacing: 0) {
                optionRow(
                    icon: "arrow.down.right.and.arrow.up.left.circle",
                    title: "画面适配",
                    checked: topSlotAction == "aspect") {
                    topSlotAction = "aspect"
                    closeOptionPanel()
                }
                optionRow(icon: "airplayvideo", title: "投屏",
                          checked: topSlotAction == "airplay") {
                    topSlotAction = "airplay"
                    closeOptionPanel()
                }
                optionRow(icon: "pip.enter", title: "小窗",
                          checked: topSlotAction == "pip") {
                    topSlotAction = "pip"
                    closeOptionPanel()
                }
            }
            .padding(.bottom, 8)
        }
    }

    /// 选集：锚选集按钮上方、按集数自适应高度，
    /// 集数多封顶滚动、>6 可滑动放大。
    private var episodesPanel: some View {
        FloatingPanel(title: "选集（\(items.count)）",
                      maxWidth: 360, widthFraction: 0.72,
                      trailingAnchored: true,
                      anchorFrame: episodesButtonFrame,
                      expandable: items.count > 6,
                      preferredContentHeight:
                        CGFloat(items.count) * 52 + 8,
                      onClose: { optionPanel = nil }) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()),
                            id: \.offset) { i, it in
                        Button {
                            tapHaptic()
                            closeOptionPanel()
                            if i != index {
                                switchTo(i)
                            } else if isPhotoPlaceholder(it),
                                      photoResolvingIndex == nil {
                                // Retry a failed album open.
                                switchTo(i, force: true)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Text("\(i + 1)")
                                    .font(.body.monospacedDigit())
                                    .foregroundColor(i == index
                                        ? .white.opacity(0.75)
                                        : .secondary)
                                    .frame(width: 28)
                                Text(it.title).font(.body)
                                    .foregroundColor(i == index
                                        ? .white : .primary)
                                    .lineLimit(1)
                                Spacer()
                                if i == index {
                                    Image(systemName: "play.fill")
                                        .foregroundColor(.white)
                                }
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 52)
                            .background(i == index
                                ? Color.panelSelection : .clear,
                                in: RoundedRectangle(
                                    cornerRadius: 14))
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(
                            i == index ? .isSelected : [])
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    /// 倍速：锚 1× 按钮上方、缩窄靠右、勾选当前。
    private var speedPanel: some View {
        FloatingPanel(title: "播放速度",
                      maxWidth: 220, widthFraction: 0.46,
                      trailingAnchored: true,
                      anchorFrame: speedButtonFrame,
                      preferredContentHeight: 380,
                      onClose: { optionPanel = nil }) {
            VStack(spacing: 0) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2],
                        id: \.self) { r in
                    optionRow(
                        title: String(format: "%g×", r),
                        checked: speed == r) {
                        speed = r
                        if useVLC { vlcEngine.setRate(r) }
                        else {
                            player?.rate = isPlaying ? r : 0
                        }
                        closeOptionPanel()
                    }
                }
            }
            .padding(.bottom, 8)
        }
    }

    private var reportPanel: some View {
        FloatingPanel(title: "报告播放问题", closeLabel: "取消",
                      maxWidth: 400, widthFraction: 0.82,
                      trailingAnchored: true,
                      preferredContentHeight: 300,
                      onClose: { showReport = false }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("文件").font(.caption)
                            .foregroundColor(.secondary)
                        Text(item.smbPath
                             ?? item.url.lastPathComponent)
                            .font(.footnote)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false,
                                       vertical: true)
                            .frame(maxWidth: .infinity,
                                   alignment: .leading)
                    }
                    Button {
                        tapHaptic()
                        withAnimation(chromeAnimation) {
                            showReportIssueOptions.toggle()
                        }
                    } label: {
                        HStack {
                            Text("类型").foregroundColor(.primary)
                            Spacer()
                            Text(reportIssue)
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(
                                    showReportIssueOptions
                                    ? 90 : 0))
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("类型")
                    .accessibilityValue(reportIssue)
                    if showReportIssueOptions {
                        ForEach(["无法播放", "卡顿", "无声音",
                                 "画面损坏", "无法拖动",
                                 "字幕/翻译问题", "其他"],
                                id: \.self) { issue in
                            Button {
                                tapHaptic()
                                reportIssue = issue
                                showReportIssueOptions = false
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "checkmark")
                                        .frame(width: 24)
                                        .opacity(reportIssue == issue
                                                 ? 1 : 0)
                                        .foregroundColor(.white)
                                    Text(issue)
                                        .foregroundColor(
                                            reportIssue == issue
                                            ? .white : .primary)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 44)
                                .background(reportIssue == issue
                                    ? Color.panelSelection
                                    : .clear,
                                    in: RoundedRectangle(
                                        cornerRadius: 12))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(
                                reportIssue == issue
                                ? .isSelected : [])
                        }
                    }
                    TextField("补充说明（可选）", text: $reportNote)
                        .padding(12)
                        .background(Color.secondary.opacity(0.12),
                                    in: RoundedRectangle(
                                        cornerRadius: 12))
                    if !reportStatus.isEmpty {
                        Text(reportStatus).font(.footnote)
                    }
                    Button {
                        tapHaptic(); submitReport()
                    } label: {
                        Text("提交给 Edison 修复")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity,
                                   minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity,
                       alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var modelChoicePanel: some View {
        FloatingPanel(title: "选择字幕模型", closeLabel: "取消",
                      maxWidth: 360, widthFraction: 0.72,
                      trailingAnchored: true,
                      anchorFrame: subtitleButtonFrame,
                      onClose: {
                          pregenManager.cancelModelChoice()
                      }) {
            WhisperModelChoiceView(
                initial: pregenManager.modelChoiceInitial,
                onChoose: { pregenManager.confirmModelChoice($0) },
                onCancel: { pregenManager.cancelModelChoice() },
                embedded: true)
        }
    }

    /// 影片详情全屏页（Scott 2026-12-24 15:42「全屏这个
    /// 页面 做全屏」+「顶部下拉关闭」；原「...里的影片详情是
    /// 资源库那样的网页 可以方便修改布局」；资源库主页排版
    /// 不变，只改这个面板）：按资源库详情页完整页面布局——
    /// 大封面（番号 + 分辨率徽标压在封面左下）/标题/厂牌·
    /// 文件日期·时长·文件大小/五星评分/演员黄签（实心黄）/
    /// 标签蓝签（蓝描边）+内嵌「＋标签」/「修改」入口/
    /// 文件属性，整页可滚动；真全屏实色页，顶部下拉
    /// 跟手关闭回播放（滚到顶继续下拉才触发，未到顶
    /// 正常滚动）。打开时更多选单已收起，不叠层。
    /// 数据只用 PlaylistItem 字段 + 播放器时长/像素 +
    /// 封面缓存，缺字段整行省略不编造：服务端无发行
    /// 日期字段，日期行如实标「文件日期」(mtime)；番号
    /// 只用服务端 meta.code，不从文件名猜。Build 61
    /// (Scott 2026-12-24「这个编辑和资源库里不一致」):
    /// 点「修改」整页换成与资源库视频编辑弹窗
    /// (openVideoEdit) 一致的表单——文件名/封面/标签/
    /// 修改演员/修改厂牌，候选与保存接口同网页端；
    /// 评分/片名/番号/日期不是弹窗字段，只在详情展示。
    private var detailStudioText: String? {
        let s = detailSavedStudio ?? item.studio
        return (s?.isEmpty == false) ? s : nil
    }
    private var detailActorList: [String] {
        detailSavedActors ?? item.actors
    }
    private var detailRegionText: String? {
        switch detailSavedRegion ?? item.region {
        case "asia": return "亚洲"
        case "west": return "欧美"
        default: return nil
        }
    }
    /// Effective pixel size: live player size first, then the
    /// server-scanned size carried on the playlist item.
    private var detailPixelSize: (Int, Int) {
        if videoPixelSize.width > 0 {
            return (Int(videoPixelSize.width),
                    Int(videoPixelSize.height))
        }
        return (item.pixelWidth, item.pixelHeight)
    }
    /// Resolution badge on the detail cover: same
    /// both-dimensions ladder as the player badges and
    /// the web list (ResolutionLabel), so cropped /
    /// vertical 4K is labelled 4K here too, not 2K.
    /// 4K-and-above gets the gold shimmer whatever the
    /// HDR/SDR or codec; below 4K plain white.
    private var detailResBadge: String? {
        ResolutionLabel.label(width: detailPixelSize.0,
                              height: detailPixelSize.1,
                              uppercaseP: false)
    }
    private var detailFileSizeText: String? {
        let bytes = item.fileSize > 0 ? item.fileSize
                                      : item.smbSize
        guard bytes > 0 else { return nil }
        let gb = Double(bytes) / 1_073_741_824
        return gb >= 1 ? String(format: "%.2f GB", gb)
                       : "\(Int((Double(bytes) / 1_048_576).rounded())) MB"
    }
    private var detailFileDateText: String? {
        guard item.fileMtime > 0 else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(
            timeIntervalSince1970: TimeInterval(item.fileMtime)))
    }

    /// 番号 + 分辨率徽标 chips (on the cover, or a plain row
    /// when there is no cover to sit on).
    @ViewBuilder
    private var detailBadgeChips: some View {
        HStack(spacing: 8) {
            if let code = item.code, !code.isEmpty {
                Text(code)
                    .font(.footnote.weight(.bold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.black.opacity(0.55),
                                in: Capsule())
            }
            if let badge = detailResBadge {
                Group {
                    if ResolutionLabel.isGold(badge) {
                        GoldShimmerText(
                            text: badge,
                            font: .footnote.weight(.heavy))
                    } else {
                        Text(badge)
                            .font(.footnote.weight(.bold))
                            .foregroundColor(.white)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Color.black.opacity(0.55),
                            in: Capsule())
                .overlay(Capsule()
                    .stroke(ResolutionLabel.isGold(badge)
                                ? AnyShapeStyle(infoGoldGradient)
                                : AnyShapeStyle(.clear),
                            lineWidth: 1.2))
                .shadow(color: ResolutionLabel.isGold(badge)
                            ? Color(red: 1, green: 0.72,
                                    blue: 0.2).opacity(0.45)
                            : .clear,
                        radius: 7)
            }
        }
    }

    /// Detail info row: label fixed, value right-aligned
    /// and truncating, row never wider than the panel.
    private func detailInfoRow(_ label: String,
                               _ value: String) -> some View {
        HStack(spacing: 16) {
            Text(label).lineLimit(1)
            Spacer(minLength: 8)
            Text(value)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .multilineTextAlignment(.trailing)
        }
        .frame(maxWidth: .infinity)
    }

    private var videoDetailPanel: some View {
        FloatingPanel(title: detailEditing ? "修改" : "影片详情",
                      fullScreen: true,
                      contentAtTop: detailAtTop,
                      onClose: {
                          // Closing discards unsaved form
                          // edits, like closing the modal.
                          showVideoDetail = false
                          detailEditing = false
                          detailFramePicking = false
                      }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                  if detailEditing {
                    // Build 61: 修改 form, same fields /
                    // order / interactions as the library
                    // video-edit modal (openVideoEdit).
                    videoDetailEditForm
                  } else {
                    // 大封面 + 番号/分辨率徽标
                    if detailCoverImage != nil || item.rel != nil {
                        // Cover fills the panel inner width
                        // only: a scaledToFill image at a
                        // fixed height reports its aspect
                        // width (240pt tall 16:9 = 427pt)
                        // as ideal width and stretched the
                        // whole detail content wider than
                        // the panel, clipping both sides
                        // (Scott 2026-12-24 影片详情出错).
                        // Clear container fixes the width;
                        // the image only paints inside it,
                        // so swipe-expand width changes
                        // re-crop smoothly with no jump.
                        ZStack(alignment: .bottomLeading) {
                            Color.secondary.opacity(0.12)
                                .frame(maxWidth: .infinity)
                                .frame(height: 240)
                                .overlay {
                                    if let cover = detailCoverImage {
                                        Image(uiImage: cover)
                                            .resizable()
                                            .scaledToFill()
                                    } else {
                                        Image(systemName: "photo")
                                            .font(.title)
                                            .foregroundColor(
                                                .secondary)
                                    }
                                }
                                .clipped()
                                .accessibilityHidden(true)
                            detailBadgeChips
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                                .padding(12)
                        }
                        .clipShape(RoundedRectangle(
                            cornerRadius: 16))
                    } else if item.code != nil
                                || detailResBadge != nil {
                        detailBadgeChips
                    }
                    // 标题
                    Text(item.title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(nil)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                    // 厂牌 / 文件日期 / 时长 / 文件大小
                    // Custom rows, not LabeledContent: the
                    // value truncates instead of pushing
                    // the row wider than the panel.
                    VStack(alignment: .leading, spacing: 8) {
                        if let studio = detailStudioText {
                            detailInfoRow("厂牌", studio)
                        }
                        if let region = detailRegionText {
                            detailInfoRow("地区", region)
                        }
                        if let date = detailFileDateText {
                            detailInfoRow("文件日期", date)
                        }
                        if duration > 0 {
                            detailInfoRow("时长", fmt(duration))
                        }
                        if let size = detailFileSizeText {
                            detailInfoRow("文件大小", size)
                        }
                    }
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                    // 五星评分（同更多选单，点同星清除）
                    HStack(spacing: 4) {
                        Text("评分").lineLimit(1)
                        Spacer()
                        ForEach(1...5, id: \.self) { star in
                            Button {
                                tapHaptic(); setRating(star)
                            } label: {
                                Image(systemName: star <= rating
                                      ? "star.fill" : "star")
                                    .font(.title3)
                                    .foregroundColor(star <= rating
                                        ? Color(red: 0.96,
                                                green: 0.71,
                                                blue: 0.01)
                                        : .secondary)
                                    .frame(width: 40, height: 40)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(star) 星")
                            .accessibilityAddTraits(
                                rating == star ? .isSelected : [])
                        }
                    }
                    Divider()
                    // 演员黄签（实心黄，黑字）
                    if !detailActorList.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("演员").font(.caption)
                                .foregroundColor(.secondary)
                            DetailChipFlow {
                                ForEach(detailActorList,
                                        id: \.self) { name in
                                    Text(name)
                                        .font(.subheadline
                                            .weight(.semibold))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(
                                            Color(red: 0.96,
                                                  green: 0.71,
                                                  blue: 0.01),
                                            in: Capsule())
                                }
                            }
                        }
                    }
                    // 标签蓝签（蓝描边，同网页 .vtag）+
                    // 内嵌「＋标签」输入与候选（同网页
                    // videoTagsHtml/wireVideoTagInputs，
                    // 详情展示与修改表单共用 detailTagEditor）
                    if item.rel != nil || !detailTagList.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("标签").font(.caption)
                                .foregroundColor(.secondary)
                            detailTagEditor
                        }
                    }
                    Divider()
                    // 修改入口（同资源库卡片「修改」按钮）：
                    // 点开整页换成与资源库弹窗一致的修改
                    // 表单；片名/番号/日期在弹窗里同样没有
                    // 可编辑字段（只显示文件名），不假保存。
                    if item.rel != nil {
                        Button {
                            tapHaptic()
                            openVideoDetailEdit()
                        } label: {
                            HStack(spacing: 8) {
                                if detailEditLoading {
                                    ProgressView()
                                }
                                Text("修改")
                            }
                            .frame(maxWidth: .infinity,
                                   minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .disabled(detailEditLoading)
                    } else {
                        Text("相册/文件来源没有服务端详情，厂牌与演员不可编辑。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    if !detailError.isEmpty {
                        Text(detailError).font(.footnote)
                            .foregroundColor(.red)
                    }
                    Divider()
                    // 文件属性（只读）
                    VStack(alignment: .leading, spacing: 8) {
                        Text("文件属性（只读）").font(.caption)
                            .foregroundColor(.secondary)
                        if detailPixelSize.0 > 0 {
                            // Pixel size + the same 4K gold
                            // rule as the cover badge:
                            // 4K-and-above gold (HDR/SDR
                            // alike), below plain.
                            HStack(spacing: 16) {
                                Text("分辨率").lineLimit(1)
                                Spacer(minLength: 8)
                                HStack(spacing: 6) {
                                    Text("\(detailPixelSize.0)×\(detailPixelSize.1)")
                                    if let badge = detailResBadge {
                                        if ResolutionLabel
                                            .isGold(badge) {
                                            GoldShimmerText(
                                                text: badge,
                                                font: .body
                                                    .weight(.semibold))
                                        } else {
                                            Text(badge)
                                                .foregroundColor(
                                                    .secondary)
                                        }
                                    }
                                }
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.rel != nil
                                 || item.smbPath != nil
                                 ? "路径" : "文件")
                                .foregroundColor(.secondary)
                            Text(item.rel ?? item.smbPath
                                 ?? (item.photoAssetID != nil
                                     ? item.title
                                     : item.url.lastPathComponent))
                                .font(.footnote)
                                .lineLimit(nil)
                                .fixedSize(horizontal: false,
                                           vertical: true)
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                  }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
                // Content width is always the panel inner
                // width, floating or swipe-expanded to
                // full screen: it tracks the panel width
                // interpolation instead of keeping a
                // wider intrinsic width (no overflow,
                // no jump at either detent).
                .frame(maxWidth: .infinity,
                       alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: Bool.self) {
                $0.contentOffset.y <= 1
            } action: { _, atTop in
                detailAtTop = atTop
            }
            .task(id: item.rel) { await loadDetailCover() }
        }
    }

    // MARK: - 影片详情修改表单 (build 61, 同资源库弹窗)
    //
    // Field-for-field mirror of the library video-edit
    // modal (server/index.html openVideoEdit, Scott
    // 2026-12-24「这个编辑和资源库里不一致」): filename /
    // 封面 (upload-replace, pick frame, delete; saved
    // immediately) / 标签 (inline ＋标签 + candidate pool,
    // saved immediately) / 修改演员 (chips ✕, 全部/亚洲/
    // 欧美 filter, 按视频数/按名字/按评分 sort, search,
    // avatar candidate rows tap-to-add, manual add,
    // Enter adds) / 修改厂牌 (已有厂牌选择（点选）with
    // region filter + search + name/region·count rows,
    // 手动添加新厂牌 input overriding the pick, 亚洲/欧美
    // + 未分类) / editNote / 取消 · 保存修改. Actors +
    // studio save together via POST /api/video/edit on
    // 保存修改, exactly like the modal; cover and tags
    // keep their own immediate saves. Rating / title /
    // code / date are not modal fields, so they stay in
    // the detail display only -- no fake editing.

    private func detailEditLabel(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func detailEditSublabel(_ text: String) -> some View {
        Text(text).font(.caption.weight(.bold))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func detailFilterButton(
        _ title: String, selected: Bool,
        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline
                    .weight(selected ? .bold : .regular))
                .foregroundColor(selected
                    ? Color(red: 0.96, green: 0.71, blue: 0.01)
                    : .secondary)
                .padding(.horizontal, 16).padding(.vertical, 7)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9)
                    .stroke(selected
                        ? Color(red: 0.96, green: 0.71,
                                blue: 0.01)
                        : Color.secondary.opacity(0.25)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// 标签 editor shared by detail display and the edit
    /// form: blue .vtag chips with ✕, inline ＋标签 input
    /// (maxlength 30, Enter adds) and the candidate pool
    /// (page allVideoTags() minus current, filtered by the
    /// typed text) offered while the input is focused --
    /// same interaction as wireVideoTagInputs.
    @ViewBuilder
    private var detailTagEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            DetailChipFlow {
                ForEach(detailTagList, id: \.self) { tag in
                    HStack(spacing: 5) {
                        Text(tag)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if item.rel != nil {
                            Button {
                                tapHaptic()
                                saveDetailTags(detailTagList
                                    .filter { $0 != tag })
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.bold))
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(detailTagSaving
                                      || !detailTagsLoaded)
                            .accessibilityLabel("删除标签 \(tag)")
                        }
                    }
                    .foregroundColor(Color(red: 0.30,
                                           green: 0.64, blue: 1))
                    .padding(.leading, 12).padding(.trailing, 4)
                    .padding(.vertical, 4)
                    .overlay(Capsule().stroke(
                        Color(red: 0.30, green: 0.64, blue: 1)))
                    .background(Color(red: 0.30, green: 0.64,
                                      blue: 1).opacity(0.14),
                                in: Capsule())
                }
                if item.rel != nil {
                    TextField("＋标签", text: $detailTagInput)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .frame(width: 92)
                        .padding(.vertical, 7)
                        .overlay(Capsule().stroke(
                            Color(red: 0.30, green: 0.64,
                                  blue: 1).opacity(0.45)))
                        .focused($detailTagInputFocused)
                        .submitLabel(.done)
                        .onSubmit { addDetailTag() }
                        .onChange(of: detailTagInput) { _, new in
                            if new.count > 30 {
                                detailTagInput =
                                    String(new.prefix(30))
                            }
                        }
                        .disabled(!detailTagsLoaded
                                  || detailTagSaving)
                        .accessibilityLabel("添加标签")
                }
            }
            if item.rel != nil && !detailTagsLoaded {
                Text("标签尚未从服务端读回（需先打开资源库并登录），读回前不可增删。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            if detailTagInputFocused
                && !detailTagCandidates.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(detailTagCandidates,
                                id: \.self) { tag in
                            Button {
                                tapHaptic()
                                detailTagInput = ""
                                addDetailTagValue(tag)
                            } label: {
                                Text(tag)
                                    .frame(maxWidth: .infinity,
                                           minHeight: 44,
                                           alignment: .leading)
                                    .padding(.horizontal, 16)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: min(220, CGFloat(
                    detailTagCandidates.count) * 44))
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20)
                    .stroke(Color.secondary.opacity(0.25)))
            }
        }
    }
    private var detailTagCandidates: [String] {
        let kw = detailTagInput
            .trimmingCharacters(in: .whitespaces).lowercased()
        return detailTagPool.filter {
            !detailTagList.contains($0)
                && (kw.isEmpty
                    || $0.lowercased().contains(kw))
        }
    }

    private var detailFilteredActorCandidates:
        [DetailEditActorCandidate] {
        let kw = detailActorInput
            .trimmingCharacters(in: .whitespaces).lowercased()
        var list = detailActorCandidates.filter { a in
            !detailEditActors.contains {
                $0.lowercased() == a.name.lowercased()
            }
            && (detailActorRegionFilter == "all"
                || a.region == detailActorRegionFilter)
            && (kw.isEmpty
                || a.name.lowercased().contains(kw))
        }
        switch detailActorSort {
        case "name":
            list.sort {
                $0.name.localizedCompare($1.name)
                    == .orderedAscending
            }
        case "rating":
            list.sort {
                if $0.rating != $1.rating {
                    return $0.rating > $1.rating
                }
                if $0.count != $1.count {
                    return $0.count > $1.count
                }
                return $0.name.localizedCompare($1.name)
                    == .orderedAscending
            }
        default:
            list.sort {
                if $0.count != $1.count {
                    return $0.count > $1.count
                }
                return $0.name.localizedCompare($1.name)
                    == .orderedAscending
            }
        }
        return Array(list.prefix(60))
    }
    private var detailFilteredStudioCandidates:
        [DetailEditStudioCandidate] {
        let kw = detailStudioSearch
            .trimmingCharacters(in: .whitespaces).lowercased()
        return detailStudioCandidates.filter { o in
            (detailStudioRegionFilter == "all"
                || o.region == detailStudioRegionFilter)
            && (kw.isEmpty
                || o.name.lowercased().contains(kw))
        }
    }
    private var detailActorSortLabel: String {
        switch detailActorSort {
        case "name": return "按名字"
        case "rating": return "按评分"
        default: return "按视频数"
        }
    }

    /// Candidate avatar: cached actor photo when the
    /// image cache has it, else the web's initials disc
    /// (initials() + colorOf() hue).
    @ViewBuilder
    private func detailActorAvatar(
        _ candidate: DetailEditActorCandidate) -> some View {
        if let photo = candidate.photo, !photo.isEmpty,
           let file = PersistentImageCache
                .cachedPhotoFileURL(file: photo),
           let image = UIImage(contentsOfFile: file.path) {
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: 36, height: 36)
                .clipShape(Circle())
        } else {
            Text(detailInitials(candidate.name))
                .font(.caption.weight(.bold))
                .foregroundColor(.white)
                .frame(width: 36, height: 36)
                .background(detailAvatarColor(candidate.name),
                            in: Circle())
        }
    }
    private func detailInitials(_ name: String) -> String {
        let base = name
            .components(separatedBy: CharacterSet(
                charactersIn: "（(")).first ?? name
        let trimmed = base.trimmingCharacters(in: .whitespaces)
        if trimmed.unicodeScalars.contains(where: {
            (0x3040...0x30FF).contains($0.value)
                || (0x4E00...0x9FFF).contains($0.value)
                || (0xAC00...0xD7AF).contains($0.value)
        }) {
            return String(trimmed.prefix(2))
        }
        return trimmed.split(separator: " ").prefix(2)
            .compactMap { $0.first }
            .map { String($0).uppercased() }.joined()
    }
    private func detailAvatarColor(_ name: String) -> Color {
        var h = 0
        for unit in name.utf16 { h = (h * 31 + Int(unit)) % 360 }
        return Color(hue: Double(h) / 360, saturation: 0.45,
                     brightness: 0.55)
    }

    private var videoDetailEditForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 文件名（只读，同弹窗 .fname）
            Text(item.rel.map {
                    ($0 as NSString).lastPathComponent
                 } ?? item.title)
                .font(.footnote).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            // 备注 (Scott 2026-12-26: 写进视频文件
            // comment/description 元数据, 服务端写 MP4 tags)
            detailEditLabel("备注（写入视频文件）")
            TextField("备注（可清空）", text: $detailRemark)
                .textInputAutocapitalization(.never)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 10))
            // 封面
            detailEditLabel("封面")
            HStack(alignment: .top, spacing: 12) {
                Group {
                    if let cover = detailCoverImage {
                        Image(uiImage: cover).resizable()
                            .scaledToFill()
                    } else {
                        VStack {
                            if detailHasCover {
                                Image(systemName: "photo")
                                    .foregroundColor(.secondary)
                            } else {
                                Text("无封面").font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity)
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.4),
                                    style: StrokeStyle(
                                        lineWidth: 1,
                                        dash: [4, 3])))
                    }
                }
                .frame(width: 80, height: 112)
                .background(Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 8) {
                    Button(detailHasCover
                           ? "🖼 更换封面" : "🖼 上传封面") {
                        detailCoverPicking = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(detailCoverBusy)
                    Button("🎞 从视频选取") {
                        openDetailFramePicker()
                    }
                    .buttonStyle(.bordered)
                    .disabled(detailCoverBusy)
                    if detailHasCover {
                        Button(detailCoverDeleteArmed
                               ? "确认删除封面？" : "删除封面",
                               role: .destructive) {
                            deleteDetailCover()
                        }
                        .buttonStyle(.bordered)
                        .disabled(detailCoverBusy)
                    }
                    Text(detailCoverMsg.isEmpty
                         ? "封面只存服务端显示，不写视频文件"
                         : detailCoverMsg)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                }
                Spacer(minLength: 0)
            }
            if detailFramePicking {
                detailFramePicker
            }
            // 标签
            detailEditLabel("标签")
            detailTagEditor
            // 修改演员
            detailEditLabel("修改演员")
            if !detailEditActors.isEmpty {
                DetailChipFlow {
                    ForEach(detailEditActors, id: \.self) { name in
                        HStack(spacing: 5) {
                            Text(name).font(.subheadline)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Button {
                                tapHaptic()
                                detailEditActors.removeAll {
                                    $0 == name
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除演员 \(name)")
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 4)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.12),
                                    in: Capsule())
                        .overlay(Capsule().stroke(
                            Color(red: 0.96, green: 0.71,
                                  blue: 0.01)))
                    }
                }
            }
            HStack(spacing: 8) {
                detailFilterButton(
                    "全部",
                    selected: detailActorRegionFilter == "all") {
                    detailActorRegionFilter = "all"
                }
                detailFilterButton(
                    "亚洲",
                    selected: detailActorRegionFilter == "asia") {
                    detailActorRegionFilter = "asia"
                }
                detailFilterButton(
                    "欧美",
                    selected: detailActorRegionFilter == "west") {
                    detailActorRegionFilter = "west"
                }
                Spacer(minLength: 0)
                Menu {
                    Button("按视频数") { detailActorSort = "count" }
                    Button("按名字") { detailActorSort = "name" }
                    Button("按评分") { detailActorSort = "rating" }
                } label: {
                    HStack(spacing: 4) {
                        Text(detailActorSortLabel)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.secondary.opacity(0.12),
                                in: RoundedRectangle(
                                    cornerRadius: 9))
                }
                .accessibilityLabel("演员排序")
            }
            TextField("搜索已有演员，或手动输入后添加",
                      text: $detailActorInput)
                .padding(12)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 9))
                .submitLabel(.done)
                .onSubmit { addDetailEditActor(detailActorInput) }
                .onChange(of: detailActorInput) { _, new in
                    if new.count > 80 {
                        detailActorInput = String(new.prefix(80))
                    }
                }
            detailActorPickList
            // 修改厂牌
            detailEditLabel("修改厂牌")
            detailEditSublabel("已有厂牌选择（点选）")
            HStack(spacing: 8) {
                detailFilterButton(
                    "全部",
                    selected: detailStudioRegionFilter == "all") {
                    detailStudioRegionFilter = "all"
                }
                detailFilterButton(
                    "亚洲",
                    selected: detailStudioRegionFilter == "asia") {
                    detailStudioRegionFilter = "asia"
                }
                detailFilterButton(
                    "欧美",
                    selected: detailStudioRegionFilter == "west") {
                    detailStudioRegionFilter = "west"
                }
                Spacer(minLength: 0)
            }
            TextField("搜索已有厂牌…",
                      text: $detailStudioSearch)
                .padding(12)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 9))
                .onChange(of: detailStudioSearch) { _, new in
                    if new.count > 120 {
                        detailStudioSearch =
                            String(new.prefix(120))
                    }
                }
            detailStudioPickList
            detailEditSublabel("手动添加新厂牌")
            TextField("手动输入新厂牌名", text: $detailStudio)
                .padding(12)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 9))
                .onChange(of: detailStudio) { _, new in
                    if new.count > 120 {
                        detailStudio = String(new.prefix(120))
                    } else if !new.trimmingCharacters(
                                in: .whitespaces).isEmpty {
                        // Manual input overrides the pick
                        // (same as the modal).
                        detailSelectedStudioName = ""
                        detailSelectedStudioRegion = ""
                    }
                }
            HStack(spacing: 8) {
                detailFilterButton(
                    "亚洲", selected: detailRegion == "asia") {
                    setDetailEditRegion("asia")
                }
                detailFilterButton(
                    "欧美", selected: detailRegion == "west") {
                    setDetailEditRegion("west")
                }
                detailFilterButton("未分类", selected: false) {
                    detailSelectedStudioName = ""
                    detailSelectedStudioRegion = ""
                    detailStudio = ""
                    detailStudioSearch = ""
                }
                Spacer(minLength: 0)
            }
            Text("保存后同步到服务端，重新扫描保留；MP4/MOV/M4V 的演员/厂牌元数据在后台更新。")
                .font(.footnote).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !detailEditMsg.isEmpty {
                Text(detailEditMsg).font(.footnote)
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 12) {
                Button("取消") {
                    detailEditing = false
                    detailFramePicking = false
                    detailEditMsg = ""
                    detailError = ""
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .buttonStyle(.bordered)
                .disabled(detailSaving)
                Button {
                    saveVideoDetail()
                } label: {
                    Text(detailSaving ? "保存中…" : "保存修改")
                        .font(.body.weight(.bold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity,
                               minHeight: 44)
                        .background(
                            Color(red: 0.96, green: 0.71,
                                  blue: 0.01),
                            in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .disabled(detailSaving)
                .opacity(detailSaving ? 0.55 : 1)
            }
        }
        .photosPicker(isPresented: $detailCoverPicking,
                      selection: $detailCoverPickerItem,
                      matching: .images)
        .onChange(of: detailCoverPickerItem) { _, picked in
            guard let picked else { return }
            detailCoverPickerItem = nil
            Task {
                if let data = try? await picked
                    .loadTransferable(type: Data.self) {
                    uploadDetailCover(data)
                } else {
                    detailCoverMsg = "图片读取失败"
                }
            }
        }
    }

    @ViewBuilder
    private var detailActorPickList: some View {
        let list = detailFilteredActorCandidates
        let typed = detailActorInput
            .trimmingCharacters(in: .whitespaces)
        let showManual = !typed.isEmpty && !detailEditActors
            .contains { $0.lowercased() == typed.lowercased() }
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(list) { candidate in
                    Button {
                        tapHaptic()
                        addDetailEditActor(candidate.name)
                    } label: {
                        HStack(spacing: 10) {
                            detailActorAvatar(candidate)
                            Text(candidate.display)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 8)
                            Text("\(candidate.count) 部视频"
                                 + (candidate.rating > 0
                                    ? " · ★\(candidate.rating)"
                                    : ""))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .background(Color.secondary.opacity(0.08),
                                    in: RoundedRectangle(
                                        cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9)
                            .stroke(Color.secondary
                                .opacity(0.18)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if list.isEmpty {
                    Text("没有符合的演员，可手动输入后添加")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.vertical, 6)
                }
                if showManual {
                    Button {
                        tapHaptic()
                        addDetailEditActor(typed)
                    } label: {
                        Text("添加「\(typed)」")
                            .font(.body.weight(.bold))
                            .foregroundColor(
                                Color(red: 0.96, green: 0.71,
                                      blue: 0.01))
                            .frame(maxWidth: .infinity,
                                   minHeight: 44)
                            .background(
                                Color.secondary.opacity(0.08),
                                in: RoundedRectangle(
                                    cornerRadius: 9))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9)
                                    .stroke(Color.secondary
                                        .opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(height: min(264, max(44,
            CGFloat(list.count + (showManual ? 1 : 0)
                    + (list.isEmpty ? 1 : 0)) * 56)))
    }

    @ViewBuilder
    private var detailStudioPickList: some View {
        let list = detailFilteredStudioCandidates
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(list) { option in
                    let selected =
                        detailSelectedStudioName == option.name
                        && detailSelectedStudioRegion
                            == option.region
                    Button {
                        tapHaptic()
                        detailSelectedStudioName = option.name
                        detailSelectedStudioRegion = option.region
                        detailRegion = option.region
                        detailStudio = ""
                    } label: {
                        HStack(spacing: 10) {
                            Text(option.name)
                                .font(.body.weight(
                                    selected ? .bold : .regular))
                                .foregroundColor(selected
                                    ? Color(red: 0.96, green: 0.71,
                                            blue: 0.01)
                                    : .primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 8)
                            Text((option.region == "asia"
                                  ? "亚洲" : "欧美")
                                 + " · \(option.count) 部视频")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .background(Color.secondary.opacity(0.08),
                                    in: RoundedRectangle(
                                        cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9)
                            .stroke(selected
                                ? Color(red: 0.96, green: 0.71,
                                        blue: 0.01)
                                : Color.secondary.opacity(0.18)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(
                        selected ? .isSelected : [])
                }
                if list.isEmpty {
                    Text("没有符合的已有厂牌，可在下面手动添加")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.vertical, 6)
                }
            }
        }
        .frame(height: min(220, max(44,
            CGFloat(list.count + (list.isEmpty ? 1 : 0))
                * 50)))
    }

    /// 从视频选取封面 (same flow as the modal frame
    /// picker): slider scrubs server frame grabs, 设为封面
    /// posts the chosen time.
    @ViewBuilder
    private var detailFramePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("从视频选取封面").font(.headline)
            ZStack {
                Color.black
                if let frame = detailFrameImage {
                    Image(uiImage: frame).resizable()
                        .scaledToFit()
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            HStack {
                Text(fmt(detailFrameTime))
                Spacer()
                Text(detailFrameMsg)
                    .foregroundColor(.secondary)
                Spacer()
                Text(fmt(detailFrameDuration))
            }
            .font(.footnote)
            .monospacedDigit()
            Slider(value: $detailFrameTime,
                   in: 0...max(1, detailFrameDuration),
                   step: 0.1)
                .tint(Color(red: 0.96, green: 0.71, blue: 0.01))
                .onChange(of: detailFrameTime) { _, _ in
                    scheduleDetailFramePreview()
                }
            Text("拖动滑杆选帧，确认后设为封面")
                .font(.footnote).foregroundColor(.secondary)
            HStack(spacing: 12) {
                Button("取消") { detailFramePicking = false }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .buttonStyle(.bordered)
                    .disabled(detailCoverBusy)
                Button {
                    useDetailFrameCover()
                } label: {
                    Text("设为封面")
                        .font(.body.weight(.bold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity,
                               minHeight: 44)
                        .background(
                            Color(red: 0.96, green: 0.71,
                                  blue: 0.01),
                            in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .disabled(detailFrameImage == nil
                          || detailCoverBusy)
                .opacity(detailFrameImage == nil
                         || detailCoverBusy ? 0.55 : 1)
            }
        }
        .padding(14)
        .background(Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 14))
    }

    private func addDetailEditActor(_ raw: String) {
        let name = raw.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        if !detailEditActors.contains(where: {
            $0.lowercased() == name.lowercased()
        }) {
            detailEditActors.append(name)
        }
        detailActorInput = ""
    }
    private func setDetailEditRegion(_ region: String) {
        detailRegion = region
        // Picked studio from the other region moves into
        // the manual input, same as the modal.
        if !detailSelectedStudioName.isEmpty
            && detailSelectedStudioRegion != region {
            detailStudio = detailSelectedStudioName
            detailSelectedStudioName = ""
            detailSelectedStudioRegion = ""
        }
    }

    /// ＋标签：trim/去重后整表保存（同网页 addVideoTag
    /// 规则：内部空白折叠、已存在不重复加）。
    private func addDetailTag() {
        let value = detailTagInput
        detailTagInput = ""
        addDetailTagValue(value)
    }
    private func addDetailTagValue(_ raw: String) {
        let value = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard !value.isEmpty else { return }
        guard !detailTagList.contains(value) else { return }
        if !detailTagPool.contains(value) {
            detailTagPool.append(value)
        }
        saveDetailTags(detailTagList + [value])
    }

    /// 影片标签保存：userdata videoTags[rel] 整表替换
    /// （空表删键），与评分同一条 /api/userdata 通道
    /// （GET 最新 → 只改 videoTags → POST 全量 → 校验
    /// ok），并同步网页端 videoTags 变量与 localStorage
    /// 缓存、重渲染当前列表。失败回滚本地列表并报错，
    /// 不假保存。
    private func saveDetailTags(_ newList: [String]) {
        guard detailTagsLoaded else {
            detailError = "标签尚未从服务端读回，稍等再试"
            return
        }
        guard let rel = item.rel, let bridge else {
            detailError = "网页未登录，标签无法保存"
            return
        }
        let previous = detailTagList
        detailTagList = newList
        detailTagSaving = true
        detailError = ""
        Task {
            let js = """
            const r = await fetch('/api/userdata', {cache: 'no-store'});
            const d = await r.json().catch(() => null);
            if (!r.ok || !d || !d.ok || !d.userdata) return 'error ' + r.status;
            const u = d.userdata;
            if (!u.videoTags || typeof u.videoTags !== 'object') u.videoTags = {};
            if (tags.length) u.videoTags[rel] = tags; else delete u.videoTags[rel];
            const p = await fetch('/api/userdata', {method:'POST', cache: 'no-store',
              headers:{'Content-Type':'application/json'}, body: JSON.stringify(u)});
            const pd = await p.json().catch(() => null);
            if (!p.ok || !pd || !pd.ok) return 'error ' + p.status;
            if (typeof videoTags !== 'undefined') {
              if (tags.length) videoTags[rel] = tags; else delete videoTags[rel];
              try { localStorage.setItem('videoTags.v1', JSON.stringify(videoTags)); } catch(e) {}
            }
            const y = window.scrollY;
            const m = location.hash.match(/^#actor=(.+)$/);
            if (m) renderDetail(decodeURIComponent(m[1]), true);
            else if (location.hash === '#unrated') renderUnrated();
            else if (location.hash === '#frequent') renderFrequent();
            else if (location.hash.startsWith('#studio=')) renderStudioDetail(decodeURIComponent(location.hash.slice(8)), true);
            window.scrollTo(0, y);
            return 'ok';
            """
            do {
                let out = try await bridge.eval(js, arguments: [
                    "rel": rel, "tags": newList])
                detailTagSaving = false
                if out != "ok" {
                    detailTagList = previous
                    detailError = "标签保存失败（\(out)），已恢复"
                }
            } catch {
                detailTagSaving = false
                detailTagList = previous
                detailError = "标签保存失败：\(error.localizedDescription)，已恢复"
            }
        }
    }

    /// 打开修改表单 (build 61): same gate and seeding as
    /// the library modal -- admin check via /api/users
    /// (a failed check request proceeds, exactly like
    /// openVideoEdit's catch), current studio/actors from
    /// videoStudioOf(v)/v.actors, candidate lists from
    /// DATA.actors/buildStudios(), preselect the current
    /// studio when it exists in the list else prefill the
    /// manual input, region filters default to this
    /// video's region.
    private func openVideoDetailEdit() {
        guard let rel = item.rel, let bridge else {
            detailError = "网页未登录，无法修改"; return
        }
        detailEditLoading = true
        detailError = ""
        Task {
            let js = """
            let admin = true;
            try {
              const d = await (await fetch('/api/users')).json();
              if (!d || !d.me || d.me.role !== 'admin')
                admin = false;
            } catch (e) {}
            const v = (DATA.videos || [])
              .find(x => x.rel === rel);
            if (!v) return 'error novideo';
            const cur = videoStudioOf(v);
            const seen = new Map();
            for (const st of buildStudios()) {
              if (st.name) seen.set(st.region + ':' + st.name,
                {name: st.name, region: st.region,
                 count: st.count});
            }
            const studios = [...seen.values()].sort((a, b) =>
              b.count - a.count
              || a.name.localeCompare(b.name));
            const actors = (DATA.actors || [])
              .filter(a => !a.unknown)
              .map(a => ({name: a.name,
                display: actorDisplayName(a),
                count: a.count || 0,
                rating: ratingOf(a.name) || 0,
                region: regionOf(a),
                photo: photoOverrides[a.name]
                  || a.photo || null}));
            return JSON.stringify({admin: admin,
              studioName: cur.name || '',
              studioRegion: cur.region,
              actors: (v.actors || []).slice(),
              remark: v.remark || '',
              actorCandidates: actors,
              studioCandidates: studios,
              tagPool: (typeof allVideoTags === 'function'
                ? allVideoTags() : []),
              hasCover: !!(typeof COVERS !== 'undefined'
                && COVERS[rel])});
            """
            do {
                let text = try await bridge.eval(
                    js, arguments: ["rel": rel])
                detailEditLoading = false
                guard detailTagRel == rel else { return }
                guard let data = text.data(using: .utf8),
                      let payload = try? JSONDecoder().decode(
                        DetailEditPayload.self, from: data)
                else {
                    detailError = "资源库数据未读回，请先打开资源库并登录"
                    return
                }
                guard payload.admin else {
                    detailError = "只有管理员可以修改视频"
                    return
                }
                detailActorCandidates = payload.actorCandidates
                detailStudioCandidates =
                    payload.studioCandidates
                detailTagPool = payload.tagPool
                detailHasCover = payload.hasCover
                detailEditActors = payload.actors
                detailRemark = payload.remark ?? ""
                detailActorInput = ""
                if !["count", "name", "rating"]
                    .contains(detailActorSort) {
                    detailActorSort = "count"
                }
                let region = ["asia", "west"]
                    .contains(payload.studioRegion)
                    ? payload.studioRegion : "asia"
                detailRegion = region
                detailActorRegionFilter = region
                detailStudioRegionFilter = region
                detailStudioSearch = ""
                detailStudio = ""
                detailSelectedStudioName = ""
                detailSelectedStudioRegion = ""
                if !payload.studioName.isEmpty {
                    let hit = payload.studioCandidates.first {
                        $0.name == payload.studioName
                            && $0.region == region
                    } ?? payload.studioCandidates.first {
                        $0.name == payload.studioName
                    }
                    if let hit {
                        detailSelectedStudioName = hit.name
                        detailSelectedStudioRegion = hit.region
                        detailRegion = hit.region
                        detailStudioRegionFilter = hit.region
                    } else {
                        detailStudio = payload.studioName
                    }
                }
                detailEditMsg = ""
                detailCoverMsg = ""
                detailCoverDeleteArmed = false
                detailFramePicking = false
                detailEditing = true
            } catch {
                detailEditLoading = false
                detailError =
                    "修改打开失败：\(error.localizedDescription)"
            }
        }
    }

    /// 封面上传/更换 (modal: POST /api/cover/manual,
    /// 10MB, JPG/PNG/WebP/GIF; saved immediately, cover
    /// lives server-side only). A picked HEIC is
    /// re-encoded to JPEG first -- the modal's file
    /// picker simply cannot offer one.
    private func uploadDetailCover(_ raw: Data) {
        guard let rel = item.rel, let bridge else {
            detailCoverMsg = "网页未登录，无法保存"; return
        }
        var data = raw
        var mime = ""
        let head = [UInt8](raw.prefix(12))
        if head.count >= 3, head[0] == 0xFF, head[1] == 0xD8 {
            mime = "image/jpeg"
        } else if head.count >= 4, head[0] == 0x89,
                  head[1] == 0x50 {
            mime = "image/png"
        } else if head.count >= 3, head[0] == 0x47,
                  head[1] == 0x49, head[2] == 0x46 {
            mime = "image/gif"
        } else if head.count >= 12,
                  String(decoding: head[0..<4], as: UTF8.self)
                    == "RIFF",
                  String(decoding: head[8..<12], as: UTF8.self)
                    == "WEBP" {
            mime = "image/webp"
        } else if let image = UIImage(data: raw),
                  let jpeg = image.jpegData(
                    compressionQuality: 0.9) {
            data = jpeg
            mime = "image/jpeg"
        } else {
            detailCoverMsg = "只支持 JPG / PNG / WebP / GIF 图片"
            return
        }
        guard data.count <= 10 * 1024 * 1024 else {
            detailCoverMsg = "图片需在 10MB 以内"; return
        }
        detailCoverBusy = true
        let b64 = data.base64EncodedString()
        let shown = UIImage(data: data)
        Task {
            let js = """
            const bin = atob(b64);
            const buf = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++)
              buf[i] = bin.charCodeAt(i);
            const r = await fetch(
              '/api/cover/manual?rel='
                + encodeURIComponent(rel),
              {method: 'POST', headers: {'Content-Type': mime},
               body: new Blob([buf], {type: mime})});
            const j = await r.json().catch(() => ({}));
            if (!r.ok || !j.ok)
              return 'error ' + ((j && j.error) || r.status);
            if (typeof COVERS !== 'undefined')
              COVERS = j.covers || COVERS;
            const y = window.scrollY; route();
            window.scrollTo(0, y);
            return 'ok';
            """
            do {
                let out = try await bridge.eval(js, arguments: [
                    "rel": rel, "b64": b64, "mime": mime])
                detailCoverBusy = false
                if out == "ok" {
                    detailCoverImage = shown
                    detailHasCover = true
                    detailCoverDeleteArmed = false
                    detailCoverMsg = "封面已保存"
                } else {
                    detailCoverMsg = String(
                        out.dropFirst("error ".count))
                }
            } catch {
                detailCoverBusy = false
                detailCoverMsg = error.localizedDescription
            }
        }
    }

    /// 删除封面 (modal: first tap arms 确认删除封面？,
    /// second posts /api/cover/delete).
    private func deleteDetailCover() {
        guard detailCoverDeleteArmed else {
            detailCoverDeleteArmed = true; return
        }
        guard let rel = item.rel, let bridge else {
            detailCoverMsg = "网页未登录，无法保存"; return
        }
        detailCoverBusy = true
        Task {
            let js = """
            const r = await fetch(
              '/api/cover/delete?rel='
                + encodeURIComponent(rel),
              {method: 'POST',
               headers: {'Content-Type': 'application/json'},
               body: '{}'});
            const j = await r.json().catch(() => ({}));
            if (!r.ok || !j.ok)
              return 'error ' + ((j && j.error) || r.status);
            if (typeof COVERS !== 'undefined')
              COVERS = j.covers || COVERS;
            const y = window.scrollY; route();
            window.scrollTo(0, y);
            return 'ok';
            """
            do {
                let out = try await bridge.eval(
                    js, arguments: ["rel": rel])
                detailCoverBusy = false
                detailCoverDeleteArmed = false
                if out == "ok" {
                    detailCoverImage = nil
                    detailHasCover = false
                    detailCoverMsg = "封面已删除"
                } else {
                    detailCoverMsg = String(
                        out.dropFirst("error ".count))
                }
            } catch {
                detailCoverBusy = false
                detailCoverDeleteArmed = false
                detailCoverMsg = error.localizedDescription
            }
        }
    }

    /// 🎞 从视频选取: duration from
    /// /api/cover/frame/info, initial frame at 10%
    /// (modal default), previews via GET
    /// /api/cover/frame?t= debounced 300ms.
    private func openDetailFramePicker() {
        guard let rel = item.rel, let bridge else {
            detailCoverMsg = "网页未登录，无法保存"; return
        }
        detailCoverBusy = true
        Task {
            let js = """
            const r = await fetch(
              '/api/cover/frame/info?rel='
                + encodeURIComponent(rel));
            const j = await r.json().catch(() => ({}));
            if (!r.ok || !j.ok)
              return 'error ' + ((j && j.error) || r.status);
            return 'ok ' + (j.duration || 0);
            """
            do {
                let out = try await bridge.eval(
                    js, arguments: ["rel": rel])
                detailCoverBusy = false
                guard out.hasPrefix("ok "),
                      let dur = Double(out.dropFirst(3))
                else {
                    detailCoverMsg = String(
                        out.dropFirst("error ".count))
                    return
                }
                detailFrameDuration = dur
                detailFrameTime = dur > 10
                    ? (dur * 0.1).rounded(.down) : 0
                detailFrameImage = nil
                detailFrameMsg = ""
                detailFramePicking = true
                scheduleDetailFramePreview()
            } catch {
                detailCoverBusy = false
                detailCoverMsg = error.localizedDescription
            }
        }
    }
    private func scheduleDetailFramePreview() {
        guard detailFramePicking, let rel = item.rel,
              let bridge else { return }
        detailFrameSeq += 1
        let seq = detailFrameSeq
        let time = detailFrameTime
        detailFrameMsg = "抽帧中…"
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard seq == detailFrameSeq,
                  detailFramePicking else { return }
            let js = """
            const r = await fetch(
              '/api/cover/frame?rel='
                + encodeURIComponent(rel) + '&t=' + t);
            if (!r.ok) {
              const j = await r.json().catch(() => ({}));
              return 'error ' + ((j && j.error) || r.status);
            }
            const buf = new Uint8Array(
              await r.arrayBuffer());
            let bin = '';
            for (let i = 0; i < buf.length; i += 8192) {
              bin += String.fromCharCode.apply(
                null, buf.subarray(i, i + 8192));
            }
            return 'ok ' + btoa(bin);
            """
            do {
                let out = try await bridge.eval(js, arguments: [
                    "rel": rel, "t": time])
                guard seq == detailFrameSeq,
                      detailFramePicking else { return }
                if out.hasPrefix("ok "),
                   let data = Data(base64Encoded:
                        String(out.dropFirst(3))),
                   let image = UIImage(data: data) {
                    detailFrameImage = image
                    detailFrameMsg = ""
                } else {
                    detailFrameMsg = out.hasPrefix("error ")
                        ? String(out.dropFirst(6))
                        : "抽帧失败"
                }
            } catch {
                guard seq == detailFrameSeq else { return }
                detailFrameMsg = error.localizedDescription
            }
        }
    }
    private func useDetailFrameCover() {
        guard let rel = item.rel, let bridge else {
            detailFrameMsg = "网页未登录，无法保存"; return
        }
        detailCoverBusy = true
        detailFrameMsg = "抽帧中…"
        let time = detailFrameTime
        let shown = detailFrameImage
        Task {
            let js = """
            const r = await fetch(
              '/api/cover/frame?rel='
                + encodeURIComponent(rel) + '&t=' + t,
              {method: 'POST',
               headers: {'Content-Type': 'application/json'},
               body: '{}'});
            const j = await r.json().catch(() => ({}));
            if (!r.ok || !j.ok)
              return 'error ' + ((j && j.error) || r.status);
            if (typeof COVERS !== 'undefined')
              COVERS = j.covers || COVERS;
            const y = window.scrollY; route();
            window.scrollTo(0, y);
            return 'ok';
            """
            do {
                let out = try await bridge.eval(js, arguments: [
                    "rel": rel, "t": time])
                detailCoverBusy = false
                if out == "ok" {
                    detailCoverImage = shown
                    detailHasCover = true
                    detailCoverDeleteArmed = false
                    detailFramePicking = false
                    detailCoverMsg = "封面已保存"
                } else {
                    detailFrameMsg = String(
                        out.dropFirst("error ".count))
                }
            } catch {
                detailCoverBusy = false
                detailFrameMsg = error.localizedDescription
            }
        }
    }

    /// 详情封面：先读 PersistentImageCache 本地缓存（与列表
    /// 封面同一来源），未缓存则按需拉取一次；无 rel（相册/
    /// 文件/SMB）无服务端封面，直接不显示。
    private func loadDetailCover() async {
        // Self-test: no cover cache reads/writes for the
        // fixture item.
        guard !isSelfTest else { return }
        // Seed the tag editor when the panel (re)opens on a
        // different video; same-video reopen keeps local
        // edits (they were already saved server-side).
        if detailTagRel != item.rel {
            detailTagRel = item.rel
            detailTagList = item.tags
            detailTagInput = ""
            // Saved-edit overrides belong to the previous
            // video; never carry them onto the next one.
            detailSavedStudio = nil
            detailSavedActors = nil
            detailSavedRegion = nil
            detailEditing = false
            detailFramePicking = false
            detailCoverMsg = ""
            detailEditMsg = ""
            detailCoverDeleteArmed = false
            detailHasCover = false
            detailError = ""
            detailTagsLoaded = item.rel == nil
            if let rel = item.rel, let bridge {
                // Read the page's current list (source of
                // truth) before any add/remove can save.
                let js = """
                return JSON.stringify({tags:
                  (typeof videoTagsOf === 'function')
                    ? videoTagsOf(rel) : [],
                  pool: (typeof allVideoTags === 'function')
                    ? allVideoTags() : []});
                """
                if let text = try? await bridge.eval(
                        js, arguments: ["rel": rel]),
                   let data = text.data(using: .utf8),
                   let obj = try? JSONSerialization
                        .jsonObject(with: data)
                        as? [String: Any],
                   let list = obj["tags"] as? [String],
                   detailTagRel == rel {
                    detailTagList = list
                    detailTagPool = obj["pool"] as? [String]
                        ?? detailTagPool
                    detailTagsLoaded = true
                }
            }
        }
        detailCoverImage = nil
        guard let rel = item.rel else { return }
        // hasCover truth comes from the edit payload
        // (page COVERS); a loaded image also proves it.
        if let url = PersistentImageCache.shared
            .cachedCoverURL(rel: rel),
           let image = UIImage(contentsOfFile: url.path) {
            detailCoverImage = image
            detailHasCover = true
            return
        }
        if let url = await PersistentImageCache.shared
            .ensureCoverCached(rel: rel),
           let image = UIImage(contentsOfFile: url.path) {
            detailCoverImage = image
            detailHasCover = true
        }
    }

    private var subtitlePanelOverlay: some View {
        GeometryReader { geo in
            // Scott 2026-12-24 13:14「这个要缩窄靠右边
            // 效果是点击后选项浮现在手指下」+ 13:17 全局
            // 规则：主页约屏宽 60%（横屏封顶 340 不成
            // slab）、右边缘靠屏边 12pt、底边在「字幕」
            // 按钮上方 8pt，scale 锚点落在按钮中心正
            // 上方（bottomTrailing 附近朝向手指）。AI
            // 字幕/字幕设定内容多，略宽（72%/78%，封顶
            // 380/400）仍靠右锚字幕按钮，内部滚动。
            // Build 58 (Scott 13:59 不用原生): 选项主页
            // （60%）/AI 字幕（72%）/字幕设定（78%）
            // 同一浮动毛玻璃面板内切换，风格一致。
            let panelWidth: CGFloat = subtitlePanelPage == 0
                ? min(340, geo.size.width * 0.60)
                : subtitlePanelPage == 1
                ? min(380, geo.size.width * 0.72)
                : min(400, geo.size.width * 0.78)
            let geoFrame = geo.frame(in: .global)
            let panelBottom = subtitleButtonFrame == .zero
                ? 76
                : min(max(geoFrame.maxY
                              - subtitleButtonFrame.minY + 8, 76),
                      geo.size.height * 0.35)
            let fingerX: CGFloat = subtitleButtonFrame == .zero
                ? 0.85
                : min(max((subtitleButtonFrame.midX
                               - geoFrame.minX
                               - (geo.size.width - 12 - panelWidth))
                              / panelWidth, 0.3), 0.95)
            ZStack(alignment: .bottomTrailing) {
                Color.black.opacity(0.25).ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(chromeAnimation) {
                            showSubtitleMenu = false
                        }
                    }
                    .accessibilityLabel("关闭字幕菜单")
                    .accessibilityAddTraits(.isButton)
                VStack(spacing: 0) {
                    HStack {
                            Text(subtitlePanelPage == 0
                                 ? "字幕"
                                 : subtitlePanelPage == 1
                                 ? "AI 字幕" : "字幕设定")
                                .font(.headline)
                            Spacer()
                            Button {
                                withAnimation(chromeAnimation) {
                                    if subtitlePanelPage == 0 {
                                        showSubtitleMenu = false
                                    } else {
                                        subtitlePanelPage = 0
                                    }
                                }
                            } label: {
                                Image(systemName:
                                    subtitlePanelPage == 0
                                    ? "chevron.down"
                                    : "chevron.left")
                                    .font(.body.weight(.semibold))
                                    .frame(width: PlayerChrome.minTouchTarget,
                                           height: PlayerChrome.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(
                                subtitlePanelPage == 0
                                ? "关闭" : "返回字幕菜单")
                        }
                        .padding(.horizontal, 20).padding(.top, 14)
                        if subtitlePanelPage == 0 {
                            subtitleHomePage
                                .frame(height: 196)
                        } else if subtitlePanelPage == 1 {
                            subtitleMenu
                                .frame(maxHeight: max(
                                    180,
                                    min(geo.size.height * 0.62,
                                        geo.size.height
                                            - panelBottom - 90)))
                        } else {
                            subtitleSettingsPage
                                .frame(maxHeight: max(
                                    180,
                                    min(geo.size.height * 0.68,
                                        geo.size.height
                                            - panelBottom - 90)))
                        }
                }
                .frame(width: panelWidth)
                .floatingPanelStyle()
                .padding(.trailing, 12)
                .padding(.bottom, panelBottom)
                .transition(.scale(scale: 0.92,
                                   anchor: UnitPoint(x: fingerX, y: 1))
                    .combined(with: .opacity))
            }
        }
    }

    /// 字幕选项主页（浮动面板内）：AI 字幕/副字幕/
    /// 字幕设定行，状态副标 + 箭头，同 dd 式。
    private var subtitleHomePage: some View {
        VStack(spacing: 0) {
            optionRow(icon: "sparkles", title: "AI 字幕",
                      subtitle: subtitlesOnUI ? "已开启"
                                               : "未开启",
                      chevron: true) {
                withAnimation(chromeAnimation) {
                    subtitlePanelPage = 1
                }
            }
            optionRow(icon: "text.bubble",
                      title: "副字幕",
                      subtitle: "原文对照",
                      checked: showOriginalSubtitle) {
                showOriginalSubtitle.toggle()
            }
            optionRow(icon: "textformat.size",
                      title: "字幕设定",
                      subtitle: subtitleSizeModeLabel,
                      chevron: true) {
                withAnimation(chromeAnimation) {
                    subtitlePanelPage = 2
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.bottom, 8)
    }
    private var subtitleSizeModeLabel: String {
        let labels = ["小", "中等", "大", "超大", "自定义"]
        return labels[min(max(subtitleSizeMode, 0), 4)]
    }
    private var subtitleFontLabel: String {
        switch subtitleFontDesign {
        case "rounded": return "圆体"
        case "monospaced": return "等宽"
        case "serif": return "衬线"
        default: return "系统预设"
        }
    }
    // MARK: 字幕设定 style page
    private func styleColor(_ name: String) -> Color {
        switch name {
        case "yellow": return .yellow
        case "gray": return Color(white: 0.8)
        case "blue": return Color(red: 0.6, green: 0.8, blue: 1)
        case "green": return Color(red: 0.6, green: 1, blue: 0.7)
        case "pink": return Color(red: 1, green: 0.7, blue: 0.85)
        case "black": return .black
        case "custom":
            var v: UInt64 = 0
            Scanner(string: subtitleCustomColorHex).scanHexInt64(&v)
            return Color(red: Double((v >> 16) & 0xFF) / 255,
                         green: Double((v >> 8) & 0xFF) / 255,
                         blue: Double(v & 0xFF) / 255)
        default: return .white
        }
    }
    private var subtitleFontSize: CGFloat {
        [16, 20, 24, 30][min(max(subtitleSizeMode, 0), 3)]
            + (subtitleSizeMode == 4
               ? CGFloat(subtitleCustomSize) - 20 : 0)
    }
    @ViewBuilder
    private func styledSubtitleText(_ text: String,
                                    primary: Bool) -> some View {
        let size = primary ? subtitleFontSize
            : max(12, subtitleFontSize * 0.65)
        let design: Font.Design = subtitleFontDesign == "rounded"
            ? .rounded : subtitleFontDesign == "monospaced"
            ? .monospaced : subtitleFontDesign == "serif"
            ? .serif : .default
        Text(text)
            .font(.system(size: size,
                          weight: subtitleBold ? .semibold : .regular,
                          design: design))
            .foregroundColor(styleColor(subtitleTextColor)
                             .opacity(subtitleOpacity))
            .shadow(color: subtitlePreset == 1
                    ? styleColor(subtitleOutlineColor)
                    : subtitlePreset == 2
                    ? styleColor(subtitleShadowColor).opacity(0.7)
                    : .clear,
                    radius: subtitlePreset == 1
                    ? CGFloat(subtitleOutlineSize) / 2
                    : CGFloat(subtitleShadowSize) / 2,
                    y: subtitlePreset == 2
                    ? CGFloat(subtitleShadowOffset) : 0)
    }
    private func stepperRow(_ title: String, value: String,
                            minus: @escaping () -> Void,
                            plus: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.body)
            Spacer()
            HStack(spacing: 0) {
                Button { tapHaptic(); minus() } label: {
                    Image(systemName: "minus")
                        .frame(width: 40, height: 34)
                        .contentShape(Rectangle())
                }.accessibilityLabel("\(title)减少")
                Text(value).font(.body.monospacedDigit())
                    .frame(minWidth: 52)
                Button { tapHaptic(); plus() } label: {
                    Image(systemName: "plus")
                        .frame(width: 40, height: 34)
                        .contentShape(Rectangle())
                }.accessibilityLabel("\(title)增加")
            }
            .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .padding(.horizontal, 20).frame(minHeight: 48)
    }
    private func colorDots(selection: Binding<String>,
                           colors: [(String, Color)]) -> some View {
        HStack(spacing: 12) {
            ForEach(colors, id: \.0) { name, color in
                Button { tapHaptic(); selection.wrappedValue = name } label: {
                    Circle().fill(color)
                        .frame(width: 26, height: 26)
                        .overlay(Circle().stroke(
                            selection.wrappedValue == name
                            ? Color.primary : Color.secondary.opacity(0.4),
                            lineWidth: selection.wrappedValue == name ? 3 : 1))
                }
                .accessibilityLabel(name)
            }
        }
    }
    private var subtitleSettingsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Picker("大小", selection: $subtitleSizeMode) {
                    Text("小").tag(0); Text("中等").tag(1)
                    Text("大").tag(2); Text("超大").tag(3)
                    Text("自定义").tag(4)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20).padding(.vertical, 10)
                if subtitleSizeMode == 4 {
                    stepperRow("字号",
                               value: "\(Int(subtitleCustomSize))",
                               minus: { subtitleCustomSize = max(12, subtitleCustomSize - 1) },
                               plus: { subtitleCustomSize = min(40, subtitleCustomSize + 1) })
                }
                Toggle("字幕背景", isOn: $subtitleBackground)
                    .padding(.horizontal, 20).frame(minHeight: 48)
                HStack {
                    Text("微调").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("重置") {
                        subtitleDelay = 0; subtitleVerticalOffset = 0
                    }.font(.subheadline)
                }
                .padding(.horizontal, 20).padding(.top, 8)
                stepperRow("延迟显示",
                           value: String(format: "%.1fs", subtitleDelay),
                           minus: { subtitleDelay = max(-5, subtitleDelay - 0.1) },
                           plus: { subtitleDelay = min(5, subtitleDelay + 0.1) })
                stepperRow("垂直偏移",
                           value: "\(Int(subtitleVerticalOffset))",
                           minus: { subtitleVerticalOffset = max(-60, subtitleVerticalOffset - 2) },
                           plus: { subtitleVerticalOffset = min(60, subtitleVerticalOffset + 2) })
                Divider().padding(.horizontal, 20).padding(.vertical, 6)
                Button {
                    tapHaptic()
                    withAnimation(chromeAnimation) {
                        showFontOptions.toggle()
                    }
                } label: {
                    HStack {
                        Text("字体").foregroundColor(.primary)
                        Spacer()
                        Text(subtitleFontLabel)
                            .foregroundColor(.secondary)
                        Image(systemName: "chevron.right")
                            .rotationEffect(.degrees(
                                showFontOptions ? 90 : 0))
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 20).frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("字体")
                .accessibilityValue(subtitleFontLabel)
                if showFontOptions {
                    ForEach([("default", "系统预设"),
                             ("rounded", "圆体"),
                             ("monospaced", "等宽"),
                             ("serif", "衬线")],
                            id: \.0) { value, label in
                        Button {
                            tapHaptic()
                            subtitleFontDesign = value
                            showFontOptions = false
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "checkmark")
                                    .frame(width: 24)
                                    .opacity(subtitleFontDesign
                                             == value ? 1 : 0)
                                    .foregroundColor(.white)
                                Text(label)
                                    .foregroundColor(
                                        subtitleFontDesign == value
                                        ? .white : .primary)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(subtitleFontDesign
                                        == value
                                ? Color.panelSelection : .clear,
                                in: RoundedRectangle(
                                    cornerRadius: 12))
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(
                            subtitleFontDesign == value
                            ? .isSelected : [])
                    }
                }
                Toggle("粗体", isOn: $subtitleBold)
                    .padding(.horizontal, 20).frame(minHeight: 48)
                stepperRow("不透明度",
                           value: String(format: "%.1f", subtitleOpacity),
                           minus: { subtitleOpacity = max(0.2, subtitleOpacity - 0.1) },
                           plus: { subtitleOpacity = min(1, subtitleOpacity + 0.1) })
                Picker("预设", selection: $subtitlePreset) {
                    Text("预设").tag(0); Text("描边").tag(1)
                    Text("阴影").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20).padding(.vertical, 10)
                if subtitlePreset == 1 {
                    stepperRow("描边大小",
                               value: String(format: "%.1f", subtitleOutlineSize),
                               minus: { subtitleOutlineSize = max(0, subtitleOutlineSize - 0.5) },
                               plus: { subtitleOutlineSize = min(6, subtitleOutlineSize + 0.5) })
                    HStack {
                        Text("描边颜色"); Spacer()
                        colorDots(selection: $subtitleOutlineColor,
                                  colors: [("black", .black), ("white", .white),
                                           ("yellow", .yellow), ("blue", .blue)])
                    }
                    .padding(.horizontal, 20).frame(minHeight: 48)
                }
                if subtitlePreset == 2 {
                    stepperRow("阴影大小",
                               value: String(format: "%.1f", subtitleShadowSize),
                               minus: { subtitleShadowSize = max(0, subtitleShadowSize - 0.5) },
                               plus: { subtitleShadowSize = min(8, subtitleShadowSize + 0.5) })
                    stepperRow("阴影位置",
                               value: String(format: "%.1f", subtitleShadowOffset),
                               minus: { subtitleShadowOffset = max(-4, subtitleShadowOffset - 0.5) },
                               plus: { subtitleShadowOffset = min(6, subtitleShadowOffset + 0.5) })
                    HStack {
                        Text("阴影颜色"); Spacer()
                        colorDots(selection: $subtitleShadowColor,
                                  colors: [("black", .black), ("white", .white),
                                           ("gray", .gray), ("blue", .blue)])
                    }
                    .padding(.horizontal, 20).frame(minHeight: 48)
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("文字颜色")
                        Text(subtitleTextColor == "white" ? "纯白"
                             : subtitleTextColor == "custom" ? "自定义" : "")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    colorDots(selection: $subtitleTextColor,
                              colors: [("white", .white), ("yellow", .yellow),
                                       ("gray", Color(white: 0.8)),
                                       ("blue", Color(red: 0.6, green: 0.8, blue: 1)),
                                       ("green", Color(red: 0.6, green: 1, blue: 0.7)),
                                       ("pink", Color(red: 1, green: 0.7, blue: 0.85))])
                    ColorPicker("", selection: Binding(
                        get: { styleColor("custom") },
                        set: { color in
                            subtitleTextColor = "custom"
                            let ui = UIColor(color)
                            var r: CGFloat = 0, g: CGFloat = 0,
                                b: CGFloat = 0, a: CGFloat = 0
                            ui.getRed(&r, green: &g, blue: &b, alpha: &a)
                            subtitleCustomColorHex = String(
                                format: "%02X%02X%02X",
                                Int(r * 255), Int(g * 255), Int(b * 255))
                        }))
                    .labelsHidden().frame(width: 34)
                }
                .padding(.horizontal, 20).frame(minHeight: 56)
                Button("恢复预设") {
                    tapHaptic()
                    subtitleSizeMode = 1; subtitleCustomSize = 20
                    subtitleBackground = true; subtitleBold = true
                    subtitleOpacity = 1; subtitlePreset = 2
                    subtitleOutlineSize = 2; subtitleOutlineColor = "black"
                    subtitleShadowSize = 2; subtitleShadowColor = "black"
                    subtitleShadowOffset = 1; subtitleTextColor = "white"
                    subtitleFontDesign = "default"
                    subtitleVerticalOffset = 0; subtitleDelay = 0
                }
                .frame(maxWidth: .infinity).frame(minHeight: 50)
                Spacer(minLength: 16)
            }
        }
    }
    private var subtitleMenu: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "sparkles").font(.title3)
                    Text(controller.probingLanguage
                         ? "判断语言中（日语/英语）…"
                         : "\(langName(effectiveLang))\(manualLang == nil ? "（自动）" : "（手动）") → \(targetName)")
                        .font(.subheadline).foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 16)
                Divider().padding(.horizontal, 20)
                Button {
                    tapHaptic()
                    if subtitlesOnUI || pregenGenerating {
                        manualOff = true
                        translateGeneration += 1
                        controller.stop()
                        // Background generation keeps running.
                        if waitingForSubtitles { finishSubtitleWait(hint: nil) }
                    } else {
                        manualOff = false
                        // Normal playback: Apple streaming realtime.
                        // Pregeneration only via 生成字幕 button.
                        if pregenCues.isEmpty,
                           !loadLocalPregenIfExists(allowManual: true) {
                            applyTranslation(force: true)
                        }
                    }
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: subtitlesOnUI
                              ? "stop.circle.fill" : "play.circle.fill")
                            .font(.largeTitle)
                        Text(subtitlesOnUI
                             ? "关闭 AI 字幕" : "开启 AI 字幕")
                            .font(.body.weight(.medium))
                    }
                    .foregroundColor(subtitlesOnUI ? .red : .primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                }
                Divider().padding(.horizontal, 20)
                Button { withAnimation(chromeAnimation) { showTargetOptions.toggle() } } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "character.bubble").font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("将字幕翻译为").font(.body).foregroundColor(.primary)
                            Text(targetName).font(.subheadline.weight(.semibold))
                                .foregroundColor(.primary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .rotationEffect(.degrees(showTargetOptions ? 90 : 0))
                            .font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 16)
                }
                if showTargetOptions {
                    ForEach([("zh-Hans", "简体中文"), ("zh-Hant", "繁体中文")], id: \.0) { code, name in
                        Button { targetLanguage = code } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "checkmark").frame(width: 24)
                                    .opacity(targetLanguage == code ? 1 : 0)
                                    .foregroundColor(.white)
                                Text(name).font(.body)
                                    .foregroundColor(targetLanguage == code
                                                     ? .white : .primary)
                                Spacer()
                            }
                            .padding(.horizontal, 12).padding(.vertical, 12)
                            .background(targetLanguage == code
                                        ? Color.panelSelection : .clear,
                                        in: RoundedRectangle(cornerRadius: 12))
                            .padding(.horizontal, 8)
                            .frame(minHeight: PlayerChrome.minTouchTarget)
                            .contentShape(Rectangle())
                        }
                    }
                    .padding(.bottom, 8)
                }
                Divider().padding(.horizontal, 20)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("预生成字幕").font(.body).foregroundColor(.primary)
                        Text("点下方「生成字幕」才生成，不会自动生成；字幕只存本机")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 20).padding(.vertical, 14)
                if !pregenTrackModel.isEmpty && !pregenCues.isEmpty {
                    Text("已有预生成字幕：\(pregenTrackModel.capitalized) 模型 · \(pregenCues.count) 句（本机）")
                        .font(.footnote).foregroundColor(.secondary)
                        .padding(.horizontal, 20).padding(.bottom, 6)
                }
                if pregenGenerating {
                    // Progress in BOTH places (user 2026-12-22):
                    // here in the 字幕 menu and in 设置 › AI 字幕;
                    // never as an overlay over playback.
                    VStack(alignment: .leading, spacing: 6) {
                        Text(pregenPhase.isEmpty ? "生成字幕中…" : pregenPhase)
                            .font(.footnote.weight(.semibold))
                        ProgressView(value: pregenProgress)
                        HStack {
                            Text("\(Int(pregenProgress * 100))%")
                                .font(.caption).foregroundColor(.secondary)
                            Text(pregenManager.title)
                                .font(.caption).foregroundColor(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button { enterPregenPiP() } label: {
                                Image(systemName: "pip.enter")
                                    .frame(width: PlayerChrome.minTouchTarget,
                                           height: PlayerChrome.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("任务小窗")
                            Button("取消") { cancelPregen(fallbackToLive: true) }
                                .font(.footnote.weight(.semibold))
                                .frame(minWidth: PlayerChrome.minTouchTarget,
                                       minHeight: PlayerChrome.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 10)
                } else if pregenManager.retainedFailed {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("字幕生成未完成（任务已保留）")
                            .font(.footnote.weight(.semibold))
                        Text(pregenManager.title)
                            .font(.caption).foregroundColor(.secondary).lineLimit(1)
                        if !pregenManager.errorText.isEmpty {
                            Text(pregenManager.errorText)
                                .font(.caption).foregroundColor(.secondary).lineLimit(2)
                        }
                        HStack(spacing: 16) {
                            Button("继续生成") { pregenManager.continueRetained(fromPlayer: true) }
                                .font(.footnote.weight(.semibold))
                                .frame(minHeight: PlayerChrome.minTouchTarget)
                                .contentShape(Rectangle())
                            Button("重新生成") { pregenManager.regenerateRetained(fromPlayer: true) }
                                .font(.footnote.weight(.semibold))
                                .frame(minHeight: PlayerChrome.minTouchTarget)
                                .contentShape(Rectangle())
                            Spacer()
                            Button("取消任务") { pregenManager.dismissRetained() }
                                .font(.footnote).foregroundColor(.secondary)
                                .frame(minHeight: PlayerChrome.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 10)
                } else {
                    Button {
                        showSubtitleMenu = false
                        manualOff = false
                        startPregen(hold: false, force: !pregenCues.isEmpty)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "captions.bubble").frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("生成字幕").foregroundColor(.primary)
                                if !pregenCues.isEmpty {
                                    Text("已生成\(pregenTrackModel.isEmpty ? "" : " · \(pregenTrackModel.capitalized)")，点按重新生成")
                                        .font(.caption).foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 20).padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                }
                if !pregenCues.isEmpty || !pregenTrackModel.isEmpty
                    || PregenSubtitleCache.hasLocalTrack(videoID: pregenVideoID) {
                    Button(role: .destructive) {
                        showDeleteSubtitleConfirm = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "trash").foregroundStyle(.red).frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("删除字幕")
                                Text("删除本机预生成字幕")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 20).padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .bottomConfirmationDialog("删除本视频的全部本机字幕？",
                                        isPresented: $showDeleteSubtitleConfirm,
                                        titleVisibility: .visible) {
                        Button("删除字幕", role: .destructive) {
                            showSubtitleMenu = false
                            deletePregenTrack()
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("只删除当前视频在本机保存的全部预生成字幕（所有语言/模型），其他视频的本机字幕不受影响，也不影响服务端。")
                    }
                }
                Text("字幕只保存在本机，不上传服务端；重新生成会覆盖本机字幕。")
                    .font(.footnote).foregroundColor(.secondary)
                    .padding(.horizontal, 20).padding(.bottom, 10)
                Divider().padding(.horizontal, 20)
                Text("影片原声识别模型")
                    .font(.subheadline).foregroundColor(.secondary)
                    .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 6)
                // Header, checkmark and this label all read the one
                // resolved language (manual pick, else auto by region).
                modelRow(title: "自动辨识",
                         subtitle: "当前\(langName(effectiveLang))\(manualLang == nil ? "（自动）" : "（手动）")",
                         selected: manualLang == nil && !manualOff, statusLabel: nil) {
                    manualLang = nil; manualOff = false
                    pregenCues = []; pregenTrackModel = ""
                    if !loadLocalPregenIfExists(allowManual: true) { applyTranslation(force: true) }
                }
                ForEach(enabledSubtitleLanguages, id: \.self) { lang in
                    // Checkmark always sits on the language actually in
                    // use: the resolved auto language, or the manual pick.
                    modelRow(title: langName(lang), subtitle: nil,
                             selected: effectiveLang == lang && !manualOff && !controller.probingLanguage,
                             autoBadge: manualLang == nil && effectiveLang == lang && (isServerItem || probeLockedLang == lang),
                             statusLabel: statusLabel(for: lang)) {
                        if controller.probingLanguage || probeLockedLang != nil {
                            AppLog.write("subtitle", "probe manual override lang=\(lang) wasProbing=\(controller.probingLanguage) locked=\(probeLockedLang ?? "none")")
                        }
                        manualLang = lang; manualOff = false
                        // 未下载: tapping triggers the system download
                        // (speech asset + translation prepare prompt),
                        // then translation starts for this language.
                        if let status = modelStatuses[lang], !status.isReady,
                           !status.isUnsupported {
                            downloadModels(lang)
                        }
                        pregenCues = []; pregenTrackModel = ""
                        if !loadLocalPregenIfExists(allowManual: true) { applyTranslation(force: true) }
                    }
                }
                Spacer(minLength: 24)
            }
        }
        .task { await refreshModelStatuses() }
    }

    private func modelRow(title: String, subtitle: String?, selected: Bool,
                          autoBadge: Bool = false,
                          statusLabel: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 24)
                    .opacity(selected ? 1 : 0)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.title3)
                        .foregroundColor(selected ? .white
                                         : .primary)
                    if let subtitle {
                        Text(subtitle).font(.footnote)
                            .foregroundColor(selected
                                ? .white.opacity(0.75)
                                : .secondary)
                    } else if let statusLabel {
                        Text(statusLabel).font(.footnote)
                            .foregroundColor(selected
                                ? .white.opacity(0.75)
                                : .secondary)
                    }
                }
                Spacer()
                if autoBadge {
                    Text("自动").font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.panelSelection, in: Capsule())
                        .foregroundColor(.white)
                }
            }
            .foregroundColor(selected ? .white : .primary)
            .padding(.horizontal, 12).padding(.vertical, 12)
            .background(selected ? Color.panelSelection
                                 : .clear,
                        in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
    }


    /// Accurate per-component label; a language currently running
    /// (controller enabled on it) is usable, never labelled 未下载.
    private func statusLabel(for lang: String) -> String? {
        if downloadingLangs.contains(lang) { return "模型下载中…" }
        if controller.enabled && controller.sourceLang == lang { return nil }
        return modelStatuses[lang]?.menuLabel
    }
    private func refreshModelStatuses() async {
        // Fetch every language so installed-but-not-enabled
        // models can auto-appear in the menu above.
        for lang in AISubtitleLanguage.all.map(\.id) {
            modelStatuses[lang] = await AIModelStatus.fetch(langId: lang, target: targetLanguage)
        }
    }
    private func downloadModels(_ lang: String) {
        guard !downloadingLangs.contains(lang) else { return }
        downloadingLangs.insert(lang)
        Task {
            await AIModelStatus.downloadSpeech(langId: lang)
            await MainActor.run {
                #if canImport(Translation)
                if !needsTranslation(lang) {
                    downloadingLangs.remove(lang)
                } else {
                    // prepareTranslation in translationTask prompts the
                    // system translation-model download for this target.
                    prepareTranslationLang = lang
                    translationLang = lang
                    translationConfig = makeTranslationConfig(lang: lang)
                }
                #else
                downloadingLangs.remove(lang)
                #endif
            }
            await refreshModelStatuses()
        }
    }

    /// Prewarm recognition + translation for a language before it is
    /// needed (player open / next video). Translation prewarm checks
    /// availability off the hot path and only prepares the session
    /// when the model is already installed, so it never pops the
    /// system download prompt uninvited.
    private func prewarmTranslation(lang: String) {
        controller.warmUp(lang: lang)
        #if canImport(Translation)
        guard needsTranslation(lang), !warmedTranslationLangs.contains(lang),
              warmTranslationLang != lang else { return }
        Task {
            let status = await LanguageAvailability().status(
                from: Locale.Language(identifier: AIModelStatus.translationSourceId(for: lang)),
                to: Locale.Language(identifier: targetLanguage))
            guard status == .installed else { return }
            await MainActor.run {
                // Only claim the session slot if it is free or already
                // this language; never steal a running translation.
                guard translationLang == nil || translationLang == lang else { return }
                warmTranslationLang = lang
                if translationLang != lang {
                    translationLang = lang
                    translationConfig = makeTranslationConfig(lang: lang)
                } else {
                    translationConfig?.invalidate()
                }
            }
        }
        #endif
    }

    // MARK: 预生成字幕 (Whisper full-audio -> timestamped track)
    private var currentPregenCue: PregenCue? {
        // A landed track displays whether it came from the auto
        // toggle or the manual 生成字幕 button.
        guard !manualOff, !pregenCues.isEmpty else { return nil }
        _ = pregenTrackRevision
        // Exact player time, not the 0.25s-observer `current`:
        // right after generation finishes (playback was held, so
        // the observer was silent) `current` can be stale and the
        // cue at the real position would not show until a scrub.
        let playerTime = player?.currentTime().seconds
        let t = scrubbing ? scrubValue
            : (useVLC ? current
               : (playerTime?.isFinite == true ? playerTime! : current))
        return pregenCues.first { t - subtitleDelay >= $0.start && t - subtitleDelay < $0.end + 0.3 }
    }
    /// Generation/local-track completion: refresh playback time
    /// from the player and force the overlay to re-look-up the
    /// cue at that position right away.
    private func refreshPregenCueNow() {
        // VLC-only: `current` is the VLC clock (onClock); the dead
        // AVPlayer clock (~0) must not overwrite it or the cue at
        // the real position never shows.
        if !useVLC, let t = player?.currentTime().seconds, t.isFinite {
            current = t
            if !scrubbing { scrubValue = t }
        }
        pregenTrackRevision += 1
        let cue = currentPregenCue
        AppLog.write("pregen", "track ready cues=\(pregenCues.count) translatedEmpty=\(pregenCues.filter { $0.translated.isEmpty }.count) t=\(String(format: "%.1f", current)) cueNow=\(cue != nil)")
    }
    private var pregenVideoID: String {
        if let rel = item.rel { return "rel:" + rel }
        // Album items: stable localIdentifier key --
        // the resolved Photos file URL can change
        // between opens, the placeholder must never
        // key a subtitle track.
        if let id = item.photoAssetID {
            return "photo:" + id
        }
        if let id = item.smbServerID, let share = item.smbShare, let path = item.smbPath {
            return "smb:\(id.uuidString)|\(share)|\(path)"
        }
        return item.url.absoluteString
    }
    /// Existing local pregenerated track wins over realtime
    /// streaming: checked on open/switch (highest model tier
    /// first, legacy Medium tracks included). This only LOADS an existing track — generation
    /// still happens solely from the 生成字幕 button.
    @discardableResult
    private func loadLocalPregenIfExists(allowManual: Bool = false) -> Bool {
        // Self-test measures the realtime pipeline: a local
        // pregenerated track must never short-circuit it.
        guard !isSelfTest else { return false }
        // Global switch off: no auto-load; manual open passes allowManual.
        guard !manualOff, defaultTranslateEnabled || allowManual else { return false }
        // Before probe lock: a local track in either
        // language settles the language without probing.
        var langs = [effectiveLang]
        if audioProbing {
            langs.append(effectiveLang == "ja" ? "en" : "ja")
        }
        // Highest remaining tier first; legacy Medium tracks
        // (model removed in v5.7) still load via the raw key.
        for lang in langs {
            for modelRaw in ["small", "base", "medium"] {
                let key = PregenSubtitleCache.key(
                    videoID: pregenVideoID, lang: lang,
                    target: targetLanguage, modelRaw: modelRaw)
                if let cues = PregenSubtitleCache.load(key: key) {
                    pregenCues = cues
                    pregenTrackModel = modelRaw
                    if audioProbing { probeLockedLang = lang }
                    controller.stop()
                    refreshPregenCueNow()
                    AppLog.write("pregen", "local track prioritized model=\(modelRaw) lang=\(lang) cues=\(cues.count)")
                    return true
                }
            }
        }
        return false
    }
    /// Start background pregeneration (build 17): playback is
    /// NOT paused; leaving the player or watching another
    /// video does not cancel it. Build 40: while realtime
    /// subtitles run, generation itself pauses at chunk
    /// boundaries (resource contention) and resumes when
    /// realtime turns off / playback exits.
    /// When the track lands, completedRevision loads it here if
    /// this video is still open.
    private func startPregen(hold: Bool, force: Bool) {
        if isPhotoPlaceholder(item) {
            waitHint = "正在打开相册视频，稍后再生成字幕"
            return
        }
        // Never generate against the filename guess while the
        // audio probe has not locked the language yet.
        if controller.probingLanguage {
            AppLog.write("pregen", "generate deferred, language probe running")
            waitHint = "语言判断中，稍后再生成字幕"
            return
        }
        // Build 51: exact-key local hit needs no model at all;
        // anything that will actually generate goes through
        // the first-generation model choice gate.
        let selected = WhisperModel.selected
        let localHit = !force && PregenSubtitleCache.load(
            key: PregenSubtitleCache.key(
                videoID: pregenVideoID, lang: effectiveLang,
                target: targetLanguage, model: selected)) != nil
        if pregenManager.generating || localHit {
            beginPregen(model: selected, force: force)
            return
        }
        let heldItem = item, heldVideoID = pregenVideoID
        let heldLang = effectiveLang, heldTarget = targetLanguage
        pregenManager.gateModelChoice(intended: selected,
                                      host: .player) { model in
            // Generate for the tapped video through the
            // background manager (the player view is a
            // struct; a local-track hit already bypassed
            // the gate above, so this always generates).
            _ = PregenManager.shared.start(
                item: heldItem, videoID: heldVideoID,
                lang: heldLang, target: heldTarget,
                model: model, force: force)
        }
    }
    private func beginPregen(model: WhisperModel, force: Bool) {
        let ok = pregenManager.start(
            item: item, videoID: pregenVideoID, lang: effectiveLang,
            target: targetLanguage, model: model,
            force: force)
        if !ok {
            waitHint = pregenManager.errorText
            return
        }
        if !pregenManager.generating {
            // Local-track hit: load it now.
            _ = loadLocalPregenIfExists()
        } else {
            // Progress folded into 字幕 menu; no hint overlay.
        }
    }
    private func cancelPregen(fallbackToLive: Bool) {
        let wasOurs = pregenManager.videoID == pregenVideoID
        pregenManager.cancel()
        if fallbackToLive && wasOurs && pregenCues.isEmpty
            && !manualOff && defaultTranslateEnabled {
            applyTranslation()
        }
    }
    private func deletePregenTrack() {
        // Every local track for THIS video only (all languages,
        // targets and model tiers), never clearAll: other
        // videos' local subtitles stay untouched (user
        // 2026-12-22). Global clear lives in Settings only.
        let removed = PregenSubtitleCache.deleteAllForVideo(videoID: pregenVideoID)
        AppLog.write("pregen", "deleted local tracks count=\(removed)")
        pregenCues = []
        pregenTrackModel = ""
        pregenTrackRevision += 1
        waitHint = "本视频字幕已删除"
        if !manualOff && defaultTranslateEnabled { applyTranslation(force: true) }
    }
    /// (Re)start translation for the current video unless the user
    /// turned it off this session or disabled the default in Settings.
    private func applyTranslation(force: Bool = false,
                                  seekRestart: Bool = false) {
        // v1.0.4 single-engine: even VLC-only formats (WMV/TS/...)
        // get realtime subtitles now -- VLC's own decoded PCM
        // feeds the recognizer, no AVPlayer tap and no background
        // pregeneration needed. Existing local pregenerated
        // tracks still take priority (checked by callers).
        if !pregenCues.isEmpty && !manualOff {
            controller.stop()
            if waitingForSubtitles { finishSubtitleWait(hint: nil) }
            return
        }
        translateGeneration += 1
        // Build 115: a pipeline restart (language switch,
        // toggle, swipe) with a translation still pending
        // or in-flight invalidates that generation, so
        // only the latest restart's cues can land. Seek
        // paths already cleared/abandoned before calling
        // here, so they do not double-bump.
        if (pendingTranslationSeq > consumedTranslationSeq
                && !pendingTranslationText.isEmpty)
            || (translationInFlightSeq != 0
                && translationInFlightSeq
                    > abandonedTranslationSeq) {
            subtitleDisplayGeneration += 1
            abandonedTranslationSeq = max(
                abandonedTranslationSeq,
                pendingTranslationSeq, translationInFlightSeq)
            translationRetryTask?.cancel()
            translationRetryTask = nil
            retainedTranslationRetryText = ""
            firstCueTranslationFailures = 0
            AppLog.write("subtitle",
                "apply-translation generation bump displayGen=\(subtitleDisplayGeneration) abandonedSeq=\(abandonedTranslationSeq)")
        }
        // Build 112 rapid-seek: was the pipeline live?
        // Restarting it must not also prewarm a second
        // analyzer (warmUp below): prewarm + fresh start
        // raced for recognizer slots on every seek and
        // the second seek 1.6s later inherited the
        // contention (first result 10.4s).
        let wasLivePipeline = controller.enabled
        controller.clearSubtitles()
        lastSent = ""; pendingTranslationText = ""; deferredTranslations = []; consumedTranslationSeq = pendingTranslationSeq
        guard defaultTranslateEnabled || force, !manualOff,
              useVLC || player != nil else {
            if controller.enabled { controller.stop() }
            if waitingForSubtitles { finishSubtitleWait(hint: nil) }
            return
        }
        let lang = effectiveLang
        // Build 34: non-server sources without a manual pick
        // or locked language start the ja/en audio probe; lang
        // here is only the filename guess. 资源库 never probes.
        let probe = audioProbing
        if controller.enabled && controller.sourceLang != lang {
            // Language switch: clean the old recognizer fully
            // (cancel task, clear buffers, release old stream)
            // before opening the new language, so the old
            // language never holds a slot into the new session.
            AppLog.write("subtitle", "language switch clean \(controller.sourceLang)->\(lang)")
            controller.resetPipeline(reason: "language-switch")
            // Build 83 watchdog: language switch starved the
            // new analyzer ~14s (log 2026-12-25) because
            // FFmpeg stayed ahead-paused on the kept pacing
            // queue and emitted nothing. If no PCM arrives
            // within 2s, restart subtitle audio at the
            // picture clock.
            if useVLC {
                let gen = translateGeneration
                let engine = vlcEngine
                let ctl = controller
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard translateGeneration == gen,
                          ctl.enabled, !ctl.audioReceived else { return }
                    AppLog.write("subtitle", "language switch audio watchdog: no PCM in 2s, restarting audio at clock=\(String(format: "%.1f", current))")
                    engine.restartSubtitleAudioNow(at: current)
                }
            }
        } else if controller.enabled { controller.stop() }
        // Fresh pipeline: translation must re-prepare before
        // 字幕就绪再播放 can release (stale ready flags made the
        // wait finish instantly in v3.6).
        translationReadyLangs.remove(lang)
        controller.sourceLang = lang
        #if canImport(Translation)
        // Create the translation session now (only when the language
        // changed) so it warms while recognition starts, instead of
        // cold-starting on the first recognised sentence.
        if needsTranslation(lang) {
            if translationLang != lang {
                translationLang = lang
                translationConfig = makeTranslationConfig(lang: lang)
            } else if waitingForSubtitles {
                translationConfig?.invalidate()
            }
        }
        #endif
        // Start immediately (previously an artificial 0.6s delay sat
        // here): the tap attaches now and buffers audio while the
        // analyzer finishes preparing, and the waiting pill shows
        // until the first subtitle lands.
        // Build 101: earlier completed chunks of a
        // cumulative result enter as finals with their own
        // timing (queued behind any unconsumed final).
        controller.onCompletedSentence = { text, start, end, raw in
            guard controller.enabled else { return }
            sendForTranslation(text, final: true,
                               startOverride: start,
                               endOverride: end,
                               rawOverride: raw)
        }
        if probe {
            controller.probeGuessLang = lang
            controller.onProbeLocked = { locked in
                // Winner already runs as the main pipeline;
                // only the translation session must follow.
                probeLockedLang = locked
                lastSent = ""; pendingTranslationText = ""; deferredTranslations = []; consumedTranslationSeq = pendingTranslationSeq
                translateGeneration += 1
                #if canImport(Translation)
                if needsTranslation(locked), translationLang != locked {
                    translationLang = locked
                    translationConfig = makeTranslationConfig(lang: locked)
                }
                #endif
                prewarmTranslation(lang: locked)
            }
        } else {
            controller.probeGuessLang = nil
            controller.onProbeLocked = nil
            // Prewarm only a cold start; a seek/language
            // restart builds its analyzer immediately and
            // a parallel prewarm only burns a slot.
            if !wasLivePipeline {
                controller.warmUp(lang: lang)
            }
        }
        if useVLC {
            // VLC decoded PCM -> recognizer; AVPlayer stays paused.
            controller.start(player: nil,
                             externalBox: vlcEngine.subtitleAudioBox,
                             seekRestart: seekRestart)
        } else {
            controller.start(player: player,
                             seekRestart: seekRestart)
        }
        prewarmTranslation(lang: lang)
        if probe {
            // Warm the other language too: lock may land there.
            prewarmTranslation(lang: lang == "ja" ? "en" : "ja")
        }
        if items.indices.contains(index + 1) {
            prewarmTranslation(lang: autoLang(for: items[index + 1]))
        }
        // Language change / retry while holding playback re-checks
        // the timeout-free wait for the new pipeline.
        if waitingForSubtitles { beginSubtitleWait() }
    }

    // MARK: 字幕就绪再播放
    private var shouldWaitForSubtitles: Bool { false } // v5.8: never hold playback for subtitles; prewarm, play immediately, subtitles follow.
    private func translationReady(lang: String) -> Bool {
        if !needsTranslation(lang) { return true }
        #if canImport(Translation)
        return translationReadyLangs.contains(lang)
        #else
        return true
        #endif
    }
    /// Hold playback with NO timeout (user 2026-12-21): the
    /// first translated subtitle must be in place before playback
    /// starts; past any preset time it still does not auto-play.
    /// Only the first subtitle landing, or the user manually
    /// pressing play / tapping the pill, releases the hold.
    private func beginSubtitleWait() { waitingForSubtitles = false; AppLog.write("subtitle", "prewarm done, playback starts immediately; subtitles follow") }
    private func checkSubtitleReady() {
        // Auto-play only when the first ACTUAL translated subtitle
        // is displayed — recognizer/translation-session readiness
        // alone never releases playback, and there is no timeout
        // fallback: manual play is the only other release.
        guard waitingForSubtitles, !scrubbing,
              controller.enabled, !controller.translated.isEmpty
        else { return }
        AppLog.write("subtitle", "wait released: first translated subtitle displayed")
        finishSubtitleWait(hint: nil)
    }
    private func finishSubtitleWait(hint: String?) {
        guard waitingForSubtitles else { return }
        waitingForSubtitles = false
        if let hint {
            waitHint = hint
            let gen = waitGeneration
            Task { [self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await MainActor.run {
                    guard waitGeneration == gen else { return }
                    waitHint = ""
                }
            }
        }
        if useVLC { vlcEngine.setUserPlaying(true) }
        else { player?.play(); if speed != 1 { player?.rate = speed } }
        isPlaying = true
    }

    /// One brief subtitle-bar explanation per pause episode
    /// (build 40, build 42 playback reason): only while
    /// generation is actually waiting at a boundary,
    /// auto-hides after 3.5s so it never sits over the
    /// subtitles. Realtime need not be on -- an open
    /// player alone pauses generation now.
    private func maybeShowPregenPauseHint() {
        guard pregenManager.pausedForLive
                || pregenManager.pausedForPlayback,
              pregenManager.generating,
              !pregenPauseHintShown else { return }
        pregenPauseHintShown = true
        pregenPauseHintSeq += 1
        let seq = pregenPauseHintSeq
        withAnimation(chromeAnimation) { pregenPauseHint = true }
        AppLog.write("pregen", "pause hint shown in subtitle bar")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard seq == pregenPauseHintSeq else { return }
            withAnimation(chromeAnimation) { pregenPauseHint = false }
        }
    }

    private func start() {
        guard player == nil else { return }
        let bundle = Bundle.main
        let version = bundle.object(
            forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "?"
        let build = bundle.object(
            forInfoDictionaryKey: "CFBundleVersion")
            as? String ?? "?"
        AppLog.write("player",
            "playback open version=\(version) build=\(build) quality=\(playerQuality) effective=\(effectiveQuality) mbps=\(String(format: "%.2f", RemoteAdaptive.shared.abrSnapshot.mbps)) supported=\(bandwidthSupportedQuality) recommended=\(recommendedQuality) locked=\(qualityLocked)")
        if isSelfTest {
            current = max(initialPosition, 0)
            scrubValue = current
            selfTest?.record(SelfTestPlaybackEvent(
                kind: .playbackOpen, current: current,
                detail: "quality=\(playerQuality) effective=\(effectiveQuality) supported=\(bandwidthSupportedQuality) mbps=\(String(format: "%.2f", RemoteAdaptive.shared.abrSnapshot.mbps)) recommended=\(recommendedQuality) locked=\(qualityLocked)"))
        }
        index = items.firstIndex(where: { $0.url == url }) ?? 0
        // VLC mode: no AVPlayerItem at all until fallback.
        // Creating one starts its resource loader streaming
        // the same file (SMB range reads / HTTP), competing
        // with VLC + FFmpeg for the session/bandwidth.
        let firstItem = useVLC ? AVPlayerItem(asset: AVURLAsset(url: URL(string: "yuanku-empty://none")!))
            : (SMBStreaming.makeItem(for: item)
               ?? PlayerPrecacheManager.shared.preparedItem(for: item.url)
               ?? AVPlayerItem(url: item.url))
        // Deep forward buffer on the FIRST item too (v8.1): it
        // previously had no explicit buffer, so 4K LAN playback
        // stalled while ddPlayer (large cache) played smoothly.
        PlayerPrecacheManager.shared.configure(firstItem)
        let p = AVPlayer(playerItem: firstItem)
        p.automaticallyWaitsToMinimizeStalling = true
        player = p
        p.volume = useVLC ? 0 : 1
        p.isMuted = useVLC // VLC owns sound; AV never audible in VLC mode
        // Single-engine VLC (v1.0.4): AVPlayer is never played in
        // VLC mode (kept only as a fallback if VLC fails to open);
        // no alignment wiring, VLC clock is the only clock.
        vlcEngine.avTimeProvider = nil
        vlcEngine.avSetPlaying = nil
        vlcEngine.avSeekTo = nil
        vlcEngine.avUnsupported = useVLC
        // Subtitle timing alignment (v1.0.6): stamp recognised
        // audio with the VLC clock (the only clock).
        // Build 43: that clock is the guard-corrected one
        // (raw only when the corrected reading is stale),
        // so a picture-clock jump cannot release pacing /
        // FFmpeg decoding minutes ahead during the
        // correction window. Same provider feeds the
        // controller, the PCM pacing box and FFmpeg's
        // ahead-limit; VLCEngine.load reassigns the FFmpeg
        // provider to raw on every load, so onClock below
        // re-asserts this one each tick.
        let clockEngine = vlcEngine
        let corrected = correctedClock
        controller.clockProvider = { [weak clockEngine, corrected] in
            guard let clockEngine else { return nil }
            let raw = Double(clockEngine.player.time.intValue) / 1000
            return corrected.now(raw: raw >= 0 ? raw : nil)
        }
        vlcEngine.subtitleAudioBox.clockProvider = controller.clockProvider
        vlcEngine.ffmpegAudio.clockProvider = controller.clockProvider
        // Capture the engine, not self: referencing vlcOnly here
        // captures the view struct and makes @State assignments
        // below illegal in this escaping closure.
        let engine = vlcEngine
        vlcEngine.onClock = { [weak engine] vlcTime, vlcDuration, vlcPlaying in
            // Build 115 clock jump: raw position moved >3s
            // beyond wall-clock expectation with no seek /
            // scrub in flight. Subtitle audio+recognizer
            // still read the old position, so every cue
            // lands stale (lag 15.9-17s in build114 log).
            // Reanchor both to the new raw immediately and
            // drop old cues (no preserved Chinese).
            let tickWallNow = Date()
            // Build 115 (17:18 seek log follow-up): a jump
            // while paused counts too -- expected position
            // is then prev itself, and subtitles must
            // reanchor before resume or they read the old
            // position. prev/vlcTime > 1 guards reload
            // transients reporting 0. Seek/scrub in flight
            // stays exempt (that path reanchors itself).
            if let prev = lastClockTickValue,
               vlcTime.isFinite, vlcTime > 1, prev > 1,
               !scrubbing,
               seekAnchorTarget == nil,
               tickWallNow.timeIntervalSince(lastClockJumpAt) > 2 {
                let elapsed = tickWallNow
                    .timeIntervalSince(lastClockTickAt)
                let rate = vlcPlaying
                    ? Double(engine?.player.rate ?? 1) : 0
                let expected = prev + elapsed
                    * min(max(rate, 0), 2)
                let jumpDelta = vlcTime - expected
                if abs(jumpDelta) > 3, elapsed < 30 {
                    lastClockJumpAt = tickWallNow
                    AppLog.write("player",
                        "clock jump detected prev=\(String(format: \"%.1f\", prev)) expected=\(String(format: \"%.1f\", expected)) raw=\(String(format: \"%.1f\", vlcTime)) delta=\(String(format: \"%.1f\", jumpDelta)) elapsedSec=\(String(format: \"%.2f\", elapsed)); reanchoring subtitle audio+recognizer, dropping old cues")
                    current = max(vlcTime, 0)
                    restartSubtitlesAnchored(
                        reason: "clock-jump",
                        preserveChinese: false)
                    engine?.restartSubtitleAudioNow(
                        at: max(vlcTime, 0))
                }
            }
            if vlcTime.isFinite, vlcTime >= 0 {
                lastClockTickValue = vlcTime
                lastClockTickAt = tickWallNow
            }
            // Duration bound for every clock consumer:
            // invalid readings are rejected downstream.
            correctedClock.setDuration(vlcDuration)
            engine?.subtitleAudioBox.setClockDuration(vlcDuration)
            // Build 43: vlcTime is VLCEngine tick's
            // guard-corrected position; republish it for
            // the display gate / pacing / FFmpeg
            // ahead-limit before any early return below
            // (scrubbing / fallback must not starve it --
            // staleness fallback covers a stopped tick).
            // Re-assert the FFmpeg provider too: load()
            // rewires it to the raw clock on every load.
            if let anchor = seekAnchorTarget {
                let landed = vlcTime.isFinite && (
                    seekAnchorFrom <= anchor
                        ? vlcTime >= anchor - 2
                        : vlcTime <= anchor + 2)
                if landed {
                    seekAnchorTarget = nil
                    AppLog.write("player",
                        "seek anchor landed target=\(String(format: "%.1f", anchor)) vlc=\(String(format: "%.1f", vlcTime))")
                    scheduleSeekPreviewUpgrade()
                    correctedClock.update(
                        corrected: vlcTime,
                        playing: vlcPlaying,
                        rate: Double(
                            engine?.player.rate ?? 1))
                } else {
                    // Frozen at the stopped target:
                    // progress, labels and subtitle
                    // pacing all resume from here.
                    correctedClock.update(
                        corrected: anchor, playing: false,
                        rate: 1)
                }
            } else {
                correctedClock.update(
                    corrected: vlcTime, playing: vlcPlaying,
                    rate: Double(engine?.player.rate ?? 1))
            }
            if let engine {
                engine.ffmpegAudio.clockProvider =
                    controller.clockProvider
            }
            // Duration from VLC even in dual-engine mode: when the
            // muted AVPlayer cannot load (4K), its duration stayed
            // 0 and the UI showed 00:00 / -00:00.
            // Build 101: a reload at position can make VLC
            // report remaining length only (44.5 for an
            // 89.5s fixture); never shrink a known full
            // duration to that remainder -- it poisoned
            // reopen clamping and ended detection.
            if vlcDuration.isFinite, vlcDuration > 0,
               duration <= 0 || vlcDuration >= duration - 2 {
                duration = vlcDuration
            }
            // Build 54 info toast: VLC knows the real picture
            // size for every source (SMB / VLC-only formats
            // included, where AVAsset cannot read tracks).
            // Build 74/96: videoSize can still hold the
            // PREVIOUS video's size while the new one opens.
            // Trust it only when VLC's current media is the
            // exact expected picture URL for this item/tier.
            // That URL may be origproxy/HLS loopback, never
            // the original server item URL.
            let currentPicURL = engine?.currentMediaURL
            let picSize = engine?.player.videoSize ?? .zero
            if currentPicURL != nil,
               currentPicURL == expectedPictureURL {
                if infoToastPending || infoToastVisible {
                    collectVLCInfoToast(engine?.player.media)
                }
                if vlcDuration > 0,
                   picSize.width > 0, picSize.height > 0 {
                    if videoPixelSize != picSize {
                        videoPixelSize = picSize
                    }
                    if infoToastPending {
                        showInfoToast(pixelSize: picSize)
                    }
                } else if infoToastPending {
                    logInfoBadgeBlocked(
                        current: currentPicURL, size: picSize,
                        reason: vlcDuration > 0
                            ? "videoSize-zero" : "duration-zero")
                }
            } else if infoToastPending {
                logInfoBadgeBlocked(
                    current: currentPicURL, size: picSize,
                    reason: expectedPictureURL == nil
                        ? "no-expected-url"
                        : (currentPicURL == nil
                           ? "no-current-url" : "stale-current-url"))
            }
            guard engine?.avUnsupported == true, !scrubbing,
                  !vlcFallbackToAV else { return }
            if let anchor = seekAnchorTarget {
                current = anchor
            } else if vlcTime.isFinite, vlcTime >= 0,
                      vlcDuration <= 0
                        || vlcTime <= vlcDuration
                            + max(2, vlcDuration * 0.005) {
                current = max(vlcTime, 0)
            }
            // UI play/pause mirrors USER intent, never
            // VLC's transient .playing-while-buffering:
            // the tick used to flip isPlaying back true
            // after a pause tap, so pause looked dead
            // and every tap re-paused (build 83).
            isPlaying = engine?.userWantsPlaying ?? vlcPlaying
        }
        vlcEngine.onPictureCover = { shown, at in
            pictureCoverShown = shown
            pictureCoverAnchor = at
            if !shown { pictureCoverFailed = false }
            if shown, let rel = item.rel, !isSelfTest {
                pictureCoverImage = nil
                if let url = PersistentImageCache.shared
                    .cachedCoverURL(rel: rel),
                   let img = UIImage(
                    contentsOfFile: url.path) {
                    pictureCoverImage = img
                } else {
                    Task {
                        if let url = await PersistentImageCache
                            .shared.ensureCoverCached(rel: rel),
                           let img = UIImage(
                            contentsOfFile: url.path) {
                            pictureCoverImage = img
                        }
                    }
                }
            }
            AppLog.write("player", "picture cover shown=\(shown) at=\(String(format: "%.1f", at))")
            // Build 100: cover on/off timestamps are the
            // scrub black-screen metric; publish now, not
            // on the next 250ms snapshot tick.
            if isSelfTest { publishSelfTestSnapshot() }
        }
        vlcEngine.onPictureCoverFailed = { failed, at in
            pictureCoverFailed = failed
            pictureCoverAnchor = at
            if failed {
                AppLog.write("player", "picture cover failed UI at=\(String(format: "%.1f", at))")
            }
        }
        vlcEngine.onPictureStall = { stalled, at in
            pictureStalled = stalled
            if stalled {
                stallHintAt = Date()
                AppLog.write("player", "picture stall hint at=\(String(format: "%.1f", at))")
            }
            if isSelfTest { publishSelfTestSnapshot() }
        }
        // Engine stall recovery: a seek-position mismatch
        // still forces 480p first (position truth before
        // quality), but a plain/true freeze during 原画
        // playback downgrades by bandwidth -- 9.7Mbps ->
        // 1080p, >=2.4Mbps -> 720p, below -> 480p -- and
        // repeated stalls keep walking down one tier.
        // Playback resumes from the stall anchor;
        // subtitles share it via reloadPicture's
        // pacing/audio restart.
        vlcEngine.onStallAutoDowngrade = { at, reason in
            guard useVLC, isServerItem(item) else { return false }
            current = max(at, 0.5)
            seekAnchorFrom = current
            seekAnchorTarget = current
            let prior = effectiveQuality
            // Build 101: this closure can read a stale
            // @AppStorage tier (build 100 original switch
            // reloaded 720); the engine hint is current.
            let hint = vlcEngine.qualityHint
            if Self.qualityTiers.contains(hint), hint != "auto" {
                AppLog.write("player", "manual quality sticky reason=\(reason) tier=\(hint) at=\(String(format: "%.1f", at))")
                announce("画面卡顿，正在恢复播放")
                // Build 114: same-tier reload alone kept
                // a dead vout (build113 original stayed
                // size 0); rebuild vout, tier unchanged.
                vlcEngine.rebuildVoutForRecovery(
                    reason: "manual-sticky-\(reason)")
                reloadPictureQuality(hint)
                return true
            }
            if isManualQuality {
                AppLog.write("player", "manual quality sticky reason=\(reason) tier=\(playerQuality) at=\(String(format: "%.1f", at))")
                announce("画面卡顿，正在按\(qualityLabel)恢复播放")
                vlcEngine.rebuildVoutForRecovery(
                    reason: "manual-sticky-\(reason)")
                reloadPictureQuality(playerQuality)
                return true
            }
            let target = reason == "seek-mismatch"
                ? seekRecoveryQuality : stallDowngradeQuality
            let curIdx = Self.qualityTiers
                .firstIndex(of: prior) ?? 0
            let targetIdx = Self.qualityTiers
                .firstIndex(of: target) ?? 3
            if curIdx < targetIdx {
                let mbps = RemoteAdaptive.shared
                    .abrSnapshot.mbps
                AppLog.write("player", "stall auto-downgrade \(prior) -> \(target) reason=\(reason) mbps=\(String(format: "%.2f", mbps)) netTestMbps=\(String(format: "%.2f", storedNetTestDownloadMbps)) at=\(String(format: "%.1f", at)) locked=\(qualityLocked)")
                if reason == "seek-mismatch" {
                    enterSeek480Preview(prior: prior)
                } else {
                    enterQualityPreview(target: target,
                                        prior: prior)
                }
                announce("画面卡顿，已自动切 \(target)p")
                reloadPictureQuality(target)
                if qualityLocked {
                    scheduleSeekPreviewUpgrade()
                }
                // Finite downgrade ladder: if 1080p/720p
                // freezes again, allow the next tier down
                // instead of the once-per-anchor record
                // trapping playback on a stalled tier.
                if target != "360" {
                    vlcEngine.allowNextStallDowngrade()
                }
            } else {
                AppLog.write("player", "stall auto-rebuild tier=\(prior) at=\(String(format: "%.1f", at)) reason=\(reason)")
                announce("画面卡顿，正在恢复播放")
                reloadPictureQuality(prior)
            }
            return true
        }
        vlcEngine.onFailed = {
            // AVPlayer cannot open this format at all: falling
            // back would only swap VLC for a black screen.
            // Keep VLC (it may still recover) and say so plainly.
            if avUnsupportedFormat {
                AppLog.write("player", "vlc failed but AVPlayer cannot open format, no fallback name=\(item.title)")
                playbackError = "这个视频暂时打不开，请把 App 日志发给我"
                return
            }
            AppLog.write("player", "fallback to AVPlayer picture name=\(item.title)")
            // Single audio: stop+mute VLC BEFORE AVPlayer makes
            // any sound; watchdog/PiP cannot restart it.
            vlcEngine.stopForFallback()
            vlcFallbackToAV = true
            if (player?.currentItem?.asset as? AVURLAsset)?.url.scheme == "yuanku-empty" {
                let real = SMBStreaming.makeItem(for: item)
                    ?? PlayerPrecacheManager.shared.preparedItem(for: item.url)
                    ?? AVPlayerItem(url: item.url)
                PlayerPrecacheManager.shared.configure(real)
                player?.replaceCurrentItem(with: real)
            }
            player?.isMuted = false
            player?.volume = 1
            player?.play()
            // Realtime subtitles switch to the AVPlayer tap now
            // that VLC/FFmpeg PCM is stopped.
            if pregenCues.isEmpty && !manualOff && defaultTranslateEnabled {
                applyTranslation(force: true)
            }
            // No "VLC 无法打开" claim here: that was a false
            // report while the fallback was still opening. The
            // AV item status handler reports a real failure.
        }
        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { t in
            // Single-engine VLC: AVPlayer is paused; its clock must
            // never overwrite the VLC clock.
            if useVLC && !vlcFallbackToAV { return }
            // Never fight the slider while scrubbing.
            if !scrubbing {
                if let anchor = seekAnchorTarget {
                    let landed = seekAnchorFrom <= anchor
                        ? t.seconds >= anchor - 2
                        : t.seconds <= anchor + 2
                    if landed {
                        seekAnchorTarget = nil
                        current = max(t.seconds, 0)
                    } else {
                        current = anchor
                    }
                } else {
                    current = max(t.seconds, 0)
                }
                isPlaying = p.rate > 0
                if t.seconds > 0.1 {
                    RemoteAdaptive.shared.markFirstFrame()
                }
            }
            if let d = p.currentItem?.duration.seconds, d.isFinite, d > 0 { duration = d }
            if let currentItem = p.currentItem {
                let statusKey = "\(currentItem.status.rawValue)|\(currentItem.error?.localizedDescription ?? "")|\(p.timeControlStatus.rawValue)"
                if statusKey != lastItemStatusLog {
                    lastItemStatusLog = statusKey
                    AppLog.write("player", "av item status=\(currentItem.status.rawValue) timeControl=\(p.timeControlStatus.rawValue) duration=\(String(format: "%.1f", currentItem.duration.seconds.isFinite ? currentItem.duration.seconds : -1)) error=\(currentItem.error?.localizedDescription ?? "none") name=\(item.title)")
                    if currentItem.status == .failed {
                        playbackError = "播放失败：\(currentItem.error?.localizedDescription ?? "未知错误")（日志已记录）"
                    } else if currentItem.status == .readyToPlay {
                        playbackError = ""
                    }
                }
            }
        }
        // Parallel startup (build 18, dd-style): VLC picture+
        // sound FIRST, before resolution/precache/pregen/
        // recognizer work; FFmpeg + recognition follow in the
        // background and subtitles catch up.
        if useVLC {
            let startAt = isSelfTest ? max(initialPosition, 0) : 0
            let picURL = pictureURL(for: item, quality: effectiveQuality, startSec: startAt)
            noteExpectedPictureURL(picURL, reason: "start")
            vlcEngine.sync(url: picURL, time: startAt, playing: true, rate: speed, smb: SMBStreaming.descriptor(for: item), audioURL: vlcURL(for: item), audioStreamTemplate: audioStreamTemplate(for: item, quality: effectiveQuality))
            if transcodeActive { fetchTranscodeDuration() }
            maybeStartAutoNetTest()
        }
        seekFirstCueStartedAt = Date()
        seekFirstCueShown = false
        seekFirstCueTarget = isSelfTest ? max(initialPosition, 0) : 0
        armInfoToast()
        loadResolution(item.url)
        schedulePrecache()
        if loadLocalPregenIfExists() {
            if !useVLC { p.play() }
            isPlaying = true
            loadRating()
            return
        }
        applyTranslation() // prewarms recognizer + translation
        if !useVLC { p.play() } // VLC already playing via sync above
        isPlaying = true // play immediately; subtitles follow
        loadRating()
    }
    private func load(_ it: PlaylistItem) {
        // Album placeholder: resolve first, load after.
        // switchTo normally routes these, this guards
        // any other caller from feeding yuanku-photo://
        // to VLC/FFmpeg.
        if isPhotoPlaceholder(it) {
            resolvePhotoItem(at: index)
            return
        }
        pictureStalled = false
        seekPreviewUpgradeWork?.cancel()
        seekPreviewUpgradeWork = nil
        seekPreviewQuality = nil
        seekPreviewRestoreQuality = nil
        // Build 83 (Scott): manual language pick survives
        // swipe/episode change for the whole player session
        // (log 2026-12-25: manual ja lost on swipe, probe
        // re-ran and guessed en again). Manual off likewise.
        // Audio-probe lock stays per-video: next video
        // re-probes unless a manual pick is in force.
        probeLockedLang = nil
        seekSubtitleStartAt = nil
        seekFirstCueStartedAt = Date()
        seekFirstCueShown = false
        seekFirstCueTarget = 0
        if controller.enabled { controller.stop() }
        controller.clearSubtitles()
        lastSent = ""
        let cache = PlayerPrecacheManager.shared
        let resume = cache.stopPosition(for: it.url)
        seekAnchorTarget = nil
        current = resume; scrubValue = resume; duration = 0; resolution = ""
        videoPixelSize = .zero
        vlcFallbackToAV = false; playbackError = ""; lastItemStatusLog = ""
        let nextItem = useVLC ? AVPlayerItem(asset: AVURLAsset(url: URL(string: "yuanku-empty://none")!))
            : (SMBStreaming.makeItem(for: it) ?? cache.preparedItem(for: it.url) ?? AVPlayerItem(url: it.url))
        cache.configure(nextItem)
        player?.replaceCurrentItem(with: nextItem)
        if resume > 1 {
            player?.seek(to: CMTime(seconds: resume, preferredTimescale: 600),
                         toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
                         toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
        }
        showControls = true
        vlcEngine.avUnsupported = useVLC
        if useVLC {
            player?.pause() // single engine: AVPlayer never streams
            player?.isMuted = true
            player?.volume = 0
            let picURL = pictureURL(for: it, quality: effectiveQuality, startSec: resume)
            noteExpectedPictureURL(picURL, reason: "load")
            vlcEngine.sync(url: picURL, time: resume, playing: true, rate: speed, smb: SMBStreaming.descriptor(for: it), audioURL: vlcURL(for: it), audioStreamTemplate: audioStreamTemplate(for: it, quality: effectiveQuality))
            if transcodeActive { fetchTranscodeDuration() }
            maybeStartAutoNetTest()
        }
        armInfoToast()
        loadResolution(it.url)
        schedulePrecache()
        pregenCues = []; pregenTrackModel = ""
        if loadLocalPregenIfExists() {
            isPlaying = true
            if !useVLC { player?.play(); if speed != 1 { player?.rate = speed } }
            loadRating()
            return
        }
        applyTranslation() // prewarms recognizer + translation
        isPlaying = true
        if !useVLC { player?.play(); if speed != 1 { player?.rate = speed } } // play immediately; subtitles follow
        loadRating()
    }
    /// Pre-cache next head + previous stop point; evict outside the
    /// prev/current/next window; warm translation for the language.
    private func schedulePrecache() {
        guard !isSelfTest else { return }
        let cache = PlayerPrecacheManager.shared
        // v6.2: in VLC mode AV+VLC already stream the same file;
        // precache downloads starved the muted AV subtitle
        // source into a ~50s stall (log 03:14). Skip precache
        // fetching in VLC mode; warm-up below still runs.
        if cache.isEnabled && !useVLC {
            var keep: Set<URL> = [item.url]
            // Album placeholders are not files: never
            // precache a yuanku-photo:// URL (and do
            // not let it evict a resolved neighbour's
            // stop position). Resolved neighbours map
            // to real URLs in items and warm normally.
            if items.indices.contains(index + 1),
               !isPhotoPlaceholder(items[index + 1]) {
                keep.insert(items[index + 1].url)
                cache.prepareNext(url: items[index + 1].url)
            }
            if items.indices.contains(index - 1),
               !isPhotoPlaceholder(items[index - 1]) {
                keep.insert(items[index - 1].url)
                cache.preparePrevious(url: items[index - 1].url, duration: duration)
            }
            cache.evict(keeping: keep)
        }
        // Pre-warm recognition + translation for this video and the
        // next in order, before either starts playing.
        if defaultTranslateEnabled && !manualOff && !audioProbing {
            controller.warmUp(lang: effectiveLang) // prewarm kept in VLC mode too
            prewarmTranslation(lang: effectiveLang)
            if items.indices.contains(index + 1) {
                prewarmTranslation(lang: autoLang(for: items[index + 1]))
            }
        }
    }

    // MARK: Scrubbing (throttled preview seeks, no slider fighting)

    /// dd 更多选单 panel (Scott 2026-12-24 screenshot;
    /// narrowed + anchored to the … button same day
    /// 「这个弹窗缩窄 由...浮动 靠边」): ~58% of screen
    /// width (320pt cap in landscape), floating from the
    /// top-bar … -- right edge aligned with the button's
    /// right edge, 6pt below it, scale/opacity anchored
    /// top-trailing so it grows out of / shrinks back
    /// into the …. Floating frosted-glass rounded panel,
    /// centred header entry, divider, then icon+name rows
    /// with grey status subtitles and chevrons for rows
    /// that open something. Only existing 源库 items:
    /// 评分 (header + stars), 删除本视频字幕, 报告问题 --
    /// no 音轨/画质增强/播放顺序/定时关闭/片头片尾/收藏/
    /// 影片笔记 (源库 has none of those). Rows always
    /// show (Scott 2026-12-24: 设置里的「更多选单」开关
    /// 只控制右上角 … 按钮本身显隐，不控制面板内容). Tapping
    /// outside closes; row actions are the original logic.
    /// Top-bar slot (Scott 2026-12-24 13:26): one spot,
    /// three possible occupants. Tap performs the current
    /// occupant (画面适配 floating panel / system route
    /// picker / manual PiP); long-press opens the floating
    /// 替换为 panel anchored at the button to swap the
    /// occupant (Scott 13:59 不用原生 contextMenu),
    /// persisted in playerTopSlotAction. Manual PiP here is
    /// the same toggle as the … panel entry, so 设置
    /// 「退后台启动小窗」never blocks it.
    @ViewBuilder
    private var topSlotButton: some View {
        Group {
            switch topSlotAction {
            case "airplay":
                Button {
                    guard Date() > suppressTopSlotTapUntil
                    else { return }
                    tapHaptic()
                    presentRoutePicker()
                } label: {
                    Image(systemName: "airplayvideo")
                        .font(.title2.weight(.semibold))
                        .foregroundColor(.white)
                        .frame(width: PlayerChrome.minTouchTarget,
                               height: PlayerChrome.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("投屏")
                .accessibilityValue(airPlayActive ? "已连接" : "未连接")
                .background {
                    // Hidden system picker anchored at the
                    // slot; presentRoutePicker fires its
                    // button. Kept in the hierarchy (not
                    // hit-testable) so the picker presents.
                    AirPlayButton { routePickerBox.view = $0 }
                        .frame(width: 1, height: 1)
                        .opacity(0.01)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            case "pip":
                Button {
                    guard Date() > suppressTopSlotTapUntil
                    else { return }
                    tapHaptic()
                    guard PiPManager.shared.isSupported else {
                        announce("小窗不支持")
                        return
                    }
                    manualPiPToggle()
                } label: {
                    Image(systemName: "pip.enter")
                        .font(.title2.weight(.semibold))
                        .foregroundColor(.white)
                        .opacity(PiPManager.shared.isSupported ? 1 : 0.35)
                        .frame(width: PlayerChrome.minTouchTarget,
                               height: PlayerChrome.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("小窗播放")
                .accessibilityValue(PiPManager.shared.isSupported
                                    ? "画中画" : "不支持")
            default:
                // dd 画面适配 (Scott 2026-12-24): floating
                // panel with checkmarked mode + 画面比例
                // expansion, persisted choices (13:59
                // 不用原生 Menu).
                Button {
                    guard Date() > suppressTopSlotTapUntil
                    else { return }
                    tapHaptic()
                    withAnimation(chromeAnimation) {
                        showSubtitleMenu = false
                        optionPanel = optionPanel == .aspect
                            ? nil : .aspect
                    }
                } label: {
                    Image(systemName: aspectSymbol)
                        .font(.title2.weight(.semibold))
                        .frame(width: PlayerChrome.minTouchTarget,
                               height: PlayerChrome.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("画面适配")
                .accessibilityValue(aspectModeLabel)
            }
        }
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .global)
        } action: { topSlotFrame = $0 }
        // Build 61 fix (Scott 2026-12-24 15:19「长按更换
        // 不生效」): .onLongPressGesture on the Group
        // wrapping a Button never fires -- the Button's
        // own press gesture wins arbitration and swallows
        // the parent long-press, so the 替换为 panel never
        // opened (tap worked, hold did nothing).
        // simultaneousGesture lets the long-press recognize
        // alongside the Button press; the Button action
        // still fires on release, so it stays suppressed
        // (below). The sequenced DragGesture only starts
        // after the long-press succeeds and ends at finger
        // lift, which is when the suppression window is
        // shortened -- holding for seconds no longer
        // outlives a fixed 1s window and lets the release
        // tap toggle 画面适配 / fire 投屏/小窗 over the
        // freshly opened panel. While held, suppression
        // runs 10s (self-heals if the touch is cancelled
        // and the sequence never ends); the panel's own
        // onClose honours the same window so the release
        // landing on its dimmer cannot tap-close it in
        // the same touch. Short tap: long-press fails,
        // sequence never starts, Button action unchanged.
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45,
                             maximumDistance: 20)
                .onEnded { _ in
                    tapHaptic()
                    suppressTopSlotTapUntil =
                        Date().addingTimeInterval(10)
                    withAnimation(chromeAnimation) {
                        showSubtitleMenu = false
                        optionPanel = .topSlot
                    }
                    AppLog.write("player",
                        "top slot long-press -> replace panel")
                }
                .sequenced(before:
                    DragGesture(minimumDistance: 0))
                .onEnded { _ in
                    suppressTopSlotTapUntil =
                        Date().addingTimeInterval(0.6)
                })
        .accessibilityActions {
            Button("替换顶栏按钮") {
                withAnimation(chromeAnimation) {
                    optionPanel = .topSlot
                }
            }
        }
        .onChange(of: topSlotAction) { _, new in
            tapHaptic()
            let name = new == "airplay" ? "投屏"
                : new == "pip" ? "小窗" : "画面适配"
            announce("顶栏按钮已替换为\(name)，长按可再换")
            AppLog.write("player", "top slot -> \(new)")
        }
        .onChange(of: aspectMode) { _, _ in
            tapHaptic()
            // Entering/leaving pinch resets zoom.
            pinchScale = 1; pinchLastScale = 1
            pinchOffset = .zero
            pinchLastOffset = .zero
            announce("画面适配：\(aspectModeLabel)")
        }
        .onAppear { refreshAirPlayActive() }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)) { _ in
            refreshAirPlayActive()
        }
    }
    /// Fire the hidden AVRoutePickerView's own button so
    /// the system route picker opens anchored at the slot.
    private func presentRoutePicker() {
        guard let picker = routePickerBox.view else {
            AppLog.write("player", "route picker tap ignored: no picker view")
            return
        }
        func findButton(_ view: UIView) -> UIButton? {
            if let button = view as? UIButton { return button }
            for sub in view.subviews {
                if let button = findButton(sub) { return button }
            }
            return nil
        }
        if let button = findButton(picker) {
            button.sendActions(for: .touchUpInside)
        } else {
            AppLog.write("player", "route picker tap ignored: no button in picker")
        }
    }
    private func refreshAirPlayActive() {
        airPlayActive = AVAudioSession.sharedInstance()
            .currentRoute.outputs
            .contains { $0.portType == .airPlay }
    }
    @ViewBuilder
    /// Build 56: custom scrub bar. The system Slider thumb
    /// rendered as a huge white capsule on iOS 27 (Scott
    /// screenshot); this is a 4pt track + 14pt knob with a
    /// 44pt touch area. Scrub semantics are unchanged:
    /// beginScrub on first touch, previewSeek while
    /// dragging, endScrub on release.
    private var scrubBar: some View {
        GeometryReader { geo in
            let total = max(scrubbing && scrubDuration > 0 ? scrubDuration : duration, 1)
            let value = min(max(displayCurrent, 0), total)
            let fraction = CGFloat(value / total)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3))
                    .frame(height: 4)
                Capsule().fill(.white)
                    .frame(width: max(4, geo.size.width * fraction),
                           height: 4)
                Circle().fill(.white)
                    .frame(width: 14, height: 14)
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                    .offset(x: min(max(geo.size.width * fraction - 7, 0),
                                   max(geo.size.width - 14, 0)))
            }
            .frame(height: PlayerChrome.minTouchTarget)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    if !scrubbing { beginScrub() }
                    let f = min(max(drag.location.x / max(geo.size.width, 1), 0), 1)
                    scrubValue = Double(f) * total
                    previewSeek(to: scrubValue)
                }
                .onEnded { _ in
                    if scrubbing { endScrub() }
                })
        }
        .frame(height: PlayerChrome.minTouchTarget)
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(fmt(displayCurrent))，共 \(fmt(duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: jump(by: Double(seekForwardSeconds))
            case .decrement: jump(by: -Double(seekBackwardSeconds))
            @unknown default: break
            }
        }
    }
    private func beginScrub() {
        // Build 50: rapid begin/end toggling at the same
        // target (log 2026-12-24) must not stop the
        // recognizer each time; skip isolation for a
        // re-begin inside the debounce window. If the
        // drag then lands elsewhere, endScrub's target
        // check falls through to the full seek path.
        scrubSkipIsolation = useVLC
            && Date().timeIntervalSince(lastSeekEndAt) < 0.6
            && abs(current - lastSeekEndTarget) < 0.05
        if scrubSkipIsolation {
            AppLog.write("subtitle", "scrub begin deduped (same target <600ms, recognizer kept)")
        }
        scrubbing = true
        seekAnchorTarget = nil
        seekAnchorFrom = current
        scrubSessionActive = true
        scrubDuration = max(duration, current, 1)
        previewSeekWork?.cancel(); previewSeekWork = nil
        lastPreviewSeek = .distantPast
        lastPreviewSeekTarget = current
        previewSeekCount = 0
        seekBaselineAt = nil
        vlcEngine.alignmentSuspended = true
        scrubValue = current
        // Build 46: capture user intent, not transient state --
        // isPlaying mirrors VLC's state and reads false during
        // a buffering pause, which made release stay paused.
        wasPlayingBeforeScrub = useVLC ? vlcEngine.userWantsPlaying : (player?.rate ?? 0) > 0
        wasSubtitleEnabledBeforeScrub = controller.enabled
        player?.pause()
        if useVLC {
            vlcEngine.setUserPlaying(false)
            // Seek isolation (v1.0.8): stop recognition now and
            // drop the PCM queue, so old-position audio/results
            // can never land at the new position. PCM arriving
            // during the scrub is dropped by the box (no consumer);
            // endScrub re-anchors pacing at the target and
            // restarts recognition there.
            if controller.enabled && !scrubSkipIsolation { controller.stop() }
            // Prewarm while the user is still dragging so the
            // recognizer + translation session are hot on release
            // instead of cold-starting in endScrub.
            if pregenCues.isEmpty && !manualOff && !audioProbing {
                controller.warmUp(lang: effectiveLang)
                prewarmTranslation(lang: effectiveLang)
            }
            if !scrubSkipIsolation { vlcEngine.subtitleAudioBox.clearPending() }
            AppLog.write("subtitle", "scrub begin isolate vlc=\(String(format: "%.1f", current)) wasPlaying=\(wasPlayingBeforeScrub) wasSubtitle=\(wasSubtitleEnabledBeforeScrub)")
        }
        // The subtitle wait (no timeout) stays held while
        // scrubbing; endScrub re-checks it. Clearing subtitles
        // bumps the generation, so
        // results from the old position can never land — the
        // recognizer is restarted at the new position in endScrub.
        if !scrubSkipIsolation {
            translateSeq += 1; translateDebounce?.cancel()
            controller.clearSubtitles()
            // Build 103: clear displayQueue / displayedCue /
            // pendingProvisional too, not only controller +
            // deferred -- old cues resurfaced after release.
            clearSubtitleDisplayState(reason: "scrub-begin")
        }
    }
    /// One throttled VLC preview seek (build 33): picture only,
    /// playback stays paused (beginScrub), recognition stays
    /// stopped until endScrub's full seek restarts it, so
    /// preview frames never pollute subtitles.
    private func performVLCPreviewSeek(to seconds: Double) {
        // HLS preview-seek would spam segment generation
        // restarts; the frame lands on release instead.
        if transcodeActive {
            lastPreviewSeek = Date()
            lastPreviewSeekTarget = seconds
            previewSeekCount += 1
            return
        }
        lastPreviewSeek = Date()
        lastPreviewSeekTarget = seconds
        previewSeekCount += 1
        vlcEngine.previewSeek(to: seconds)
        AppLog.write("player", "scrub preview seek count=\(previewSeekCount) target=\(String(format: "%.1f", seconds))")
    }
    private func previewSeek(to seconds: Double) {
        guard scrubbing else { return }
        if useVLC {
            current = seconds
            // Throttle + dedupe: at most one seek per 200ms and
            // only when the thumb moved >1s from the last
            // preview frame; faster VLC seeks stutter/black out.
            guard abs(seconds - lastPreviewSeekTarget) > 1.0 else { return }
            let elapsed = Date().timeIntervalSince(lastPreviewSeek)
            if elapsed >= 0.2 {
                previewSeekWork?.cancel(); previewSeekWork = nil
                performVLCPreviewSeek(to: seconds)
            } else {
                // Trailing seek: if the thumb stops inside the
                // throttle window, still land the frame on the
                // final drag position instead of a stale one.
                previewSeekWork?.cancel()
                let work = DispatchWorkItem { [self] in
                    guard scrubbing, useVLC,
                          abs(scrubValue - lastPreviewSeekTarget) > 1.0
                    else { return }
                    performVLCPreviewSeek(to: scrubValue)
                }
                previewSeekWork = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + (0.2 - elapsed), execute: work)
            }
            return
        }
        let now = Date()
        guard now.timeIntervalSince(lastPreviewSeek) > 0.25 else { return }
        lastPreviewSeek = now
        seekGeneration += 1
        let gen = seekGeneration
        player?.currentItem?.cancelPendingSeeks()
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                     toleranceBefore: CMTime(seconds: 2, preferredTimescale: 600),
                     toleranceAfter: CMTime(seconds: 2, preferredTimescale: 600)) { _ in
            Task { @MainActor in if gen == seekGeneration { current = seconds } }
        }
    }
    private func endScrub() {
        // Release fires once per drag/jump session:
        // duplicate onEnded / jump re-entry must not
        // issue a second full seek at the same target.
        guard scrubSessionActive else {
            AppLog.write("player", "seek end ignored reason=no-active-scrub-session target=\(String(format: "%.1f", scrubValue))")
            return
        }
        scrubSessionActive = false
        previewSeekWork?.cancel(); previewSeekWork = nil
        scrubbing = false
        // Jump path: current is still the pre-jump
        // position. Scrub path: preview already moved
        // current to the thumb, keep beginScrub's from.
        if abs(current - scrubValue) > 0.05 {
            seekAnchorFrom = current
        }
        seekAnchorTarget = max(scrubValue, 0.5)
        current = seekAnchorTarget ?? scrubValue
        AppLog.write("player",
            "seek anchor set target=\(String(format: "%.1f", seekAnchorTarget ?? 0)) from=\(String(format: "%.1f", seekAnchorFrom))")
        vlcEngine.alignmentSuspended = false
        // Dragging to exactly 0 stalls VLC at time 0 (user log
        // 2026-12-22); land at 0.5s.
        if scrubValue < 0.5 { scrubValue = 0.5 }
        if useVLC,
           abs(scrubValue - lastSeekEndTarget) < 0.05,
           Date().timeIntervalSince(lastSeekEndAt) < 0.6 {
            AppLog.write("subtitle", "seek end deduped target=\(String(format: "%.1f", scrubValue)) (same target <600ms, pipeline kept)")
            if wasPlayingBeforeScrub { vlcEngine.setUserPlaying(true) }
            isPlaying = wasPlayingBeforeScrub
            return
        }
        lastSeekEndAt = Date(); lastSeekEndTarget = scrubValue
        if useVLC {
            current = scrubValue
            seekSubtitleStartAt = Date()
            seekFirstCueStartedAt = Date()
            seekFirstCueShown = false
            seekFirstCueTarget = scrubValue
            seekSubtitleTarget = scrubValue
            seekBaselineAt = Date()
            translateSeq += 1; translateDebounce?.cancel()
            controller.clearSubtitles()
            clearSubtitleDisplayState(reason: "scrub-end")
            AppLog.write("subtitle", "seek end target=\(String(format: "%.1f", scrubValue)) wasPlaying=\(wasPlayingBeforeScrub) previewSeeks=\(previewSeekCount)")
            // Build 103 first-cue timing contract, logged so
            // a late first cue is attributable: server-audio
            // restarts at the release target (engine seek /
            // reload schedule), pacing seek-boosts, the
            // first-cue window (20s) gives provisional gate
            // 0.35s + 250ms throttle + translation priority,
            // and the display queue starts empty so no
            // min-duration hold can delay the first cue.
            AppLog.write("subtitle",
                "seek end subtitle restart target=\(String(format: "%.1f", scrubValue)) firstCueWindowSec=20 provisionalGateSec=0.35 seekBoost=true quality=\(effectiveQuality) kind=\(mediaKind(for: expectedPictureURL)) displayGen=\(subtitleDisplayGeneration)")
            // Engine seek re-anchors PCM pacing at the target and
            // arms the seek-stall watchdog; recognition restarts
            // immediately and pacing holds its audio until the
            // picture clock actually advances from the target.
            if beginOriginalRemoteSeek480(
                target: scrubValue,
                playing: wasPlayingBeforeScrub) {
                // 480p reload handled picture + audio
                // anchor; upgrade after landing/stable.
            } else {
                // HLS transcode seek stays in-playlist;
                // original LAN seek stays in-file.
                vlcEngine.seek(to: scrubValue,
                               resumePlaying: wasPlayingBeforeScrub)
            }
            // Restart recognition at the new position: pre-seek PCM
            // in the box is cleared by applyTranslation's stop().
            if pregenCues.isEmpty,
               !manualOff,
               wasSubtitleEnabledBeforeScrub || defaultTranslateEnabled {
                applyTranslation(force: wasSubtitleEnabledBeforeScrub,
                                 seekRestart: true)
            }
            if wasPlayingBeforeScrub { vlcEngine.setUserPlaying(true) }
            isPlaying = wasPlayingBeforeScrub
            return
        }
        // Time from scrub release to the first translated subtitle
        // at the new position (logged in onChange of translated;
        // pregenerated tracks log immediately below).
        seekSubtitleStartAt = Date()
        seekSubtitleTarget = scrubValue
        seekBaselineAt = Date()
        AppLog.write("subtitle", "seek end target=\(String(format: "%.1f", scrubValue)) waiting first translated subtitle")
        translateSeq += 1; translateDebounce?.cancel()
        controller.clearSubtitles()
        clearSubtitleDisplayState(reason: "scrub-end-av")
        seekGeneration += 1
        let gen = seekGeneration
        let target = scrubValue
        current = target
        player?.currentItem?.cancelPendingSeeks()
        player?.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                     toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                     toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { [self] _ in
            Task { @MainActor in
                guard gen == seekGeneration, !scrubbing else { return }
                // Restart recognition at the new position (the old
                // pipeline was invalidated by the generation bump).
                if !pregenCues.isEmpty && !manualOff {
                    if let t0 = seekSubtitleStartAt {
                        AppLog.write("subtitle", "seek subtitle recoveryMs=\(Int(Date().timeIntervalSince(t0) * 1000)) target=\(String(format: "%.1f", seekSubtitleTarget)) source=pregen")
                        seekSubtitleStartAt = nil
                    }
                    // Timestamped track: seek is exact, no restart.
                    if wasPlayingBeforeScrub {
                        if useVLC { vlcEngine.setUserPlaying(true) }
                        else { player?.play(); if speed != 1 { player?.rate = speed } }
                        isPlaying = true
                    } else { isPlaying = false }
                    return
                }
                let wantSubtitles = !manualOff
                    && (wasSubtitleEnabledBeforeScrub || defaultTranslateEnabled)
                // 字幕就绪再播放 also applies after scrubbing: hold
                // at the seek target until the first translated
                // subtitle lands (no timeout; tap pill / play
                // button starts manually). Only when playback was
                // running (or
                // an initial subtitle wait is already in progress);
                // scrubbing while paused stays paused.
                let holdForSubtitles = false // v5.8: scrub resume immediately, subtitles follow
                if holdForSubtitles {
                    waitingForSubtitles = true; isPlaying = false; player?.pause()
                }
                if wantSubtitles {
                    applyTranslation(force: wasSubtitleEnabledBeforeScrub,
                                     seekRestart: true)
                }
                if holdForSubtitles && waitingForSubtitles {
                    // Re-check the (timeout-free) wait for the
                    // restarted pipeline; checkSubtitleReady plays
                    // as soon as the first translated subtitle
                    // lands. (applyTranslation may already have
                    // finished the wait if subtitles failed to start.)
                    beginSubtitleWait()
                } else if !waitingForSubtitles {
                    if wasPlayingBeforeScrub { player?.play(); if speed != 1 { player?.rate = speed } }
                    isPlaying = wasPlayingBeforeScrub
                } else {
                    isPlaying = false
                }
            }
        }
    }
    /// Build 55 快进/快退 jump (double-tap / side buttons):
    /// lands through the existing endScrub seek path, so seek
    /// isolation, PCM pacing re-anchor, recognition restart and
    /// play/pause intent are exactly the scrub-release ones --
    /// no new seek parameters. Target clamped to the media.
    private func jump(by delta: Double) {
        guard !controlsLocked, !scrubbing else { return }
        tapHaptic()
        // Rapid repeats in the same direction accumulate
        // from the previous target (YouTube style), so
        // +10 -> +20 -> +30 even before playback position
        // catches up; switching direction starts over.
        let now = Date()
        let accumulating = seekFeedbackTotal != 0
            && seekFeedbackForward == (delta > 0)
            && (seekFeedbackLastAt.map {
                now.timeIntervalSince($0) < 0.9 } ?? false)
        // Build 104: the jump base is the VLC raw clock,
        // the authoritative picture position -- not the
        // UI `current`, which is anchor-frozen during a
        // seek and otherwise only as fresh as the last
        // clock tick (build-103 self-test: from UI 48
        // the +10 jump landed raw 60.9). Precedence:
        // rapid-repeat accumulation target, then a
        // pending seek anchor (raw has not landed there
        // yet, so raw would jump from the OLD position),
        // then raw when it is sane (finite, in range,
        // not reset/diverged far from the UI clock
        // during a reload), else the UI clock.
        let uiCurrent = current
        let rawClock = useVLC
            ? Double(vlcEngine.player.time.intValue) / 1000
            : -1
        let rawValid = rawClock.isFinite && rawClock >= 0
            && (duration <= 0 || rawClock <= duration + 2)
            && (uiCurrent <= 0.5
                || abs(rawClock - uiCurrent) <= 15)
        let base = accumulating ? seekFeedbackTarget
            : (seekAnchorTarget
               ?? (rawValid ? rawClock : uiCurrent))
        var target = base + delta
        if duration > 0 { target = min(target, duration) }
        target = max(target, 0)
        // Sync the UI clock to the authoritative base so
        // endScrub records seekAnchorFrom = base (its
        // landed test compares against that from-value),
        // not the stale UI position.
        current = base
        wasPlayingBeforeScrub = useVLC
            ? vlcEngine.userWantsPlaying : (player?.rate ?? 0) > 0
        wasSubtitleEnabledBeforeScrub = controller.enabled
        scrubSessionActive = true
        scrubDuration = max(duration, target, 1)
        scrubValue = target
        seekFeedbackSeq += 1
        let seq = seekFeedbackSeq
        seekFeedbackLastAt = now
        withAnimation(.easeOut(duration: 0.15)) {
            seekFeedbackForward = delta > 0
            seekFeedbackTotal = accumulating
                ? seekFeedbackTotal + Int(abs(delta))
                : Int(abs(delta))
            seekFeedbackTarget = target
        }
        announce(delta < 0
                 ? "快退\(seekFeedbackTotal)秒"
                 : "快进\(seekFeedbackTotal)秒")
        Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            await MainActor.run {
                guard seekFeedbackSeq == seq else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    seekFeedbackTotal = 0
                }
            }
        }
        vlcEngine.suppressCoverUntil =
            Date().addingTimeInterval(3)
        AppLog.write("player", "jump delta=\(Int(delta)) from=\(String(format: "%.1f", base)) target=\(String(format: "%.1f", target)) uiCurrent=\(String(format: "%.1f", uiCurrent)) raw=\(String(format: "%.1f", rawClock)) rawValid=\(rawValid) accumulating=\(accumulating)")
        endScrub()
    }
    /// 画面适配 picture scale, view-layer only (no VLC
    /// aspect API, playback pipeline untouched): the
    /// native fitted rect is scaled per-axis to the rect
    /// the mode + forced ratio want. Original ratio
    /// reproduces the old 适应/填充/拉伸 behaviour exactly;
    /// a forced ratio reshapes the rect to that ratio
    /// (fit inside / fill-cover / stretch to screen;
    /// pinch starts from fit and zooms uniformly).
    /// Subtitles/chrome are separate layers, unscaled,
    /// so they stay in the safe area at any zoom/ratio.
    private func pictureAspectScale(in screen: CGSize) -> CGSize {
        guard videoPixelSize.width > 0, videoPixelSize.height > 0,
              screen.width > 0, screen.height > 0 else {
            return CGSize(width: 1, height: 1)
        }
        let native = videoPixelSize.width / videoPixelSize.height
        let ratio = forcedAspectRatio ?? native
        let fitW = min(screen.width, screen.height * native)
        let fitH = min(screen.height, screen.width / native)
        guard fitW > 0, fitH > 0 else {
            return CGSize(width: 1, height: 1)
        }
        let want: CGSize
        switch aspectMode {
        case 1: // 填满: smallest ratio rect covering screen
            want = CGSize(
                width: max(screen.width, screen.height * ratio),
                height: max(screen.height, screen.width / ratio))
        case 2: // 拉伸: full screen regardless of ratio
            want = screen
        default: // 适应 / 双指缩放 base: largest ratio rect inside
            want = CGSize(
                width: min(screen.width, screen.height * ratio),
                height: min(screen.height, screen.width / ratio))
        }
        return CGSize(width: want.width / fitW,
                      height: want.height / fitH)
    }
    private func step(_ delta: Int) {
        // Self-test: single fixture item, episode step off.
        guard !isSelfTest else { return }
        let next = index + delta
        guard items.indices.contains(next) else { return }
        switchTo(next)
    }
    /// One switch path for swipe / 下一集 / 选集, album
    /// and library alike. Real items load at once;
    /// album placeholders resolve lazily with a
    /// loading pill. Rapid switches: generation
    /// bumps and the previous PhotoKit request is
    /// cancelled, so only the last target loads --
    /// a stale completion only backfills its URL.
    private func switchTo(_ target: Int,
                          force: Bool = false) {
        guard items.indices.contains(target) else { return }
        guard force || target != index else { return }
        if photoResolvingIndex == nil {
            rememberCurrent()
        }
        index = target
        photoResolveGeneration += 1
        if let rid = photoRequestID {
            PHImageManager.default()
                .cancelImageRequest(rid)
            photoRequestID = nil
        }
        let it = items[target]
        if isPhotoPlaceholder(it) {
            resolvePhotoItem(at: target)
        } else {
            photoResolvingIndex = nil
            load(it)
        }
    }
    private func resolvePhotoItem(at target: Int) {
        guard items.indices.contains(target) else { return }
        let it = items[target]
        guard let assetID = it.photoAssetID else { return }
        photoResolveGeneration += 1
        let generation = photoResolveGeneration
        photoResolvingIndex = target
        playbackError = ""
        // Stop the previous video: index/title already
        // point at the target, so its picture, sound
        // and subtitles must not keep running under
        // the new title while the original downloads.
        if controller.enabled { controller.stop() }
        controller.clearSubtitles()
        lastSent = ""
        player?.pause()
        vlcEngine.stop()
        isPlaying = false
        seekAnchorTarget = nil
        current = 0; scrubValue = 0; duration = 0
        showControls = true
        AppLog.write("player",
            "photo resolve start index=\(target)/\(items.count)")
        guard let asset = PHAsset.fetchAssets(
            withLocalIdentifiers: [assetID],
            options: nil).firstObject else {
            photoResolvingIndex = nil
            playbackError =
                "相册视频打开失败：找不到这个视频，可上下滑动切换其他视频"
            AppLog.write("player", "photo resolve missing asset")
            return
        }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        photoRequestID = PHImageManager.default()
            .requestAVAsset(forVideo: asset,
                            options: options) {
                avAsset, _, info in
                Task { @MainActor in
                    let isCurrent =
                        generation == photoResolveGeneration
                        && index == target
                    if let urlAsset = avAsset as? AVURLAsset {
                        // Backfill even when stale, so
                        // swiping back later is instant;
                        // only the current target loads.
                        photoResolvedURLs[assetID] =
                            urlAsset.url
                        guard isCurrent else {
                            AppLog.write("player",
                                "photo resolve stale dropped index=\(target)")
                            return
                        }
                        photoRequestID = nil
                        photoResolvingIndex = nil
                        AppLog.write("player",
                            "photo resolve ok index=\(target)/\(items.count)")
                        load(items[target])
                    } else {
                        guard isCurrent else { return }
                        photoRequestID = nil
                        photoResolvingIndex = nil
                        isPlaying = false
                        let err = info?[PHImageErrorKey]
                            as? Error
                        playbackError = "相册视频打开失败"
                            + (err.map {
                                "：\($0.localizedDescription)"
                              } ?? "")
                            + "，可上下滑动切换其他视频"
                        AppLog.write("player",
                            "photo resolve failed index=\(target)")
                    }
                }
            }
    }
    private func rememberCurrent() {
        guard let player,
              !isPhotoPlaceholder(item) else { return }
        PlayerPrecacheManager.shared.remember(
            item: player.currentItem, url: item.url,
            position: useVLC ? current : player.currentTime().seconds)
    }
    /// Float the generation PiP without pausing playback
    /// (background generation, build 17).
    private func enterPregenPiP() {
        vlcEngine.stopPiP()
        pregenManager.enterPiP()
    }
    // MARK: Self-test bridge (build 97/99)
    private func publishSelfTestSnapshot(open: Bool? = nil) {
        guard let selfTest = selfTest else { return }
        selfTest.updateSnapshot(SelfTestPlaybackSnapshot(
            current: current, duration: duration,
            isPlaying: vlcEngine.userWantsPlaying,
            playerQuality: selectedQuality,
            effectiveQuality: effectiveQuality,
            supportedQuality: bandwidthSupportedQuality,
            locked: qualityLocked,
            mediaKind: mediaKind(for: expectedPictureURL),
            badge: infoBadgeText,
            videoWidth: Int(videoPixelSize.width),
            videoHeight: Int(videoPixelSize.height),
            pipReady: vlcEngine.isPiPReady,
            pipAutoBlocked: !vlcEngine.pipAutoStartAllowed,
            pipActive: vlcEngine.isPiPActive
                || PiPManager.shared.isActive,
            playbackOpen: open ?? (player != nil),
            ended: duration > 0 && current >= duration - 0.75
                && !isPlaying,
            mbps: RemoteAdaptive.shared.abrSnapshot.mbps,
            recommendedQuality: recommendedQuality,
            rawCurrent: {
                let raw = Double(
                    vlcEngine.player.time.intValue) / 1000
                let bound = max(duration, current) + 30
                return raw.isFinite && raw >= 0 && raw <= bound
                    ? raw : -1
            }(),
            scrubbing: scrubbing,
            scrubValue: scrubValue,
            displayCurrent: displayCurrent,
            previewSeekCount: previewSeekCount,
            pictureCoverShown: pictureCoverShown,
            pictureCoverFailed: pictureCoverFailed,
            pictureStalled: vlcEngine.pictureStalled,
            firstFrameConfirmed:
                vlcEngine.firstFrameConfirmed,
            voutAttached: vlcEngine.voutAttachedEvidence,
            frameRecoveryCount:
                vlcEngine.frameRecoveryCount,
            speed: Double(speed),
            episodeIndex: index,
            episodeCount: items.count,
            translationEnabled: controller.enabled,
            effectiveLang: effectiveLang))
    }
    /// Build 99: reopen the fixture at a valid position
    /// after steady ran to the end. A seek on a stopped
    /// VLC player does nothing and play-at-tail re-ends
    /// instantly, so this reloads the picture stream at
    /// the target (new VLCMedia via reloadPicture, the
    /// quality-switch path) and restarts recognition
    /// there exactly like a seek release. Self-test only;
    /// steady pacing / recognition core untouched.
    private func reopenSelfTestPlayback(at target: Double) {
        let clamped = duration > 0
            ? min(max(target, 0.5), max(duration - 5, 0.5))
            : max(target, 0.5)
        AppLog.write("selftest",
            "reopen target=\(String(format: "%.1f", clamped)) from=\(String(format: "%.1f", current)) duration=\(String(format: "%.1f", duration)) quality=\(playerQuality) effective=\(effectiveQuality) supported=\(bandwidthSupportedQuality) mbps=\(String(format: "%.2f", RemoteAdaptive.shared.abrSnapshot.mbps))")
        seekPreviewUpgradeWork?.cancel()
        seekPreviewUpgradeWork = nil
        seekPreviewQuality = nil
        seekPreviewRestoreQuality = nil
        scrubbing = false
        scrubSessionActive = false
        seekAnchorFrom = current
        seekAnchorTarget = clamped
        current = clamped
        scrubValue = clamped
        seekSubtitleStartAt = Date()
        seekFirstCueStartedAt = Date()
        seekFirstCueShown = false
        seekFirstCueTarget = clamped
        seekSubtitleTarget = clamped
        seekBaselineAt = Date()
        translateSeq += 1
        translateDebounce?.cancel()
        controller.clearSubtitles()
        lastSent = ""
        pendingTranslationText = ""
        let quality = effectiveQuality
        let picURL = pictureURL(for: item, quality: quality,
                                startSec: clamped)
        noteExpectedPictureURL(picURL, reason: "selftest-reopen")
        vlcEngine.reloadPicture(
            url: picURL, startTime: clamped, playing: true,
            audioStreamTemplate: audioStreamTemplate(
                for: item, quality: quality))
        if quality != "original" { fetchTranscodeDuration() }
        if pregenCues.isEmpty, !manualOff,
           defaultTranslateEnabled {
            applyTranslation(force: true)
        }
        isPlaying = true
        selfTest?.record(SelfTestPlaybackEvent(
            kind: .reopened, current: clamped,
            detail: "target=\(String(format: "%.1f", clamped)) quality=\(playerQuality) effective=\(quality) supported=\(bandwidthSupportedQuality) mbps=\(String(format: "%.2f", RemoteAdaptive.shared.abrSnapshot.mbps)) recommended=\(recommendedQuality) kind=\(mediaKind(for: picURL))"))
    }
    private func executeSelfTestCommand() {
        guard let selfTest = selfTest, let command = selfTest.command
        else { return }
        let seq = selfTest.commandSeq
        switch command {
        case .seek(let target):
            // Same path as a scrub release: isolation,
            // pacing re-anchor and recognition restart are
            // exactly the user-seek ones.
            if !scrubbing { beginScrub() }
            let clamped = duration > 0
                ? min(max(target, 0), max(duration - 1, 0))
                : max(target, 0)
            scrubValue = clamped
            endScrub()
        case .scrubBegin:
            // Build 100: identical to the scrub bar's
            // first DragGesture.onChanged.
            if !scrubbing { beginScrub() }
        case .scrubUpdate(let target):
            // Identical to a drag update: thumb value
            // first, then the throttled preview seek.
            if !scrubbing { beginScrub() }
            let total = max(
                scrubDuration > 0 ? scrubDuration : duration, 1)
            scrubValue = min(max(target, 0), total)
            previewSeek(to: scrubValue)
        case .scrubEnd:
            // Identical to DragGesture.onEnded.
            if scrubbing { endScrub() }
        case .jump(let delta):
            jump(by: delta)
        case .setSpeed(let rate):
            // Same two lines as the speed panel rows.
            speed = Float(rate)
            if useVLC { vlcEngine.setRate(Float(rate)) }
            else { player?.rate = isPlaying ? Float(rate) : 0 }
            AppLog.write("player",
                "selftest speed set rate=\(rate)")
        case .setTranslation(let on):
            // Same actions as the AI字幕 menu button.
            if on {
                manualOff = false
                if pregenCues.isEmpty {
                    applyTranslation(force: true)
                }
            } else {
                manualOff = true
                translateGeneration += 1
                controller.stop()
                if waitingForSubtitles {
                    finishSubtitleWait(hint: nil)
                }
            }
            AppLog.write("subtitle",
                "selftest translation set on=\(on)")
        case .stepEpisode(let delta):
            // step() itself is inert under self-test
            // (single-fixture guard); call the shared
            // switchTo path directly. The fixture
            // playlist carries the same item twice, so
            // this exercises switch/reload, not distinct
            // episode content -- the report says so.
            let next = index + delta
            if items.indices.contains(next) {
                AppLog.write("player",
                    "selftest episode step \(index)->\(next)/\(items.count)")
                switchTo(next)
            }
        case .reopen(let target):
            reopenSelfTestPlayback(at: target)
        case .setPlaying(let playing):
            setPlaying(playing)
        case .switchQuality(let quality):
            switchQuality(quality)
        case .close:
            close()
        }
        publishSelfTestSnapshot()
        selfTest.markExecuted(seq: seq)
        // Settle republish: quality/playing state backed
        // by @AppStorage can read stale synchronously.
        DispatchQueue.main.async { [self] in
            publishSelfTestSnapshot()
        }
    }
    private func togglePlay() {
        setPlaying(nil)
    }
    /// Explicit play/pause (self-test runner) or toggle
    /// when target is nil (UI tap). One path, so pause
    /// intent / scrub intent / AV muting stay identical.
    private func setPlaying(_ targetOverride: Bool?) {
        // Album original still resolving: nothing to
        // play/pause yet, load() starts it on arrival.
        guard photoResolvingIndex == nil else { return }
        guard let player else { return }
        if waitingForSubtitles {
            if targetOverride == false {
                // Explicit pause while held: stay held.
                isPlaying = false
                if useVLC { vlcEngine.setUserPlaying(false) }
                player.pause()
                return
            }
            AppLog.write("subtitle", "wait released: manual play")
            finishSubtitleWait(hint: nil); return
        }
        if useVLC {
            // Single engine: only VLC plays/pauses; AV stays
            // paused+muted so the two never sound together.
            // Toggle from user INTENT (engine), not the
            // isPlaying mirror: during a stall VLC still
            // reports playing and the mirror lagged, so
            // pause taps re-paused instead of toggling.
            player.pause(); player.isMuted = true; player.volume = 0
            let target = targetOverride ?? (scrubbing
                ? !wasPlayingBeforeScrub
                : !vlcEngine.userWantsPlaying)
            if scrubbing { wasPlayingBeforeScrub = target }
            _isPlaying.wrappedValue = target
            // Mid-drag: only record intent for release;
            // playing now would fight preview seeks.
            // Pause still applies immediately.
            if !scrubbing || !target {
                vlcEngine.setUserPlaying(target)
            }
            AppLog.write("player", "toggle play target=\(target) scrubbing=\(scrubbing) stalled=\(pictureStalled)")
            publishSelfTestSnapshot()
            return
        }
        let target = targetOverride ?? !(player.rate > 0)
        if target {
            player.play(); if speed != 1 { player.rate = speed }; isPlaying = true
        } else {
            player.pause(); isPlaying = false
        }
        publishSelfTestSnapshot()
    }
    private func close() { selfTest?.record(SelfTestPlaybackEvent(kind: .closed, current: current)); publishSelfTestSnapshot(open: false); photoResolveGeneration += 1; if let rid = photoRequestID { PHImageManager.default().cancelImageRequest(rid); photoRequestID = nil }; photoResolvingIndex = nil; OrientationManager.setPlayerOverride(nil); PregenManager.shared.setPlaybackActive(false); PiPManager.shared.stopIfActive(); waitingForSubtitles = false; translateGeneration += 1; controller.resetPipeline(reason: "exit-playback"); player?.pause(); vlcEngine.stop(); PlayerPrecacheManager.shared.clearAll(); dismiss() }
    private func loadResolution(_ u: URL) {
        // In VLC mode the AVPlayerItem is an empty placeholder
        // and SMB items carry a yuanku-smb:// URL: AVAsset can
        // read neither. Those sources get their size from
        // VLC's videoSize in onClock instead; AVAsset covers
        // the AVPlayer fallback / plain http / local files.
        // Build 74: in VLC mode never AVAsset-probe the same
        // remote file in parallel -- on saturated bandwidth
        // that second open (head+tail reads) starved VLC's
        // first frame. VLC videoSize/tracks cover the toast.
        guard !useVLC else { return }
        guard u.scheme == "http" || u.scheme == "https" || u.isFileURL else { return }
        Task {
            let asset = AVURLAsset(url: u)
            let video = try? await asset.loadTracks(withMediaType: .video).first
            let audio = try? await asset.loadTracks(withMediaType: .audio).first
            var size: CGSize?
            var vCodec = "", range = "", aCodec = ""
            var bits = 0, channels = 0
            var mbps = 0.0
            if let video {
                if let natural = try? await video.load(.naturalSize),
                   let transform = try? await video.load(.preferredTransform) {
                    let display = natural.applying(transform)
                    size = CGSize(width: abs(display.width),
                                  height: abs(display.height))
                }
                if let rate = try? await video.load(.estimatedDataRate),
                   rate > 0 { mbps = Double(rate) / 1_000_000 }
                if let desc = (try? await video.load(.formatDescriptions))?.first {
                    vCodec = Self.codecLabel(CMFormatDescriptionGetMediaSubType(desc))
                    if let ext = CMFormatDescriptionGetExtensions(desc)
                        as? [String: Any] {
                        if let b = ext[kCMFormatDescriptionExtension_BitsPerComponent as String]
                            as? NSNumber { bits = b.intValue }
                        let transfer = ext[kCMFormatDescriptionExtension_TransferFunction as String]
                            as? String ?? ""
                        let primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries as String]
                            as? String ?? ""
                        if transfer.contains("2084") || transfer.contains("HLG")
                            || transfer.contains("2100") {
                            range = "HDR"
                        } else if !transfer.isEmpty || !primaries.isEmpty {
                            range = "SDR"
                        }
                    }
                }
            }
            if let audio,
               let desc = (try? await audio.load(.formatDescriptions))?.first {
                aCodec = Self.codecLabel(CMFormatDescriptionGetMediaSubType(desc))
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                    channels = Int(asbd.pointee.mChannelsPerFrame)
                }
            }
            await MainActor.run {
                // A slow probe for the previous episode must
                // not label the current one.
                guard item.url == u else { return }
                if infoToastVideoCodec.isEmpty { infoToastVideoCodec = vCodec }
                if infoToastDynamicRange.isEmpty { infoToastDynamicRange = range }
                if infoToastBitDepth == 0 { infoToastBitDepth = bits }
                if mbps > 0 { infoToastMbps = mbps } // AV bits/sec is definitive
                if infoToastAudioCodec.isEmpty { infoToastAudioCodec = aCodec }
                if infoToastAudioChannels == 0 { infoToastAudioChannels = channels }
                if let size {
                    videoPixelSize = size
                    if let label = ResolutionLabel.label(
                        width: Int(size.width.rounded()),
                        height: Int(size.height.rounded()),
                        uppercaseP: true) {
                        resolution = label
                    }
                    showInfoToast(pixelSize: size)
                }
            }
        }
    }
    /// Build 54: arm the dd-style info toast for this video;
    /// it fires once, as soon as a pixel size is known.
    private var infoToastVideoDetail: String {
        var parts: [String] = []
        if !infoToastVideoCodec.isEmpty {
            parts.append(infoToastBitDepth > 0
                ? "\(infoToastVideoCodec) \(infoToastBitDepth)-bit"
                : infoToastVideoCodec)
        } else if infoToastBitDepth > 0 {
            parts.append("\(infoToastBitDepth)-bit")
        }
        if infoToastMbps > 0 {
            parts.append(String(format: "%.1f Mbps", infoToastMbps))
        }
        return parts.joined(separator: " · ")
    }
    private var infoToastChannelLabel: String {
        switch infoToastAudioChannels {
        case 1: return "1.0"
        case 2: return "2.0"
        case 6: return "5.1"
        case 8: return "7.1"
        case 0: return ""
        default: return "\(infoToastAudioChannels)ch"
        }
    }
    /// FourCC -> dd-style codec label; unknown printable
    /// FourCCs are shown uppercased, never invented names.
    private static func codecLabel(_ fourCC: FourCharCode) -> String {
        let bytes: [UInt8] = [UInt8((fourCC >> 24) & 0xff),
                              UInt8((fourCC >> 16) & 0xff),
                              UInt8((fourCC >> 8) & 0xff),
                              UInt8(fourCC & 0xff)]
        let decoded = String(bytes: bytes, encoding: .ascii) ?? ""
        // CoreMedia FourCharCodes are big-endian ('avc1',
        // 'aac '); libvlc fourccs are little-endian, so the
        // same codec arrives byte-reversed from VLC tracks.
        // Build 56: try BOTH orders against the map. The old
        // known-set missed 'aac ', so AVAsset's AAC was
        // reversed and displayed as "CAA" (Scott screenshot).
        let labels: [String: String] = [
            "avc1": "H.264", "avc3": "H.264", "h264": "H.264",
            "x264": "H.264",
            "hev1": "H.265", "hvc1": "H.265", "hevc": "H.265",
            "h265": "H.265", "x265": "H.265",
            "dvh1": "Dolby Vision", "dvhe": "Dolby Vision",
            "vp09": "VP9", "vp9 ": "VP9", "vp08": "VP8",
            "av01": "AV1", "mp4v": "MPEG-4",
            "mp4a": "AAC", "aac ": "AAC", "mp4s": "AAC",
            "ac-3": "AC-3", "ac3 ": "AC-3",
            "ec-3": "E-AC-3", "eac3": "E-AC-3",
            "dts ": "DTS", "dtsc": "DTS", "dtsh": "DTS",
            "dtsl": "DTS", "dtse": "DTS",
            "mp3 ": "MP3", ".mp3": "MP3",
            "opus": "Opus", "flac": "FLAC", "alac": "ALAC",
            "samr": "AMR",
        ]
        if let hit = labels[decoded.lowercased()] { return hit }
        let reversed = String(decoded.reversed())
        if let hit = labels[reversed.lowercased()] { return hit }
        // Unknown: show the big-endian reading as-is (never a
        // reversed string); hide non-printable fourccs.
        let trimmed = decoded.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty
            && trimmed.allSatisfy { $0.isASCII && !$0.isWhitespace }
            ? trimmed.uppercased() : ""
    }
    /// VLC track info covers SMB / VLC-only formats where
    /// AVAsset cannot read tracks. libvlc track bitrate is
    /// bytes/second; AVAsset's Mbps (bits/sec, definitive)
    /// overwrites it whenever the AV probe lands.
    private func collectVLCInfoToast(_ media: VLCMedia?) {
        guard let tracks = media?.tracksInformation as? [[String: Any]]
        else { return }
        for track in tracks {
            let type = track["type"] as? String ?? ""
            let fourCC = (track["codec"] as? NSNumber)?
                .uint32Value ?? 0
            if type == "video" {
                if infoToastVideoCodec.isEmpty, fourCC != 0 {
                    infoToastVideoCodec = Self.codecLabel(fourCC)
                }
                if infoToastMbps == 0,
                   let rate = (track["bitrate"]
                               as? NSNumber)?.doubleValue, rate > 0 {
                    infoToastMbps = rate * 8 / 1_000_000
                }
            } else if type == "audio" {
                if infoToastAudioCodec.isEmpty, fourCC != 0 {
                    infoToastAudioCodec = Self.codecLabel(fourCC)
                }
                if infoToastAudioChannels == 0,
                   let ch = (track["channelsNumber"]
                             as? NSNumber)?.intValue, ch > 0 {
                    infoToastAudioChannels = ch
                }
            }
        }
    }
    private func armInfoToast() {
        infoToastPending = true
        infoToastVisible = false
        infoToastLabel = ""
        infoToastDynamicRange = ""
        infoToastVideoCodec = ""
        infoToastBitDepth = 0
        infoToastMbps = 0
        infoToastAudioCodec = ""
        infoToastAudioChannels = 0
        infoToastHighSubtitle = false
        infoToastShrinking = false
        infoToastSeq += 1
        AppLog.write("player",
            "info badge pending generation=\(infoBadgeGeneration) kind=\(mediaKind(for: expectedPictureURL)) label=none videoSize=\(Int(videoPixelSize.width))x\(Int(videoPixelSize.height)) reason=arm")
    }
    private func logInfoBadgeBlocked(current: URL?,
                                     size: CGSize,
                                     reason: String) {
        let key = "\(infoBadgeGeneration)|\(reason)|\(mediaKind(for: current))|\(Int(size.width))x\(Int(size.height))"
        guard key != infoBadgeBlockedLogKey else { return }
        infoBadgeBlockedLogKey = key
        AppLog.write("player",
            "info badge blocked generation=\(infoBadgeGeneration) kind=\(mediaKind(for: current)) expectedKind=\(mediaKind(for: expectedPictureURL)) label=\(infoToastLabel.isEmpty ? "none" : infoToastLabel) videoSize=\(Int(size.width))x\(Int(size.height)) reason=\(reason)")
    }
    private func showInfoToast(pixelSize size: CGSize) {
        guard infoToastPending, size.width > 0, size.height > 0 else { return }
        infoToastPending = false
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        // Both-dimensions ladder: cropped 3840x1600 and
        // vertical 2160x3840 are 4K (gold, SDR included),
        // not 1600P/2K as the old short-side test gave.
        infoToastLabel = ResolutionLabel.label(
            width: w, height: h, uppercaseP: true) ?? ""
        // 高精 = a Medium track exists for this video, loaded
        // or not (same check as the gold list badge).
        infoToastHighSubtitle = pregenTrackModel == "medium"
            || PregenSubtitleCache.hasHighPrecisionTrack(
                videoID: pregenVideoID,
                index: PregenSubtitleCache.localIndex())
        if resolution.isEmpty { resolution = infoToastLabel }
        infoToastSeq += 1
        let seq = infoToastSeq
        infoToastShrinking = false
        withAnimation(chromeAnimation) { infoToastVisible = true }
        AppLog.write("player", "info badge show generation=\(infoBadgeGeneration) kind=\(mediaKind(for: expectedPictureURL)) label=\(infoToastLabel.isEmpty ? "none" : infoToastLabel) videoSize=\(w)x\(h) range=\(infoToastDynamicRange) detail=\(infoToastVideoDetail) audio=\(infoToastAudioCodec) \(infoToastChannelLabel) highSubtitle=\(infoToastHighSubtitle)")
        selfTest?.record(SelfTestPlaybackEvent(
            kind: .badgeShow, current: current,
            detail: "badge=\(infoBadgeText) label=\(infoToastLabel) kind=\(mediaKind(for: expectedPictureURL)) videoSize=\(w)x\(h) effective=\(effectiveQuality)"))
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run {
                guard infoToastSeq == seq else { return }
                // Shrink into the title badge instead of
                // fading in place; the badge fades in over
                // the same 0.45s and stays (display-only).
                withAnimation(infoToastShrinkAnimation) {
                    infoToastShrinking = true
                    infoToastVisible = false
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            await MainActor.run {
                guard infoToastSeq == seq else { return }
                infoToastShrinking = false
            }
        }
    }
    // MARK: Video rating (web -> server userdata, SMB -> local)
    private var smbRatingKey: String? {
        guard let id = item.smbServerID, let share = item.smbShare, let path = item.smbPath
        else { return nil }
        return "\(id.uuidString)|\(share)|\(path)"
    }
    /// Album/local rating key: photo items by
    /// localIdentifier, plain files by path. Stored
    /// in UserDefaults like SMB ratings, so the
    /// more-panel stars are real for non-server
    /// items instead of resetting on every open.
    private var localRatingKey: String? {
        if let id = item.photoAssetID {
            return "photo:" + id
        }
        if item.url.isFileURL {
            return "file:" + item.url.path
        }
        return nil
    }
    private func loadRating() {
        rating = 0
        if let key = localRatingKey {
            let dict = UserDefaults.standard.dictionary(forKey: "localVideoRatings") as? [String: Int] ?? [:]
            rating = dict[key] ?? 0
            return
        }
        if let key = smbRatingKey {
            let dict = UserDefaults.standard.dictionary(forKey: "smbVideoRatings") as? [String: Int] ?? [:]
            rating = dict[key] ?? 0
            return
        }
        guard let rel = item.rel, let bridge else { return }
        let targetURL = item.url
        Task {
            // Protocol 0.1 §8.2: rating lives in userdata.videoRatings[rel].
            let js = """
            const r = await fetch('/api/userdata', {cache: 'no-store'});
            const d = await r.json().catch(() => null);
            if (!r.ok || !d || !d.ok || !d.userdata) return '0';
            return String((d.userdata.videoRatings || {})[rel] || 0);
            """
            if let text = try? await bridge.eval(js, arguments: ["rel": rel]),
               let value = Int(text), item.url == targetURL {
                rating = value
            }
        }
    }
    private func setRating(_ star: Int) {
        // Tap the same star again to clear, matching the web page.
        let value = (rating == star) ? 0 : star
        rating = value
        if let key = localRatingKey {
            var dict = UserDefaults.standard.dictionary(forKey: "localVideoRatings") as? [String: Int] ?? [:]
            if value == 0 { dict.removeValue(forKey: key) } else { dict[key] = value }
            UserDefaults.standard.set(dict, forKey: "localVideoRatings")
            return
        }
        if let key = smbRatingKey {
            var dict = UserDefaults.standard.dictionary(forKey: "smbVideoRatings") as? [String: Int] ?? [:]
            if value == 0 { dict.removeValue(forKey: key) } else { dict[key] = value }
            UserDefaults.standard.set(dict, forKey: "smbVideoRatings")
            return
        }
        guard let rel = item.rel, let bridge else { return }
        Task {
            // Protocol 0.1 §8.2/§9.2: GET latest userdata, change
            // only videoRatings[rel] (0 deletes the key), POST the
            // whole userdata object; check status + ok before
            // updating the page state.
            let js = """
            const r = await fetch('/api/userdata', {cache: 'no-store'});
            const d = await r.json().catch(() => null);
            if (!r.ok || !d || !d.ok || !d.userdata) return 'error ' + r.status;
            const u = d.userdata;
            if (!u.videoRatings || typeof u.videoRatings !== 'object') u.videoRatings = {};
            if (val === 0) delete u.videoRatings[rel]; else u.videoRatings[rel] = val;
            const p = await fetch('/api/userdata', {method:'POST', cache: 'no-store',
              headers:{'Content-Type':'application/json'}, body: JSON.stringify(u)});
            const pd = await p.json().catch(() => null);
            if (!p.ok || !pd || !pd.ok) return 'error ' + p.status;
            if (typeof videoRatings !== 'undefined') {
              if (val === 0) delete videoRatings[rel]; else videoRatings[rel] = val;
              try { localStorage.setItem('videoRatings.v1', JSON.stringify(videoRatings)); } catch(e) {}
            }
            const y = window.scrollY;
            const m = location.hash.match(/^#actor=(.+)$/);
            if (m) renderDetail(decodeURIComponent(m[1]), true);
            else if (location.hash === '#unrated') renderUnrated();
            else if (location.hash === '#frequent') renderFrequent();
            else if (location.hash.startsWith('#studio=')) renderStudioDetail(decodeURIComponent(location.hash.slice(8)), true);
            window.scrollTo(0, y);
            return 'ok';
            """
            _ = try? await bridge.eval(js, arguments: ["rel": rel, "val": value])
        }
    }
    /// 保存修改 (build 61, 同弹窗 veSave): a typed but
    /// unadded actor is added first; studio name is the
    /// manual input when present, else the picked
    /// existing studio, else empty (未分类); POST
    /// /api/video/edit {rel, studio:{name,region},
    /// actors} via the bridge (admin session), page
    /// overrides updated + applyVideoOverrides + reroute
    /// like the modal, result message by mp4_queued, form
    /// closes back to the detail display after 600ms.
    /// Cover/tags already saved immediately on their own
    /// channels; title/code/date/rating are not modal
    /// fields and are never fake-saved here.
    private func saveVideoDetail() {
        guard let rel = item.rel, let bridge else {
            detailEditMsg = "网页未登录，无法保存"; return
        }
        addDetailEditActor(detailActorInput)
        detailSaving = true
        detailEditMsg = "保存中…"
        let actors = detailEditActors
        let remark = detailRemark.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let manual = detailStudio
            .trimmingCharacters(in: .whitespaces)
        let studio = manual.isEmpty
            ? detailSelectedStudioName : manual
        let region = detailRegion
        Task {
            let js = """
            const r = await fetch('/api/video/edit',
              {method: 'POST', cache: 'no-store',
               headers: {'Content-Type': 'application/json'},
               body: JSON.stringify({rel: rel,
                 studio: {name: studio, region: region},
                 actors: actors, remark: remark})});
            const d = await r.json().catch(() => null);
            if (!r.ok || !d || !d.ok) {
              return JSON.stringify({ok: false,
                error: String((d && d.error) || r.status)});
            }
            videoActorOverrides[rel] = d.actors;
            videoStudioOverrides[rel] = d.studio;
            applyVideoOverrides();
            const y = window.scrollY; route();
            window.scrollTo(0, y);
            return JSON.stringify({ok: true,
              mp4_queued: !!d.mp4_queued,
              actors: d.actors, studio: d.studio});
            """
            do {
                let out = try await bridge.eval(js, arguments: [
                    "rel": rel, "studio": studio,
                    "region": region, "actors": actors,
                    "remark": remark])
                let result = out.data(using: .utf8).flatMap {
                    try? JSONDecoder().decode(
                        DetailEditSaveResult.self, from: $0)
                }
                if let result, result.ok {
                    detailSavedStudio =
                        result.studio?.name ?? studio
                    detailSavedActors = result.actors ?? actors
                    detailSavedRegion =
                        result.studio?.region ?? region
                    detailEditMsg = result.mp4Queued == true
                        ? "已保存，MP4 元数据后台同步"
                        : "已保存（此格式不写元数据）"
                    announce(detailEditMsg)
                    try? await Task.sleep(
                        nanoseconds: 600_000_000)
                    detailSaving = false
                    detailEditing = false
                    detailFramePicking = false
                    detailEditMsg = ""
                } else {
                    detailSaving = false
                    detailEditMsg = result?.error
                        ?? "保存失败，输入已保留"
                }
            } catch {
                detailSaving = false
                detailEditMsg = error.localizedDescription
            }
        }
    }
    /// Build 70: open pause-frame face capture. The
    /// frame comes from the existing server frame
    /// endpoint at the paused clock; actor candidates
    /// and the current cast come from the logged-in
    /// page DATA (same source as 影片详情修改), so a
    /// stale playlist item never decides the cast.
    private func openFaceCapture() {
        guard let rel = item.rel, let bridge else { return }
        optionPanel = nil
        showSubtitleMenu = false
        showReport = false
        showVideoDetail = false
        faceCaptureSeq += 1
        let seq = faceCaptureSeq
        let time = max(0, current)
        faceFrameCandidates = []
        faceCandidates = []
        faceCurrentActors = item.actors
        faceMessage = ""
        faceLoading = true
        showFaceCapture = true
        Task {
            do {
                let payloadJS = """
                let admin = true;
                try {
                  const d = await (await fetch('/api/users')).json();
                  if (!d || !d.me || d.me.role !== 'admin')
                    admin = false;
                } catch (e) {}
                const v = (DATA.videos || [])
                  .find(x => x.rel === rel);
                if (!v) return 'error novideo';
                const actors = (DATA.actors || [])
                  .filter(a => !a.unknown)
                  .map(a => ({name: a.name,
                    display: actorDisplayName(a),
                    count: a.count || 0,
                    region: regionOf(a),
                    photo: photoOverrides[a.name]
                      || a.photo || null}));
                return JSON.stringify({admin: admin,
                  actors: (v.actors || []).slice(),
                  actorCandidates: actors});
                """
                let payloadText = try await bridge.eval(
                    payloadJS, arguments: ["rel": rel])
                guard seq == faceCaptureSeq,
                      showFaceCapture else { return }
                guard let payloadData = payloadText
                        .data(using: .utf8),
                      let payload = try? JSONDecoder().decode(
                        FaceCapturePayload.self,
                        from: payloadData)
                else {
                    faceLoading = false
                    faceMessage =
                        "资源库数据未读回，请先打开资源库并登录。"
                    return
                }
                guard payload.admin else {
                    faceLoading = false
                    faceMessage =
                        "只有管理员可以新建演员或更新演员照片。"
                    return
                }
                faceCandidates = payload.actorCandidates
                faceCurrentActors = payload.actors

                // Build 72/73 auto-best-quality: grab candidate
                // frames around the paused moment through
                // the existing /api/cover/frame preview
                // endpoint (no server change), detect +
                // quality-score every face on device
                // (sharpness/frontal/eyes/completeness/
                // lighting), and let the panel pre-select
                // the best. 13 points, +-3s; times are
                // clamped/deduped here, fetches run 4-way
                // parallel in the page.
                let offsets = [-3.0, -2.4, -1.8, -1.2,
                               -0.8, -0.4, 0.0, 0.4, 0.8,
                               1.2, 1.8, 2.4, 3.0]
                var seenTimes = Set<Int>()
                var candidateTimes: [Double] = []
                for offset in offsets {
                    var t = max(0, time + offset)
                    if duration > 1 {
                        t = min(t, max(0, duration - 0.5))
                    }
                    let key = Int((t * 100).rounded())
                    if seenTimes.insert(key).inserted {
                        candidateTimes.append(t)
                    }
                }
                let timesCsv = candidateTimes
                    .map { String(format: "%.2f", $0) }
                    .joined(separator: ",")
                let frameJS = """
                const times = timesCsv.split(',')
                  .map(x => parseFloat(x));
                const results = new Array(times.length);
                let next = 0;
                async function worker() {
                  while (next < times.length) {
                    const i = next++;
                    const t = times[i];
                    try {
                      const r = await fetch(
                        '/api/cover/frame?rel='
                          + encodeURIComponent(rel)
                          + '&t=' + t);
                      if (!r.ok) {
                        const j = await r.json()
                          .catch(() => ({}));
                        results[i] = {t: t, ok: false,
                          error: String(
                            (j && j.error) || r.status)};
                        continue;
                      }
                      const buf = new Uint8Array(
                        await r.arrayBuffer());
                      let bin = '';
                      for (let k = 0; k < buf.length;
                           k += 8192) {
                        bin += String.fromCharCode.apply(
                          null, buf.subarray(k, k + 8192));
                      }
                      results[i] = {t: t, ok: true,
                        b64: btoa(bin)};
                    } catch (e) {
                      results[i] = {t: t, ok: false,
                        error: String(e)};
                    }
                  }
                }
                await Promise.all([worker(), worker(),
                                   worker(), worker()]);
                return JSON.stringify(results);
                """
                let out = try await bridge.eval(
                    frameJS,
                    arguments: ["rel": rel,
                                "timesCsv": timesCsv])
                guard seq == faceCaptureSeq,
                      showFaceCapture else { return }
                let fetched = out.data(using: .utf8).flatMap {
                    try? JSONDecoder().decode(
                        [FaceFrameFetchItem].self, from: $0)
                } ?? []
                var candidates: [FaceFrameCandidate] = []
                var firstError = ""
                for (index, item) in fetched.enumerated() {
                    guard item.ok, let b64 = item.b64,
                          let data = Data(base64Encoded: b64),
                          let image = UIImage(data: data)
                    else {
                        if firstError.isEmpty {
                            firstError = item.error ?? ""
                        }
                        continue
                    }
                    let offset = item.t - time
                    let crops = (try? await FaceCaptureProcessor
                        .detectFaces(
                            in: image, frameOffset: offset,
                            idBase: index * 100)) ?? []
                    guard seq == faceCaptureSeq,
                          showFaceCapture else { return }
                    candidates.append(FaceFrameCandidate(
                        id: index, offset: offset,
                        time: item.t, image: image,
                        faces: crops))
                }
                guard !candidates.isEmpty else {
                    faceLoading = false
                    faceMessage = firstError.isEmpty
                        ? "取当前帧失败，请换一个暂停位置再试。"
                        : "取当前帧失败：\(firstError)"
                    return
                }
                faceFrameCandidates = candidates
                faceLoading = false
                let faceTotal = candidates
                    .reduce(0) { $0 + $1.faces.count }
                let best = candidates
                    .filter { !$0.faces.isEmpty }
                    .max { $0.bestQuality
                        < $1.bestQuality }
                if let best {
                    faceMessage =
                        "已在暂停点 ±3 秒的 \(candidates.count) 帧里自动选质量最高帧（\(best.offsetLabel)），可手动切换候选帧。"
                } else {
                    faceMessage =
                        "暂停点 ±3 秒的 \(candidates.count) 帧里都没有检测到人脸。"
                }
                AppLog.write(
                    "player",
                    "face capture frames=\(candidates.count) faces=\(faceTotal) bestOffset=\(best?.offset ?? -999) bestQuality=\(best?.bestQuality ?? 0) t=\(time) rel=\(rel)")
            } catch {
                guard seq == faceCaptureSeq else { return }
                faceLoading = false
                faceMessage =
                    "人脸检测失败：\(error.localizedDescription)"
            }
        }
    }

    /// Manual binding only: optionally add the chosen
    /// actor to this video's cast, upload the selected
    /// crop to /api/photo, then persist photoOverrides
    /// (and the new actor's region) in userdata. The
    /// page globals are updated and rerouted in place,
    /// matching 影片详情修改 / 网页改照片.
    private func saveFaceActor(
        name: String, region: String, isNew: Bool,
        addToCast: Bool, crop: DetectedFaceCrop) {
        guard let rel = item.rel, let bridge else {
            faceMessage = "网页未登录，无法保存"; return
        }
        let cleanName = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            faceMessage = "演员名字不能为空"; return
        }
        faceSaving = true
        faceMessage = "保存中…"
        let jpegBase64 = crop.jpeg.base64EncodedString()
        Task {
            let js = """
            const v = (DATA.videos || [])
              .find(x => x.rel === rel);
            if (!v) return JSON.stringify({ok:false,
              error:'资源库里找不到当前影片'});
            let actors = (v.actors || []).slice();
            let castAdded = false;
            if (addToCast && !actors.includes(name)) {
              const cur = videoStudioOf(v);
              const nextActors = actors.concat([name]);
              const r = await fetch('/api/video/edit', {
                method:'POST', cache:'no-store',
                headers:{'Content-Type':'application/json'},
                body: JSON.stringify({rel: rel,
                  studio:{name:cur.name || '',
                          region:cur.region},
                  actors:nextActors})});
              const d = await r.json().catch(() => null);
              if (!r.ok || !d || !d.ok) {
                return JSON.stringify({ok:false,
                  error:String((d && d.error) || r.status)});
              }
              actors = d.actors || nextActors;
              videoActorOverrides[rel] = actors;
              videoStudioOverrides[rel] = d.studio;
              castAdded = true;
            }
            const bin = atob(jpegBase64);
            const bytes = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++)
              bytes[i] = bin.charCodeAt(i);
            const pr = await fetch(
              '/api/photo?name=' + encodeURIComponent(name),
              {method:'POST', cache:'no-store',
               headers:{'Content-Type':'image/jpeg'},
               body: bytes});
            const pd = await pr.json().catch(() => null);
            if (!pr.ok || !pd || !pd.ok || !pd.path) {
              return JSON.stringify({ok:false,
                partial:castAdded, actors:actors,
                error:String((pd && pd.error) || pr.status)});
            }
            const path = pd.path + '?t=' + Date.now();
            const ur = await fetch('/api/userdata',
              {cache:'no-store'});
            const ud = await ur.json().catch(() => null);
            if (!ur.ok || !ud || !ud.ok || !ud.userdata) {
              return JSON.stringify({ok:false,
                partial:true, actors:actors, path:path,
                error:'照片已上传，但账号数据读回失败'});
            }
            const u = ud.userdata;
            if (!u.photoOverrides
                || typeof u.photoOverrides !== 'object')
              u.photoOverrides = {};
            u.photoOverrides[name] = path;
            if (isNew) {
              if (!u.actorRegionOverrides
                  || typeof u.actorRegionOverrides !== 'object')
                u.actorRegionOverrides = {};
              u.actorRegionOverrides[name] = region;
            }
            const up = await fetch('/api/userdata', {
              method:'POST', cache:'no-store',
              headers:{'Content-Type':'application/json'},
              body: JSON.stringify(u)});
            const upd = await up.json().catch(() => null);
            if (!up.ok || !upd || !upd.ok) {
              return JSON.stringify({ok:false,
                partial:true, actors:actors, path:path,
                error:'照片已上传，但保存到账号数据失败'});
            }
            photoOverrides[name] = path;
            try {
              localStorage.setItem(
                'actorPhotos.v1',
                JSON.stringify(photoOverrides));
            } catch(e) {}
            if (isNew
                && typeof actorRegionOverrides !== 'undefined') {
              actorRegionOverrides[name] = region;
              try {
                localStorage.setItem(
                  'actorRegionOverrides.v1',
                  JSON.stringify(actorRegionOverrides));
              } catch(e) {}
            }
            applyVideoOverrides();
            const y = window.scrollY; route();
            window.scrollTo(0, y);
            return JSON.stringify({ok:true,
              actors:actors, path:path});
            """
            do {
                let out = try await bridge.eval(js, arguments: [
                    "rel": rel, "name": cleanName,
                    "region": region == "west"
                        ? "west" : "asia",
                    "isNew": isNew,
                    "addToCast": addToCast,
                    "jpegBase64": jpegBase64])
                let result = out.data(using: .utf8).flatMap {
                    try? JSONDecoder().decode(
                        FaceCaptureSaveResult.self, from: $0)
                }
                faceSaving = false
                if let result, result.ok {
                    if let actors = result.actors {
                        faceCurrentActors = actors
                        detailSavedActors = actors
                    }
                    if isNew,
                       !faceCandidates.contains(where: {
                           $0.name == cleanName }) {
                        faceCandidates.append(
                            FaceActorCandidate(
                                name: cleanName,
                                display: cleanName,
                                count: 1,
                                region: region,
                                photo: result.path))
                    }
                    faceMessage = isNew
                        ? "已新建演员「\(cleanName)」，照片已保存并加入当前影片。"
                        : "已更新「\(cleanName)」的演员照片。"
                    announce(faceMessage)
                    AppLog.write(
                        "player",
                        "face capture saved name=\(cleanName) new=\(isNew) addToCast=\(addToCast) rel=\(rel)")
                } else {
                    let error = result?.error ?? "保存失败"
                    faceMessage = result?.partial == true
                        ? "部分完成：\(error)。可直接再点保存重试。"
                        : "保存失败：\(error)"
                    if let actors = result?.actors {
                        faceCurrentActors = actors
                        detailSavedActors = actors
                    }
                }
            } catch {
                faceSaving = false
                faceMessage =
                    "保存失败：\(error.localizedDescription)"
            }
        }
    }

    func submitReport() {
        let pos = player?.currentTime().seconds ?? 0
        // Protocol 0.1 §8.9: file is the video rel; success is
        // HTTP 200 + {ok:true, pending}, not just any response.
        let js = """
        const r = await fetch('/api/report', {method:'POST', cache: 'no-store',
          headers:{'Content-Type':'application/json'},
          body: JSON.stringify({file: file, issue: issue, note: note, position: pos})});
        const d = await r.json().catch(() => null);
        if (r.status === 503 && d && d.maintenance) return 'maintenance';
        return (r.ok && d && d.ok) ? 'ok' : 'error ' + r.status;
        """
        Task {
            do {
                guard let bridge else { reportStatus = "网页未登录，无法提交"; return }
                let out = try await bridge.eval(js, arguments: ["file": item.rel ?? item.title, "issue": reportIssue, "note": reportNote, "pos": pos])
                if out == "ok" {
                    reportStatus = "已提交到修复队列"; showReport = false
                } else if out == "maintenance" {
                    reportStatus = "功能更新中，稍等一下再提交"
                } else {
                    reportStatus = "提交失败（\(out)），可重试"
                }
            } catch { reportStatus = "提交失败：\(error.localizedDescription)" }
        }
    }
}
