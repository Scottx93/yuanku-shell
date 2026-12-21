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
    func log(_ category: String, _ message: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        let line = "\(fmt.string(from: Date())) [\(category)] \(message)"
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
    var body: some View {
        NavigationStack {
            ScrollView {
                Text(log.entries.isEmpty ? "暂无日志。播放视频并开启 AI 字幕后，这里会记录字幕管线状态。"
                                         : log.text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .navigationTitle("App 日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("清空", role: .destructive) { log.clear() }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = log.text
                        copied = true
                    }
                    ShareLink(item: log.exportURL()) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
