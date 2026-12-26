import SwiftUI
import Photos
import PhotosUI
import AVFoundation
import WebKit
import CryptoKit
import LocalAuthentication

// Build 49 (Scott 2026-12-24): video downloads (single + batch),
// unified 文件 tab, Photos entry. Code only this round -- Scott
// confirms before any compile.
//
// Downloads land in Documents/Downloads and surface in 本机已存
// (LocalFilesView.listDocs includes that folder). The record
// keeps the server rel, so playback carries rel into the player
// and an already-generated local subtitle track (keyed
// "rel:<rel>") is found exactly as for streamed playback; the
// cover thumbnail is saved beside the video. Deleting the local
// copy never touches the server.
//
// Transfer uses a background URLSession (survives app kill /
// backgrounding, resume data for pause/continue) and shares the
// task PiP keep-alive with subtitle generation (PregenManager
// reconcile; foreground never pops it, manual close honoured).

struct DownloadRequestItem {
    var rel: String
    var url: String
    var title: String
    var region: String?
    var size: Int64
}

struct DownloadRecord: Codable, Identifiable, Equatable {
    enum State: String, Codable {
        case queued, downloading, paused, completed, failed, cancelled
    }
    var id: UUID
    var rel: String
    var urlString: String
    var title: String
    var region: String?
    var size: Int64            // expected bytes from the library (0 = unknown)
    var received: Int64 = 0
    var total: Int64 = 0       // server-reported total once running
    var state: State = .queued
    var fileName: String       // inside Documents/Downloads
    var coverFileName: String? // sidecar jpg beside the video
    var errorText: String = ""
    var createdAt: Date = Date()
    var finishedAt: Date?

    var expectedBytes: Int64 { total > 0 ? total : size }
    var fraction: Double {
        let t = expectedBytes
        guard t > 0 else { return state == .completed ? 1 : 0 }
        return min(1, Double(received) / Double(t))
    }
    var isActive: Bool { state == .queued || state == .downloading }
}

@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var records: [DownloadRecord] = []
    /// Transient user-facing notice (space check, skipped count).
    @Published var notice = ""
    @Published private(set) var speeds: [UUID: Double] = [:]  // bytes/sec

    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    private var lastSample: [UUID: (bytes: Int64, at: Date)] = [:]
    /// Build 74: parallel downloads follow the adaptive
    /// tier (1 slow/balanced, 2 LAN), and in yielding tiers
    /// running downloads suspend while the player is open
    /// and resume when it closes. Only tasks WE suspended
    /// are resumed; a manual pause stays paused.
    private var maxConcurrent: Int {
        RemoteAdaptive.shared.params.downloadConcurrency
    }
    private var yieldedIDs: Set<UUID> = []
    private var yieldingToPlayback: Bool {
        RemoteAdaptive.shared.isPlaybackActive
            && RemoteAdaptive.shared.params
                .downloadYieldDuringPlayback
    }

    /// Player opened/closed (or tier/mode changed): suspend
    /// or resume downloads accordingly. Idempotent.
    func playbackYieldChanged() {
        if yieldingToPlayback {
            var suspended = 0
            for record in records where record.state == .downloading {
                if let task = tasks[record.id],
                   !yieldedIDs.contains(record.id) {
                    task.suspend()
                    yieldedIDs.insert(record.id)
                    suspended += 1
                }
            }
            if suspended > 0 {
                AppLog.write("download",
                    "yield to playback: suspended=\(suspended) tier=\(RemoteAdaptive.shared.currentTier.key)")
            }
        } else if !yieldedIDs.isEmpty {
            var resumed = 0
            for id in yieldedIDs {
                if let task = tasks[id] {
                    task.resume()
                    resumed += 1
                }
            }
            yieldedIDs.removeAll()
            AppLog.write("download",
                "playback yield over: resumed=\(resumed)")
            pump()
        } else {
            pump()
        }
    }

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(
            withIdentifier: "com.scott.yuanku.downloads")
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        cfg.allowsCellularAccess = true
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg, delegate: self,
                          delegateQueue: nil)
    }()

    /// Set by the app delegate for background-session relaunch.
    var backgroundCompletionHandler: (() -> Void)?

    var hasActiveDownloads: Bool { records.contains { $0.isActive } }
    var activeCount: Int { records.filter { $0.isActive }.count }
    var completedRecords: [DownloadRecord] {
        records.filter { $0.state == .completed }
    }
    /// Aggregate percent/title for the shared task PiP when no
    /// subtitle generation is running.
    var pipPercent: Int {
        let active = records.filter { $0.isActive || $0.state == .paused }
        let total = active.reduce(Int64(0)) { $0 + $1.expectedBytes }
        guard total > 0 else { return 0 }
        let got = active.reduce(Int64(0)) { $0 + min($1.received, $1.expectedBytes) }
        return Int(Double(got) / Double(total) * 100)
    }
    var totalSpeed: Double { speeds.values.reduce(0, +) }
    var pipTitle: String {
        let active = records.filter { $0.isActive }
        guard let first = active.first else { return "下载" }
        return active.count > 1
            ? "下载 \(active.count) 部 · \(first.title)" : first.title
    }

    private override init() {
        super.init()
        load()
        // Reattach to background tasks that survived a relaunch;
        // records whose task is gone and file is missing go back
        // to queued (resume data if we have it).
        session.getAllTasks { [weak self] existing in
            Task { @MainActor in
                guard let self else { return }
                var live: Set<UUID> = []
                for task in existing {
                    guard let id = UUID(uuidString: task.taskDescription ?? "")
                    else { continue }
                    live.insert(id)
                    if let dl = task as? URLSessionDownloadTask {
                        self.tasks[id] = dl
                    }
                }
                var changed = false
                for i in self.records.indices
                where self.records[i].state == .downloading
                    && !live.contains(self.records[i].id) {
                    self.records[i].state = .queued
                    changed = true
                }
                if changed { self.persist() }
                self.pump()
            }
        }
    }

    // MARK: - Paths / persistence

    static func downloadsDir() -> URL {
        let dir = LocalFilesView.docsDir()
            .appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static func supportDir() -> URL {
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var indexURL: URL {
        Self.supportDir().appendingPathComponent("index.json")
    }
    private func resumeURL(_ id: UUID) -> URL {
        Self.supportDir().appendingPathComponent("resume-\(id.uuidString).data")
    }
    func fileURL(for record: DownloadRecord) -> URL {
        Self.downloadsDir().appendingPathComponent(record.fileName)
    }
    func coverURL(for record: DownloadRecord) -> URL? {
        guard let name = record.coverFileName else { return nil }
        let url = Self.downloadsDir().appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    /// Record for a file in Documents/Downloads (playback rel /
    /// cover lookup from the local list).
    func record(forFile url: URL) -> DownloadRecord? {
        records.first {
            $0.state == .completed
                && $0.fileName == url.lastPathComponent
                && url.deletingLastPathComponent().lastPathComponent == "Downloads"
        }
    }
    /// rel -> "completed" / "active" for the library page's
    /// long-press menu (build 73); failed/cancelled rels are
    /// omitted so they can be downloaded again.
    func webStateByRel() -> [String: String] {
        var out: [String: String] = [:]
        for record in records {
            if record.state == .completed,
               FileManager.default.fileExists(
                   atPath: fileURL(for: record).path) {
                out[record.rel] = "completed"
            } else if record.isActive || record.state == .paused,
                      out[record.rel] != "completed" {
                out[record.rel] = "active"
            }
        }
        return out
    }
    func isDownloaded(rel: String) -> Bool {
        records.contains {
            $0.rel == rel && $0.state == .completed
                && FileManager.default.fileExists(atPath: fileURL(for: $0).path)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode(
                [DownloadRecord].self, from: data) else { return }
        records = decoded.sorted { $0.createdAt > $1.createdAt }
        AppLog.write("download", "records loaded count=\(records.count)")
    }
    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }
    private func update(_ id: UUID, _ mutate: (inout DownloadRecord) -> Void) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        mutate(&records[i])
        persist()
    }

    static func freeBytes() -> Int64 {
        let url = downloadsDir()
        let values = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }
    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes),
                                  countStyle: .file)
    }

    // MARK: - Enqueue

    /// Returns (added, skippedAlreadyDownloadedOrQueued).
    /// Space check: known sizes of the new items must fit in
    /// free space minus a 200MB safety margin, else nothing is
    /// enqueued and `notice` explains. Unknown sizes (0) are
    /// allowed through and re-checked as totals arrive.
    @discardableResult
    func enqueue(_ items: [DownloadRequestItem]) -> (added: Int, skipped: Int) {
        var fresh: [DownloadRequestItem] = []
        var skipped = 0
        for item in items {
            if isDownloaded(rel: item.rel)
                || records.contains(where: {
                    $0.rel == item.rel && ($0.isActive || $0.state == .paused)
                }) {
                skipped += 1
            } else {
                fresh.append(item)
            }
        }
        guard !fresh.isEmpty else {
            notice = skipped > 0 ? "已下载或已在队列中，跳过 \(skipped) 部" : ""
            return (0, skipped)
        }
        let need = fresh.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let free = Self.freeBytes()
        if need > 0, free > 0, need > free - 200 * 1024 * 1024 {
            notice = "空间不足：需要 \(Self.sizeText(need))，"
                + "可用 \(Self.sizeText(free))，未开始下载"
            AppLog.write("download",
                         "enqueue blocked space need=\(need) free=\(free)")
            return (0, skipped)
        }
        for item in fresh {
            // A failed/cancelled record for the same rel is
            // replaced, not duplicated.
            records.removeAll {
                $0.rel == item.rel
                    && ($0.state == .failed || $0.state == .cancelled)
            }
            let base = (item.rel as NSString).lastPathComponent
            var fileName = base.isEmpty ? "video.mp4" : base
            if records.contains(where: {
                $0.fileName == fileName && $0.rel != item.rel
            }) || FileManager.default.fileExists(
                atPath: Self.downloadsDir()
                    .appendingPathComponent(fileName).path) {
                let hash = SHA256.hash(data: Data(item.rel.utf8))
                    .prefix(4).map { String(format: "%02x", $0) }.joined()
                let ext = (fileName as NSString).pathExtension
                let stem = (fileName as NSString).deletingPathExtension
                fileName = ext.isEmpty ? "\(stem)-\(hash)"
                                       : "\(stem)-\(hash).\(ext)"
            }
            records.insert(DownloadRecord(
                id: UUID(), rel: item.rel, urlString: item.url,
                title: item.title, region: item.region,
                size: item.size, fileName: fileName), at: 0)
        }
        persist()
        notice = skipped > 0
            ? "已加入下载 \(fresh.count) 部，跳过已下载 \(skipped) 部"
            : "已加入下载 \(fresh.count) 部"
        AppLog.write("download",
                     "enqueued=\(fresh.count) skipped=\(skipped) need=\(need)")
        pump()
        PregenManager.shared.reconcileAutoPiP(reason: "download-start")
        return (fresh.count, skipped)
    }

    // MARK: - Queue control

    private func pump() {
        // Queued downloads wait out playback in yielding
        // tiers; they start when the player closes.
        guard !yieldingToPlayback else { return }
        let running = records.filter { $0.state == .downloading }.count
        var slots = maxConcurrent - running
        guard slots > 0 else { return }
        // Oldest queued first (records are newest-first).
        for record in records.reversed() where record.state == .queued {
            guard slots > 0 else { break }
            slots -= 1
            start(record)
        }
    }

    private func start(_ record: DownloadRecord) {
        guard let url = URL(string: record.urlString) else {
            update(record.id) {
                $0.state = .failed; $0.errorText = "下载地址无效"
            }
            return
        }
        Task { @MainActor in
            var request = URLRequest(url: url)
            request.setValue("download",
                             forHTTPHeaderField: "X-Yuanku-Priority")
            if !RemoteAdaptive.shared.params
                .downloadYieldDuringPlayback {
                request.setValue("0",
                                 forHTTPHeaderField: "X-Yuanku-Yield")
            }
            if let cookie = await Self.cookieHeader(for: url) {
                request.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
            let task: URLSessionDownloadTask
            if let resume = try? Data(contentsOf: resumeURL(record.id)),
               !resume.isEmpty {
                task = session.downloadTask(withResumeData: resume)
                AppLog.write("download", "resume title=\(record.title)")
            } else {
                task = session.downloadTask(with: request)
            }
            task.taskDescription = record.id.uuidString
            task.priority = 0.2
            tasks[record.id] = task
            update(record.id) {
                $0.state = .downloading; $0.errorText = ""
            }
            task.resume()
            // Playback may have opened while the cookie
            // fetch above was in flight.
            if self.yieldingToPlayback {
                task.suspend()
                self.yieldedIDs.insert(record.id)
            }
            AppLog.write("download", "start title=\(record.title)")
        }
    }

    func pause(_ record: DownloadRecord) {
        yieldedIDs.remove(record.id)
        guard let task = tasks[record.id] else {
            update(record.id) { $0.state = .paused }
            return
        }
        task.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor in
                guard let self else { return }
                if let data, !data.isEmpty {
                    try? data.write(to: self.resumeURL(record.id),
                                    options: .atomic)
                }
                self.tasks.removeValue(forKey: record.id)
                self.speeds.removeValue(forKey: record.id)
                self.update(record.id) { $0.state = .paused }
                AppLog.write("download", "paused title=\(record.title)")
                self.pump()
                PregenManager.shared.reconcileAutoPiP(reason: "download-pause")
            }
        })
    }

    func resume(_ record: DownloadRecord) {
        update(record.id) { $0.state = .queued; $0.errorText = "" }
        pump()
        PregenManager.shared.reconcileAutoPiP(reason: "download-resume")
    }

    func cancel(_ record: DownloadRecord) {
        yieldedIDs.remove(record.id)
        tasks[record.id]?.cancel()
        tasks.removeValue(forKey: record.id)
        speeds.removeValue(forKey: record.id)
        try? FileManager.default.removeItem(at: resumeURL(record.id))
        update(record.id) {
            $0.state = .cancelled; $0.received = 0; $0.total = 0
        }
        AppLog.write("download", "cancelled title=\(record.title)")
        pump()
        PregenManager.shared.reconcileAutoPiP(reason: "download-cancel")
    }

    func retry(_ record: DownloadRecord) { resume(record) }

    /// Remove a finished/failed/cancelled record; optionally
    /// delete the local file + cover. Server copy untouched.
    func remove(_ record: DownloadRecord, deleteFile: Bool) {
        if record.isActive || record.state == .paused { cancel(record) }
        if deleteFile {
            try? FileManager.default.removeItem(at: fileURL(for: record))
            if let cover = coverURL(for: record) {
                try? FileManager.default.removeItem(at: cover)
            }
            LocalFilesView.unhideDoc(fileURL(for: record))
        }
        try? FileManager.default.removeItem(at: resumeURL(record.id))
        records.removeAll { $0.id == record.id }
        persist()
        AppLog.write("download",
                     "removed title=\(record.title) deleteFile=\(deleteFile)")
    }

    func clearFinished() {
        records.removeAll {
            $0.state == .failed || $0.state == .cancelled
        }
        persist()
    }

    // MARK: - Completion helpers

    private func finish(id: UUID, tempURL: URL) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        let dest = fileURL(for: record)
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tempURL, to: dest)
        } catch {
            update(id) {
                $0.state = .failed
                $0.errorText = "保存失败：\(error.localizedDescription)"
            }
            pump()
            return
        }
        LocalFilesView.unhideDoc(dest)
        try? FileManager.default.removeItem(at: resumeURL(id))
        let bytes = (try? dest.resourceValues(forKeys: [.fileSizeKey])
            .fileSize) ?? 0
        update(id) {
            $0.state = .completed
            $0.received = Int64(bytes)
            $0.total = Int64(bytes)
            $0.finishedAt = Date()
            $0.errorText = ""
        }
        speeds.removeValue(forKey: id)
        AppLog.write("download",
                     "completed title=\(record.title) bytes=\(bytes)")
        Task { await fetchCover(for: id) }
        pump()
        PregenManager.shared.reconcileAutoPiP(reason: "download-finished")
    }

    private func fail(id: UUID, error: Error) {
        let ns = error as NSError
        // Pause/cancel produce NSURLErrorCancelled; those paths
        // already set state, do not overwrite with failure.
        if ns.code == NSURLErrorCancelled { return }
        if let resume = ns.userInfo[NSURLSessionDownloadTaskResumeData]
            as? Data, !resume.isEmpty {
            try? resume.write(to: resumeURL(id), options: .atomic)
        }
        update(id) {
            $0.state = .failed
            $0.errorText = error.localizedDescription
        }
        speeds.removeValue(forKey: id)
        AppLog.write("download", "failed code=\(ns.code)")
        pump()
        PregenManager.shared.reconcileAutoPiP(reason: "download-failed")
    }

    /// Cover sidecar (build 104: server ORIGINAL, never the
    /// w=480 thumb): reuse the persistent image cache, else
    /// ensure the original into it, else fetch /api/cover
    /// directly once. Bytes are stored verbatim; the sidecar
    /// keeps its .cover.jpg name whatever the real format
    /// (UIImage sniffs content, not extension).
    private func fetchCover(for id: UUID) async {
        guard let record = records.first(where: { $0.id == id }) else { return }
        let coverName = (record.fileName as NSString)
            .deletingPathExtension + ".cover.jpg"
        let dest = Self.downloadsDir().appendingPathComponent(coverName)
        if let cached = PersistentImageCache.shared
            .cachedCoverURL(rel: record.rel),
           (try? FileManager.default.copyItem(at: cached, to: dest)) != nil {
            update(id) { $0.coverFileName = coverName }
            return
        }
        if let ensured = await PersistentImageCache.shared
            .ensureCoverCached(rel: record.rel),
           (try? FileManager.default.copyItem(at: ensured, to: dest)) != nil {
            update(id) { $0.coverFileName = coverName }
            return
        }
        guard let videoURL = URL(string: record.urlString),
              var comps = URLComponents(
                url: videoURL, resolvingAgainstBaseURL: false)
        else { return }
        comps.path = "/api/cover"
        // Strict rel encoding: queryItems leaves '&' raw and
        // truncates filenames containing it (see LiveTranslate
        // encodedRelQuery, build 75 transcode 404).
        var relAllowed = CharacterSet.alphanumerics
        relAllowed.insert(charactersIn: "-._~/")
        let encodedRel = record.rel.addingPercentEncoding(
            withAllowedCharacters: relAllowed) ?? record.rel
        comps.percentEncodedQuery = "rel=\(encodedRel)"
        guard let coverURL = comps.url else { return }
        var request = URLRequest(url: coverURL)
        request.setValue("low", forHTTPHeaderField: "X-Yuanku-Priority")
        if let cookie = await Self.cookieHeader(for: coverURL) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        guard let (data, response) = try? await URLSession.shared
                .data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count > 12, data.count <= 16 * 1024 * 1024,
              Self.isCoverImageData(data),
              (try? data.write(to: dest, options: .atomic)) != nil
        else { return }
        update(id) { $0.coverFileName = coverName }
        AppLog.write("download", "cover saved title=\(record.title)")
    }

    /// JPG/PNG/WebP/GIF magic (cover original formats).
    private static func isCoverImageData(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(12))
        if b[0] == 0xFF, b[1] == 0xD8 { return true }
        if b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 {
            return true
        }
        if b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 { return true }
        return b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46
            && b[3] == 0x46 && b[8] == 0x57 && b[9] == 0x45
            && b[10] == 0x42 && b[11] == 0x50
    }

    /// Login cookie from the web view store (same merge as the
    /// image cache / playback): downloads need the session.
    private static func cookieHeader(for url: URL) async -> String? {
        guard let host = url.host else { return nil }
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
        return HTTPCookie.requestHeaderFields(
            with: Array(byName.values))["Cookie"]
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let id = UUID(uuidString: downloadTask.taskDescription ?? "")
        else { return }
        Task { @MainActor in
            let now = Date()
            if let last = lastSample[id] {
                let dt = now.timeIntervalSince(last.at)
                if dt >= 0.5 {
                    speeds[id] = Double(totalBytesWritten - last.bytes) / dt
                    lastSample[id] = (totalBytesWritten, now)
                }
            } else {
                lastSample[id] = (totalBytesWritten, now)
            }
            // Persist at most on visible change; received/total
            // drive the task page progress.
            if let i = records.firstIndex(where: { $0.id == id }),
               records[i].received != totalBytesWritten {
                records[i].received = totalBytesWritten
                if totalBytesExpectedToWrite > 0 {
                    records[i].total = totalBytesExpectedToWrite
                }
                if records[i].state == .queued {
                    records[i].state = .downloading
                }
            }
            PregenManager.shared.refreshTaskPiPFrame()
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let id = UUID(uuidString: downloadTask.taskDescription ?? "")
        else { return }
        // The temp file is deleted when this returns: move it
        // out synchronously first.
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanku-dl-\(id.uuidString)")
        try? FileManager.default.removeItem(at: staging)
        do {
            try FileManager.default.moveItem(at: location, to: staging)
        } catch {
            Task { @MainActor in fail(id: id, error: error) }
            return
        }
        let status = (downloadTask.response as? HTTPURLResponse)?
            .statusCode ?? 0
        Task { @MainActor in
            tasks.removeValue(forKey: id)
            lastSample.removeValue(forKey: id)
            if status == 200 || status == 206 {
                finish(id: id, tempURL: staging)
            } else {
                try? FileManager.default.removeItem(at: staging)
                fail(id: id, error: NSError(
                    domain: "源库下载", code: status,
                    userInfo: [NSLocalizedDescriptionKey:
                        status == 401 || status == 403
                            ? "未登录或授权已过期，请回资源库重新登录后再下载"
                            : "服务器返回 \(status)"]))
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error,
              let id = UUID(uuidString: task.taskDescription ?? "")
        else { return }
        Task { @MainActor in
            tasks.removeValue(forKey: id)
            lastSample.removeValue(forKey: id)
            fail(id: id, error: error)
        }
    }

    nonisolated func urlSessionDidFinishEvents(
        forBackgroundURLSession session: URLSession
    ) {
        Task { @MainActor in
            backgroundCompletionHandler?()
            backgroundCompletionHandler = nil
        }
    }
}

// MARK: - 文件 tab (build 49: SMB tab renamed 文件, unified sources)

struct FilesTabView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @ObservedObject private var smbStore = SMBStore.shared
    @ObservedObject private var folderStore = LocalFolderStore.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var pendingFolderRemove: LocalFolder?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        PhotosBrowserView(onPlay: onPlay)
                    } label: {
                        sourceRow("相册", "连接 iPhone 相册，浏览并播放视频",
                                  icon: "photo.on.rectangle.angled")
                    }
                    NavigationLink {
                        DownloadedVideosView(onPlay: onPlay)
                    } label: {
                        sourceRow("下载到本机",
                                  downloads.completedRecords.isEmpty
                                    ? "从资源库下载的视频存这里，离线播放"
                                    : "\(downloads.completedRecords.count) 部已下载"
                                      + (downloads.hasActiveDownloads
                                         ? " · \(downloads.activeCount) 部下载中" : ""),
                                  icon: "arrow.down.circle.fill")
                    }
                }
                if !smbStore.servers.isEmpty {
                    Section("SMB") {
                        ForEach(smbStore.servers) { server in
                            NavigationLink {
                                SMBBrowseView(
                                    config: server,
                                    share: server.share.isEmpty ? nil : server.share,
                                    path: server.path)
                            } label: {
                                sourceRow(server.displayName, server.subtitle,
                                          icon: "server.rack")
                            }
                        }
                    }
                }
                if !folderStore.folders.isEmpty {
                    Section("本机文件夹") {
                        ForEach(folderStore.folders) { folder in
                            NavigationLink {
                                LocalFolderListView(dir: folder.url,
                                                    title: folder.name,
                                                    onPlay: onPlay)
                            } label: {
                                sourceRow(folder.name, "本机文件夹",
                                          icon: "folder.fill")
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    pendingFolderRemove = folder
                                } label: {
                                    Label("移除", systemImage: "trash").foregroundStyle(.red)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("文件")
            .yuankuPageBackground()
            .bottomConfirmationDialog(
                "移除「\(pendingFolderRemove?.name ?? "")」？",
                isPresented: Binding(
                    get: { pendingFolderRemove != nil },
                    set: { if !$0 { pendingFolderRemove = nil } }),
                titleVisibility: .visible) {
                Button("移除", role: .destructive) {
                    if let folder = pendingFolderRemove {
                        folderStore.remove(folder)
                    }
                    pendingFolderRemove = nil
                }
                Button("取消", role: .cancel) { pendingFolderRemove = nil }
            } message: {
                Text("只从文件列表移除，不删除文件夹里的任何文件。")
            }
        }
    }

    private func sourceRow(_ title: String, _ subtitle: String,
                           icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.primary)
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                Text(subtitle).font(.caption)
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)，\(subtitle)")
    }
}

