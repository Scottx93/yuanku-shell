import Foundation
import AVFoundation
import WhisperKit
import CryptoKit
import VLCKit
import WebKit
import Combine

/// One pre-generated subtitle cue with timestamps (seconds).
struct PregenCue: Codable, Equatable {
    var start: Double
    var end: Double
    var original: String
    var translated: String
    /// Whisper/WhisperKit can leak timestamp tokens such as
    /// <|6.50|> into segment text (user screenshot
    /// 2026-12-22); strip them wherever cues enter/leave.
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"<\|[^|]*\|>"#, with: "",
            options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var cleaned: PregenCue {
        PregenCue(start: start, end: end,
                  original: Self.clean(original),
                  translated: Self.clean(translated))
    }
}

extension Notification.Name {
    /// Local pregenerated tracks changed (save/delete/clear):
    /// the 资源库 list refreshes its 「字幕」 badges (build 31).
    static let yuankuLocalSubtitlesChanged =
        Notification.Name("yuankuLocalSubtitlesChanged")
}

/// Pre-generated subtitle track cache: one JSON per
/// video + recognition language + translation target + Whisper model,
/// in Application Support/SubtitleCache. A cached track opens
/// instantly and seek is exact via cue timestamps.
enum PregenSubtitleCache {
    static func key(videoID: String, lang: String, target: String, model: WhisperModel) -> String {
        key(videoID: videoID, lang: lang, target: target, modelRaw: model.rawValue)
    }
    /// Raw-model key: also addresses tracks generated with the
    /// removed Medium model, so existing subtitles keep working.
    static func key(videoID: String, lang: String, target: String, modelRaw: String) -> String {
        let raw = "\(videoID)|\(lang)|\(target)|\(modelRaw)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static func fileURL(key: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SubtitleCache", isDirectory: true)
        return dir.appendingPathComponent(key + ".json")
    }
    static func load(key: String) -> [PregenCue]? {
        guard let data = try? Data(contentsOf: fileURL(key: key)),
              let cues = try? JSONDecoder().decode([PregenCue].self, from: data),
              !cues.isEmpty else { return nil }
        let cleaned = cues.map(\.cleaned)
            .filter { !$0.original.isEmpty || !$0.translated.isEmpty }
        return cleaned.isEmpty ? nil : cleaned
    }
    struct Meta: Codable {
        var title: String
        var videoID: String?
        var lang: String
        var target: String
        var model: String
        var cues: Int
        var updatedAt: Double
    }
    struct Entry: Identifiable {
        var id: String { key }
        var key: String
        var meta: Meta?
        var cues: Int
        var bytes: Int
        var modified: Date
    }
    static func save(_ rawCues: [PregenCue], key: String, meta: Meta? = nil) {
        let cues = rawCues.map(\.cleaned)
        let url = fileURL(key: key)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(cues) {
            try? data.write(to: url, options: .atomic)
        }
        if let meta, let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: url.deletingPathExtension()
                .appendingPathExtension("meta.json"), options: .atomic)
        }
        NotificationCenter.default.post(
            name: .yuankuLocalSubtitlesChanged, object: nil)
    }
    /// Every cache key this video could have: all recognition
    /// languages x targets x model tiers (incl. removed Medium).
    /// Deleting only the current lang/target left tracks that
    /// came back on reopen (user 2026-12-21).
    static func keysForVideo(videoID: String) -> [String] {
        let langs = ["en", "ja", "ko", "zh", "yue", "fr", "de",
                     "es", "it", "pt", "ru", "auto"]
        let targets = ["zh-Hans", "zh-Hant"]
        let models = WhisperModel.allCases.map(\.rawValue) + ["medium"]
        return langs.flatMap { lang in
            targets.flatMap { target in
                models.map { key(videoID: videoID, lang: lang,
                                 target: target, modelRaw: $0) }
            }
        }
    }
    static func hasLocalTrack(videoID: String) -> Bool {
        keysForVideo(videoID: videoID).contains {
            FileManager.default.fileExists(atPath: fileURL(key: $0).path)
        } || listLocal().contains { $0.meta?.videoID == videoID }
    }
    /// One-pass index of every local track for list badges
    /// (build 31): cache filenames (covers legacy tracks with
    /// no meta sidecar, matched by recomputing the same key
    /// playback uses) + videoIDs from meta sidecars. One
    /// directory listing, no cue files decoded.
    struct LocalIndex {
        var keys: Set<String> = []
        var videoIDs: Set<String> = []
        /// videoIDs whose track is Medium (高精度) per meta.
        var highVideoIDs: Set<String> = []
    }
    static func localIndex() -> LocalIndex {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SubtitleCache", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        var index = LocalIndex()
        for url in files {
            let name = url.lastPathComponent
            if name.hasSuffix(".meta.json") {
                if let data = try? Data(contentsOf: url),
                   let meta = try? JSONDecoder().decode(Meta.self, from: data),
                   let videoID = meta.videoID {
                    index.videoIDs.insert(videoID)
                    if meta.model == "medium" {
                        index.highVideoIDs.insert(videoID)
                    }
                }
            } else if url.pathExtension == "json" {
                index.keys.insert(url.deletingPathExtension().lastPathComponent)
            }
        }
        return index
    }
    /// Badge check against a prebuilt index: same match key as
    /// playback (videoID -> key(videoID|lang|target|model)),
    /// so a badge never appears for a different video that
    /// merely shares a filename.
    static func hasLocalTrack(videoID: String, index: LocalIndex) -> Bool {
        if index.videoIDs.contains(videoID) { return true }
        return keysForVideo(videoID: videoID).contains { index.keys.contains($0) }
    }
    /// High-precision (Medium) track for the gold badge
    /// (build 38): meta sidecar says medium, or a legacy
    /// track file exists under a medium-model key.
    static func hasHighPrecisionTrack(videoID: String, index: LocalIndex) -> Bool {
        if index.highVideoIDs.contains(videoID) { return true }
        let langs = ["en", "ja", "ko", "zh", "yue", "fr", "de",
                     "es", "it", "pt", "ru", "auto"]
        return langs.contains { lang in
            ["zh-Hans", "zh-Hant"].contains { target in
                index.keys.contains(key(videoID: videoID, lang: lang,
                                        target: target, modelRaw: "medium"))
            }
        }
    }
    /// Delete every local track for this video; returns count.
    @discardableResult
    static func deleteAllForVideo(videoID: String) -> Int {
        var keys = Set(keysForVideo(videoID: videoID))
        for entry in listLocal() where entry.meta?.videoID == videoID {
            keys.insert(entry.key)
        }
        var removed = 0
        for key in keys {
            let cueExists = FileManager.default.fileExists(
                atPath: fileURL(key: key).path)
            // Also sweep orphan meta sidecars (cue file already
            // gone): the badge index reads videoIDs from meta,
            // so a leftover sidecar would keep the badge alive
            // after deletion. delete() removes both files and
            // posts the badge-refresh notification.
            let metaExists = FileManager.default.fileExists(
                atPath: fileURL(key: key).deletingPathExtension()
                    .appendingPathExtension("meta.json").path)
            guard cueExists || metaExists else { continue }
            delete(key: key)
            if cueExists { removed += 1 }
        }
        return removed
    }
    static func delete(key: String) {
        try? FileManager.default.removeItem(at: fileURL(key: key))
        try? FileManager.default.removeItem(
            at: fileURL(key: key).deletingPathExtension()
                .appendingPathExtension("meta.json"))
        NotificationCenter.default.post(
            name: .yuankuLocalSubtitlesChanged, object: nil)
    }
    /// All local tracks for the manage page, newest first. Older
    /// caches without a meta sidecar still list (model unknown).
    static func listLocal() -> [Entry] {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SubtitleCache", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        var entries: [Entry] = []
        for url in files where url.pathExtension == "json"
            && !url.lastPathComponent.hasSuffix(".meta.json") {
            let key = url.deletingPathExtension().lastPathComponent
            let metaURL = url.deletingPathExtension().appendingPathExtension("meta.json")
            let meta = (try? Data(contentsOf: metaURL))
                .flatMap { try? JSONDecoder().decode(Meta.self, from: $0) }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let cues = meta?.cues ?? load(key: key)?.count ?? 0
            entries.append(Entry(key: key, meta: meta, cues: cues,
                                 bytes: values?.fileSize ?? 0,
                                 modified: values?.contentModificationDate ?? .distantPast))
        }
        return entries.sorted { $0.modified > $1.modified }
    }
    /// Export a local track as an .srt file for the system
    /// share sheet (build 39, user asked). Filename = video
    /// title; translated text, original as fallback.
    static func exportSRT(entry: Entry) -> URL? {
        guard let cues = load(key: entry.key), !cues.isEmpty else { return nil }
        return writeSRT(cues: cues, title: entry.meta?.title ?? "字幕")
    }
    /// Batch export for 字幕管理 multi-select share (build 40):
    /// one .srt per track, translated text with original
    /// fallback (same as single export); duplicate titles get
    /// a (2)/(3) suffix so files never overwrite each other.
    static func exportSRTs(entries: [Entry]) -> [URL] {
        var seen: [String: Int] = [:]
        var urls: [URL] = []
        for entry in entries {
            guard let cues = load(key: entry.key), !cues.isEmpty
            else { continue }
            let base = entry.meta?.title ?? "字幕"
            let n = (seen[base] ?? 0) + 1
            seen[base] = n
            let title = n > 1 ? "\(base) (\(n))" : base
            if let url = writeSRT(cues: cues, title: title) {
                urls.append(url)
            }
        }
        return urls
    }
    static func exportSRT(videoID: String, title: String) -> URL? {
        guard let entry = listLocal().first(where: { $0.meta?.videoID == videoID })
        else { return nil }
        return exportSRT(entry: entry)
    }
    private static func writeSRT(cues: [PregenCue], title: String) -> URL? {
        func ts(_ t: Double) -> String {
            let ms = Int((max(t, 0) * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d",
                          ms / 3600000, (ms / 60000) % 60,
                          (ms / 1000) % 60, ms % 1000)
        }
        var out = ""
        for (i, cue) in cues.enumerated() {
            let text = cue.translated.isEmpty ? cue.original : cue.translated
            guard !text.isEmpty else { continue }
            out += "\(i + 1)\n\(ts(cue.start)) --> \(ts(max(cue.end, cue.start + 0.1)))\n\(text)\n\n"
        }
        guard !out.isEmpty else { return nil }
        var name = title
        for ext in [".mp4", ".mkv", ".mov", ".m4v", ".avi", ".wmv", ".ts"] {
            if name.lowercased().hasSuffix(ext) { name = String(name.dropLast(ext.count)) }
        }
        name = name.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "字幕" }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(name + ".srt")
        do { try out.write(to: url, atomically: true, encoding: .utf8) }
        catch { return nil }
        return url
    }
    static func clearAll() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SubtitleCache", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        NotificationCenter.default.post(
            name: .yuankuLocalSubtitlesChanged, object: nil)
    }
    static var usageText: String {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SubtitleCache", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var bytes = 0
        for f in files {
            bytes += (try? FileManager.default.attributesOfItem(
                atPath: dir.appendingPathComponent(f).path)[.size] as? Int) ?? 0
        }
        if files.isEmpty { return "暂无缓存" }
        return "\(files.count) 部 · \(String(format: "%.1f", Double(bytes) / 1_000_000)) MB"
    }
}

/// Build 43: resume checkpoint for pre-generation. While a job
/// recognizes/translates, PregenManager periodically saves the
/// cues so far plus how far recognition reached; after an app
/// kill / failure / cancel the next run loads it and resumes
/// recognition at `recognizedThroughSec` instead of starting
/// over. One JSON per video+lang+target+model under
/// Application Support/yuanku-pregen-checkpoints, filename is a
/// SHA256 hash of the key fields. Deliberately NOT in
/// SubtitleCache: checkpoints are work-in-progress, so they
/// never appear in cache management / badges / usage, and
/// clearing the subtitle cache does not delete resume state
/// (and vice versa). Writes are atomic; a torn write can only
/// lose the newest checkpoint, never corrupt the previous one.
enum PregenCheckpointStore {
    struct Checkpoint: Codable {
        var videoID: String
        var lang: String
        var target: String
        var modelRaw: String
        var title: String
        var cues: [PregenCue]
        var recognizedThroughSec: Double
        /// Epoch seconds (build 43 interface alignment: Double,
        /// not Date, so the manager side stays trivially Codable).
        var updatedAt: Double
    }
    private static let lock = NSLock()
    private static func directory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask)[0]
            .appendingPathComponent("yuanku-pregen-checkpoints",
                                    isDirectory: true)
    }
    private static func fileURL(videoID: String, lang: String,
                                target: String, modelRaw: String) -> URL {
        let raw = "\(videoID)|\(lang)|\(target)|\(modelRaw)"
        let hash = SHA256.hash(data: Data(raw.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return directory().appendingPathComponent(hash + ".json")
    }
    static func save(_ checkpoint: Checkpoint) {
        lock.lock(); defer { lock.unlock() }
        var cp = checkpoint
        cp.cues = checkpoint.cues.map(\.cleaned)
            .filter { !$0.original.isEmpty || !$0.translated.isEmpty }
        let url = fileURL(videoID: cp.videoID, lang: cp.lang,
                          target: cp.target, modelRaw: cp.modelRaw)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(cp) else { return }
        try? data.write(to: url, options: .atomic)
        AppLog.write("pregen", "checkpoint saved cues=\(cp.cues.count) recognizedThroughSec=\(String(format: "%.1f", cp.recognizedThroughSec)) lang=\(cp.lang) target=\(cp.target) model=\(cp.modelRaw)")
    }
    static func load(videoID: String, lang: String,
                     target: String, modelRaw: String) -> Checkpoint? {
        lock.lock(); defer { lock.unlock() }
        let url = fileURL(videoID: videoID, lang: lang,
                          target: target, modelRaw: modelRaw)
        guard let data = try? Data(contentsOf: url),
              var cp = try? JSONDecoder().decode(Checkpoint.self, from: data),
              cp.videoID == videoID, cp.lang == lang,
              cp.target == target, cp.modelRaw == modelRaw
        else { return nil }
        cp.cues = cp.cues.map(\.cleaned)
            .filter { !$0.original.isEmpty || !$0.translated.isEmpty }
        AppLog.write("pregen", "checkpoint loaded cues=\(cp.cues.count) recognizedThroughSec=\(String(format: "%.1f", cp.recognizedThroughSec))")
        return cp
    }
    static func delete(videoID: String, lang: String,
                       target: String, modelRaw: String) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(
            at: fileURL(videoID: videoID, lang: lang,
                        target: target, modelRaw: modelRaw))
    }
    /// Delete every checkpoint for this video (all
    /// lang/target/model combos). Filenames are opaque hashes,
    /// so this scans the (small) directory and matches the
    /// stored videoID; undecodable files are left alone.
    static func deleteAll(videoID: String) {
        lock.lock(); defer { lock.unlock() }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory(), includingPropertiesForKeys: nil)) ?? []
        var removed = 0
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let cp = try? JSONDecoder().decode(Checkpoint.self, from: data),
                  cp.videoID == videoID else { continue }
            try? FileManager.default.removeItem(at: url)
            removed += 1
        }
        if removed > 0 {
            AppLog.write("pregen", "checkpoint deleteAll removed=\(removed)")
        }
    }
}

