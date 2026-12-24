import SwiftUI
import UniformTypeIdentifiers

// 本机整个文件夹 (user 2026-12-21; build 49 shown inside
// the 文件 tab, no longer its own bottom tab). Access persists
// across launches via a security-scoped bookmark in UserDefaults.
struct LocalFolder: Identifiable, Equatable {
    var id: UUID
    var name: String
    var url: URL
}

@MainActor
final class LocalFolderStore: ObservableObject {
    static let shared = LocalFolderStore()
    @Published private(set) var folders: [LocalFolder] = []
    private let key = "localFolderBookmarks.v1"
    private var accessed: [UUID: URL] = [:]

    private struct Record: Codable { var id: UUID; var name: String; var bookmark: Data }

    init() { load() }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let records = try? JSONDecoder().decode([Record].self, from: data) else {
            folders = []
            return
        }
        var out: [LocalFolder] = []
        for record in records {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: record.bookmark,
                                     options: [.withoutUI],
                                     relativeTo: nil,
                                     bookmarkDataIsStale: &stale) else {
                AppLog.write("local", "folder bookmark resolve failed name=\(record.name)")
                continue
            }
            if url.startAccessingSecurityScopedResource() {
                accessed[record.id] = url
            }
            out.append(LocalFolder(id: record.id,
                                   name: record.name.isEmpty ? url.lastPathComponent : record.name,
                                   url: url))
            if stale { refreshBookmark(id: record.id, url: url) }
        }
        folders = out
        AppLog.write("local", "folders loaded count=\(out.count)")
    }

    private func records() -> [Record] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return [] }
        return records
    }
    private func persist(_ records: [Record]) {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    private func refreshBookmark(id: UUID, url: URL) {
        guard let bookmark = try? url.bookmarkData(options: [],
                                                   includingResourceValuesForKeys: nil,
                                                   relativeTo: nil) else { return }
        var all = records()
        if let i = all.firstIndex(where: { $0.id == id }) {
            all[i].bookmark = bookmark
            persist(all)
        }
    }

    @discardableResult
    func add(url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if !scoped { } }
        guard let bookmark = try? url.bookmarkData(options: [],
                                                   includingResourceValuesForKeys: nil,
                                                   relativeTo: nil) else {
            AppLog.write("local", "folder bookmark create failed name=\(url.lastPathComponent)")
            if scoped { url.stopAccessingSecurityScopedResource() }
            return false
        }
        let name = url.lastPathComponent.isEmpty ? "本机文件夹" : url.lastPathComponent
        var all = records()
        if let i = all.firstIndex(where: { $0.name == name }) {
            all[i].bookmark = bookmark
            persist(all)
            load()
            AppLog.write("local", "folder updated name=\(name)")
            return true
        }
        let id = UUID()
        all.append(Record(id: id, name: name, bookmark: bookmark))
        persist(all)
        if scoped { accessed[id] = url }
        load()
        AppLog.write("local", "folder added name=\(name) total=\(folders.count)")
        return true
    }

    func remove(_ folder: LocalFolder) {
        persist(records().filter { $0.id != folder.id })
        if let url = accessed.removeValue(forKey: folder.id) {
            url.stopAccessingSecurityScopedResource()
        }
        load()
        AppLog.write("local", "folder removed name=\(folder.name)")
    }
}

struct LocalFolderEntry: Identifiable {
    var url: URL
    var isDirectory: Bool
    var size: Int64
    var modified: Date?
    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var isVideo: Bool {
        ["mp4","mov","m4v","mkv","wmv","avi","flv","ts","m2ts","webm","mpg","mpeg","rmvb","3gp"]
            .contains(url.pathExtension.lowercased())
    }
}

enum LocalFolderBrowser {
    static func entries(in dir: URL) -> [LocalFolderEntry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let items = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: keys)) ?? []
        return items.compactMap { url in
            guard !url.lastPathComponent.hasPrefix(".") else { return nil }
            let v = try? url.resourceValues(forKeys: Set(keys))
            let isDir = v?.isDirectory ?? false
            let entry = LocalFolderEntry(url: url, isDirectory: isDir,
                                         size: Int64(v?.fileSize ?? 0),
                                         modified: v?.contentModificationDate)
            return (isDir || entry.isVideo) ? entry : nil
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
    static func sizeText(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct LocalFolderTabView: View {
    var folder: LocalFolder
    var onPlay: (URL, [PlaylistItem]) -> Void
    @ObservedObject private var store = LocalFolderStore.shared
    @State private var showRemove = false

    var body: some View {
        NavigationStack {
            LocalFolderListView(dir: folder.url, title: folder.name, onPlay: onPlay)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button(role: .destructive) { showRemove = true } label: {
                                Label("从文件里移除", systemImage: "trash").foregroundStyle(.red)
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("文件夹选项")
                    }
                }
                .bottomConfirmationDialog("移除「\(folder.name)」？",
                                    isPresented: $showRemove, titleVisibility: .visible) {
                    Button("移除", role: .destructive) { store.remove(folder) }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("只从文件列表移除，不删除文件夹里的任何文件。")
                }
        }
    }
}

struct LocalFolderListView: View {
    var dir: URL
    var title: String
    var onPlay: (URL, [PlaylistItem]) -> Void
    @State private var entries: [LocalFolderEntry] = []
    @State private var query = ""
    @State private var loaded = false

    private var shown: [LocalFolderEntry] {
        query.isEmpty ? entries
            : entries.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
    private var videos: [LocalFolderEntry] { shown.filter { !$0.isDirectory } }

    var body: some View {
        Group {
            if !loaded {
                ProgressView("正在读取文件夹…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty && !query.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配项", systemImage: "magnifyingglass")
                } description: {
                    Text("当前文件夹没有与「\(query)」匹配的项目。")
                } actions: {
                    Button("清除搜索") { query = "" }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                }
            } else if shown.isEmpty {
                ContentUnavailableView {
                    Label("这个文件夹是空的", systemImage: "folder")
                } description: {
                    Text("里面没有视频或子文件夹。")
                } actions: {
                    Button("重新读取") { reload() }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                }
            } else {
                List {
                    ForEach(shown) { entry in
                        if entry.isDirectory {
                            NavigationLink {
                                LocalFolderListView(dir: entry.url, title: entry.name, onPlay: onPlay)
                            } label: {
                                Label(entry.name, systemImage: "folder.fill").lineLimit(2)
                                    .frame(minHeight: 44)
                            }
                            .accessibilityLabel("文件夹，\(entry.name)")
                            .accessibilityHint("打开这个文件夹")
                        } else {
                            Button {
                                AppLog.write("local", "folder play name=\(entry.name)")
                                onPlay(entry.url, videos.map {
                                    PlaylistItem(url: $0.url, title: $0.name)
                                })
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "play.rectangle.fill")
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.name).lineLimit(2)
                                        let size = LocalFolderBrowser.sizeText(entry.size)
                                        if !size.isEmpty {
                                            Text(size).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("视频，\(entry.name)")
                            .accessibilityHint("播放这个视频")
                }
            }
        }
            }
        }
        .navigationTitle(title)
        .yuankuPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索当前文件夹")
        .refreshable { reload() }
        .onAppear { reload() }
    }
    private func reload() {
        entries = LocalFolderBrowser.entries(in: dir)
        loaded = true
        AppLog.write("local", "folder list title=\(title) entries=\(entries.count)")
    }
}
