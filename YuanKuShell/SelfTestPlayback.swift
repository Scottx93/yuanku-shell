import Foundation
import SwiftUI

// Build 97/99: automated self-test playback session.
// The server owns the fixture (GET /api/selftest/manifest);
// the app never guesses a video URL, filename or rel. The
// report carries only the manifest id, hash prefix,
// duration and cue count -- never rel/url/filename/text.

struct SelfTestExpectedCue: Equatable {
    var id: String
    var start: Double
    var end: Double
    var text: String
    var kind: String
    var duration: Double { max(0, end - start) }
}

struct SelfTestSeekPoints: Equatable {
    var firstCueSeek: Double
    var longSentenceSeek: Double
    var steadyStart: Double
    var pausePoint: Double
    /// Build 99: expectCueId per point when the manifest
    /// carries it (v1/v2 both do); identity judging prefers
    /// these ids over nearest-start guessing.
    var expectCueIds: [String: String] = [:]
}

struct SelfTestManifest {
    var protocolVersion: String
    var version: String
    var id: String
    var rel: String?
    var videoPath: String?
    var durationSec: Double
    var width: Int
    var height: Int
    var expectedCues: [SelfTestExpectedCue]
    var seekPoints: SelfTestSeekPoints?
    var sha256: String
    var size: Int64
    /// Non-fatal contract gaps (missing hash/size/dims…).
    var warnings: [String] = []
    /// Fatal contract gaps: playback must not start.
    var fatalIssues: [String] = []

    var hashPrefix: String {
        sha256.isEmpty ? "none" : String(sha256.prefix(8))
    }
    /// Privacy-safe one-line summary for the report.
    var summary: String {
        "manifest id=\(id.isEmpty ? "none" : id) "
            + "protocol=\(protocolVersion.isEmpty ? "?" : protocolVersion) "
            + "version=\(version.isEmpty ? "?" : version) "
            + "sha256=\(hashPrefix)… "
            + String(format: "duration=%.1fs ", durationSec)
            + "size=\(size) cues=\(expectedCues.count) "
            + "video=\(width)x\(height)"
    }