enum PregenError: LocalizedError, Equatable {
    case noAudioTrack, modelMissing, cancelled, readerFailed(String)
    var errorDescription: String? {
        switch self {
        case .noAudioTrack: return "视频没有可读取的音轨"
        case .modelMissing: return "WhisperKit 模型下载失败：官方源与镜像源均不可用，请检查网络或开 VPN 后重试"
        case .cancelled: return "已取消"
        case .readerFailed(let m): return "读取音频失败：\(m)"
        }
    }
}

/// Extracts the full audio track (16kHz mono) in ~30s chunks and
/// transcribes each chunk with Whisper, offsetting segment
/// timestamps. Chunking bounds memory on long videos and gives
/// real progress; cancellation is checked between chunks/buffers.
enum PregenTranscriber {
    /// HTTP assets cannot be read with AVAssetReader on this server:
    /// loadTracks succeeds (tracks=1, duration known) then
    /// startReading fails instantly with AVFoundation -11838
    /// 操作停止, and the old code wrapped that in PregenError so the
    /// retry never ran. Fix: materialise a LOCAL file first —
    /// attempt 1 exports audio-only (.m4a, small), attempt 2 falls
    /// back to a full URLSession download — then AVAssetReader runs
    /// on the local file. SMB/file assets read directly with one
    /// fresh-asset retry on cancellation. Underlying errors are
    /// never wrapped before the retry decision.
    /// onCues (build 33 pipeline): each 30s chunk's cues are
    /// handed out as soon as they are recognized so translation
    /// overlaps recognition instead of waiting for the whole
    /// file. A retry attempt re-emits its cues; the consumer
    /// dedupes by start+text. The full sorted list is still
    /// returned as before.
    /// Build 40: downloaded source cache. Log 2026-12-23:
    /// reader died -11847 (Operation Interrupted) after the
    /// app was suspended mid-batch, the UUID temp download
    /// was deleted by defer, and the retry re-downloaded the
    /// whole 480MB file -- repeatedly. The download now lands
    /// in a deterministic cache file keyed by source URL,
    /// survives interruption/failure for the next retry or
    /// redo, and is deleted only on success. Only the latest
    /// source is kept (pruned on new download) so the cache
    /// cannot grow unboundedly.
    private static func sourceCacheURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension.lowercased()
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("yuanku-pregen-source", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(digest).\(ext)")
    }
    private static func cachedSource(for url: URL) -> URL? {
        let file = sourceCacheURL(for: url)
        let meta = file.appendingPathExtension("url")
        guard (try? String(contentsOf: meta, encoding: .utf8)) == url.absoluteString,
              let bytes = (try? FileManager.default.attributesOfItem(
                  atPath: file.path)[.size] as? Int) ?? nil, bytes > 0
        else { return nil }
        AppLog.write("pregen", "reusing cached source download bytes=\(bytes) (no re-download)")
        return file
    }
    private static func pruneSourceCache(keeping keep: URL) {
        let dir = keep.deletingLastPathComponent()
        for item in (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        where item != keep && item != keep.appendingPathExtension("url") {
            try? FileManager.default.removeItem(at: item)
        }
    }
    private static func clearCachedSource(for url: URL) {
        let file = sourceCacheURL(for: url)
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: file.appendingPathExtension("url"))
    }
    /// Reader interruption (suspension: -11847 Operation
    /// Interrupted, -11838 Operation Stopped) and reader
    /// timeout (-1001 NSURLErrorTimedOut, build 42) retry
    /// the SAME local file up to 3 times with backoff
    /// instead of failing the job -- the download cache is
    /// reused, never re-downloaded. Suspension pauses the
    /// sleep itself, so the retry effectively runs on
    /// resume; with PiP keep-alive up it also retries in
    /// the background. Re-emitted cues are deduped by the
    /// consumer. Only after the retries are exhausted does
    /// the error surface and the task get retained. (That
    /// retry logic lives in transcribeLocalWithRetry below,
    /// after the build-43 helpers it now uses.)
    ///
    /// Build 43 resume cue transforms. A reader seeked to the
    /// checkpoint (or a server ADTS stream starting there)
    /// produces 0-based cue times that must be shifted back to
    /// absolute video time; a full-file re-read produces
    /// absolute times where already-checkpointed cues
    /// (end <= resume point) must be dropped instead. Both
    /// onCues and the returned list go through the same
    /// transform at every call site.
    private static func shifted(_ cues: [PregenCue], by offset: Double) -> [PregenCue] {
        guard offset != 0 else { return cues }
        return cues.map {
            PregenCue(start: $0.start + offset, end: $0.end + offset,
                      original: $0.original, translated: $0.translated)
        }
    }
    private static func resumedFilter(_ cues: [PregenCue],
                                      resumeSec: Double) -> [PregenCue] {
        guard resumeSec > 0 else { return cues }
        return cues.filter { $0.end > resumeSec }
    }

    /// Build 43 IO pause gate probe. waitIfPaused() blocks
    /// while realtime subtitles / playback own the device and
    /// returns false when the job was cancelled. IO stages
    /// (download / extract) must not hold bandwidth during
    /// that pause, but they also must not suspend on every
    /// probe: race the gate against a short grace period.
    /// Returns nil when the gate is open (proceed); otherwise
    /// returns the waiter task -- caller suspends its IO,
    /// awaits the waiter, and cancels for real on false.
    private static func checkPauseGate(
        _ waitIfPaused: @escaping () async -> Bool) async -> Task<Bool, Never>? {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Bool?
            func set(_ v: Bool) { lock.lock(); stored = v; lock.unlock() }
            var value: Bool? { lock.lock(); defer { lock.unlock() }; return stored }
        }
        let box = Box()
        let waiter = Task { () -> Bool in
            let ok = await waitIfPaused()
            box.set(ok)
            return ok
        }
        for _ in 0..<6 {
            if let v = box.value { return v ? nil : waiter }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return box.value == true ? nil : waiter
    }

