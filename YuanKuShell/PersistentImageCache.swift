import Foundation
import SwiftUI
import Combine
import CryptoKit
import Network
import WebKit

/// Persistent image cache (protocol 0.2, build 42;
/// build 43 wires it into the 资源库 web list, see
/// PersistentImageCacheSchemeHandler below).
///
/// Long-lived on-device cache for exactly two image kinds declared by
/// the server handshake (`GET /api/capabilities` ->
/// `cachePolicy.persistentImages`): cover thumbnails (w=480) and actor
/// photos (w=240), both server-sized JPEGs from `GET /api/thumb` with
/// ETag / 24h revalidation / sync-delete. Subtitles are NOT cached
/// here (separate subtitle store) and video segments are playback
/// temporary (PlayerCache, cleared on player exit) — neither is
/// touched by this engine.
///
/// Manifest sources (existing, documented interfaces only):
/// - covers: `GET /api/covers` -> `{covers: {<rel>: <cover url>}}`,
///   the keys are the rels that have a cover.
/// - actor photos: no dedicated list endpoint exists, so the list is
///   `actors[].photo` from the library `data.js`
///   (`/演员浏览器/data.js`, protocol 6.1) unioned with
///   `userdata.photoOverrides` values from `GET /api/userdata`.
///   Thumb requests only ever send `file=photos/<basename>`.
///
/// Layout: Application Support/PersistentImageCache/<serverHash>/
/// with one `<sha256(key)>.jpg` per image plus `index.json`
/// (key/etag/bytes/lastAccess/lastValidated/type + handshake meta).
/// serverHash = first 16 hex chars of SHA256("<host>:<port>"), so
/// different servers never share entries. Excluded from backup.
///
/// Settings UI contract (must stay stable):
///   PersistentImageCache.shared.usageText / .detailText
///   .refreshUsage() / .clearAll() / .start(serverURL:)
/// `start` is idempotent and silent on handshake failure (old server
/// without protocol 0.2, logged out, offline): it simply does not
/// prefetch and never surfaces an error to the user.
@MainActor
final class PersistentImageCache: ObservableObject {
    static let shared = PersistentImageCache()

    /// e.g. "约 60 MB" — real on-disk bytes across all servers.
    @Published var usageText: String = "0 KB"
    /// e.g. "封面 1264 · 头像 90" — cached counts across all servers.
    @Published var detailText: String = "封面 0 · 头像 0"

    private let engine = PersistentImageCacheEngine()
    private let pathMonitor = NWPathMonitor()
    private let pathState = PICLocked<Bool>(false)
    private var runningTask: Task<Void, Never>?
    private var runningBase: String?
    /// Server whose prefetch was paused because the path was
    /// expensive (cellular); retried when the path turns cheap.
    private var pendingBase: String?
    /// Monotonic token so a clearAll / server switch invalidates any
    /// in-flight run before it can write files back.
    private var runToken = 0
    /// Build 43 web-list ensure gate: at most 4 on-demand
    /// fetches at once, deduped by kind|key, so a list page
    /// full of cache misses cannot flood the server (the
    /// background prefetch is already fetching the same set;
    /// by the time a queued ensure runs the file usually
    /// exists and fetch() skips it as recently validated).
    private var ensureInFlight: [String: (token: UUID,
                                          task: Task<URL?, Never>)] = [:]
    private var ensureActive = 0
    private var ensureWaiters: [CheckedContinuation<Void, Never>] = []
    /// Hash of the most recently started server, for the synchronous
    /// cached-file lookups below (persisted so lookups work before
    /// the first `start` of a launch).
    private var currentServerHash: String? {
        didSet {
            if let currentServerHash {
                UserDefaults.standard.set(currentServerHash,
                                          forKey: "persistentImageCacheServerHash")
            }
        }
    }

    private init() {
        currentServerHash = UserDefaults.standard
            .string(forKey: "persistentImageCacheServerHash")
        let state = pathState
        pathMonitor.pathUpdateHandler = { [weak self, state] path in
            let cheap = path.status == .satisfied && !path.isExpensive
                && !path.usesInterfaceType(.cellular)
            state.value = cheap
            guard cheap else { return }
            Task { @MainActor in
                guard let self, let pending = self.pendingBase,
                      self.runningTask == nil else { return }
                self.pendingBase = nil
                self.start(serverURL: pending)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "yuanku.imagecache.path"))
        refreshUsage()
    }

    // MARK: - Settings UI contract

    /// Recompute usageText/detailText from real files on disk.
    func refreshUsage() {
        Task { [engine] in
            let usage = await engine.scanUsage()
            self.usageText = Self.formatUsage(usage.bytes)
            self.detailText = "封面 \(usage.covers) · 头像 \(usage.photos)"
        }
    }

    /// Delete every server's persistent image cache (files + index).
    /// Subtitles and the playback temporary cache are untouched.
    func clearAll() {
        runToken += 1
        let token = runToken
        runningTask?.cancel()
        runningTask = nil
        runningBase = nil
        pendingBase = nil
        usageText = Self.formatUsage(0)
        detailText = "封面 0 · 头像 0"
        Task { [engine] in
            await engine.clearAll(token: token)
            self.refreshUsage()
        }
    }