    /// Tolerant parse of the server contract, fixture
    /// v1 and v2 alike (build 99): id (or video.id),
    /// version|selfTestVersion|fixtureVersion,
    /// protocol|protocolVersion, rel/videoPath|videoURL
    /// (top level or video.*), durationSec|duration,
    /// width/height, size|sizeBytes, sha256,
    /// expectedCues|cues[{id,start|startSec,end|endSec,
    /// text,kind|type}], seekPoints as a dict of
    /// {atSec,expectCueId} / plain numbers, or an array
    /// of {id|name,atSec,expectCueId}. Numbers may arrive
    /// as NSNumber or String; the payload may be wrapped
    /// in manifest/data. Unknown keys are ignored.
    static func parse(_ data: Data) -> SelfTestManifest? {
        guard let raw = try? JSONSerialization.jsonObject(with: data),
              var root = raw as? [String: Any] else { return nil }
        if let nested = root["manifest"] as? [String: Any] {
            root = nested
        } else if let nested = root["data"] as? [String: Any],
                  nested["expectedCues"] != nil
                    || nested["videoPath"] != nil
                    || nested["urlPath"] != nil {
            root = nested
        }
        // v1/v2 both nest a video{...} copy of id/rel/
        // videoPath/duration/size/sha/dims; top level wins,
        // video.* is the fallback so either shape parses.
        let video = root["video"] as? [String: Any] ?? [:]
        func str(_ keys: [String]) -> String {
            for src in [root, video] {
                for k in keys {
                    if let v = src[k] as? String, !v.isEmpty {
                        return v
                    }
                    if let v = src[k] as? NSNumber {
                        return v.stringValue
                    }
                }
            }
            return ""
        }
        func num(_ keys: [String]) -> Double {
            for src in [root, video] {
                for k in keys {
                    if let v = src[k] as? NSNumber {
                        return v.doubleValue
                    }
                    if let v = src[k] as? String,
                       let d = Double(v) { return d }
                }
            }
            return 0
        }
        var cues: [SelfTestExpectedCue] = []
        let cueList = (root["expectedCues"] as? [Any])
            ?? (root["cues"] as? [Any]) ?? []
        for (i, entry) in cueList.enumerated() {
            guard let c = entry as? [String: Any] else { continue }
            func cnum(_ keys: [String]) -> Double {
                for k in keys {
                    if let v = c[k] as? NSNumber { return v.doubleValue }
                    if let v = c[k] as? String,
                       let d = Double(v) { return d }
                }
                return -1
            }
            let start = cnum(["start", "startSec", "begin"])
            let end = cnum(["end", "endSec", "finish"])
            guard start >= 0, end > start else { continue }
            let cid = (c["id"] as? String)
                ?? (c["id"] as? NSNumber)?.stringValue
                ?? "\(i)"
            cues.append(SelfTestExpectedCue(
                id: cid, start: start, end: end,
                text: c["text"] as? String ?? "",
                kind: (c["kind"] as? String)
                    ?? (c["type"] as? String) ?? ""))
        }
        cues.sort { $0.start < $1.start }
        var seek: SelfTestSeekPoints?
        // Normalise seekPoints (dict or array) into
        // name -> (atSec, expectCueId?) first, so v1/v2
        // and either container shape share one path.
        var seekRaw: [String: (at: Double, cue: String?)] = [:]
        func seekAt(_ value: Any) -> (Double, String?)? {
            if let v = value as? NSNumber {
                return (v.doubleValue, nil)
            }
            if let v = value as? String, let d = Double(v) {
                return (d, nil)
            }
            if let d = value as? [String: Any] {
                for dk in ["atSec", "at", "sec", "start",
                           "startSec"] {
                    if let v = d[dk] as? NSNumber {
                        return (v.doubleValue,
                                d["expectCueId"] as? String
                                    ?? d["cueId"] as? String)
                    }
                    if let v = d[dk] as? String,
                       let n = Double(v) {
                        return (n, d["expectCueId"] as? String
                                    ?? d["cueId"] as? String)
                    }
                }
            }
            return nil
        }
        if let sp = root["seekPoints"] as? [String: Any] {
            for (k, v) in sp {
                if let parsed = seekAt(v) {
                    seekRaw[k] = parsed
                }
            }
        } else if let sp = root["seekPoints"] as? [Any] {
            for entry in sp {
                guard let d = entry as? [String: Any],
                      let name = (d["id"] as? String)
                        ?? (d["name"] as? String),
                      let parsed = seekAt(d) else { continue }
                seekRaw[name] = parsed
            }
        }
        func seekPoint(_ keys: [String])
            -> (at: Double, cue: String?)? {
            for k in keys {
                if let v = seekRaw[k] { return v }
            }
            return nil
        }
        if let a = seekPoint(["firstCueSeek", "firstCue", "first"]),
           let b = seekPoint(["longSentenceSeek", "longSentence",
                              "long"]),
           let c = seekPoint(["steadyStart", "steady"]),
           let d = seekPoint(["pausePoint", "pause"]) {
            var expect: [String: String] = [:]
            for (name, point) in [("firstCueSeek", a),
                                  ("longSentenceSeek", b),
                                  ("steadyStart", c),
                                  ("pausePoint", d)] {
                if let cue = point.cue { expect[name] = cue }
            }
            seek = SelfTestSeekPoints(
                firstCueSeek: a.at, longSentenceSeek: b.at,
                steadyStart: c.at, pausePoint: d.at,
                expectCueIds: expect)
        }
        var m = SelfTestManifest(
            protocolVersion: str(["protocol", "protocolVersion"]),
            // Fixture v1/v2 declare selfTestVersion (the
            // build-98 report showed version=? for v1).
            version: str(["version", "selfTestVersion",
                          "fixtureVersion"]),
            id: str(["id", "fixtureId", "name"]),
            rel: {
                let v = str(["rel"])
                return v.isEmpty ? nil : v
            }(),
            videoPath: {
                let v = str(["videoPath", "videoURL", "urlPath",
                             "path", "url"])
                return v.isEmpty ? nil : v
            }(),
            durationSec: num(["durationSec", "duration"]),
            width: Int(num(["width", "pixelWidth"])),
            height: Int(num(["height", "pixelHeight"])),
            expectedCues: cues,
            seekPoints: seek,
            sha256: str(["sha256", "hash"]).lowercased(),
            size: Int64(num(["size", "sizeBytes", "fileSize",
                             "bytes"])))
        // Validation: fatal = cannot play the fixture as
        // contracted; warn = play, but say so in the report.
        if m.rel == nil { m.fatalIssues.append("manifest 缺 rel") }
        if m.videoPath == nil {
            m.fatalIssues.append("manifest 缺 videoPath/urlPath")
        }
        if m.durationSec <= 0 {
            m.fatalIssues.append("manifest duration 无效")
        }
        if m.seekPoints == nil {
            m.fatalIssues.append("manifest seekPoints 不完整")
        } else if let sp = m.seekPoints, m.durationSec > 0 {
            let points = [sp.firstCueSeek, sp.longSentenceSeek,
                          sp.steadyStart, sp.pausePoint]
            if points.contains(where: { $0 < 0 || $0 >= m.durationSec }) {
                m.fatalIssues.append("seekPoints 超出 duration")
            }
        }
        if m.expectedCues.isEmpty {
            m.fatalIssues.append("expectedCues 为空")
        } else if m.expectedCues.count < 20 {
            m.warnings.append(
                "expectedCues=\(m.expectedCues.count)<20，steady 样本可能不足")
        }
        if m.sha256.isEmpty {
            m.warnings.append("manifest 缺 sha256")
        } else if m.sha256.count != 64
                    || !m.sha256.allSatisfy({ $0.isHexDigit }) {
            m.warnings.append("sha256 格式异常（非 64 位 hex）")
        }
        if m.size <= 0 { m.warnings.append("manifest 缺 size") }
        if m.width <= 0 || m.height <= 0 {
            m.warnings.append("manifest 缺 width/height")
        }
        if m.id.isEmpty { m.warnings.append("manifest 缺 id") }
        if m.protocolVersion.isEmpty && m.version.isEmpty {
            m.warnings.append("manifest 缺 protocol/version")
        }
        return m
    }