    /// Build 43: pause/cancel monitor for a URLSession task
    /// doing generation IO. Every ~2s probes the pause gate;
    /// while paused the task is suspended (no bandwidth),
    /// then resumed. Cancellation (job cancel, or gate
    /// returning false) cancels the task immediately instead
    /// of waiting for the next data callback. Caller cancels
    /// the returned monitor when the download finishes.
    private static func ioPauseMonitor(
        taskProvider: @escaping () -> URLSessionTask?,
        isCancelled: @escaping () -> Bool,
        waitIfPaused: @escaping () async -> Bool,
        onCancel: @escaping () -> Void = {}) -> Task<Void, Never> {
        Task {
            var lastGateCheck = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
                guard let task = taskProvider(),
                      task.state == .running || task.state == .suspended
                else { continue }
                if isCancelled() {
                    onCancel(); task.cancel(); return
                }
                guard Date().timeIntervalSince(lastGateCheck) >= 2
                else { continue }
                lastGateCheck = Date()
                guard let waiter = await checkPauseGate(waitIfPaused)
                else { continue }
                if task.state == .running {
                    task.suspend()
                    AppLog.write("pregen", "io download suspended (realtime/playback pause)")
                }
                let ok = await waiter.value
                if !ok || isCancelled() {
                    onCancel(); task.cancel(); return
                }
                if task.state == .suspended {
                    task.resume()
                    AppLog.write("pregen", "io download resumed after pause")
                }
                lastGateCheck = Date()
            }
        }
    }

    /// Login cookie header for the source server (build 43,
    /// protocol 0.3): merge HTTPCookieStorage.shared with the
    /// WKWebView store (session cookie may live only there),
    /// web-store winning -- same approach as
    /// PersistentImageCache.cookieHeader and vlcExtractAudio,
    /// duplicated here because those are not callable.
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
        return HTTPCookie.requestHeaderFields(with: Array(byName.values))["Cookie"]
    }

    private static func transcribeLocalWithRetry(
        file: URL, attempt: Int, lang: String, model: WhisperModel,
        isCancelled: @escaping () -> Bool,
        progress: @escaping (Double) -> Void,
        onCues: @escaping ([PregenCue]) -> Void,
        waitIfPaused: @escaping () async -> Bool = { true },
        resumeSec: Double = 0,
        cueOffsetSec: Double? = nil,
        onRecognized: @escaping (Double) -> Void = { _ in }) async throws -> [PregenCue] {
        // Build 43 resume: seek the local reader to the
        // checkpoint so recognition cost is actually skipped;
        // cue times come back 0-based and are shifted by
        // cueOffsetSec (== resumeSec for a full local file;
        // the server-reported offset for a protocol-0.3 ADTS
        // stream, where resumeSec stays 0). If the seeked read
        // fails outright (e.g. -11829) before emitting any
        // cue, fall back ONCE to a full read and filter out
        // already-checkpointed cues -- slower, still correct,
        // and never a same-path retry loop.
        let offset = cueOffsetSec ?? resumeSec
        var seekSec = resumeSec
        var emitted = false
        var lastError: Error?
        for retry in 0...3 {
            let currentSeek = seekSec
            let useOffset = currentSeek > 0 || cueOffsetSec != nil
            let transform: ([PregenCue]) -> [PregenCue] = { cues in
                useOffset ? shifted(cues, by: offset)
                          : resumedFilter(cues, resumeSec: resumeSec)
            }
            do {
                let cues = try await transcribeOnce(
                    asset: AVURLAsset(url: file), attempt: attempt,
                    lang: lang, model: model, isCancelled: isCancelled,
                    progress: progress,
                    onCues: { newCues in
                        let out = transform(newCues)
                        if !out.isEmpty { emitted = true }
                        onCues(out)
                    },
                    waitIfPaused: waitIfPaused, startSec: currentSeek,
                    onRecognized: onRecognized)
                return transform(cues)
            } catch {
                if isCancelled() { throw PregenError.cancelled }
                if let e = error as? PregenError,
                   e == .cancelled || e == .noAudioTrack || e == .modelMissing { throw e }
                let ns = error as NSError
                lastError = error
                let interrupted = ns.code == -11847 || ns.code == -11838
                    || ns.code == NSURLErrorCancelled
                    || ns.code == NSURLErrorTimedOut
                if interrupted, retry < 3 {
                    let delay = [2.0, 5.0, 10.0][retry]
                    AppLog.write("pregen", "reader interrupted code=\(ns.code); auto-retry same local file (\(retry + 1)/3) delaySec=\(delay)")
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }
                if seekSec > 0, !emitted, retry < 3 {
                    AppLog.write("pregen", "seeked reader failed code=\(ns.code) resumeSec=\(String(format: "%.1f", resumeSec)); one full-read fallback with cue filter (no same-path retry)")
                    seekSec = 0
                    continue
                }
                throw error
            }
        }
        throw lastError ?? PregenError.readerFailed("未知错误")
    }

    static func transcribe(sourceURL: URL, makeAsset: @escaping () -> AVAsset,
                           lang: String, model: WhisperModel,
                           isCancelled: @escaping () -> Bool,
                           progress: @escaping (Double) -> Void,
                           phase: @escaping (String) -> Void = { _ in },
                           onCues: @escaping ([PregenCue]) -> Void = { _ in },
                           waitIfPaused: @escaping () async -> Bool = { true },
                           serverRel: String? = nil,
                           resumeFromSec: Double = 0,
                           onRecognized: @escaping (Double) -> Void = { _ in }) async throws -> [PregenCue] {
        // Build 43: serverRel (web video rel path) enables the
        // protocol-0.3 server audio track for http sources;
        // resumeFromSec is the checkpoint recognition point.
        // Both default off so build-42 call sites are unchanged.
        // Returned / streamed cues are ALWAYS absolute video
        // time and never repeat cues ending at/before the
        // resume point, whichever path produced them.
        let resume = (resumeFromSec.isFinite && resumeFromSec > 0)
            ? resumeFromSec : 0
        let rel = serverRel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let genT0 = Date()
        AppLog.write("pregen", "whisperkit generate start scheme=\(sourceURL.scheme ?? "?") ext=\(sourceURL.pathExtension.lowercased()) lang=\(lang) model=\(model.rawValue) resumeSec=\(String(format: "%.1f", resume)) serverRel=\((rel?.isEmpty == false) ? "yes" : "no")")
        defer {
            AppLog.write("pregen", "whisper generate end elapsedSec=\(String(format: "%.1f", Date().timeIntervalSince(genT0))) cancelled=\(isCancelled())")
        }
        // Realtime-subtitle pause (build 40): model load is
        // Neural-Engine heavy, so it waits behind realtime
        // subtitles like chunk inference does. Download /
        // audio export below are IO and keep running, so the
        // job is ready to recognise the moment realtime ends.
        guard await waitIfPaused() else { throw PregenError.cancelled }
        phase("加载 WhisperKit 模型（首次自动下载）")
        _ = try? await WhisperKitPregen.shared.pipeline(model: model)
        if isCancelled() { throw PregenError.cancelled }
        let scheme = sourceURL.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" {
            // Build 43 protocol 0.3: when the server offers an
            // audio track endpoint, stream just the audio
            // (ADTS) starting at the checkpoint instead of
            // exporting/downloading the whole video. Any
            // capability / sync / download failure returns nil
            // here and the build-42 paths below run unchanged
            // (with resume seek/filter applied).
            // Build 44: 设置「源库」服务端音频抽取开关
            // (default on); off skips protocol 0.3 and the
            // local extraction paths below run instead.
            let serverAudioEnabled = UserDefaults.standard.object(forKey: "serverAudioExtractEnabled") as? Bool ?? true
            if !serverAudioEnabled {
                AppLog.write("pregen", "protocol0.3 server audio disabled in settings; local extraction")
            }
            if serverAudioEnabled, let rel, !rel.isEmpty {
                if let cues = try await serverAudioTranscribe(
                    sourceURL: sourceURL, serverRel: rel,
                    resumeSec: resume, lang: lang, model: model,
                    isCancelled: isCancelled, progress: progress,
                    phase: phase, onCues: onCues,
                    waitIfPaused: waitIfPaused,
                    onRecognized: onRecognized) {
                    return cues
                }
            }
            // AVPlayer cannot open these containers at all
            // (WMV/TS/MKV/...): AVAssetExport/Reader get no audio
            // track, so pregeneration always failed and VLC-only
            // playback had no subtitles. Extract the audio with
            // libVLC itself (sout transcode to local WAV PCM) first,
            // then Whisper reads that local file as usual.
            let ext = sourceURL.pathExtension.lowercased()
            if ["ts", "m2ts", "mts", "mkv", "wmv", "avi", "flv", "webm",
                "rm", "rmvb", "mpg", "mpeg", "vob", "asf", "divx"].contains(ext) {
                let temp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("yuanku-pregen-vlc-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: temp) }
                do {
                    guard await waitIfPaused() else { throw PregenError.cancelled }
                    phase("VLC 抽取音频到本机")
                    try await vlcExtractAudio(from: sourceURL, to: temp,
                                              isCancelled: isCancelled,
                                              progress: { progress(0.25 * $0) },
                                              waitIfPaused: waitIfPaused)
                    phase("Whisper 识别中")
                    // Build 42: same reader retry as the other
                    // local-file paths (-11847/-11838/-1001
                    // timeout, backoff, same extracted WAV --
                    // no re-extract, no re-download).
                    return try await transcribeLocalWithRetry(
                        file: temp, attempt: 0,
                        lang: lang, model: model, isCancelled: isCancelled,
                        progress: { progress(0.25 + 0.60 * ($0 / 0.85)) },
                        onCues: onCues, waitIfPaused: waitIfPaused,
                        resumeSec: resume, onRecognized: onRecognized)
                } catch {
                    if isCancelled() { throw PregenError.cancelled }
                    if let e = error as? PregenError, e == .cancelled || e == .modelMissing { throw e }
                    let ns = error as NSError
                    // AVFoundation cannot open these containers at
                    // all: the export/download fallback only wastes
                    // a full download before -11828 Cannot Open
                    // (log 2026-12-21 11:08). Fail fast.
                    AppLog.write("pregen", "vlc extract failed domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription); no AV fallback for vlc-only container")
                    throw PregenError.readerFailed("VLC 抽取音频失败（\(ns.code)），此格式系统无法直接读取")
                }
            }
            // Cached download from an interrupted earlier run:
            // read it directly, no export, no re-download.
            if let cached = cachedSource(for: sourceURL) {
                guard await waitIfPaused() else { throw PregenError.cancelled }
                phase("Whisper 识别中")
                let cues = try await transcribeLocalWithRetry(
                    file: cached, attempt: 2, lang: lang, model: model,
                    isCancelled: isCancelled,
                    progress: { progress(0.25 + 0.60 * ($0 / 0.85)) },
                    onCues: onCues, waitIfPaused: waitIfPaused,
                    resumeSec: resume, onRecognized: onRecognized)
                clearCachedSource(for: sourceURL)
                return cues
            }
            var lastError: Error?
            for attempt in 1...2 {
                // Attempt 2 downloads into the deterministic
                // source cache (kept on failure for redo);
                // attempt 1 export stays a throwaway temp.
                let temp = attempt == 1
                    ? FileManager.default.temporaryDirectory
                        .appendingPathComponent("yuanku-pregen-\(UUID().uuidString).m4a")
                    : sourceCacheURL(for: sourceURL)
                defer { if attempt == 1 { try? FileManager.default.removeItem(at: temp) } }
                // Build 43: generation IO waits behind realtime
                // subtitles / playback before it starts, not
                // only at recognition chunk boundaries.
                guard await waitIfPaused() else { throw PregenError.cancelled }
                do {
                    if attempt == 1 {
                        phase("抽取音频到本机")
                        try await exportAudio(from: sourceURL, to: temp,
                                              isCancelled: isCancelled,
                                              progress: { progress(0.25 * $0) },
                                              waitIfPaused: waitIfPaused)
                    } else {
                        phase("下载视频到本机")
                        pruneSourceCache(keeping: temp)
                        try? FileManager.default.removeItem(at: temp)
                        try await downloadFile(from: sourceURL, to: temp,
                                               isCancelled: isCancelled,
                                               progress: { progress(0.25 * $0) },
                                               waitIfPaused: waitIfPaused)
                        try? sourceURL.absoluteString.write(
                            to: temp.appendingPathExtension("url"),
                            atomically: true, encoding: .utf8)
                    }
                    phase("Whisper 识别中")
                    let cues = try await transcribeLocalWithRetry(
                        file: temp, attempt: attempt, lang: lang, model: model,
                        isCancelled: isCancelled,
                        progress: { progress(0.25 + 0.60 * ($0 / 0.85)) },
                        onCues: onCues, waitIfPaused: waitIfPaused,
                        resumeSec: resume, onRecognized: onRecognized)
                    if attempt == 2 { clearCachedSource(for: sourceURL) }
                    return cues
                } catch {
                    if isCancelled() { throw PregenError.cancelled }
                    if let e = error as? PregenError, e == .cancelled || e == .noAudioTrack || e == .modelMissing { throw e }
                    let ns = error as NSError
                    AppLog.write("pregen", "attempt=\(attempt) (\(attempt == 1 ? "export" : "download")) failed domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription)")
                    lastError = error
                    if attempt == 2 {
                        let bytes = (try? FileManager.default.attributesOfItem(
                            atPath: temp.path)[.size] as? Int) ?? 0
                        if bytes > 0 {
                            AppLog.write("pregen", "keeping cached source download bytes=\(bytes) for retry/redo (no re-download)")
                        }
                    }
                    if attempt == 1 {
                        AppLog.write("pregen", "retrying with full download to local file")
                        phase("抽取失败，改下载到本机")
                        try? await Task.sleep(nanoseconds: 300_000_000)
                    }
                }
            }
            throw lastError ?? PregenError.readerFailed("未知错误")
        }
        // Build 43 SMB: the makeAsset() resource-loader reader
        // is the -11829 (file format not recognized) source --
        // AVFoundation cannot parse many SMB containers through
        // byte-range loading, and retrying the same reader
        // looped the same failure. SMB therefore extracts
        // audio with libVLC first (real smb:// URL rebuilt
        // from the yuanku-smb:// placeholder via
        // SMBStreaming.vlcURL, credentials in memory only,
        // never logged) into a local WAV, then recognizes that
        // local file with the usual retry/resume handling.
        // Only if VLC extraction/recognition fails before any
        // cue is emitted does ONE resource-loader reader
        // attempt run as last resort; -11829 there throws
        // immediately -- no same-path loop. Local file sources
        // keep the build-42 direct reader below, unchanged
        // apart from resume seek/filter.
        if scheme == "yuanku-smb" || scheme == "smb" {
            guard await waitIfPaused() else { throw PregenError.cancelled }
            let smbVLCURL: URL? = scheme == "smb" ? sourceURL
                : SMBStreaming.vlcURL(for: PlaylistItem(
                    url: sourceURL,
                    title: sourceURL.lastPathComponent
                        .removingPercentEncoding
                        ?? sourceURL.lastPathComponent))
            var emitted = false
            var vlcError: Error?
            if let smbVLCURL {
                let temp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("yuanku-pregen-smb-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: temp) }
                do {
                    phase("VLC 抽取音频到本机")
                    try await vlcExtractAudio(from: smbVLCURL, to: temp,
                                              isCancelled: isCancelled,
                                              progress: { progress(0.25 * $0) },
                                              waitIfPaused: waitIfPaused)
                    phase("Whisper 识别中")
                    return try await transcribeLocalWithRetry(
                        file: temp, attempt: 0,
                        lang: lang, model: model, isCancelled: isCancelled,
                        progress: { progress(0.25 + 0.60 * ($0 / 0.85)) },
                        onCues: { newCues in
                            if !newCues.isEmpty { emitted = true }
                            onCues(newCues)
                        },
                        waitIfPaused: waitIfPaused, resumeSec: resume,
                        onRecognized: onRecognized)
                } catch {
                    if isCancelled() { throw PregenError.cancelled }
                    if let e = error as? PregenError,
                       e == .cancelled || e == .modelMissing { throw e }
                    let ns = error as NSError
                    AppLog.write("pregen", "smb vlc extract/recognize failed domain=\(ns.domain) code=\(ns.code) emitted=\(emitted) \(error.localizedDescription)")
                    vlcError = error
                    if emitted { throw error }
                }
            } else {
                AppLog.write("pregen", "smb vlc url unavailable (descriptor/config missing); single resource-loader reader attempt")
            }
            // Last resort: one fresh resource-loader reader
            // attempt. Resume seeks the reader; cues shift
            // back to absolute time. Any failure (incl.
            // -11829) throws -- this path is never retried.
            phase("Whisper 识别中")
            do {
                let cues = try await transcribeOnce(
                    asset: makeAsset(), attempt: 1,
                    lang: lang, model: model, isCancelled: isCancelled,
                    progress: progress,
                    onCues: { onCues(shifted($0, by: resume)) },
                    waitIfPaused: waitIfPaused, startSec: resume,
                    onRecognized: onRecognized)
                return shifted(cues, by: resume)
            } catch {
                if isCancelled() { throw PregenError.cancelled }
                let ns = error as NSError
                AppLog.write("pregen", "smb reader last-resort failed domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription); no retry")
                throw vlcError ?? error
            }
        }
        // Local file: direct reader, fresh-asset retry on
        // interruption/timeout (build 42), resume seek with
        // one full-read filter fallback (build 43).
        guard await waitIfPaused() else { throw PregenError.cancelled }
        var lastError: Error?
        var seekSec = resume
        var emitted = false
        for attempt in 1...3 {
            let currentSeek = seekSec
            let transform: ([PregenCue]) -> [PregenCue] = { cues in
                currentSeek > 0 ? shifted(cues, by: resume)
                                : resumedFilter(cues, resumeSec: resume)
            }
            do {
                let cues = try await transcribeOnce(
                    asset: makeAsset(), attempt: attempt,
                    lang: lang, model: model,
                    isCancelled: isCancelled, progress: progress,
                    onCues: { newCues in
                        let out = transform(newCues)
                        if !out.isEmpty { emitted = true }
                        onCues(out)
                    },
                    waitIfPaused: waitIfPaused, startSec: currentSeek,
                    onRecognized: onRecognized)
                return transform(cues)
            } catch {
                if isCancelled() { throw PregenError.cancelled }
                if let e = error as? PregenError { throw e }
                let ns = error as NSError
                AppLog.write("pregen", "attempt=\(attempt) failed domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription)")
                lastError = error
                // Build 42: -1001 timeout retries like
                // -11847 interruption (total 3 attempts,
                // backoff below); only then does the task
                // get retained for the user.
                let retryable = ns.code == AVError.Code.operationCancelled.rawValue
                    || ns.code == -11847 || ns.code == -11838
                    || ns.code == NSURLErrorCancelled
                    || ns.code == NSURLErrorTimedOut
                    || error is CancellationError
                if retryable, attempt < 3 {
                    AppLog.write("pregen", "reader interrupted/timeout code=\(ns.code); auto-retry fresh asset (\(attempt)/2)")
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
                    continue
                }
                // Build 43: a seeked read that fails outright
                // (e.g. -11829) switches route once to a full
                // read with cue filtering, if nothing was
                // emitted yet. -11829 itself is never retried
                // on the same path.
                if seekSec > 0, !emitted, attempt < 3 {
                    AppLog.write("pregen", "seeked reader failed code=\(ns.code) resumeSec=\(String(format: "%.1f", resume)); one full-read fallback with cue filter")
                    seekSec = 0
                    continue
                }
                throw error
            }
        }
        throw lastError ?? PregenError.readerFailed("未知错误")
    }

    /// Build 43 protocol 0.3 capability probe: tolerant of
    /// schema shape ({"audioTrack":true},
    /// {"capabilities":{"audioTrack":true}},
    /// {"features":["audioTrack"]}, {"audioTrack":{...}})
    /// because a false positive only costs one /api/audio
    /// request that then 404s into the fallback, while a
    /// false negative would silently disable the feature.
    private static func capabilitiesAllowAudioTrack(_ obj: Any) -> Bool {
        if let dict = obj as? [String: Any] {
            for (key, value) in dict {
                let normalized = key.lowercased()
                    .replacingOccurrences(of: "_", with: "")
                    .replacingOccurrences(of: "-", with: "")
                if normalized == "audiotrack" || normalized == "audio" {
                    if let flag = value as? Bool, flag { return true }
                    if let text = value as? String,
                       ["true", "1", "yes"].contains(text.lowercased()) {
                        return true
                    }
                    if value is [String: Any] { return true }
                }
                if capabilitiesAllowAudioTrack(value) { return true }
            }
        } else if let array = obj as? [Any] {
            for value in array {
                if let text = value as? String {
                    let normalized = text.lowercased()
                        .replacingOccurrences(of: "_", with: "")
                        .replacingOccurrences(of: "-", with: "")
                    if normalized == "audiotrack" { return true }
                }
                if capabilitiesAllowAudioTrack(value) { return true }
            }
        }
        return false
    }

    /// Declared audio params from the handshake (protocol 0.3
    /// bitrate optimisation): target bitrate + the realtime
    /// factor the stream must sustain. Defaults match the
    /// pre-optimisation server (64kbps, 2x) when undeclared.
    private static func capabilitiesAudioParams(
        _ obj: Any) -> (bitrateKbps: Double, minFactor: Double) {
        var kbps = 64.0
        var factor = 2.0
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                for (key, v) in dict {
                    let k = key.lowercased()
                    if k == "bitratekbps" || k == "targetbitratekbps",
                       let n = v as? NSNumber, n.doubleValue > 0 {
                        kbps = n.doubleValue
                    }
                    if k == "minrealtimefactor",
                       let n = v as? NSNumber, n.doubleValue > 0 {
                        factor = n.doubleValue
                    }
                    walk(v)
                }
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(obj)
        return (kbps, factor)
    }

    /// Build 43 protocol 0.3 server audio track. Returns nil
    /// for ANY capability/sync/download/recognition failure
    /// that happens before cues are emitted, so the caller
    /// falls back to the build-42 export/download/VLC paths;
    /// throws only cancellation / missing model, or a
    /// recognition failure after cues already streamed (the
    /// checkpoint then holds progress and the next resume
    /// continues from there instead of duplicating work).
    ///
    /// Flow: GET same-origin /api/capabilities (login cookie
    /// header merged from HTTPCookieStorage + WKWebView, see
    /// cookieHeader) and confirm audioTrack, then stream
    /// GET /api/audio?rel=&startSec=resumeSec (ADTS) to a
    /// temp file under the IO pause gate, verifying the
    /// X-Yuanku-Audio-Sync-Trusted response header before
    /// accepting the body. Cue times are shifted by
    /// X-Yuanku-Audio-Offset-Sec (falling back to the
    /// requested resume point). A partial download is NOT
    /// retained: ADTS segments are independent and the next
    /// run simply re-requests from the checkpoint's
    /// recognizedThroughSec, which is the real resume point.
    private static func serverAudioTranscribe(
        sourceURL: URL, serverRel: String, resumeSec: Double,
        lang: String, model: WhisperModel,
        isCancelled: @escaping () -> Bool,
        progress: @escaping (Double) -> Void,
        phase: @escaping (String) -> Void,
        onCues: @escaping ([PregenCue]) -> Void,
        waitIfPaused: @escaping () async -> Bool,
        onRecognized: @escaping (Double) -> Void = { _ in }) async throws -> [PregenCue]? {
        guard var comps = URLComponents(url: sourceURL,
                                        resolvingAgainstBaseURL: false),
              comps.host != nil else { return nil }
        comps.user = nil; comps.password = nil
        comps.query = nil; comps.fragment = nil
        comps.path = "/api/capabilities"
        guard let capURL = comps.url else { return nil }
        guard await waitIfPaused() else { throw PregenError.cancelled }
        let cookie = await cookieHeader(for: sourceURL)
        var capRequest = URLRequest(url: capURL)
        // Handshake must be fast (server answers from memory);
        // 2s and we go local instead of stalling generation.
        capRequest.timeoutInterval = 2
        capRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cookie { capRequest.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let capConfig = URLSessionConfiguration.default
        capConfig.httpCookieStorage = nil
        capConfig.timeoutIntervalForRequest = 2
        capConfig.timeoutIntervalForResource = 2
        let handshakeT0 = Date()
        var declaredKbps = 64.0
        var minFactor = 2.0
        do {
            let (data, response) = try await URLSession(configuration: capConfig)
                .data(for: capRequest)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard status == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data)
            else {
                AppLog.write("pregen", "protocol0.3 capabilities unavailable status=\(status); fallback to local extraction")
                return nil
            }
            let params = capabilitiesAudioParams(obj)
            declaredKbps = params.bitrateKbps
            minFactor = params.minFactor
            AppLog.write("pregen", "protocol0.3 handshake ok status=\(status) kbps=\(Int(params.bitrateKbps)) minFactor=\(String(format: "%.1f", params.minFactor)) elapsedMs=\(Int(Date().timeIntervalSince(handshakeT0) * 1000))")
            guard capabilitiesAllowAudioTrack(obj) else {
                let keys = (obj as? [String: Any])?.keys.sorted()
                    .joined(separator: ",") ?? "?"
                AppLog.write("pregen", "protocol0.3 audioTrack not advertised keys=\(keys); fallback to local extraction")
                return nil
            }
        } catch {
            if isCancelled() { throw PregenError.cancelled }
            let ns = error as NSError
            AppLog.write("pregen", "protocol0.3 capabilities failed domain=\(ns.domain) code=\(ns.code); fallback to local extraction")
            return nil
        }
        // Audio stream from the checkpoint.
        let startText = resumeSec == resumeSec.rounded()
            ? String(Int(min(resumeSec, 1_000_000_000)))
            : String(format: "%.3f", resumeSec)
        comps.path = "/api/audio"
        // Strict rel encoding: queryItems leaves '&' raw and
        // truncates filenames containing it (build 75 fix).
        var relAllowed = CharacterSet.alphanumerics
        relAllowed.insert(charactersIn: "-._~/")
        let encodedRel = serverRel.addingPercentEncoding(
            withAllowedCharacters: relAllowed) ?? serverRel
        comps.percentEncodedQuery =
            "rel=\(encodedRel)&startSec=\(startText)"
        guard let audioURL = comps.url else { return nil }
        guard await waitIfPaused() else { throw PregenError.cancelled }
        phase("服务器抽取音频")
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanku-pregen-audio-\(UUID().uuidString).aac")
        defer { try? FileManager.default.removeItem(at: temp) }
        AppLog.write("pregen", "protocol0.3 audio download start startSec=\(startText) cookie=\(cookie != nil)")
        let delegate = PregenServerAudioDelegate(
            destination: temp, isCancelled: isCancelled,
            progress: { bytes, expected, durationSec in
                if expected > 0 {
                    progress(0.25 * min(1, Double(bytes) / Double(expected)))
                } else if let durationSec, durationSec > 0 {
                    // Chunked response: estimate from the
                    // declared bitrate so the bar moves;
                    // cosmetic only.
                    progress(min(0.24, 0.25 * Double(bytes)
                                 / (durationSec * declaredKbps * 125)))
                }
            })
        var audioRequest = URLRequest(url: audioURL)
        audioRequest.setValue("audio/*", forHTTPHeaderField: "Accept")
        if let cookie { audioRequest.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = nil
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: delegate,
                                 delegateQueue: nil)
        let monitor = ioPauseMonitor(
            taskProvider: { delegate.task }, isCancelled: isCancelled,
            waitIfPaused: waitIfPaused,
            onCancel: { delegate.markGateCancelled() })
        // Build 44: recognize while downloading. The ADTS
        // stream appends to `temp`; once ~96s of audio is on
        // disk (by declared bitrate) recognition starts on the
        // prefix, then each pass resumes from the recognized
        // second after ~64s more audio arrives. Cue times
        // shift by resumeSec + pass start (stream 0 == the
        // startSec point; the raw offset header is never
        // added). A pass that hits the growing EOF early
        // (partial last frame) just waits for more bytes;
        // failure after cues emitted surfaces with the
        // checkpoint intact, failure before any cue falls
        // back to local extraction exactly like build 43.
        defer {
            monitor.cancel()
            session.finishTasksAndInvalidate()
        }
        let downloadTask = Task {
            try await withCheckedThrowingContinuation {
                (cont: CheckedContinuation<PregenServerAudioOutcome, Error>) in
                delegate.continuation = cont
                delegate.task = session.dataTask(with: audioRequest)
                delegate.task?.resume()
            }
        }
        var recognized = 0.0
        var allCues: [PregenCue] = []
        var emitted = false
        var pass = 0
        var lastPassBytes = 0
        // Speed watchdog (bitrate handshake): the stream must
        // sustain >= minFactor x realtime audio-seconds, else
        // abort and fall back to local extraction. Sampled in
        // >=5s windows after an 8s startup grace; two bad
        // windows in a row = sustained. Suspended (pause gate)
        // windows are discarded, never counted against it.
        let downloadStart = Date()
        var sampleAt = downloadStart
        var sampleBytes = 0
        var badWindows = 0
        var slowAbort = false
        func checkSpeed() {
            if slowAbort || delegate.isFinished { return }
            if delegate.task?.state == .suspended {
                sampleAt = Date(); sampleBytes = delegate.bytesWritten
                return
            }
            let now = Date()
            let window = now.timeIntervalSince(sampleAt)
            guard window >= 5,
                  now.timeIntervalSince(downloadStart) >= 8 else { return }
            let kbps = delegate.headerBitrateKbps ?? declaredKbps
            guard kbps > 0 else { return }
            let audioSec = Double(delegate.bytesWritten - sampleBytes)
                * 8 / (kbps * 1000)
            let factor = audioSec / window
            sampleAt = now; sampleBytes = delegate.bytesWritten
            if factor >= minFactor {
                badWindows = 0
            } else {
                badWindows += 1
                AppLog.write("pregen", "protocol0.3 speed below floor factor=\(String(format: "%.2f", factor))x floor=\(String(format: "%.1f", minFactor))x kbps=\(Int(kbps)) mode=\(delegate.headerMode ?? "-") badWindows=\(badWindows)")
                if badWindows >= 2 { slowAbort = true }
            }
        }
        while true {
            if isCancelled() {
                delegate.task?.cancel()
                throw PregenError.cancelled
            }
            // Pass thresholds in audio-seconds via the declared
            // (or header-actual, for AAC copy) bitrate: ~96s to
            // start, ~64s more per pass, at any bitrate.
            let kbpsNow = delegate.headerBitrateKbps ?? declaredKbps
            let bytesPerSec = max(1, Int(kbpsNow * 125))
            let need = pass == 0 ? bytesPerSec * 96
                                 : lastPassBytes + bytesPerSec * 64
            while !delegate.isFinished && delegate.bytesWritten < need {
                if isCancelled() {
                    delegate.task?.cancel()
                    throw PregenError.cancelled
                }
                checkSpeed()
                if slowAbort { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if slowAbort {
                delegate.task?.cancel()
                AppLog.write("pregen", "protocol0.3 speed sustained below floor; abort server audio, fallback to local extraction emitted=\(emitted) recognizedSec=\(String(format: "%.1f", recognized))")
                if emitted {
                    // Checkpoint holds emitted cues; surface so
                    // redo resumes there instead of duplicating.
                    throw PregenError.readerFailed("服务器音频速度不达标，已保留断点")
                }
                return nil
            }
            checkSpeed()
            if delegate.bytesWritten == 0 { break }
            lastPassBytes = delegate.bytesWritten
            pass += 1
            phase("Whisper 识别中")
            let passStart = recognized
            AppLog.write("pregen", "protocol0.3 stream pass=\(pass) bytes=\(lastPassBytes) recognizedSec=\(String(format: "%.1f", recognized)) finished=\(delegate.isFinished)")
            do {
                _ = try await transcribeOnce(
                    asset: AVURLAsset(url: temp), attempt: pass,
                    lang: lang, model: model, isCancelled: isCancelled,
                    progress: { _ in
                        if let d = delegate.headerDurationSec, d > 0 {
                            progress(min(0.85, 0.85 * recognized / d))
                        }
                    },
                    onCues: { relCues in
                        let out = shifted(relCues,
                                          by: resumeSec + passStart)
                        if !out.isEmpty {
                            emitted = true
                            allCues.append(contentsOf: out)
                            onCues(out)
                        }
                    },
                    waitIfPaused: waitIfPaused,
                    startSec: recognized,
                    onRecognized: {
                        recognized = max(recognized, $0)
                        // Absolute video time for checkpoint.
                        onRecognized(resumeSec + recognized)
                    })
            } catch {
                if isCancelled() {
                    delegate.task?.cancel()
                    throw PregenError.cancelled
                }
                if let e = error as? PregenError,
                   e == .cancelled || e == .modelMissing {
                    delegate.task?.cancel()
                    throw e
                }
                let ns = error as NSError
                AppLog.write("pregen", "protocol0.3 stream pass=\(pass) failed domain=\(ns.domain) code=\(ns.code) recognizedSec=\(String(format: "%.1f", recognized)) emitted=\(emitted) finished=\(delegate.isFinished)")
                if delegate.isFinished {
                    if emitted { throw error }
                    break
                }
                // Growing-file EOF: wait for more audio and
                // retry from the recognized second.
                lastPassBytes = delegate.bytesWritten
                continue
            }
            if delegate.isFinished {
                // Bytes that arrived during the last pass may
                // hold unrecognized audio: one more pass.
                if delegate.bytesWritten > lastPassBytes
                    && recognized > passStart { continue }
                break
            }
            if recognized <= passStart {
                lastPassBytes = delegate.bytesWritten
            }
        }
        let outcome = try await downloadTask.value
        switch outcome {
        case .fallback(let reason):
            AppLog.write("pregen", "protocol0.3 audio fallback reason=\(reason) emitted=\(emitted)")
            if emitted {
                throw PregenError.readerFailed("服务器音频中断：\(reason)")
            }
            return nil
        case .downloaded(_, let durationSec, let bytes):
            guard bytes > 0 || emitted else {
                AppLog.write("pregen", "protocol0.3 audio empty; fallback to local extraction")
                return nil
            }
            AppLog.write("pregen", "protocol0.3 stream done bytes=\(bytes) passes=\(pass) recognizedSec=\(String(format: "%.1f", recognized)) durationSec=\(durationSec.map { String(format: "%.1f", $0) } ?? "-") cues=\(allCues.count)")
            progress(0.85)
            return allCues.sorted { $0.start < $1.start }
        }
    }

    /// Audio extraction via libVLC sout transcode (second player
    /// instance, no drawable): WMV/TS/... -> local 16kHz mono WAV
    /// that AVAssetReader + Whisper can read. Login cookies are
    /// copied into the media cookie jar exactly like playback
    /// (libVLC ignores iOS/WKWebView storage). Polls state/file
    /// size; cancellation stops the extractor.
    @MainActor
    private static func vlcExtractAudio(from url: URL, to temp: URL,
                                        isCancelled: @escaping () -> Bool,
                                        progress: @escaping (Double) -> Void,
                                        waitIfPaused: @escaping () async -> Bool = { true }) async throws {
        AppLog.write("pregen", "vlc extract start ext=\(url.pathExtension.lowercased())")
        var byName: [String: HTTPCookie] = [:]
        for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] {
            byName[cookie.name] = cookie
        }
        let webCookies = await WKWebsiteDataStore.default()
            .httpCookieStore.allCookies()
        if let host = url.host {
            for cookie in webCookies
            where cookie.domain == host
                || host.hasSuffix(cookie.domain.hasPrefix(".")
                    ? cookie.domain : "." + cookie.domain) {
                byName[cookie.name] = cookie
            }
        }
        guard let media = VLCMedia(url: url) else {
            throw PregenError.readerFailed("VLC 无法打开音频源")
        }
        if let host = url.host {
            for cookie in byName.values {
                _ = media.storeCookie("\(cookie.name)=\(cookie.value)",
                                      forHost: host,
                                      path: cookie.path.isEmpty ? "/" : cookie.path)
            }
        }
        media.addOption(":network-caching=1000")
        media.addOption(":no-video")
        media.addOption(":sout=#transcode{vcodec=none,acodec=s16l,channels=1,samplerate=16000}:std{access=file,mux=wav,dst=\(temp.path)}")
        media.addOption(":sout-keep")
        // Build 43: extraction IO waits behind realtime
        // subtitles / playback before it starts, and pauses
        // the extractor mid-run (see poll loop).
        guard await waitIfPaused() else { throw PregenError.cancelled }
        let extractor = VLCMediaPlayer()
        extractor.media = media
        extractor.play()
        var sawActive = false
        var lastBytes = 0
        var lastGrowthAt = Date()
        var lastLogAt = Date()
        var startedAt = Date()
        var lastGateCheck = Date()
        while true {
            if isCancelled() {
                extractor.stop()
                throw PregenError.cancelled
            }
            // Build 43 IO pause gate, probed every ~2s: while
            // realtime subtitles / playback own the device the
            // extractor is paused (no SMB/network bandwidth),
            // then resumed. Stall/start clocks are shifted by
            // the paused duration so a long pause is not read
            // as a hung extraction. Gate false = job cancelled.
            if Date().timeIntervalSince(lastGateCheck) >= 2 {
                lastGateCheck = Date()
                if let waiter = await checkPauseGate(waitIfPaused) {
                    // Explicit set-pause (not toggle): harmless
                    // if already stopped, covers buffering too.
                    extractor.pause()
                    AppLog.write("pregen", "vlc extract paused (realtime/playback pause)")
                    let pauseStart = Date()
                    let ok = await waiter.value
                    let pausedFor = Date().timeIntervalSince(pauseStart)
                    if !ok || isCancelled() {
                        extractor.stop()
                        throw PregenError.cancelled
                    }
                    startedAt = startedAt.addingTimeInterval(pausedFor)
                    lastGrowthAt = lastGrowthAt.addingTimeInterval(pausedFor)
                    lastLogAt = Date()
                    lastGateCheck = Date()
                    // Only resume a paused extractor; play() on a
                    // stopped one would restart the extraction.
                    if extractor.state == .paused { extractor.play() }
                    AppLog.write("pregen", "vlc extract resumed after pause pausedSec=\(Int(pausedFor))")
                }
            }
            let state = extractor.state
            if state == .playing || state == .opening {
                sawActive = true
            }
            let bytes = (try? FileManager.default.attributesOfItem(
                atPath: temp.path)[.size] as? Int) ?? 0
            if bytes > lastBytes {
                lastBytes = bytes
                lastGrowthAt = Date()
            }
            let totalMs = Double(extractor.media?.length.intValue ?? 0)
            let nowMs = Double(extractor.time.intValue)
            if totalMs > 0 {
                // Sout clock often stays 0 while bytes grow;
                // estimate from output size (16kHz mono s16 =
                // 32KB/s) so the progress bar actually moves.
                let byTime = nowMs > 0 ? nowMs / totalMs : 0
                let byBytes = Double(bytes) / max(totalMs / 1000 * 32000, 1)
                progress(min(max(byTime, byBytes), 0.99))
            }
            if Date().timeIntervalSince(lastLogAt) >= 10 {
                lastLogAt = Date()
                AppLog.write("pregen", "vlc extract progress state=\(state.rawValue) bytes=\(bytes) timeMs=\(Int(nowMs)) totalMs=\(Int(totalMs)) elapsed=\(Int(Date().timeIntervalSince(startedAt)))s")
            }
            if sawActive && (state == .stopped || state == .stopping || state == .error) {
                break
            }
            // Never started, or output stalled for 60s: give up so
            // the AV fallback / error path can run instead of
            // hanging generation forever.
            if (!sawActive && Date().timeIntervalSince(startedAt) > 30)
                || (sawActive
                    && Date().timeIntervalSince(lastGrowthAt) > 45) {
                extractor.stop()
                throw PregenError.readerFailed("VLC 抽取音频无进展 state=\(state.rawValue) bytes=\(bytes)")
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        extractor.stop()
        progress(1)
        let bytes = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? Int) ?? 0
        AppLog.write("pregen", "vlc extract done bytes=\(bytes) cookies=\(byName.count)")
        guard bytes > 0 else {
            throw PregenError.readerFailed("VLC 抽取音频为空")
        }
    }

    /// Audio-only export to a local .m4a. Polls progress/cancel.
    /// Build 43 IO pause gate: AVAssetExportSession cannot be
    /// suspended, so a mid-export pause cancels the export,
    /// waits for the gate, and restarts it -- generation IO
    /// must not compete with realtime subtitles / playback
    /// bandwidth. Restarts are capped; past the cap the export
    /// runs ungated so the job always makes progress.
    private static func exportAudio(from url: URL, to temp: URL,
                                    isCancelled: @escaping () -> Bool,
                                    progress: @escaping (Double) -> Void,
                                    waitIfPaused: @escaping () async -> Bool = { true }) async throws {
        var exportAttempt = 0
        while true {
            exportAttempt += 1
            guard await waitIfPaused() else { throw PregenError.cancelled }
            try? FileManager.default.removeItem(at: temp)
            let asset = AVURLAsset(url: url)
            AppLog.write("pregen", "export audio start attempt=\(exportAttempt)")
            guard let session = AVAssetExportSession(asset: asset,
                                                     presetName: AVAssetExportPresetAppleM4A) else {
                throw PregenError.readerFailed("无法创建音频导出")
            }
            session.outputURL = temp
            session.outputFileType = .m4a
            session.shouldOptimizeForNetworkUse = false
            let task = Task { await session.export() }
            var pausedMidExport = false
            var lastGateCheck = Date()
            while session.status == .waiting || session.status == .exporting {
                if isCancelled() { session.cancelExport(); throw PregenError.cancelled }
                progress(Double(session.progress))
                if exportAttempt <= 20,
                   Date().timeIntervalSince(lastGateCheck) >= 2 {
                    lastGateCheck = Date()
                    if let waiter = await checkPauseGate(waitIfPaused) {
                        AppLog.write("pregen", "export audio paused mid-export; cancelling export to yield bandwidth, will restart after pause")
                        session.cancelExport()
                        _ = await task.value
                        let ok = await waiter.value
                        if !ok || isCancelled() { throw PregenError.cancelled }
                        pausedMidExport = true
                        break
                    }
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if pausedMidExport { continue }
            _ = await task.value
            progress(1)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? Int) ?? 0
            AppLog.write("pregen", "export audio done status=\(session.status.rawValue) bytes=\(bytes)")
            if session.status == .cancelled { throw AVError(.operationCancelled) }
            guard session.status == .completed, bytes > 0 else {
                throw session.error ?? PregenError.readerFailed("音频导出失败")
            }
            return
        }
    }

    /// Full download to a local temp file (fallback). The temp file
    /// is moved synchronously inside didFinishDownloadingTo —
    /// moving it later races CFNetwork deleting it (the model
    /// 保存失败 bug).
    private static func downloadFile(from url: URL, to temp: URL,
                                     isCancelled: @escaping () -> Bool,
                                     progress: @escaping (Double) -> Void,
                                     waitIfPaused: @escaping () async -> Bool = { true }) async throws {
        // Build 28: a dropped connection (-1005, e.g. PiP flash /
        // app suspended mid-download) retries automatically,
        // resuming from NSURLSessionDownloadTaskResumeData when
        // the system provides it, instead of failing generation.
        var resumeData: Data?
        var lastError: Error?
        for attempt in 1...5 {
            if isCancelled() { throw PregenError.cancelled }
            // Build 43: download IO waits behind realtime
            // subtitles / playback before each attempt, and
            // the monitor below suspends the task mid-download
            // while paused (resume data path unchanged).
            guard await waitIfPaused() else { throw PregenError.cancelled }
            AppLog.write("pregen", "download start attempt=\(attempt) resume=\(resumeData != nil)")
            let delegate = PregenDownloadDelegate(destination: temp, isCancelled: isCancelled,
                                                 progress: progress)
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let monitor = ioPauseMonitor(
                taskProvider: { delegate.task }, isCancelled: isCancelled,
                waitIfPaused: waitIfPaused,
                onCancel: { delegate.markGateCancelled() })
            do {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    delegate.continuation = cont
                    if let resumeData {
                        delegate.task = session.downloadTask(withResumeData: resumeData)
                    } else {
                        delegate.task = session.downloadTask(with: url)
                    }
                    delegate.task?.resume()
                }
                monitor.cancel()
                session.finishTasksAndInvalidate()
                let bytes = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? Int) ?? 0
                AppLog.write("pregen", "download done bytes=\(bytes) attempts=\(attempt)")
                guard bytes > 0 else { throw PregenError.readerFailed("下载文件为空") }
                return
            } catch {
                monitor.cancel()
                session.finishTasksAndInvalidate()
                if isCancelled() || delegate.isGateCancelled { throw PregenError.cancelled }
                if let e = error as? PregenError, e == .cancelled { throw e }
                lastError = error
                resumeData = delegate.resumeData
                    ?? (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                let ns = error as NSError
                AppLog.write("pregen", "download attempt=\(attempt) failed domain=\(ns.domain) code=\(ns.code) resumeData=\(resumeData?.count ?? 0) \(error.localizedDescription)")
                guard attempt < 5 else { break }
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
            }
        }
        throw lastError ?? PregenError.readerFailed("下载失败")
    }

    private static func transcribeOnce(asset: AVAsset, attempt: Int, lang: String,
                                       model: WhisperModel,
                                       isCancelled: @escaping () -> Bool,
                                       progress: @escaping (Double) -> Void,
                                       onCues: @escaping ([PregenCue]) -> Void = { _ in },
                                       waitIfPaused: @escaping () async -> Bool = { true },
                                       startSec: Double = 0,
                                       onRecognized: @escaping (Double) -> Void = { _ in }) async throws -> [PregenCue] {
        AppLog.write("pregen", "reader attempt=\(attempt) loading tracks startSec=\(String(format: "%.1f", startSec))")
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { throw PregenError.noAudioTrack }
        let duration = try await asset.load(.duration).seconds
        AppLog.write("pregen", "reader attempt=\(attempt) tracks=\(tracks.count) durationSec=\(duration.isFinite ? Int(duration) : -1)")
        // Build 43 resume seek: startSec > 0 reads only from
        // the checkpoint; chunk sample counting still starts
        // at 0, so cue times are relative to startSec and the
        // caller shifts them back to absolute time. Resume at
        // or past the end means recognition already finished:
        // return no cues rather than re-reading shifted-wrong.
        // startSec == 0 is the exact build-42 path.
        if startSec > 0, duration.isFinite, startSec >= duration {
            AppLog.write("pregen", "reader resume startSec=\(String(format: "%.1f", startSec)) >= durationSec=\(Int(duration)); nothing left to recognize")
            progress(0.85)
            return []
        }
        let seekSec = (startSec.isFinite && startSec > 0
                       && duration.isFinite && startSec < duration)
            ? startSec : 0
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw PregenError.readerFailed("无法读取音轨") }
        reader.add(output)
        if seekSec > 0 {
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: seekSec, preferredTimescale: 600),
                end: CMTime(seconds: duration, preferredTimescale: 600))
            AppLog.write("pregen", "reader seeked to startSec=\(String(format: "%.1f", seekSec)) (cue times relative, caller shifts)")
        }
        guard reader.startReading() else {
            // Throw the underlying error unwrapped so retry logic
            // sees -11838 instead of a PregenError it rethrows.
            let ns = reader.error as NSError?
            AppLog.write("pregen", "reader startReading failed domain=\(ns?.domain ?? "?") code=\(ns?.code ?? 0)")
            throw reader.error ?? PregenError.readerFailed("未知错误")
        }
        let chunkSamples = 16000 * 30
        var chunk: [Float] = []
        chunk.reserveCapacity(chunkSamples)
        var chunkStartSample = 0
        var totalSamples = 0
        var cues: [PregenCue] = []

        var chunkIndex = 0
        let readerT0 = Date()
        func flush() async throws {
            guard chunk.count > 1600 else { chunk = []; return }
            if isCancelled() {
                AppLog.write("pregen", "whisper chunk cancelled index=\(chunkIndex) cues=\(cues.count)")
                throw PregenError.cancelled
            }
            // Chunk-boundary pause (build 40): realtime
            // subtitles own the Neural Engine; this chunk
            // waits intact (samples already read, reader
            // idle) and infers when realtime ends. The
            // chunk in flight when realtime started always
            // finishes -- pause never interrupts inference.
            guard await waitIfPaused() else {
                reader.cancelReading()
                throw PregenError.cancelled
            }
            let samples = chunk
            let offset = Double(chunkStartSample) / 16000.0
            chunk = []
            chunkStartSample = totalSamples
            chunkIndex += 1
            let chunkT0 = Date()
            let segments: [(start: Double, end: Double, text: String)]
            do {
                segments = try await transcribeChunk(samples, lang: lang, model: model)
            } catch {
                let ns = error as NSError
                AppLog.write("pregen", "whisper chunk failed index=\(chunkIndex) offsetSec=\(String(format: "%.1f", offset)) domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription)")
                throw error
            }
            let inferSec = Date().timeIntervalSince(chunkT0)
            let audioSec = Double(samples.count) / 16000.0
            // Absolute position for progress/log; cue offsets
            // stay relative to the seek point (build 43).
            let doneSec = seekSec + Double(totalSamples) / 16000.0
            let pct = (duration.isFinite && duration > 0)
                ? Int(min(100, doneSec / duration * 100)) : -1
            var newCues: [PregenCue] = []
            for seg in segments {
                let text = PregenCue.clean(seg.text)
                guard !text.isEmpty else { continue }
                let start = offset + seg.start
                var end = offset + seg.end
                if end <= start { end = start + 2 }
                newCues.append(PregenCue(start: start, end: end, original: text, translated: ""))
            }
            cues.append(contentsOf: newCues)
            onRecognized(doneSec)
            AppLog.write("pregen", "whisper chunk index=\(chunkIndex) offsetSec=\(String(format: "%.1f", offset)) audioSec=\(String(format: "%.1f", audioSec)) inferSec=\(String(format: "%.2f", inferSec)) speedX=\(inferSec > 0 ? String(format: "%.1f", audioSec / inferSec) : "?") segments=\(segments.count) cuesSoFar=\(cues.count) progressPct=\(pct) elapsedSec=\(String(format: "%.1f", Date().timeIntervalSince(readerT0)))")
            // Pipeline hand-off (build 33): translate this
            // chunk's cues while the next chunk recognizes.
            if !newCues.isEmpty { onCues(newCues) }
            if duration.isFinite, duration > 0 {
                progress(min(0.85, 0.85 * (seekSec + Double(totalSamples) / 16000.0) / duration))
            }
        }

        AppLog.write("pregen", "reader attempt=\(attempt) reading")
        var loggedFirstBuffer = false
        while reader.status == .reading {
            if isCancelled() { reader.cancelReading(); throw PregenError.cancelled }
            guard let sample = output.copyNextSampleBuffer() else { break }
            if !loggedFirstBuffer {
                loggedFirstBuffer = true
                AppLog.write("pregen", "reader attempt=\(attempt) first buffer")
            }
            let floats = Self.floats(from: sample)
            if floats.isEmpty { continue }
            var index = 0
            while index < floats.count {
                let take = min(chunkSamples - chunk.count, floats.count - index)
                chunk.append(contentsOf: floats[index..<(index + take)])
                index += take
                totalSamples += take
                if chunk.count >= chunkSamples { try await flush() }
            }
        }
        if reader.status == .failed {
            let ns = reader.error as NSError?
            AppLog.write("pregen", "reader failed domain=\(ns?.domain ?? "?") code=\(ns?.code ?? 0) samples=\(totalSamples)")
            throw reader.error ?? PregenError.readerFailed("未知错误")
        }
        AppLog.write("pregen", "reader done samples=\(totalSamples) audioSec=\(String(format: "%.1f", Double(totalSamples) / 16000.0)) cues=\(cues.count) chunks=\(chunkIndex) elapsedSec=\(String(format: "%.1f", Date().timeIntervalSince(readerT0)))")
        try await flush()
        progress(0.85)
        let sorted = cues.sorted { $0.start < $1.start }
        AppLog.write("pregen", "whisper transcribeOnce done cues=\(sorted.count) firstStart=\(sorted.first.map { String(format: "%.1f", $0.start) } ?? "-") lastEnd=\(sorted.last.map { String(format: "%.1f", $0.end) } ?? "-")")
        return sorted
    }

    private static func transcribeChunk(_ samples: [Float], lang: String,
                                        model: WhisperModel) async throws -> [(start: Double, end: Double, text: String)] {
        // Build 50: WhisperKit (Neural Engine) is the only
        // pre-generation engine; the Whisper.cpp route is gone.
        try await WhisperKitPregen.shared.transcribe(
            samples: samples, lang: lang, model: model)
    }

    /// Float samples from a LinearPCM Float32 mono sample buffer.
    private static func floats(from sample: CMSampleBuffer) -> [Float] {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return [] }
        let length = CMBlockBufferGetDataLength(block)
        guard length >= 4 else { return [] }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length,
                                       destination: raw.baseAddress!)
        }
        guard status == noErr else { return [] }
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
    }
}