    /// Handshake + (when due and on a cheap path) background prefetch.
    /// Idempotent: repeat calls for the same server while a run is in
    /// flight, or within the server-declared revalidation window
    /// after a completed sync, do no network prefetch work.
    func start(serverURL: String) {
        guard let base = Self.normalizeBase(serverURL) else { return }
        if runningTask != nil {
            if runningBase == base { return }
            runningTask?.cancel()
        }
        runToken += 1
        let token = runToken
        runningBase = base
        if let hash = Self.serverHash(forBase: base) {
            currentServerHash = hash
        }
        runningTask = Task { [engine] in
            let cookies = await Self.cookieHeader(forBase: base)
            let status = await engine.run(
                base: base, token: token, cookieHeader: cookies,
                refreshCookies: { await Self.cookieHeader(forBase: base) },
                pathIsCheap: { [pathState] in pathState.value })
            guard token == self.runToken else { return }
            self.runningTask = nil
            self.runningBase = nil
            // Only a cellular pause is retried automatically, when
            // the path monitor reports a cheap path again. Low-space
            // and auth pauses wait for the next explicit start.
            self.pendingBase = (status == .pausedExpensive) ? base : nil
            self.refreshUsage()
        }
    }

    // MARK: - On-demand lookup (for list UI / future wiring)

    /// Local file for a cover thumbnail if already cached, else nil.
    /// Synchronous and index-free (deterministic file name); touches
    /// lastAccess (throttled) so LRU reflects real use.
    func cachedCoverURL(rel: String) -> URL? {
        cachedFileURL(key: "cover|" + rel)
    }

    /// Local file for an actor photo (`photos/<name>.jpg`, query
    /// suffix tolerated) if already cached, else nil.
    func cachedPhotoURL(file: String) -> URL? {
        guard let normalized = Self.normalizePhotoFile(file) else { return nil }
        return cachedFileURL(key: "photo|" + normalized)
    }

    /// Fetch one cover into the cache now (e.g. a cover added since
    /// the last full sync), returning its local file. Returns the
    /// already-cached file without network when it was validated
    /// inside the revalidation window. Nil when `start` has not
    /// completed a handshake yet or the fetch fails / 404s.
    func ensureCoverCached(rel: String) async -> URL? {
        await engine.ensureCached(type: "cover", key: "cover|" + rel, rel: rel)
    }

    func ensurePhotoCached(file: String) async -> URL? {
        guard let normalized = Self.normalizePhotoFile(file) else { return nil }
        return await engine.ensureCached(
            type: "photo", key: "photo|" + normalized,
            rel: Self.photoFileForRequest(normalized))
    }

    private func cachedFileURL(key: String) -> URL? {
        guard let hash = currentServerHash,
              let url = Self.cachedFileURL(key: key, serverHash: hash)
        else { return nil }
        Task { [engine] in await engine.touch(key: key, serverHash: hash) }
        return url
    }

    /// Build 43: synchronous, nonisolated cache-file lookup for
    /// the yuanku-cache:// scheme handler, whose callbacks are
    /// not on this actor. Reads the persisted server hash
    /// (written by `start` via currentServerHash's didSet);
    /// the key is only ever hashed into a file name, so a
    /// hostile rel/file cannot escape the cache directory.
    nonisolated static func cachedFileURL(key: String,
                                          serverHash hash: String) -> URL? {
        let url = PersistentImageCacheEngine.rootDirectory()
            .appendingPathComponent(hash, isDirectory: true)
            .appendingPathComponent(PersistentImageCacheEngine.fileName(forKey: key))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    nonisolated static func cachedCoverFileURL(rel: String) -> URL? {
        guard let hash = UserDefaults.standard
            .string(forKey: "persistentImageCacheServerHash") else { return nil }
        return cachedFileURL(key: "cover|" + rel, serverHash: hash)
    }

    nonisolated static func cachedPhotoFileURL(file: String) -> URL? {
        guard let hash = UserDefaults.standard
            .string(forKey: "persistentImageCacheServerHash"),
              let normalized = normalizePhotoFile(file) else { return nil }
        return cachedFileURL(key: "photo|" + normalized, serverHash: hash)
    }

    /// Build 43: on-demand ensure for one web-list image the
    /// page just showed and the cache missed. Deduped and
    /// concurrency-capped (see ensureInFlight); nil when the
    /// handshake has not run yet, the fetch fails, or the
    /// server has no such image (404) -- the page simply
    /// keeps its original URL in every nil case.
    func ensureForWeb(kind: String, key: String) async -> URL? {
        let id = kind + "|" + key
        if let existing = ensureInFlight[id] {
            return await existing.task.value
        }
        let token = UUID()
        let task = Task<URL?, Never> { [weak self] in
            guard let self else { return nil }
            await self.acquireEnsureSlot()
            let url = kind == "cover"
                ? await self.ensureCoverCached(rel: key)
                : await self.ensurePhotoCached(file: key)
            self.releaseEnsureSlot()
            return url
        }
        ensureInFlight[id] = (token, task)
        let url = await task.value
        if ensureInFlight[id]?.token == token {
            ensureInFlight.removeValue(forKey: id)
        }
        return url
    }

    private func acquireEnsureSlot() async {
        if ensureActive < 4 {
            ensureActive += 1
            return
        }
        await withCheckedContinuation { ensureWaiters.append($0) }
    }

    private func releaseEnsureSlot() {
        // Hand the slot straight to the next waiter (the
        // active count is unchanged); only shrink when idle.
        if ensureWaiters.isEmpty {
            ensureActive = max(0, ensureActive - 1)
        } else {
            ensureWaiters.removeFirst().resume()
        }
    }

    // MARK: - Helpers

    nonisolated private static func formatUsage(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 KB" }
        let text = ByteCountFormatter.string(fromByteCount: bytes,
                                             countStyle: .file)
        return "约 \(text)"
    }

    /// "192.168.1.10:8765" / "http://host:8765/" -> "http://host:8765"
    /// (a path prefix, if the user configured one, is kept).
    nonisolated static func normalizeBase(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lowered = text.lowercased()
        if !lowered.hasPrefix("http://") && !lowered.hasPrefix("https://") {
            text = "http://" + text
        }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.host != nil else { return nil }
        return text
    }

    /// SHA256("<host>:<port>") first 16 hex chars; default port by
    /// scheme when the base URL omits it.
    nonisolated static func serverHash(forBase base: String) -> String? {
        guard let url = URL(string: base), let host = url.host else { return nil }
        let port = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
        let hex = PersistentImageCacheEngine
            .sha256Hex("\(host.lowercased()):\(port)")
        return String(hex.prefix(16))
    }

    /// "photos/x.jpg?t=123" / "x.jpg" -> "photos/x.jpg";
    /// build 49: a version (?v=/?t= or trailing #<version>
    /// from the web-list JS) stays in the normalized key as
    /// "photos/x.jpg#<version>", so a same-name actor-photo
    /// replace misses the old cache entry immediately
    /// instead of showing stale inside the 24h window.
    /// Rejects data: URLs and non-image extensions.
    nonisolated static func normalizePhotoFile(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.lowercased().hasPrefix("data:") else { return nil }
        var version = ""
        if let hash = text.firstIndex(of: "#") {
            version = String(text[text.index(after: hash)...])
            text = String(text[..<hash])
        }
        if let query = text.firstIndex(of: "?") {
            let qs = String(text[text.index(after: query)...])
            text = String(text[..<query])
            if version.isEmpty {
                for pair in qs.split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    if kv.count == 2, kv[0] == "v" || kv[0] == "t" {
                        version = String(kv[1])
                    }
                }
            }
        }
        let name = (text as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        guard ["jpg", "jpeg", "png", "webp"].contains(ext), !name.isEmpty else {
            return nil
        }
        let cleanVersion = version.filter {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
        }
        return "photos/" + name
            + (cleanVersion.isEmpty ? "" : "#" + cleanVersion)
    }
    /// Strip the #<version> key suffix for the thumb request.
    nonisolated static func photoFileForRequest(_ normalized: String) -> String {
        normalized.split(separator: "#", maxSplits: 1).first
            .map(String.init) ?? normalized
    }

    /// Login cookie header for the server. The WKWebView session
    /// cookie may live only in WKWebsiteDataStore (not
    /// HTTPCookieStorage.shared), so merge both, web-store winning —
    /// same approach as playback / pregen audio extraction.
    private static func cookieHeader(forBase base: String) async -> String? {
        guard let url = URL(string: base), let host = url.host else { return nil }
        var byName: [String: HTTPCookie] = [:]
        for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] {
            byName[cookie.name] = cookie
        }
        let webCookies = await WKWebsiteDataStore.default()
            .httpCookieStore.allCookies()
        for cookie in webCookies
        where cookie.domain == host
            || host.hasSuffix(cookie.domain.hasPrefix(".")
                              ? cookie.domain : "." + cookie.domain) {
            byName[cookie.name] = cookie
        }
        guard !byName.isEmpty else { return nil }
        return HTTPCookie.requestHeaderFields(with: Array(byName.values))["Cookie"]
    }
}

