import Foundation
import AVFoundation
import WhisperKit
import CryptoKit
import SwiftWhisper
import VLCKit
import WebKit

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

enum PregenError: LocalizedError, Equatable {
    case noAudioTrack, modelMissing, cancelled, readerFailed(String)
    var errorDescription: String? {
        switch self {
        case .noAudioTrack: return "视频没有可读取的音轨"
        case .modelMissing: return "Whisper 模型未下载，请到设置 › AI 字幕下载"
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
    /// the error surface and the task get retained.
    private static func transcribeLocalWithRetry(
        file: URL, attempt: Int, lang: String, model: WhisperModel,
        isCancelled: @escaping () -> Bool,
        progress: @escaping (Double) -> Void,
        onCues: @escaping ([PregenCue]) -> Void,
        waitIfPaused: @escaping () async -> Bool = { true }) async throws -> [PregenCue] {
        var lastError: Error?
        for retry in 0...3 {
            do {
                return try await transcribeOnce(
                    asset: AVURLAsset(url: file), attempt: attempt,
                    lang: lang, model: model, isCancelled: isCancelled,
                    progress: progress, onCues: onCues, waitIfPaused: waitIfPaused)
            } catch {
                if isCancelled() { throw PregenError.cancelled }
                if let e = error as? PregenError,
                   e == .cancelled || e == .noAudioTrack || e == .modelMissing { throw e }
                let ns = error as NSError
                lastError = error
                let interrupted = ns.code == -11847 || ns.code == -11838
                    || ns.code == NSURLErrorCancelled
                    || ns.code == NSURLErrorTimedOut
                guard interrupted, retry < 3 else { throw error }
                let delay = [2.0, 5.0, 10.0][retry]
                AppLog.write("pregen", "reader interrupted code=\(ns.code); auto-retry same local file (\(retry + 1)/3) delaySec=\(delay)")
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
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
                           waitIfPaused: @escaping () async -> Bool = { true }) async throws -> [PregenCue] {
        let genT0 = Date()
        AppLog.write("pregen", "whisper generate start scheme=\(sourceURL.scheme ?? "?") ext=\(sourceURL.pathExtension.lowercased()) lang=\(lang) model=\(model.rawValue) coreml=\(WhisperModelManager.hasCoreML(model) ? "on" : "off-cpu")")
        defer {
            AppLog.write("pregen", "whisper generate end elapsedSec=\(String(format: "%.1f", Date().timeIntervalSince(genT0))) cancelled=\(isCancelled())")
        }
        let useKit = UserDefaults.standard.string(forKey: "pregenEngine") == "whisperkit"
        guard useKit || WhisperModelManager.isDownloaded(model) else {
            AppLog.write("pregen", "whisper generate failed model missing model=\(model.rawValue)")
            throw PregenError.modelMissing
        }
        // Realtime-subtitle pause (build 40): model load is
        // Neural-Engine heavy, so it waits behind realtime
        // subtitles like chunk inference does. Download /
        // audio export below are IO and keep running, so the
        // job is ready to recognise the moment realtime ends.
        guard await waitIfPaused() else { throw PregenError.cancelled }
        phase(useKit ? "加载 WhisperKit 模型（首次自动下载）" : "加载 Whisper 模型（首次较慢）")
        if useKit {
            _ = try? await WhisperKitPregen.shared.pipeline(model: model)
        } else {
            await Task.detached(priority: .userInitiated) {
                _ = WhisperRecognizer.loadShared(model: model)
            }.value
        }
        if isCancelled() { throw PregenError.cancelled }
        let scheme = sourceURL.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" {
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
                                              progress: { progress(0.25 * $0) })
                    phase("Whisper 识别中")
                    // Build 42: same reader retry as the other
                    // local-file paths (-11847/-11838/-1001
                    // timeout, backoff, same extracted WAV --
                    // no re-extract, no re-download).
                    return try await transcribeLocalWithRetry(
                        file: temp, attempt: 0,
                        lang: lang, model: model, isCancelled: isCancelled,
                        progress: { progress(0.25 + 0.60 * ($0 / 0.85)) },
                        onCues: onCues, waitIfPaused: waitIfPaused)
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
                phase("Whisper 识别中")
                let cues = try await transcribeLocalWithRetry(
                    file: cached, attempt: 2, lang: lang, model: model,
                    isCancelled: isCancelled,
                    progress: { progress(0.25 + 0.60 * ($0 / 0.85)) },
                    onCues: onCues, waitIfPaused: waitIfPaused)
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
                do {
                    if attempt == 1 {
                        phase("抽取音频到本机")
                        try await exportAudio(from: sourceURL, to: temp,
                                              isCancelled: isCancelled,
                                              progress: { progress(0.25 * $0) })
                    } else {
                        phase("下载视频到本机")
                        pruneSourceCache(keeping: temp)
                        try? FileManager.default.removeItem(at: temp)
                        try await downloadFile(from: sourceURL, to: temp,
                                               isCancelled: isCancelled,
                                               progress: { progress(0.25 * $0) })
                        try? sourceURL.absoluteString.write(
                            to: temp.appendingPathExtension("url"),
                            atomically: true, encoding: .utf8)
                    }
                    phase("Whisper 识别中")
                    let cues = try await transcribeLocalWithRetry(
                        file: temp, attempt: attempt, lang: lang, model: model,
                        isCancelled: isCancelled,
                        progress: { progress(0.25 + 0.60 * ($0 / 0.85)) },
                        onCues: onCues, waitIfPaused: waitIfPaused)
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
        // SMB / local file: direct reader, one fresh-asset retry.
        var lastError: Error?
        for attempt in 1...3 {
            do {
                return try await transcribeOnce(asset: makeAsset(), attempt: attempt,
                                                lang: lang, model: model,
                                                isCancelled: isCancelled, progress: progress,
                                                onCues: onCues, waitIfPaused: waitIfPaused)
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
                guard retryable, attempt < 3 else { throw error }
                AppLog.write("pregen", "reader interrupted/timeout code=\(ns.code); auto-retry fresh asset (\(attempt)/2)")
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            }
        }
        throw lastError ?? PregenError.readerFailed("未知错误")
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
                                        progress: @escaping (Double) -> Void) async throws {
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
        let extractor = VLCMediaPlayer()
        extractor.media = media
        extractor.play()
        var sawActive = false
        var lastBytes = 0
        var lastGrowthAt = Date()
        var lastLogAt = Date()
        let startedAt = Date()
        while true {
            if isCancelled() {
                extractor.stop()
                throw PregenError.cancelled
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
    private static func exportAudio(from url: URL, to temp: URL,
                                    isCancelled: @escaping () -> Bool,
                                    progress: @escaping (Double) -> Void) async throws {
        let asset = AVURLAsset(url: url)
        AppLog.write("pregen", "export audio start")
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetAppleM4A) else {
            throw PregenError.readerFailed("无法创建音频导出")
        }
        session.outputURL = temp
        session.outputFileType = .m4a
        session.shouldOptimizeForNetworkUse = false
        let task = Task { await session.export() }
        while session.status == .waiting || session.status == .exporting {
            if isCancelled() { session.cancelExport(); throw PregenError.cancelled }
            progress(Double(session.progress))
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        _ = await task.value
        progress(1)
        let bytes = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? Int) ?? 0
        AppLog.write("pregen", "export audio done status=\(session.status.rawValue) bytes=\(bytes)")
        if session.status == .cancelled { throw AVError(.operationCancelled) }
        guard session.status == .completed, bytes > 0 else {
            throw session.error ?? PregenError.readerFailed("音频导出失败")
        }
    }

    /// Full download to a local temp file (fallback). The temp file
    /// is moved synchronously inside didFinishDownloadingTo —
    /// moving it later races CFNetwork deleting it (the model
    /// 保存失败 bug).
    private static func downloadFile(from url: URL, to temp: URL,
                                     isCancelled: @escaping () -> Bool,
                                     progress: @escaping (Double) -> Void) async throws {
        // Build 28: a dropped connection (-1005, e.g. PiP flash /
        // app suspended mid-download) retries automatically,
        // resuming from NSURLSessionDownloadTaskResumeData when
        // the system provides it, instead of failing generation.
        var resumeData: Data?
        var lastError: Error?
        for attempt in 1...5 {
            if isCancelled() { throw PregenError.cancelled }
            AppLog.write("pregen", "download start attempt=\(attempt) resume=\(resumeData != nil)")
            let delegate = PregenDownloadDelegate(destination: temp, isCancelled: isCancelled,
                                                 progress: progress)
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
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
                session.finishTasksAndInvalidate()
                let bytes = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? Int) ?? 0
                AppLog.write("pregen", "download done bytes=\(bytes) attempts=\(attempt)")
                guard bytes > 0 else { throw PregenError.readerFailed("下载文件为空") }
                return
            } catch {
                session.finishTasksAndInvalidate()
                if isCancelled() { throw PregenError.cancelled }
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
                                       waitIfPaused: @escaping () async -> Bool = { true }) async throws -> [PregenCue] {
        AppLog.write("pregen", "reader attempt=\(attempt) loading tracks")
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { throw PregenError.noAudioTrack }
        let duration = try await asset.load(.duration).seconds
        AppLog.write("pregen", "reader attempt=\(attempt) tracks=\(tracks.count) durationSec=\(duration.isFinite ? Int(duration) : -1)")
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
            let doneSec = Double(totalSamples) / 16000.0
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
            AppLog.write("pregen", "whisper chunk index=\(chunkIndex) offsetSec=\(String(format: "%.1f", offset)) audioSec=\(String(format: "%.1f", audioSec)) inferSec=\(String(format: "%.2f", inferSec)) speedX=\(inferSec > 0 ? String(format: "%.1f", audioSec / inferSec) : "?") segments=\(segments.count) cuesSoFar=\(cues.count) progressPct=\(pct) elapsedSec=\(String(format: "%.1f", Date().timeIntervalSince(readerT0)))")
            // Pipeline hand-off (build 33): translate this
            // chunk's cues while the next chunk recognizes.
            if !newCues.isEmpty { onCues(newCues) }
            if duration.isFinite, duration > 0 {
                progress(min(0.85, 0.85 * Double(totalSamples) / 16000.0 / duration))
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
        if UserDefaults.standard.string(forKey: "pregenEngine") == "whisperkit" {
            return try await WhisperKitPregen.shared.transcribe(
                samples: samples, lang: lang, model: model)
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let whisper = WhisperRecognizer.loadShared(model: model) else {
                    continuation.resume(throwing: PregenError.modelMissing)
                    return
                }
                WhisperRecognizer.transcribeLock.lock()
                defer { WhisperRecognizer.transcribeLock.unlock() }
                let params = WhisperParams(strategy: .greedy)
                params.language = WhisperLanguage(rawValue: lang == "yue" ? "zh" : lang) ?? .auto
                params.translate = false
                params.no_context = true
                params.single_segment = false
                params.suppress_blank = true
                params.n_threads = 4
                whisper.params = params
                let semaphore = DispatchSemaphore(value: 0)
                var result: Result<[Segment], Error> = .success([])
                whisper.transcribe(audioFrames: samples) { r in
                    result = r.mapError { $0 as Error }
                    semaphore.signal()
                }
                semaphore.wait()
                continuation.resume(with: result.map { segs in
                    segs.map { (start: Double($0.startTime) / 1000.0,
                                end: Double($0.endTime) / 1000.0,
                                text: $0.text) }
                })
            }
        }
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
    private let lock = NSLock()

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
        if isCancelled() { finish(.failure(PregenError.cancelled)); return }
        if let moveError { finish(.failure(moveError)); return }
        if let error { finish(.failure(error)); return }
        finish(.success(()))
    }
}

/// WhisperKit pre-generation engine (v1.2.0 baseline: CoreML
/// prediction queue capped at 2 on non-macOS, fixing whole
/// segments vanishing on the Neural Engine). Settings toggle
/// pregenEngine=whisperkit; realtime subtitles stay Apple.
actor WhisperKitPregen {
    static let shared = WhisperKitPregen()
    private var pipe: WhisperKit?
    private var loadedModel: WhisperModel?

    func pipeline(model: WhisperModel) async throws -> WhisperKit {
        if let pipe, loadedModel == model { return pipe }
        let name = model.kitName
        AppLog.write("pregen", "whisperkit loading model=\(name)")
        let config = WhisperKitConfig(model: name, download: true)
        let p = try await WhisperKit(config)
        pipe = p; loadedModel = model
        AppLog.write("pregen", "whisperkit loaded model=\(name)")
        return p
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
