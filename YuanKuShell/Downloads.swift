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

    /// Cover sidecar: reuse the persistent image cache when it
    /// already has the thumb, else fetch /api/thumb once.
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
        guard let videoURL = URL(string: record.urlString),
              var comps = URLComponents(
                url: videoURL, resolvingAgainstBaseURL: false)
        else { return }
        comps.path = "/api/thumb"
        // Strict rel encoding: queryItems leaves '&' raw and
        // truncates filenames containing it (see LiveTranslate
        // encodedRelQuery, build 75 transcode 404).
        var relAllowed = CharacterSet.alphanumerics
        relAllowed.insert(charactersIn: "-._~/")
        let encodedRel = record.rel.addingPercentEncoding(
            withAllowedCharacters: relAllowed) ?? record.rel
        comps.percentEncodedQuery =
            "type=cover&rel=\(encodedRel)"
            + "&w=\(RemoteAdaptive.shared.params.coverThumbWidth)"
        guard let thumbURL = comps.url else { return }
        var request = URLRequest(url: thumbURL)
        request.setValue("low", forHTTPHeaderField: "X-Yuanku-Priority")
        if let cookie = await Self.cookieHeader(for: thumbURL) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        guard let (data, response) = try? await URLSession.shared
                .data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count > 2, data[0] == 0xFF, data[1] == 0xD8,
              (try? data.write(to: dest, options: .atomic)) != nil
        else { return }
        update(id) { $0.coverFileName = coverName }
        AppLog.write("download", "cover saved title=\(record.title)")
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