/// Serves yuanku-cache://cover?rel=... / photo?file=... from the
/// persistent image cache (build 43 web-list wiring). Misses fail
/// the load; the page JS keeps/falls back to the original URL.
final class PersistentImageCacheSchemeHandler: NSObject,
    WKURLSchemeHandler {
    static let shared = PersistentImageCacheSchemeHandler()
    static let scheme = "yuanku-cache"

    func webView(_ webView: WKWebView,
                 start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              let comps = URLComponents(url: url,
                                        resolvingAgainstBaseURL: false)
        else {
            urlSchemeTask.didFailWithError(
                URLError(.badURL))
            return
        }
        let query = Dictionary(
            uniqueKeysWithValues: (comps.queryItems ?? []).compactMap {
                item in item.value.map { (item.name, $0) }
            })
        let fileURL: URL?
        switch comps.host {
        case "cover":
            fileURL = query["rel"].flatMap {
                PersistentImageCache.cachedCoverFileURL(rel: $0)
            }
        case "photo":
            fileURL = query["file"].flatMap {
                PersistentImageCache.cachedPhotoFileURL(file: $0)
            }
        default:
            fileURL = nil
        }
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(
                URLError(.fileDoesNotExist))
            return
        }
        let response = URLResponse(
            url: url, mimeType: "image/jpeg",
            expectedContentLength: data.count,
            textEncodingName: nil)
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView,
                 stop urlSchemeTask: WKURLSchemeTask) {}
}

/// Lock-protected value shared across the NWPathMonitor queue, the
/// main actor, the engine actor and task-group bodies.
private final class PICLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ initial: Value) { storage = initial }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

// MARK: - Engine (all disk + network work, off the main actor)

private enum PICRunStatus: Sendable {
    case completed          // full manifest pass finished
    case skippedRecent      // inside revalidation window, nothing to do
    case handshakeFailed    // old server / offline / logged out: silent
    case disabled           // server policy says enabled=false
    case pausedExpensive    // cellular path: retry on cheap path
    case pausedLowSpace     // <500MB free: cap halved, prefetch paused
    case authFailed         // 401/403 mid-run: keep cache, stop
    case cancelled          // superseded by clearAll / server switch
}

private struct PICPolicy: Sendable {
    var enabled = true
    var coverEnabled = true
    var photoEnabled = true
    var endpoint = "/api/thumb"
    var coverWidth = 480
    var photoWidth = 240
    var revalidateSeconds: TimeInterval = 86_400
    var capBytes: Int64 = 90 * 1024 * 1024
    var forecastCovers: Int?
    var forecastPhotos: Int?
}

private struct PICEntry: Codable, Sendable {
    var key: String
    var type: String            // "cover" | "photo"
    var etag: String?
    var bytes: Int64
    var lastAccess: TimeInterval
    var lastValidated: TimeInterval
    var fileName: String
}

