import Foundation

/// Build 74: automatic connection-quality adaptation
/// (Scott 2026-12-25: 「可以自动吗 根据实时的连接质量调整」).
///
/// The same server is two different servers depending on
/// the path: on home Wi-Fi it is a fast LAN box (deep
/// buffers, parallel covers/downloads, big next-episode
/// precache all help); over a remote VPN link one
/// connection gets a fraction of the uplink and every
/// parallel transfer steals
/// first-frame bandwidth. IP-based "remote" detection cannot
/// tell these apart (the VPN address IS a LAN address), so
/// this engine measures the link as it is actually used:
///
///   - Range-chunk throughput (FFmpeg audio pipeline fetches,
///     EWMA; playback-class traffic only -- throttled
///     low-priority traffic must never feed the estimate or
///     the tiers would chase their own tail)
///   - small-request latency (cover thumbs while not playing)
///   - first-frame time (VLC load -> picture playing)
///   - stall count (VLC watchdog nudges, 60s window)
///
/// Three tiers, hysteresis both ways so it cannot flap:
/// downgrades need two consecutive bad evaluations (or a hard
/// signal: >=4 stalls/min, first frame >11s) with an 8s dwell;
/// upgrades need the better tier to look right continuously
/// for 30s, throughput above a margin band (10/40Mbps vs the
/// 6/28Mbps tier edges), no stall in the last minute, and a
/// 45s dwell. Tier + EWMAs persist across launches, so the
/// next video -- and the next day in the same place -- starts
/// in the right tier instead of re-learning from scratch.
///
/// Adjustments apply to the NEXT load / next fetch, never by
/// interrupting current playback, and never touch the
/// build-33 recognition/sync parameters: this file only sizes
/// caches, chunking, parallelism and who yields to playback.
/// Settings › 播放设定 › 网络自适应: 自动 (default) or a
/// fixed manual tier （首帧优先 / 均衡 / 深缓冲）.
enum NetTier: Int, Comparable {
    case firstFrame = 0   // 首帧优先: slow/remote link
    case balanced = 1     // 均衡: build-74 defaults
    case deep = 2         // 深缓冲: fast LAN

    static func < (a: NetTier, b: NetTier) -> Bool {
        a.rawValue < b.rawValue
    }
    var label: String {
        switch self {
        case .firstFrame: return "首帧优先"
        case .balanced: return "均衡"
        case .deep: return "深缓冲"
        }
    }
    var key: String {
        switch self {
        case .firstFrame: return "firstFrame"
        case .balanced: return "balanced"
        case .deep: return "deep"
        }
    }
    static func fromKey(_ key: String?) -> NetTier? {
        switch key {
        case "firstFrame": return .firstFrame
        case "balanced": return .balanced
        case "deep": return .deep
        default: return nil
        }
    }
}

struct NetTierParams {
    /// VLC HTTP start cache. Balanced keeps the build-74
    /// 1000ms cap; first-frame shaves it, deep restores the
    /// old LAN 2s.
    var vlcCacheMs: Int
    /// AVPlayer preferredForwardBufferDuration (seconds).
    var avForwardBufferSec: Int
    /// Next/previous episode precache segment sizes (MB) and
    /// how long after playback starts precache may begin.
    /// Even the slow tier precaches a little, but only once
    /// playback is stable and at low priority (server-side
    /// throttle + task priority), never against first frame.
    var precacheNextMB: Int
    var precachePrevMB: Int
    var precacheDelaySec: Double
    /// Cover/photo prefetch parallelism, and whether it
    /// pauses outright while the player is open.
    var imageConcurrency: Int
    var imageYieldDuringPlayback: Bool
    /// Downloads: suspend while playing / max parallel.
    var downloadYieldDuringPlayback: Bool
    var downloadConcurrency: Int
    /// FFmpeg Range chunk size (KB): small chunks waste less
    /// on head/tail index probes and seeks on a slow link;
    /// big chunks cut request count on LAN.
    var chunkKB: Int
    /// Next-chunk prefetch depth for the FFmpeg pipeline
    /// (only once playback is stable; 0 = never compete).
    var ffmpegPrefetchChunks: Int
    var ffmpegConnections: Int
    /// Library list cover thumbnail width (server thumb
    /// endpoint; originals only in the lightbox/edit dialog)
    /// and first-page size for chunked grid rendering.
    var coverThumbWidth: Int
    var libraryPageSize: Int