    /// Same-origin playlist item from the manifest path.
    /// Absolute URLs must match the server origin exactly;
    /// relative paths resolve against it. No guessing:
    /// anything else returns nil.
    func playlistItem(base: URL) -> (url: URL, item: PlaylistItem)? {
        guard let path = videoPath, let rel = rel else { return nil }
        let resolved: URL?
        if let abs = URL(string: path),
           let scheme = abs.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            resolved = abs
        } else if path.hasPrefix("/") || !path.contains("://") {
            resolved = URL(string: path, relativeTo: base)?
                .absoluteURL
        } else {
            resolved = nil
        }
        guard let url = resolved,
              url.user == nil, url.password == nil,
              url.scheme?.lowercased() == base.scheme?.lowercased(),
              url.host?.lowercased() == base.host?.lowercased(),
              (url.port ?? Self.defaultPort(url.scheme))
                == (base.port ?? Self.defaultPort(base.scheme))
        else { return nil }
        var item = PlaylistItem(url: url, title: "自动化自测")
        item.region = "west"
        item.rel = rel
        item.fileSize = size
        item.pixelWidth = width
        item.pixelHeight = height
        return (url, item)
    }

    private static func defaultPort(_ scheme: String?) -> Int {
        scheme?.lowercased() == "https" ? 443 : 80
    }

    func cue(id: String) -> SelfTestExpectedCue? {
        expectedCues.first { $0.id == id }
    }

    /// Build 99: the one cue-identity rule shared by the
    /// first/long/steady phases and the evidence check.
    /// A displayed sentence belongs to the speech cue
    /// whose start is nearest (within 1.6s -- recognizer
    /// bounds drift, merged sentences start early), or,
    /// when the estimate swallowed head silence (first
    /// cue estimated at 0.2s vs expected 2.0s in the
    /// build-98 log), the speech cue it overlaps most.
    /// Silence cues never take identity.
    func cueIdentity(start: Double, end: Double,
                     final: Bool = false)
        -> SelfTestExpectedCue? {
        let speech = expectedCues.filter { $0.kind != "silence" }
        guard start >= 0, !speech.isEmpty else { return nil }
        // Build 101: a final's end is evidence too. Start-only
        // nearest identity shifted build-100 steady finals
        // to the neighbouring cue whenever the start estimate
        // erred by ~half the cue spacing, colliding identities
        // and undercounting final coverage. Score finals by
        // start+end proximity; provisionals (partial end)
        // keep the start/overlap rule below.
        if final, end > start,
           let best = speech.min(by: {
               abs($0.start - start) + 0.7 * abs($0.end - end)
                   < abs($1.start - start)
                       + 0.7 * abs($1.end - end)
           }),
           abs(best.start - start) <= 2.2,
           abs(best.start - start)
               + 0.7 * abs(best.end - end) <= 3.2 {
            return best
        }
        if let nearest = speech.min(by: {
            abs($0.start - start) < abs($1.start - start)
        }), abs(nearest.start - start) <= 1.6 {
            return nearest
        }
        guard end > start else { return nil }
        let overlapped = speech.map { cue in
            (cue, min(end, cue.end) - max(start, cue.start))
        }.filter { $0.1 > 0 }
        guard let best = overlapped.max(by: { $0.1 < $1.1 }),
              best.1 >= min(1.0, best.0.duration * 0.4)
        else { return nil }
        return best.0
    }

    /// Expected cue whose speech onset a seek is testing:
    /// the first cue still speaking at/after the seek, or
    /// (for the long sentence) the longest cue starting
    /// shortly after it.
    func expectedCue(nearSeek seek: Double,
                     preferLong: Bool) -> SelfTestExpectedCue? {
        let upcoming = expectedCues.filter { $0.end > seek - 0.5 }
        guard let first = upcoming.first else { return nil }
        if preferLong {
            let window = upcoming.filter { $0.start <= seek + 30 }
            if let long = window.max(by: { $0.duration < $1.duration }),
               long.duration >= first.duration {
                return long
            }
        }
        return first
    }
}