/// Build 43 protocol 0.3 audio download outcome: either a
/// complete ADTS file with its sync offset, or a fallback
/// reason (404 / sync untrusted / network) for the caller to
/// run the build-42 local extraction instead.
enum PregenServerAudioOutcome {
    case downloaded(offsetSec: Double, durationSec: Double?, bytes: Int)
    case fallback(String)
}

/// Streaming delegate for GET /api/audio (build 43): verifies
/// status + X-Yuanku-Audio-Sync-Trusted in the response
/// headers BEFORE accepting the body (untrusted sync aborts
/// immediately, no wasted bandwidth), then appends ADTS data
/// to the temp file as it arrives. Header name variants are
/// accepted for offset/duration, but sync-trusted must be
/// present and true -- missing counts as untrusted, because
/// silently mis-synced subtitles are worse than the slower
/// local path.
final class PregenServerAudioDelegate: NSObject, URLSessionDataDelegate {
    let destination: URL
    let isCancelled: () -> Bool
    let progress: (Int, Int64, Double?) -> Void
    var continuation: CheckedContinuation<PregenServerAudioOutcome, Error>?
    var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var bytes = 0
    private var offsetSec: Double?
    private var durationSec: Double?
    private var bitrateKbps: Double?
    private var mode: String?
    private var fallbackReason: String?
    private var gateCancelled = false
    private var finished = false
    private let lock = NSLock()

