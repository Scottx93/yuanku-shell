import Foundation
import AVFoundation
import Compression
import SwiftWhisper

/// Model categories (设置 › AI 字幕):
/// - Streaming: Apple on-device (SpeechAnalyzer) is the ONLY
///   realtime playback engine (v4.5 baseline; sherpa-onnx was
///   integrated briefly and removed at the user's direction).
/// - Segment models (Whisper) transcribe whole segments offline
///   and are used ONLY for pre-generated subtitles — segment
///   latency cannot track playback, Apple streaming is stable
///   (~0.2s ready).
enum AISubtitleModelCategory {
    case streaming, segment
}
enum AISubtitleEngine: String {
    case apple, whisper, hybrid
    var category: AISubtitleModelCategory { .streaming }
    /// Realtime playback engine (build 29): user-selectable in
    /// 设置 › AI 字幕, default Apple. "whisper" = WhisperKit
    /// streaming (CoreML / Neural Engine, VAD segments, window
    /// resets on seek at the drag point).
    static var current: AISubtitleEngine {
        // Build 29 supplement: three-way realtime engine.
        // hybrid = Apple shows first, Whisper corrects/replaces.
        switch UserDefaults.standard.string(forKey: "aiSubtitleEngine") {
        case "whisper": return .whisper
        case "hybrid": return .hybrid
        default: return .apple
        }
    }
}

/// Whisper model choices. All multilingual quantized ggml models from
/// the official whisper.cpp HuggingFace repo; larger = more accurate,
/// slower and hotter. Selected model persisted as whisperModel.
enum WhisperModel: String, CaseIterable, Identifiable {
    case base, small, medium
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .base: return "Base（快速）"
        case .small: return "Small（更高精度）"
        case .medium: return "Medium（最高精度）"
        }
    }
    var fileName: String {
        switch self {
        case .base: return "ggml-base-q5_1.bin"
        case .small: return "ggml-small-q5_1.bin"
        case .medium: return "ggml-medium-q5_0.bin"
        }
    }
    var approxSize: String {
        switch self {
        case .base: return "约 57 MB"
        case .small: return "约 181 MB"
        case .medium: return "约 514 MB"
        }
    }
    var note: String {
        switch self {
        case .base: return "速度最快，实时字幕首选"
        case .small: return "精度明显更高，适合预生成，延迟和耗电增加"
        case .medium: return "精度最高，适合预生成；流式延迟和耗电明显增加"
        }
    }
    var url: URL {
        URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(fileName)")!
    }
    /// CoreML encoder (Apple Neural Engine) from the same official
    /// repo. whisper.cpp/SwiftWhisper auto-detects a folder named
    /// "<ggml file base>-encoder.mlmodelc" beside the .bin and runs
    /// the encoder on ANE (use_coreml), falling back to CPU when the
    /// folder is missing or fails to load.
    var coremlZipName: String {
        switch self {
        case .base: return "ggml-base-encoder.mlmodelc.zip"
        case .small: return "ggml-small-encoder.mlmodelc.zip"
        case .medium: return "ggml-medium-encoder.mlmodelc.zip"
        }
    }
    var coremlZipSize: String {
        switch self {
        case .base: return "约 36 MB"
        case .small: return "约 156 MB"
        case .medium: return "约 1.1 GB"
        }
    }
    /// Folder name whisper.cpp looks for beside the ggml file, e.g.
    /// ggml-base-q5_1.bin -> ggml-base-q5_1-encoder.mlmodelc
    var coremlDirName: String {
        String(fileName.dropLast(4)) + "-encoder.mlmodelc"
    }
    var coremlURL: URL {
        URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(coremlZipName)")!
    }
    static var selected: WhisperModel {
        // Medium re-added build 29 (user: 再高一档精度).
        let raw = UserDefaults.standard.string(forKey: "whisperModel") ?? "base"
        return WhisperModel(rawValue: raw) ?? .base
    }
    /// WhisperKit model repo name (CoreML / Neural Engine).
    var kitName: String { "openai_whisper-\(rawValue)" }
}