/// Downloaded videos (completed records): cover sidecar,
/// size, subtitle badge when a local track exists. Delete
/// removes only the local copy.
struct DownloadedVideosView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var pendingDelete: DownloadRecord?

    var body: some View {
        Group {
            if downloads.completedRecords.isEmpty {
                ContentUnavailableView {
                    Label("暂无已下载视频", systemImage: "arrow.down.circle")
                } description: {
                    Text("在资源库视频卡片点「下载」，或批量多选后点「下载」，下完存这里离线播放。")
                }
            } else {
                List {
                    ForEach(downloads.completedRecords) { record in
                        Button { play(record) } label: {
                            HStack(spacing: 12) {
                                coverThumb(record)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.title).lineLimit(2)
                                        .foregroundStyle(.primary)
                                    HStack(spacing: 6) {
                                        Text(DownloadManager.sizeText(
                                            record.expectedBytes))
                                        if PregenSubtitleCache.hasLocalTrack(
                                            videoID: "rel:" + record.rel) {
                                            Text("字幕")
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(.black)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(AppTheme.accent,
                                                            in: RoundedRectangle(cornerRadius: 4))
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("已下载视频，\(record.title)")
                        .accessibilityHint("离线播放")
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingDelete = record
                            } label: {
                                Label("删除本机文件", systemImage: "trash").foregroundStyle(.red)
                            }
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                pendingDelete = record
                            } label: {
                                Label("删除本机文件", systemImage: "trash").foregroundStyle(.red)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("下载到本机")
        .yuankuPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .bottomConfirmationDialog("删除本机文件？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible) {
            Button("删除本机文件", role: .destructive) {
                if let record = pendingDelete {
                    downloads.remove(record, deleteFile: true)
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("只删 iPhone 里的副本和封面，服务端原文件和已生成字幕不受影响。")
        }
    }

    @ViewBuilder
    private func coverThumb(_ record: DownloadRecord) -> some View {
        if let cover = downloads.coverURL(for: record),
           let image = UIImage(contentsOfFile: cover.path) {
            Image(uiImage: image)
                .resizable().scaledToFill()
                .frame(width: 72, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
        } else {
            Image(systemName: "play.rectangle.fill")
                .font(.title2).foregroundStyle(.secondary)
                .frame(width: 72, height: 44)
                .accessibilityHidden(true)
        }
    }

    private func play(_ record: DownloadRecord) {
        let list = downloads.completedRecords.map {
            PlaylistItem(url: downloads.fileURL(for: $0),
                         title: $0.title, region: $0.region,
                         rel: $0.rel)
        }
        onPlay(downloads.fileURL(for: record), list)
    }
}

// MARK: - 相册 (build 49: permission only when entered)

/// Build 82 (Scott 2026-12-25 「长按增加重命名
/// 和移动到隐藏」): PhotoKit cannot rename a system
/// Photos original, and replacing it with an exported
/// copy would be destructive. Rename therefore stores
/// a 源库-only display name keyed by localIdentifier.
private enum AlbumAssetDisplayNames {
    static let defaultsKey = "yuanku.albumAssetNames"
    // Assets the user explicitly renamed. A name
    // record can also exist only to carry the
    // category watermark below; those must not show
    // a grid label. Records predating this set were
    // all explicit renames, so first load migrates
    // every existing key into the set.
    static let explicitKey =
        "yuanku.albumAssetExplicitNames.v1"
    // Assets whose original-filename watermark the
    // user manually cleared (设置分类清空 / 移动到
    // 未分类 / 删除分类后无关系). Without this the
    // unchangeable original filename would resurrect
    // the category on the next reload.
    static let suppressedKey =
        "yuanku.albumWatermarkSuppressed.v1"

    static func load() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: defaultsKey)
            as? [String: String] ?? [:]
    }

    static func save(_ names: [String: String]) {
        if names.isEmpty {
            UserDefaults.standard.removeObject(
                forKey: defaultsKey)
        } else {
            UserDefaults.standard.set(names, forKey: defaultsKey)
        }
    }

    static func loadExplicit() -> Set<String> {
        if let stored = UserDefaults.standard
            .array(forKey: explicitKey) as? [String] {
            return Set(stored)
        }
        let migrated = Set(load().keys)
        saveExplicit(migrated)
        return migrated
    }

    static func saveExplicit(_ ids: Set<String>) {
        UserDefaults.standard.set(Array(ids),
                                  forKey: explicitKey)
    }

    static func loadSuppressed() -> Set<String> {
        Set(UserDefaults.standard
            .array(forKey: suppressedKey) as? [String] ?? [])
    }

    static func saveSuppressed(_ ids: Set<String>) {
        if ids.isEmpty {
            UserDefaults.standard.removeObject(
                forKey: suppressedKey)
        } else {
            UserDefaults.standard.set(Array(ids),
                                      forKey: suppressedKey)
        }
    }

    // Build 82 filename watermark (Scott 2026-12-25
    // 「加前缀水印 yky+分类名？」): PhotoKit cannot
    // rename a system original, so the watermark
    // lives in the 源库 display-name record:
    //   yky+分类名+基础名
    //   yky+分类一+yky+分类二+基础名
    // Category names encode % as %25 first, then
    // + as %2B, so parsing on + is unambiguous.
    static func encodeCategory(_ name: String) -> String {
        name.replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "+", with: "%2B")
    }

    static func decodeCategory(_ encoded: String) -> String {
        var out = ""
        var rest = Substring(encoded)
        while let pct = rest.firstIndex(of: "%") {
            out += rest[..<pct]
            let tail = rest[pct...]
            if tail.hasPrefix("%25") {
                out += "%"
                rest = tail.dropFirst(3)
            } else if tail.hasPrefix("%2B") {
                out += "+"
                rest = tail.dropFirst(3)
            } else {
                out += "%"
                rest = tail.dropFirst()
            }
        }
        out += rest
        return out
    }

    /// Split leading yky+ segments off a name.
    /// A trailing segment with no closing + is not
    /// a watermark and stays part of the base name.
    static func parse(_ name: String)
        -> (categories: [String], base: String) {
        var categories: [String] = []
        var rest = name
        while rest.hasPrefix("yky+") {
            let tail = rest.dropFirst(4)
            guard let plus = tail.firstIndex(of: "+")
            else { break }
            let encoded = String(tail[..<plus])
            guard !encoded.isEmpty else { break }
            categories.append(decodeCategory(encoded))
            rest = String(tail[tail.index(after: plus)...])
        }
        return (categories, rest)
    }

    static func compose(categories: [String],
                        base: String) -> String {
        categories
            .map { "yky+\(encodeCategory($0))+" }
            .joined() + base
    }
}

/// Build 82 (Scott 2026-12-25 「怎么增加分类的」):
/// iOS has one flat system Hidden album with no
/// sub-albums, so categories live only in 源库.
/// A category is a stable UUID + name + order; the
/// relation map is [asset localIdentifier:
/// [category UUID string]]. Moving an asset out of
/// Hidden keeps its relations, so moving it back
/// restores its categories. Nothing here changes
/// the system Photos library structure.
/// One presentation slot for both album sheets.
/// Two sibling .sheet modifiers on the same List can
/// swallow each other in SwiftUI (Scott 2026-12-25:
/// 「选择移动到不能选择分类到哪」), so 设置分类 and
/// 移动到 share a single item-based sheet.
private enum AlbumCategorySheet: String, Identifiable {
    case categoryPicker
    case moveDestination
    var id: String { rawValue }
}

private struct HiddenAlbumCategory: Codable,
    Identifiable, Equatable {
    var id: UUID
    var name: String
    var order: Int
}

private enum HiddenAlbumCategories {
    static let categoriesKey =
        "yuanku.hiddenAlbumCategories.v1"
    static let relationsKey =
        "yuanku.hiddenAlbumCategoryRelations.v1"

    static func loadCategories() -> [HiddenAlbumCategory] {
        guard let data = UserDefaults.standard.data(
            forKey: categoriesKey),
              let decoded = try? JSONDecoder().decode(
                [HiddenAlbumCategory].self, from: data)
        else { return [] }
        return decoded.sorted {
            if $0.order != $1.order {
                return $0.order < $1.order
            }
            return $0.name.localizedStandardCompare($1.name)
                == .orderedAscending
        }
    }

    static func saveCategories(
        _ categories: [HiddenAlbumCategory]) {
        if categories.isEmpty {
            UserDefaults.standard.removeObject(
                forKey: categoriesKey)
        } else if let data = try? JSONEncoder().encode(
            categories) {
            UserDefaults.standard.set(data,
                                      forKey: categoriesKey)
        }
    }

    static func loadRelations() -> [String: [String]] {
        // JSON first (build 85 log: categories survived
        // but relation keys read back empty, so known-
        // hidden recovery had no IDs). Legacy dictionary
        // values may bridge as NSArray/NSString or a
        // single string; parse every shape instead of a
        // strict cast that silently drops all relations.
        if let data = UserDefaults.standard.data(
            forKey: relationsKey + ".json"),
           let decoded = try? JSONDecoder().decode(
            [String: [String]].self, from: data) {
            return decoded.filter { !$0.value.isEmpty }
        }
        guard let raw = UserDefaults.standard.dictionary(
            forKey: relationsKey) else { return [:] }
        var out: [String: [String]] = [:]
        for (key, value) in raw {
            if let list = value as? [String] {
                out[key] = list
            } else if let list = value as? [Any] {
                out[key] = list.compactMap { $0 as? String }
            } else if let single = value as? String {
                out[key] = [single]
            }
        }
        return out.filter { !$0.value.isEmpty }
    }

    static func saveRelations(
        _ relations: [String: [String]]) {
        let cleaned = relations.filter { !$0.value.isEmpty }
        if cleaned.isEmpty {
            UserDefaults.standard.removeObject(
                forKey: relationsKey)
            UserDefaults.standard.removeObject(
                forKey: relationsKey + ".json")
        } else {
            UserDefaults.standard.set(cleaned,
                                      forKey: relationsKey)
            if let data = try? JSONEncoder().encode(cleaned) {
                UserDefaults.standard.set(
                    data, forKey: relationsKey + ".json")
            }
        }
    }
}

/// Session cache so re-entering 相册 paints the last
/// grids immediately while a background reload runs.
/// Counts also persist (numbers only) for first launch.
private enum AlbumAssetCache {
    static var visible: [PHAsset] = []
    static var hidden: [PHAsset] = []
    static var hasLoaded = false
    static var stems: [String: String] = [:]
    static var addedDocs: [URL] = []
    static var vaultItems: [HiddenVaultItem] =
        HiddenVault.load()
}

/// Keep-alive album session (Scott build 86: entering
/// 相册 still flashed). NavigationLink push/pop
/// recreates PhotosBrowserView and every @State in
/// it, so first paint depended on cache re-seeding,
/// display limits reset to 120, hidden/category
/// selection reset and onAppear normalization moved
/// chips. Flash-relevant state now lives in this
/// shared session: re-entering paints the exact last
/// grids/counts/expansion synchronously, reload only
/// replaces grids whose ID order actually changed.
/// Playback gate (Scott 2026-12-26 相册按需加载):
/// while the player is up, album thumbnail / remark /
/// reload work pauses so it cannot compete with
/// picture + subtitle audio for CPU/IO/connections.
enum AlbumWorkGate {
    private static let lock = NSLock()
    private static var pausedFlag = false
    static var paused: Bool {
        lock.lock(); defer { lock.unlock() }
        return pausedFlag
    }
    static func setPaused(_ v: Bool) {
        lock.lock(); pausedFlag = v; lock.unlock()
        AppLog.write("photos", "album work paused=\(v)")
    }
}

private final class AlbumSession: ObservableObject {
    static let shared = AlbumSession()
    /// On-demand album (Scott 2026-12-26): leaving
    /// 相册 releases grids + thumbnail caches instead
    /// of keep-alive residency; re-entry reloads.
    /// Counts persist (numbers only) for first paint.
    func release() {
        assets = []; hiddenAssets = []
        addedDocs = []; vaultItems = []
        unresolvedHiddenIDs = []
        hasLoaded = false; loading = false
        displayLimit = 120; hiddenDisplayLimit = 120
        AlbumAssetCache.visible = []
        AlbumAssetCache.hidden = []
        AlbumAssetCache.addedDocs = []
        AlbumAssetCache.vaultItems = []
        AlbumAssetCache.stems = [:]
        AlbumAssetCache.hasLoaded = false
        PhotoAssetCell.clearThumbnailCache()
        AddedVideoThumbnail.clearThumbnailCache()
        AppLog.write("photos", "album session released (on-demand)")
    }
    @Published var status: PHAuthorizationStatus =
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var assets: [PHAsset] = AlbumAssetCache.visible
    @Published var hiddenAssets: [PHAsset] =
        AlbumAssetCache.hidden
    @Published var hasLoaded = AlbumAssetCache.hasLoaded
    @Published var loading = false
    @Published var cachedVisibleCount =
        UserDefaults.standard.integer(
            forKey: "yuanku.albumCachedVisibleCount")
    @Published var cachedHiddenCount =
        UserDefaults.standard.integer(
            forKey: "yuanku.albumCachedHiddenCount")
    @Published var displayLimit = 120
    @Published var hiddenDisplayLimit = 120
    @Published var addedDocs: [URL] =
        AlbumAssetCache.addedDocs
    @Published var gridExpanded = true
    @Published var hiddenExpanded = false
    @Published var selectedCategory: String?
    @Published var unresolvedHiddenIDs: [String] = []
    @Published var vaultItems: [HiddenVaultItem] =
        AlbumAssetCache.vaultItems
}

/// IDs this app itself hid. PhotoKit list fetches
/// (includeHiddenAssets + smartAlbumAllHidden) can
/// both return 0 for a video that is still hidden
/// (Scott log 2026-12-25 19:03: videos=570 hidden=0
/// fetchedHidden=0 collectionHidden=0, after the
/// same video showed hidden=1 via the optimistic
/// move). Persisting the IDs lets reload fetch them
/// back by localIdentifier across relaunches.
private enum KnownHiddenAssets {
    private static let key = "yuanku.hiddenAlbumAssetIDs.v1"
    static func load() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }
    static func save(_ ids: Set<String>) {
        if ids.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(Array(ids), forKey: key)
        }
    }
}


/// Hidden vault (build 89 local, Scott 2026-12-26
/// 「隐藏不可见」): system-hidden videos are not
/// reliably fetchable by PhotoKit (build 88: known
/// IDs=2, by-ID fetched=0, placeholder only), so
/// 隐藏相册 is now a 源库 sandbox vault. Moving a
/// video to hidden exports the original bytes to
/// Documents/HiddenVault (streamed PHAssetResource
/// copy, size-verified, thumbnail saved beside it)
/// and only then hides the Photos original; the
/// vault file is what the grid shows and plays, so
/// playback never depends on fetching a hidden
/// asset. Categories/watermark/display-name records
/// keep keying on the asset localIdentifier (the
/// vault item id), so existing relations carry over
/// unchanged. System-hidden videos that PhotoKit
/// still cannot fetch stay as placeholders with an
/// instruction to unhide them in Photos; once they
/// reappear in the visible fetch they are imported
/// into the vault automatically and re-hidden.
private struct HiddenVaultItem: Codable,
    Identifiable, Equatable {
    var id: String
    var fileName: String
    var thumbName: String?
    var originalFilename: String
    var duration: Double
    var addedAt: Date
    var fileURL: URL {
        HiddenVault.dir.appendingPathComponent(fileName)
    }
    var thumbURL: URL? {
        thumbName.map {
            HiddenVault.dir.appendingPathComponent($0)
        }
    }
    var originalStem: String {
        (originalFilename as NSString)
            .deletingPathExtension
    }
}

private enum HiddenVault {
    static var dir: URL {
        LocalFilesView.docsDir()
            .appendingPathComponent("HiddenVault")
    }
    private static var indexURL: URL {
        dir.appendingPathComponent("index.json")
    }
    static func ensureDir() {
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.protectionKey:
                FileProtectionType.completeUnlessOpen],
            ofItemAtPath: dir.path)
    }
    static func load() -> [HiddenVaultItem] {
        ensureDir()
        guard let data = try? Data(contentsOf: indexURL),
              let items = try? JSONDecoder().decode(
                [HiddenVaultItem].self, from: data)
        else { return [] }
        // Drop records whose file vanished (manual
        // sandbox cleanup) instead of showing dead
        // cells; relations stay for re-import.
        return items.filter {
            FileManager.default.fileExists(
                atPath: $0.fileURL.path)
        }.sorted { $0.addedAt > $1.addedAt }
    }
    static func save(_ items: [HiddenVaultItem]) {
        ensureDir()
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: indexURL,
                            options: .atomic)
        }
    }
    /// localIdentifier contains "/" and other path
    /// hazards; hash it for the on-disk name.
    static func fileStem(for id: String) -> String {
        SHA256.hash(data: Data(id.utf8))
            .map { String(format: "%02x", $0) }
            .joined().prefix(32).description
    }
    private static func fileSize(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey])
            .fileSize).map(Int64.init) ?? -1
    }
    /// Export the original video bytes + a thumbnail
    /// into the vault. Throws without leaving a
    /// partial file; the caller only hides/relates
    /// after this succeeds. An existing same-size
    /// file is reused (re-import after unhide).
    static func importAsset(_ asset: PHAsset)
        async throws -> HiddenVaultItem {
        ensureDir()
        let resources = PHAssetResource
            .assetResources(for: asset)
        guard let resource = resources.first(where: {
            $0.type == .fullSizeVideo
        }) ?? resources.first(where: {
            $0.type == .video
        }) else {
            throw NSError(domain: "HiddenVault", code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "找不到原视频资源"])
        }
        let ext = (resource.originalFilename as NSString)
            .pathExtension.lowercased()
        let stem = fileStem(for: asset.localIdentifier)
        let fileName = ext.isEmpty
            ? stem : "\(stem).\(ext)"
        let dest = dir.appendingPathComponent(fileName)
        let expected = (resource.value(forKey: "fileSize")
            as? NSNumber)?.int64Value ?? -1
        let fm = FileManager.default
        if !(fm.fileExists(atPath: dest.path)
             && expected > 0
             && fileSize(dest) == expected) {
            let tmp = dir.appendingPathComponent(
                stem + ".partial")
            try? fm.removeItem(at: tmp)
            fm.createFile(atPath: tmp.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tmp)
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            do {
                try await withCheckedThrowingContinuation {
                    (cont: CheckedContinuation<Void, Error>) in
                    PHAssetResourceManager.default()
                        .requestData(
                            for: resource, options: options,
                            dataReceivedHandler: { data in
                                try? handle.write(
                                    contentsOf: data)
                            },
                            completionHandler: { error in
                                if let error {
                                    cont.resume(
                                        throwing: error)
                                } else {
                                    cont.resume()
                                }
                            })
                }
            } catch {
                try? handle.close()
                try? fm.removeItem(at: tmp)
                throw error
            }
            try? handle.close()
            if expected > 0, fileSize(tmp) != expected {
                try? fm.removeItem(at: tmp)
                throw NSError(domain: "HiddenVault",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey:
                        "导出文件大小不一致"])
            }
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: tmp, to: dest)
        }
        try? fm.setAttributes(
            [.protectionKey:
                FileProtectionType.completeUnlessOpen],
            ofItemAtPath: dest.path)
        // Thumbnail beside the video so the grid
        // paints from disk without PhotoKit.
        var thumbName: String?
        let thumbURL = dir.appendingPathComponent(
            stem + ".jpg")
        if fm.fileExists(atPath: thumbURL.path) {
            thumbName = thumbURL.lastPathComponent
        } else if let image = await requestThumbnail(
            asset),
                  let jpeg = image.jpegData(
                    compressionQuality: 0.8) {
            try? jpeg.write(to: thumbURL,
                            options: .atomic)
            try? fm.setAttributes(
                [.protectionKey:
                    FileProtectionType.completeUnlessOpen],
                ofItemAtPath: thumbURL.path)
            thumbName = thumbURL.lastPathComponent
        }
        AppLog.write("photos",
            "vault imported bytes=\(fileSize(dest)) thumb=\(thumbName != nil)")
        return HiddenVaultItem(
            id: asset.localIdentifier,
            fileName: fileName, thumbName: thumbName,
            originalFilename: resource.originalFilename,
            duration: asset.duration, addedAt: Date())
    }
    private static func requestThumbnail(
        _ asset: PHAsset) async -> UIImage? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { cont in
            var resumed = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 360,
                                   height: 360),
                contentMode: .aspectFill,
                options: options) { image, _ in
                guard !resumed else { return }
                resumed = true
                cont.resume(returning: image)
            }
        }
    }
    static func removeFiles(_ item: HiddenVaultItem) {
        try? FileManager.default.removeItem(
            at: item.fileURL)
        if let thumb = item.thumbURL {
            try? FileManager.default.removeItem(at: thumb)
        }
    }
}


