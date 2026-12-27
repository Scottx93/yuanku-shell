import Foundation
import Network
import WebKit

// Build 78 (Scott 2026-12-25): multi-connection parallel HLS
// segment prefetch. VLC fetches HLS segments over ONE
// connection; on the cross-border chain link a single
// connection is capped ~1Mbps while parallel connections
// aggregate several times that. So the picture URL handed to
// VLC points at a loopback proxy in this app: the proxy
// serves the (rewritten) playlist and segments from a local
// cache, and a scheduler prefetches upcoming segments over
// up to 4 parallel connections (lane count adapts to the
// measured throughput: slow link = more lanes, fast/LAN =
// fewer). Seek = VLC requests a far segment; the scheduler
// cancels stale prefetches and re-windows from there.
// Quality switch / ABR = new session, old tasks cancelled.
// Any proxy failure falls back to the direct server URL at
// pictureURL time (listener not ready yet).
// Server side (protocol 0.6): prefetch requests carry pf=1
// and must never kill the running segment generator; only
// a playback request (seek / new session) may restart it.
final class HLSPrefetchProxy {
    static let shared = HLSPrefetchProxy()

    private let queue = DispatchQueue(label: "yuanku.hlsproxy")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private var listenerReady = false
    private let readySemaphore = DispatchSemaphore(value: 0)

    // Current session (one picture stream at a time).
    private var sessionID = 0
    private var remotePlaylist: URL?
    private var segBase: URLComponents?   // /api/hls/seg?...
    private var cacheDir: URL?
    private var cookieHeader: String?
    private var segCount = 0
    private var playlistText: String?
    private var anchorIdx = 0             // last VLC-requested seg
    private var inFlight: [Int: URLSessionDataTask] = [:]
    private var waiters: [Int: [(Data?) -> Void]] = [:]
    private var hits = 0
    private var misses = 0
    // Build 115 throughput evidence: fetched bytes +
    // fetch wall time, logged as Mbps in cache line.
    private var fetchedBytes: Int64 = 0
    private var fetchStartedAt: Date? = nil
    private var lastThroughputLogAt = Date.distantPast

    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 35
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private init() { startListener() }

    // MARK: Listener

