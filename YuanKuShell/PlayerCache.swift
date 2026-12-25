import Foundation
import AVFoundation
import CryptoKit
import Network

/// Streaming cache (v2.0, dd-style limits): user-set
/// Wi-Fi/cellular caps in Settings, automatic otherwise. The forward buffer and the bounded disk
/// segments size themselves from the current network path —
/// deep on Wi-Fi/LAN so 4K rides out dips, shallow on cellular
/// so mobile data is not burned — plus next/previous warming.
///
/// Playable path: the next playlist item is prepared as an AVPlayerItem
/// (tracks/duration loaded, forward buffer set) and the previous item is
/// retained at its stop point, so swiping either way starts immediately.
/// Disk path: only bounded Range segments (next video head, previous video
/// around its stop point) are stored under Caches/YuanKuPreCache, LRU-evicted
/// to an internal limit (Wi-Fi 2 GB, cellular 256 MB, following
/// the current network path). Whole files are never cached:
/// if the server ignores Range and returns 200 with an oversized body, the
/// download is discarded. Everything is cleared when the player exits, and
/// items outside the prev/current/next window are evicted while swiping.
@MainActor
final class PlayerPrecacheManager: ObservableObject {
    static let shared = PlayerPrecacheManager()

    @Published private(set) var usageBytes: Int64 = 0
    /// True on an expensive (cellular) path: the smaller
    /// cellular cache limit applies instead of the Wi-Fi one.
    @Published private(set) var isCellular = false
    private let pathMonitor = NWPathMonitor()

    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let expensive = path.isExpensive
            Task { @MainActor in
                guard let self, self.isCellular != expensive else { return }
                self.isCellular = expensive
                UserDefaults.standard.set(expensive,
                                          forKey: "preCacheIsCellular")
                self.enforceLimit()
                self.refreshUsage()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "yuanku.precache.path"))
    }

    private var preparedItems: [URL: AVPlayerItem] = [:]
    private var stopPositions: [URL: Double] = [:]
    private var downloadTasks: [String: URLSessionDownloadTask] = [:]
    /// Deferred precache work (build 74): next/previous
    /// warming waits for first frame + stable playback
    /// instead of competing with it at load time.
    private var pendingWork: [String: DispatchWorkItem] = [:]
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.waitsForConnectivity = false
        // Precache is one low-priority stream, never a fan-out.
        cfg.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: cfg)
    }()

    /// Always on: like Infuse, streaming cache is automatic
    /// and has no user switch or size picker.
    var isEnabled: Bool { true }
    /// dd-style cache limits (v2.0): user-set in Settings
    /// 缓存管理, Wi-Fi default 2GB / cellular 256MB, applied
    /// to the pre-cache segments and the FFmpeg range-chunk
    /// cache alike, switched by the current network path.
    nonisolated static func cacheLimitBytes() -> Int64 {
        let d = UserDefaults.standard
        let wifiMB = d.object(forKey: "preCacheWiFiSizeMB") as? Int ?? 2048
        let cellMB = d.object(forKey: "preCacheCellularSizeMB") as? Int ?? 256
        let cellular = d.bool(forKey: "preCacheIsCellular")
        return Int64(cellular ? cellMB : wifiMB) * 1024 * 1024
    }
    var limitBytes: Int64 { Self.cacheLimitBytes() }
    /// Forward-buffer seconds: adaptive tier (10/30/60),
    /// capped at 20 on cellular data.
    var bufferSeconds: Int {
        min(RemoteAdaptive.shared.params.avForwardBufferSec,
            isCellular ? 20 : 60)
    }
    var limitText: String {
        ByteCountFormatter.string(fromByteCount: limitBytes, countStyle: .file)
    }
    var usageFraction: Double {
        min(Double(usageBytes) / Double(max(limitBytes, 1)), 1)
    }

    /// Deep forward buffer for every playing/prepared item
    /// (current, next, SMB): at 4K ~15 Mbps, 60s is ~112 MB in
    /// flight, which is what keeps LAN playback smooth. The
    /// first item previously got no explicit buffer at all.
    func configure(_ item: AVPlayerItem) {
        item.preferredForwardBufferDuration = TimeInterval(bufferSeconds)
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
    }

    private var cacheDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("YuanKuPreCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: Prepared items (next head / previous stop point)

    func preparedItem(for url: URL) -> AVPlayerItem? {
        guard isEnabled else { return nil }
        return preparedItems.removeValue(forKey: url)
    }

    func stopPosition(for url: URL) -> Double { stopPositions[url] ?? 0 }

    /// Retain the item being left, at its stop point, for swipe-back.
    func remember(item: AVPlayerItem?, url: URL, position: Double) {
        guard isEnabled else { return }
        stopPositions[url] = position
        if let item { preparedItems[url] = item }
    }

    /// Run `work` after the tier's precache delay, and only
    /// once playback is stable (or the player has closed):
    /// first frame always wins the link. Re-checks every 5s,
    /// gives up deferring after ~60s so a paused player does
    /// not block warming forever.
    private func deferPrecache(key: String, retries: Int = 0,
                               work: @escaping () -> Void) {
        pendingWork[key]?.cancel()
        let delay = retries == 0
            ? RemoteAdaptive.shared.params.precacheDelaySec : 5
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingWork.removeValue(forKey: key)
            let gate = RemoteAdaptive.shared
            if gate.isPlaybackActive, !gate.playbackStable,
               retries < 12 {
                self.deferPrecache(key: key, retries: retries + 1,
                                   work: work)
                return
            }
            work()
        }
        pendingWork[key] = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay, execute: item)
    }

    /// Prepare the next video: load tracks/duration and set a forward
    /// buffer, plus a bounded head-segment Range download.
    /// Build 74: deferred until playback is stable and sized
    /// by tier (8/32/120MB, cellular-capped) -- the old
    /// immediate 120MB head download + AVAsset probe ran in
    /// parallel with first frame on the remote link.
    func prepareNext(url: URL) {
        guard isEnabled, preparedItems[url] == nil, url.scheme == "http" || url.scheme == "https" else { return }
        deferPrecache(key: "next|" + url.absoluteString) { [weak self] in
            guard let self, self.preparedItems[url] == nil else { return }
            let asset = AVURLAsset(url: url)
            let item = AVPlayerItem(asset: asset)
            self.configure(item)
            self.preparedItems[url] = item
            Task {
                _ = try? await asset.load(.duration)
                _ = try? await asset.loadTracks(withMediaType: .video)
                _ = try? await asset.loadTracks(withMediaType: .audio)
            }
            let mb = min(RemoteAdaptive.shared.params.precacheNextMB,
                         self.isCellular ? 32 : 120)
            self.downloadSegment(url: url, start: 0,
                                 byteCount: Int64(mb) * 1024 * 1024,
                                 tag: "head")
        }
    }

    /// Warm a bounded segment around the previous video's stop point.
    func preparePrevious(url: URL, duration: Double) {
        guard isEnabled, url.scheme == "http" || url.scheme == "https" else { return }
        let pos = stopPositions[url] ?? 0
        deferPrecache(key: "prev|" + url.absoluteString) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard let length = await self.contentLength(url: url),
                      length > 0 else { return }
                let fraction = duration > 0
                    ? min(max(pos / duration, 0), 1) : 0
                let center = Int64(Double(length) * fraction)
                let start = max(Int64(0), center - 2 * 1024 * 1024)
                let mb = min(
                    RemoteAdaptive.shared.params.precachePrevMB,
                    self.isCellular ? 16 : 64)
                self.downloadSegment(
                    url: url, start: start,
                    byteCount: Int64(mb) * 1024 * 1024, tag: "prev")
            }
        }
    }

    /// Keep only prev/current/next; evict everything older (swiped past).
    func evict(keeping: Set<URL>) {
        for url in Array(preparedItems.keys) where !keeping.contains(url) {
            preparedItems.removeValue(forKey: url)
        }
        for url in Array(stopPositions.keys) where !keeping.contains(url) {
            stopPositions.removeValue(forKey: url)
        }
        for (key, item) in pendingWork
        where !keeping.contains(where: {
            key.hasSuffix("|" + $0.absoluteString)
        }) {
            item.cancel()
            pendingWork.removeValue(forKey: key)
        }
        let keepPrefixes = Set(keeping.map { filePrefix(for: $0) })
        for (key, task) in downloadTasks {
            if !keepPrefixes.contains(where: { key.hasPrefix($0) }) {
                task.cancel(); downloadTasks.removeValue(forKey: key)
            }
        }
        if let files = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) {
            for file in files where !keepPrefixes.contains(where: { file.lastPathComponent.hasPrefix($0) }) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        refreshUsage()
    }

    func clearAll() {
        for item in pendingWork.values { item.cancel() }
        pendingWork.removeAll()
        for task in downloadTasks.values { task.cancel() }
        downloadTasks.removeAll()
        preparedItems.removeAll()
        stopPositions.removeAll()
        try? FileManager.default.removeItem(at: cacheDir)
        RangeChunkCache.clearAll()
        refreshUsage()
    }

    func refreshUsage() {
        // Usage covers pre-cache segments + FFmpeg range chunks.
        var total: Int64 = RangeChunkCache.usageBytes()
        if let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDir, includingPropertiesForKeys: [.fileSizeKey]) {
            for file in files {
                total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        usageBytes = total
    }

    var usageText: String {
        ByteCountFormatter.string(fromByteCount: usageBytes, countStyle: .file)
    }

    // MARK: Disk segments

    private func filePrefix(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(16) + "-"
    }

    private func contentLength(url: URL) async -> Int64? {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.setValue("low", forHTTPHeaderField: "X-Yuanku-Priority")
        req.timeoutInterval = 10
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (_, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        let length = http.expectedContentLength
        return length > 0 ? length : nil
    }

    private func downloadSegment(url: URL, start: Int64, byteCount: Int64, tag: String) {
        let name = "\(filePrefix(for: url))\(tag)-\(start).bin"
        let dest = cacheDir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
            return
        }
        guard downloadTasks[name] == nil else { return }
        var req = URLRequest(url: url)
        // Protocol 0.1 §6.3: single-segment Range; 206 expected,
        // a bounded 200 is tolerated, whole files never kept.
        req.setValue("bytes=\(start)-\(start + byteCount - 1)", forHTTPHeaderField: "Range")
        // Low priority at the server too: while a playback
        // stream is in flight this segment is rate-capped
        // (deep tier on a fast LAN opts out of yielding).
        req.setValue("low", forHTTPHeaderField: "X-Yuanku-Priority")
        if !RemoteAdaptive.shared.params.downloadYieldDuringPlayback {
            req.setValue("0", forHTTPHeaderField: "X-Yuanku-Yield")
        }
        req.timeoutInterval = 60
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let task = session.downloadTask(with: req) { [weak self] tmp, response, _ in
            // Move the CFNetworkDownload temp file synchronously:
            // the system deletes it when this handler returns.
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("precache-\(UUID().uuidString)")
            var stagedOK = false
            if let tmp {
                do { try FileManager.default.moveItem(at: tmp, to: staged); stagedOK = true }
                catch {
                    try? FileManager.default.copyItem(at: tmp, to: staged)
                    stagedOK = FileManager.default.fileExists(atPath: staged.path)
                }
            }
            Task { @MainActor in
                guard let self else {
                    try? FileManager.default.removeItem(at: staged); return
                }
                self.downloadTasks.removeValue(forKey: name)
                guard stagedOK, let http = response as? HTTPURLResponse else {
                    try? FileManager.default.removeItem(at: staged); return
                }
                // 206 = bounded segment. 200 means Range was ignored;
                // never keep a whole (potentially multi-GB) file.
                let size = Int64((try? staged.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                guard http.statusCode == 206 || (http.statusCode == 200 && size <= byteCount) else {
                    try? FileManager.default.removeItem(at: staged); return
                }
                try? FileManager.default.createDirectory(at: self.cacheDir,
                                                         withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.moveItem(at: staged, to: dest)
                try? FileManager.default.removeItem(at: staged)
                self.enforceLimit()
                self.refreshUsage()
            }
        }
        downloadTasks[name] = task
        task.priority = 0.2
        task.resume()
    }

    private func enforceLimit() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = files.map {
            let v = try? $0.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return ($0, Int64(v?.fileSize ?? 0), v?.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        entries.sort { $0.date < $1.date }   // LRU first
        for entry in entries where total > limitBytes {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}
