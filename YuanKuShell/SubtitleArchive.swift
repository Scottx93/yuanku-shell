import Foundation
import SwiftUI
import CryptoKit
import UniformTypeIdentifiers
import Network

// Build 51: subtitle archive export/import/share.
// A .yksub archive carries generated cues plus a video
// fingerprint (code/title/filename/duration/size/sample hash)
// so another 源库 user can import it and the app auto-matches
// the video in their own library. Plain SRT import is also
// accepted (filename guess / manual assign). Existing tracks
// are never silently overwritten: conflicts ask first.

extension UTType {
    static let yuankuSubtitles = UTType(
        exportedAs: "com.scott.yuanku.subtitles",
        conformingTo: .data)
}

struct SubtitleFingerprint: Codable, Equatable {
    var code: String?
    var title: String
    var fileName: String
    var rel: String?
    var videoID: String?
    var durationSec: Double?
    var sizeBytes: Int64?
    var sampleHash: String?

    static func extractCode(from text: String) -> String? {
        let patterns = [
            #"(?i)FC2[-_ ]?PPV[-_ ]?(\d{5,})"#,
            // Library naming "FC2 FC5019078" / bare "FC5019078".
            #"(?i)\bFC2[-_ ]FC(\d{5,})\b"#,
            #"(?i)\bFC(\d{6,})\b"#,
            #"(?i)\b([A-Z]{2,6})[-_ ](\d{2,5})\b"#,
            #"(?i)\b([A-Z]{3,6})(\d{3,5})\b"#,
        ]
        for (i, pattern) in patterns.enumerated() {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(
                    in: text,
                    range: NSRange(text.startIndex..., in: text))
            else { continue }
            if i <= 2, let r = Range(m.range(at: 1), in: text) {
                return "FC2-" + String(text[r])
            }
            if let a = Range(m.range(at: 1), in: text),
               let b = Range(m.range(at: 2), in: text) {
                return String(text[a]).uppercased() + "-"
                    + String(text[b])
            }
        }
        return nil
    }

    /// SHA256 of head/middle/tail 256KB samples + size: same
    /// file recognisable across renames, different encodes of
    /// the same film simply won't match on this field alone.
    static func sampleHash(fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL)
        else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0
        else { return nil }
        var hasher = SHA256()
        hasher.update(data: Data("\(size)".utf8))
        let chunk: UInt64 = 256 * 1024
        for offset in [0, size / 2, size > chunk ? size - chunk : 0] {
            try? handle.seek(toOffset: offset)
            if let data = try? handle.read(upToCount: Int(chunk)) {
                hasher.update(data: data)
            }
        }
        return hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
    }
}

struct SubtitleArchiveTrack: Codable, Identifiable {
    var id: String {
        (fingerprint.videoID ?? fingerprint.fileName)
            + "|" + lang + "|" + target + "|" + model
    }
    var fingerprint: SubtitleFingerprint
    var lang: String
    var target: String
    var model: String
    var cues: [PregenCue]
}

struct SubtitleArchive: Codable {
    var format: String = "yuanku-subtitles"
    var version: Int = 1
    var exportedAt: Double
    var tracks: [SubtitleArchiveTrack]
}

@MainActor
enum SubtitleArchiveIO {
    static func track(for entry: PregenSubtitleCache.Entry)
        -> SubtitleArchiveTrack? {
        guard let cues = PregenSubtitleCache.load(key: entry.key),
              !cues.isEmpty else { return nil }
        let meta = entry.meta
        let videoID = meta?.videoID
        let rel = videoID.flatMap {
            $0.hasPrefix("rel:") ? String($0.dropFirst(4)) : nil
        }
        let title = meta?.title ?? "字幕"
        let fileName = rel.map {
            ($0 as NSString).lastPathComponent
        } ?? title
        var size: Int64?
        var hash: String?
        if let rel,
           let record = DownloadManager.shared.completedRecords
            .first(where: { $0.rel == rel }) {
            size = record.expectedBytes > 0
                ? record.expectedBytes : nil
            hash = SubtitleFingerprint.sampleHash(
                fileURL: DownloadManager.shared.fileURL(for: record))
        }
        return SubtitleArchiveTrack(
            fingerprint: SubtitleFingerprint(
                code: SubtitleFingerprint.extractCode(
                    from: fileName + " " + title),
                title: title, fileName: fileName, rel: rel,
                videoID: videoID,
                durationSec: cues.map(\.end).max(),
                sizeBytes: size, sampleHash: hash),
            lang: meta?.lang ?? "auto",
            target: meta?.target ?? "zh-Hans",
            model: meta?.model ?? "small",
            cues: cues)
    }