/// Whisper model download/cache (base/small, each downloadable
/// and deletable independently). A download fetches the ggml model and
/// then its CoreML encoder zip, unzipped beside the .bin so
/// whisper.cpp runs the encoder on the Neural Engine; if the CoreML
/// part fails the ggml model still works on CPU. Licence:
/// whisper.cpp MIT, Whisper model MIT (OpenAI), SwiftWhisper MIT.
@MainActor
final class WhisperModelManager: NSObject, ObservableObject {
    static let shared = WhisperModelManager()
    @Published var progress: Double? = nil   // nil = not downloading
    @Published var downloadingModel: WhisperModel? = nil
    @Published var downloadingStage = ""    // 模型 / CoreML 加速包 / 解压中
    @Published var downloadedModels: Set<WhisperModel> = []
    @Published var coremlModels: Set<WhisperModel> = []
    @Published var errorText = ""
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var queue: [(model: WhisperModel, coreml: Bool)] = []

    /// Back-compat for the selected model.
    var downloaded: Bool { downloadedModels.contains(WhisperModel.selected) }
    var sizeText: String { sizeText(for: WhisperModel.selected) }
    func sizeText(for model: WhisperModel) -> String {
        let size = (try? FileManager.default.attributesOfItem(atPath: Self.fileURL(for: model).path)[.size] as? Int) ?? 0
        return size > 0 ? String(format: "%.0f MB", Double(size) / 1_000_000) : ""
    }
    nonisolated static func dirURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Whisper", isDirectory: true)
    }
    nonisolated static func fileURL(for model: WhisperModel) -> URL {
        dirURL().appendingPathComponent(model.fileName)
    }
    nonisolated static var fileURL: URL { fileURL(for: WhisperModel.selected) }
    nonisolated static func coremlURL(for model: WhisperModel) -> URL {
        dirURL().appendingPathComponent(model.coremlDirName, isDirectory: true)
    }
    nonisolated static func isDownloaded(_ model: WhisperModel) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL(for: model).path)[.size] as? Int) ?? 0
        return size > 10_000_000
    }
    nonisolated static var isDownloaded: Bool { isDownloaded(WhisperModel.selected) }
    /// CoreML encoder present and plausible (weights file inside).
    nonisolated static func hasCoreML(_ model: WhisperModel) -> Bool {
        let weights = coremlURL(for: model).appendingPathComponent("weights/weight.bin")
        let size = (try? FileManager.default.attributesOfItem(atPath: weights.path)[.size] as? Int) ?? 0
        return size > 1_000_000
    }
    /// v5.7: Medium removed — delete its downloaded model +
    /// CoreML encoder (~1 GB) once, reclaiming the space.
    /// Subtitle tracks already generated with Medium are kept
    /// (still loaded via the legacy cache key).
    private func cleanupLegacyMedium() {
        let fm = FileManager.default
        let bin = Self.dirURL().appendingPathComponent("ggml-medium-q5_0.bin")
        let enc = Self.dirURL().appendingPathComponent(
            "ggml-medium-q5_0-encoder.mlmodelc", isDirectory: true)
        if fm.fileExists(atPath: bin.path) || fm.fileExists(atPath: enc.path) {
            try? fm.removeItem(at: bin)
            try? fm.removeItem(at: enc)
            AppLog.write("whisper", "legacy medium model removed")
        }
    }
    func refresh() {
        // Build 29: Medium is a selectable tier again; do not
        // delete a previously downloaded medium model.
        downloadedModels = Set(WhisperModel.allCases.filter { Self.isDownloaded($0) })
        coremlModels = Set(WhisperModel.allCases.filter { Self.hasCoreML($0) })
    }

    /// Download whatever is missing for the model: ggml first, then
    /// the CoreML encoder alongside it.
    func download(_ model: WhisperModel = WhisperModel.selected) {
        guard progress == nil else { return }
        errorText = ""
        queue = []
        if !Self.isDownloaded(model) { queue.append((model, false)) }
        if !Self.hasCoreML(model) { queue.append((model, true)) }
        guard !queue.isEmpty else { refresh(); return }
        downloadingModel = model
        startNext()
    }
    private func startNext() {
        guard let next = queue.first else {
            progress = nil; downloadingModel = nil; downloadingStage = ""
            task = nil; session = nil; refresh()
            if let model = downloadedModels.contains(WhisperModel.selected) ? WhisperModel.selected : nil {
                _ = model; WhisperRecognizer.releaseShared(); WhisperRecognizer.prewarm()
            }
            return
        }
        progress = 0
        downloadingStage = next.coreml ? "CoreML 加速包" : "模型"
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        self.session = session
        task = session.downloadTask(with: next.coreml ? next.model.coremlURL : next.model.url)
        task?.resume()
    }
    func cancelDownload() {
        task?.cancel(); task = nil; session = nil; queue = []
        progress = nil; downloadingModel = nil; downloadingStage = ""
    }
    func deleteModel(_ model: WhisperModel = WhisperModel.selected) {
        WhisperRecognizer.releaseShared(model: model)
        try? FileManager.default.removeItem(at: Self.fileURL(for: model))
        try? FileManager.default.removeItem(at: Self.coremlURL(for: model))
        refresh()
    }
}