    init(destination: URL, isCancelled: @escaping () -> Bool,
         progress: @escaping (Int, Int64, Double?) -> Void) {
        self.destination = destination
        self.isCancelled = isCancelled
        self.progress = progress
    }

    func markGateCancelled() {
        lock.lock(); gateCancelled = true; lock.unlock()
    }
    private var isGateCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return gateCancelled
    }
    // Build 44 streaming recognition reads these while the
    // download is still running.
    var bytesWritten: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    var headerDurationSec: Double? {
        lock.lock(); defer { lock.unlock() }; return durationSec
    }
    var headerBitrateKbps: Double? {
        lock.lock(); defer { lock.unlock() }; return bitrateKbps
    }
    var headerMode: String? {
        lock.lock(); defer { lock.unlock() }; return mode
    }

    private func finish(_ result: Result<PregenServerAudioOutcome, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        try? handle?.close()
        handle = nil
        cont?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            fallbackReason = "non-http response"
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 else {
            fallbackReason = "http \(http.statusCode)"
            completionHandler(.cancel)
            return
        }
        func header(_ names: [String]) -> String? {
            for name in names {
                if let value = http.value(forHTTPHeaderField: name) {
                    return value.trimmingCharacters(in: .whitespaces)
                }
            }
            return nil
        }
        let trustedText = header(["X-Yuanku-Audio-Sync-Trusted",
                                  "X-Yuanku-Sync-Trusted",
                                  "Sync-Trusted"])?.lowercased()
        guard trustedText == "true" || trustedText == "1"
                || trustedText == "yes" else {
            fallbackReason = "sync-trusted=\(trustedText ?? "missing")"
            completionHandler(.cancel)
            return
        }
        offsetSec = header(["X-Yuanku-Audio-Offset-Sec",
                            "X-Yuanku-Offset-Sec",
                            "X-Yuanku-Audio-Offset"]).flatMap(Double.init)
        lock.lock()
        bitrateKbps = header(["X-Yuanku-Audio-Bitrate-Kbps"])
            .flatMap(Double.init)
        mode = header(["X-Yuanku-Audio-Mode"])
        durationSec = header(["X-Yuanku-Audio-Duration-Sec",
                              "X-Yuanku-Audio-Duration",
                              "X-Yuanku-Duration-Sec",
                              "X-Yuanku-Duration"]).flatMap(Double.init)
        lock.unlock()
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        handle = try? FileHandle(forWritingTo: destination)
        guard handle != nil else {
            fallbackReason = "cannot create temp file"
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        if isCancelled() || isGateCancelled {
            dataTask.cancel()
            return
        }
        do {
            try handle?.write(contentsOf: data)
        } catch {
            fallbackReason = "temp write failed"
            dataTask.cancel()
            return
        }
        lock.lock(); bytes += data.count; lock.unlock()
        progress(bytes, dataTask.response?.expectedContentLength ?? -1,
                 durationSec)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if isCancelled() || isGateCancelled {
            finish(.failure(PregenError.cancelled))
            return
        }
        if let fallbackReason {
            finish(.success(.fallback(fallbackReason)))
            return
        }
        if let error {
            let ns = error as NSError
            finish(.success(.fallback(
                "download domain=\(ns.domain) code=\(ns.code)")))
            return
        }
        // Offset header absent: the stream is trusted to start
        // at the requested resume point; caller substitutes it
        // via offsetSec == nil -> handled below with -1 marker
        // replaced by resumeSec in serverAudioTranscribe.
        finish(.success(.downloaded(offsetSec: offsetSec ?? -1,
                                     durationSec: durationSec,
                                     bytes: bytes)))
    }
}