    static func warmUp() { _ = shared }
    private func startListener() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint =
            .hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else {
            AppLog.write("hlsproxy", "listener create failed")
            return
        }
        listener = l
        l.newConnectionHandler = { [weak self] c in
            self?.handle(c)
        }
        l.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            if case .ready = s, let p = l.port {
                self.queue.async {
                    self.port = p.rawValue
                    if !self.listenerReady {
                        self.listenerReady = true
                        self.readySemaphore.signal()
                    }
                    AppLog.write("hlsproxy",
                        "listening 127.0.0.1:\(p.rawValue)")
                }
            } else if case .failed(let err) = s {
                AppLog.write("hlsproxy", "listener failed \(err)")
                self.queue.async {
                    self.listener = nil; self.port = 0
                    self.listenerReady = false
                    self.readySemaphore.signal()
                }
            }
        }
        l.start(queue: queue)
    }

    /// Lane count from measured throughput (netadapt/nettest
    /// share RemoteAdaptive): the slower the single
    /// connection, the more parallel lanes pay off. LAN-fast
    /// links need no parallelism.
    private var laneCount: Int {
        if Date() < SubtitleAudioPriority.until { return 1 }
        let mbps = RemoteAdaptive.shared.abrSnapshot.mbps
        switch mbps {
        case ..<0.1: return 3          // reserve conn for subtitle audio
        case ..<1.5: return 3
        case ..<4: return 3
        case ..<12: return 2
        default: return 1
        }
    }
    /// Prefetch window ahead of the anchor segment.
    private var windowSegs: Int { laneCount * 3 }  // 4s segs; smaller window = less queueing vs 32kbps subtitle audio

    // MARK: Session setup (called from pictureURL)

    /// Register a new picture session and return the loopback
    /// playlist URL for VLC, or nil to fall back to direct.
    func prepare(remotePlaylist: URL, segBase: URLComponents,
                 cacheKey: String, startSec: Double) -> URL? {
        // Build 95: same force-ready path as origproxy.
        // Build 94 first HLS switch raced listener startup,
        // prepare returned nil and pictureURL silently used
        // the direct playlist (vlc ERROR index.m3u8).
        if port == 0 {
            queue.sync { startListener() }
            let waited = readySemaphore.wait(
                timeout: .now() + 1.5)
            AppLog.write("hlsproxy",
                "prepare wait ready=\(waited == .success) port=\(port)")
        }
        var result: URL?
        queue.sync {
            guard port != 0 else {
                AppLog.write("hlsproxy",
                    "prepare FAILED port=0")
                return
            }
            sessionID += 1
            let sid = sessionID
            for (_, t) in inFlight { t.cancel() }
            inFlight.removeAll()
            let pending = waiters.values.flatMap { $0 }
            waiters.removeAll()
            pending.forEach { $0(nil) }
            self.remotePlaylist = remotePlaylist
            self.segBase = segBase
            playlistText = nil
            segCount = 0
            hits = 0; misses = 0
            anchorIdx = max(0, Int(startSec / 4))
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("hls-prefetch")
                .appendingPathComponent(cacheKey)
            try? FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            cacheDir = dir
            result = URL(string:
                "http://127.0.0.1:\(port)/index.m3u8?s=\(sid)")
            AppLog.write("hlsproxy",
                "session \(sid) lanes=\(laneCount) anchor=\(anchorIdx)")
        }
        // Cookies live in the web store; fetch async, segment
        // requests wait briefly for them via cookieReady.
        Task { [weak self] in
            let cookies = await WKWebsiteDataStore.default()
                .httpCookieStore.allCookies()
            let header = HTTPCookie.requestHeaderFields(
                with: cookies)["Cookie"]
            self?.queue.async { self?.cookieHeader = header }
        }
        return result
    }

    func stop() {
        queue.async {
            self.sessionID += 1
            for (_, t) in self.inFlight { t.cancel() }
            self.inFlight.removeAll()
            let pending = self.waiters.values.flatMap { $0 }
            self.waiters.removeAll()
            pending.forEach { $0(nil) }
            self.remotePlaylist = nil
            self.playlistText = nil
        }
    }

    // MARK: HTTP handling (VLC side)

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        var data = Data()
        func recv() {
            c.receive(minimumIncompleteLength: 1,
                      maximumLength: 65536) { [weak self] d, _, done, _ in
                guard let self else { c.cancel(); return }
                if let d { data += d }
                let text = String(decoding: data, as: UTF8.self)
                guard text.contains("\r\n\r\n") || done else {
                    recv(); return
                }
                let line = text.split(separator: "\r\n")
                    .first.map(String.init) ?? ""
                let parts = line.split(separator: " ")
                let path = parts.count > 1 ? String(parts[1]) : "/"
                self.route(path: path, conn: c)
            }
        }
        recv()
    }

    private func respond(_ c: NWConnection, status: Int,
                         type: String, body: Data) {
        let head = "HTTP/1.1 \(status) OK\r\n"
            + "Content-Type: \(type)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out += body
        c.send(content: out,
               completion: .contentProcessed { _ in c.cancel() })
    }

    private func route(path: String, conn: NWConnection) {
        // Already on queue (connection started on queue).
        if path.hasPrefix("/index.m3u8") {
            servePlaylist(conn)
        } else if path.hasPrefix("/seg") {
            let n = queryInt(path, "n") ?? -1
            serveSegment(n, conn)
        } else {
            respond(conn, status: 404, type: "text/plain",
                    body: Data())
        }
    }

    private func queryInt(_ path: String, _ key: String) -> Int? {
        guard let q = path.split(separator: "?").last else {
            return nil
        }
        for pair in q.split(separator: "&") {
            let kv = pair.split(separator: "=")
            if kv.count == 2, kv[0] == key {
                return Int(kv[1])
            }
        }
        return nil
    }

    // MARK: Playlist

    private func servePlaylist(_ conn: NWConnection) {
        if let text = playlistText {
            respond(conn, status: 200,
                    type: "application/vnd.apple.mpegurl",
                    body: Data(text.utf8))
            return
        }
        guard let remote = remotePlaylist else {
            respond(conn, status: 503, type: "text/plain",
                    body: Data())
            return
        }
        let sid = sessionID
        fetch(remote, prefetch: false) { [weak self] data in
            guard let self else { return }
            self.queue.async {
                guard sid == self.sessionID, let data,
                      let raw = String(data: data,
                                       encoding: .utf8)
                else {
                    self.respond(conn, status: 503,
                                 type: "text/plain", body: Data())
                    return
                }
                // Rewrite segment lines to loopback /seg?n=IDX
                // (server lines end with &n=IDX).
                var count = 0
                let lines = raw.split(separator: "\n").map {
                    line -> String in
                    let s = String(line)
                    if s.hasPrefix("seg?"),
                       let r = s.range(of: "&n="),
                       let idx = Int(s[r.upperBound...]) {
                        count = max(count, idx + 1)
                        return "seg?n=\(idx)"
                    }
                    return s
                }
                self.segCount = count
                self.playlistText = lines.joined(separator: "\n")
                    + "\n"
                AppLog.write("hlsproxy",
                    "playlist segs=\(count) lanes=\(self.laneCount)")
                self.respond(conn, status: 200,
                    type: "application/vnd.apple.mpegurl",
                    body: Data(self.playlistText!.utf8))
                self.schedulePrefetch()
            }
        }
    }

    // MARK: Segments

    private func segFile(_ idx: Int) -> URL? {
        cacheDir?.appendingPathComponent(
            String(format: "seg%05d.ts", idx))
    }

    private func cached(_ idx: Int) -> Data? {
        guard let f = segFile(idx),
              let d = try? Data(contentsOf: f), !d.isEmpty
        else { return nil }
        return d
    }

    private func serveSegment(_ idx: Int, _ conn: NWConnection) {
        guard idx >= 0 else {
            respond(conn, status: 416, type: "text/plain",
                    body: Data())
            return
        }
        // Anchor moved (seek or normal advance): re-window.
        let jumped = abs(idx - anchorIdx) > 2
        anchorIdx = idx
        if jumped { cancelStale(around: idx) }
        if let d = cached(idx) {
            hits += 1
            respond(conn, status: 200, type: "video/mp2t",
                    body: d)
            schedulePrefetch()
            return
        }
        misses += 1
        // Join an in-flight prefetch or start a priority fetch.
        waiters[idx, default: []].append { [weak self] data in
            guard let self else { return }
            if let data {
                self.respond(conn, status: 200,
                             type: "video/mp2t", body: data)
            } else {
                self.respond(conn, status: 503,
                             type: "text/plain", body: Data())
            }
        }
        if inFlight[idx] == nil {
            startFetch(idx, prefetch: false)
        }
        schedulePrefetch()
    }

    private func cancelStale(around idx: Int) {
        for (i, t) in inFlight where i < idx - 1
            || i > idx + windowSegs {
            t.cancel()
            inFlight.removeValue(forKey: i)
        }
    }

    /// Fill lanes with the next uncached segments in window.
    private func schedulePrefetch() {
        guard segCount > 0 else { return }
        var lanes = laneCount
        // Reserve headroom: VLC's own segment fetch counts.
        var i = anchorIdx + 1
        let end = min(segCount, anchorIdx + 1 + windowSegs)
        while i < end {
            if inFlight.count >= lanes { break }
            if cached(i) == nil, inFlight[i] == nil {
                startFetch(i, prefetch: true)
            }
            i += 1
        }
        lanes = laneCount  // (log below uses fresh value)
        if (hits + misses) % 20 == 0, hits + misses > 0 {
            AppLog.write("hlsproxy",
                "cache hit=\(hits) miss=\(misses) lanes=\(lanes) inFlight=\(inFlight.count)")
        }
    }

    private func startFetch(_ idx: Int, prefetch: Bool) {
        guard var comp = segBase else { return }
        let sid = sessionID
        let base = comp.percentEncodedQuery ?? ""
        comp.percentEncodedQuery = base
            + "&n=\(idx)" + (prefetch ? "&pf=1" : "")
        guard let url = comp.url else { return }
        let task = fetch(url, prefetch: prefetch) {
            [weak self] data in
            guard let self else { return }
            self.queue.async {
                self.inFlight.removeValue(forKey: idx)
                guard sid == self.sessionID else { return }
                if let data, !data.isEmpty,
                   let f = self.segFile(idx) {
                    try? data.write(to: f, options: .atomic)
                }
                let ws = self.waiters.removeValue(forKey: idx)
                    ?? []
                ws.forEach { $0(data) }
                self.schedulePrefetch()
            }
        }
        if let task { inFlight[idx] = task }
    }

    /// One remote GET with cookies. Prefetch 503s (server
    /// generator busy elsewhere) retry once after 2s; the
    /// scheduler will also re-offer the segment.
    @discardableResult
    private func fetch(_ url: URL, prefetch: Bool,
                       retry: Bool = true,
                       done: @escaping (Data?) -> Void)
        -> URLSessionDataTask? {
        // Cookie fetch from the web store is async; the
        // first playlist/segment request can beat it and
        // 401. Wait briefly once instead of failing VLC.
        if cookieHeader == nil, retry {
            queue.asyncAfter(deadline: .now() + 0.4) {
                [weak self] in
                _ = self?.fetch(url, prefetch: prefetch,
                                retry: false, done: done)
            }
            // Placeholder so inFlight bookkeeping holds.
            return urlSession.dataTask(with: url)
        }
        var req = URLRequest(url: url)
        if let cookieHeader {
            req.setValue(cookieHeader,
                         forHTTPHeaderField: "Cookie")
        }
        let task = urlSession.dataTask(with: req) {
            [weak self] data, resp, err in
            let code = (resp as? HTTPURLResponse)?
                .statusCode ?? 0
            if code == 200, let data, !data.isEmpty {
                done(data)
            } else if (code == 401 || code == 503), retry {
                // Playlist and priority segment too, not only
                // prefetch: cookie readiness / generator busy
                // must not surface as a dead index.m3u8.
                AppLog.write("hlsproxy",
                    "fetch status=\(code) retry=1 prefetch=\(prefetch) path=\(url.path)")
                if code == 401 {
                    Task { [weak self] in
                        let cookies = await WKWebsiteDataStore
                            .default().httpCookieStore
                            .allCookies()
                        let header = HTTPCookie
                            .requestHeaderFields(
                                with: cookies)["Cookie"]
                        self?.queue.async {
                            self?.cookieHeader = header
                        }
                    }
                }
                DispatchQueue.global().asyncAfter(
                    deadline: .now() + (code == 503 ? 2 : 0.5)) {
                    _ = self?.fetch(url, prefetch: prefetch,
                                    retry: false, done: done)
                }
            } else {
                AppLog.write("hlsproxy",
                    "fetch FAILED status=\(code) prefetch=\(prefetch) path=\(url.path) err=\(err?.localizedDescription ?? "-")")
                done(nil)
            }
        }
        task.resume()
        return task
    }
}