    static func export(entries: [PregenSubtitleCache.Entry],
                       name: String) -> URL? {
        let tracks = entries.compactMap(track(for:))
        guard !tracks.isEmpty else { return nil }
        let archive = SubtitleArchive(
            exportedAt: Date().timeIntervalSince1970,
            tracks: tracks)
        guard let data = try? JSONEncoder().encode(archive)
        else { return nil }
        var safe = name.components(
            separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        if safe.isEmpty { safe = "源库字幕" }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(safe + ".yksub")
        do { try data.write(to: url, options: .atomic) }
        catch { return nil }
        AppLog.write("subtitle-archive",
                     "exported tracks=\(tracks.count) file=\(safe).yksub")
        return url
    }

    static func parseSRT(_ text: String, fileName: String)
        -> SubtitleArchiveTrack? {
        func seconds(_ s: String) -> Double? {
            let parts = s.replacingOccurrences(of: ",", with: ".")
                .split(separator: ":").map { Double($0) ?? -1 }
            guard parts.count == 3, !parts.contains(-1) else {
                return nil
            }
            return parts[0] * 3600 + parts[1] * 60 + parts[2]
        }
        var cues: [PregenCue] = []
        let blocks = text.replacingOccurrences(
            of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n")
                .map(String.init)
            guard let arrow = lines.firstIndex(
                where: { $0.contains("-->") }) else { continue }
            let times = lines[arrow]
                .components(separatedBy: "-->")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard times.count == 2,
                  let start = seconds(times[0]),
                  let end = seconds(
                    String(times[1].prefix(12))) else { continue }
            let body = lines[(arrow + 1)...]
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            cues.append(PregenCue(
                start: start, end: end,
                original: "", translated: body))
        }
        guard !cues.isEmpty else { return nil }
        let base = (fileName as NSString).deletingPathExtension
        return SubtitleArchiveTrack(
            fingerprint: SubtitleFingerprint(
                code: SubtitleFingerprint.extractCode(from: base),
                title: base, fileName: base + ".mp4", rel: nil,
                videoID: nil,
                durationSec: cues.map(\.end).max(),
                sizeBytes: nil, sampleHash: nil),
            lang: "auto", target: "zh-Hans", model: "small",
            cues: cues)
    }

    static func load(url: URL) -> [SubtitleArchiveTrack]? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        if let archive = try? JSONDecoder().decode(
            SubtitleArchive.self, from: data),
           archive.format == "yuanku-subtitles" {
            return archive.tracks
        }
        if let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16) {
            return parseSRT(text, fileName: url.lastPathComponent)
                .map { [$0] }
        }
        return nil
    }
}

/// One import decision waiting on the user.
struct PendingSubtitleImport: Identifiable {
    enum Kind { case suspect, conflict, unmatched }
    var id: String { track.id + "|" + "\(kind)" }
    var kind: Kind
    var track: SubtitleArchiveTrack
    /// Candidate rels, best first (suspect/manual).
    var candidates: [String] = []
    /// Exact-matched rel when kind == .conflict.
    var matchedRel: String?
}

@MainActor
final class SubtitleArchiveStore: ObservableObject {
    static let shared = SubtitleArchiveStore()
    @Published var pending: [PendingSubtitleImport] = []
    @Published var unmatched: [SubtitleArchiveTrack] = []
    @Published var showImport = false
    @Published var report = ""
    private var knownRels: [String] = []

    private var unmatchedURL: URL {
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask)[0]
            .appendingPathComponent("SubtitleArchive",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("unmatched.json")
    }

    private let pathMonitor = NWPathMonitor()
    private var lastPathSatisfied = false
    private var rematching = false