extension WhisperModelManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in self.progress = p }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // Move out of the CFNetworkDownload temp location
        // synchronously, before this delegate call returns: the
        // system deletes that file as soon as the callback ends,
        // which caused "模型保存失败 … CFNetworkDownload … 不存在"
        // when the move happened later in an async task. Copy as a
        // fallback if the move itself fails.
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisper-dl-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
        } catch {
            try? FileManager.default.copyItem(at: location, to: staged)
        }
        let stagedOK = FileManager.default.fileExists(atPath: staged.path)
        Task { @MainActor in
            guard let next = self.queue.first else {
                try? FileManager.default.removeItem(at: staged); return
            }
            guard stagedOK else {
                self.queue.removeFirst()
                self.errorText = next.coreml
                    ? "CoreML 加速包保存失败，将使用 CPU 识别"
                    : "模型保存失败：下载临时文件丢失，请重试"
                AppLog.write("whisper", "download temp lost coreml=\(next.coreml) model=\(next.model.rawValue)")
                self.refresh(); self.startNext(); return
            }
            self.queue.removeFirst()
            let model = next.model
            do {
                try FileManager.default.createDirectory(at: Self.dirURL(),
                                                        withIntermediateDirectories: true)
                if next.coreml {
                    self.downloadingStage = "解压 CoreML"
                    let dest = Self.coremlURL(for: model)
                    let ok = await Task.detached(priority: .userInitiated) {
                        ZipExtractor.extract(zip: staged, to: dest,
                                             stripPrefix: "ggml-\(model.rawValue)-encoder.mlmodelc/")
                    }.value
                    if ok {
                        AppLog.write("whisper", "coreml encoder installed model=\(model.rawValue)")
                    } else {
                        // CPU fallback: ggml model alone still works.
                        self.errorText = "CoreML 加速包解压失败，将使用 CPU 识别"
                        AppLog.write("whisper", "coreml extract failed model=\(model.rawValue) cpu fallback")
                    }
                } else {
                    let dest = Self.fileURL(for: model)
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: staged, to: dest)
                    AppLog.write("whisper", "ggml downloaded model=\(model.rawValue)")
                }
            } catch {
                self.errorText = next.coreml
                    ? "CoreML 加速包保存失败，将使用 CPU 识别"
                    : "模型保存失败：\(error.localizedDescription)"
            }
            try? FileManager.default.removeItem(at: staged)
            self.refresh()
            self.startNext()
        }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor in
            guard self.progress != nil, let next = self.queue.first else { return }
            self.queue.removeFirst()
            if next.coreml {
                // CoreML is an accelerator only: keep going on CPU.
                self.errorText = "CoreML 加速包下载失败，将使用 CPU 识别"
                AppLog.write("whisper", "coreml download failed model=\(next.model.rawValue) cpu fallback")
                self.startNext()
            } else {
                self.queue = []
                self.progress = nil; self.task = nil; self.session = nil
                self.downloadingModel = nil; self.downloadingStage = ""
                self.errorText = "模型下载失败：\(error.localizedDescription)"
            }
        }
    }
}