// MARK: - Original-tier parallel Range prefetch
// Scott 2026-12-26: nettest showed 11.5Mbps at 455ms yet
// 原画 still stalled -- the speed test aggregates parallel
// connections while VLC pulls the original file over ONE
// connection, and at cross-border latency a single TCP
// stream is window/RTT capped far below the aggregate.
// Same cure as HLS prefetch, applied to the original file:
// VLC points at this loopback proxy, which answers Range
// requests from a chunk cache (2MB chunks) and prefetches
// ahead over up to 4 parallel Range connections (more
// lanes the higher the latency; LAN-fast links drop to 1).
// Seek = VLC issues a far Range request; stale prefetches
// outside the new window are cancelled and the anchor
// resets. Cache is capped (192MB, evict behind anchor /
// oldest first). Subtitle server-audio (/api/audio) is
// untouched. Any proxy failure at prepare time falls back
// to the direct server URL.
/// Shared subtitle-audio priority window: set on seek/load
/// audio restart; both prefetch proxies cap lanes while active.
enum SubtitleAudioPriority {
    private static let lock = NSLock()
    private static var _until = Date.distantPast
    static var until: Date { lock.lock(); defer { lock.unlock() }; return _until }
    static func note(seconds: Double = 4) {
        lock.lock(); _until = max(_until, Date().addingTimeInterval(seconds)); lock.unlock()
        AppLog.write("subtitle", "audio priority window \(String(format: "%.0f", seconds))s prefetch lanes capped")
    }
}