    static func forTier(_ tier: NetTier) -> NetTierParams {
        switch tier {
        case .firstFrame:
            return NetTierParams(
                vlcCacheMs: 600, avForwardBufferSec: 10,
                precacheNextMB: 8, precachePrevMB: 4,
                precacheDelaySec: 25,
                imageConcurrency: 1,
                imageYieldDuringPlayback: true,
                downloadYieldDuringPlayback: true,
                downloadConcurrency: 1,
                chunkKB: 256, ffmpegPrefetchChunks: 0,
                ffmpegConnections: 1,
                coverThumbWidth: 240, libraryPageSize: 40)
        case .balanced:
            return NetTierParams(
                vlcCacheMs: 1000, avForwardBufferSec: 30,
                precacheNextMB: 32, precachePrevMB: 16,
                precacheDelaySec: 8,
                imageConcurrency: 2,
                imageYieldDuringPlayback: true,
                downloadYieldDuringPlayback: true,
                downloadConcurrency: 1,
                chunkKB: 512, ffmpegPrefetchChunks: 1,
                ffmpegConnections: 2,
                coverThumbWidth: 480, libraryPageSize: 80)
        case .deep:
            return NetTierParams(
                vlcCacheMs: 2000, avForwardBufferSec: 60,
                precacheNextMB: 120, precachePrevMB: 64,
                precacheDelaySec: 2,
                imageConcurrency: 4,
                imageYieldDuringPlayback: false,
                downloadYieldDuringPlayback: false,
                downloadConcurrency: 2,
                chunkKB: 1024, ffmpegPrefetchChunks: 1,
                ffmpegConnections: 2,
                coverThumbWidth: 480, libraryPageSize: 160)
        }
    }
}

final class RemoteAdaptive {
    static let shared = RemoteAdaptive()

    private let lock = NSLock()
    private var tier: NetTier
    private var throughputMbps: Double = 0   // EWMA, 0 = no sample
    private var latencyMs: Double = 0        // EWMA, 0 = no sample
    private var firstFrameSec: Double = 0    // EWMA, 0 = no sample
    private var lastFirstFrameAt = Date.distantPast
    private var stallTimes: [Date] = []
    private var samples = 0
    private var badStreak = 0
    private var upgradeCandidate: NetTier?
    private var upgradeCandidateSince = Date.distantPast
    private var lastTierChange = Date.distantPast
    private var lastSummaryLog = Date.distantPast

    // Playback gate: who must yield, and when prefetch may run.
    private var playbackActive = false
    private var playbackSince = Date.distantPast
    private var firstFrameAt: Date?

    private init() {
        let d = UserDefaults.standard
        tier = NetTier.fromKey(d.string(forKey: "netAdaptTier"))
            ?? .balanced
        throughputMbps = d.double(forKey: "netAdaptMbps")
        latencyMs = d.double(forKey: "netAdaptLatencyMs")
        // A manual tier wins from the first read.
        if let manual = Self.manualTier() { tier = manual }
    }

    // MARK: Mode (Settings)

    /// "auto" (default) | "firstFrame" | "balanced" | "deep"
    static var mode: String {
        UserDefaults.standard.string(forKey: "remoteAdaptiveMode")
            ?? "auto"
    }
    static func manualTier() -> NetTier? {
        NetTier.fromKey(mode)
    }
    /// Settings picker changed: apply immediately (next load /
    /// next fetch; current playback is never interrupted).
    func modeChanged() {
        lock.lock()
        if let manual = Self.manualTier() {
            tier = manual
        }
        badStreak = 0
        upgradeCandidate = nil
        lastTierChange = Date()
        let t = tier
        lock.unlock()
        persist()
        AppLog.write("netadapt",
            "mode=\(Self.mode) tier=\(t.key) \(metricsText())")
    }

