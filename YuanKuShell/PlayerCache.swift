import Foundation
import AVFoundation
import CryptoKit
import Network

/// Bounded pre-cache for swipe playback, sized like ddPlayer:
/// a deep forward buffer on the playing item itself (default
/// 60s, up to 120s) so 4K/high-bitrate LAN streams ride out
/// Wi-Fi dips instead of stalling, plus next/previous warming.
///
/// Playable path: the next playlist item is prepared as an AVPlayerItem
/// (tracks/duration loaded, forward buffer set) and the previous item is
/// retained at its stop point, so swiping either way starts immediately.
/// Disk path: only bounded Range segments (next video head, previous video
/// around its stop point) are stored under Caches/YuanKuPreCache, LRU-evicted
/// to the user-selected limit (Wi-Fi default 2 GB, cellular
/// default 256 MB, following the current network path like
/// ddPlayer's cache management). Whole files are never cached:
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
                self.enforceLimit()
                self.refreshUsage()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "yuanku.precache.path"))
    }

    private var preparedItems: [URL: AVPlayerItem] = [:]
    private var stopPositions: [URL: Double] = [:]
    private var downloadTasks: [String: URLSessionDownloadTask] = [:]
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "preCacheEnabled") as? Bool ?? true
    }
    var limitBytes: Int64 {
        let key = isCellular ? "preCacheCellularSizeMB" : "preCacheWiFiSizeMB"
        let fallback = isCellular ? 256 : 2048
        let mb = UserDefaults.standard.object(forKey: key) as? Int ?? fallback
        return Int64(max(mb, 64)) * 1024 * 1024
    }
    var limitText: String {
        ByteCountFormatter.string(fromByteCount: limitBytes, countStyle: .file)
    }
    var usageFraction: Double {
        min(Double(usageBytes) / Double(max(limitBytes, 1)), 1)
    }
    /// Apply a just-changed limit immediately (Settings pickers).
    func enforceLimitNow() {
        enforceLimit()
        refreshUsage()
    }
    var preCacheSeconds: Int {
        let sec = UserDefaults.standard.object(forKey: "preCacheSeconds") as? Int ?? 60
        return min(max(sec, 15), 180)
    }

    /// Deep forward buffer for every playing/prepared item
    /// (current, next, SMB): at 4K ~15 Mbps, 60s is ~112 MB in
    /// flight, which is what keeps LAN playback smooth. The
    /// first item previously got no explicit buffer at all.
    func configure(_ item: AVPlayerItem) {
        item.preferredForwardBufferDuration = TimeInterval(preCacheSeconds)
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

    /// Prepare the next video: load tracks/duration and set a forward
    /// buffer, plus a bounded head-segment Range download.
    func prepareNext(url: URL) {
        guard isEnabled, preparedItems[url] == nil, url.scheme == "http" || url.scheme == "https" else { return }
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        configure(item)
        preparedItems[url] = item
        Task {
            _ = try? await asset.load(.duration)
            _ = try? await asset.loadTracks(withMediaType: .video)
            _ = try? await asset.loadTracks(withMediaType: .audio)
        }
        // ~2 MB per pre-cache second (4K headroom), capped per segment.
        let bytes = Int64(min(max(preCacheSeconds, 5), 120)) * 2 * 1024 * 1024
        downloadSegment(url: url, start: 0, byteCount: bytes, tag: "head")
    }

    /// Warm a bounded segment around the previous video's stop point.
    func preparePrevious(url: URL, duration: Double) {
        guard isEnabled, url.scheme == "http" || url.scheme == "https" else { return }
        let pos = stopPositions[url] ?? 0
        Task {
            guard let length = await contentLength(url: url), length > 0 else { return }
            let fraction = duration > 0 ? min(max(pos / duration, 0), 1) : 0
            let center = Int64(Double(length) * fraction)
            let start = max(Int64(0), center - 2 * 1024 * 1024)
            downloadSegment(url: url, start: start, byteCount: 64 * 1024 * 1024, tag: "prev")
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
        for task in downloadTasks.values { task.cancel() }
        downloadTasks.removeAll()
        preparedItems.removeAll()
        stopPositions.removeAll()
        try? FileManager.default.removeItem(at: cacheDir)
        refreshUsage()
    }

    func refreshUsage() {
        var total: Int64 = 0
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