final class OriginalRangeProxy {
    static let shared = OriginalRangeProxy()

    private let queue = DispatchQueue(label: "yuanku.origproxy")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    private var sessionID = 0
    private var remote: URL?
    private var cacheDir: URL?
    private var cookieHeader: String?
    private var fileSize: Int64 = 0      // 0 = unknown yet
    private var contentType = "application/octet-stream"
    private var anchorChunk = 0
    private var inFlight: [Int: URLSessionDataTask] = [:]
    private var waiters: [Int: [(Data?) -> Void]] = [:]
    private var sizeWaiters: [() -> Void] = []
    private var hits = 0
    private var misses = 0
    private var fetchedBytes: Int64 = 0
    private var fetchStartedAt: Date? = nil
    private var probing = false
    private var cookieWaited = false
    private let readySemaphore = DispatchSemaphore(value: 0)
    private var listenerReady = false

    // Build 102: 512KB sub-chunks (was 2MB). A dataTask
    // delivers nothing until the whole chunk lands, so on
    // the ~1.5Mbps chain the first original byte waited
    // ~10s for a full 2MB chunk. 512KB blocks stream
    // progressively to VLC; window scaled to keep the
    // same prefetch span.
    private let chunkSize: Int64 = 512 * 1024
    private let cacheCapBytes: Int64 = 192 * 1024 * 1024

    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 60
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private init() { startListener() }