    /// Quality tier the measured throughput supports, same
    /// thresholds as the nettest suggestion:
    /// >=25 original / >=3.9 1080 / >=2.4 720 / >=1.0 480 /
    /// else 360. nil when nothing measured yet. Used by
    /// the player 自动码率 before any speed test exists.
    var suggestedQualityKey: String? {
        lock.lock(); defer { lock.unlock() }
        guard throughputMbps > 0 else { return nil }
        // Latency discount: aggregate throughput overstates
        // what one stream sustains at high RTT.
        return NetQualityPolicy.key(forMbps: throughputMbps,
                                    latencyMs: latencyMs)
    }
    /// EWMA small-request latency, 0 = no sample. The
    /// original-tier proxy sizes its lane count from it.
    var latencySnapshot: Double {
        lock.lock(); defer { lock.unlock() }
        return latencyMs
    }
    /// Build 78 ABR snapshot: throughput + stalls/min.
    var abrSnapshot: (mbps: Double, stallsPerMin: Int) {
        lock.lock(); defer { lock.unlock() }
        return (throughputMbps, recentStallsLocked())
    }
    var currentTier: NetTier {
        lock.lock(); defer { lock.unlock() }
        return tier
    }
    var params: NetTierParams {
        NetTierParams.forTier(currentTier)
    }
    /// One-line state for Settings + logs.
    var summaryText: String {
        let modeText = Self.manualTier() == nil
            ? "自动 · 当前\(currentTier.label)"
            : "手动 · \(currentTier.label)"
        return modeText + "（" + metricsText() + "）"
    }
    private func metricsText() -> String {
        lock.lock(); defer { lock.unlock() }
        let mbps = throughputMbps > 0
            ? String(format: "%.1fMbps", throughputMbps) : "测速中"
        let lat = latencyMs > 0
            ? String(format: "%.0fms", latencyMs) : "-"
        let ff = firstFrameSec > 0
            ? String(format: "首帧%.1fs", firstFrameSec) : "首帧-"
        return "\(mbps) 延迟\(lat) \(ff) 卡顿\(recentStallsLocked())/min"
    }

    // MARK: Playback gate