struct PhotosBrowserView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @State private var status: PHAuthorizationStatus =
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var assets: [PHAsset] = []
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
    @State private var addedDocs: [URL] = []
    @State private var statusSeq = 0
    @State private var pendingDeleteAdded: URL?
    // Build 76: rename + transfer-to-server from the
    // added-list long-press menu.
    @State private var pendingRenameAdded: URL?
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
    // Build 77/78: full-access grid collapsed by
    // default always (Scott 2026-12-25 「相册文件里没
    // 修复」: grid still flooded the page when the
    // added list was empty); added list shows first,
    // grid behind its collapse header.
    @State private var albumGridExpanded = false
    // Build 81 (Scott 2026-12-25 「相册能访问隐藏相册吗」
    // 「增加」): hidden smart album, full access only,
    // collapsed entry below the album grid; optional
    // Face ID lock before expanding.
    @State private var hiddenAssets: [PHAsset] = []
    @State private var hiddenExpanded = false
    @State private var hiddenUnlocked = false
    @AppStorage("yuanku.hiddenAlbumFaceIDLock")
    private var hiddenFaceIDLock = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    // Build 63 (Scott 2026-12-24: 「不需要恢复这个功能」):
    // no remove/restore; album shows all system videos.

    var body: some View {
        List {
            // Build 78: added list first; the album grid
            // (collapsed) follows, never floods the top.
            addedSection
            if showAlbumContent {
                albumContent
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            if status == .authorized {
                hiddenSection
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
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
        .alert("重命名", isPresented: Binding(
            get: { pendingRenameAdded != nil },
            set: { if !$0 { pendingRenameAdded = nil } })) {
            TextField("新名称", text: $renameDraft)
            Button("保存") {
                if let doc = pendingRenameAdded {
                    renameAdded(doc, to: renameDraft)
                }
                pendingRenameAdded = nil
            }
            Button("取消", role: .cancel) {
                pendingRenameAdded = nil
            }
        } message: {
            Text("保留原扩展名，只改源库里的文件。")
        }
        .bottomConfirmationDialog("",
            isPresented: Binding(
                get: { menuAdded != nil },
                set: { if !$0 { menuAdded = nil } }),
            titleVisibility: .hidden) {
            Button {
                guard let doc = menuAdded else { return }
                renameDraft = doc.deletingPathExtension()
                    .lastPathComponent
                menuAdded = nil
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.35) {
                    pendingRenameAdded = doc
                }
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Button(role: .destructive) {
                guard let doc = menuAdded else { return }
                menuAdded = nil
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.35) {
                    pendingDeleteAdded = doc
                }
            } label: {
                Label("删除文件", systemImage: "trash")
                    .foregroundStyle(.red)
            }
            .tint(.red)
            Button("取消", role: .cancel) { menuAdded = nil }
        } message: { EmptyView() }
        .bottomConfirmationDialog("",
            isPresented: Binding(
                get: { menuAsset != nil },
                set: { if !$0 { menuAsset = nil } }),
            titleVisibility: .hidden) {
            Button(role: .destructive) {
                guard let asset = menuAsset else { return }
                menuAsset = nil
                delete(asset)
            } label: {
                Label("删除原视频", systemImage: "trash")
                    .foregroundStyle(.red)
            }
            .tint(.red)
            Button("取消", role: .cancel) { menuAsset = nil }
        } message: { EmptyView() }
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
            if importingPicked || !errorText.isEmpty {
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
        }
        .onDisappear {
            hiddenExpanded = false
            hiddenUnlocked = false
            if let changeObserver {
                PHPhotoLibrary.shared().unregisterChangeObserver(changeObserver)
                self.changeObserver = nil
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { reload(); refreshAddedDocs() }
        }
        .refreshable { reload(); refreshAddedDocs() }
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

    @ViewBuilder
    private var albumContent: some View {
        switch status {
        case .authorized, .limited:
            if assets.isEmpty, !addedDocs.isEmpty {
                // Build 70/71: no big empty state above the
                // added list; toolbar + is the add entry.
                EmptyView()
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
                    // Build 78: collapse header always, even
                    // with no added list yet -- full-access
                    // library must not flood the page.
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
                    ForEach(assets, id: \.localIdentifier) { asset in
                        PhotoAssetCell(asset: asset,
                                       loading: loadingID == asset.localIdentifier,
                                       onTap: { play(asset) },
                                       onLongPress: {
                                           menuAsset = asset
                                       })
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

    /// Build 81: hidden album (smartAlbumAllHidden),
    /// full access only -- limited access cannot see it
    /// and the system picker never shows it. Collapsed
    /// by default; optional Face ID lock gates expand.
    /// Cells reuse PhotoAssetCell: tap plays, long-press
    /// red delete-original menu, same as the album grid.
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
                        Text("隐藏相册（\(hiddenAssets.count)）")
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
                     ? "已开启 Face ID 锁，点开验证后浏览隐藏相册视频。"
                     : "点开浏览隐藏相册视频；点锁图标可开启 Face ID 锁。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            } else if hiddenAssets.isEmpty {
                Text("隐藏相册里没有视频。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 3),
                                    GridItem(.flexible(), spacing: 3),
                                    GridItem(.flexible(), spacing: 3)],
                          spacing: 3) {
                    ForEach(hiddenAssets, id: \.localIdentifier) { asset in
                        PhotoAssetCell(asset: asset,
                                       loading: loadingID == asset.localIdentifier,
                                       onTap: { play(asset) },
                                       onLongPress: {
                                           menuAsset = asset
                                       })
                    }
                }
                .padding(3)
            }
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
                    AddedVideoRow(doc: doc, onTap: {
                        AppLog.write("photos",
                            "added manual play name=\(doc.lastPathComponent)")
                        onPlay(doc, addedDocs.map {
                            PlaylistItem(url: $0,
                                         title: $0.lastPathComponent)
                        })
                    }, onLongPress: { menuAdded = doc })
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
        addedDocs = items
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

    private func reload() {
        guard status == .authorized || status == .limited else { return }
        // Build 56: fetch off the main thread (enumerating a
        // large library synchronously froze first paint) and
        // log timing for on-device verification.
        Task.detached(priority: .userInitiated) {
            let t0 = Date()
            let options = PHFetchOptions()
            options.sortDescriptors = [
                NSSortDescriptor(key: "creationDate", ascending: false)
            ]
            let result = PHAsset.fetchAssets(with: .video, options: options)
            var out: [PHAsset] = []
            out.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in out.append(asset) }
            // Build 81: hidden album videos (full access
            // only; main fetch excludes hidden by default).
            var hidden: [PHAsset] = []
            if PHPhotoLibrary.authorizationStatus(for: .readWrite)
                == .authorized {
                let cols = PHAssetCollection.fetchAssetCollections(
                    with: .smartAlbum,
                    subtype: .smartAlbumAllHidden, options: nil)
                if let col = cols.firstObject {
                    let ho = PHFetchOptions()
                    ho.includeHiddenAssets = true
                    ho.predicate = NSPredicate(
                        format: "mediaType == %d",
                        PHAssetMediaType.video.rawValue)
                    ho.sortDescriptors = [
                        NSSortDescriptor(key: "creationDate",
                                         ascending: false)
                    ]
                    let hr = PHAsset.fetchAssets(in: col, options: ho)
                    hidden.reserveCapacity(hr.count)
                    hr.enumerateObjects { asset, _, _ in
                        hidden.append(asset)
                    }
                }
            }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            await MainActor.run {
                assets = out
                hiddenAssets = hidden
                AppLog.write("photos",
                    "videos=\(out.count) hidden=\(hidden.count) fetchMs=\(ms)")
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

    private func play(_ asset: PHAsset) {
        guard loadingID == nil else { return }
        loadingID = asset.localIdentifier
        errorText = ""
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true  // iCloud originals
        options.deliveryMode = .highQualityFormat
        PHImageManager.default().requestAVAsset(
            forVideo: asset, options: options) { avAsset, _, info in
            Task { @MainActor in
                loadingID = nil
                if let urlAsset = avAsset as? AVURLAsset {
                    let name = urlAsset.url.lastPathComponent
                    AppLog.write("photos", "play name=\(name)")
                    onPlay(urlAsset.url,
                           [PlaylistItem(url: urlAsset.url, title: name)])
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
    var onTap: () -> Void
    var onLongPress: () -> Void = {}
    @State private var durationSeconds: Double?
    @State private var suppressTapUntil = Date.distantPast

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
        Button {
            // Release after a long press must not also play.
            guard Date() >= suppressTapUntil else { return }
            onTap()
        } label: {
            HStack(spacing: 12) {
                AddedVideoThumbnail(url: doc,
                                    aspect: 16.0 / 9.0,
                                    durationBinding:
                                        $durationSeconds)
                    .frame(width: 132, height: 74)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 4) {
                    Text(doc.lastPathComponent)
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45,
                             maximumDistance: 14)
                .onEnded { _ in
                    suppressTapUntil =
                        Date().addingTimeInterval(0.6)
                    UINotificationFeedbackGenerator()
                        .notificationOccurred(.success)
                    onLongPress()
                })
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
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 120
        c.totalCostLimit = 64 << 20
        return c
    }()
    private static let durationCache =
        NSCache<NSString, NSNumber>()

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
        Color(.tertiarySystemFill)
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
    var loading: Bool
    var onTap: () -> Void
    var onLongPress: () -> Void = {}
    @State private var suppressTapUntil = Date.distantPast
    @State private var thumb: UIImage?
    @State private var requestID: PHImageRequestID?
    /// Build 56: shared thumbnail cache so scrolling back
    /// does not re-request (and re-decode) every cell.
    private static let cache = NSCache<NSString, UIImage>()
    /// Build 57: drop the cached thumbnail when a video is
    /// removed from the 源库 album list.
    static func evictThumbnail(id: String) {
        cache.removeObject(forKey: id as NSString)
    }

    var body: some View {
        Button {
            guard Date() >= suppressTapUntil else { return }
            onTap()
        } label: {
            // Build 56 fix: the cell size must come from the
            // grid column, not the thumbnail. Previously
            // Image.scaledToFill with no frame let each
            // thumbnail's intrinsic aspect size the cell, so
            // portrait/landscape videos made unequal, cropped
            // columns (Scott screenshot). A clear square
            // defines the cell; the image fills and clips.
            Color(.tertiarySystemFill)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let thumb {
                        Image(uiImage: thumb)
                            .resizable().scaledToFill()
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
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45,
                             maximumDistance: 14)
                .onEnded { _ in
                    suppressTapUntil =
                        Date().addingTimeInterval(0.6)
                    UINotificationFeedbackGenerator()
                        .notificationOccurred(.success)
                    onLongPress()
                })
        .accessibilityLabel("相册视频，时长 \(durationText)")
        .accessibilityHint("播放，带实时翻译")
        .task(id: asset.localIdentifier) {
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
                if !degraded {
                    Self.cache.setObject(image, forKey: key)
                    AppLog.write("photos",
                        "thumbMs=\(Int(Date().timeIntervalSince(t0) * 1000))")
                }
                Task { @MainActor in thumb = image }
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
