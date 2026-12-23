import Foundation

/// Model categories (设置 › AI 字幕):
/// - Streaming: Apple on-device (SpeechAnalyzer) is the ONLY
///   realtime playback engine (v4.5 baseline; sherpa-onnx was
///   integrated briefly and removed at the user's direction).
/// - Segment models (WhisperKit, CoreML / Neural Engine)
///   transcribe whole segments offline and are used ONLY for
///   pre-generated subtitles — segment latency cannot track
///   playback, Apple streaming is stable (~0.2s ready).
/// Build 50 (user): the Whisper.cpp GPU/Metal route is removed;
/// WhisperKit is the only pre-generation engine.
enum AISubtitleModelCategory {
    case streaming, segment
}
enum AISubtitleEngine: String {
    // Build 31 (user): realtime subtitles are Apple streaming
    // ONLY. The Whisper streaming and Apple+Whisper hybrid
    // engines from build 29 are removed; Whisper remains for
    // pre-generated subtitles only.
    case apple
    var category: AISubtitleModelCategory { .streaming }
    static var current: AISubtitleEngine {
        // Migrate a saved whisper/hybrid selection to apple.
        let saved = UserDefaults.standard.string(forKey: "aiSubtitleEngine")
        if saved != nil, saved != "apple" {
            UserDefaults.standard.set("apple", forKey: "aiSubtitleEngine")
        }
        return .apple
    }
}

/// WhisperKit model tiers for pre-generated subtitles. Larger =
/// more accurate, slower and hotter. Selected tier persisted as
/// whisperModel (same key/values as the removed Whisper.cpp
/// route, so an existing selection carries over unchanged).
/// Sizes are the argmaxinc/whisperkit-coreml repo totals.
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
    var approxSize: String {
        switch self {
        case .base: return "约 147 MB"
        case .small: return "约 486 MB"
        case .medium: return "约 1.5 GB"
        }
    }
    var note: String {
        switch self {
        case .base: return "速度最快，适合快速预生成"
        case .small: return "精度明显更高，适合预生成，耗时和耗电增加"
        case .medium: return "精度最高，适合预生成；耗时和耗电明显增加"
        }
    }
    static var selected: WhisperModel {
        let raw = UserDefaults.standard.string(forKey: "whisperModel") ?? "base"
        return WhisperModel(rawValue: raw) ?? .base
    }
    /// Build 51: whether the user has ever explicitly picked a
    /// tier (first-generation model choice sheet or Settings).
    /// A stored whisperModel value only ever comes from an
    /// explicit Settings tap, so legacy selections count as
    /// chosen; the flag covers picks made in the choice sheet.
    static var hasChosen: Bool {
        UserDefaults.standard.bool(forKey: "whisperModelChosen")
            || UserDefaults.standard.string(forKey: "whisperModel") != nil
    }
    /// Remember an explicit pick (choice sheet / Settings stay
    /// in sync through the shared whisperModel key).
    static func choose(_ model: WhisperModel) {
        UserDefaults.standard.set(model.rawValue, forKey: "whisperModel")
        UserDefaults.standard.set(true, forKey: "whisperModelChosen")
    }
    /// WhisperKit model repo name (CoreML / Neural Engine).
    var kitName: String { "openai_whisper-\(rawValue)" }
    /// Repo total bytes (approx), for download speed estimate.
    var approxBytes: Int64 {
        switch self {
        case .base: return 147_000_000
        case .small: return 486_000_000
        case .medium: return 1_500_000_000
        }
    }
}

/// HuggingFace download sources (build 50): official
/// huggingface.co plus the hf-mirror.com mirror, which serves
/// identical repo paths and is reachable from mainland China
/// where the official host is not. WhisperKit model downloads
/// try the last-successful source first and fall back to the
/// other on failure; both failing is reported as such.
/// Build 52: with no recorded success the mirror goes first
/// (build 51 sat at 0% on the official host from mainland
/// China); the mirror serves the same paths worldwide and
/// the official host remains the fallback.
enum HFSource {
    static let hosts = ["huggingface.co", "hf-mirror.com"]
    private static let preferredKey = "hfPreferredHost"
    static func orderedHosts() -> [String] {
        let preferred = UserDefaults.standard.string(forKey: preferredKey)
        guard let preferred, hosts.contains(preferred) else {
            return [hosts[1], hosts[0]]
        }
        return [preferred] + hosts.filter { $0 != preferred }
    }
    static func rememberSuccess(host: String?) {
        guard let host, hosts.contains(host) else { return }
        UserDefaults.standard.set(host, forKey: preferredKey)
    }
    /// WhisperKit `modelEndpoint` values in try order
    /// (nil = library default, the official host).
    static func orderedEndpoints() -> [String?] {
        orderedHosts().map { $0 == hosts[0] ? nil : "https://\($0)" }
    }
}

/// Build 50 migration for the removed Whisper.cpp route:
/// - a saved pregenEngine selection (whispercpp or unset)
///   migrates to whisperkit;
/// - downloaded ggml models and their CoreML encoder folders
///   under Application Support/Whisper are deleted, reclaiming
///   the space. Only ggml-* entries in that one directory are
///   touched: WhisperKit models live in the library's own
///   download cache elsewhere, and generated subtitles /
///   checkpoints live in SubtitleCache /
///   yuanku-pregen-checkpoints, so neither can be hit.
/// Runs off the main thread at launch; a no-op once clean.
enum LegacyWhisperCppCleanup {
    static func run() {
        if UserDefaults.standard.string(forKey: "pregenEngine") != "whisperkit" {
            UserDefaults.standard.set("whisperkit", forKey: "pregenEngine")
            AppLog.write("whisper", "pregen engine migrated to whisperkit (whisper.cpp removed)")
        }
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let dir = fm.urls(for: .applicationSupportDirectory,
                              in: .userDomainMask)[0]
                .appendingPathComponent("Whisper", isDirectory: true)
            guard let entries = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey])
            else { return }
            var removed = 0
            var freed: Int64 = 0
            for entry in entries {
                let name = entry.lastPathComponent
                let isGgmlModel = name.hasPrefix("ggml-") && name.hasSuffix(".bin")
                let isGgmlEncoder = name.hasPrefix("ggml-")
                    && name.hasSuffix("-encoder.mlmodelc")
                guard isGgmlModel || isGgmlEncoder else { continue }
                if let size = try? entry.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize {
                    freed += Int64(size)
                } else if let enumerator = fm.enumerator(
                    at: entry, includingPropertiesForKeys: [.fileSizeKey]) {
                    for case let file as URL in enumerator {
                        freed += Int64((try? file.resourceValues(
                            forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    }
                }
                if (try? fm.removeItem(at: entry)) != nil { removed += 1 }
            }
            if removed > 0 {
                AppLog.write("whisper", "legacy whisper.cpp models removed count=\(removed) freedMB=\(freed / 1_000_000)")
            }
            // Drop the directory itself once nothing is left in it.
            if let left = try? fm.contentsOfDirectory(atPath: dir.path),
               left.isEmpty {
                try? fm.removeItem(at: dir)
            }
        }
    }
}