/// URLSession download delegate for the pregen full-download
/// fallback: progress + cancellation + synchronous temp move.
final class PregenDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let destination: URL
    let isCancelled: () -> Bool
    let progress: (Double) -> Void
    var continuation: CheckedContinuation<Void, Error>?
    var task: URLSessionDownloadTask?
    private var moveError: Error?
    private(set) var resumeData: Data?
    private var finished = false
    private var gateCancelled = false
    private let lock = NSLock()

    /// Build 43: IO pause gate cancelled the job; distinct
    /// from a network drop so downloadFile does not retry.
    func markGateCancelled() {
        lock.lock(); gateCancelled = true; lock.unlock()
    }
    var isGateCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return gateCancelled
    }

    init(destination: URL, isCancelled: @escaping () -> Bool,
         progress: @escaping (Double) -> Void) {
        self.destination = destination
        self.isCancelled = isCancelled
        self.progress = progress
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if isCancelled() { downloadTask.cancel(); return }
        if totalBytesExpectedToWrite > 0 {
            progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            moveError = PregenError.readerFailed("下载失败 HTTP \(http.statusCode)")
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            // Copy fallback, still synchronous in this callback.
            do { try FileManager.default.copyItem(at: location, to: destination) }
            catch { moveError = error }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error {
            resumeData = (error as NSError)
                .userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        }
        if isCancelled() || isGateCancelled {
            finish(.failure(PregenError.cancelled)); return
        }
        if let moveError { finish(.failure(moveError)); return }
        if let error { finish(.failure(error)); return }
        finish(.success(()))
    }
}

/// WhisperKit pre-generation engine (v1.2.0 baseline: CoreML
/// prediction queue capped at 2 on non-macOS, fixing whole
/// segments vanishing on the Neural Engine). The only
/// pre-generation engine since build 50 removed Whisper.cpp;
/// realtime subtitles stay Apple.
actor WhisperKitPregen {
    static let shared = WhisperKitPregen()
    private var pipe: WhisperKit?
    private var loadedModel: WhisperModel?

    func unload(model: WhisperModel) {
        if loadedModel == model {
            pipe = nil; loadedModel = nil
            AppLog.write("pregen", "whisperkit unloaded model=\(model.kitName) (model deleted)")
        }
    }

    func pipeline(model: WhisperModel) async throws -> WhisperKit {
        if let pipe, loadedModel == model { return pipe }
        let name = model.kitName
        AppLog.write("pregen", "whisperkit loading model=\(name)")
        // Build 51: the model download goes through
        // WhisperKitModelManager (dual-source official/mirror,
        // progress + speed published to Settings, cancellable,
        // deletable) instead of WhisperKit init downloading
        // silently. Generation-triggered downloads therefore
        // show the same state as manual ones.
        //
        // Build 53: tokenizer files ship inside the model
        // folder (downloaded with the model, or topped up by
        // ensureDownloaded for pre-53 installs) and loading
        // is download:false with tokenizerFolder pinned to
        // that folder -- zero network at load. Build 52 left
        // the tokenizer to WhisperKit init, which fetched it
        // from openai/whisper-<tier> at load time; on a
        // mainland connection both hosts timed out and
        // generation sat in loading for 131s before failing
        // even though the 1.5GB model was already on disk.
        let folder = try await WhisperKitModelManager.shared
            .ensureDownloaded(model)
        do {
            let config = WhisperKitConfig(model: name,
                                          modelFolder: folder.path,
                                          tokenizerFolder: folder,
                                          download: false)
            let p = try await WhisperKit(config)
            pipe = p; loadedModel = model
            AppLog.write("pregen", "whisperkit loaded model=\(name) local=true network=none")
            return p
        } catch {
            AppLog.write("pregen", "whisperkit load failed model=\(name) local=true error=\(error.localizedDescription)")
            throw error
        }
    }

    func transcribe(samples: [Float], lang: String,
                    model: WhisperModel) async throws -> [(start: Double, end: Double, text: String)] {
        let p = try await pipeline(model: model)
        let options = DecodingOptions(
            task: .transcribe,
            language: lang == "yue" ? "zh" : lang,
            temperature: 0,
            detectLanguage: false,
            chunkingStrategy: .vad)
        let results = try await p.transcribe(audioArray: samples,
                                             decodeOptions: options)
        return results.flatMap { r in
            r.segments.map { (start: Double($0.start),
                              end: Double($0.end),
                              text: $0.text) }
        }
    }
}

/// Build 51: WhisperKit model management for 设置 › AI 字幕.
/// Each tier shows real state (未下载 / 下载中 %·速度 /
/// 已下载·占用 / 失败), manual download with the build-50
/// dual source (official HuggingFace, hf-mirror fallback,
/// last-successful first), cancel, and delete. Generation
/// calls ensureDownloaded, so auto-downloads publish the
/// same state. Downloaded folders are found by scanning the
/// library's known cache roots (plus the path remembered
/// from our own downloads), so models fetched before
/// build 51 still show as downloaded and can be deleted.
///
/// Build 52: downloads are self-managed per file instead of
/// WhisperKit.download. Build 51 on a mainland connection
/// sat at 0% on the official host and 取消 did nothing:
/// cancel only flagged the task and waited for the library
/// to throw, which never came while its internal session
/// was hung connecting. Now each file is a URLSession
/// download we own -- cancel invalidates the session and
/// the UI returns to 未下载 immediately (generation token
/// discards any late result), progress is real bytes, a
/// 15s file-list / 30s no-data timeout abandons a hung
/// host and resumes completed files from the other source,
/// and the mirror is tried first when no source has
/// succeeded before. Files land in a .partial staging
/// folder and move into place only when complete.
///
/// Build 53: tokenizer files download with the model
/// into the same folder and loading is zero-network
/// (build 52 fetched the tokenizer at load and hung
/// 131s on mainland timeouts); in-flight files stream
/// to .part with Range resume across hosts/retries/
/// cancels (build 52 kept only completed files, so a
/// mid-weight.bin stall kept partialKeptMB=0).
enum WKModelState: Equatable {
    case notDownloaded
    case downloading(percent: Int, speedMBs: Double, host: String)
    case downloaded(bytes: Int64)
    case failed(String)
}

@MainActor
final class WhisperKitModelManager: ObservableObject {
    static let shared = WhisperKitModelManager()
    @Published private(set) var states: [WhisperModel: WKModelState] = [:]
    private var tasks: [WhisperModel: Task<URL, Error>] = [:]
    /// Build 52: one generation token per download round.
    /// Cancel clears it, so a late-finishing abandoned round
    /// can neither flip the UI back nor move files into
    /// place, and its cleanup cannot delete a newer round's
    /// staging folder.
    private var generations: [WhisperModel: UUID] = [:]
    private var downloaders: [WhisperModel: WKFileDownloader] = [:]
    private var lastLoggedPercent: [WhisperModel: Int] = [:]
    private init() { refresh() }

    // MARK: - State / disk scan

    func refresh() {
        Task.detached(priority: .utility) {
            var found: [WhisperModel: WKModelState] = [:]
            for model in WhisperModel.allCases {
                let folders = Self.modelFolders(for: model)
                if let primary = folders.max(by: {
                    Self.folderSize($0) < Self.folderSize($1) }) {
                    found[model] = .downloaded(bytes: Self.folderSize(primary))
                } else {
                    found[model] = .notDownloaded
                }
            }
            await MainActor.run {
                for (model, state) in found
                where self.tasks[model] == nil {
                    self.states[model] = state
                }
            }
        }
    }