    static func warmUp() { _ = shared }
    private func startListener() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint =
            .hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else {
            AppLog.write("origproxy", "listener create failed")
            return
        }
        listener = l
        l.newConnectionHandler = { [weak self] c in
            self?.handle(c)
        }
        l.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            if case .ready = s, let p = l.port {
                self.queue.async {
                    self.port = p.rawValue
                    if !self.listenerReady {
                        self.listenerReady = true
                        self.readySemaphore.signal()
                    }
                    AppLog.write("origproxy",
                        "listening 127.0.0.1:\(p.rawValue)")
                }
            } else if case .failed(let err) = s {
                AppLog.write("origproxy", "listener failed \(err)")
                self.queue.async {
                    self.listener = nil; self.port = 0
                    self.listenerReady = false
                    self.readySemaphore.signal()
                }
            }
        }
        l.start(queue: queue)
    }

    /// 4 lanes on high-latency links (the whole point),
    /// fewer when the link is fast AND low-latency (LAN).
    private var laneCount: Int {
        // Subtitle-audio priority window (seek/load): cap
        // prefetch lanes so 32kbps server-audio is not queued
        // behind HLS segments on the same host (build 89 log:
        // recovery 9.736s while 3 lanes saturated 1.7Mbps).
        let lat = max(RemoteAdaptive.shared.latencySnapshot,
                      UserDefaults.standard.double(
                        forKey: "netTestLatencyMs"))
        // Build 115: 491ms link, lanes=2 in audio-priority
        // window starved original first frame. High
        // latency keeps 3 lanes even in priority window,
        // 6 lanes normally (httpMaximumConnectionsPerHost).
        if Date() < SubtitleAudioPriority.until {
            return lat >= 300 ? 3 : 2
        }
        let mbps = RemoteAdaptive.shared.abrSnapshot.mbps
        if lat > 0, lat < 50, mbps >= 25 { return 1 }
        if lat > 0, lat < 120, mbps >= 12 { return 2 }
        if lat >= 300 { return 6 }
        if lat >= 200 { return 4 }
        return 4
    }
    private var windowChunks: Int { laneCount * 12 } // 512KB chunks, ~same span as build94

    /// Register (or reuse) the original-file session and
    /// return the loopback URL for VLC, nil = direct URL.
    /// Idempotent for the same remote file so quality
    /// reloads / seek recovery keep the warm cache.
    func prepare(remote: URL, cacheKey: String) -> URL? {
        // Build 89: listener starts async in init; first
        // original prepare raced it, port was still 0 and
        // pictureURL silently fell back to direct single-
        // connection (origproxy 0 lines, stall/recovery
        // 9.736s). Force: restart if needed and wait
        // briefly for ready; never silent-direct.
        if port == 0 {
            queue.sync { startListener() }
            let waited = readySemaphore.wait(
                timeout: .now() + 1.5)
            AppLog.write("origproxy",
                "prepare wait ready=\(waited == .success) port=\(port)")
        }
        var result: URL?
        queue.sync {
            guard port != 0 else {
                AppLog.write("origproxy",
                    "prepare FAILED port=0 fallback-direct")
                return
            }
            let ext = remote.pathExtension.isEmpty
                ? "mp4" : remote.pathExtension
            if self.remote == remote, sessionID > 0 {
                result = URL(string:
                    "http://127.0.0.1:\(port)/original.\(ext)?s=\(sessionID)")
                return
            }
            sessionID += 1
            let sid = sessionID
            for (_, t) in inFlight { t.cancel() }
            inFlight.removeAll()
            let pending = waiters.values.flatMap { $0 }
            waiters.removeAll()
            pending.forEach { $0(nil) }
            self.remote = remote
            fileSize = 0
            probing = false
            cookieWaited = false
            anchorChunk = 0
            hits = 0; misses = 0
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("original-prefetch")
                .appendingPathComponent(cacheKey)
            try? FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            cacheDir = dir
            result = URL(string:
                "http://127.0.0.1:\(port)/original.\(ext)?s=\(sid)")
            AppLog.write("origproxy",
                "session \(sid) lanes=\(laneCount) chunkKB=512 capMB=192 cookieKnown=\(cookieHeader != nil) sizeKnown=\(fileSize > 0)")
        }
        Task { [weak self] in
            let cookies = await WKWebsiteDataStore.default()
                .httpCookieStore.allCookies()
            let header = HTTPCookie.requestHeaderFields(
                with: cookies)["Cookie"]
            self?.queue.async {
                guard let self else { return }
                self.cookieHeader = header
                self.probeSize()
                if self.fileSize > 0 {
                    self.flushSizeWaiters()
                }
                // Build 102 first-block priority: fetch the
                // anchor chunk as soon as cookies land,
                // before VLC's first Range request arrives.
                if self.cached(self.anchorChunk) == nil,
                   self.inFlight[self.anchorChunk] == nil {
                    AppLog.write("origproxy",
                        "prepare first-chunk priority chunk=\(self.anchorChunk) cookieKnown=\(header != nil) size=\(self.fileSize)")
                    self.startFetch(self.anchorChunk,
                                    prefetch: false)
                }
                self.schedulePrefetch()
            }
        }
        return result
    }

    func stop() {
        queue.async {
            self.sessionID += 1
            for (_, t) in self.inFlight { t.cancel() }
            self.inFlight.removeAll()
            let pending = self.waiters.values.flatMap { $0 }
            self.waiters.removeAll()
            pending.forEach { $0(nil) }
            self.remote = nil
            self.fileSize = 0
        }
    }

    // MARK: Size probe (HEAD, Range 0-0 fallback)

    private func probeSize() {
        guard fileSize == 0, !probing, let remote else { return }
        probing = true
        let sid = sessionID
        var req = URLRequest(url: remote)
        req.httpMethod = "HEAD"
        if let cookieHeader {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        urlSession.dataTask(with: req) { [weak self] _, resp, _ in
            guard let self else { return }
            self.queue.async {
                guard sid == self.sessionID else { return }
                self.probing = false
                if let http = resp as? HTTPURLResponse,
                   http.statusCode == 200,
                   http.expectedContentLength > 0 {
                    self.fileSize = http.expectedContentLength
                    if let type = http.value(
                        forHTTPHeaderField: "Content-Type") {
                        self.contentType = type
                    }
                    AppLog.write("origproxy",
                        "size=\(self.fileSize) type=\(self.contentType)")
                    self.flushSizeWaiters()
                    self.schedulePrefetch()
                }
                // else: first chunk fetch parses Content-Range
            }
        }.resume()
    }

    private func flushSizeWaiters() {
        let ws = sizeWaiters
        sizeWaiters.removeAll()
        ws.forEach { $0() }
    }

    private func whenSizeKnown(_ done: @escaping () -> Void) {
        // Also wait briefly for login cookies, or the first
        // chunk fetch 401s and VLC sees a dead stream.
        if fileSize > 0, cookieHeader != nil || cookieWaited {
            done(); return
        }
        sizeWaiters.append(done)
        probeSize()
        // Never hang VLC: after 6s serve with what we have
        // (chunk fetch will have taught us the size).
        let sid = sessionID
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, sid == self.sessionID else { return }
            self.cookieWaited = true
            self.flushSizeWaiters()
        }
    }

    // MARK: HTTP handling (VLC side)

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        var data = Data()
        func recv() {
            c.receive(minimumIncompleteLength: 1,
                      maximumLength: 65536) { [weak self] d, _, done, _ in
                guard let self else { c.cancel(); return }
                if let d { data += d }
                let text = String(decoding: data, as: UTF8.self)
                guard text.contains("\r\n\r\n") || done else {
                    recv(); return
                }
                let lines = text.split(separator: "\r\n")
                    .map(String.init)
                let first = lines.first ?? ""
                let parts = first.split(separator: " ")
                let method = parts.first.map(String.init) ?? "GET"
                var rangeHeader: String?
                for line in lines.dropFirst() {
                    if line.lowercased().hasPrefix("range:") {
                        rangeHeader = String(
                            line.dropFirst(6))
                            .trimmingCharacters(in: .whitespaces)
                    }
                }
                self.serve(method: method,
                           rangeHeader: rangeHeader, conn: c)
            }
        }
        recv()
    }

    private func serve(method: String, rangeHeader: String?,
                       conn: NWConnection) {
        whenSizeKnown { [weak self] in
            guard let self else { conn.cancel(); return }
            let size = self.fileSize
            var start: Int64 = 0
            var end: Int64 = size > 0 ? size - 1 : -1
            var partial = false
            if let r = rangeHeader,
               r.lowercased().hasPrefix("bytes=") {
                let spec = r.dropFirst(6)
                    .split(separator: ",").first ?? ""
                let kv = spec.split(separator: "-",
                                    omittingEmptySubsequences: false)
                if kv.count == 2 {
                    if let s = Int64(kv[0]) {
                        start = s
                        end = Int64(kv[1]) ?? end
                    } else if let suffix = Int64(kv[1]),
                              size > 0 {
                        start = max(0, size - suffix)
                        end = size - 1
                    }
                    partial = true
                }
            }
            if size > 0 {
                end = min(end, size - 1)
                if start > end || start >= size {
                    let head = "HTTP/1.1 416 Range Not Satisfiable\r\n"
                        + "Content-Range: bytes */\(size)\r\n"
                        + "Content-Length: 0\r\n"
                        + "Connection: close\r\n\r\n"
                    conn.send(content: Data(head.utf8),
                        completion: .contentProcessed { _ in
                            conn.cancel() })
                    return
                }
            }
            // Seek detection: far from anchor = new window.
            let chunk = Int(start / self.chunkSize)
            if abs(chunk - self.anchorChunk) > 2 {
                AppLog.write("origproxy",
                    "seek anchor chunk \(self.anchorChunk)->\(chunk) byte=\(start)")
                self.cancelStale(around: chunk)
            }
            self.anchorChunk = chunk
            let length = end >= start ? end - start + 1 : 0
            var head = partial
                ? "HTTP/1.1 206 Partial Content\r\n"
                : "HTTP/1.1 200 OK\r\n"
            head += "Content-Type: \(self.contentType)\r\n"
            head += "Accept-Ranges: bytes\r\n"
            if partial, size > 0 {
                head += "Content-Range: bytes \(start)-\(end)/\(size)\r\n"
            }
            if length > 0 {
                head += "Content-Length: \(length)\r\n"
            }
            head += "Cache-Control: no-store\r\n"
            head += "Connection: close\r\n\r\n"
            if method == "HEAD" || length == 0 {
                conn.send(content: Data(head.utf8),
                    completion: .contentProcessed { _ in
                        conn.cancel() })
                self.schedulePrefetch()
                return
            }
            let sid = self.sessionID
            AppLog.write("origproxy",
                "serve sid=\(sid) method=\(method) range=\(start)-\(end) size=\(size) partial=\(partial) anchorChunk=\(chunk)")
            conn.send(content: Data(head.utf8),
                completion: .contentProcessed { [weak self] err in
                    guard let self, err == nil else {
                        conn.cancel(); return
                    }
                    self.queue.async {
                        self.stream(conn: conn, sid: sid,
                                    pos: start, end: end)
                    }
                })
            self.schedulePrefetch()
        }
    }

    /// Stream [pos, end] chunk by chunk; each chunk comes
    /// from cache or a priority fetch joining prefetch.
    private func stream(conn: NWConnection, sid: Int,
                        pos: Int64, end: Int64) {
        guard sid == sessionID else { conn.cancel(); return }
        if pos > end { conn.cancel(); return }
        let chunk = Int(pos / chunkSize)
        anchorChunk = max(anchorChunk, chunk)
        chunkData(chunk) { [weak self] data in
            guard let self else { conn.cancel(); return }
            self.queue.async {
                guard sid == self.sessionID, let data else {
                    conn.cancel(); return
                }
                let chunkStart = Int64(chunk) * self.chunkSize
                let from = Int(pos - chunkStart)
                let to = min(data.count - 1,
                             Int(end - chunkStart))
                guard from <= to, from < data.count else {
                    conn.cancel(); return
                }
                let slice = data.subdata(in: from..<(to + 1))
                let next = chunkStart + Int64(to) + 1
                conn.send(content: slice,
                    completion: .contentProcessed { [weak self] err in
                        guard let self, err == nil else {
                            conn.cancel(); return
                        }
                        self.queue.async {
                            self.stream(conn: conn, sid: sid,
                                        pos: next, end: end)
                        }
                    })
                self.schedulePrefetch()
            }
        }
    }

    // MARK: Chunk cache + parallel prefetch

    private func chunkFile(_ idx: Int) -> URL? {
        cacheDir?.appendingPathComponent(
            String(format: "chunk%06d.bin", idx))
    }

    private func cached(_ idx: Int) -> Data? {
        guard let f = chunkFile(idx),
              let d = try? Data(contentsOf: f), !d.isEmpty
        else { return nil }
        // A short chunk is only valid as the file tail.
        if Int64(d.count) < chunkSize, fileSize > 0,
           Int64(idx + 1) * chunkSize < fileSize {
            return nil
        }
        return d
    }

    private func chunkData(_ idx: Int,
                           done: @escaping (Data?) -> Void) {
        if let d = cached(idx) {
            hits += 1
            done(d)
            return
        }
        misses += 1
        waiters[idx, default: []].append(done)
        if inFlight[idx] == nil {
            startFetch(idx, prefetch: false)
        }
    }

    private func cancelStale(around idx: Int) {
        for (i, t) in inFlight
        where i < idx - 1 || i > idx + windowChunks {
            t.cancel()
            inFlight.removeValue(forKey: i)
        }
    }

    private func schedulePrefetch() {
        guard fileSize > 0 else { return }
        // Build 115: stale far prefetches (chunks 183-187
        // retrying for minutes) occupied lanes. Cancel
        // anything outside the current window every pass.
        cancelStale(around: anchorChunk)
        let totalChunks = Int((fileSize + chunkSize - 1)
                              / chunkSize)
        var i = anchorChunk + 1
        let end = min(totalChunks, anchorChunk + 1 + windowChunks)
        while i < end {
            if inFlight.count >= laneCount { break }
            if cached(i) == nil, inFlight[i] == nil {
                startFetch(i, prefetch: true)
            }
            i += 1
        }
        if (hits + misses) % 20 == 0, hits + misses > 0 {
            let fetchSec = fetchStartedAt.map {
                max(Date().timeIntervalSince($0), 0.1)
            } ?? 0.1
            let mbps = Double(fetchedBytes) * 8
                / fetchSec / 1_000_000
            AppLog.write("origproxy",
                "cache hit=\(hits) miss=\(misses) lanes=\(laneCount) inFlight=\(inFlight.count) anchor=\(anchorChunk) fetchedMB=\(String(format: "%.1f", Double(fetchedBytes) / 1_048_576)) throughputMbps=\(String(format: "%.2f", mbps)) latencyMs=\(Int(RemoteAdaptive.shared.latencySnapshot))")
        }
    }

    private func startFetch(_ idx: Int, prefetch: Bool,
                            attempt: Int = 0) {
        guard let remote else { return }
        let sid = sessionID
        let start = Int64(idx) * chunkSize
        var end = start + chunkSize - 1
        if fileSize > 0 { end = min(end, fileSize - 1) }
        guard end >= start else { return }
        var req = URLRequest(url: remote)
        req.setValue("bytes=\(start)-\(end)",
                     forHTTPHeaderField: "Range")
        if let cookieHeader {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let task = urlSession.dataTask(with: req) {
            [weak self] data, resp, _ in
            guard let self else { return }
            self.queue.async {
                self.inFlight.removeValue(forKey: idx)
                guard sid == self.sessionID else { return }
                var ok: Data?
                if let http = resp as? HTTPURLResponse,
                   let data, !data.isEmpty {
                    if http.statusCode == 206 {
                        ok = data
                        // Learn size/type from Content-Range.
                        if self.fileSize == 0,
                           let cr = http.value(
                               forHTTPHeaderField: "Content-Range"),
                           let total = cr.split(separator: "/")
                               .last.flatMap({ Int64($0) }) {
                            self.fileSize = total
                            self.flushSizeWaiters()
                        }
                        if let type = http.value(
                            forHTTPHeaderField: "Content-Type") {
                            self.contentType = type
                        }
                    } else if http.statusCode == 200,
                              start == 0 {
                        // Server ignored Range: only the
                        // first chunk slice is usable.
                        ok = data.prefix(Int(self.chunkSize))
                        if self.fileSize == 0 {
                            self.fileSize =
                                Int64(data.count)
                            self.flushSizeWaiters()
                        }
                    }
                }
                if let ok { self.fetchedBytes += Int64(ok.count) }
                if let ok, let f = self.chunkFile(idx) {
                    try? ok.write(to: f, options: .atomic)
                    self.enforceCacheCap()
                }
                // Build 102: one retry on fetch failure
                // before failing waiters (transient chain
                // resets killed the original stream).
                // Build 115: far stale prefetch failures do
                // not retry (they clog lanes); priority /
                // near-anchor chunks still retry once.
                let nearAnchor = idx >= self.anchorChunk - 1
                    && idx <= self.anchorChunk + self.windowChunks
                if ok == nil, attempt == 0, nearAnchor,
                   sid == self.sessionID {
                    AppLog.write("origproxy",
                        "fetch failed chunk=\(idx) prefetch=\(prefetch); retry once")
                    self.queue.asyncAfter(
                        deadline: .now() + 0.3) { [weak self] in
                        guard let self,
                              sid == self.sessionID,
                              self.inFlight[idx] == nil
                        else { return }
                        self.startFetch(idx, prefetch: prefetch,
                                        attempt: 1)
                    }
                    return
                }
                if ok == nil {
                    AppLog.write("origproxy",
                        "fetch failed chunk=\(idx) attempt=\(attempt) giving up")
                }
                let ws = self.waiters.removeValue(forKey: idx)
                    ?? []
                ws.forEach { $0(ok) }
                self.schedulePrefetch()
            }
        }
        if fetchStartedAt == nil { fetchStartedAt = Date() }
        inFlight[idx] = task
        task.resume()
    }

    /// 192MB cap: evict chunks behind the anchor first,
    /// then oldest by modification time.
    private func enforceCacheCap() {
        guard let dir = cacheDir else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys:
                [.fileSizeKey, .contentModificationDateKey])
        else { return }
        var total: Int64 = 0
        var entries: [(url: URL, size: Int64, mtime: Date,
                       idx: Int)] = []
        for f in files {
            let vals = try? f.resourceValues(forKeys:
                [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            total += size
            let idx = Int(f.lastPathComponent
                .dropFirst(5).dropLast(4)) ?? 0
            entries.append((f, size,
                vals?.contentModificationDate ?? .distantPast,
                idx))
        }
        guard total > cacheCapBytes else { return }
        let sorted = entries.sorted { a, b in
            let aBehind = a.idx < anchorChunk - 4
            let bBehind = b.idx < anchorChunk - 4
            if aBehind != bBehind { return aBehind }
            return a.mtime < b.mtime
        }
        for e in sorted {
            if total <= cacheCapBytes { break }
            if inFlight[e.idx] != nil { continue }
            try? fm.removeItem(at: e.url)
            total -= e.size
        }
        AppLog.write("origproxy",
            "cache cap enforced totalMB=\(total / 1048576)")
    }
}