    init() {
        if let data = try? Data(contentsOf: unmatchedURL),
           let tracks = try? JSONDecoder().decode(
            [SubtitleArchiveTrack].self, from: data) {
            unmatched = tracks
        }
        // Server/SMB usually becomes reachable when the network
        // path changes (VPN up, back on home Wi-Fi): re-run
        // fingerprint matching for unmatched tracks then.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                let recovered = satisfied && !self.lastPathSatisfied
                self.lastPathSatisfied = satisfied
                if recovered, !self.unmatched.isEmpty {
                    AppLog.write("subtitle-archive",
                                 "network recovered, rematch unmatched=\(self.unmatched.count)")
                    await self.rematchUnmatched(reason: "network")
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(
            label: "yuanku.subtitle-archive.path"))
    }

    /// Re-run matching for stored unmatched tracks (page open /
    /// network recovery). Unique high-score hit (code/hash/name)
    /// auto-assigns; suspects and conflicts stay unmatched for
    /// manual confirmation, never silently overwritten.
    func rematchUnmatched(reason: String) async {
        guard !unmatched.isEmpty, !rematching else { return }
        rematching = true
        defer { rematching = false }
        await refreshKnownRels()
        var matched = 0
        for var track in unmatched {
            if track.fingerprint.code == nil {
                track.fingerprint.code = SubtitleFingerprint
                    .extractCode(from: track.fingerprint.fileName
                                 + " " + track.fingerprint.title)
            }
            let fp = track.fingerprint
            var exactRel: String?
            if let rel = fp.rel, knownRels.contains(rel) {
                exactRel = rel
            } else {
                let ranked = knownRels
                    .map { ($0, score(fp, rel: $0)) }
                    .filter { $0.1 >= 60 }
                    .sorted { $0.1 > $1.1 }
                if let top = ranked.first,
                   ranked.count == 1 || ranked[1].1 < top.1 {
                    exactRel = top.0
                } else if !ranked.isEmpty {
                    AppLog.write("subtitle-archive",
                                 "rematch suspect \(fp.fileName) candidates=\(ranked.count) top=\(ranked[0].1)")
                    continue
                }
            }
            guard let rel = exactRel else {
                AppLog.write("subtitle-archive",
                             "rematch no-hit \(fp.fileName) code=\(fp.code ?? "-") known=\(knownRels.count)")
                continue
            }
            if existingKey(track: track, rel: rel) != nil {
                AppLog.write("subtitle-archive",
                             "rematch conflict keep-unmatched \(fp.fileName) rel=\(rel)")
                continue
            }
            save(track: track, rel: rel)
            matched += 1
            AppLog.write("subtitle-archive",
                         "rematch auto-matched \(fp.fileName) -> \(rel)")
        }
        AppLog.write("subtitle-archive",
                     "rematch done reason=\(reason) matched=\(matched) left=\(unmatched.count)")
    }

    private func persistUnmatched() {
        if let data = try? JSONEncoder().encode(unmatched) {
            try? data.write(to: unmatchedURL, options: .atomic)
        }
    }