// MARK: - Settings backup / preset / crash recovery

/// Backs up every setting the playback self-test touches
/// (including "key absent"), applies the deterministic
/// preset, and restores afterwards. The backup lives in
/// UserDefaults, so a crash mid-test is repaired on next
/// launch (YuanKuShellApp) or at the next self-test start.
enum SelfTestSettingsBackup {
    static let backupKey = "selfTestSettingsBackupV1"
    static let keys = [
        "playerQuality",
        "netTestLockRecommendedQuality",
        "netTestRecommendedQuality",
        "netTestDownloadMbps",
        "netTestLatencyMs",
        "defaultTranslateEnabled",
    ]

    static var hasLeftoverBackup: Bool {
        UserDefaults.standard.object(forKey: backupKey) != nil
    }

    /// Capture current values (presence included), then
    /// apply manual 720 + lock off + defaultTranslate on.
    /// Nettest values are only seeded when the caller has
    /// a fresh measurement and no stored recommendation,
    /// so 自动 resolves deterministically; they are part
    /// of the backup either way and restored after.
    static func captureAndApplyPreset(
        seedNettest: (mbps: Double, latencyMs: Double)? = nil
    ) {
        let defaults = UserDefaults.standard
        var backup: [String: Any] = [:]
        for key in keys {
            if let value = defaults.object(forKey: key) {
                backup[key] = ["present": true, "value": value]
            } else {
                backup[key] = ["present": false]
            }
        }
        defaults.set(backup, forKey: backupKey)
        defaults.set("720", forKey: "playerQuality")
        defaults.set(false, forKey: "netTestLockRecommendedQuality")
        defaults.set(true, forKey: "defaultTranslateEnabled")
        if let seed = seedNettest, seed.mbps > 0,
           (defaults.string(forKey: "netTestRecommendedQuality") ?? "")
            .isEmpty {
            defaults.set(seed.mbps, forKey: "netTestDownloadMbps")
            defaults.set(seed.latencyMs, forKey: "netTestLatencyMs")
            defaults.set(
                NetQualityPolicy.key(forMbps: seed.mbps,
                                     latencyMs: seed.latencyMs),
                forKey: "netTestRecommendedQuality")
            AppLog.write("selftest",
                "seeded nettest recommendation from quick download (restored after test)")
        }
        AppLog.write("selftest",
            "settings backup captured; preset manual720 lock=off defaultTranslate=on")
    }