/// 备注写进视频文件 (Scott 2026-12-26「备注信息写
/// 到视频里」): remark lives in the video file's
/// comment/description metadata, not only in 源库
/// records. Album assets: export original bytes,
/// passthrough-export a copy carrying the remark,
/// create the replacement asset (creation date /
/// location / favourite / hidden preserved), then
/// delete the old asset; any failure before the
/// replacement exists leaves the original untouched.
/// Local/vault files: passthrough copy replaces the
/// file in place. Reading prefers file metadata;
/// the 源库 display-name record is only a cache.
enum VideoRemarkMetadata {
    private static func isRemarkItem(
        _ item: AVMetadataItem) -> Bool {
        let id = item.identifier?.rawValue.lowercased() ?? ""
        let key = (item.key as? String)?.lowercased() ?? ""
        return id.contains("comment")
            || id.contains("description")
            || key.contains("comment")
            || key.contains("description")
    }
    static func read(from asset: AVAsset) async -> String? {
        let items = (try? await asset.load(.metadata)) ?? []
        let common = (try? await asset.load(.commonMetadata)) ?? []
        for item in items + common where isRemarkItem(item) {
            if let value = try? await item.load(.stringValue),
               !value.trimmingCharacters(
                   in: .whitespacesAndNewlines).isEmpty {
                return value.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            }
        }
        return nil
    }
    static func read(url: URL) async -> String? {
        await read(from: AVURLAsset(url: url))
    }
    static func read(asset: PHAsset) async -> String? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .fastFormat
        let av: AVAsset? = await withCheckedContinuation { cont in
            var resumed = false
            PHImageManager.default().requestAVAsset(
                forVideo: asset, options: options) { av, _, _ in
                guard !resumed else { return }
                resumed = true
                cont.resume(returning: av)
            }
        }
        guard let av else { return nil }
        return await read(from: av)
    }
    private static func remarkItems(
        _ remark: String) -> [AVMetadataItem] {
        guard !remark.isEmpty else { return [] }
        let desc = AVMutableMetadataItem()
        desc.keySpace = .common
        desc.key = AVMetadataKey.commonKeyDescription as NSString
        desc.value = remark as NSString
        let comment = AVMutableMetadataItem()
        comment.keySpace = .quickTimeMetadata
        comment.key = "comment" as NSString
        comment.value = remark as NSString
        return [desc, comment]
    }
    /// Passthrough copy with remark metadata; no
    /// re-encode. Throws (original untouched) when
    /// the container/codec cannot passthrough.
    static func writeCopy(
        src: URL, remark: String) async throws -> URL {
        let asset = AVURLAsset(url: src)
        guard let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough)
        else {
            throw NSError(domain: "VideoRemark", code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "此视频格式不支持无损写入备注"])
        }
        let ext = src.pathExtension.lowercased()
        let outExt = ["mp4", "m4v"].contains(ext) ? ext : "mov"
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "yuanku-remark-\(UUID().uuidString).\(outExt)")
        let existing = (try? await asset.load(.metadata)) ?? []
        session.metadata = existing.filter {
            !isRemarkItem($0)
        } + remarkItems(remark)
        session.outputURL = dest
        session.outputFileType = outExt == "mov" ? .mov : .mp4
        session.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { cont.resume() }
        }
        guard session.status == .completed,
              FileManager.default.fileExists(atPath: dest.path)
        else {
            try? FileManager.default.removeItem(at: dest)
            throw session.error ?? NSError(
                domain: "VideoRemark", code: 2,
                userInfo: [NSLocalizedDescriptionKey:
                    "写入备注失败"])
        }
        // Verify the remark actually landed in the file.
        let landed = await read(url: dest)
        guard (landed ?? "") == remark else {
            try? FileManager.default.removeItem(at: dest)
            throw NSError(domain: "VideoRemark", code: 3,
                userInfo: [NSLocalizedDescriptionKey:
                    "备注未写入视频文件，已保留原件"])
        }
        return dest
    }
    static func writeInPlace(
        url: URL, remark: String) async throws {
        let copy = try await writeCopy(src: url, remark: remark)
        defer { try? FileManager.default.removeItem(at: copy) }
        let attrs = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        _ = try FileManager.default.replaceItemAt(
            url, withItemAt: copy)
        if let date = attrs?[.modificationDate] as? Date {
            try? FileManager.default.setAttributes(
                [.modificationDate: date],
                ofItemAtPath: url.path)
        }
    }
    /// Export the Photos original bytes to a temp file.
    private static func exportOriginal(
        _ asset: PHAsset) async throws -> URL {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: {
            $0.type == .fullSizeVideo
        }) ?? resources.first(where: { $0.type == .video })
        else {
            throw NSError(domain: "VideoRemark", code: 4,
                userInfo: [NSLocalizedDescriptionKey:
                    "找不到原视频资源"])
        }
        let ext = (resource.originalFilename as NSString)
            .pathExtension.lowercased()
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "yuanku-remark-src-\(UUID().uuidString)"
                + (ext.isEmpty ? "" : ".\(ext)"))
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(
                for: resource, toFile: dest, options: options) {
                error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }
        return dest
    }
    /// Replace an album asset with a remark-carrying
    /// copy. Returns the new localIdentifier. The old
    /// asset is deleted only after the replacement is
    /// created; failure before that keeps the original.
    static func replaceAsset(
        _ asset: PHAsset, remark: String) async throws -> String {
        let src = try await exportOriginal(asset)
        defer { try? FileManager.default.removeItem(at: src) }
        let copy = try await writeCopy(src: src, remark: remark)
        defer { try? FileManager.default.removeItem(at: copy) }
        var newID: String?
        try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest
                    .creationRequestForAssetFromVideo(atFileURL: copy)
                request?.creationDate = asset.creationDate
                request?.location = asset.location
                request?.isFavorite = asset.isFavorite
                request?.isHidden = asset.isHidden
                newID = request?.placeholderForCreatedAsset?
                    .localIdentifier
            } completionHandler: { success, error in
                if success, newID != nil { cont.resume() }
                else {
                    cont.resume(throwing: error ?? NSError(
                        domain: "VideoRemark", code: 5,
                        userInfo: [NSLocalizedDescriptionKey:
                            "创建带备注的副本失败，原件保留"]))
                }
            }
        }
        guard let newID else {
            throw NSError(domain: "VideoRemark", code: 5,
                userInfo: [NSLocalizedDescriptionKey:
                    "创建带备注的副本失败，原件保留"])
        }
        // Replacement exists; now delete the old asset.
        try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(
                    [asset] as NSArray)
            } completionHandler: { success, error in
                if success { cont.resume() }
                else {
                    cont.resume(throwing: error ?? NSError(
                        domain: "VideoRemark", code: 6,
                        userInfo: [NSLocalizedDescriptionKey:
                            "备注已写入新副本，但删除原件未完成，相册里会有两份"]))
                }
            }
        }
        return newID
    }
}

/// Tap + 0.45s long-press without a Button. Build 84
/// (Scott 2026-12-25 19:03 log): long-pressing album
/// index 17 twice played it directly, no menu -- a
/// Button inside a List row (grid nested in the row,
/// swipeActions on added rows) lets the List/Button
/// press handling swallow the simultaneous
/// LongPressGesture, and the release then fires the
/// Button action. A plain content shape with tap +
/// simultaneous long-press has no Button/List press
/// recognizer competing; scroll movement past
/// maximumDistance cancels the long press, and the
/// suppress window stops the release tap playing.
private struct AlbumPressModifier: ViewModifier {
    var onTap: () -> Void
    /// Long-press reports the pressed cell's global
    /// frame so the menu anchors at the finger/cell
    /// instead of the screen bottom (Scott: 长按选项
    /// 不跟手).
    var onLongPress: ((CGRect) -> Void)?
    @State private var suppressTapUntil = Date.distantPast
    @State private var cellFrame: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            cellFrame =
                                geo.frame(in: .global)
                        }
                        .onChange(
                            of: geo.frame(in: .global)) {
                            _, frame in
                            cellFrame = frame
                        }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard Date() >= suppressTapUntil else {
                    AppLog.write("photos",
                        "album tap suppressed after long press")
                    return
                }
                onTap()
            }
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45,
                                 maximumDistance: 14)
                    .onEnded { _ in
                        guard let onLongPress else { return }
                        suppressTapUntil =
                            Date().addingTimeInterval(0.6)
                        UINotificationFeedbackGenerator()
                            .notificationOccurred(.success)
                        AppLog.write("photos",
                            "album long press fired")
                        onLongPress(cellFrame)
                    })
    }
}