    nonisolated private static func rememberedKey(_ model: WhisperModel) -> String {
        "whisperKitFolder.\(model.rawValue)"
    }

    /// All on-disk folders that look like this tier's model
    /// (remembered download path + library cache roots).
    nonisolated static func modelFolders(for model: WhisperModel) -> [URL] {
        let fm = FileManager.default
        var result: [URL] = []
        func consider(_ url: URL) {
            guard isModelFolder(url),
                  !result.contains(where: { $0.path == url.path })
            else { return }
            result.append(url)
        }
        if let path = UserDefaults.standard.string(
            forKey: rememberedKey(model)) {
            consider(URL(fileURLWithPath: path))
        }
        let bases = [FileManager.SearchPathDirectory.documentDirectory,
                     .cachesDirectory, .applicationSupportDirectory]
            .compactMap { fm.urls(for: $0, in: .userDomainMask).first }
        let suffixes = ["huggingface/models/argmaxinc/whisperkit-coreml",
                        "huggingface/hub", "huggingface/models",
                        "models/argmaxinc/whisperkit-coreml"]
        for base in bases {
            for suffix in suffixes {
                let root = base.appendingPathComponent(suffix)
                // BFS, depth-limited: hub snapshot layouts nest
                // the variant folder a few levels down.
                var queue: [(URL, Int)] = [(root, 0)]
                while !queue.isEmpty {
                    let (dir, depth) = queue.removeFirst()
                    if dir.lastPathComponent == model.kitName {
                        consider(dir); continue
                    }
                    guard depth < 5,
                          let entries = try? fm.contentsOfDirectory(
                            at: dir, includingPropertiesForKeys: [.isDirectoryKey])
                    else { continue }
                    for entry in entries
                    where (try? entry.resourceValues(
                        forKeys: [.isDirectoryKey]).isDirectory) == true {
                        queue.append((entry, depth + 1))
                    }
                }
            }
        }
        return result
    }

    nonisolated static func isModelFolder(_ url: URL) -> Bool {
        let fm = FileManager.default
        func has(_ name: String) -> Bool {
            // Build 52: a .mlmodelc directory alone is not a
            // model -- an interrupted library download can
            // leave the folder skeleton behind and build 51
            // would report it 已下载. Require the compiled
            // graph marker, plus real weights for the two
            // large components.
            let compiled = url.appendingPathComponent(
                name + ".mlmodelc")
            if fm.fileExists(atPath: compiled
                .appendingPathComponent("coremldata.bin").path) {
                if name == "MelSpectrogram" { return true }
                return fm.fileExists(atPath: compiled
                    .appendingPathComponent("weights/weight.bin").path)
            }
            return fm.fileExists(atPath: url.appendingPathComponent(
                name + ".mlpackage").path)
        }
        return has("MelSpectrogram") && has("AudioEncoder")
            && has("TextDecoder")
    }