    /// Restore the backup exactly (absent keys are removed
    /// again) and clear it. Returns true when a backup was
    /// present. Safe to call when none exists.
    @discardableResult
    static func restoreIfNeeded() -> Bool {
        let defaults = UserDefaults.standard
        guard let backup = defaults.dictionary(forKey: backupKey)
        else { return false }
        for key in keys {
            guard let entry = backup[key] as? [String: Any] else {
                continue
            }
            if (entry["present"] as? Bool) == true,
               let value = entry["value"] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        defaults.removeObject(forKey: backupKey)
        AppLog.write("selftest", "settings backup restored")
        return true
    }
}

// MARK: - Playback session (runner <-> player bridge)

enum SelfTestPlaybackCommand: Equatable {
    case seek(Double)
    /// Build 100: user-drag scrub, split into the exact
    /// gesture phases the scrub bar drives -- beginScrub
    /// on first touch, scrubValue+previewSeek per drag
    /// update, endScrub on release. The plain .seek above
    /// is begin+end with no drag in between, so it never
    /// exercised preview seeks, thumb response or the
    /// drag-time pause intent (Scott 2026-12-26: 拖动
    /// 时间线性能测了吗 -- it had not been).
    case scrubBegin
    case scrubUpdate(Double)
    case scrubEnd
    /// Build 100 scenario matrix: double-tap jump (same
    /// jump(by:) path), speed panel selection, AI
    /// subtitle on/off menu action, episode step
    /// (switchTo, the swipe/下一集 path).
    case jump(Double)
    case setSpeed(Double)
    case setTranslation(Bool)
    case stepEpisode(Int)
    /// Build 99: reload the picture stream at a valid
    /// position and play. A plain seek on an ended/stopped
    /// VLC player is a no-op (build-98 pause phase sat at
    /// the tail for 20s), so pause/quality phases reopen
    /// first whenever steady ran to the end.
    case reopen(Double)
    case setPlaying(Bool)
    case switchQuality(String)
    case close
}

struct SelfTestPlaybackSnapshot: Equatable {
    var current: Double = 0
    var duration: Double = 0
    var isPlaying: Bool = false
    var playerQuality: String = ""
    var effectiveQuality: String = ""
    var supportedQuality: String = ""
    var locked: Bool = false
    var mediaKind: String = "none"
    var badge: String = ""
    var videoWidth: Int = 0
    var videoHeight: Int = 0
    var pipReady: Bool = false
    /// Build 112: auto-start source-blocked (switch off
    /// / manualClose): no PiP controller exists by
    /// design, so pipReady=false is the correct state.
    var pipAutoBlocked: Bool = false
    var pipActive: Bool = false
    var playbackOpen: Bool = false
    var ended: Bool = false
    /// Build 99: live link evidence + freshness stamp, so
    /// the auto judgement can prove its snapshot was
    /// published after the switch (build 98 judged a
    /// stale manual-720 snapshot as auto effective=720).
    var mbps: Double = 0
    var recommendedQuality: String = ""
    var publishedAt: Date = .distantPast
    var publishSeq: Int = 0
    /// Build 100 scrub metrics. rawCurrent is the VLC
    /// picture clock itself: the UI `current` is frozen
    /// at the seek anchor until landing, so landed /
    /// rebound judged from it would be fabricated.
    /// -1 when the raw clock is unreadable/out of range.
    var rawCurrent: Double = -1
    var scrubbing: Bool = false
    var scrubValue: Double = 0
    var displayCurrent: Double = 0
    var previewSeekCount: Int = 0
    var pictureCoverShown: Bool = false
    var pictureCoverFailed: Bool = false
    var pictureStalled: Bool = false
    /// Build 114 frame evidence: original landed
    /// requires a confirmed frame, not a walking clock.
    var firstFrameConfirmed: Bool = false
    var voutAttached: Bool = false
    var frameRecoveryCount: Int = 0
    var speed: Double = 1
    var episodeIndex: Int = 0
    var episodeCount: Int = 0
    var translationEnabled: Bool = false
    var effectiveLang: String = ""
}

struct SelfTestPlaybackEvent {
    enum Kind: String {
        case playbackOpen
        case badgeShow
        case aligned
        case dropped
        case provisionalDisplayed
        case seekRecovery
        case qualitySwitch
        case reopened
        case firstResult
        case closed
    }
    var kind: Kind
    var at: Date = Date()
    var current: Double = 0
    var start: Double = -1
    var end: Double = -1
    /// Raw recognizer range start (build 101 diagnosis:
    /// first/long detail reports raw/est/end/display).
    var rawStart: Double = -1
    var lagSec: Double = -1
    var provisional: Bool = false
    var final: Bool = false
    var inPlace: Bool = false
    var chars: Int = 0
    var latencyMs: Int = -1
    var recoveryMs: Int = -1
    /// Sanitized tokens only (quality/kind/badge/reason).
    var detail: String = ""
    /// Build 103 grouping dimensions for the report
    /// evidence section (source/quality/lang/queueDepth).
    var source: String = ""
    var quality: String = ""
    var lang: String = ""
    var queueDepth: Int = -1
}

/// Log cursor over the capped AppLog ring: remembers the
/// baseline tail and returns only lines appended since,
/// even after old lines are evicted.
struct SelfTestLogCursor {
    private var baseline: [String]
    init(entries: [String]) { baseline = entries }
    mutating func newLines(from entries: [String]) -> [String] {
        // Longest suffix of baseline that is a prefix of
        // the current entries = the overlap still retained.
        var overlap = 0
        let maxOverlap = min(baseline.count, entries.count)
        if maxOverlap > 0 {
            for n in stride(from: maxOverlap, through: 1, by: -1) {
                if Array(baseline.suffix(n)) == Array(entries.prefix(n)) {
                    overlap = n
                    break
                }
            }
        }
        let fresh = Array(entries.dropFirst(overlap))
        baseline = entries
        return fresh
    }
}

@MainActor
final class SelfTestPlaybackSession: ObservableObject {
    /// Inert stand-in so LivePlayerView can always observe
    /// a session; never presented, never commanded.
    nonisolated(unsafe) static let inactive:
        SelfTestPlaybackSession = MainActor.assumeIsolated {
            SelfTestPlaybackSession()
        }

