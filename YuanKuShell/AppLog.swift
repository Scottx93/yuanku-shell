import Foundation
import SwiftUI

/// In-app diagnostic log for the subtitle pipeline, so user can
/// send it to Edison when subtitles misbehave. Timing/counts only:
/// never logs subtitle text, filenames, URLs or credentials.
@MainActor
final class AppLog: ObservableObject {
    static let shared = AppLog()
    @Published private(set) var entries: [String] = []
    private let maxEntries = 500
    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("yuanku-app.log")
    }()
    private init() {
        if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
            entries = text.split(separator: "\n").map(String.init).suffix(maxEntries).map { $0 }
        }
    }
    var text: String { entries.joined(separator: "\n") }
    private static let ioQueue = DispatchQueue(label: "yuanku.applog.io", qos: .utility)
    private static let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()
    private var lastBody = ""
    private var lastSeenAt: [String: Date] = [:]
    func log(_ category: String, _ message: String) {
        // Perf (build89 audit): DateFormatter alloc per line +
        // repeated identical lines (invalid-clock/thumb spam)
        // churned MainActor and evicted subtitle evidence
        // from the 500-line cap. Dedupe consecutive repeats.
        let body = "[\(category)] \(message)"
        if body == lastBody { return }
        // Exact repeats within 2s (pip controller ready,
        // checkpoint saved) evict evidence without adding
        // information; later repeats still log.
        let now = Date()
        if let seen = lastSeenAt[body],
           now.timeIntervalSince(seen) < 2 { return }
        lastSeenAt[body] = now
        if lastSeenAt.count > 200 {
            lastSeenAt = lastSeenAt.filter {
                now.timeIntervalSince($0.value) < 60
            }
        }
        lastBody = body
        let line = "\(Self.fmt.string(from: Date())) \(body)"
        entries.append(line)
        if entries.count > maxEntries { entries.removeFirst(entries.count - maxEntries) }
        // v8.1: append on a background queue. Rewriting the whole
        // log file on the main actor for every entry contributed
        // to the SMB-page freeze (user could not even share the
        // log from Settings).
        let url = fileURL
        Self.ioQueue.async {
            if let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile()
                fh.write(Data((line + "\n").utf8))
                try? fh.close()
            } else {
                try? (line + "\n").write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }
    nonisolated static func write(_ category: String, _ message: String) {
        Task { @MainActor in shared.log(category, message) }
    }
    func clear() {
        entries = []
        lastBody = ""
        lastSeenAt.removeAll()
        try? FileManager.default.removeItem(at: fileURL)
    }
    /// Export file for the share sheet.
    func exportURL() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanku-app.log")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

/// 设置 › App 日志: view, copy, share/export .log, clear.
struct AppLogView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var log = AppLog.shared
    @State private var copied = false
    @State private var showClearConfirm = false
    var body: some View {
        NavigationStack {
            Group {
                if log.entries.isEmpty {
                    ContentUnavailableView {
                        Label("暂无日志", systemImage: "doc.text.magnifyingglass")
                    } description: {
                        Text("播放视频并开启 AI 字幕后，这里会记录字幕管线状态。")
                    }
                } else {
                    ScrollView {
                        Text(log.text)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .accessibilityLabel("App 日志，共 \(log.entries.count) 条")
                    }
                }
            }
            .navigationTitle("App 日志")
            .yuankuPageBackground()
            .navigationBarTitleDisplayMode(.inline)
            .sensoryFeedback(.success, trigger: copied) { _, new in new }
            .bottomConfirmationDialog("清空 App 日志？",
                                isPresented: $showClearConfirm,
                                titleVisibility: .visible) {
                Button("清空日志", role: .destructive) { log.clear(); copied = false }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除本机保存的全部日志，无法恢复。需要留存时请先复制或分享导出。")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("清空", role: .destructive) { showClearConfirm = true }
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(log.entries.isEmpty)
                        .accessibilityHint("清空前会再次确认")
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = log.text
                        copied = true
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(log.entries.isEmpty)
                    .accessibilityLabel(copied ? "日志已复制" : "复制日志")
                    ShareLink(item: log.exportURL()) {
                        Image(systemName: "square.and.arrow.up")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(log.entries.isEmpty)
                    .accessibilityLabel("分享日志")
                    Button("完成") { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
    }
}