/// Minimal ZIP extractor for the CoreML encoder zips (stored/deflate
/// entries, no data descriptors), streaming so the encoder
/// (~600 MB uncompressed) never sits in memory.
enum ZipExtractor {
    static func extract(zip: URL, to destDir: URL, stripPrefix: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: zip) else { return false }
        defer { try? handle.close() }
        let fm = FileManager.default
        try? fm.removeItem(at: destDir)
        do { try fm.createDirectory(at: destDir, withIntermediateDirectories: true) }
        catch { return false }
        func readExact(_ count: Int) -> Data? {
            let data = handle.readData(ofLength: count)
            return data.count == count ? data : nil
        }
        func u16(_ d: Data, _ o: Int) -> Int {
            Int(d[o]) | (Int(d[o + 1]) << 8)
        }
        func u32(_ d: Data, _ o: Int) -> Int {
            Int(d[o]) | (Int(d[o + 1]) << 8) | (Int(d[o + 2]) << 16) | (Int(d[o + 3]) << 24)
        }
        while true {
            guard let header = readExact(30) else { break }
            guard u32(header, 0) == 0x04034b50 else { break }  // local file header
            let method = u16(header, 8)
            let compSize = u32(header, 18)
            let nameLen = u16(header, 26)
            let extraLen = u16(header, 28)
            guard let nameData = readExact(nameLen),
                  let name = String(data: nameData, encoding: .utf8) else { return false }
            if extraLen > 0 { _ = readExact(extraLen) }
            var rel = name
            if rel.hasPrefix(stripPrefix) { rel = String(rel.dropFirst(stripPrefix.count)) }
            if rel.isEmpty || rel.hasSuffix("/") {
                if !rel.isEmpty {
                    try? fm.createDirectory(at: destDir.appendingPathComponent(rel),
                                            withIntermediateDirectories: true)
                }
                if compSize > 0 { handle.seek(toFileOffset: handle.offsetInFile + UInt64(compSize)) }
                continue
            }
            // Path safety: never write outside destDir.
            guard !rel.contains("..") else { return false }
            let outURL = destDir.appendingPathComponent(rel)
            try? fm.createDirectory(at: outURL.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            fm.createFile(atPath: outURL.path, contents: nil)
            guard let out = try? FileHandle(forWritingTo: outURL) else { return false }
            let ok = inflate(handle: handle, compSize: compSize, method: method, out: out)
            try? out.close()
            if !ok { return false }
        }
        return fm.fileExists(atPath: destDir.appendingPathComponent("weights/weight.bin").path)
    }

    private static func inflate(handle: FileHandle, compSize: Int, method: Int,
                                out: FileHandle) -> Bool {
        var remaining = compSize
        if method == 0 {  // stored
            while remaining > 0 {
                let chunk = handle.readData(ofLength: min(1 << 20, remaining))
                if chunk.isEmpty { return false }
                out.write(chunk); remaining -= chunk.count
            }
            return true
        }
        guard method == 8 else { return false }  // deflate
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
                                        dst_size: 0,
                                        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
                                        src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE,
                                      COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return false }
        defer { compression_stream_destroy(&stream) }
        let dstCapacity = 1 << 20
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dstBuffer.deallocate() }
        var input = Data()
        var inputOffset = 0
        while true {
            if stream.src_size == 0 && remaining > 0 {
                input = handle.readData(ofLength: min(1 << 20, remaining))
                if input.isEmpty { return false }
                remaining -= input.count
                inputOffset = 0
            }
            let isFinal = remaining == 0
            var status = COMPRESSION_STATUS_OK
            input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                if let base = raw.baseAddress {
                    stream.src_ptr = base.advanced(by: inputOffset)
                        .assumingMemoryBound(to: UInt8.self)
                    stream.src_size = input.count - inputOffset
                }
                stream.dst_ptr = dstBuffer
                stream.dst_size = dstCapacity
                status = compression_stream_process(
                    &stream, isFinal ? 1 : 0)
                inputOffset = input.count - stream.src_size
            }
            let produced = dstCapacity - stream.dst_size
            if produced > 0 {
                out.write(Data(bytes: dstBuffer, count: produced))
            }
            if status == COMPRESSION_STATUS_END { return true }
            if status != COMPRESSION_STATUS_OK { return false }
            if isFinal && stream.src_size == 0 && produced == 0 { return false }
        }
    }
}

