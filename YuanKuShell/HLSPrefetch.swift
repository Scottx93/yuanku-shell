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

    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 35
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private init() { startListener() }

    // MARK: Listener

    private func startListener() {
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
                    AppLog.write("hlsproxy",
                        "listening 127.0.0.1:\(p.rawValue)")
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
        let mbps = RemoteAdaptive.shared.abrSnapshot.mbps
        switch mbps {
        case ..<0.1: return 4          // unmeasured: assume slow
        case ..<1.5: return 4
        case ..<4: return 3
        case ..<12: return 2
        default: return 1
        }
    }
    /// Prefetch window ahead of the anchor segment.
    private var windowSegs: Int { laneCount * 4 }  // 4s segs

    // MARK: Session setup (called from pictureURL)

    /// Register a new picture session and return the loopback
    /// playlist URL for VLC, or nil to fall back to direct.
    func prepare(remotePlaylist: URL, segBase: URLComponents,
                 cacheKey: String, startSec: Double) -> URL? {
        var result: URL?
        queue.sync {
            guard port != 0 else { return }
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
            [weak self] data, resp, _ in
            let code = (resp as? HTTPURLResponse)?
                .statusCode ?? 0
            if code == 200, let data, !data.isEmpty {
                done(data)
            } else if code == 503, prefetch, retry {
                DispatchQueue.global().asyncAfter(
                    deadline: .now() + 2) {
                    _ = self?.fetch(url, prefetch: prefetch,
                                    retry: false, done: done)
                }
            } else {
                done(nil)
            }
        }
        task.resume()
        return task
    }
}