    /// Where self-managed downloads install (also one of the
    /// scanned library cache roots, so delete/refresh see
    /// them like library-fetched models).
    nonisolated static func installURL(for model: WhisperModel) -> URL {
        FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask)[0]
            .appendingPathComponent(
                "huggingface/models/argmaxinc/whisperkit-coreml",
                isDirectory: true)
            .appendingPathComponent(model.kitName, isDirectory: true)
    }

    /// Staging sibling: completed files survive a host
    /// switch / retry (skipped by exact size), the folder
    /// moves into place only when the model is complete.
    /// Build 53: failure and cancel both keep it (incl.
    /// in-flight .part files) for Range resume; only
    /// deleteModel clears it.
    nonisolated static func stagingURL(for model: WhisperModel) -> URL {
        installURL(for: model)
            .deletingLastPathComponent()
            .appendingPathComponent(
                ".\(model.kitName).partial", isDirectory: true)
    }

    nonisolated static func folderSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += Int64((try? file.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    // MARK: - Download

    /// Returns the model folder, downloading first if needed.
    /// Concurrent callers (manual + generation) share one task.
    func ensureDownloaded(_ model: WhisperModel) async throws -> URL {
        if let folder = Self.modelFolders(for: model).first {
            // Build 53: a pre-53 install has the CoreML model
            // but no local tokenizer; top it up now (small,
            // mirror-first, short timeouts) so loading never
            // touches the network. Throws fast with a clear
            // log instead of hanging in WhisperKit init.
            try await ensureTokenizer(model, in: folder)
            if tasks[model] == nil {
                states[model] = .downloaded(
                    bytes: Self.folderSize(folder))
            }
            return folder
        }
        if let task = tasks[model] { return try await task.value }
        let generation = UUID()
        generations[model] = generation
        lastLoggedPercent[model] = -10
        let task = Task<URL, Error> { [weak self] in
            guard let self else { throw PregenError.modelMissing }
            return try await self.downloadWithFallback(
                model, generation: generation)
        }
        tasks[model] = task
        defer {
            // Only the current round clears the slots: a
            // cancelled round settling late must not detach
            // the round the user started after cancelling.
            if generations[model] == generation {
                generations[model] = nil
                tasks[model] = nil
                downloaders[model] = nil
            }
        }
        return try await task.value
    }

    func startDownload(_ model: WhisperModel) {
        Task { _ = try? await ensureDownloaded(model) }
    }

    /// Build 52: cancel takes effect immediately. The UI
    /// returns to 未下载 now (build 51 waited for the
    /// library download to throw, which never happened on a
    /// hung connection, so 取消 looked dead), the owned
    /// URLSession is invalidated so bytes really stop, and
    /// the generation token makes any late result a no-op.
    /// Build 53: staging (completed files + the in-flight
    /// .part) is KEPT on cancel, so re-tapping download
    /// resumes instead of restarting a 1.5GB model from
    /// zero; only deleteModel clears it.
    func cancelDownload(_ model: WhisperModel) {
        let hadTask = tasks[model] != nil
        generations[model] = nil
        let task = tasks[model]
        tasks[model] = nil
        let downloader = downloaders[model]
        downloaders[model] = nil
        states[model] = .notDownloaded
        task?.cancel()
        downloader?.cancel()
        let kept = Self.folderSize(Self.stagingURL(for: model))
        AppLog.write("whisper", "model download cancelled by user model=\(model.kitName) hadTask=\(hadTask) ui=notDownloaded partialKeptMB=\(kept / 1_000_000)")
    }

    private func isCurrent(_ model: WhisperModel,
                           _ generation: UUID) -> Bool {
        generations[model] == generation
    }

    private func downloadWithFallback(
        _ model: WhisperModel, generation: UUID) async throws -> URL {
        var lastError: Error?
        for host in HFSource.orderedHosts() {
            guard isCurrent(model, generation) else {
                throw CancellationError()
            }
            let started = Date()
            states[model] = .downloading(
                percent: 0, speedMBs: 0, host: host)
            AppLog.write("whisper", "model download start model=\(model.kitName) host=\(host) percent=0")
            do {
                let folder = try await downloadFromHost(
                    model, host: host, generation: generation,
                    started: started)
                guard isCurrent(model, generation) else {
                    throw CancellationError()
                }
                HFSource.rememberSuccess(host: host)
                UserDefaults.standard.set(
                    folder.path, forKey: Self.rememberedKey(model))
                let bytes = Self.folderSize(folder)
                states[model] = .downloaded(bytes: bytes)
                AppLog.write("whisper", "model download done model=\(model.kitName) host=\(host) percent=100 sizeMB=\(bytes / 1_000_000) elapsedSec=\(Int(Date().timeIntervalSince(started)))")
                return folder
            } catch is CancellationError {
                // UI already reset by cancelDownload. Build 53:
                // staging stays for resume (see cancelDownload).
                AppLog.write("whisper", "model download cancelled model=\(model.kitName) host=\(host) partialKeptMB=\(Self.folderSize(Self.stagingURL(for: model)) / 1_000_000)")
                throw CancellationError()
            } catch {
                lastError = error
                let ns = error as NSError
                AppLog.write("whisper", "model download failed model=\(model.kitName) host=\(host) domain=\(ns.domain) code=\(ns.code) error=\(error.localizedDescription) switchingSource=true")
            }
        }
        if isCurrent(model, generation) {
            states[model] = .failed("镜像源与官方源均不可用")
        }
        AppLog.write("whisper", "model download failed both sources model=\(model.kitName) partialKeptMB=\(Self.folderSize(Self.stagingURL(for: model)) / 1_000_000)")
        throw lastError ?? PregenError.modelMissing
    }

    /// Build 53: tokenizer files WhisperKit needs beside the
    /// CoreML bundles. They live in openai/whisper-<tier>,
    /// not in the coreml repo, which is why build 52's
    /// self-managed download produced a model folder the
    /// library then tried to top up over the network at
    /// load time. Downloaded into the model folder itself;
    /// pipeline() pins tokenizerFolder there.
    nonisolated static let tokenizerFileNames = [
        "tokenizer.json", "tokenizer_config.json",
        "vocab.json", "merges.txt", "special_tokens_map.json",
        "added_tokens.json", "normalizer.json",
    ]

    nonisolated static func hasLocalTokenizer(_ folder: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: folder
            .appendingPathComponent("tokenizer.json").path)
            && fm.fileExists(atPath: folder
                .appendingPathComponent("tokenizer_config.json").path)
    }

    /// Build 53: make sure `folder` carries a local
    /// tokenizer. Pre-53 installs (model present, tokenizer
    /// absent) copy from a library hub cache if one exists,
    /// else download just the tokenizer files mirror-first
    /// with short timeouts. New downloads already include
    /// them, so this is a no-op there.
    func ensureTokenizer(_ model: WhisperModel,
                         in folder: URL) async throws {
        if Self.hasLocalTokenizer(folder) { return }
        // Library hub caches from pre-52 loads.
        let fm = FileManager.default
        let bases = [FileManager.SearchPathDirectory.documentDirectory,
                     .cachesDirectory, .applicationSupportDirectory]
            .compactMap { fm.urls(for: $0, in: .userDomainMask).first }
        for base in bases {
            for suffix in ["huggingface/models/openai/whisper-\(model.rawValue)",
                           "models/openai/whisper-\(model.rawValue)",
                           "huggingface/hub/models--openai--whisper-\(model.rawValue)"] {
                let candidate = base.appendingPathComponent(suffix)
                guard Self.hasLocalTokenizer(candidate) else { continue }
                for name in Self.tokenizerFileNames {
                    let src = candidate.appendingPathComponent(name)
                    let dst = folder.appendingPathComponent(name)
                    if fm.fileExists(atPath: src.path),
                       !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: src, to: dst)
                    }
                }
                if Self.hasLocalTokenizer(folder) {
                    AppLog.write("whisper", "tokenizer copied from local cache model=\(model.kitName)")
                    return
                }
            }
        }
        var lastError: Error?
        for host in HFSource.orderedHosts() {
            do {
                AppLog.write("whisper", "tokenizer download start model=\(model.kitName) host=\(host)")
                let files = try await Self.fetchTokenizerFileList(
                    model: model, host: host)
                for file in files {
                    try await downloadOne(
                        model, file: file, host: host,
                        destination: folder.appendingPathComponent(
                            file.relativePath),
                        stallTimeout: 20)
                }
                guard Self.hasLocalTokenizer(folder) else {
                    throw PregenError.modelMissing
                }
                HFSource.rememberSuccess(host: host)
                AppLog.write("whisper", "tokenizer download done model=\(model.kitName) host=\(host) files=\(files.count)")
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                let ns = error as NSError
                AppLog.write("whisper", "tokenizer download failed model=\(model.kitName) host=\(host) domain=\(ns.domain) code=\(ns.code) error=\(error.localizedDescription) switchingSource=true")
            }
        }
        AppLog.write("whisper", "tokenizer download failed both sources model=\(model.kitName)")
        throw lastError ?? PregenError.modelMissing
    }

    /// One file into `destination` via its .part sibling
    /// (Range resume). Registers the downloader so the
    /// Settings cancel button stops it; progress reports
    /// bytes present for this file including resumed bytes.
    @discardableResult
    private func downloadOne(
        _ model: WhisperModel, file: WKRepoFile, host: String,
        destination: URL, stallTimeout: TimeInterval,
        onProgress: (@Sendable (Int64) -> Void)? = nil)
        async throws -> Int64 {
        guard let url = Self.resolveURL(
            host: host, repo: file.repo, repoPath: file.repoPath)
        else { throw PregenError.modelMissing }
        let existing = (try? destination.resourceValues(
            forKeys: [.fileSizeKey]).fileSize) ?? nil
        if let existing, Int64(existing) == file.size {
            onProgress?(file.size)
            return file.size
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let downloader = WKFileDownloader()
        downloaders[model] = downloader
        defer {
            if downloaders[model] === downloader {
                downloaders[model] = nil
            }
        }
        return try await downloader.download(
            from: url, to: destination, expectedSize: file.size,
            stallTimeout: stallTimeout,
            onProgress: onProgress ?? { _ in })
    }

    /// One host attempt: list the variant's files plus the
    /// tokenizer files (15s timeout, so a hung official
    /// host in mainland China fails over fast instead of
    /// sitting at 0%), then download each file into
    /// staging. Build 53: the in-flight file streams into
    /// a .part sibling and resumes by Range across hosts,
    /// retries and cancels -- build 52 only kept completed
    /// files, so a timeout inside the ~600MB weight.bin
    /// (progress already at 20-40%) kept partialKeptMB=0
    /// and every retry restarted that file. Per-file
    /// downloads abort after 30s without data (watchdog,
    /// not just the request timeout, which a trickling
    /// connection kept resetting in the build-52 log).
    private func downloadFromHost(
        _ model: WhisperModel, host: String,
        generation: UUID, started: Date) async throws -> URL {
        let modelFiles = try await Self.fetchFileList(
            model: model, host: host)
        let tokenizerFiles = try await Self.fetchTokenizerFileList(
            model: model, host: host)
        let files = modelFiles + tokenizerFiles
        let total = max(1, files.reduce(Int64(0)) { $0 + $1.size })
        let staging = Self.stagingURL(for: model)
        try FileManager.default.createDirectory(
            at: staging, withIntermediateDirectories: true)
        let kept = Self.folderSize(staging)
        if kept > 0 {
            AppLog.write("whisper", "model download resume model=\(model.kitName) host=\(host) partialKeptMB=\(kept / 1_000_000)")
        }
        var completed: Int64 = 0
        var resumed: Int64 = 0
        for file in files {
            guard isCurrent(model, generation) else {
                throw CancellationError()
            }
            let destination = staging.appendingPathComponent(
                file.relativePath)
            let existing = (try? destination.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? nil
            if let existing, Int64(existing) == file.size {
                completed += file.size
                resumed += file.size
                noteProgress(model, generation: generation,
                             host: host, completed: completed,
                             total: total, resumed: resumed,
                             started: started)
                continue
            }
            let part = destination.appendingPathExtension("part")
            let partBytes = Int64((try? part.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let base = completed
            let resumedBase = resumed + min(partBytes, file.size)
            _ = try await downloadOne(
                model, file: file, host: host,
                destination: destination, stallTimeout: 30) {
                [weak self] written in
                Task { @MainActor [weak self] in
                    self?.noteProgress(
                        model, generation: generation, host: host,
                        completed: base + written, total: total,
                        resumed: resumedBase, started: started)
                }
            }
            guard isCurrent(model, generation) else {
                throw CancellationError()
            }
            completed += file.size
            resumed = resumedBase
            noteProgress(model, generation: generation, host: host,
                         completed: completed, total: total,
                         resumed: resumed, started: started)
        }
        guard Self.isModelFolder(staging),
              Self.hasLocalTokenizer(staging) else {
            AppLog.write("whisper", "model download incomplete model=\(model.kitName) host=\(host) tokenizer=\(Self.hasLocalTokenizer(staging))")
            throw PregenError.modelMissing
        }
        let install = Self.installURL(for: model)
        if Self.isModelFolder(install) {
            // Model already installed (e.g. staging was a
            // re-download); keep its tokenizer topped up.
            for name in Self.tokenizerFileNames {
                let src = staging.appendingPathComponent(name)
                let dst = install.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: src.path),
                   !FileManager.default.fileExists(atPath: dst.path) {
                    try? FileManager.default.copyItem(at: src, to: dst)
                }
            }
            try? FileManager.default.removeItem(at: staging)
            return install
        }
        try? FileManager.default.removeItem(at: install)
        try FileManager.default.moveItem(at: staging, to: install)
        return install
    }

    private func noteProgress(
        _ model: WhisperModel, generation: UUID, host: String,
        completed: Int64, total: Int64, resumed: Int64,
        started: Date) {
        guard isCurrent(model, generation) else { return }
        let percent = min(100, Int(completed * 100 / total))
        let elapsed = max(0.1, Date().timeIntervalSince(started))
        let speed = Double(max(0, completed - resumed))
            / elapsed / 1_000_000
        states[model] = .downloading(
            percent: percent, speedMBs: speed, host: host)
        if percent >= (lastLoggedPercent[model] ?? -10) + 10 {
            lastLoggedPercent[model] = percent
            AppLog.write("whisper", "model download progress model=\(model.kitName) host=\(host) percent=\(percent) speedMBs=\(String(format: "%.1f", speed))")
        }
    }

    struct WKRepoFile {
        let repo: String
        let repoPath: String
        let relativePath: String
        let size: Int64
    }

    /// HF tree API entries for a repo path. Works
    /// identically on huggingface.co and hf-mirror.com.
    nonisolated private static func fetchTree(
        host: String, repo: String, subpath: String?,
        recursive: Bool) async throws -> [[String: Any]] {
        var path = "api/models/\(repo)/tree/main"
        if let subpath { path += "/\(subpath)" }
        if recursive { path += "?recursive=true" }
        guard let url = URL(string: "https://\(host)/\(path)") else {
            throw PregenError.modelMissing
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared
            .data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let entries = try JSONSerialization.jsonObject(
                with: data) as? [[String: Any]] else {
            AppLog.write("whisper", "file list failed repo=\(repo) host=\(host) status=\((response as? HTTPURLResponse)?.statusCode ?? -1)")
            throw PregenError.modelMissing
        }
        return entries
    }

    nonisolated static func fetchFileList(
        model: WhisperModel, host: String) async throws -> [WKRepoFile] {
        let entries = try await fetchTree(
            host: host, repo: "argmaxinc/whisperkit-coreml",
            subpath: model.kitName, recursive: true)
        let prefix = model.kitName + "/"
        var files: [WKRepoFile] = []
        for entry in entries {
            guard entry["type"] as? String == "file",
                  let repoPath = entry["path"] as? String,
                  repoPath.hasPrefix(prefix),
                  let size = (entry["size"] as? NSNumber)?.int64Value
            else { continue }
            files.append(WKRepoFile(
                repo: "argmaxinc/whisperkit-coreml",
                repoPath: repoPath,
                relativePath: String(repoPath.dropFirst(prefix.count)),
                size: size))
        }
        let names = Set(files.map(\.relativePath))
        guard files.count > 3,
              names.contains(where: {
                  $0.hasPrefix("MelSpectrogram.mlmodelc/") }),
              names.contains(where: {
                  $0.hasPrefix("AudioEncoder.mlmodelc/") }),
              names.contains(where: {
                  $0.hasPrefix("TextDecoder.mlmodelc/") }) else {
            AppLog.write("whisper", "model file list incomplete model=\(model.kitName) host=\(host) files=\(files.count)")
            throw PregenError.modelMissing
        }
        AppLog.write("whisper", "model file list ok model=\(model.kitName) host=\(host) files=\(files.count) totalMB=\(files.reduce(Int64(0)) { $0 + $1.size } / 1_000_000)")
        return files
    }

    /// Build 53: tokenizer file list from
    /// openai/whisper-<tier> (root only, wanted names only;
    /// tokenizer.json + tokenizer_config.json are required,
    /// the rest ride along when present).
    nonisolated static func fetchTokenizerFileList(
        model: WhisperModel, host: String) async throws -> [WKRepoFile] {
        let repo = "openai/whisper-\(model.rawValue)"
        let entries = try await fetchTree(
            host: host, repo: repo, subpath: nil, recursive: false)
        var files: [WKRepoFile] = []
        for entry in entries {
            guard entry["type"] as? String == "file",
                  let repoPath = entry["path"] as? String,
                  tokenizerFileNames.contains(repoPath),
                  let size = (entry["size"] as? NSNumber)?.int64Value
            else { continue }
            files.append(WKRepoFile(
                repo: repo, repoPath: repoPath,
                relativePath: repoPath, size: size))
        }
        let names = Set(files.map(\.relativePath))
        guard names.contains("tokenizer.json"),
              names.contains("tokenizer_config.json") else {
            AppLog.write("whisper", "tokenizer file list incomplete model=\(model.kitName) host=\(host) files=\(files.count)")
            throw PregenError.modelMissing
        }
        AppLog.write("whisper", "tokenizer file list ok model=\(model.kitName) host=\(host) files=\(files.count) totalKB=\(files.reduce(Int64(0)) { $0 + $1.size } / 1_000)")
        return files
    }

    nonisolated static func resolveURL(
        host: String, repo: String, repoPath: String) -> URL? {
        let encoded = repoPath.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed) ?? repoPath
        return URL(string:
            "https://\(host)/\(repo)/resolve/main/\(encoded)")
    }

    // MARK: - Delete

    /// Deletes every on-disk copy of this tier and unloads it
    /// if it is the loaded pipeline. Returns freed bytes.
    @discardableResult
    func deleteModel(_ model: WhisperModel) async -> Int64 {
        if tasks[model] != nil { cancelDownload(model) }
        // Staging from an interrupted round goes too.
        try? FileManager.default.removeItem(
            at: Self.stagingURL(for: model))
        await WhisperKitPregen.shared.unload(model: model)
        let folders = Self.modelFolders(for: model)
        var freed: Int64 = 0
        for folder in folders {
            let size = Self.folderSize(folder)
            if (try? FileManager.default.removeItem(at: folder)) != nil {
                freed += size
            }
        }
        UserDefaults.standard.removeObject(
            forKey: Self.rememberedKey(model))
        states[model] = .notDownloaded
        AppLog.write("whisper", "model deleted model=\(model.kitName) freedMB=\(freed / 1_000_000)")
        refresh()
        return freed
    }
}

/// Build 52: one owned file download for the model manager.
/// Own session per file so cancel really stops the bytes
/// (invalidateAndCancel) and progress is real bytes.
///
/// Build 53: streams into `destination.part` with Range
/// resume instead of a system temp file. Build 52's temp
/// file died with every timeout/cancel, so a stall inside
/// the ~600MB weight.bin kept nothing (partialKeptMB=0 at
/// 20-40% progress) and each retry restarted that file.
/// Now the .part survives host switches, retries and
/// cancels; the next attempt sends Range: bytes=N- and
/// appends (a host ignoring Range answers 200 and the
/// file restarts cleanly). A watchdog aborts after
/// `stallTimeout` without data -- the request timeout
/// alone let a trickling connection hang for minutes in
/// the build-52 log. The .part is renamed into place only
/// at the exact expected size; a short stream keeps the
/// .part and throws.
final class WKFileDownloader: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Int64, Error>?
    private var handle: FileHandle?
    private var partURL: URL?
    private var destinationURL: URL?
    private var expectedSize: Int64 = 0
    private var written: Int64 = 0
    private var appendMode = false
    private var httpError: Error?
    private var cancelRequested = false
    private var stallTimeout: TimeInterval = 30
    private var watchdog: DispatchWorkItem?
    private var onProgress: (@Sendable (Int64) -> Void)?

    func download(from url: URL, to destination: URL,
                  expectedSize: Int64,
                  stallTimeout: TimeInterval,
                  onProgress: @escaping @Sendable (Int64) -> Void)
        async throws -> Int64 {
        let part = destination.appendingPathExtension("part")
        var offset = Int64((try? part.resourceValues(
            forKeys: [.fileSizeKey]).fileSize) ?? 0)
        if offset > expectedSize {
            try? FileManager.default.removeItem(at: part)
            offset = 0
        }
        if offset == expectedSize, expectedSize > 0 {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: part, to: destination)
            onProgress(expectedSize)
            return expectedSize
        }
        return try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if cancelRequested {
                lock.unlock()
                cont.resume(throwing: CancellationError())
                return
            }
            continuation = cont
            self.onProgress = onProgress
            self.partURL = part
            self.destinationURL = destination
            self.expectedSize = expectedSize
            self.written = offset
            self.stallTimeout = stallTimeout
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = stallTimeout
            config.timeoutIntervalForResource = 7200
            config.waitsForConnectivity = false
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(
                configuration: config, delegate: self,
                delegateQueue: queue)
            self.session = session
            lock.unlock()
            var request = URLRequest(url: url,
                                     timeoutInterval: stallTimeout)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            if offset > 0 {
                request.setValue("bytes=\(offset)-",
                                 forHTTPHeaderField: "Range")
            }
            let task = session.dataTask(with: request)
            lock.lock()
            self.task = task
            lock.unlock()
            armWatchdog()
            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        cancelRequested = true
        let session = self.session
        lock.unlock()
        session?.invalidateAndCancel()
    }

    /// Abort if no bytes arrive for stallTimeout. The
    /// .part stays on disk for the next attempt/host.
    private func armWatchdog() {
        lock.lock()
        watchdog?.cancel()
        let timeout = stallTimeout
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let task = self.task
            let done = self.continuation == nil
            self.lock.unlock()
            if !done { task?.cancel() }
        }
        watchdog = item
        lock.unlock()
        DispatchQueue.global(qos: .utility)
            .asyncAfter(deadline: .now() + timeout, execute: item)
    }

    private func finish(_ result: Result<Int64, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let session = self.session
        self.session = nil
        self.task = nil
        watchdog?.cancel()
        watchdog = nil
        let handle = self.handle
        self.handle = nil
        let cancelled = cancelRequested
        lock.unlock()
        try? handle?.synchronize()
        try? handle?.close()
        if !cancelled { session?.finishTasksAndInvalidate() }
        cont?.resume(with: result)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              let part = partURL else {
            completionHandler(.cancel)
            return
        }
        lock.lock()
        let offset = written
        lock.unlock()
        switch http.statusCode {
        case 206:
            // Range honoured: verify it starts where we asked.
            let range = http.value(
                forHTTPHeaderField: "Content-Range") ?? ""
            guard range.hasPrefix("bytes \(offset)-") else {
                lock.lock()
                httpError = NSError(
                    domain: "WKFileDownloader", code: 206,
                    userInfo: [NSLocalizedDescriptionKey:
                        "Content-Range mismatch: \(range)"])
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            appendMode = offset > 0
        case 200:
            // Fresh body (no Range asked, or host ignored it):
            // restart the .part from zero.
            appendMode = false
            lock.lock()
            written = 0
            lock.unlock()
        default:
            lock.lock()
            httpError = NSError(
                domain: "WKFileDownloader", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey:
                    "HTTP \(http.statusCode)"])
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        do {
            if !appendMode || !FileManager.default
                .fileExists(atPath: part.path) {
                FileManager.default.createFile(
                    atPath: part.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: part)
            if appendMode {
                _ = try handle.seekToEnd()
            } else {
                try handle.truncate(atOffset: 0)
            }
            lock.lock()
            self.handle = handle
            lock.unlock()
            completionHandler(.allow)
        } catch {
            lock.lock()
            httpError = error
            lock.unlock()
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        lock.lock()
        let handle = self.handle
        lock.unlock()
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            lock.lock()
            httpError = error
            lock.unlock()
            dataTask.cancel()
            return
        }
        lock.lock()
        written += Int64(data.count)
        let total = written
        let callback = onProgress
        lock.unlock()
        armWatchdog()
        callback?(total)
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let cancelled = cancelRequested
        let httpError = self.httpError
        let written = self.written
        let expected = expectedSize
        let part = partURL
        let destination = destinationURL
        lock.unlock()
        if cancelled {
            // .part kept for resume (build 53).
            finish(.failure(CancellationError()))
            return
        }
        if let httpError {
            finish(.failure(httpError))
            return
        }
        if let error {
            // Timeout / connection lost / watchdog cancel:
            // .part kept, manager switches source and the
            // next attempt resumes from these bytes.
            finish(.failure(error))
            return
        }
        guard let part, let destination else {
            finish(.failure(PregenError.modelMissing))
            return
        }
        guard written == expected else {
            AppLog.write("whisper", "model file short stream file=\(destination.lastPathComponent) expected=\(expected) got=\(written) partialKept=true")
            finish(.failure(NSError(
                domain: "WKFileDownloader", code: -2,
                userInfo: [NSLocalizedDescriptionKey:
                    "short stream \(written)/\(expected)"])))
            return
        }
        // Close before rename so all bytes are on disk.
        lock.lock()
        let handle = self.handle
        self.handle = nil
        lock.unlock()
        try? handle?.synchronize()
        try? handle?.close()
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: part, to: destination)
            finish(.success(written))
        } catch {
            finish(.failure(error))
        }
    }
}