    func setPlaybackActive(_ active: Bool) {
        lock.lock()
        playbackActive = active
        if active {
            playbackSince = Date()
            firstFrameAt = nil
        }
        lock.unlock()
    }
    var isPlaybackActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return playbackActive
    }
    /// First picture is up (idempotent per playback session).
    func markFirstFrame() {
        lock.lock()
        if playbackActive, firstFrameAt == nil {
            firstFrameAt = Date()
        }
        lock.unlock()
    }
    /// Playback stable enough that low-priority prefetch may
    /// share the link: first frame seen >5s ago (or, if no
    /// first-frame signal arrived, player open >25s).
    var playbackStable: Bool {
        lock.lock(); defer { lock.unlock() }
        guard playbackActive else { return false }
        if let ff = firstFrameAt {
            return Date().timeIntervalSince(ff) > 5
        }
        return Date().timeIntervalSince(playbackSince) > 25
    }

    // MARK: Metric intake

    /// Playback-class Range fetch finished. Only sizeable
    /// fetches count; tiny probes are latency, not throughput.
    func recordThroughput(bytes: Int64, seconds: Double) {
        guard bytes >= 128 * 1024, seconds > 0.03, seconds < 60
        else { return }
        let mbps = min(Double(bytes) * 8 / seconds / 1_000_000, 400)
        lock.lock()
        throughputMbps = throughputMbps > 0
            ? throughputMbps * 0.7 + mbps * 0.3 : mbps
        samples += 1
        lock.unlock()
        evaluate(reason: "throughput")
        summaryLogIfDue()
    }

    /// Small-request round trip. Callers must not report
    /// throttled/yielded requests (they would fake latency).
    func recordLatency(ms: Double) {
        guard ms > 1, ms < 10_000 else { return }
        lock.lock()
        latencyMs = latencyMs > 0 ? latencyMs * 0.7 + ms * 0.3 : ms
        samples += 1
        lock.unlock()
        evaluate(reason: "latency")
    }

    func recordFirstFrame(seconds: Double) {
        guard seconds > 0.1, seconds < 120 else { return }
        lock.lock()
        firstFrameSec = firstFrameSec > 0
            ? firstFrameSec * 0.6 + seconds * 0.4 : seconds
        lastFirstFrameAt = Date()
        samples += 1
        lock.unlock()
        markFirstFrame()
        AppLog.write("netadapt",
            "firstFrame=\(String(format: "%.1f", seconds))s tier=\(currentTier.key) \(metricsText())")
        evaluate(reason: "firstFrame")
    }

    func recordStall() {
        lock.lock()
        stallTimes.append(Date())
        lock.unlock()
        AppLog.write("netadapt",
            "stall tier=\(currentTier.key) \(metricsText())")
        evaluate(reason: "stall")
    }

    // MARK: Tier evaluation (hysteresis)

    private func recentStallsLocked() -> Int {
        let cutoff = Date().addingTimeInterval(-60)
        stallTimes.removeAll { $0 < cutoff }
        return stallTimes.count
    }

    /// Tier the metrics point at right now, before hysteresis.
    /// Edges: <6Mbps first-frame, 6-28 balanced, >28 deep;
    /// latency >320ms / first frame >11s / >=4 stalls force
    /// first-frame; >170ms / >7s / >=2 stalls cap at balanced.
    private func desiredTierLocked() -> NetTier {
        guard samples > 0 else { return tier }
        var desired: NetTier = .balanced
        if throughputMbps > 0 {
            desired = throughputMbps < 6 ? .firstFrame
                : (throughputMbps > 28 ? .deep : .balanced)
        }
        let stalls = recentStallsLocked()
        let ffFresh = Date().timeIntervalSince(lastFirstFrameAt) < 1800
        if latencyMs > 320 || stalls >= 4
            || (ffFresh && firstFrameSec > 11) {
            desired = .firstFrame
        } else if latencyMs > 170 || stalls >= 2
            || (ffFresh && firstFrameSec > 7) {
            desired = min(desired, .balanced)
        }
        return desired
    }

    private func evaluate(reason: String) {
        guard Self.manualTier() == nil else { return }
        lock.lock()
        let desired = desiredTierLocked()
        var change: (from: NetTier, to: NetTier)?
        if desired == tier {
            badStreak = 0
            upgradeCandidate = nil
        } else if desired < tier {
            // Downgrade: fast but not twitchy. Hard signals
            // act at once; otherwise two bad evaluations and
            // an 8s dwell since the last change.
            upgradeCandidate = nil
            badStreak += 1
            let hard = recentStallsLocked() >= 4
                || (Date().timeIntervalSince(lastFirstFrameAt) < 60
                    && firstFrameSec > 11)
            let dwellOK = Date().timeIntervalSince(lastTierChange) > 8
            if (hard || badStreak >= 2) && (dwellOK || hard) {
                change = (tier, desired)
                tier = desired
                badStreak = 0
                lastTierChange = Date()
            }
        } else {
            // Upgrade: slow on purpose. The better tier must
            // hold for 30s, throughput must clear a margin
            // band above the edge, no recent stall, 45s dwell.
            badStreak = 0
            if upgradeCandidate != desired {
                upgradeCandidate = desired
                upgradeCandidateSince = Date()
            }
            let marginOK = desired == .deep
                ? throughputMbps > 40 : throughputMbps > 10
            let heldOK = Date().timeIntervalSince(
                upgradeCandidateSince) > 30
            let dwellOK = Date().timeIntervalSince(lastTierChange) > 45
            if marginOK && heldOK && dwellOK
                && recentStallsLocked() == 0 {
                // One step at a time: firstFrame -> balanced
                // -> deep, never a jump over the middle.
                let next = NetTier(rawValue: tier.rawValue + 1)
                    ?? desired
                change = (tier, next)
                tier = next
                upgradeCandidate = nil
                lastTierChange = Date()
            }
        }
        lock.unlock()
        if let change {
            persist()
            AppLog.write("netadapt",
                "tier \(change.from.key)->\(change.to.key) reason=\(reason) \(metricsText())")
        }
    }

    private func summaryLogIfDue() {
        lock.lock()
        let due = Date().timeIntervalSince(lastSummaryLog) > 60
        if due { lastSummaryLog = Date() }
        lock.unlock()
        if due {
            persist()
            AppLog.write("netadapt",
                "tier=\(currentTier.key) \(metricsText())")
        }
    }

    private func persist() {
        lock.lock()
        let t = tier, mbps = throughputMbps, lat = latencyMs
        lock.unlock()
        let d = UserDefaults.standard
        d.set(t.key, forKey: "netAdaptTier")
        d.set(mbps, forKey: "netAdaptMbps")
        d.set(lat, forKey: "netAdaptLatencyMs")
    }
}