/// Streaming Whisper recognizer: tap PCM -> 16kHz mono Float ->
/// energy VAD segmentation (silence ~0.45s or max ~4s) -> whisper.cpp
/// per segment -> sentence text into the existing translation pipeline.
/// Log evidence (2026-12-20): 8-14s segments + Small infer 2.4-8s
/// made subtitles lag far behind Apple on-device, so realtime uses
/// short segments, a latest-only queue (stale segments dropped, not
/// transcribed late), and Base whenever it is downloaded (Small
/// stays for pre-generation accuracy).
final class WhisperRecognizer {
    private static var sharedWhisper: Whisper?
    private static var sharedModel: WhisperModel?
    private static let sharedLock = NSLock()
    /// Serializes whisper.cpp calls: one context must never transcribe
    /// concurrently (live segments vs pre-generation chunks).
    static let transcribeLock = NSLock()
    static func releaseShared(model: WhisperModel? = nil) {
        sharedLock.lock()
        if model == nil || sharedModel == model {
            sharedWhisper = nil; sharedModel = nil
        }
        sharedLock.unlock()
    }
    /// Load (once per model) and return the shared whisper context;
    /// nil if the model file is missing. Call off the main thread.
    static func loadShared(model: WhisperModel = WhisperModel.selected) -> Whisper? {
        sharedLock.lock(); defer { sharedLock.unlock() }
        if let w = sharedWhisper, sharedModel == model { return w }
        guard WhisperModelManager.isDownloaded(model) else { return nil }
        let coreml = WhisperModelManager.hasCoreML(model)
        AppLog.write("whisper", "context loading model=\(model.rawValue) coreml=\(coreml ? "on" : "off-cpu")")
        let t0 = Date()
        // SwiftWhisper auto-detects "<base>-encoder.mlmodelc" beside
        // the .bin and enables CoreML (ANE encoder); missing/failed
        // encoder falls back to CPU inside whisper.cpp.
        let w = Whisper(fromFileURL: WhisperModelManager.fileURL(for: model))
        AppLog.write("whisper", "context loaded model=\(model.rawValue) coreml=\(coreml ? "on" : "off-cpu") loadMs=\(Int(Date().timeIntervalSince(t0) * 1000))")
        sharedWhisper = w; sharedModel = model
        return w
    }
    static func prewarm() {
        guard AISubtitleEngine.current != .apple else { return }
        // WhisperKit streaming: warm the CoreML pipeline (model
        // auto-downloads on first use).
        Task { _ = try? await WhisperKitPregen.shared.pipeline(model: WhisperModel.selected) }
    }