struct PhotosBrowserView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    /// Keep-alive session: grids/counts/expansion
    /// survive push/pop, first paint is synchronous.
    @ObservedObject private var session =
        AlbumSession.shared
    private var status: PHAuthorizationStatus {
        get { session.status }
        nonmutating set { session.status = newValue }
    }
    private var assets: [PHAsset] {
        get { session.assets }
        nonmutating set { session.assets = newValue }
    }
    private var albumHasLoaded: Bool {
        get { session.hasLoaded }
        nonmutating set { session.hasLoaded = newValue }
    }
    private var albumLoading: Bool {
        get { session.loading }
        nonmutating set { session.loading = newValue }
    }
    private var cachedVisibleCount: Int {
        get { session.cachedVisibleCount }
        nonmutating set {
            session.cachedVisibleCount = newValue
        }
    }
    private var cachedHiddenCount: Int {
        get { session.cachedHiddenCount }
        nonmutating set {
            session.cachedHiddenCount = newValue
        }
    }
    private var albumDisplayLimit: Int {
        get { session.displayLimit }
        nonmutating set { session.displayLimit = newValue }
    }
    private var hiddenDisplayLimit: Int {
        get { session.hiddenDisplayLimit }
        nonmutating set {
            session.hiddenDisplayLimit = newValue
        }
    }
    @State private var loadingID: String?
    @State private var errorText = ""
    @State private var changeObserver: PhotosChangeObserver?
    // Build 67 (Scott 2026-12-25: 「我们也用系统选择器呢」):
    // adding videos uses the system PhotosPicker like
    // WeChat -- no limited-library authorization popup.
    // Build 69 (Scott 2026-12-25: 「从相册添加变成直接
    // 播放了，不是添加到源库用户再手动点击播放」):
    // picked videos are added to the 源库 list below and
    // the user taps to play -- never auto-play on add.
    // (Auto-playing straight out of the picker also raced
    // the picker dismissal against the player cover, and
    // translation could not be used; manual play from the
    // list takes the normal local-file pipeline.)
    // Build 70: when the added list is non-empty, the big
    // album empty state contradicts it ("相册里没有视频"
    // above a list of videos) -- hide it.
    // Build 71: system PhotosPicker add, no limited-
    // access popup anywhere on this page. Build 72
    // (Scott 2026-12-25 vetoed the square grid: 「不行改成
    // 左边缩略图 右边信息 向左滑动时是移除 长按删除是
    // 连文件一起删除」): added videos are list rows,
    // large thumbnail left + info right; swipe left =
    // 移除 (record only, file kept); long-press 删除 =
    // delete the 源库 file too. Page is a native List so
    // swipe actions are the system ones.
    @State private var pickingPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importingPicked = false
    private var addedDocs: [URL] {
        get { session.addedDocs }
        nonmutating set { session.addedDocs = newValue }
    }
    @State private var statusSeq = 0
    @State private var pendingDeleteAdded: URL?
    // Build 76: rename + transfer-to-server from the
    // added-list long-press menu.
    @State private var pendingRenameAdded: URL?
    @State private var pendingRemarkAdded: URL?
    @State private var addedRemarkDraft = ""
    /// File-metadata remarks (comment/description),
    /// keyed by asset localIdentifier / vault id /
    /// local path. Preferred over the 源库 record.
    @State private var fileRemarks: [String: String] = [:]
    @State private var renameDraft = ""
    // Build 80: custom long-press menus. SwiftUI
    // contextMenu on a Button row inside List (plus
    // swipeActions) / grid cell inside a List row was
    // unreliable -- long-press swallowed, preview
    // abnormal, delete icon tinted by accent. Long
    // press now opens the bottom sheet menu directly:
    // no filename, rename, red delete.
    @State private var menuAdded: URL?
    @State private var menuAsset: PHAsset?
    // Build 82: snapshot at long-press so the menu's
    // hide/unhide label stays stable while dismissing.
    @State private var menuAssetIsHidden = false
    @State private var pendingRenameAsset: PHAsset?
    @State private var assetRenameDraft = ""
    @State private var assetDisplayNames:
        [String: String] = AlbumAssetDisplayNames.load()
    @State private var assetExplicitNames: Set<String> =
        AlbumAssetDisplayNames.loadExplicit()
    @State private var assetWatermarkSuppressed:
        Set<String> =
        AlbumAssetDisplayNames.loadSuppressed()
    // Original filenames never change; cache stems
    // so watermark recovery on every reload does
    // not re-query PHAssetResource for every asset.
    @State private var originalStemCache:
        [String: String] = AlbumAssetCache.stems
    // Build 82 (Scott 2026-12-25 「相册为什么初始
    // 状态是折叠的」): the album page exists to
    // browse videos, so the main grid starts
    // expanded; the header can still collapse it.
    // Added list remains first when present. Hidden
    // album stays collapsed separately for privacy.
    private var albumGridExpanded: Bool {
        get { session.gridExpanded }
        nonmutating set { session.gridExpanded = newValue }
    }
    // Build 81 (Scott 2026-12-25 「相册能访问隐藏相册吗」
    // 「增加」): hidden smart album, full access only,
    // collapsed entry below the album grid; optional
    // Face ID lock before expanding.
    private var hiddenAssets: [PHAsset] {
        get { session.hiddenAssets }
        nonmutating set { session.hiddenAssets = newValue }
    }
    private var vaultItems: [HiddenVaultItem] {
        get { session.vaultItems }
        nonmutating set { session.vaultItems = newValue }
    }
    private var unresolvedHiddenIDs: [String] {
        get { session.unresolvedHiddenIDs }
        nonmutating set {
            session.unresolvedHiddenIDs = newValue
        }
    }
    // Build 83: PhotoKit hide/unhide can succeed while
    // the smartAlbumAllHidden fetch still returns 0
    // (Scott log 2026-12-25 17:44: hide success, then
    // repeated videos=571 hidden=0). Remember the
    // expected visibility for assets moved in-app
    // until a fetch confirms it, so the grid never
    // loses a just-moved video.
    @State private var pendingVisibilityAssets:
        [String: PHAsset] = [:]
    @State private var pendingVisibilityHidden:
        [String: Bool] = [:]
    @State private var knownHiddenAssetIDs:
        Set<String> = KnownHiddenAssets.load()
    @State private var reloadGeneration = 0
    private var hiddenExpanded: Bool {
        get { session.hiddenExpanded }
        nonmutating set { session.hiddenExpanded = newValue }
    }
    @State private var hiddenUnlocked = false
    @AppStorage("yuanku.hiddenAlbumFaceIDLock")
    private var hiddenFaceIDLock = false
    // Build 82 hidden-album categories (源库-local
    // only). Selection: the sentinel below = 未分类,
    // otherwise a category UUID string. There is no
    // 全部 chip (Scott 2026-12-25): the default is
    // the first custom category, or 未分类 when none
    // exists. Category names render only while the
    // hidden section is expanded (and unlocked when
    // the Face ID lock is on), so a collapsed or
    // locked section never leaks them.
    private static let uncategorizedSelection =
        "__uncategorized__"
    @State private var hiddenCategories:
        [HiddenAlbumCategory] =
        HiddenAlbumCategories.loadCategories()
    @State private var hiddenCategoryRelations:
        [String: [String]] =
        HiddenAlbumCategories.loadRelations()
    private var selectedHiddenCategory: String? {
        get { session.selectedCategory }
        nonmutating set {
            session.selectedCategory = newValue
        }
    }
    /// Global frame of the long-pressed cell; menus
    /// and their move/category sub-panels anchor here.
    @State private var menuAnchor: CGRect = .zero
    @State private var activeAlbumCategorySheet:
        AlbumCategorySheet?
    @State private var creatingCategory = false
    @State private var newCategoryDraft = ""
    @State private var menuCategory: HiddenAlbumCategory?
    @State private var pendingRenameCategory:
        HiddenAlbumCategory?
    @State private var categoryRenameDraft = ""
    @State private var pendingDeleteCategory:
        HiddenAlbumCategory?
    @State private var categoryPickerID: String?
    @State private var menuVaultItem: HiddenVaultItem?
    @State private var pendingRenameVaultItem:
        HiddenVaultItem?
    @State private var importingVaultIDs: Set<String> = []
    @State private var categoryPickerSelection:
        Set<String> = []
    @State private var categoryPickerNewDraft = ""
    @State private var categoryPickerError = ""
    // Build 82 move destination (Scott 2026-12-25
    // 「那移动可以选择移动到？」): single-destination
    // move, distinct from the multi-select 设置分类
    // picker. Snapshot the source hidden state so
    // the sheet options stay stable while presented.
    @State private var moveDestinationAsset: PHAsset?
    @State private var moveDestinationVaultItem:
        HiddenVaultItem?
    @State private var moveDestinationIsHidden = false
    @State private var moveDestinationNewDraft = ""
    @State private var moveDestinationError = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    // Build 63 (Scott 2026-12-24: 「不需要恢复这个功能」):
    // no remove/restore; album shows all system videos.

    var body: some View {
        List {
            // Added list first when present; the main
            // album grid follows and starts expanded.
            addedSection
            if showAlbumContent {
                albumContent
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .transaction { $0.animation = nil }
        .animation(nil, value: albumGridExpanded)
        .animation(nil, value: hiddenExpanded)
        .animation(nil, value: assets.count)
        .animation(nil, value: hiddenAssets.count)
        // Clear the floating tab bar (+ prominent circle)
        // so the last rows/grid row are never under it.
        .contentMargins(.bottom, 128, for: .scrollContent)
        .bottomConfirmationDialog("删除文件？",
            isPresented: Binding(
                get: { pendingDeleteAdded != nil },
                set: { if !$0 { pendingDeleteAdded = nil } }),
            titleVisibility: .visible) {
            Button("删除文件", role: .destructive) {
                if let doc = pendingDeleteAdded {
                    deleteAdded(doc)
                }
                pendingDeleteAdded = nil
            }
            Button("取消", role: .cancel) { pendingDeleteAdded = nil }
        } message: {
            Text("连源库里保存的文件一起删除，不影响相册原件。只想从列表拿掉、保留文件，用左滑「移除」。")
        }
        // Build 72 (Scott 2026-12-25: 「功能键重复」then
        // 「保留➕号」): exactly one add entry on the whole
        // page -- the toolbar "+" at top right. No
        // empty-state add button, no grid trailing + tile,
        // no added-list trailing + row.
        .bottomConfirmationDialog("删除分类？",
            isPresented: Binding(
                get: { pendingDeleteCategory != nil },
                set: { if !$0 { pendingDeleteCategory = nil } }),
            titleVisibility: .visible) {
            Button(role: .destructive) {
                if let category = pendingDeleteCategory {
                    deleteCategory(category)
                }
                pendingDeleteCategory = nil
            } label: {
                Label("删除分类", systemImage: "trash")
                    .foregroundStyle(.red)
            }
            .tint(.red)
            Button("取消", role: .cancel) {
                pendingDeleteCategory = nil
            }
        } message: {
            Text("只删除分类和它与视频的关系，不删除任何视频。没有其他分类的视频会变成未分类。")
        }
        .overlay { albumOptionOverlay }
        .navigationTitle("相册")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    pickingPhotos = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(importingPicked)
                .accessibilityLabel("从相册添加视频")
                .accessibilityHint("选视频添加到源库列表，点行播放")
            }
        }
        .yuankuPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) {
            if importingPicked || errorText.isEmpty == false {
                Text(errorText)
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .yuankuCardBackground(in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    // Above the floating tab bar, not under it.
                    .padding(.bottom, 112)
            }
        }
        .task {
            // Permission is requested only here, when the user
            // actually opens 相册 (Scott 2026-12-24).
            if status == .notDetermined {
                status = await PHPhotoLibrary
                    .requestAuthorization(for: .readWrite)
                AppLog.write("photos", "authorization=\(status.rawValue)")
            }
            UserDefaults.standard.removeObject(forKey: "yuanku.hiddenPhotoAssets.v1")
            // Build 65: observe library changes so videos added
            // to Photos while this page is open (incl. from the
            // empty state after deleting all) appear without
            // leaving/re-entering. Previously no observer and
            // empty state had no refresh -> added videos never
            // showed ("添加失败", no log).
            if changeObserver == nil {
                let obs = PhotosChangeObserver { reload() }
                changeObserver = obs
                PHPhotoLibrary.shared().register(obs)
                AppLog.write("photos", "change observer registered")
            }
            reload()
            refreshAddedDocs()
            refreshVaultItems()
            refreshFileRemarks()
        }
        .onDisappear {
            // Keep-alive: expansion/selection survive
            // leaving. Only the Face ID lock re-collapses
            // hidden for privacy; without the lock the
            // section stays as the user left it (no
            // re-entry jump/flash).
            if hiddenFaceIDLock { hiddenExpanded = false }
            hiddenUnlocked = false
            creatingCategory = false
            menuCategory = nil
            pendingRenameCategory = nil
            pendingDeleteCategory = nil
            categoryPickerID = nil
            moveDestinationAsset = nil
            activeAlbumCategorySheet = nil
            if let changeObserver {
                PHPhotoLibrary.shared().unregisterChangeObserver(changeObserver)
                self.changeObserver = nil
            }
            // On-demand: free grids/thumbs on leave.
            session.release()
            fileRemarks = [:]
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { reload(); refreshAddedDocs(); refreshVaultItems() }
        }
        .refreshable { reload(); refreshAddedDocs(); refreshVaultItems() }
        .onAppear { normalizeHiddenCategorySelection() }
        .onChange(of: hiddenCategories) { _ in
            normalizeHiddenCategorySelection()
        }
        .photosPicker(isPresented: $pickingPhotos,
                      selection: $photoItems,
                      maxSelectionCount: 20, matching: .videos)
        .onChange(of: photoItems) { items in
            guard !items.isEmpty else { return }
            importPicked(items)
        }
    }

    /// False when the album area would be an empty state
    /// contradicting the added list below (build 70);
    /// skipping it entirely avoids an empty List row.
    private var showAlbumContent: Bool {
        switch status {
        case .authorized, .limited:
            return !(assets.isEmpty && !addedDocs.isEmpty)
        case .denied, .restricted:
            return addedDocs.isEmpty
        default:
            return true
        }
    }


    /// Album options use the player's floating frosted
    /// panel (Scott 2026-12-25: long-press / move-to
    /// colours must match; global option style).
    @ViewBuilder
    private var albumOptionOverlay: some View {
        if let asset = menuAsset {
            // Long-press menu anchored at the pressed
            // cell (flips above/below at edges), same
            // frosted option style; move/category
            // sub-panels reuse the same anchor.
            FloatingPanel(
                title: "视频选项",
                maxWidth: 320,
                preferredContentHeight: 232,
                pointAnchor: menuAnchor,
                onClose: { menuAsset = nil }) {
                VStack(spacing: 6) {
                    OptionPanelRow(icon: "pencil",
                                   title: "备注") {
                        assetRenameDraft =
                            displayName(for: asset) ?? ""
                        menuAsset = nil
                        pendingRenameAsset = asset
                    }
                    OptionPanelRow(icon: "folder",
                                   title: "移动到…") {
                        let isHidden = menuAssetIsHidden
                        menuAsset = nil
                        openMoveDestination(
                            asset, isHidden: isHidden)
                    }
                    OptionPanelRow(icon: "tag",
                                   title: "设置分类") {
                        menuAsset = nil
                        openCategoryPicker(asset)
                    }
                    OptionPanelRow(icon: "trash",
                                   title: "删除原视频",
                                   destructive: true) {
                        menuAsset = nil
                        delete(asset)
                    }
                    OptionPanelRow(icon: "xmark",
                                   title: "取消") {
                        menuAsset = nil
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
            }
        } else if let item = menuVaultItem {
            // Vault item menu: same rows/order as the
            // album asset menu; delete removes the
            // vault video (and the Photos original
            // when PhotoKit can still fetch it).
            FloatingPanel(
                title: "视频选项",
                maxWidth: 320,
                preferredContentHeight: 232,
                pointAnchor: menuAnchor,
                onClose: { menuVaultItem = nil }) {
                VStack(spacing: 6) {
                    OptionPanelRow(icon: "pencil",
                                   title: "备注") {
                        assetRenameDraft =
                            displayName(forID: item.id) ?? ""
                        menuVaultItem = nil
                        pendingRenameVaultItem = item
                    }
                    OptionPanelRow(icon: "folder",
                                   title: "移动到…") {
                        menuVaultItem = nil
                        openMoveDestination(item)
                    }
                    OptionPanelRow(icon: "tag",
                                   title: "设置分类") {
                        menuVaultItem = nil
                        openCategoryPicker(id: item.id)
                    }
                    OptionPanelRow(icon: "trash",
                                   title: "删除视频",
                                   destructive: true) {
                        menuVaultItem = nil
                        deleteVaultItem(item)
                    }
                    OptionPanelRow(icon: "xmark",
                                   title: "取消") {
                        menuVaultItem = nil
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
            }
        } else if let doc = menuAdded {
            FloatingPanel(
                title: "视频选项",
                maxWidth: 320,
                preferredContentHeight: 188,
                pointAnchor: menuAnchor,
                onClose: { menuAdded = nil }) {
                VStack(spacing: 6) {
                    OptionPanelRow(icon: "pencil",
                                   title: "备注") {
                        let doc = doc
                        menuAdded = nil
                        Task { @MainActor in
                            addedRemarkDraft =
                                await VideoRemarkMetadata
                                    .read(url: doc) ?? ""
                            pendingRemarkAdded = doc
                        }
                    }
                    OptionPanelRow(icon: "pencil",
                                   title: "重命名") {
                        renameDraft = doc
                            .deletingPathExtension()
                            .lastPathComponent
                        menuAdded = nil
                        pendingRenameAdded = doc
                    }
                    OptionPanelRow(icon: "trash",
                                   title: "删除文件",
                                   destructive: true) {
                        menuAdded = nil
                        pendingDeleteAdded = doc
                    }
                    OptionPanelRow(icon: "xmark",
                                   title: "取消") {
                        menuAdded = nil
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
            }
        } else if let category = menuCategory {
            FloatingPanel(
                title: "分类选项",
                maxWidth: 320,
                preferredContentHeight: 144,
                pointAnchor: menuAnchor,
                onClose: { menuCategory = nil }) {
                VStack(spacing: 6) {
                    OptionPanelRow(icon: "pencil",
                                   title: "重命名分类") {
                        categoryRenameDraft = category.name
                        menuCategory = nil
                        pendingRenameCategory = category
                    }
                    OptionPanelRow(icon: "trash",
                                   title: "删除分类",
                                   destructive: true) {
                        menuCategory = nil
                        pendingDeleteCategory = category
                    }
                    OptionPanelRow(icon: "xmark",
                                   title: "取消") {
                        menuCategory = nil
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
            }
        } else if let sheet = activeAlbumCategorySheet {
            FloatingPanel(
                title: sheet == .categoryPicker
                    ? "设置分类" : "移动到",
                maxWidth: 360,
                preferredContentHeight: min(
                    460, 176 + CGFloat(
                        hiddenCategories.count) * 50),
                pointAnchor: menuAnchor,
                onClose: {
                    activeAlbumCategorySheet = nil
                    categoryPickerID = nil
                    moveDestinationAsset = nil
                    moveDestinationVaultItem = nil
                }) {
                if sheet == .categoryPicker {
                    categoryPickerSheet
                } else {
                    moveDestinationSheet
                }
            }
        } else if pendingRenameAdded != nil {
            albumTextPanel(
                title: "重命名", placeholder: "新名称",
                text: $renameDraft,
                message: "保留原扩展名，只改源库里的文件。",
                onCancel: { pendingRenameAdded = nil },
                onSave: {
                    if let doc = pendingRenameAdded {
                        renameAdded(doc, to: renameDraft)
                    }
                    pendingRenameAdded = nil
                })
        } else if pendingRemarkAdded != nil {
            albumTextPanel(
                title: "备注", placeholder: "备注（可清空）",
                text: $addedRemarkDraft,
                message: "备注会直接写入这个视频文件的 comment/description 元数据。清空保存移除备注。",
                onCancel: { pendingRemarkAdded = nil },
                onSave: {
                    if let doc = pendingRemarkAdded {
                        saveAddedRemark(
                            doc, to: addedRemarkDraft)
                    }
                    pendingRemarkAdded = nil
                })
        } else if pendingRenameAsset != nil {
            albumTextPanel(
                title: "备注", placeholder: "备注（可清空）",
                text: $assetRenameDraft,
                message: "备注会写入视频文件的 comment/description 元数据：导出带备注的副本替换相册原件（保留创建时间/位置），失败保留原件。清空保存移除备注。",
                onCancel: { pendingRenameAsset = nil },
                onSave: {
                    if let asset = pendingRenameAsset {
                        saveAssetDisplayName(
                            asset, to: assetRenameDraft)
                    }
                    pendingRenameAsset = nil
                })
        } else if pendingRenameVaultItem != nil {
            albumTextPanel(
                title: "备注", placeholder: "备注（可清空）",
                text: $assetRenameDraft,
                message: "备注会写入保险箱视频文件的 comment/description 元数据。清空保存移除备注。",
                onCancel: { pendingRenameVaultItem = nil },
                onSave: {
                    if let item = pendingRenameVaultItem {
                        saveVaultDisplayName(
                            item, to: assetRenameDraft)
                    }
                    pendingRenameVaultItem = nil
                })
        } else if creatingCategory {
            albumTextPanel(
                title: "新建分类", placeholder: "分类名称",
                text: $newCategoryDraft,
                message: "分类只保存在源库保险箱里。",
                onCancel: {
                    creatingCategory = false
                    newCategoryDraft = ""
                },
                onSave: {
                    if let category = createCategory(
                        named: newCategoryDraft) {
                        selectedHiddenCategory =
                            category.id.uuidString
                    }
                    creatingCategory = false
                    newCategoryDraft = ""
                })
        } else if pendingRenameCategory != nil {
            albumTextPanel(
                title: "重命名分类", placeholder: "分类名称",
                text: $categoryRenameDraft,
                message: "只改源库里的分类名称，不影响视频。",
                onCancel: { pendingRenameCategory = nil },
                onSave: {
                    if let category = pendingRenameCategory {
                        renameCategory(
                            category, to: categoryRenameDraft)
                    }
                    pendingRenameCategory = nil
                })
        }
    }

    private func albumTextPanel(
        title: String, placeholder: String,
        text: Binding<String>, message: String,
        onCancel: @escaping () -> Void,
        onSave: @escaping () -> Void) -> some View {
        FloatingPanel(title: title, maxWidth: 360,
                      preferredContentHeight: 216,
                      pointAnchor: menuAnchor,
                      onClose: onCancel) {
            VStack(alignment: .leading, spacing: 10) {
                TextField(placeholder, text: text)
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(
                        AppTheme.cardSecondaryBackground(
                            colorScheme),
                        in: RoundedRectangle(cornerRadius: 14))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                OptionPanelRow(icon: "checkmark",
                               title: "保存",
                               selected: true,
                               action: onSave)
                OptionPanelRow(icon: "xmark",
                               title: "取消",
                               action: onCancel)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 14)
        }
    }

    private func albumNewCategoryRow(
        placeholder: String, text: Binding<String>,
        buttonTitle: String, error: String,
        action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "plus")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 26)
                TextField(placeholder, text: text)
                    .textInputAutocapitalization(.never)
                    .frame(minHeight: 44)
                Button(buttonTitle, action: action)
                    .fontWeight(.semibold)
                    .foregroundStyle(AppTheme.accent)
                    .frame(minHeight: 44)
                    .disabled(text.wrappedValue
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                        .isEmpty)
            }
            .padding(.horizontal, 12)
            .background(
                AppTheme.cardSecondaryBackground(colorScheme),
                in: RoundedRectangle(cornerRadius: 14))
            if !error.isEmpty {
                Text(error).font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private var albumContent: some View {
        switch status {
        case .authorized, .limited:
            if assets.isEmpty, !addedDocs.isEmpty {
                // Build 70/71: no big empty state above the
                // added list; toolbar + is the add entry.
                EmptyView()
            } else if assets.isEmpty,
                      albumLoading || !albumHasLoaded {
                VStack(spacing: 12) {
                    ProgressView("正在读取相册…")
                    if cachedVisibleCount > 0 {
                        Text("相册（\(cachedVisibleCount)）")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 340)
            } else if assets.isEmpty {
                ContentUnavailableView {
                    Label("相册里没有视频", systemImage: "photo.on.rectangle")
                } description: {
                    Text(status == .limited
                         ? "当前是受限访问，只显示你允许的照片。点右上角 + 从相册添加视频到源库，添加后点列表播放，不用改权限。"
                         : "相册里暂时没有可播放的视频。点右上角 + 从相册添加视频到源库，添加后点列表播放。")
                } actions: {
                    Button("刷新相册") {
                        AppLog.write("photos", "manual refresh")
                        reload()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, minHeight: 340)
            } else {
                // Authorized album grid. When the added
                // list also shows below, label this one
                // 相册; the toolbar + is the only add
                // entry (no trailing + tile).
                VStack(alignment: .leading, spacing: 10) {
                    // Header toggles the grid; build 82
                    // starts expanded for direct browsing.
                    Button {
                        albumGridExpanded.toggle()
                    } label: {
                        HStack {
                            Text("相册（\(assets.count)）")
                                .font(.headline)
                            Spacer()
                            Image(systemName: albumGridExpanded
                                  ? "chevron.up" : "chevron.down")
                                .font(.subheadline.weight(.semibold))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.top, 18)
                    if !albumGridExpanded {
                        Text("点开浏览相册视频，或点右上角 + 添加到源库后点列表播放。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                    }
                    if albumGridExpanded {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 3),
                                        GridItem(.flexible(), spacing: 3),
                                        GridItem(.flexible(), spacing: 3)],
                              spacing: 3) {
                    ForEach(Array(assets.prefix(albumDisplayLimit)), id: \.localIdentifier) { asset in
                        PhotoAssetCell(asset: asset,
                                       displayName: displayName(for: asset),
                                       loading: loadingID == asset.localIdentifier,
                                       onTap: { play(asset, in: assets) },
                                       onLongPress: { frame in
                                           menuAnchor = frame
                                           menuAsset = asset
                                           // Grid context, not
                                           // asset.isHidden: a
                                           // just-moved asset
                                           // object can lag.
                                           menuAssetIsHidden = false
                                       })
                        .onAppear {
                            if asset.localIdentifier
                                == assets.prefix(
                                    albumDisplayLimit).last?
                                    .localIdentifier,
                               albumDisplayLimit < assets.count {
                                albumDisplayLimit += 120
                            }
                        }
                    }
                    }
                    .padding(3)
                    }
                }
            }
        case .denied, .restricted:
            if !addedDocs.isEmpty {
                // Added list below is the whole page; no
                // permission empty state. Toolbar + adds.
                EmptyView()
            } else {
            ContentUnavailableView {
                Label("没有相册权限", systemImage: "photo.badge.exclamationmark")
            } description: {
                Text("浏览相册网格需要相册权限；也可以点右上角 + 从相册添加视频到源库，不用授权，添加后点列表播放。")
            } actions: {
                Button("去系统设置") {
                    if let url = URL(string: UIApplication
                        .openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, minHeight: 340)
            }
        default:
            ProgressView("正在连接相册…")
                .frame(maxWidth: .infinity, minHeight: 340)
        }
    }

    /// Hidden vault section: grid reads the sandbox
    /// vault (Documents/HiddenVault), not the system
    /// hidden album PhotoKit cannot reliably fetch.
    /// Collapsed by default; optional Face ID lock
    /// gates expand. Unresolved system-hidden IDs
    /// (build 88 placeholder) keep counting, with
    /// the unhide-in-Photos instruction; they import
    /// into the vault automatically once visible.
    @ViewBuilder
    private var hiddenSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    toggleHidden()
                } label: {
                    HStack {
                        Image(systemName: "eye.slash")
                            .font(.subheadline.weight(.semibold))
                        Text("隐藏相册（\(albumHasLoaded || !vaultItems.isEmpty || !unresolvedHiddenIDs.isEmpty ? vaultItems.count + unresolvedHiddenIDs.count : cachedHiddenCount)）")
                            .font(.headline)
                        Spacer()
                        Image(systemName: hiddenExpanded
                              ? "chevron.up" : "chevron.down")
                            .font(.subheadline.weight(.semibold))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button {
                    toggleHiddenLock()
                } label: {
                    Image(systemName: hiddenFaceIDLock
                          ? "lock.fill" : "lock.open")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(hiddenFaceIDLock
                    ? "关闭隐藏相册 Face ID 锁"
                    : "开启隐藏相册 Face ID 锁")
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            if !hiddenExpanded {
                Text(hiddenFaceIDLock
                     ? "已开启 Face ID 锁，点开验证后浏览保险箱视频。"
                     : "保险箱视频保存在源库里，点开浏览；点锁图标可开启 Face ID 锁。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            } else {
                // Category bar only inside the expanded
                // (and, when locked, verified) section.
                hiddenCategoryBar
                if !importingVaultIDs.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在导入保险箱…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                }
                if vaultItems.isEmpty,
                   unresolvedHiddenIDs.isEmpty,
                   albumLoading || !albumHasLoaded {
                    ProgressView("正在读取隐藏相册…")
                        .padding(.horizontal, 16)
                } else if filteredVaultItems.isEmpty {
                    Text(unresolvedHiddenIDs.isEmpty
                         ? "隐藏相册里没有视频。长按主相册视频选「移动到…」可移入保险箱。"
                         : "这个分类里还没有保险箱视频。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 3),
                                    GridItem(.flexible(), spacing: 3),
                                    GridItem(.flexible(), spacing: 3)],
                          spacing: 3) {
                    ForEach(Array(filteredVaultItems.prefix(hiddenDisplayLimit)),
                            id: \.id) { item in
                        VaultVideoCell(
                            item: item,
                            displayName:
                                displayName(forID: item.id),
                            onTap: {
                                playVault(item,
                                    in: filteredVaultItems)
                            },
                            onLongPress: { frame in
                                menuAnchor = frame
                                menuVaultItem = item
                            })
                        .onAppear {
                            if item.id
                                == filteredVaultItems.prefix(
                                    hiddenDisplayLimit).last?.id,
                               hiddenDisplayLimit
                                < filteredVaultItems.count {
                                hiddenDisplayLimit += 120
                            }
                        }
                    }
                }
                .padding(3)
                }
                if !unresolvedHiddenIDs.isEmpty {
                    Text("有 \(unresolvedHiddenIDs.count) 个系统隐藏视频暂时读不到（分类记录还在）。请在照片 App 的「隐藏」相册里取消隐藏，回到源库会自动导入保险箱。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
            }
        }
    }

    // MARK: - Build 82 hidden-album categories

    /// Category IDs that still exist, in category
    /// order, for one asset. Stale IDs (category
    /// deleted elsewhere) never count as categorized.
    private func validCategoryIDs(
        forID id: String) -> [String] {
        let assigned = Set(
            hiddenCategoryRelations[id] ?? [])
        return hiddenCategories
            .map { $0.id.uuidString }
            .filter { assigned.contains($0) }
    }

    private func validCategoryIDs(
        for asset: PHAsset) -> [String] {
        validCategoryIDs(forID: asset.localIdentifier)
    }

    /// Counts cover vault items plus unresolved
    /// system-hidden IDs: their relations survived
    /// (build 88 screenshot showed 采访 0 while two
    /// categorized videos sat as placeholders).
    private func hiddenCategoryCount(
        _ category: HiddenAlbumCategory) -> Int {
        let id = category.id.uuidString
        let vault = vaultItems.filter {
            validCategoryIDs(forID: $0.id).contains(id)
        }.count
        let unresolved = unresolvedHiddenIDs.filter {
            validCategoryIDs(forID: $0).contains(id)
        }.count
        return vault + unresolved
    }

    private var uncategorizedHiddenCount: Int {
        vaultItems.filter {
            validCategoryIDs(forID: $0.id).isEmpty
        }.count + unresolvedHiddenIDs.filter {
            validCategoryIDs(forID: $0).isEmpty
        }.count
    }

    private var defaultHiddenCategorySelection: String {
        hiddenCategories.first?.id.uuidString
            ?? Self.uncategorizedSelection
    }

    /// Keep selection on a visible chip: first
    /// category by default, 未分类 when no category
    /// exists, and fall back the same way when the
    /// selected category is deleted.
    private func normalizeHiddenCategorySelection() {
        guard let selected = selectedHiddenCategory,
              selected == Self.uncategorizedSelection
                || hiddenCategories.contains(
                    where: { $0.id.uuidString == selected })
        else {
            selectedHiddenCategory =
                defaultHiddenCategorySelection
            return
        }
    }

    private var filteredVaultItems: [HiddenVaultItem] {
        let selected = selectedHiddenCategory
            ?? defaultHiddenCategorySelection
        if selected == Self.uncategorizedSelection {
            return vaultItems.filter {
                validCategoryIDs(forID: $0.id).isEmpty
            }
        }
        return vaultItems.filter {
            validCategoryIDs(forID: $0.id)
                .contains(selected)
        }
    }

    @ViewBuilder
    private var hiddenCategoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                hiddenCategoryChip(
                    title: "未分类",
                    count: uncategorizedHiddenCount,
                    selected: selectedHiddenCategory
                        == Self.uncategorizedSelection) {
                    selectedHiddenCategory =
                        Self.uncategorizedSelection
                }
                ForEach(Array(hiddenCategories)) { category in
                    hiddenCategoryChip(
                        title: category.name,
                        count: hiddenCategoryCount(category),
                        selected: selectedHiddenCategory
                            == category.id.uuidString,
                        onLongPress: { frame in
                            menuAnchor = frame
                            menuCategory = category
                        }) {
                        selectedHiddenCategory =
                            category.id.uuidString
                    }
                }
                Button {
                    newCategoryDraft = ""
                    creatingCategory = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.subheadline.weight(.semibold))
                        Text("分类")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(AppTheme.accent)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(
                        AppTheme.cardSecondaryBackground(colorScheme),
                        in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新建分类")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
    }

    private func hiddenCategoryChip(
        title: String, count: Int, selected: Bool,
        onLongPress: ((CGRect) -> Void)? = nil,
        action: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text("\(count)")
                .font(.caption.weight(.semibold))
                .opacity(0.75)
        }
        .foregroundStyle(selected
                         ? AppTheme.accent : Color.primary)
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(selected
                    ? Color.panelSelection
                    : AppTheme.cardSecondaryBackground(colorScheme),
                    in: Capsule())
        .modifier(AlbumPressModifier(
            onTap: action, onLongPress: onLongPress))
        .accessibilityLabel("\(title)，\(count) 个隐藏视频")
        .accessibilityHint(onLongPress == nil
                           ? "筛选隐藏视频"
                           : "筛选隐藏视频，长按备注或删除分类")
    }

    @ViewBuilder
    private var categoryPickerSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("选择分类（可多选）")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                if hiddenCategories.isEmpty {
                    Text("还没有分类，在下面新建一个。")
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 44)
                        .padding(.horizontal, 12)
                } else {
                    ForEach(Array(hiddenCategories)) { category in
                        let id = category.id.uuidString
                        let checked = categoryPickerSelection
                            .contains(id)
                        OptionPanelRow(
                            icon: "folder",
                            title: category.name,
                            trailing: "\(hiddenCategoryCount(category))",
                            selected: checked) {
                            if checked {
                                categoryPickerSelection.remove(id)
                            } else {
                                categoryPickerSelection.insert(id)
                            }
                            categoryPickerError = ""
                        }
                    }
                }
                Text("分类只保存在源库保险箱里。这里可多选；「移动到…」是单目的地，移动后只属于所选分类。主相册视频设置分类不会自动移入保险箱。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                albumNewCategoryRow(
                    placeholder: "新建分类",
                    text: $categoryPickerNewDraft,
                    buttonTitle: "创建",
                    error: categoryPickerError) {
                    if let category = createCategory(
                        named: categoryPickerNewDraft,
                        onError: { categoryPickerError = $0 }) {
                        categoryPickerSelection.insert(
                            category.id.uuidString)
                        categoryPickerNewDraft = ""
                        categoryPickerError = ""
                    }
                }
                OptionPanelRow(icon: "checkmark",
                               title: "保存",
                               selected: true) {
                    saveCategoryPicker()
                }
                OptionPanelRow(icon: "xmark",
                               title: "取消") {
                    activeAlbumCategorySheet = nil
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 14)
        }
    }

    /// Move destination: single-destination move.
    /// From the main album: export into the vault
    /// (uncategorized or one category), then hide
    /// the Photos original. From the vault: one
    /// category (relation only), out to the Photos
    /// album, or out to 已添加到源库 (relations kept,
    /// moving back restores them). Multi-category
    /// tagging stays in 设置分类.
    private var moveDestinationSheet: some View {
        let currentIDs = moveDestinationVaultItem.map {
            validCategoryIDs(forID: $0.id)
        } ?? moveDestinationAsset.map {
            validCategoryIDs(for: $0)
        } ?? []
        return ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("选择目的地")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                OptionPanelRow(
                    icon: "tray",
                    title: moveDestinationIsHidden
                        ? "未分类" : "隐藏保险箱（未分类）",
                    subtitle: moveDestinationIsHidden
                        && currentIDs.isEmpty ? "当前" : nil,
                    trailing: "\(uncategorizedHiddenCount)",
                    selected: moveDestinationIsHidden
                        && currentIDs.isEmpty) {
                    if moveDestinationIsHidden {
                        moveHiddenAssetToUncategorized()
                    } else {
                        moveToDestination(nil)
                    }
                }
                ForEach(Array(hiddenCategories)) { category in
                    let id = category.id.uuidString
                    OptionPanelRow(
                        icon: "folder",
                        title: category.name,
                        subtitle: moveDestinationIsHidden
                            && currentIDs.contains(id)
                            ? "当前" : nil,
                        trailing: "\(hiddenCategoryCount(category))",
                        selected: moveDestinationIsHidden
                            && currentIDs.contains(id)) {
                        if moveDestinationIsHidden {
                            if let item =
                                moveDestinationVaultItem {
                                moveVaultItem(item,
                                              to: category)
                            } else if let asset =
                                moveDestinationAsset {
                                moveHiddenAsset(asset, to: category)
                            }
                        } else {
                            moveToDestination(category)
                        }
                    }
                }
                if moveDestinationIsHidden {
                    OptionPanelRow(icon: "eye",
                                   title: "移出到相册") {
                        moveOutOfHidden()
                    }
                    if moveDestinationVaultItem != nil {
                        OptionPanelRow(
                            icon: "tray.and.arrow.up",
                            title: "移出到已添加到源库") {
                            moveVaultItemToAddedList()
                        }
                    }
                }
                Text(moveDestinationIsHidden
                     ? "移动到分类后只属于该分类；需要多个分类用「设置分类」。移出会保留分类，下次移回自动恢复。"
                     : "移动会先把原视频导出到源库保险箱，再隐藏相册原件；移动后只属于所选分类，需要多个分类用「设置分类」。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                albumNewCategoryRow(
                    placeholder: "新建分类并移动",
                    text: $moveDestinationNewDraft,
                    buttonTitle: "移动",
                    error: moveDestinationError) {
                    createAndMoveToNewCategory()
                }
                OptionPanelRow(icon: "xmark",
                               title: "取消") {
                    activeAlbumCategorySheet = nil
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 14)
        }
    }

    private func cleanedCategoryName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
    }

    private func categoryNameTaken(
        _ name: String,
        excluding excludedID: UUID? = nil) -> Bool {
        hiddenCategories.contains {
            $0.id != excludedID
                && $0.name.localizedCaseInsensitiveCompare(name)
                    == .orderedSame
        }
    }

    @discardableResult
    private func createCategory(
        named raw: String,
        onError: ((String) -> Void)? = nil)
        -> HiddenAlbumCategory? {
        let name = cleanedCategoryName(raw)
        func fail(_ message: String) -> HiddenAlbumCategory? {
            if let onError { onError(message) }
            else { showStatus(message) }
            return nil
        }
        guard !name.isEmpty else {
            return fail("分类名称不能为空")
        }
        guard !categoryNameTaken(name) else {
            return fail("已有同名分类")
        }
        let category = HiddenAlbumCategory(
            id: UUID(), name: name,
            order: (hiddenCategories.map(\.order).max() ?? -1) + 1)
        hiddenCategories.append(category)
        HiddenAlbumCategories.saveCategories(hiddenCategories)
        AppLog.write("photos",
            "hidden category created total=\(hiddenCategories.count)")
        return category
    }

    private func renameCategory(
        _ category: HiddenAlbumCategory, to raw: String) {
        let name = cleanedCategoryName(raw)
        guard !name.isEmpty else {
            showStatus("分类名称不能为空")
            return
        }
        guard !categoryNameTaken(name,
                                 excluding: category.id)
        else {
            showStatus("已有同名分类")
            return
        }
        guard let index = hiddenCategories.firstIndex(
            where: { $0.id == category.id }) else { return }
        hiddenCategories[index].name = name
        HiddenAlbumCategories.saveCategories(hiddenCategories)
        // Watermark segments carry the category name,
        // so every related asset rewrites its record.
        syncWatermarks(forAssetIDs:
            assetIDsRelated(toCategoryID:
                category.id.uuidString))
        AppLog.write("photos", "hidden category renamed")
        showStatus("已重命名分类")
    }

    private func deleteCategory(
        _ category: HiddenAlbumCategory) {
        let id = category.id.uuidString
        let affected = assetIDsRelated(toCategoryID: id)
        hiddenCategories.removeAll { $0.id == category.id }
        // Relations only: no video is deleted, and a
        // video left with no other category becomes
        // uncategorized.
        for key in Array(hiddenCategoryRelations.keys) {
            hiddenCategoryRelations[key]?.removeAll { $0 == id }
            if hiddenCategoryRelations[key]?.isEmpty == true {
                hiddenCategoryRelations.removeValue(forKey: key)
            }
        }
        HiddenAlbumCategories.saveCategories(hiddenCategories)
        HiddenAlbumCategories.saveRelations(
            hiddenCategoryRelations)
        // An original filename still carrying the
        // deleted category's watermark must not
        // recreate it on reload.
        suppressOriginalWatermark(forAssetIDs: affected)
        syncWatermarks(forAssetIDs: affected)
        if selectedHiddenCategory == id {
            selectedHiddenCategory =
                defaultHiddenCategorySelection
        }
        AppLog.write("photos",
            "hidden category deleted total=\(hiddenCategories.count)")
        showStatus("已删除分类")
    }

    private func openCategoryPicker(_ asset: PHAsset) {
        recoverWatermarkCategories(for: [asset])
        openCategoryPicker(id: asset.localIdentifier)
    }

    private func openCategoryPicker(id: String) {
        func present() {
            categoryPickerSelection = Set(
                validCategoryIDs(forID: id))
            categoryPickerNewDraft = ""
            categoryPickerError = ""
            categoryPickerID = id
            activeAlbumCategorySheet = .categoryPicker
            AppLog.write("photos",
                "category picker presented categories=\(hiddenCategories.count)")
        }
        // The picker lists category names, so with
        // the Face ID lock on it needs the same
        // verification as expanding the hidden
        // section -- including from the main album.
        if hiddenFaceIDLock && !hiddenUnlocked {
            authenticateHidden { ok in
                if ok {
                    hiddenUnlocked = true
                    present()
                }
            }
        } else {
            present()
        }
    }

    private func saveCategoryPicker() {
        guard let id = categoryPickerID else { return }
        let ordered = hiddenCategories
            .map { $0.id.uuidString }
            .filter { categoryPickerSelection.contains($0) }
        if ordered.isEmpty {
            hiddenCategoryRelations.removeValue(forKey: id)
        } else {
            hiddenCategoryRelations[id] =
                ordered
        }
        HiddenAlbumCategories.saveRelations(
            hiddenCategoryRelations)
        if !ordered.isEmpty {
            knownHiddenAssetIDs.insert(id)
            KnownHiddenAssets.save(knownHiddenAssetIDs)
        }
        if ordered.isEmpty {
            suppressOriginalWatermark(forAssetIDs: [id])
        } else {
            clearWatermarkSuppression(forID: id)
        }
        syncWatermark(forID: id)
        activeAlbumCategorySheet = nil
        categoryPickerID = nil
        AppLog.write("photos",
            "asset categories saved count=\(ordered.count)")
        showStatus(ordered.isEmpty
                   ? "已清除分类" : "已设置分类")
    }


    private func openMoveDestination(_ asset: PHAsset,
                                     isHidden: Bool) {
        func present() {
            recoverWatermarkCategories(for: [asset])
            moveDestinationIsHidden = isHidden
            moveDestinationNewDraft = ""
            moveDestinationError = ""
            moveDestinationAsset = asset
            moveDestinationVaultItem = nil
            activeAlbumCategorySheet = .moveDestination
            AppLog.write("photos",
                "move destination presented hidden=\(isHidden) categories=\(hiddenCategories.count)")
        }
        // The sheet lists category names, so with the
        // Face ID lock on it needs the same
        // verification as expanding the hidden
        // section -- including from the main album.
        if hiddenFaceIDLock && !hiddenUnlocked {
            authenticateHidden { ok in
                if ok {
                    hiddenUnlocked = true
                    present()
                }
            }
        } else {
            present()
        }
    }

    private func openMoveDestination(
        _ item: HiddenVaultItem) {
        func present() {
            moveDestinationIsHidden = true
            moveDestinationNewDraft = ""
            moveDestinationError = ""
            moveDestinationAsset = nil
            moveDestinationVaultItem = item
            activeAlbumCategorySheet = .moveDestination
            AppLog.write("photos",
                "move destination presented vault=true categories=\(hiddenCategories.count)")
        }
        if hiddenFaceIDLock && !hiddenUnlocked {
            authenticateHidden { ok in
                if ok {
                    hiddenUnlocked = true
                    present()
                }
            }
        } else {
            present()
        }
    }

    /// Single-destination relation: exactly one
    /// category, or none for 未分类.
    private func setMoveRelation(id: String,
                                 categoryID: String?) {
        if let categoryID {
            hiddenCategoryRelations[id] = [categoryID]
        } else {
            hiddenCategoryRelations.removeValue(forKey: id)
        }
        HiddenAlbumCategories.saveRelations(
            hiddenCategoryRelations)
        if categoryID != nil {
            knownHiddenAssetIDs.insert(id)
            KnownHiddenAssets.save(knownHiddenAssetIDs)
        }
        if categoryID == nil {
            suppressOriginalWatermark(forAssetIDs: [id])
        } else {
            clearWatermarkSuppression(forID: id)
        }
        syncWatermark(forID: id)
    }

    private func setMoveRelation(_ asset: PHAsset,
                                 categoryID: String?) {
        setMoveRelation(id: asset.localIdentifier,
                        categoryID: categoryID)
    }

    /// Main album -> Hidden (uncategorized when
    /// category is nil). The relation changes only
    /// after PhotoKit confirms the hide, so a failed
    /// or cancelled move leaves categories untouched.
    private func moveToDestination(
        _ category: HiddenAlbumCategory?) {
        guard let asset = moveDestinationAsset,
              !moveDestinationIsHidden else { return }
        activeAlbumCategorySheet = nil
        setHidden(
            asset, hidden: true,
            successStatus: category.map {
                "已移动到「\($0.name)」"
            } ?? "已移动到隐藏相册（未分类）",
            onSuccess: {
                setMoveRelation(
                    asset,
                    categoryID: category?.id.uuidString)
                AppLog.write("photos",
                    "asset moved destination categorized=\(category != nil)")
            })
    }

    /// Hidden -> one category: relation only, the
    /// asset stays hidden.
    private func moveHiddenAsset(
        _ asset: PHAsset, to category: HiddenAlbumCategory) {
        setMoveRelation(asset,
                        categoryID: category.id.uuidString)
        activeAlbumCategorySheet = nil
        AppLog.write("photos",
            "asset moved destination categorized=true")
        showStatus("已移动到「\(category.name)」")
    }

    /// Hidden -> 未分类: relation only, stays hidden.
    private func moveHiddenAssetToUncategorized() {
        guard let asset = moveDestinationAsset,
              moveDestinationIsHidden else { return }
        setMoveRelation(asset, categoryID: nil)
        activeAlbumCategorySheet = nil
        AppLog.write("photos",
            "asset moved destination categorized=false")
        showStatus("已移动到未分类")
    }

    /// Hidden -> main album. Relations are kept, so
    /// moving back later restores the categories.
    private func moveOutOfHidden() {
        guard let asset = moveDestinationAsset,
              moveDestinationIsHidden else { return }
        activeAlbumCategorySheet = nil
        setHidden(asset, hidden: false,
                  successStatus: "已移出隐藏相册")
    }

    private func createAndMoveToNewCategory() {
        guard let asset = moveDestinationAsset else { return }
        guard let category = createCategory(
            named: moveDestinationNewDraft,
            onError: { moveDestinationError = $0 })
        else { return }
        moveDestinationNewDraft = ""
        moveDestinationError = ""
        if moveDestinationIsHidden {
            moveHiddenAsset(asset, to: category)
        } else {
            activeAlbumCategorySheet = nil
            setHidden(
                asset, hidden: true,
                successStatus: "已移动到「\(category.name)」",
                onSuccess: {
                    setMoveRelation(
                        asset,
                        categoryID: category.id.uuidString)
                    AppLog.write("photos",
                        "asset moved destination categorized=true")
                },
                onFailure: {
                    // The move did not happen, so the
                    // just-created empty category goes
                    // away again instead of lingering.
                    removeCategorySilently(category)
                })
        }
    }

    private func removeCategorySilently(
        _ category: HiddenAlbumCategory) {
        let id = category.id.uuidString
        let affected = assetIDsRelated(toCategoryID: id)
        hiddenCategories.removeAll { $0.id == category.id }
        for key in Array(hiddenCategoryRelations.keys) {
            hiddenCategoryRelations[key]?.removeAll { $0 == id }
            if hiddenCategoryRelations[key]?.isEmpty == true {
                hiddenCategoryRelations.removeValue(forKey: key)
            }
        }
        HiddenAlbumCategories.saveCategories(hiddenCategories)
        HiddenAlbumCategories.saveRelations(
            hiddenCategoryRelations)
        syncWatermarks(forAssetIDs: affected)
        if selectedHiddenCategory == id {
            selectedHiddenCategory =
                defaultHiddenCategorySelection
        }
    }

    private func toggleHidden() {
        if hiddenExpanded {
            hiddenExpanded = false
            return
        }
        if hiddenFaceIDLock && !hiddenUnlocked {
            authenticateHidden { ok in
                if ok {
                    hiddenUnlocked = true
                    hiddenExpanded = true
                }
            }
        } else {
            hiddenExpanded = true
        }
    }

    private func toggleHiddenLock() {
        if hiddenFaceIDLock {
            // Turning the lock off requires auth first.
            if hiddenUnlocked {
                hiddenFaceIDLock = false
            } else {
                authenticateHidden { ok in
                    if ok {
                        hiddenUnlocked = true
                        hiddenFaceIDLock = false
                    }
                }
            }
        } else {
            hiddenFaceIDLock = true
            hiddenExpanded = false
            hiddenUnlocked = false
            AppLog.write("photos", "hidden faceid lock on")
        }
    }

    private func authenticateHidden(
        _ done: @escaping (Bool) -> Void) {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(
            .deviceOwnerAuthentication, error: &err) else {
            errorText = "此设备无法使用 Face ID / 密码验证"
            done(false)
            return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication,
                           localizedReason: "解锁隐藏相册") {
            ok, _ in
            Task { @MainActor in
                AppLog.write("photos",
                    "hidden auth ok=\(ok)")
                if !ok { errorText = "验证未通过" }
                done(ok)
            }
        }
    }

    /// Videos added from the picker (Documents root, where
    /// picker imports land), newest first. Build 72
    /// (Scott 2026-12-25 vetoed the 2-column grid: 「不行
    /// 改成左边缩略图 右边信息 向左滑动时是移除 长按删除
    /// 是连文件一起删除」): list rows, large 16:9 frame
    /// thumbnail left, name/size/duration right. Swipe
    /// left = 移除: only the list record goes (persisted
    /// hidden-doc record, survives relaunch), the
    /// Documents file is kept; re-adding the same video
    /// from the picker unhides it (import paths call
    /// unhideDoc), so no invisible orphan. Long-press =
    /// name/size plus red 删除, which deletes the 源库
    /// file itself after confirmation -- never the
    /// Photos original. Tap plays manually (playlist =
    /// all added videos); adding never auto-plays
    /// (build 69).
    @ViewBuilder
    private var addedSection: some View {
        if !addedDocs.isEmpty {
            Section {
                ForEach(addedDocs, id: \.self) { doc in
                    AddedVideoRow(doc: doc, remark: fileRemarks[doc.path], onTap: {
                        AppLog.write("photos",
                            "added manual play name=\(doc.lastPathComponent)")
                        onPlay(doc, addedDocs.map {
                            PlaylistItem(url: $0,
                                         title: fileRemarks[$0.path] ?? $0.lastPathComponent)
                        })
                    }, onLongPress: { frame in
                        menuAnchor = frame
                        menuAdded = doc
                    })
                    .listRowInsets(EdgeInsets(top: 6, leading: 16,
                                              bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .trailing,
                                  allowsFullSwipe: false) {
                        // Swipe left = 移除 record only;
                        // the file stays in Documents.
                        Button {
                            removeAdded(doc)
                        } label: {
                            Label("移除", systemImage: "minus.circle")
                        }
                        .tint(.orange)
                    }
                }
            } header: {
                Text("已添加到源库")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .textCase(nil)
                    .padding(.vertical, 6)
                    // Plain-list headers stick while
                    // scrolling; page colour stops rows
                    // showing through behind the title.
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                    .background(
                        AppTheme.pageBackground(colorScheme))
            }
        }
    }

    /// Swipe-left 移除: hide the list record only, keep
    /// the Documents file. Reuses the persisted hidden-doc
    /// set (UserDefaults, relKey = path relative to
    /// Documents) that refreshAddedDocs/listDocs already
    /// filter on, so it survives relaunch; re-adding the
    /// same video unhides it in the import paths.
    private func removeAdded(_ doc: URL) {
        var hidden = LocalFilesView.hiddenDocs()
        hidden.insert(LocalFilesView.relKey(doc))
        LocalFilesView.saveHiddenDocs(hidden)
        AppLog.write("photos",
            "added removed record only, file kept name=\(doc.lastPathComponent)")
        errorText = "已移除，文件仍保留在源库；重新从相册添加可恢复显示"
        statusSeq += 1
        let seq = statusSeq
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if seq == statusSeq { errorText = "" }
        }
        refreshAddedDocs()
    }


    /// Build 76 rename: local Documents file only,
    /// extension preserved, no overwrite.
    private func renameAdded(_ doc: URL, to raw: String) {
        let stem = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        guard !stem.isEmpty else { return }
        let ext = doc.pathExtension
        let dest = doc.deletingLastPathComponent()
            .appendingPathComponent(
                ext.isEmpty ? stem : "\(stem).\(ext)")
        guard dest != doc else { return }
        guard !FileManager.default.fileExists(atPath: dest.path)
        else {
            errorText = "已有同名文件，未改名"
            return
        }
        do {
            try FileManager.default.moveItem(at: doc, to: dest)
            LocalFilesView.unhideDoc(doc)
            errorText = "已重命名"
            AppLog.write("photos", "added renamed")
        } catch {
            errorText = "重命名失败"
            AppLog.write("photos", "added rename failed")
        }
        refreshAddedDocs()
    }

    private func refreshAddedDocs() {
        let dir = LocalFilesView.docsDir()
        let hidden = LocalFilesView.hiddenDocs()
        let items = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let refreshed = items
            .filter {
                videoExts.contains($0.pathExtension.lowercased())
                    && !hidden.contains(LocalFilesView.relKey($0))
            }
            .sorted {
                let a = (try? $0.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let b = (try? $1.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return a > b
            }
        if refreshed != addedDocs { addedDocs = refreshed }
        AlbumAssetCache.addedDocs = addedDocs
    }

    private func deleteAdded(_ doc: URL) {
        do {
            try FileManager.default.removeItem(at: doc)
            LocalFilesView.unhideDoc(doc)
            AppLog.write("photos",
                "added deleted name=\(doc.lastPathComponent)")
        } catch {
            errorText = "删除失败：\(doc.lastPathComponent)"
            AppLog.write("photos",
                "added delete failed name=\(doc.lastPathComponent)")
        }
        refreshAddedDocs()
    }

    /// Build 69 (Scott 2026-12-25: 「添加到源库用户再
    /// 手动点击播放」): picker selection is imported into
    /// Documents (fast original copy when the asset is
    /// fetchable, system export under limited access) and
    /// appears in 已添加到源库 above; it does NOT auto-play.
    /// Manual play from the list then takes the normal
    /// local-file playback + realtime translation pipeline
    /// (auto-playing out of the picker raced its dismissal
    /// against the player cover and translation was unusable).
    private func importPicked(_ items: [PhotosPickerItem]) {
        guard !importingPicked else { return }
        importingPicked = true
        statusSeq += 1
        errorText = "正在添加 \(items.count) 个相册视频到源库…"
        AppLog.write("photos",
                     "picker add start count=\(items.count)")
        Task {
            let t0 = Date()
            // Import up to 3 concurrently, preserving the
            // picker's selection order.
            var resolved = [URL?](repeating: nil, count: items.count)
            await withTaskGroup(of: (Int, URL?).self) { group in
                var iterator = Array(items.enumerated()).makeIterator()
                func enqueueNext() {
                    guard let (index, item) = iterator.next() else { return }
                    group.addTask {
                        do {
                            if let url = try await LocalFilesView
                                .importOriginal(item) {
                                return (index, url)
                            }
                            let url = try await item.loadTransferable(
                                type: ImportedMovie.self)?.url
                            return (index, url)
                        } catch {
                            AppLog.write("photos",
                                "picker add item failed error=\(error.localizedDescription)")
                            return (index, nil)
                        }
                    }
                }
                for _ in 0..<min(3, items.count) { enqueueNext() }
                for await (index, url) in group {
                    resolved[index] = url
                    enqueueNext()
                }
            }
            let added = resolved.compactMap { $0 }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            await MainActor.run {
                importingPicked = false
                photoItems = []
                refreshAddedDocs()
                AppLog.write("photos",
                    "picker add done count=\(added.count) ms=\(ms) autoplay=false")
                if added.isEmpty {
                    errorText = "添加失败（详见日志）"
                } else {
                    errorText = "已添加到源库 \(added.count) 个视频，点列表播放"
                    let seq = statusSeq
                    Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: 3_500_000_000)
                        if seq == statusSeq { errorText = "" }
                    }
                }
            }
        }
    }

    /// Publish one reload phase on the main actor.
    /// Returns false for a stale generation.
    @discardableResult
    private func applyReload(
        visible: [PHAsset], hidden: [PHAsset],
        generation: Int, phase: String,
        totalCount: Int, fetchedHiddenCount: Int,
        collectionCount: Int, collectionHiddenCount: Int,
        fetchMs: Int, knownHiddenRecovered: Int = 0,
        pruneKnownHiddenIDs: Set<String> = [],
        unresolvedHiddenIDs: [String] = []) -> Bool {
        guard generation == reloadGeneration else {
            AppLog.write("photos",
                "stale reload dropped gen=\(generation) phase=\(phase)")
            return false
        }
        let byCreationDesc: (PHAsset, PHAsset) -> Bool = {
            ($0.creationDate ?? .distantPast)
                > ($1.creationDate ?? .distantPast)
        }
        var visibleResult = visible
        var hiddenResult = hidden
        for (id, expectedHidden) in Array(
            pendingVisibilityHidden) {
            let inHidden = hiddenResult.contains {
                $0.localIdentifier == id
            }
            let inVisible = visibleResult.contains {
                $0.localIdentifier == id
            }
            if (expectedHidden && inHidden)
                || (!expectedHidden && inVisible) {
                pendingVisibilityHidden
                    .removeValue(forKey: id)
                pendingVisibilityAssets
                    .removeValue(forKey: id)
                continue
            }
            guard let asset =
                pendingVisibilityAssets[id]
                ?? visibleResult.first(where: {
                    $0.localIdentifier == id
                })
                ?? hiddenResult.first(where: {
                    $0.localIdentifier == id
                })
            else { continue }
            visibleResult.removeAll {
                $0.localIdentifier == id
            }
            hiddenResult.removeAll {
                $0.localIdentifier == id
            }
            if expectedHidden {
                hiddenResult.append(asset)
            } else {
                visibleResult.append(asset)
            }
            AppLog.write("photos",
                "pending visibility applied hidden=\(expectedHidden)")
        }
        // An asset recovered by known ID must not
        // also stay in the main grid.
        let hiddenIDs = Set(hiddenResult.map {
            $0.localIdentifier
        })
        visibleResult.removeAll {
            hiddenIDs.contains($0.localIdentifier)
        }
        visibleResult.sort(by: byCreationDesc)
        hiddenResult.sort(by: byCreationDesc)
        // Persist every hidden ID we have ever
        // confirmed (fetch, known-ID recovery, or
        // optimistic move) so a later fetch returning
        // hidden=0 cannot lose it again; prune only
        // IDs a by-ID fetch proved visible again.
        // Never visible-prune: a categorized/watermark
        // ID appearing in the visible fetch may be
        // PhotoKit misreporting a still-hidden asset
        // (build 85: knownHiddenIDs fell to 0 and the
        // video vanished from both grids). Only an
        // explicit in-app unhide/delete removes an ID.
        _ = pruneKnownHiddenIDs
        // Entry must not flash: phase=main can briefly
        // know fewer hidden assets than the cached grid;
        // keep cached hidden until hidden-union confirms.
        if phase == "main", albumHasLoaded,
           hiddenResult.count < hiddenAssets.count {
            let have = Set(hiddenResult.map(\.localIdentifier))
            hiddenResult += hiddenAssets.filter {
                !have.contains($0.localIdentifier)
            }
            hiddenResult.sort(by: byCreationDesc)
        }
        if visibleResult.isEmpty, albumHasLoaded,
           !assets.isEmpty {
            visibleResult = assets
        }
        knownHiddenAssetIDs.formUnion(hiddenIDs)
        KnownHiddenAssets.save(knownHiddenAssetIDs)
        if assets.map(\.localIdentifier)
            != visibleResult.map(\.localIdentifier) {
            assets = visibleResult
        }
        if hiddenAssets.map(\.localIdentifier)
            != hiddenResult.map(\.localIdentifier) {
            hiddenAssets = hiddenResult
        }
        if !albumHasLoaded { albumHasLoaded = true }
        if albumLoading { albumLoading = false }
        if cachedVisibleCount != visibleResult.count {
            cachedVisibleCount = visibleResult.count
        }
        if cachedHiddenCount != hiddenResult.count {
            cachedHiddenCount = hiddenResult.count
        }
        let unresolved = unresolvedHiddenIDs.filter {
            id in !hiddenResult.contains {
                $0.localIdentifier == id
            }
        }
        if self.unresolvedHiddenIDs != unresolved {
            self.unresolvedHiddenIDs = unresolved
        }
        AlbumAssetCache.visible = visibleResult
        AlbumAssetCache.hidden = hiddenResult
        AlbumAssetCache.hasLoaded = true
        UserDefaults.standard.set(
            visibleResult.count,
            forKey: "yuanku.albumCachedVisibleCount")
        UserDefaults.standard.set(
            hiddenResult.count,
            forKey: "yuanku.albumCachedHiddenCount")
        AppLog.write("photos",
            "videos=\(visibleResult.count) hidden=\(hiddenResult.count) total=\(totalCount) fetchedHidden=\(fetchedHiddenCount) hiddenCollections=\(collectionCount) collectionHidden=\(collectionHiddenCount) knownHiddenRecovered=\(knownHiddenRecovered) knownHiddenIDs=\(knownHiddenAssetIDs.count) pendingVisibility=\(pendingVisibilityHidden.count) fetchMs=\(fetchMs) phase=\(phase)")
        return true
    }

    private func reload() {
        guard !AlbumWorkGate.paused else { return }
        guard status == .authorized || status == .limited else {
            albumLoading = false
            return
        }
        // Background reload over a painted grid must
        // not toggle loading UI (entry flash): only a
        // genuinely empty first load shows progress.
        if assets.isEmpty && !albumHasLoaded {
            albumLoading = true
        }
        reloadGeneration += 1
        let generation = reloadGeneration
        let stemSnapshot = originalStemCache
        // Known hidden IDs from three sources: IDs
        // this app hid (persisted), category relation
        // keys, and watermark display-name records.
        // Relations/watermarks can also name a main-
        // album video categorized before hiding, so
        // recovery below checks isHidden per asset.
        // Re-read persisted sources fresh: @State may
        // predate a relation/watermark write from a
        // previous presentation. Every relation key and
        // watermark key is a known-hidden candidate and
        // is persisted into the known set immediately,
        // so a later visible fetch cannot prune it.
        let freshRelations =
            HiddenAlbumCategories.loadRelations()
        if !freshRelations.isEmpty,
           freshRelations != hiddenCategoryRelations {
            hiddenCategoryRelations = freshRelations
        }
        let freshNames = AlbumAssetDisplayNames.load()
        if !freshNames.isEmpty,
           freshNames != assetDisplayNames {
            assetDisplayNames = freshNames
        }
        var knownIDSnapshot = knownHiddenAssetIDs
        knownIDSnapshot.formUnion(KnownHiddenAssets.load())
        let relationIDs = Set(hiddenCategoryRelations.keys)
        knownIDSnapshot.formUnion(relationIDs)
        var watermarkIDs: Set<String> = []
        for (id, stored) in assetDisplayNames
        where !AlbumAssetDisplayNames
            .parse(stored).categories.isEmpty {
            watermarkIDs.insert(id)
        }
        knownIDSnapshot.formUnion(watermarkIDs)
        if knownIDSnapshot != knownHiddenAssetIDs {
            knownHiddenAssetIDs = knownIDSnapshot
        }
        KnownHiddenAssets.save(knownHiddenAssetIDs)
        AppLog.write("photos",
            "known hidden snapshot total=\(knownIDSnapshot.count) relations=\(relationIDs.count) watermarks=\(watermarkIDs.count)")
        // Phase 1 (main grid first): one includeHidden
        // fetch partitioned by isHidden, published as
        // soon as it lands. Phase 2: smartAlbum union.
        // Phase 3: watermark recovery with stems computed
        // off-main -- PHAssetResource for ~570 assets on
        // the main actor used to block first paint after
        // the fetch, behind a false empty state.
        Task.detached(priority: .userInitiated) {
            let t0 = Date()
            let authorized = PHPhotoLibrary
                .authorizationStatus(for: .readWrite)
                == .authorized
            let options = PHFetchOptions()
            options.includeHiddenAssets = authorized
            options.includeAllBurstAssets = true
            options.sortDescriptors = [
                NSSortDescriptor(key: "creationDate", ascending: false)
            ]
            let result = PHAsset.fetchAssets(with: .video, options: options)
            var visible: [PHAsset] = []
            visible.reserveCapacity(result.count)
            var hiddenByID: [String: PHAsset] = [:]
            result.enumerateObjects { asset, _, _ in
                if authorized && asset.isHidden {
                    hiddenByID[asset.localIdentifier] = asset
                } else {
                    visible.append(asset)
                }
            }
            let fetchedHiddenCount = hiddenByID.count
            // Known-ID recovery: list fetches can miss
            // a still-hidden video entirely (main
            // total drops by one, smartAlbum empty),
            // but fetchAssets(withLocalIdentifiers:)
            // with includeHiddenAssets resolves it.
            var knownHiddenRecovered = 0
            var pruneKnownIDs: Set<String> = []
            if authorized, !knownIDSnapshot.isEmpty {
                // Multi-path known-ID fetch: by-ID alone
                // returned 0 for still-hidden assets
                // (build 87 log fetched=0 wanted=2).
                // Try by-ID, predicate (all media, no
                // .video restriction), smartAlbumAllHidden
                // full scan, and userLibrary scan, all
                // with includeHidden+includeAllBurst.
                var knownFound: [String: PHAsset] = [:]
                func knownOpts() -> PHFetchOptions {
                    let o = PHFetchOptions()
                    o.includeHiddenAssets = true
                    o.includeAllBurstAssets = true
                    return o
                }
                let byID = PHAsset.fetchAssets(
                    withLocalIdentifiers:
                        Array(knownIDSnapshot),
                    options: knownOpts())
                byID.enumerateObjects { a, _, _ in
                    knownFound[a.localIdentifier] = a
                }
                if knownFound.count < knownIDSnapshot.count {
                    let po = knownOpts()
                    po.predicate = NSPredicate(
                        format: "localIdentifier IN %@",
                        Array(knownIDSnapshot))
                    let pred = PHAsset.fetchAssets(
                        with: po)
                    pred.enumerateObjects { a, _, _ in
                        knownFound[a.localIdentifier] = a
                    }
                }
                if knownFound.count < knownIDSnapshot.count {
                    for subtype in [
                        PHAssetCollectionSubtype
                            .smartAlbumAllHidden,
                        .smartAlbumUserLibrary,
                    ] {
                        let cols = PHAssetCollection
                            .fetchAssetCollections(
                                with: .smartAlbum,
                                subtype: subtype,
                                options: knownOpts())
                        cols.enumerateObjects { col, _, _ in
                            let r = PHAsset.fetchAssets(
                                in: col,
                                options: knownOpts())
                            r.enumerateObjects { a, _, _ in
                                if knownIDSnapshot.contains(
                                    a.localIdentifier) {
                                    knownFound[
                                        a.localIdentifier] = a
                                }
                            }
                        }
                        if knownFound.count
                            >= knownIDSnapshot.count {
                            break
                        }
                    }
                }
                let knownResult = Array(knownFound.values)
                AppLog.write("photos",
                    "known hidden byID fetched=\(knownResult.count) wanted=\(knownIDSnapshot.count)")
                let visibleIDs = Set(visible.map {
                    $0.localIdentifier
                })
                for asset in knownResult {
                    guard asset.mediaType == .video
                    else { return }
                    // Recover when PhotoKit says hidden
                    // OR when a known ID is missing from
                    // the visible fetch entirely -- the
                    // isHidden flag itself is part of
                    // what list fetches got wrong. A
                    // known ID present in visible is a
                    // categorized main-album video (or
                    // externally unhidden): prune it.
                    if asset.isHidden
                        || !visibleIDs.contains(
                            asset.localIdentifier) {
                        if hiddenByID[
                            asset.localIdentifier] == nil {
                            knownHiddenRecovered += 1
                        }
                        hiddenByID[asset.localIdentifier]
                            = asset
                    } else {
                        // Visible this round: do not
                        // recover into hidden now, but
                        // NEVER prune the persisted ID
                        // (PhotoKit may be misreporting
                        // a still-hidden asset).
                        AppLog.write("photos",
                            "known hidden visible this round, ID kept")
                    }
                }
                if knownHiddenRecovered > 0 {
                    visible.removeAll {
                        hiddenByID[$0.localIdentifier]
                            != nil
                    }
                }
            }
            let totalCount = result.count
            let mainMs = Int(Date().timeIntervalSince(t0) * 1000)
            let published = await MainActor.run {
                applyReload(
                    visible: visible,
                    hidden: Array(hiddenByID.values),
                    generation: generation, phase: "main",
                    totalCount: totalCount,
                    fetchedHiddenCount: fetchedHiddenCount,
                    collectionCount: 0,
                    collectionHiddenCount: 0,
                    fetchMs: mainMs,
                    knownHiddenRecovered:
                        knownHiddenRecovered,
                    pruneKnownHiddenIDs: pruneKnownIDs,
                    unresolvedHiddenIDs:
                        Array(knownIDSnapshot.filter {
                            id in !hiddenByID.keys
                                .contains(id)
                                && !visible.contains {
                                    $0.localIdentifier == id
                                }
                        }))
            }
            guard published else { return }
            var collectionCount = 0
            var collectionHiddenCount = 0
            if authorized {
                let collectionOptions = PHFetchOptions()
                collectionOptions.includeHiddenAssets = true
                collectionOptions.includeAllBurstAssets = true
                let cols = PHAssetCollection
                    .fetchAssetCollections(
                        with: .smartAlbum,
                        subtype: .smartAlbumAllHidden,
                        options: collectionOptions)
                collectionCount = cols.count
                cols.enumerateObjects { col, _, _ in
                    let ho = PHFetchOptions()
                    ho.includeHiddenAssets = true
                    ho.includeAllBurstAssets = true
                    ho.sortDescriptors = [
                        NSSortDescriptor(
                            key: "creationDate",
                            ascending: false)
                    ]
                    let hr = PHAsset.fetchAssets(
                        in: col, options: ho)
                    hr.enumerateObjects { asset, _, _ in
                        guard asset.mediaType == .video
                        else { return }
                        collectionHiddenCount += 1
                        hiddenByID[asset.localIdentifier]
                            = asset
                    }
                }
                let unionMs = Int(
                    Date().timeIntervalSince(t0) * 1000)
                let stillCurrent = await MainActor.run {
                    applyReload(
                        visible: visible,
                        hidden: Array(hiddenByID.values),
                        generation: generation,
                        phase: "hidden-union",
                        totalCount: totalCount,
                        fetchedHiddenCount: fetchedHiddenCount,
                        collectionCount: collectionCount,
                        collectionHiddenCount:
                            collectionHiddenCount,
                        fetchMs: unionMs,
                        knownHiddenRecovered:
                            knownHiddenRecovered,
                        pruneKnownHiddenIDs:
                            pruneKnownIDs,
                        unresolvedHiddenIDs:
                            Array(knownIDSnapshot.filter {
                                id in !hiddenByID.keys
                                    .contains(id)
                                    && !visible.contains {
                                        $0.localIdentifier
                                            == id
                                    }
                            }))
                }
                guard stillCurrent else { return }
            }
            // Watermark stems off-main, then apply.
            let all = visible + Array(hiddenByID.values)
            var stems = stemSnapshot
            for asset in all
            where stems[asset.localIdentifier] == nil {
                let resources = PHAssetResource
                    .assetResources(for: asset)
                let resource = resources.first {
                    $0.type == .video
                } ?? resources.first {
                    $0.type == .fullSizeVideo
                } ?? resources.first
                stems[asset.localIdentifier] =
                    resource.map {
                        ($0.originalFilename as NSString)
                            .deletingPathExtension
                    } ?? ""
            }
            let stemMs = Int(Date().timeIntervalSince(t0) * 1000)
            await MainActor.run {
                guard generation == reloadGeneration
                else { return }
                originalStemCache = stems
                AlbumAssetCache.stems = stems
                recoverWatermarkCategories(
                    for: all, stems: stems)
                AppLog.write("photos",
                    "watermark phase done assets=\(all.count) totalMs=\(stemMs)")
            }
        }
    }

    /// Explicit rename only, watermark stripped.
    /// A watermark-only record returns nil so the
    /// grid shows no name label for it.
    private func displayName(for asset: PHAsset) -> String? {
        if let remark = fileRemarks[asset.localIdentifier],
           !remark.isEmpty { return remark }
        guard assetExplicitNames
            .contains(asset.localIdentifier),
              let stored = assetDisplayNames[
                asset.localIdentifier]
        else { return nil }
        let base = AlbumAssetDisplayNames
            .parse(stored).base
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? nil : base
    }

    private func categoryNames(
        forAssetID id: String) -> [String] {
        let assigned = Set(hiddenCategoryRelations[id] ?? [])
        return hiddenCategories
            .filter { assigned.contains($0.id.uuidString) }
            .map(\.name)
    }

    private func assetIDsRelated(
        toCategoryID id: String) -> [String] {
        hiddenCategoryRelations
            .filter { $0.value.contains(id) }
            .map(\.key)
    }

    private func fetchedAsset(
        id: String) -> PHAsset? {
        assets.first { $0.localIdentifier == id }
            ?? hiddenAssets.first {
                $0.localIdentifier == id
            }
    }

    /// Rewrite one asset's name record so its yky+
    /// segments match the current relations. Base
    /// name: explicit rename, else the stored
    /// record's base, else the original filename
    /// stem, watermark stripped throughout. No
    /// categories and no explicit rename removes
    /// the record. Returns true when it changed.
    @discardableResult
    private func syncWatermark(
        assetID: String,
        originalStem: String?,
        baseOverride: String? = nil) -> Bool {
        let categories = categoryNames(forAssetID: assetID)
        let explicit = assetExplicitNames.contains(assetID)
        var base = baseOverride
            ?? assetDisplayNames[assetID].map {
                AlbumAssetDisplayNames.parse($0).base
            }
            ?? originalStem.map {
                AlbumAssetDisplayNames.parse($0).base
            }
            ?? ""
        base = base.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if base.isEmpty, let originalStem {
            base = AlbumAssetDisplayNames
                .parse(originalStem).base
        }
        let newValue: String?
        if categories.isEmpty && !explicit {
            newValue = nil
        } else {
            newValue = AlbumAssetDisplayNames.compose(
                categories: categories,
                base: base.isEmpty ? "未命名视频" : base)
        }
        guard assetDisplayNames[assetID] != newValue
        else { return false }
        if let newValue {
            assetDisplayNames[assetID] = newValue
        } else {
            assetDisplayNames.removeValue(forKey: assetID)
        }
        AlbumAssetDisplayNames.save(assetDisplayNames)
        return true
    }

    @discardableResult
    private func syncWatermark(
        for asset: PHAsset,
        baseOverride: String? = nil) -> Bool {
        syncWatermark(assetID: asset.localIdentifier,
                      originalStem: originalStem(for: asset),
                      baseOverride: baseOverride)
    }

    private func syncWatermarks(
        forAssetIDs ids: [String]) {
        for id in ids {
            syncWatermark(
                assetID: id,
                originalStem: fetchedAsset(id: id).map {
                    originalStem(for: $0)
                })
        }
    }

    /// Manual clear wins over an original-filename
    /// watermark: remember to ignore it for assets
    /// left with no relations, or reload recovery
    /// would resurrect the cleared category.
    private func suppressOriginalWatermark(
        forAssetIDs ids: [String]) {
        var changed = false
        for id in ids
        where (hiddenCategoryRelations[id] ?? []).isEmpty {
            guard let asset = fetchedAsset(id: id),
                  !AlbumAssetDisplayNames
                    .parse(originalStem(for: asset))
                    .categories.isEmpty
            else { continue }
            if assetWatermarkSuppressed.insert(id).inserted {
                changed = true
            }
        }
        if changed {
            AlbumAssetDisplayNames.saveSuppressed(
                assetWatermarkSuppressed)
        }
    }

    private func clearWatermarkSuppression(
        for asset: PHAsset) {
        if assetWatermarkSuppressed
            .remove(asset.localIdentifier) != nil {
            AlbumAssetDisplayNames.saveSuppressed(
                assetWatermarkSuppressed)
        }
    }

    /// Auto-classify from watermarks: an asset with
    /// no relations adopts the categories named in
    /// its stored record and original filename
    /// (creating missing categories); an asset with
    /// relations keeps them and its watermark is
    /// rewritten to match, so a stale watermark
    /// never overrides a manual setting. Writes
    /// only on change, so reload cannot loop.
    private func recoverWatermarkCategories(
        for fetched: [PHAsset],
        stems: [String: String]? = nil) {
        var createdCategories = 0
        var recoveredAssets = 0
        var syncedRecords = 0
        var categoriesChanged = false
        var relationsChanged = false
        for asset in fetched {
            let id = asset.localIdentifier
            let stem = stems?[id] ?? originalStem(for: asset)
            if validCategoryIDs(for: asset).isEmpty {
                var names: [String] = []
                let stored = assetDisplayNames[id].map {
                    AlbumAssetDisplayNames.parse($0).categories
                } ?? []
                let original = assetWatermarkSuppressed
                    .contains(id)
                    ? []
                    : AlbumAssetDisplayNames
                        .parse(stem).categories
                for raw in stored + original {
                    let name = cleanedCategoryName(raw)
                    guard !name.isEmpty,
                          !names.contains(where: {
                              $0.localizedCaseInsensitiveCompare(
                                  name) == .orderedSame
                          })
                    else { continue }
                    names.append(name)
                }
                if !names.isEmpty {
                    var ids: [String] = []
                    for name in names {
                        if let existing = hiddenCategories
                            .first(where: {
                                $0.name
                                    .localizedCaseInsensitiveCompare(
                                        name) == .orderedSame
                            }) {
                            ids.append(
                                existing.id.uuidString)
                        } else {
                            let category = HiddenAlbumCategory(
                                id: UUID(), name: name,
                                order: (hiddenCategories
                                    .map(\.order).max() ?? -1) + 1)
                            hiddenCategories.append(category)
                            categoriesChanged = true
                            createdCategories += 1
                            ids.append(
                                category.id.uuidString)
                        }
                    }
                    hiddenCategoryRelations[id] = ids
                    relationsChanged = true
                    recoveredAssets += 1
                }
            }
            if syncWatermark(assetID: id,
                             originalStem: stem) {
                syncedRecords += 1
            }
        }
        if categoriesChanged {
            HiddenAlbumCategories.saveCategories(
                hiddenCategories)
        }
        if relationsChanged {
            HiddenAlbumCategories.saveRelations(
                hiddenCategoryRelations)
        }
        if recoveredAssets > 0 || syncedRecords > 0 {
            AppLog.write("photos",
                "watermark recover assets=\(recoveredAssets) createdCategories=\(createdCategories) synced=\(syncedRecords)")
        }
    }

    private func originalStem(for asset: PHAsset) -> String {
        if let cached = originalStemCache[
            asset.localIdentifier] {
            return cached
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let resource = resources.first { $0.type == .video }
            ?? resources.first { $0.type == .fullSizeVideo }
            ?? resources.first
        guard let filename = resource?.originalFilename,
              !filename.isEmpty else { return "" }
        let stem = (filename as NSString)
            .deletingPathExtension
        originalStemCache[asset.localIdentifier] = stem
        AlbumAssetCache.stems[asset.localIdentifier] = stem
        return stem
    }

    private func displayName(forID id: String) -> String? {
        if let remark = fileRemarks[id], !remark.isEmpty {
            return remark
        }
        guard assetExplicitNames.contains(id),
              let stored = assetDisplayNames[id]
        else { return nil }
        let base = AlbumAssetDisplayNames.parse(stored).base
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? nil : base
    }

    private func clearWatermarkSuppression(forID id: String) {
        if assetWatermarkSuppressed.remove(id) != nil {
            AlbumAssetDisplayNames.saveSuppressed(
                assetWatermarkSuppressed)
        }
    }

    @discardableResult
    private func syncWatermark(forID id: String) -> Bool {
        syncWatermark(
            assetID: id,
            originalStem: fetchedAsset(id: id).map {
                originalStem(for: $0)
            } ?? vaultItems.first { $0.id == id }?
                .originalStem)
    }

    /// Load file-metadata remarks for the visible grid
    /// (first page) + vault + added docs, background.
    /// File metadata wins over the 源库 record.
    private func refreshFileRemarks() {
        guard !AlbumWorkGate.paused else { return }
        let page = Array(assets.prefix(24))  // lazy: visible page only
        let vault = vaultItems
        let docs = addedDocs
        Task {
            var found: [String: String] = [:]
            for asset in page {
                if AlbumWorkGate.paused { return }
                if let remark = await VideoRemarkMetadata
                    .read(asset: asset) {
                    found[asset.localIdentifier] = remark
                }
            }
            for item in vault {
                if let remark = await VideoRemarkMetadata
                    .read(url: item.fileURL) {
                    found[item.id] = remark
                }
            }
            for doc in docs {
                if let remark = await VideoRemarkMetadata
                    .read(url: doc) {
                    found[doc.path] = remark
                }
            }
            await MainActor.run {
                // Merge, never replace: earlier pages keep
                // their remarks; unchanged dict = no rerender.
                let merged = fileRemarks.merging(found) { _, n in n }
                if merged != fileRemarks { fileRemarks = merged }
            }
        }
    }

    private func cleanedRemark(_ raw: String) -> String {
        AlbumAssetDisplayNames.parse(
            raw.trimmingCharacters(
                in: .whitespacesAndNewlines)).base
    }

    /// Album remark: write into the video file by
    /// replacing the asset with a remark-carrying
    /// copy; records migrate old ID -> new ID.
    /// Failure keeps the original and says so.
    private func saveAssetDisplayName(_ asset: PHAsset,
                                      to raw: String) {
        let cleaned = cleanedRemark(raw)
        showStatus("正在把备注写入视频文件…")
        Task { @MainActor in
            do {
                let newID = try await VideoRemarkMetadata
                    .replaceAsset(asset, remark: cleaned)
                migrateAssetRecords(
                    from: asset.localIdentifier, to: newID)
                if cleaned.isEmpty {
                    fileRemarks.removeValue(forKey: newID)
                    assetExplicitNames.remove(newID)
                    showStatus("已清除备注，恢复原名")
                } else {
                    fileRemarks[newID] = cleaned
                    assetExplicitNames.insert(newID)
                    syncWatermark(
                        assetID: newID,
                        originalStem: originalStem(for: asset),
                        baseOverride: cleaned)
                    showStatus("备注已写入视频文件")
                }
                AlbumAssetDisplayNames.saveExplicit(
                    assetExplicitNames)
                AppLog.write("photos",
                    "asset remark written to file empty=\(cleaned.isEmpty)")
                reload()
            } catch {
                AppLog.write("photos",
                    "asset remark write failed")
                showStatus("备注写入失败，原件保留：\(error.localizedDescription)")
            }
        }
    }

    private func migrateAssetRecords(
        from oldID: String, to newID: String) {
        guard oldID != newID else { return }
        if let value = assetDisplayNames.removeValue(
            forKey: oldID) {
            assetDisplayNames[newID] = value
            AlbumAssetDisplayNames.save(assetDisplayNames)
        }
        if assetExplicitNames.remove(oldID) != nil {
            assetExplicitNames.insert(newID)
        }
        if assetWatermarkSuppressed.remove(oldID) != nil {
            assetWatermarkSuppressed.insert(newID)
            AlbumAssetDisplayNames.saveSuppressed(
                assetWatermarkSuppressed)
        }
        if let relations = hiddenCategoryRelations
            .removeValue(forKey: oldID) {
            hiddenCategoryRelations[newID] = relations
            HiddenAlbumCategories.saveRelations(
                hiddenCategoryRelations)
        }
        if knownHiddenAssetIDs.remove(oldID) != nil {
            knownHiddenAssetIDs.insert(newID)
            KnownHiddenAssets.save(knownHiddenAssetIDs)
        }
        if let stem = originalStemCache.removeValue(
            forKey: oldID) {
            originalStemCache[newID] = stem
            AlbumAssetCache.stems = originalStemCache
        }
        fileRemarks.removeValue(forKey: oldID)
    }

    private func refreshVaultItems() {
        let loaded = HiddenVault.load()
        if loaded != vaultItems { vaultItems = loaded }
        AlbumAssetCache.vaultItems = loaded
    }
    private func deleteVaultItem(_ item: HiddenVaultItem) {
        HiddenVault.removeFiles(item)
        vaultItems.removeAll { $0.id == item.id }
        HiddenVault.save(vaultItems)
        AlbumAssetCache.vaultItems = vaultItems
        showStatus("已删除保险箱视频")
    }
    private func moveVaultItem(_ item: HiddenVaultItem, to category: HiddenAlbumCategory) {
        hiddenCategoryRelations[item.id] = [category.id.uuidString]
        HiddenAlbumCategories.saveRelations(hiddenCategoryRelations)
        syncWatermark(forID: item.id)
        activeAlbumCategorySheet = nil
        moveDestinationVaultItem = nil
        showStatus("已移动到「\(category.name)」")
    }
    private func moveVaultItemToAddedList() {
        guard let item = moveDestinationVaultItem else { return }
        let dest = LocalFilesView.docsDir().appendingPathComponent(item.originalFilename)
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: item.fileURL, to: dest)
        deleteVaultItem(item)
        refreshAddedDocs()
        activeAlbumCategorySheet = nil
        moveDestinationVaultItem = nil
    }
    private func playVault(_ item: HiddenVaultItem, in context: [HiddenVaultItem]) {
        let list = context.map { PlaylistItem(url: $0.fileURL, title: displayName(forID: $0.id) ?? $0.originalStem, photoAssetID: $0.id) }
        onPlay(item.fileURL, list)
    }

    /// Vault remark: write into the vault file itself.
    private func saveVaultDisplayName(
        _ item: HiddenVaultItem, to raw: String) {
        let cleaned = cleanedRemark(raw)
        showStatus("正在把备注写入视频文件…")
        Task { @MainActor in
            do {
                try await VideoRemarkMetadata.writeInPlace(
                    url: item.fileURL, remark: cleaned)
                if cleaned.isEmpty {
                    fileRemarks.removeValue(forKey: item.id)
                    assetExplicitNames.remove(item.id)
                    showStatus("已清除备注，恢复原名")
                } else {
                    fileRemarks[item.id] = cleaned
                    assetExplicitNames.insert(item.id)
                    syncWatermark(
                        assetID: item.id,
                        originalStem: item.originalStem,
                        baseOverride: cleaned)
                    showStatus("备注已写入视频文件")
                }
                AlbumAssetDisplayNames.saveExplicit(
                    assetExplicitNames)
            } catch {
                showStatus("备注写入失败，原文件保留：\(error.localizedDescription)")
            }
        }
    }

    /// Added local file remark: direct in-place write.
    private func saveAddedRemark(_ doc: URL, to raw: String) {
        let cleaned = cleanedRemark(raw)
        showStatus("正在把备注写入视频文件…")
        Task { @MainActor in
            do {
                try await VideoRemarkMetadata.writeInPlace(
                    url: doc, remark: cleaned)
                if cleaned.isEmpty {
                    fileRemarks.removeValue(forKey: doc.path)
                    showStatus("已清除备注")
                } else {
                    fileRemarks[doc.path] = cleaned
                    showStatus("备注已写入视频文件")
                }
                refreshAddedDocs()
            } catch {
                showStatus("备注写入失败，原文件保留：\(error.localizedDescription)")
            }
        }
    }

    private func showStatus(_ text: String) {
        errorText = text
        statusSeq += 1
        let seq = statusSeq
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if seq == statusSeq { errorText = "" }
        }
    }

    /// Build 82: move between the main album and the
    /// system hidden album. PhotoKit may show its own
    /// confirmation; cancelling it is not an error.
    /// onSuccess runs before reload so relation
    /// changes land with the refreshed grids;
    /// onFailure runs on any failure (including user
    /// cancellation) so callers can roll back, while
    /// category relations otherwise stay untouched.
    private func setHidden(_ asset: PHAsset, hidden: Bool,
                           successStatus: String,
                           onSuccess: (() -> Void)? = nil,
                           onFailure: (() -> Void)? = nil) {
        errorText = ""
        statusSeq += 1
        PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest(for: asset)
            // Swift imports ObjC setHidden: as the
            // read/write isHidden property.
            request.isHidden = hidden
        } completionHandler: { success, error in
            Task { @MainActor in
                let action = hidden ? "hide" : "unhide"
                if success {
                    AppLog.write("photos",
                                 "asset \(action) success")
                    pendingVisibilityAssets[
                        asset.localIdentifier] = asset
                    pendingVisibilityHidden[
                        asset.localIdentifier] = hidden
                    if hidden {
                        knownHiddenAssetIDs.insert(
                            asset.localIdentifier)
                    } else {
                        knownHiddenAssetIDs.remove(
                            asset.localIdentifier)
                    }
                    KnownHiddenAssets.save(
                        knownHiddenAssetIDs)
                    assets.removeAll {
                        $0.localIdentifier
                            == asset.localIdentifier
                    }
                    hiddenAssets.removeAll {
                        $0.localIdentifier
                            == asset.localIdentifier
                    }
                    if hidden {
                        hiddenAssets.append(asset)
                    } else {
                        assets.append(asset)
                    }
                    let byCreationDesc:
                        (PHAsset, PHAsset) -> Bool = {
                        ($0.creationDate ?? .distantPast)
                            > ($1.creationDate
                               ?? .distantPast)
                    }
                    assets.sort(by: byCreationDesc)
                    hiddenAssets.sort(by: byCreationDesc)
                    onSuccess?()
                    reload()
                    showStatus(successStatus)
                } else if let error {
                    onFailure?()
                    let ns = error as NSError
                    AppLog.write("photos",
                        "asset \(action) failed code=\(ns.code)")
                    if !(ns.domain == PHPhotosErrorDomain
                         && ns.code
                            == PHPhotosError.userCancelled.rawValue) {
                        errorText = (hidden
                            ? "移动到隐藏相册失败："
                            : "移出隐藏相册失败：")
                            + error.localizedDescription
                    }
                } else {
                    onFailure?()
                    AppLog.write("photos",
                                 "asset \(action) failed")
                    errorText = hidden
                        ? "移动到隐藏相册失败"
                        : "移出隐藏相册失败"
                }
            }
        }
    }

    /// Build 64 (Scott 2026-12-24: 「相册里长按删除」):
    /// long-press deletes the system Photos original.
    /// PHPhotoLibrary shows its own system confirmation;
    /// on success the grid reloads.
    private func delete(_ asset: PHAsset) {
        errorText = ""
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets([asset] as NSArray)
        } completionHandler: { success, error in
            Task { @MainActor in
                if success {
                    PhotoAssetCell.evictThumbnail(
                        id: asset.localIdentifier)
                    pendingVisibilityAssets.removeValue(
                        forKey: asset.localIdentifier)
                    pendingVisibilityHidden.removeValue(
                        forKey: asset.localIdentifier)
                    knownHiddenAssetIDs.remove(
                        asset.localIdentifier)
                    KnownHiddenAssets.save(
                        knownHiddenAssetIDs)
                    if assetDisplayNames.removeValue(
                        forKey: asset.localIdentifier) != nil {
                        AlbumAssetDisplayNames.save(
                            assetDisplayNames)
                    }
                    if hiddenCategoryRelations.removeValue(
                        forKey: asset.localIdentifier) != nil {
                        HiddenAlbumCategories.saveRelations(
                            hiddenCategoryRelations)
                    }
                    if assetExplicitNames.remove(
                        asset.localIdentifier) != nil {
                        AlbumAssetDisplayNames.saveExplicit(
                            assetExplicitNames)
                    }
                    if assetWatermarkSuppressed.remove(
                        asset.localIdentifier) != nil {
                        AlbumAssetDisplayNames.saveSuppressed(
                            assetWatermarkSuppressed)
                    }
                    AppLog.write("photos", "deleted original")
                    reload()
                } else if let error {
                    // User cancelling the system dialog also
                    // lands here; only surface real errors.
                    let ns = error as NSError
                    if !(ns.domain == PHPhotosErrorDomain
                         && ns.code == PHPhotosError.userCancelled.rawValue) {
                        errorText = "删除失败：\(error.localizedDescription)"
                    }
                    AppLog.write("photos",
                                 "delete failed code=\(ns.code)")
                }
            }
        }
    }

    /// Build 82 (Scott 2026-12-25 「相册视频打开后
    /// 上下滑动不能切换」+「播放要和资源库打开视频
    /// 操作一致」): the playlist is the whole grid
    /// context the user tapped in (main assets, or
    /// the filtered hidden list), same order, so
    /// swipe / 选集 / 下一集 step inside it exactly
    /// like a library playlist. Only the tapped
    /// asset is resolved here; neighbours stay
    /// yuanku-photo:// placeholders with their
    /// localIdentifier and the player lazily
    /// requestAVAssets each on switch -- resolving
    /// 573 iCloud originals up front would trigger
    /// a mass download. Titles: explicit display
    /// name, else original stem, watermark stripped.
    private func play(_ asset: PHAsset,
                      in context: [PHAsset]) {
        guard loadingID == nil else { return }
        loadingID = asset.localIdentifier
        errorText = ""
        // Snapshot the context order at tap time;
        // titles come from the stem cache reload
        // already filled, no per-asset downloads.
        let contextIDs = context.map(\.localIdentifier)
        let contextTitles = context.map { a in
            displayName(for: a)
                ?? AlbumAssetDisplayNames.parse(
                    originalStem(for: a)).base
        }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true  // iCloud originals
        options.deliveryMode = .highQualityFormat
        PHImageManager.default().requestAVAsset(
            forVideo: asset, options: options) { avAsset, _, info in
            Task { @MainActor in
                loadingID = nil
                if let urlAsset = avAsset as? AVURLAsset {
                    var list: [PlaylistItem] = []
                    list.reserveCapacity(contextIDs.count)
                    for (i, id) in contextIDs.enumerated() {
                        let title = contextTitles[i]
                            .isEmpty ? "未命名视频"
                            : contextTitles[i]
                        if id == asset.localIdentifier {
                            list.append(PlaylistItem(
                                url: urlAsset.url,
                                title: title,
                                photoAssetID: id))
                        } else {
                            let encoded = id
                                .addingPercentEncoding(
                                    withAllowedCharacters:
                                        .alphanumerics
                                        .union(CharacterSet(
                                            charactersIn:
                                                "-._~")))
                                ?? id
                            let placeholder = URL(
                                string: "yuanku-photo://"
                                    + encoded)
                                ?? urlAsset.url
                            list.append(PlaylistItem(
                                url: placeholder,
                                title: title,
                                photoAssetID: id))
                        }
                    }
                    if list.isEmpty {
                        list = [PlaylistItem(
                            url: urlAsset.url,
                            title: "未命名视频",
                            photoAssetID:
                                asset.localIdentifier)]
                    }
                    AppLog.write("photos",
                        "play album asset index=\(contextIDs.firstIndex(of: asset.localIdentifier) ?? 0)/\(list.count)")
                    onPlay(urlAsset.url, list)
                } else {
                    let err = info?[PHImageErrorKey] as? Error
                    errorText = "相册视频打开失败"
                        + (err.map { "：\($0.localizedDescription)" } ?? "")
                    AppLog.write("photos", "play failed")
                }
            }
        }
    }
}

/// Build 72 list row for 已添加到源库 (Scott vetoed
/// the grid): large thumbnail left, name/size/duration/
/// date right. Tap plays; swipe/long-press are attached
/// by the section (移除 record vs 删除 file).
private struct AddedVideoRow: View {
    var doc: URL
    var remark: String? = nil
    var onTap: () -> Void
    var onLongPress: (CGRect) -> Void = { _ in }
    @State private var durationSeconds: Double?

    private var infoText: String {
        var parts: [String] = []
        if let size = LocalFilesView.fileSizeText(doc) {
            parts.append(size)
        }
        if let durationSeconds, durationSeconds.isFinite,
           durationSeconds > 0 {
            let s = Int(durationSeconds.rounded())
            parts.append(s >= 3600
                ? String(format: "%d:%02d:%02d",
                         s / 3600, s / 60 % 60, s % 60)
                : String(format: "%d:%02d", s / 60, s % 60))
        }
        if let date = (try? doc.resourceValues(
            forKeys: [.contentModificationDateKey]))?
            .contentModificationDate {
            parts.append(date.formatted(date: .abbreviated,
                                        time: .omitted))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
                AddedVideoThumbnail(url: doc,
                                    aspect: 16.0 / 9.0,
                                    durationBinding:
                                        $durationSeconds)
                    .frame(width: 132, height: 74)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 4) {
                    Text(remark ?? doc.lastPathComponent)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !infoText.isEmpty {
                        Text(infoText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            Spacer(minLength: 0)
        }
        .modifier(AlbumPressModifier(
            onTap: onTap, onLongPress: onLongPress))
        .accessibilityLabel(
            "已添加视频，\(doc.lastPathComponent)")
        .accessibilityHint(
            "点按播放带实时翻译，左滑移除记录保留文件，长按删除文件")
    }
}

/// Frame thumbnail for 已添加到源库 rows/preview:
/// fills and crops to the given aspect, duration badge
/// bottom-trailing. Generated locally from the
/// imported Documents file (AVAssetImageGenerator, ~10%
/// in, transform applied, +-2s tolerance so short videos
/// do not snap to a black first frame); never SMB/network.
/// Cached in memory keyed by path+size+mtime (count and
/// cost capped), lazy via List rows + .task cancellation.
/// Falls back to the play icon while loading or when the
/// file has no readable frame (e.g. a codec AVFoundation
/// cannot decode; VLC may still play it).
private struct AddedVideoThumbnail: View {
    var url: URL
    var aspect: CGFloat = 1
    /// Row info line mirrors the loaded duration.
    var durationBinding: Binding<Double?>? = nil
    @State private var thumb: UIImage?
    @State private var durationSeconds: Double?
    init(url: URL, aspect: CGFloat = 1,
         durationBinding: Binding<Double?>? = nil) {
        self.url = url
        self.aspect = aspect
        self.durationBinding = durationBinding
        // Synchronous memory hit on first frame: no
        // placeholder -> image flash on re-entry.
        let v = try? url.resourceValues(
            forKeys: [.fileSizeKey,
                      .contentModificationDateKey])
        let key = "\(url.path)|\(v?.fileSize ?? 0)|\(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            as NSString
        _thumb = State(initialValue:
            Self.cache.object(forKey: key))
        _durationSeconds = State(initialValue:
            Self.durationCache.object(forKey: key)?
                .doubleValue)
    }
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 120
        c.totalCostLimit = 64 << 20
        return c
    }()
    private static let durationCache =
        NSCache<NSString, NSNumber>()
    static func clearThumbnailCache() {
        cache.removeAllObjects()
        durationCache.removeAllObjects()
    }

    private var cacheKey: String {
        let v = try? url.resourceValues(
            forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = v?.fileSize ?? 0
        let mtime = v?.contentModificationDate?
            .timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(mtime)"
    }

    private var durationText: String? {
        guard let durationSeconds,
              durationSeconds.isFinite, durationSeconds > 0
        else { return nil }
        let s = Int(durationSeconds.rounded())
        return s >= 3600
            ? String(format: "%d:%02d:%02d",
                     s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    var body: some View {
        // Shape defined by the fill like PhotoAssetCell;
        // the image fills and clips, so portrait/landscape
        // thumbnails stay equal size.
        Color(red: 35/255, green: 35/255, blue: 44/255)
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "play.rectangle.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let durationText {
                    Text(durationText)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            Color.black.opacity(0.55),
                            in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .task(id: cacheKey) {
                let key = cacheKey as NSString
                thumb = Self.cache.object(forKey: key)
                durationSeconds = Self.durationCache
                    .object(forKey: key)?.doubleValue
                if let durationSeconds {
                    durationBinding?.wrappedValue =
                        durationSeconds
                }
                if thumb == nil || durationSeconds == nil {
                    let loaded = await Self.load(url)
                    guard !Task.isCancelled else { return }
                    if let img = loaded.image {
                        let cost = Int(img.size.width
                            * img.size.height
                            * img.scale * img.scale * 4)
                        Self.cache.setObject(img, forKey: key,
                                             cost: cost)
                        thumb = img
                    }
                    if let secs = loaded.duration {
                        Self.durationCache.setObject(
                            NSNumber(value: secs), forKey: key)
                        durationSeconds = secs
                        durationBinding?.wrappedValue = secs
                    }
                }
            }
    }

    private static func load(_ url: URL) async
        -> (image: UIImage?, duration: Double?) {
        let asset = AVURLAsset(url: url)
        var total: Double?
        if let duration = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(duration)
            if secs.isFinite, secs > 0 { total = secs }
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // Build 72: row thumbnail 132pt wide at 3x is
        // ~400px, preview 320pt ~960px; 768 keeps crops
        // sharp without decoding full frames.
        generator.maximumSize = CGSize(width: 768, height: 768)
        generator.requestedTimeToleranceBefore =
            CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter =
            CMTime(seconds: 2, preferredTimescale: 600)
        var seconds = 5.0
        if let total {
            seconds = min(max(total * 0.1, 1),
                          max(total - 1, 0.5))
        }
        var seen = Set<Double>()
        for t in [seconds, 5.0, 1.0, 0.5]
        where seen.insert(t).inserted {
            if Task.isCancelled { return (nil, total) }
            let time = CMTime(seconds: t, preferredTimescale: 600)
            let cg = await withTaskCancellationHandler {
                try? await generator.image(at: time).image
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
            if let cg { return (UIImage(cgImage: cg), total) }
        }
        return (nil, total)
    }
}

/// Reloads the album grid when the system photo library
/// changes (add/delete from Photos or in-app).
final class PhotosChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: () -> Void
    init(onChange: @escaping () -> Void) { self.onChange = onChange }
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        AppLog.write("photos", "library changed, reloading")
        Task { @MainActor in onChange() }
    }
}

private struct PhotoAssetCell: View {
    var asset: PHAsset
    var displayName: String? = nil
    var loading: Bool
    var onTap: () -> Void
    var onLongPress: (CGRect) -> Void = { _ in }
    @State private var thumb: UIImage?
    @State private var requestID: PHImageRequestID?
    @Environment(\.colorScheme) private var colorScheme
    init(asset: PHAsset, displayName: String? = nil,
         loading: Bool, onTap: @escaping () -> Void,
         onLongPress: @escaping (CGRect) -> Void = { _ in }) {
        self.asset = asset
        self.displayName = displayName
        self.loading = loading
        self.onTap = onTap
        self.onLongPress = onLongPress
        _thumb = State(initialValue: Self.cache.object(
            forKey: asset.localIdentifier as NSString))
    }
    /// Build 56: shared thumbnail cache so scrolling back
    /// does not re-request (and re-decode) every cell.
    /// Sized to hold several screens of grid thumbs:
    /// the default NSCache evicted under memory
    /// pressure, so re-entering 相册 repainted
    /// placeholders then images -- the entry flash.
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 600
        c.totalCostLimit = 128 << 20
        return c
    }()
    /// Build 57: drop the cached thumbnail when a video is
    /// removed from the 源库 album list.
    static func evictThumbnail(id: String) {
        cache.removeObject(forKey: id as NSString)
    }
    static func clearThumbnailCache() {
        cache.removeAllObjects()
    }

    var body: some View {
        // Build 56 fix: the cell size must come from the
            // grid column, not the thumbnail. Previously
            // Image.scaledToFill with no frame let each
            // thumbnail's intrinsic aspect size the cell, so
            // portrait/landscape videos made unequal, cropped
            // columns (Scott screenshot). A clear square
            // defines the cell; the image fills and clips.
            AppTheme.cardSecondaryBackground(colorScheme)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let thumb {
                        Image(uiImage: thumb)
                            .resizable().scaledToFill()
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let displayName, !displayName.isEmpty {
                        Text(displayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 68,
                                   alignment: .leading)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                Color.black.opacity(0.55),
                                in: RoundedRectangle(
                                    cornerRadius: 4))
                            .padding(4)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if loading {
                        ProgressView()
                            .frame(maxWidth: .infinity,
                                   maxHeight: .infinity)
                            .background(Color.black.opacity(0.35))
                    } else {
                        Text(durationText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55),
                                        in: RoundedRectangle(cornerRadius: 4))
                            .padding(4)
                    }
                }
            .clipped()
            .modifier(AlbumPressModifier(
                onTap: onTap, onLongPress: onLongPress))
        .accessibilityLabel(displayName.map {
            "相册视频，\($0)，时长 \(durationText)"
        } ?? "相册视频，时长 \(durationText)")
        .accessibilityHint("点按播放带实时翻译，长按备注、移动到、设置分类或删除")
        .task(id: asset.localIdentifier) {
            guard !AlbumWorkGate.paused else { return }
            let key = asset.localIdentifier as NSString
            if let cached = Self.cache.object(forKey: key) {
                thumb = cached
                return
            }
            let t0 = Date()
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            // iCloud-only assets: allow network so the cell
            // fills in instead of staying blank; opportunistic
            // delivery shows a local/degraded image first and
            // never blocks the grid.
            options.isNetworkAccessAllowed = true
            requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 360, height: 360),
                contentMode: .aspectFill, options: options) { image, info in
                guard let image else { return }
                let degraded = (info?[PHImageResultIsDegradedKey]
                                as? Bool) ?? false
                // Cache degraded too (first paint on
                // re-entry must hit memory synchronously,
                // no placeholder); the full image
                // replaces it when it lands.
                let cost = Int(image.size.width
                    * image.size.height
                    * image.scale * image.scale * 4)
                if !degraded
                    || Self.cache.object(forKey: key) == nil {
                    Self.cache.setObject(image, forKey: key,
                                         cost: cost)
                }
                // Perf: no per-thumbnail log line (build87:
                // 714/1000 log lines were thumbMs, evicting
                // subtitle/player evidence from 500 cap).
                _ = t0
                Task { @MainActor in
                    if !degraded || thumb == nil { thumb = image }
                }
            }
        }
        .onDisappear {
            if let requestID {
                PHImageManager.default()
                    .cancelImageRequest(requestID)
            }
        }
    }
    private var durationText: String {
        let s = Int(asset.duration.rounded())
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - 任务 page download section (build 49)

struct DownloadTasksSection: View {
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var pendingDelete: DownloadRecord?

    var body: some View {
        if !downloads.records.isEmpty || !downloads.notice.isEmpty {
            Section {
                if !downloads.notice.isEmpty {
                    Text(downloads.notice)
                        .font(.footnote).foregroundStyle(.primary)
                }
                ForEach(downloads.records) { record in
                    row(record)
                }
            } header: {
                HStack {
                    Text("下载")
                    if downloads.hasActiveDownloads {
                        Button { PregenManager.shared.enterPiP() } label: {
                            Image(systemName: "pip.enter")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("任务小窗")
                    }
                    Spacer()
                    if downloads.records.contains(where: {
                        $0.state == .failed || $0.state == .cancelled
                    }) {
                        Button("清除失败/取消") { downloads.clearFinished() }
                            .font(.footnote.weight(.semibold))
                            .buttonStyle(.borderless)
                            .frame(minHeight: 44)
                    }
                }
            }
            .bottomConfirmationDialog("删除本机文件？",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible) {
                Button("删除本机文件", role: .destructive) {
                    if let record = pendingDelete {
                        downloads.remove(record, deleteFile: true)
                    }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("只删 iPhone 里的副本，服务端原文件不受影响。")
            }
        }
    }

    @ViewBuilder
    private func row(_ record: DownloadRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon(record.state))
                    .foregroundColor(color(record.state))
                    .accessibilityHidden(true)
                Text(record.title).font(.subheadline).lineLimit(2)
                Spacer(minLength: 0)
                Text(stateText(record))
                    .font(.footnote).foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if record.isActive || record.state == .paused {
                ProgressView(value: record.fraction)
                Text(detailText(record))
                    .font(.footnote).foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if record.state == .failed, !record.errorText.isEmpty {
                Text(record.errorText)
                    .font(.footnote).foregroundStyle(.orange).lineLimit(2)
            }
            HStack(spacing: 16) {
                switch record.state {
                case .downloading, .queued:
                    Button("暂停") { downloads.pause(record) }
                    Button("取消", role: .destructive) {
                        downloads.cancel(record)
                    }
                case .paused:
                    Button("继续") { downloads.resume(record) }
                    Button("取消", role: .destructive) {
                        downloads.cancel(record)
                    }
                case .failed, .cancelled:
                    Button("重试") { downloads.retry(record) }
                    Button("删除记录", role: .destructive) {
                        downloads.remove(record, deleteFile: false)
                    }
                case .completed:
                    Button("删除本机文件", role: .destructive) {
                        pendingDelete = record
                    }
                }
                Spacer(minLength: 0)
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
        }
        .padding(.vertical, 2)
    }

    private func icon(_ state: DownloadRecord.State) -> String {
        switch state {
        case .downloading: return "arrow.down.circle.fill"
        case .queued: return "clock"
        case .paused: return "pause.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .cancelled: return "xmark.circle"
        }
    }
    private func color(_ state: DownloadRecord.State) -> Color {
        switch state {
        case .completed: return .green
        case .failed: return .orange
        case .paused: return .orange
        default: return AppTheme.accent
        }
    }
    private func stateText(_ record: DownloadRecord) -> String {
        switch record.state {
        case .downloading: return "\(Int(record.fraction * 100))%"
        case .queued: return "排队中"
        case .paused: return "已暂停 \(Int(record.fraction * 100))%"
        case .completed: return "已下载"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }
    private func detailText(_ record: DownloadRecord) -> String {
        var parts = ["\(DownloadManager.sizeText(record.received))"
                     + " / \(DownloadManager.sizeText(record.expectedBytes))"]
        if record.state == .downloading,
           let speed = downloads.speeds[record.id], speed > 0 {
            parts.append(DownloadManager.sizeText(Int64(speed)) + "/s")
        }
        return parts.joined(separator: " · ")
    }
}

private struct VaultVideoCell: View {
    let item: HiddenVaultItem
    let displayName: String?
    let onTap: () -> Void
    let onLongPress: (CGRect) -> Void
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                if let thumb = item.thumbURL, let img = UIImage(contentsOfFile: thumb.path) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else { Color.gray.opacity(0.3) }
                Text(displayName ?? item.originalStem)
                    .font(.caption2).lineLimit(1).foregroundStyle(.white)
                    .padding(4)
            }
            .frame(width: geo.size.width, height: geo.size.width)
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture { onTap() }
            .onLongPressGesture { onLongPress(geo.frame(in: .global)) }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}