    /// Library rels we can match against: server cover index
    /// (most of the library), downloads, existing subtitle
    /// metas. Same-rel archives match even when this list is
    /// unavailable (server offline): identity is the rel.
    func refreshKnownRels() async {
        var rels = Set<String>()
        for record in DownloadManager.shared.completedRecords {
            rels.insert(record.rel)
        }
        for entry in PregenSubtitleCache.listLocal() {
            if let vid = entry.meta?.videoID,
               vid.hasPrefix("rel:") {
                rels.insert(String(vid.dropFirst(4)))
            }
        }
        let server = UserDefaults.standard
            .string(forKey: "serverURL") ?? ""
        if let base = URL(string: server),
           let url = URL(string: "/api/covers",
                         relativeTo: base) {
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            if let (data, _) = try? await URLSession.shared
                .data(for: request),
               let obj = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any],
               let covers = obj["covers"] as? [String: Any] {
                rels.formUnion(covers.keys)
            }
        }
        knownRels = Array(rels)
        AppLog.write("subtitle-archive",
                     "known rels=\(knownRels.count)")
    }

    private func score(_ fp: SubtitleFingerprint,
                       rel: String) -> Int {
        let base = (rel as NSString).lastPathComponent
        var s = 0
        if let code = fp.code,
           SubtitleFingerprint.extractCode(from: base) == code {
            s += 60
        }
        if base.lowercased() == fp.fileName.lowercased() {
            s += 50
        } else if (base as NSString).deletingPathExtension
            .lowercased()
            == (fp.fileName as NSString)
                .deletingPathExtension.lowercased() {
            s += 40
        }
        if let hash = fp.sampleHash,
           let record = DownloadManager.shared.completedRecords
            .first(where: { $0.rel == rel }),
           SubtitleFingerprint.sampleHash(
            fileURL: DownloadManager.shared
                .fileURL(for: record)) == hash {
            s += 100
        }
        return s
    }

    func handle(url: URL) {
        guard let tracks = SubtitleArchiveIO.load(url: url),
              !tracks.isEmpty else {
            report = "无法识别这个字幕文件。"
            showImport = true
            return
        }
        Task {
            await refreshKnownRels()
            var auto = 0
            var newPending: [PendingSubtitleImport] = []
            for track in tracks {
                let fp = track.fingerprint
                // Exact: same rel identity, or a unique
                // high-score candidate (hash / code+name).
                var exactRel: String?
                if let rel = fp.rel, knownRels.contains(rel) {
                    exactRel = rel
                } else {
                    let ranked = knownRels
                        .map { ($0, score(fp, rel: $0)) }
                        .filter { $0.1 >= 60 }
                        .sorted { $0.1 > $1.1 }
                    if let top = ranked.first,
                       ranked.count == 1
                        || ranked[1].1 < top.1 {
                        exactRel = top.0
                    } else if !ranked.isEmpty {
                        newPending.append(PendingSubtitleImport(
                            kind: .suspect, track: track,
                            candidates: ranked.prefix(5)
                                .map(\.0)))
                        continue
                    }
                }
                if let rel = exactRel {
                    if existingKey(track: track, rel: rel) != nil {
                        newPending.append(PendingSubtitleImport(
                            kind: .conflict, track: track,
                            matchedRel: rel))
                    } else {
                        save(track: track, rel: rel)
                        auto += 1
                    }
                } else if let rel = fp.rel {
                    // Archive from another library with the
                    // same rel layout: identity match, save
                    // under that rel; playback hits it when
                    // the video exists here. Filename-only
                    // suspects above already had their chance.
                    if existingKey(track: track, rel: rel) != nil {
                        newPending.append(PendingSubtitleImport(
                            kind: .conflict, track: track,
                            matchedRel: rel))
                    } else {
                        save(track: track, rel: rel)
                        auto += 1
                    }
                } else {
                    let ranked = knownRels
                        .map { ($0, score(fp, rel: $0)) }
                        .filter { $0.1 > 0 }
                        .sorted { $0.1 > $1.1 }
                    if ranked.isEmpty {
                        storeUnmatched(track)
                        newPending.append(PendingSubtitleImport(
                            kind: .unmatched, track: track))
                    } else {
                        newPending.append(PendingSubtitleImport(
                            kind: .suspect, track: track,
                            candidates: ranked.prefix(5)
                                .map(\.0)))
                    }
                }
            }
            pending = newPending
            report = "自动配上 \(auto) 部"
                + (newPending.isEmpty
                   ? "，全部完成。"
                   : "，\(newPending.count) 部需要确认。")
            showImport = true
            AppLog.write("subtitle-archive",
                         "import auto=\(auto) pending=\(newPending.count)")
        }
    }

    private func existingKey(track: SubtitleArchiveTrack,
                             rel: String) -> String? {
        let key = PregenSubtitleCache.key(
            videoID: "rel:" + rel, lang: track.lang,
            target: track.target, modelRaw: track.model)
        return PregenSubtitleCache.load(key: key) != nil
            ? key : nil
    }

    func save(track: SubtitleArchiveTrack, rel: String) {
        let videoID = "rel:" + rel
        let key = PregenSubtitleCache.key(
            videoID: videoID, lang: track.lang,
            target: track.target, modelRaw: track.model)
        PregenSubtitleCache.save(
            track.cues, key: key,
            meta: PregenSubtitleCache.Meta(
                title: (rel as NSString).lastPathComponent,
                videoID: videoID, lang: track.lang,
                target: track.target, model: track.model,
                cues: track.cues.count,
                updatedAt: Date().timeIntervalSince1970))
        unmatched.removeAll { $0.id == track.id }
        persistUnmatched()
    }

    func storeUnmatched(_ track: SubtitleArchiveTrack) {
        if !unmatched.contains(where: { $0.id == track.id }) {
            unmatched.append(track)
            persistUnmatched()
        }
    }

    func resolve(_ item: PendingSubtitleImport,
                 assignRel: String?) {
        pending.removeAll { $0.id == item.id }
        if let rel = assignRel {
            save(track: item.track, rel: rel)
        } else if item.kind != .conflict {
            storeUnmatched(item.track)
        }
        // Conflict + nil = keep existing, drop the import.
    }

    func deleteUnmatched(_ track: SubtitleArchiveTrack) {
        unmatched.removeAll { $0.id == track.id }
        persistUnmatched()
    }

    func candidates(for track: SubtitleArchiveTrack) -> [String] {
        knownRels
            .map { ($0, score(track.fingerprint, rel: $0)) }
            .sorted { $0.1 > $1.1 }
            .prefix(50).map(\.0)
    }
}

