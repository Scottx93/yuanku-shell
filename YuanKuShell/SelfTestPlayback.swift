import Foundation
import SwiftUI

// Build 97: automated self-test playback session.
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

    /// Tolerant parse of the parallel server contract:
    /// protocol/version/id/rel/videoPath|urlPath/
    /// durationSec|duration/width/height/
    /// expectedCues[{id,start,end,text,kind}]/
    /// seekPoints{firstCueSeek,longSentenceSeek,
    /// steadyStart,pausePoint}/sha256/size. Numbers may
    /// arrive as NSNumber or String; the payload may be
    /// wrapped in manifest/data. Unknown keys are ignored.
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
        func str(_ keys: [String]) -> String {
            for k in keys {
                if let v = root[k] as? String, !v.isEmpty { return v }
                if let v = root[k] as? NSNumber { return v.stringValue }
            }
            return ""
        }
        func num(_ keys: [String]) -> Double {
            for k in keys {
                if let v = root[k] as? NSNumber { return v.doubleValue }
                if let v = root[k] as? String,
                   let d = Double(v) { return d }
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
                kind: c["kind"] as? String ?? ""))
        }
        cues.sort { $0.start < $1.start }
        var seek: SelfTestSeekPoints?
        if let sp = root["seekPoints"] as? [String: Any] {
            func snum(_ keys: [String]) -> Double? {
                for k in keys {
                    if let v = sp[k] as? NSNumber { return v.doubleValue }
                    if let v = sp[k] as? String,
                       let d = Double(v) { return d }
                    // Server contract: {atSec, expectCueId, note}.
                    if let d = sp[k] as? [String: Any] {
                        for dk in ["atSec", "at", "sec", "start"] {
                            if let v = d[dk] as? NSNumber {
                                return v.doubleValue
                            }
                            if let v = d[dk] as? String,
                               let n = Double(v) { return n }
                        }
                    }
                }
                return nil
            }
            if let a = snum(["firstCueSeek", "firstCue", "first"]),
               let b = snum(["longSentenceSeek", "longSentence", "long"]),
               let c = snum(["steadyStart", "steady"]),
               let d = snum(["pausePoint", "pause"]) {
                seek = SelfTestSeekPoints(
                    firstCueSeek: a, longSentenceSeek: b,
                    steadyStart: c, pausePoint: d)
            }
        }
        var m = SelfTestManifest(
            protocolVersion: str(["protocol", "protocolVersion"]),
            version: str(["version"]),
            id: str(["id", "fixtureId", "name"]),
            rel: {
                let v = str(["rel"])
                return v.isEmpty ? nil : v
            }(),
            videoPath: {
                let v = str(["videoPath", "urlPath", "path", "url"])
                return v.isEmpty ? nil : v
            }(),
            durationSec: num(["durationSec", "duration"]),
            width: Int(num(["width", "pixelWidth"])),
            height: Int(num(["height", "pixelHeight"])),
            expectedCues: cues,
            seekPoints: seek,
            sha256: str(["sha256", "hash"]).lowercased(),
            size: Int64(num(["size", "fileSize", "bytes"])))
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
    var pipActive: Bool = false
    var playbackOpen: Bool = false
    var ended: Bool = false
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
        case firstResult
        case closed
    }
    var kind: Kind
    var at: Date = Date()
    var current: Double = 0
    var start: Double = -1
    var end: Double = -1
    var lagSec: Double = -1
    var provisional: Bool = false
    var final: Bool = false
    var inPlace: Bool = false
    var chars: Int = 0
    var latencyMs: Int = -1
    var recoveryMs: Int = -1
    /// Sanitized tokens only (quality/kind/badge/reason).
    var detail: String = ""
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
        logCursor = SelfTestLogCursor(entries: AppLog.shared.entries)
    }

    func send(_ command: SelfTestPlaybackCommand) {
        self.command = command
        commandSeq += 1
        AppLog.write("selftest", "command \(command) seq=\(commandSeq)")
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
        let now = Date()
        guard material
                || now.timeIntervalSince(lastSnapshotAt) >= 0.25
        else { return }
        lastSnapshotAt = now
        snapshot = next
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