    private let lang: String
    private let onText: (String) -> Void
    private let lock = NSLock()
    private var samples: [Float] = []
    private var speechSamples = 0
    private var silenceSamples = 0
    private var hasSpeech = false
    private var stopped = false
    private var transcribing = false
    /// Latest-only pending segment while inference is busy; a newer
    /// segment replaces (drops) the older queued one.
    private var pendingSegment: [Float]?
    private var pendingSince: Date?
    private var droppedSegments = 0
    /// Realtime model: Base if downloaded, else the selected model.
    static var realtimeModel: WhisperModel { WhisperModel.selected }
    private var converter: AVAudioConverter?
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 16000, channels: 1, interleaved: false)!

    init(lang: String, onText: @escaping (String) -> Void) {
        self.lang = lang; self.onText = onText
    }
    func stop() {
        lock.lock(); stopped = true; samples = []
        pendingSegment = nil; pendingSince = nil; lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let converted = convertTo16k(buffer),
              let channel = converted.floatChannelData?[0] else { return }
        let frames = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
        guard !frames.isEmpty else { return }
        // Energy VAD on this chunk.
        var sum: Float = 0
        for s in frames { sum += s * s }
        let rms = sqrt(sum / Float(frames.count))
        lock.lock()
        if stopped { lock.unlock(); return }
        samples.append(contentsOf: frames)
        if rms > 0.012 {
            hasSpeech = true; speechSamples += frames.count; silenceSamples = 0
        } else if hasSpeech {
            silenceSamples += frames.count
        }
        // Segment: ~0.45s silence after speech, or ~4s max (was
        // 0.7s/8s, and large tap buffers pushed segments to 14s).
        // Keep ~0.3s overlap/pre-roll so word onsets at the cut are
        // not clipped; cap a flushed segment at ~4.5s of audio.
        let shouldFlush = hasSpeech && speechSamples > 4800 &&
            (silenceSamples > 7200 || samples.count > 64000)
        var segment: [Float] = []
        if shouldFlush {
            segment = Array(samples.suffix(72000))
            samples = Array(samples.suffix(4800))
            hasSpeech = false; speechSamples = 0; silenceSamples = 0
        } else if !hasSpeech && samples.count > 16000 {
            samples = Array(samples.suffix(4800))  // idle: keep pre-roll only
        }
        lock.unlock()
        if !segment.isEmpty { transcribe(segment) }
    }

    private func convertTo16k(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format.sampleRate == 16000 && buffer.format.channelCount == 1
            && buffer.format.commonFormat == .pcmFormatFloat32 { return buffer }
        if converter == nil || converter!.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
        }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
        var error: NSError?; var fed = false
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }

    private func transcribe(_ segment: [Float]) {
        lock.lock()
        if stopped { lock.unlock(); return }
        if transcribing {
            // Latest-only queue: replace any older pending segment
            // (dropped, counted) instead of transcribing stale audio
            // late or silently losing the newest speech.
            if pendingSegment != nil { droppedSegments += 1 }
            pendingSegment = segment; pendingSince = Date()
            let dropped = droppedSegments
            lock.unlock()
            AppLog.write("whisper", "queued segment audioSec=\(String(format: "%.1f", Double(segment.count) / 16000)) droppedStale=\(dropped)")
            return
        }
        transcribing = true
        lock.unlock()
        runTranscribe(segment, queuedAt: nil)
    }

    private func runTranscribe(_ segment: [Float], queuedAt: Date?) {
        let lang = self.lang
        let model = Self.realtimeModel
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                // Drain the latest pending segment if still fresh
                // (<6s queued); older than that is stale, drop it.
                if let self {
                self.lock.lock()
                let pending = self.pendingSegment
                let since = self.pendingSince
                self.pendingSegment = nil; self.pendingSince = nil
                let stopped = self.stopped
                if pending == nil || stopped { self.transcribing = false }
                self.lock.unlock()
                if let pending, !stopped {
                    let age = since.map { Date().timeIntervalSince($0) } ?? 0
                    if age < 6 {
                        self.runTranscribe(pending, queuedAt: since)
                    } else {
                        self.lock.lock(); self.transcribing = false
                        self.droppedSegments += 1; let dropped = self.droppedSegments
                        self.lock.unlock()
                        AppLog.write("whisper", "dropped stale segment queueSec=\(String(format: "%.1f", age)) droppedStale=\(dropped)")
                    }
                }
                }
            }
            guard let whisper = Self.loadShared(model: model) else { return }
            Self.transcribeLock.lock()
            defer { Self.transcribeLock.unlock() }
            let params = WhisperParams(strategy: .greedy)
            params.language = WhisperLanguage(rawValue: lang == "yue" ? "zh" : lang) ?? .auto
            params.translate = false
            params.no_context = true
            params.single_segment = false
            params.suppress_blank = true
            params.n_threads = 4
            whisper.params = params
            let semaphore = DispatchSemaphore(value: 0)
            var text = ""
            whisper.transcribe(audioFrames: segment) { result in
                if case .success(let segments) = result {
                    text = segments.map(\.text).joined(separator: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                semaphore.signal()
            }
            let t0 = Date()
            semaphore.wait()
            let queueMs = queuedAt.map { Int(t0.timeIntervalSince($0) * 1000) } ?? 0
            AppLog.write("whisper", "segment audioSec=\(String(format: "%.1f", Double(segment.count) / 16000)) queueMs=\(queueMs) inferMs=\(Int(Date().timeIntervalSince(t0) * 1000)) model=\(model.rawValue) coreml=\(WhisperModelManager.hasCoreML(model) ? "on" : "off-cpu") chars=\(text.count)")
            guard let self, !text.isEmpty else { return }
            self.lock.lock(); let stopped = self.stopped; self.lock.unlock()
            if !stopped { self.onText(text) }
        }
    }
}