struct SubtitleArchiveImportModifier: ViewModifier {
    @ObservedObject private var store = SubtitleArchiveStore.shared
    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                let ext = url.pathExtension.lowercased()
                if ext == "yksub" || ext == "srt"
                    || ext == "vtt" {
                    store.handle(url: url)
                }
            }
            .sheet(isPresented: $store.showImport) {
                SubtitleImportView()
            }
    }
}

struct SubtitleImportView: View {
    @ObservedObject private var store = SubtitleArchiveStore.shared
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section { Text(store.report) }
                ForEach(store.pending) { item in
                    Section(item.track.fingerprint.title) {
                        switch item.kind {
                        case .conflict:
                            Text("这部视频已有字幕（\(item.matchedRel ?? "")），导入会覆盖。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Button("覆盖现有字幕") {
                                store.resolve(
                                    item,
                                    assignRel: item.matchedRel)
                            }
                            Button("保留现有字幕") {
                                store.resolve(item, assignRel: nil)
                            }
                        case .suspect:
                            Text("疑似匹配，确认配给哪部视频：")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            ForEach(item.candidates, id: \.self) {
                                rel in
                                Button(rel) {
                                    store.resolve(
                                        item, assignRel: rel)
                                }
                            }
                            Button("都不是，存为未匹配") {
                                store.resolve(item, assignRel: nil)
                            }
                        case .unmatched:
                            Text("库里没找到对应视频，已存为未匹配，可在字幕管理里手动配。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Button("知道了") {
                                store.resolve(item, assignRel: nil)
                            }
                        }
                    }
                }
            }
            .navigationTitle("导入字幕")
            .yuankuPageBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// Manual assign sheet for an unmatched track.
struct SubtitleManualAssignView: View {
    var track: SubtitleArchiveTrack
    @ObservedObject private var store = SubtitleArchiveStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    var body: some View {
        NavigationStack {
            List {
                if let rel = track.fingerprint.rel {
                    Section {
                        Button("按存档路径配：\(rel)") {
                            store.save(track: track, rel: rel)
                            dismiss()
                        }
                    }
                }
                Section("库内视频") {
                    ForEach(filtered, id: \.self) { rel in
                        Button(rel) {
                            store.save(track: track, rel: rel)
                            dismiss()
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "搜索文件名")
            .navigationTitle("配给视频")
            .yuankuPageBackground()
            .navigationBarTitleDisplayMode(.inline)
            .task { await store.refreshKnownRels() }
        }
    }
    private var filtered: [String] {
        let all = store.candidates(for: track)
        guard !search.isEmpty else { return all }
        return all.filter {
            $0.localizedCaseInsensitiveContains(search)
        }
    }
}