    @Published private(set) var commandSeq = 0
    /// Build 99: last command the player actually
    /// executed. The runner waits for this ack before
    /// sending the next command -- back-to-back sends in
    /// one runloop turn coalesce in SwiftUI onChange, so
    /// build 98's setPlaying+seek+pause collapsed to the
    /// pause alone and the seek never happened.
    @Published private(set) var executedSeq = 0
    private(set) var command: SelfTestPlaybackCommand?
    @Published private(set) var snapshot = SelfTestPlaybackSnapshot()
    /// Banner text shown over the player (phase + hint).
    @Published var phaseText = "自动化自测准备中…"
    @Published private(set) var cancelRequested = false
    private(set) var events: [SelfTestPlaybackEvent] = []
    var onCancel: (() -> Void)?
    private var lastSnapshotAt = Date.distantPast
    private var logCursor = SelfTestLogCursor(entries: [])

    func begin() {
        events = []
        cancelRequested = false
        snapshot = SelfTestPlaybackSnapshot()
        executedSeq = 0
        logCursor = SelfTestLogCursor(entries: AppLog.shared.entries)
    }

    @discardableResult
    func send(_ command: SelfTestPlaybackCommand) -> Int {
        self.command = command
        commandSeq += 1
        AppLog.write("selftest", "command \(command) seq=\(commandSeq)")
        return commandSeq
    }

    func markExecuted(seq: Int) {
        if seq > executedSeq { executedSeq = seq }
    }

    func requestCancel() {
        guard !cancelRequested else { return }
        cancelRequested = true
        AppLog.write("selftest", "cancel requested from player banner")
        onCancel?()
    }

    func record(_ event: SelfTestPlaybackEvent) {
        events.append(event)
        if events.count > 2000 { events.removeFirst(events.count - 2000) }
    }

    func events(of kind: SelfTestPlaybackEvent.Kind,
                since: Date) -> [SelfTestPlaybackEvent] {
        events.filter { $0.kind == kind && $0.at >= since }
    }

    /// Throttled snapshot publish: at most ~4/s unless a
    /// material field (quality/kind/badge/pip/open) changed.
    func updateSnapshot(_ next: SelfTestPlaybackSnapshot) {
        let old = snapshot
        let material = old.playerQuality != next.playerQuality
            || old.effectiveQuality != next.effectiveQuality
            || old.mediaKind != next.mediaKind
            || old.badge != next.badge
            || old.pipReady != next.pipReady
            || old.pipActive != next.pipActive
            || old.playbackOpen != next.playbackOpen
            || old.ended != next.ended
            || old.isPlaying != next.isPlaying
            || old.locked != next.locked
            || old.supportedQuality != next.supportedQuality
            || old.scrubbing != next.scrubbing
            || old.pictureCoverShown != next.pictureCoverShown
            || old.pictureCoverFailed != next.pictureCoverFailed
            || old.pictureStalled != next.pictureStalled
            || (next.scrubbing
                && abs(old.scrubValue - next.scrubValue) > 0.05)
        let now = Date()
        guard material
                || now.timeIntervalSince(lastSnapshotAt) >= 0.25
        else { return }
        lastSnapshotAt = now
        var stamped = next
        stamped.publishedAt = now
        stamped.publishSeq = old.publishSeq + 1
        snapshot = stamped
    }

    /// AppLog lines appended since the last call (fallback
    /// evidence for freeze / auto-recover / downgrade).
    func drainNewLogLines() -> [String] {
        logCursor.newLines(from: AppLog.shared.entries)
    }
}

struct SelfTestPlaybackPresentation: Identifiable {
    let id = UUID()
    let url: URL
    let item: PlaylistItem
    let session: SelfTestPlaybackSession
    let initialPosition: Double
}