private struct PICIndex: Codable, Sendable {
    var version = 1
    var serverBase = ""
    var lastHandshake: TimeInterval = 0
    var lastFullSync: TimeInterval = 0
    var lastAttempt: TimeInterval = 0
    var capBytes: Int64 = 0
    var entries: [String: PICEntry] = [:]
}

private struct PICItem: Sendable {
    var type: String            // "cover" | "photo"
    var key: String             // "cover|<rel>" | "photo|photos/<name>"
    var rel: String             // video rel, or photos/<name>
}

private actor PersistentImageCacheEngine {
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 4
        // ETag handling is manual; never let URLCache store thumbs
        // or serve a stale manifest.
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        return URLSession(configuration: cfg)
    }()

    private let tokenBox = PICLocked<Int>(0)
    private var currentToken: Int {
        get { tokenBox.value }
        set { tokenBox.value = newValue }
    }
    private var base: String?
    private var serverHash: String?
    private var directory: URL?
    private var index = PICIndex()
    private var policy: PICPolicy?
    private var cookieHeader: String?
    /// Build 50: last getData failure reason for logs.
    private var lastGetFailure: String?
    private var refreshCookies: (@Sendable () async -> String?)?
    private var dirtySinceSave = 0

    private static let lowSpaceThreshold: Int64 = 500 * 1024 * 1024
    private static let maxThumbBytes = 5 * 1024 * 1024
    // Build 74: prefetch parallelism follows the adaptive
    // tier (1 slow link / 2 balanced / 4 LAN) and pauses
    // while the player is open in yielding tiers, so cover
    // sync never competes with first frame or playback.
    private static var concurrency: Int {
        RemoteAdaptive.shared.params.imageConcurrency
    }

    // MARK: Paths / hashing (nonisolated: also used by the facade)

    nonisolated static func rootDirectory() -> URL {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("PersistentImageCache",
                                              isDirectory: true)
    }

    nonisolated static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func fileName(forKey key: String) -> String {
        sha256Hex(key) + ".jpg"
    }

    // MARK: Run

    func run(base: String, token: Int, cookieHeader: String?,
             refreshCookies: @escaping @Sendable () async -> String?,
             pathIsCheap: @escaping @Sendable () -> Bool) async -> PICRunStatus {
        // A stale run must never resurrect itself after a clearAll
        // with a newer token reached the engine first.
        guard token >= currentToken else { return .cancelled }
        currentToken = token
        self.cookieHeader = cookieHeader
        self.refreshCookies = refreshCookies
        guard let hash = PersistentImageCache.serverHash(forBase: base) else {
            return .handshakeFailed
        }
        // Switching servers: persist the previous index first.
        if serverHash != hash { saveIndex(force: true) }
        self.base = base
        serverHash = hash
        let dir = Self.rootDirectory().appendingPathComponent(hash, isDirectory: true)
        directory = dir
        ensureDirectory(dir)
        loadIndex()

        // Handshake. Any failure is silent: an old server has no
        // /api/capabilities, a logged-out session 401s, offline
        // throws — in all cases keep whatever is cached and stop.
        guard let policy = await handshake(base: base) else {
            AppLog.write("imagecache", "handshake failed, prefetch skipped")
            return token == currentToken ? .handshakeFailed : .cancelled
        }
        guard token == currentToken else { return .cancelled }
        self.policy = policy
        let now = Date().timeIntervalSince1970
        index.serverBase = base
        index.lastHandshake = now
        index.capBytes = policy.capBytes
        saveIndex(force: true)

        guard policy.enabled else { return .disabled }

        // Space-aware cap: under 500MB free the cap halves (evict
        // now) and prefetch pauses entirely.
        let lowSpace = Self.freeBytes() < Self.lowSpaceThreshold
        evict(toCap: lowSpace ? policy.capBytes / 2 : policy.capBytes)
        saveIndex(force: true)
        if lowSpace {
            AppLog.write("imagecache", "low free space, prefetch paused")
            return .pausedLowSpace
        }

        // 24h gate: a completed full sync inside the revalidation
        // window means no manifest fetch and no conditional
        // requests this launch. On-demand ensure* still works.
        if index.lastFullSync > 0,
           now - index.lastFullSync < policy.revalidateSeconds,
           !index.entries.isEmpty {
            return .skippedRecent
        }
        // A failed/partial attempt backs off for an hour instead of
        // re-issuing ~1.3k conditional requests on every launch.
        if index.lastAttempt > 0, now - index.lastAttempt < 3600,
           index.lastFullSync < index.lastAttempt {
            return .skippedRecent
        }
        guard pathIsCheap() else { return .pausedExpensive }
        index.lastAttempt = now
        saveIndex(force: true)

        // Manifests. A nil manifest means "unknown", never "empty":
        // that type is skipped and its entries are NOT sync-deleted.
        var items: [PICItem] = []
        var coversKnown = false
        var photosKnown = false
        if policy.coverEnabled, let rels = await fetchCoverManifest(base: base) {
            coversKnown = true
            items += rels.map { PICItem(type: "cover", key: "cover|" + $0, rel: $0) }
        }
        guard token == currentToken else { return .cancelled }
        if policy.photoEnabled,
           let photos = await fetchPhotoManifest(base: base) {
            photosKnown = photos.complete
            items += photos.files.map {
                PICItem(type: "photo", key: "photo|" + $0, rel: $0)
            }
        }
        guard token == currentToken else { return .cancelled }
        guard coversKnown || !items.isEmpty else {
            AppLog.write("imagecache", "manifest unavailable, prefetch skipped")
            return .handshakeFailed
        }
        // An empty manifest against a non-empty cache almost
        // certainly means the server drive is unmounted, not that
        // every cover/photo was deleted: keep the cache and do not
        // mark a full sync (retry next start, after the backoff).
        if items.isEmpty && !index.entries.isEmpty {
            AppLog.write("imagecache", "empty manifest, cache kept")
            return .handshakeFailed
        }

        // Sync-delete orphans, but only on a trustworthy manifest:
        // an empty or drastically shrunken list more likely means
        // the drive is unmounted server-side than that the whole
        // library lost its covers, so never nuke the cache on it.
        syncDelete(items: items, coversKnown: coversKnown,
                   photosKnown: photosKnown, policy: policy)

        // Photos first (few, small, shown everywhere), then covers.
        let ordered = items.filter { $0.type == "photo" }
            + items.filter { $0.type == "cover" }
        let outcome = await prefetch(items: ordered, token: token,
                                     pathIsCheap: pathIsCheap)
        guard token == currentToken else { return .cancelled }
        evict(toCap: policy.capBytes)
        if outcome == .completed {
            index.lastFullSync = Date().timeIntervalSince1970
        }
        saveIndex(force: true)
        AppLog.write("imagecache",
                     "sync \(outcome) entries=\(index.entries.count)")
        return outcome
    }

    // MARK: Handshake (tolerant parsing: field-name fallbacks)

    private func handshake(base: String) async -> PICPolicy? {
        // Build 50: record WHY the handshake failed
        // (status / transport / shape) instead of a
        // bare "handshake failed, prefetch skipped".
        guard let json = await getJSON(base + "/api/capabilities"),
              let root = json as? [String: Any] else {
            AppLog.write("imagecache", "handshake failed reason=\(lastGetFailure ?? "unknown") path=/api/capabilities")
            return nil
        }
        // cachePolicy.persistentImages, with shallower fallbacks.
        let cachePolicy = root["cachePolicy"] as? [String: Any]
        // No persistentImages declaration = no protocol 0.2 cache
        // policy: treat as an old server and stay silent.
        guard let images = (cachePolicy?["persistentImages"] as? [String: Any])
                ?? (root["persistentImages"] as? [String: Any])
        else {
            AppLog.write("imagecache", "handshake failed reason=no-persistentImages-declaration (old server?)")
            return nil
        }

        var policy = PICPolicy()
        if let enabled = images["enabled"] as? Bool { policy.enabled = enabled }
        if let types = images["types"] as? [Any] {
            let names = types.compactMap { ($0 as? String)?.lowercased() }
            if !names.isEmpty {
                policy.coverEnabled = names.contains("cover")
                    || names.contains("covers")
                policy.photoEnabled = names.contains("actorphoto")
                    || names.contains("photo") || names.contains("actor_photo")
            }
        }
        if let seconds = Self.number(images["revalidateAfterSeconds"])
            ?? Self.number(images["revalidateSeconds"])
            ?? Self.number(images["revalidateAfter"]) {
            policy.revalidateSeconds = min(max(seconds.doubleValue, 3600),
                                           7 * 86_400)
        }
        let thumb = images["thumbnail"] as? [String: Any]
        if let endpoint = thumb?["endpoint"] as? String,
           endpoint.hasPrefix("/") {
            policy.endpoint = endpoint
        }
        policy.coverWidth = Self.defaultWidth(thumb?["cover"], fallback: 480)
        policy.photoWidth = Self.defaultWidth(thumb?["actorPhoto"]
                                              ?? thumb?["photo"],
                                              fallback: 240)
        let forecast = images["forecast"] as? [String: Any]
        policy.forecastCovers = Self.count(forecast?["covers"])
        policy.forecastPhotos = Self.count(forecast?["actorPhotos"]
                                           ?? forecast?["photos"])
        // Suggested cap: protocol 0.2 name is suggestedLimitBytes
        // inside forecast; accept the other plausible spellings and
        // locations, default ~90MB, clamp to something sane.
        let suggested = Self.number(forecast?["suggestedLimitBytes"])
            ?? Self.number(forecast?["suggestedCapBytes"])
            ?? Self.number(images["suggestedLimitBytes"])
            ?? Self.number(images["suggestedCapBytes"])
            ?? Self.number(images["suggestedLimit"])
            ?? Self.number(images["limitBytes"])
            ?? Self.number(images["capBytes"])
        if let suggested {
            policy.capBytes = min(max(suggested.int64Value,
                                      16 * 1024 * 1024),
                                  512 * 1024 * 1024)
        }
        return policy
    }

    private static func defaultWidth(_ raw: Any?, fallback: Int) -> Int {
        guard let dict = raw as? [String: Any] else { return fallback }
        let widths = (dict["widths"] as? [Any])?
            .compactMap { number($0)?.intValue } ?? []
        if let width = number(dict["defaultWidth"])?.intValue
            ?? number(dict["width"])?.intValue {
            return widths.isEmpty || widths.contains(width) ? width : fallback
        }
        return fallback
    }

    private static func count(_ raw: Any?) -> Int? {
        guard let dict = raw as? [String: Any] else { return nil }
        return number(dict["count"])?.intValue
    }

    private static func number(_ raw: Any?) -> NSNumber? {
        if let number = raw as? NSNumber { return number }
        if let text = raw as? String, let value = Int64(text) {
            return NSNumber(value: value)
        }
        return nil
    }

    // MARK: Manifests

    /// Cover rels from GET /api/covers ({covers: {rel: url}}).
    /// Nil on any failure (unknown, do not sync-delete).
    private func fetchCoverManifest(base: String) async -> [String]? {
        guard let json = await getJSON(base + "/api/covers"),
              let root = json as? [String: Any] else { return nil }
        if let covers = root["covers"] as? [String: Any] {
            return covers.keys.filter { !$0.isEmpty }.sorted()
        }
        if let covers = root["covers"] as? [Any] {
            let rels = covers.compactMap { entry -> String? in
                if let rel = entry as? String { return rel }
                return (entry as? [String: Any])?["rel"] as? String
            }
            return rels.filter { !$0.isEmpty }.sorted()
        }
        return nil
    }

    /// Actor photo files ("photos/<name>.jpg"). `complete` is true
    /// only when data.js was read, since photoOverrides alone is a
    /// partial list and must not drive sync-delete.
    private func fetchPhotoManifest(base: String)
        async -> (files: [String], complete: Bool)? {
        var files = Set<String>()
        var complete = false
        // Library data.js: `const DATA = {...};` — extract the JSON
        // object between the first { and last } (protocol 5.2).
        let dataURL = base + "/%E6%BC%94%E5%91%98%E6%B5%8F%E8%A7%88%E5%99%A8/data.js"
        if let data = await getData(dataURL, maxBytes: 64 * 1024 * 1024),
           let text = String(data: data, encoding: .utf8),
           let start = text.firstIndex(of: "{"),
           let end = text.lastIndex(of: "}"),
           let jsonData = String(text[start...end]).data(using: .utf8),
           let root = (try? JSONSerialization.jsonObject(with: jsonData))
               as? [String: Any],
           let actors = root["actors"] as? [Any] {
            complete = true
            for actor in actors {
                guard let photo = (actor as? [String: Any])?["photo"]
                        as? String,
                      let normalized = PersistentImageCache
                        .normalizePhotoFile(photo) else { continue }
                files.insert(normalized)
            }
        }
        if let json = await getJSON(base + "/api/userdata"),
           let root = json as? [String: Any],
           let userdata = root["userdata"] as? [String: Any],
           let overrides = userdata["photoOverrides"] as? [String: Any] {
            for value in overrides.values {
                guard let path = value as? String,
                      let normalized = PersistentImageCache
                        .normalizePhotoFile(path) else { continue }
                files.insert(normalized)
            }
        }
        if files.isEmpty && !complete { return nil }
        return (files.sorted(), complete)
    }

    private func syncDelete(items: [PICItem], coversKnown: Bool,
                            photosKnown: Bool, policy: PICPolicy) {
        let liveKeys = Set(items.map(\.key))
        let coverCount = items.filter { $0.type == "cover" }.count
        let photoCount = items.filter { $0.type == "photo" }.count
        func trustworthy(count: Int, forecast: Int?, type: String) -> Bool {
            let local = index.entries.values.filter { $0.type == type }.count
            if count == 0 && local > 0 { return false }
            if let forecast, forecast > 0, count < forecast / 2 { return false }
            return true
        }
        let deleteCovers = coversKnown
            && trustworthy(count: coverCount,
                           forecast: policy.forecastCovers, type: "cover")
        let deletePhotos = photosKnown
            && trustworthy(count: photoCount,
                           forecast: policy.forecastPhotos, type: "photo")
        guard deleteCovers || deletePhotos else { return }
        for (key, entry) in index.entries where !liveKeys.contains(key) {
            if (entry.type == "cover" && deleteCovers)
                || (entry.type == "photo" && deletePhotos) {
                removeFile(entry.fileName)
                index.entries.removeValue(forKey: key)
                dirtySinceSave += 1
            }
        }
        saveIndex()
    }

    // MARK: Prefetch

    private enum PICFetchResult: Sendable {
        case stored, notModified, gone, failed, authFailed, skipped
    }

    private func prefetch(items: [PICItem], token: Int,
                          pathIsCheap: @escaping @Sendable () -> Bool)
        async -> PICRunStatus {
        // Sliding window of at most `concurrency` in flight. State
        // lives inside the group body (no nested function capturing
        // the inout group); the token is read through its lock box.
        let tokenBox = self.tokenBox
        let outcome = await withTaskGroup(
            of: PICFetchResult.self,
            returning: (failures: Int, authFailed: Bool,
                        paused: PICRunStatus?).self
        ) { group in
            var failures = 0
            var authFailed = false
            var paused: PICRunStatus?
            var next = 0
            var inFlight = 0
            // Yield gate: while the player is open in a
            // yielding tier, do not start new thumb fetches.
            // In-flight ones finish; the run resumes by
            // itself when playback closes.
            func waitYield() async {
                while RemoteAdaptive.shared.isPlaybackActive,
                      RemoteAdaptive.shared.params
                          .imageYieldDuringPlayback,
                      token == tokenBox.value {
                    try? await Task.sleep(
                        nanoseconds: 2_000_000_000)
                }
            }
            await waitYield()
            while next < min(Self.concurrency, items.count) {
                let item = items[next]
                next += 1
                inFlight += 1
                group.addTask { await self.fetch(item, token: token) }
            }
            while let result = await group.next() {
                inFlight -= 1
                switch result {
                case .failed: failures += 1
                case .authFailed: authFailed = true
                default: break
                }
                if token != tokenBox.value {
                    group.cancelAll()
                    paused = .cancelled
                    continue
                }
                if authFailed {
                    group.cancelAll()
                    continue
                }
                if paused == nil {
                    if !pathIsCheap() {
                        paused = .pausedExpensive
                    } else if next % 50 == 0,
                              Self.freeBytes() < Self.lowSpaceThreshold {
                        paused = .pausedLowSpace
                    }
                }
                if paused == nil {
                    await waitYield()
                }
                // Refill only up to the CURRENT tier width:
                // a downgrade mid-run drains parallelism
                // instead of holding the old fan-out.
                while paused == nil, next < items.count,
                      inFlight < Self.concurrency {
                    let item = items[next]
                    next += 1
                    inFlight += 1
                    group.addTask { await self.fetch(item, token: token) }
                }
            }
            return (failures, authFailed, paused)
        }
        if let paused = outcome.paused { return paused }
        if outcome.authFailed { return .authFailed }
        let failures = outcome.failures
        // A handful of failures still counts as a completed sync
        // (those entries retry next window / on demand); wholesale
        // failure does not, so the 1h attempt backoff applies.
        if failures > max(10, items.count / 10) { return .handshakeFailed }
        return .completed
    }

    /// One conditional thumb fetch. 304 refreshes lastValidated
    /// only (lastAccess is reserved for real use, otherwise every
    /// revalidation would flatten LRU order); 200 stores the file;
    /// 404 sync-deletes the local entry.
    private func fetch(_ item: PICItem, token: Int) async -> PICFetchResult {
        guard token == currentToken, let base, let policy,
              let directory else { return .skipped }
        let now = Date().timeIntervalSince1970
        let existing = index.entries[item.key]
        let fileURL = directory.appendingPathComponent(
            Self.fileName(forKey: item.key))
        let haveFile = FileManager.default.fileExists(atPath: fileURL.path)
        // Already validated inside the window (e.g. resuming a
        // paused run): no request at all.
        if let existing, haveFile,
           now - existing.lastValidated < policy.revalidateSeconds {
            return .skipped
        }
        // Cover width follows the tier (240 slow / 480 else),
        // never above the server-declared default.
        let width = item.type == "cover"
            ? min(policy.coverWidth,
                  RemoteAdaptive.shared.params.coverThumbWidth)
            : policy.photoWidth
        let param = item.type == "cover" ? "rel" : "file"
        let urlText = base + policy.endpoint
            + "?type=\(item.type)&\(param)=\(Self.queryEncode(item.rel))&w=\(width)"
        guard let url = URL(string: urlText) else { return .failed }

        var attempt = 0
        while true {
            attempt += 1
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            request.setValue("low",
                             forHTTPHeaderField: "X-Yuanku-Priority")
            if !RemoteAdaptive.shared.params
                .imageYieldDuringPlayback {
                request.setValue("0",
                                 forHTTPHeaderField: "X-Yuanku-Yield")
            }
            if let cookieHeader {
                request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }
            if let etag = existing?.etag, haveFile {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            let data: Data
            let response: URLResponse
            let fetchT0 = Date()
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                return Task.isCancelled ? .skipped : .failed
            }
            // Latency sample for the adaptive engine, only
            // when not playing (server yield delays during
            // playback would fake a slow link).
            if !RemoteAdaptive.shared.isPlaybackActive {
                RemoteAdaptive.shared.recordLatency(
                    ms: Date().timeIntervalSince(fetchT0) * 1000)
            }
            guard token == currentToken else { return .skipped }
            guard let http = response as? HTTPURLResponse else { return .failed }
            switch http.statusCode {
            case 304:
                if var entry = index.entries[item.key] {
                    entry.lastValidated = Date().timeIntervalSince1970
                    if entry.lastAccess == 0 { entry.lastAccess = entry.lastValidated }
                    index.entries[item.key] = entry
                    dirtySinceSave += 1
                    saveIndex()
                }
                return .notModified
            case 200:
                guard data.count <= Self.maxThumbBytes,
                      data.count > 2, data[0] == 0xFF, data[1] == 0xD8
                else {
                    // A redirect to the login page lands here as
                    // 200 text/html: that is an auth failure, not
                    // a bad thumbnail.
                    return http.mimeType == "text/html"
                        ? .authFailed : .failed
                }
                let tmp = directory.appendingPathComponent(
                    ".tmp-" + UUID().uuidString)
                do {
                    try data.write(to: tmp, options: .atomic)
                    if FileManager.default.fileExists(atPath: fileURL.path) {
                        try FileManager.default.removeItem(at: fileURL)
                    }
                    try FileManager.default.moveItem(at: tmp, to: fileURL)
                } catch {
                    try? FileManager.default.removeItem(at: tmp)
                    return .failed
                }
                let stamp = Date().timeIntervalSince1970
                index.entries[item.key] = PICEntry(
                    key: item.key, type: item.type,
                    etag: http.value(forHTTPHeaderField: "ETag"),
                    bytes: Int64(data.count),
                    lastAccess: existing?.lastAccess ?? stamp,
                    lastValidated: stamp,
                    fileName: fileURL.lastPathComponent)
                dirtySinceSave += 1
                saveIndex()
                return .stored
            case 404:
                if let entry = index.entries.removeValue(forKey: item.key) {
                    removeFile(entry.fileName)
                    dirtySinceSave += 1
                    saveIndex()
                } else {
                    removeFile(fileURL.lastPathComponent)
                }
                return .gone
            case 401, 403:
                // Session may have rotated since the run started:
                // refresh cookies once, then give up on the run.
                if attempt == 1, let refreshCookies,
                   let fresh = await refreshCookies(), fresh != cookieHeader {
                    cookieHeader = fresh
                    continue
                }
                return .authFailed
            default:
                return .failed
            }
        }
    }

    /// On-demand single fetch (see facade). Uses the policy/base of
    /// the last handshake; without one, only an existing file counts.
    func ensureCached(type: String, key: String, rel: String) async -> URL? {
        guard let directory else { return nil }
        let fileURL = directory.appendingPathComponent(Self.fileName(forKey: key))
        let haveFile = FileManager.default.fileExists(atPath: fileURL.path)
        guard policy != nil, base != nil else {
            return haveFile ? fileURL : nil
        }
        let item = PICItem(type: type, key: key, rel: rel)
        // Force past the recently-validated skip only when the file
        // is actually missing; fetch() already handles both.
        _ = await fetch(item, token: currentToken)
        saveIndex(force: true)
        return FileManager.default.fileExists(atPath: fileURL.path)
            ? fileURL : nil
    }

    /// Throttled lastAccess update from real UI use.
    func touch(key: String, serverHash hash: String) {
        guard hash == serverHash, var entry = index.entries[key] else { return }
        let now = Date().timeIntervalSince1970
        guard now - entry.lastAccess > 3600 else { return }
        entry.lastAccess = now
        index.entries[key] = entry
        dirtySinceSave += 1
        saveIndex()
    }

    // MARK: Eviction / usage / clear

    private func evict(toCap cap: Int64) {
        guard cap > 0 else { return }
        var total = index.entries.values.reduce(Int64(0)) { $0 + $1.bytes }
        guard total > cap else { return }
        let oldestFirst = index.entries.values.sorted {
            ($0.lastAccess, $0.lastValidated) < ($1.lastAccess, $1.lastValidated)
        }
        for entry in oldestFirst {
            if total <= cap { break }
            removeFile(entry.fileName)
            index.entries.removeValue(forKey: entry.key)
            total -= entry.bytes
            dirtySinceSave += 1
        }
    }

    /// Real bytes/counts across every server directory. Bytes come
    /// from the files themselves; type counts from each index
    /// (entries whose file still exists).
    func scanUsage() -> (bytes: Int64, covers: Int, photos: Int) {
        let root = Self.rootDirectory()
        let fm = FileManager.default
        guard let servers = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil) else {
            return (0, 0, 0)
        }
        var bytes: Int64 = 0
        var covers = 0
        var photos = 0
        for server in servers {
            let files = (try? fm.contentsOfDirectory(
                at: server, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            var present = Set<String>()
            for file in files where file.pathExtension == "jpg" {
                present.insert(file.lastPathComponent)
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?
                    .fileSize ?? 0
                bytes += Int64(size)
            }
            let indexURL = server.appendingPathComponent("index.json")
            if let data = try? Data(contentsOf: indexURL),
               let decoded = try? JSONDecoder().decode(PICIndex.self,
                                                       from: data) {
                for entry in decoded.entries.values
                where present.contains(entry.fileName) {
                    if entry.type == "cover" { covers += 1 }
                    else if entry.type == "photo" { photos += 1 }
                }
            }
        }
        return (bytes, covers, photos)
    }

    func clearAll(token: Int) {
        guard token >= currentToken else { return }
        currentToken = token
        try? FileManager.default.removeItem(at: Self.rootDirectory())
        index = PICIndex()
        policy = nil
        base = nil
        serverHash = nil
        directory = nil
        dirtySinceSave = 0
        AppLog.write("imagecache", "cleared all persistent image cache")
    }

    // MARK: Index / directory plumbing

    private func ensureDirectory(_ dir: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var root = Self.rootDirectory()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    private func loadIndex() {
        guard let directory else { return }
        let url = directory.appendingPathComponent("index.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PICIndex.self, from: data) {
            index = decoded
            // Drop entries whose file vanished (manual cleanup,
            // partial clear) so counts/cap math stay honest.
            let fm = FileManager.default
            index.entries = index.entries.filter {
                fm.fileExists(atPath: directory
                    .appendingPathComponent($0.value.fileName).path)
            }
        } else {
            index = PICIndex()
        }
        // Remove orphan files (crash between file move and index
        // save, stale .tmp-*) so usage bytes stay honest.
        let referenced = Set(index.entries.values.map(\.fileName))
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files
        where file.lastPathComponent.hasPrefix(".tmp-")
            || (file.pathExtension == "jpg"
                && !referenced.contains(file.lastPathComponent)) {
            try? FileManager.default.removeItem(at: file)
        }
        dirtySinceSave = 0
    }

    /// Batched: writing a ~1.3k-entry index per image would dominate
    /// the prefetch. Force at run boundaries.
    private func saveIndex(force: Bool = false) {
        guard let directory, force || dirtySinceSave >= 25 else { return }
        dirtySinceSave = 0
        guard let data = try? JSONEncoder().encode(index) else { return }
        try? data.write(to: directory.appendingPathComponent("index.json"),
                        options: .atomic)
    }

    private func removeFile(_ fileName: String) {
        guard let directory else { return }
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(fileName))
    }

    nonisolated private static func freeBytes() -> Int64 {
        let values = try? Self.rootDirectory().resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        if let important = values?.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let available = values?.volumeAvailableCapacity {
            return Int64(available)
        }
        return Int64.max
    }

    // MARK: HTTP helpers

    private func getJSON(_ urlText: String) async -> Any? {
        guard let data = await getData(urlText, maxBytes: 16 * 1024 * 1024)
        else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// Authenticated GET; one cookie refresh + retry on 401/403.
    private func getData(_ urlText: String, maxBytes: Int) async -> Data? {
        guard let url = URL(string: urlText) else {
            lastGetFailure = "bad-url"; return nil
        }
        var attempt = 0
        while true {
            attempt += 1
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            if let cookieHeader {
                request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }
            let fetched: (Data, URLResponse)
            do {
                fetched = try await session.data(for: request)
            } catch {
                let ns = error as NSError
                lastGetFailure = "transport \(ns.domain) \(ns.code)"
                return nil
            }
            let (data, response) = fetched
            guard let http = response as? HTTPURLResponse else {
                lastGetFailure = "non-http-response"; return nil
            }
            if http.statusCode == 200 {
                if data.count > maxBytes {
                    lastGetFailure = "oversize bytes=\(data.count)"
                    return nil
                }
                lastGetFailure = nil
                return data
            }
            if (http.statusCode == 401 || http.statusCode == 403),
               attempt == 1, let refreshCookies,
               let fresh = await refreshCookies(), fresh != cookieHeader {
                cookieHeader = fresh
                continue
            }
            lastGetFailure = "http-\(http.statusCode)"
            return nil
        }
    }

    /// Strict query-value encoding (URLComponents leaves `+`
    /// unencoded, which parse_qs would read back as a space).
    private static func queryEncode(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}