/// WhisperKit streaming recognizer (build 29): PCM -> 16kHz mono
/// Float -> energy VAD segmentation (silence ~0.45s or max ~4s)
/// -> WhisperKit transcribe (CoreML, Neural Engine) -> sentence
/// text into the existing translation pipeline. Seek/swipe uses
/// the normal stop/start cycle, so the window resets at the drag
/// point and recognition starts from there. Latest-only queue:
/// a newer segment replaces a queued older one.
final class WhisperKitStreamRecognizer {
    private let lang: String
    private let onText: (String) -> Void
    private let lock = NSLock()
    private var samples: [Float] = []
    private var speechSamples = 0
    private var silenceSamples = 0
    private var hasSpeech = false
    private var stopped = false
    private var transcribing = false
    private var pendingSegment: [Float]?
    private var converter: AVAudioConverter?
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 16000, channels: 1, interleaved: false)!

    init(lang: String, onText: @escaping (String) -> Void) {
        self.lang = lang; self.onText = onText
    }
    func stop() {
        lock.lock(); stopped = true; samples = []
        pendingSegment = nil; lock.unlock()
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let converted = convertTo16k(buffer),
              let channel = converted.floatChannelData?[0] else { return }
        let frames = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
        guard !frames.isEmpty else { return }
        var sum: Float = 0
        for s in frames { sum += s * s }
        let rms = sqrt(sum / Float(frames.count))
        lock.lock()
        if stopped { lock.unlock(); return }
        samples.append(contentsOf: frames)
        if rms > 0.012 {
            hasSpeech = true; speechSamples += frames.count; silenceSamples = 0
        } else if hasSpeech {
            silenceSamples += frames.count
        }
        let shouldFlush = hasSpeech && speechSamples > 4800 &&
            (silenceSamples > 7200 || samples.count > 64000)
        var segment: [Float] = []
        if shouldFlush {
            segment = Array(samples.suffix(72000))
            samples = Array(samples.suffix(4800))
            hasSpeech = false; speechSamples = 0; silenceSamples = 0
        } else if !hasSpeech && samples.count > 16000 {
            samples = Array(samples.suffix(4800))
        }
        lock.unlock()
        if !segment.isEmpty { transcribe(segment) }
    }
    private func convertTo16k(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format.sampleRate == 16000 && buffer.format.channelCount == 1
            && buffer.format.commonFormat == .pcmFormatFloat32 { return buffer }
        if converter == nil || converter!.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
        }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
        var error: NSError?; var fed = false
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
    private func transcribe(_ segment: [Float]) {
        lock.lock()
        if stopped { lock.unlock(); return }
        if transcribing { pendingSegment = segment; lock.unlock(); return }
        transcribing = true
        lock.unlock()
        run(segment)
    }
    private func run(_ segment: [Float]) {
        let lang = self.lang
        let model = WhisperModel.selected
        Task { [weak self] in
            let t0 = Date()
            var text = ""
            do {
                let segs = try await WhisperKitPregen.shared.transcribe(
                    samples: segment, lang: lang, model: model)
                text = segs.map(\.text).joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                AppLog.write("whisper", "whisperkit stream error \(error.localizedDescription)")
            }
            AppLog.write("whisper", "whisperkit stream segment audioSec=\(String(format: "%.1f", Double(segment.count) / 16000)) inferMs=\(Int(Date().timeIntervalSince(t0) * 1000)) model=\(model.rawValue) coreml=ane chars=\(text.count)")
            guard let self else { return }
            self.lock.lock()
            let pending = self.pendingSegment
            self.pendingSegment = nil
            let stopped = self.stopped
            if pending == nil || stopped { self.transcribing = false }
            self.lock.unlock()
            if !stopped, !text.isEmpty { self.onText(text) }
            if let pending, !stopped { self.run(pending) }
        }
    }
}
