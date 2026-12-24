import SwiftUI
import UIKit
import PhotosUI
import Photos
import Network
import UniformTypeIdentifiers

// 新增网络储存: grouped — 媒体服务器 (源库 only; unintegrated
// placeholders removed 2026-12-24 per Scott) / 局域网存储 (SMB) / 本机.
// 云端储存, FTP and 开启连结 entries are closed (removed from this
// page; their views stay in the file for possible later use).
struct AddStorageView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var smbStore = SMBStore.shared
    @ObservedObject private var folderStore = LocalFolderStore.shared
    @AppStorage("serverURL") private var serverURL: String = ""

    var body: some View {
        NavigationStack {
            List {
                Section("媒体服务器") {
                    NavigationLink { YuanKuAddView { dismiss() } } label: {
                        mediaRow("源库", serverURL.isEmpty ? "添加源库媒体服务器" : serverURL) {
                            badge(bg: .black) {
                                Text("Y").font(.title2.bold()).foregroundStyle(.white)
                            }
                        }
                    }
                }
                Section("局域网存储") {
                    NavigationLink { SMBSettingsView(store: smbStore) } label: {
                        mediaRow("SMB", smbStore.servers.isEmpty ? "未添加" : "\(smbStore.servers.count) 台服务器") {
                            badge(bg: .teal) {
                                Image(systemName: "server.rack").font(.title3).foregroundStyle(.white)
                            }
                        }
                    }
                }
                Section("本机") {
                    // Merged (v1.0.4): one 本机 entry -- the detail
                    // page holds 相册/文件/文件夹页签/已存视频, so
                    // the duplicate folder row here is gone.
                    NavigationLink { LocalFilesView(onPlay: play) } label: {
                        mediaRow("本机档案",
                                 folderStore.folders.isEmpty
                                     ? "相册 / 文件 App / 本机文件夹"
                                     : "相册 / 文件 / 已添加 \(folderStore.folders.count) 个文件夹") {
                            badge(bg: AppTheme.accent) {
                                Image(systemName: "iphone").font(.title3).foregroundStyle(.black)
                            }
                        }
                    }
                    NavigationLink { WiFiTransferView(onPlay: play) } label: {
                        mediaRow("Wi-Fi 传输", "浏览器上传到本机") {
                            badge(bg: AppTheme.accent) {
                                Image(systemName: "wifi").font(.title3).foregroundStyle(.black)
                            }
                        }
                    }
                }
            }
            .navigationTitle("新增网络储存")
            .yuankuPageBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.frame(minWidth: 44, minHeight: 44)
                }
            }
        }
    }
    private func play(_ url: URL, _ list: [PlaylistItem]) { dismiss(); onPlay(url, list) }
    private func badge<Content: View>(bg: Color, @ViewBuilder _ content: () -> Content) -> some View {
        content().frame(width: 44, height: 44)
            .background(bg, in: RoundedRectangle(cornerRadius: 10))
    }
    private func mediaRow<B: View>(_ t: String, _ sub: String, @ViewBuilder _ icon: () -> B) -> some View {
        HStack(spacing: 14) {
            icon().accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(t)
                Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(t)，\(sub)")
    }
}

// 添加源库媒体服务器: address saved to the same serverURL the
// 资源库 tab loads; saving closes the add sheet.
struct YuanKuAddView: View {
    var onSaved: () -> Void
    @AppStorage("serverURL") private var serverURL: String = ""
    @State private var draft: String = ""
    @State private var showClearConfirm = false
    var body: some View {
        Form {
            Section("源库服务器地址") {
                LabeledContent("服务器地址") {
                    TextField("如 192.168.1.10:8765", text: $draft)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .multilineTextAlignment(.trailing)
                        .frame(minHeight: 44)
                        .accessibilityLabel("源库服务器地址")
                }
                Text("填你自己源库服务器的 IP:端口（如 192.168.1.10:8765）或完整网址，手机与服务器需在同一局域网。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Button("保存并打开资源库") {
                    serverURL = ServerSettingsView.normalize(draft)
                    onSaved()
                }
                .frame(minHeight: 44)
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                if !serverURL.isEmpty {
                    Button("清除已保存地址", role: .destructive) { showClearConfirm = true }
                        .frame(minHeight: 44)
                        .accessibilityHint("清除前会再次确认")
                }
            }
        }
        .navigationTitle("源库")
        .yuankuPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .bottomConfirmationDialog("清除已保存的源库地址？",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清除地址", role: .destructive) { serverURL = ""; draft = "" }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后资源库页签将不再连接这台服务器，需要重新添加地址才能恢复。")
        }
        .onAppear { draft = serverURL }
    }
}

let videoExts = ["mp4","mov","m4v","mkv","wmv","avi","flv","ts","webm","mpg","mpeg","rmvb","3gp"]

// MARK: - 开启连结
struct OpenLinkView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @State private var link = ""
    var body: some View {
        Form {
            Section("视频网址") {
                LabeledContent("网址") {
                    TextField("https://…/video.mp4", text: $link)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .multilineTextAlignment(.trailing)
                        .frame(minHeight: 44)
                        .accessibilityLabel("视频网址")
                }
                Button("播放") {
                    var t = link.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.lowercased().hasPrefix("http") { t = "https://" + t }
                    guard let u = URL(string: t) else { return }
                    onPlay(u, [PlaylistItem(url: u, title: u.lastPathComponent)])
                }
                .frame(minHeight: 44)
                .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Section { Text("支持直链视频（MP4/MOV/MKV/WMV 等），播放与 AI 字幕走现有播放器。").font(.footnote).foregroundStyle(.secondary) }
        }.navigationTitle("开启连结").navigationBarTitleDisplayMode(.inline).yuankuPageBackground()
    }
}

// MARK: - 本机档案
struct LocalFilesView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @State private var importing = false
    @State private var pickingPhotos = false
    @State private var pickingFolder = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importingPhotos = false
    @State private var status = ""
    @State private var docs: [URL] = []
    private enum DocAction {
        case hide(URL)        // 删除记录：只从列表移除，文件保留
        case deleteFile(URL)  // 删除文件：删 App 副本并移除记录
        var url: URL { switch self { case .hide(let u), .deleteFile(let u): return u } }
        var isDeleteFile: Bool { if case .deleteFile = self { return true }; return false }
    }
    @State private var pendingAction: DocAction?
    @State private var pendingFolderRemove: LocalFolder?
    @State private var docsLoaded = false
    @ObservedObject private var folderStore = LocalFolderStore.shared
    var body: some View {
        List {
            Button {
                AppLog.write("local", "photos picker presented")
                pickingPhotos = true
            } label: {
                if importingPhotos {
                    HStack(spacing: 10) {
                        ProgressView().accessibilityHidden(true)
                        Text("正在从相册导入…").foregroundStyle(.secondary)
                    }
                } else {
                    Label {
                        Text("从相册添加视频").foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "photo.on.rectangle.angled").foregroundStyle(.tint)
                    }
                }
            }
            .frame(minHeight: 44)
            .disabled(importingPhotos)
            .accessibilityLabel(importingPhotos ? "正在从相册导入" : "从相册添加视频")
            Button { importing = true } label: {
                Label {
                    Text("从文件 App 选择视频").foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "folder.badge.plus").foregroundStyle(.tint)
                }
            }
            .frame(minHeight: 44)
            Button { pickingFolder = true } label: {
                Label {
                    Text("添加本机文件夹（显示在文件里）").foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "folder.fill").foregroundStyle(.tint)
                }
            }
            .frame(minHeight: 44)
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited {
                VStack(alignment: .leading, spacing: 4) {
                    Text("相册为受限访问：单独导入走系统导出，较慢。授予完全访问后可直拷原文件，速度快很多。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("去设置授予完全访问") {
                        if let u = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(u)
                        }
                    }.font(.footnote)
                }
            }
            if !status.isEmpty {
                Text(status).font(.footnote).foregroundStyle(.secondary)
                    .accessibilityLabel(status)
            }
            if docsLoaded && docs.isEmpty && folderStore.folders.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("暂无本机视频", systemImage: "play.rectangle")
                    } description: {
                        Text("从相册或文件 App 添加视频，或添加整个本机文件夹。")
                    }
                    .listRowBackground(Color.clear)
                }
            }
            if !folderStore.folders.isEmpty {
                Section("本机文件夹") {
                    ForEach(folderStore.folders) { folder in
                        HStack {
                            Label(folder.name, systemImage: "folder.fill").lineLimit(1)
                            Spacer()
                            Button(role: .destructive) { pendingFolderRemove = folder } label: {
                                Image(systemName: "trash").foregroundStyle(.red)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("移除文件夹 \(folder.name)")
                            .accessibilityHint("移除前会再次确认，不删除文件")
                        }
                        .frame(minHeight: 44)
                    }
                }
            }
            if !docs.isEmpty {
                Section("本机已存视频") {
                    ForEach(docs, id: \.self) { u in
                        Button { play(u) } label: {
                            HStack {
                                Label {
                                    Text(u.lastPathComponent).foregroundStyle(.primary)
                                } icon: {
                                    Image(systemName: "play.rectangle.fill").foregroundStyle(.tint)
                                }.lineLimit(2)
                                Spacer()
                                if let size = Self.fileSizeText(u) {
                                    Text(size).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel("视频，\(u.lastPathComponent)")
                        .accessibilityHint("播放这个视频")
                        .accessibilityActions {
                            Button("删除记录") { pendingAction = .hide(u) }
                            Button("删除文件", role: .destructive) { pendingAction = .deleteFile(u) }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { pendingAction = .deleteFile(u) } label: {
                                Label("删除文件", systemImage: "trash").foregroundStyle(.red)
                            }
                        }
                        .contextMenu {
                            Button { pendingAction = .hide(u) } label: {
                                Label("删除记录", systemImage: "minus.circle")
                            }
                            Button(role: .destructive) { pendingAction = .deleteFile(u) } label: {
                                Label("删除文件", systemImage: "trash").foregroundStyle(.red)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("本机档案").navigationBarTitleDisplayMode(.inline)
        .yuankuPageBackground()
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie, .data],
                      allowsMultipleSelection: false) { r in
            guard case .success(let urls) = r, let u = urls.first else { return }
            let scoped = u.startAccessingSecurityScopedResource()
            let dest = Self.docsDir().appendingPathComponent(u.lastPathComponent)
            Self.unhideDoc(dest)
            try? FileManager.default.removeItem(at: dest)
            if (try? FileManager.default.copyItem(at: u, to: dest)) != nil { play(dest) } else { play(u) }
            if scoped { u.stopAccessingSecurityScopedResource() }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photoItems,
                      maxSelectionCount: 20, matching: .videos)
        .onChange(of: photoItems) { items in
            guard !items.isEmpty else { return }
            importingPhotos = true
            status = "正在导入 \(items.count) 个相册视频…"
            AppLog.write("local", "photos import start count=\(items.count)")
            Task {
                // Build 56: import up to 3 concurrently with
                // progress (was strictly serial: each 4K clip
                // fully exported+copied before the next, no
                // feedback -- Scott: 添加视频慢).
                let t0 = Date()
                var imported: [URL] = []
                await withTaskGroup(of: URL?.self) { group in
                    var iterator = items.makeIterator()
                    func enqueueNext() {
                        guard let item = iterator.next() else { return }
                        group.addTask {
                            do {
                                // Build 65 (Scott: 单独导入慢):
                                // PhotosPicker loadTransferable
                                // exports/transcodes via system,
                                // slow for single 4K clip. Fast
                                // path streams original resource
                                // bytes directly, no transcode.
                                if let url = try await Self.importOriginal(item) {
                                    return url
                                }
                                return try await item.loadTransferable(
                                    type: ImportedMovie.self)?.url
                            } catch {
                                AppLog.write("local",
                                    "photos import item failed error=\(error.localizedDescription)")
                                return nil
                            }
                        }
                    }
                    for _ in 0..<min(3, items.count) { enqueueNext() }
                    for await url in group {
                        if let url { imported.append(url) }
                        let done = imported.count
                        await MainActor.run {
                            status = "正在导入 \(done)/\(items.count) 个相册视频…"
                        }
                        enqueueNext()
                    }
                }
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                await MainActor.run {
                    importingPhotos = false
                    photoItems = []
                    docs = Self.listDocs()
                    status = imported.isEmpty
                        ? "相册导入失败（详见日志）"
                        : "已添加到源库 \(imported.count) 个视频，点下方列表播放"
                    AppLog.write("local", "photos import done count=\(imported.count) ms=\(ms) autoplay=false")
                    // Build 69: adding never auto-plays; the
                    // user taps the list row to play (manual
                    // play also keeps realtime translation on
                    // the normal local-file pipeline).
                }
            }
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { r in
            guard case .success(let urls) = r, let u = urls.first else { return }
            status = folderStore.add(url: u)
                ? "已添加文件夹：\(u.lastPathComponent)（在「文件」里打开）" : "添加文件夹失败"
        }
        .onAppear { docs = Self.listDocs(); docsLoaded = true }
        .bottomConfirmationDialog("移除「\(pendingFolderRemove?.name ?? "")」？",
            isPresented: Binding(
            get: { pendingFolderRemove != nil },
            set: { if !$0 { pendingFolderRemove = nil } }),
            titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                if let folder = pendingFolderRemove { folderStore.remove(folder) }
                pendingFolderRemove = nil
            }
            Button("取消", role: .cancel) { pendingFolderRemove = nil }
        } message: {
            Text("只从文件列表移除，不删除文件夹里的任何文件。")
        }
        .bottomConfirmationDialog(pendingAction?.isDeleteFile == true ? "删除文件？" : "删除记录？",
            isPresented: Binding(
            get: { pendingAction != nil },
            set: { if !$0 { pendingAction = nil } }),
            titleVisibility: .visible) {
            Button(pendingAction?.isDeleteFile == true ? "删除文件" : "删除记录",
                   role: pendingAction?.isDeleteFile == true ? .destructive : nil) {
                if let action = pendingAction {
                    if action.isDeleteFile { deleteDoc(action.url) } else { hideDoc(action.url) }
                }
                pendingAction = nil
            }
            Button("取消", role: .cancel) { pendingAction = nil }
        } message: {
            if pendingAction?.isDeleteFile == true {
                Text("删除 App 里保存的副本并移除记录，不影响相册或文件 App 里的原件。")
            } else {
                Text("只从列表移除这条记录，文件仍保留在 App 里并继续占空间。")
            }
        }
    }
    private func hideDoc(_ u: URL) {
        var hidden = Self.hiddenDocs()
        hidden.insert(Self.relKey(u))
        Self.saveHiddenDocs(hidden)
        AppLog.write("local", "doc record hidden name=\(u.lastPathComponent)")
        status = "已删除记录：\(u.lastPathComponent)（文件仍在 App 里占空间）"
        docs = Self.listDocs()
    }
    private func deleteDoc(_ u: URL) {
        if let record = DownloadManager.shared.record(forFile: u) {
            DownloadManager.shared.remove(record, deleteFile: true)
            status = "已删除文件：\(u.lastPathComponent)"
            docs = Self.listDocs()
            return
        }
        do {
            try FileManager.default.removeItem(at: u)
            Self.unhideDoc(u)
            AppLog.write("local", "doc deleted name=\(u.lastPathComponent)")
            status = "已删除文件：\(u.lastPathComponent)"
        } catch {
            status = "删除失败：\(u.lastPathComponent)"
            AppLog.write("local", "doc delete failed name=\(u.lastPathComponent)")
        }
        docs = Self.listDocs()
    }
    // 删除记录的排除名单：按相对 Documents 的路径持久化，重启后不重现。
    private static let hiddenDocsKey = "yuanku.hiddenLocalDocs.v1"
    static func relKey(_ u: URL) -> String {
        let base = docsDir().standardizedFileURL.path + "/"
        let path = u.standardizedFileURL.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : u.lastPathComponent
    }
    static func hiddenDocs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: hiddenDocsKey) ?? [])
    }
    static func saveHiddenDocs(_ hidden: Set<String>) {
        UserDefaults.standard.set(Array(hidden).sorted(), forKey: hiddenDocsKey)
    }
    /// 重新导入/上传同名文件时取消排除，让新文件正常显示。
    static func unhideDoc(_ u: URL) {
        var hidden = hiddenDocs()
        if hidden.remove(relKey(u)) != nil { saveHiddenDocs(hidden) }
    }
    static func fileSizeText(_ u: URL) -> String? {
        guard let size = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
    private func play(_ u: URL) {
        // Build 49: downloaded videos carry their server rel
        // so an already-generated local subtitle track
        // (keyed "rel:<rel>") loads offline exactly as in
        // streamed playback.
        let list = (docs.isEmpty ? [u] : docs).map { doc in
            let record = DownloadManager.shared.record(forFile: doc)
            return PlaylistItem(url: doc,
                                title: record?.title ?? doc.lastPathComponent,
                                region: record?.region,
                                rel: record?.rel)
        }
        onPlay(u, list)
    }
    static func docsDir() -> URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d
    }

    /// Fast single import: PHAssetResource original bytes
    /// streamed to Documents (no system export/transcode).
    /// Returns nil when no identifier/asset (limited access)
    /// so caller falls back to loadTransferable.
    static func importOriginal(_ item: PhotosPickerItem) async throws -> URL? {
        guard let id = item.itemIdentifier else {
            AppLog.write("local", "photos import no identifier (limited access?) fallback export")
            return nil
        }
        let fetched = PHAsset.fetchAssets(
            withLocalIdentifiers: [id], options: nil)
        guard let asset = fetched.firstObject else {
            AppLog.write("local", "photos import asset not fetchable (limited access) fallback export")
            return nil
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: {
            $0.type == .fullSizeVideo || $0.type == .video
        }) else { return nil }
        let dir = docsDir()
        var dest = dir.appendingPathComponent(resource.originalFilename)
        let fm = FileManager.default
        let expected = (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? -1
        func size(_ u: URL) -> Int64 {
            (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                .map(Int64.init) ?? -1
        }
        if fm.fileExists(atPath: dest.path), expected > 0,
           size(dest) == expected {
            unhideDoc(dest)
            AppLog.write("local", "photos import reuse name=\(dest.lastPathComponent)")
            return dest
        }
        if fm.fileExists(atPath: dest.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            dest = dir.appendingPathComponent(
                "\(dest.deletingPathExtension().lastPathComponent)-\(stamp).\(dest.pathExtension)")
        }
        unhideDoc(dest)
        fm.createFile(atPath: dest.path, contents: nil)
        let handle = try FileHandle(forWritingTo: dest)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let t0 = Date()
        do {
            try await withCheckedThrowingContinuation {
                (cont: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().requestData(
                    for: resource, options: options,
                    dataReceivedHandler: { data in
                        try? handle.write(contentsOf: data)
                    },
                    completionHandler: { error in
                        if let error { cont.resume(throwing: error) }
                        else { cont.resume() }
                    })
            }
        } catch {
            try? handle.close()
            try? fm.removeItem(at: dest)
            throw error
        }
        try? handle.close()
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        AppLog.write("local",
            "photos imported original name=\(dest.lastPathComponent) bytes=\(size(dest)) ms=\(ms)")
        return dest
    }
    static func listDocs() -> [URL] {
        let fm = FileManager.default
        let hidden = hiddenDocs()
        var out: [URL] = []
        for dir in [docsDir(),
                    docsDir().appendingPathComponent("WiFiUploads"),
                    docsDir().appendingPathComponent("Downloads")] {
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            out += items.filter {
                videoExts.contains($0.pathExtension.lowercased()) && !hidden.contains(relKey($0))
            }
        }
        return out.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// PhotosPicker video import: copies the picked movie into the
/// app Documents folder so it plays like other local files.
struct ImportedMovie: Transferable {
    var url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dir = LocalFilesView.docsDir()
            var dest = dir.appendingPathComponent(received.file.lastPathComponent)
            let fm = FileManager.default
            func size(_ u: URL) -> Int64 {
                (try? u.resourceValues(forKeys: [.fileSizeKey])
                    .fileSize).map(Int64.init) ?? -1
            }
            // Build 56: re-adding the same clip used to copy
            // the whole file again under a timestamped name.
            // Same name + same size = already imported, reuse.
            if fm.fileExists(atPath: dest.path),
               size(dest) == size(received.file), size(dest) > 0 {
                LocalFilesView.unhideDoc(dest)
                AppLog.write("local", "photos import reuse name=\(dest.lastPathComponent)")
                return ImportedMovie(url: dest)
            }
            if fm.fileExists(atPath: dest.path) {
                let stamp = Int(Date().timeIntervalSince1970)
                dest = dir.appendingPathComponent(
                    "\(dest.deletingPathExtension().lastPathComponent)-\(stamp).\(dest.pathExtension)")
            }
            LocalFilesView.unhideDoc(dest)
            // Move the exported temp file instead of copying
            // it a second time (4K clips are hundreds of MB);
            // fall back to copy if the move is refused.
            do {
                try fm.moveItem(at: received.file, to: dest)
            } catch {
                try fm.copyItem(at: received.file, to: dest)
            }
            AppLog.write("local", "photos imported name=\(dest.lastPathComponent)")
            return ImportedMovie(url: dest)
        }
    }
}

// MARK: - FTP (plain FTP, PASV list + download-to-temp play)
struct FTPEntry: Identifiable { var name: String; var isDir: Bool; var id: String { name } }

final class FTPClient {
    private var conn: NWConnection?
    private var buf = Data()
    private let q = DispatchQueue(label: "ftp")
    func connect(host: String, port: UInt16, user: String, pass: String) async throws {
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        conn?.start(queue: q)
        _ = try await reply()
        _ = try await cmd("USER \(user.isEmpty ? "anonymous" : user)")
        _ = try await cmd("PASS \(pass.isEmpty ? "anonymous@" : pass)")
        _ = try await cmd("TYPE I")
    }
    func list(path: String) async throws -> [FTPEntry] {
        let data = try await pasv()
        let c = NWConnection(host: data.0, port: data.1, using: .tcp); c.start(queue: q)
        _ = try await cmd(path.isEmpty ? "LIST" : "LIST \(path)")
        let raw = try await readAll(c); _ = try await reply()
        return String(decoding: raw, as: UTF8.self).split(separator: "\r\n").compactMap { line in
            let s = String(line); guard s.count > 10 else { return nil }
            let name = s.split(separator: " ").last.map(String.init) ?? s
            guard name != "." && name != ".." else { return nil }
            return FTPEntry(name: name, isDir: s.hasPrefix("d"))
        }.sorted { ($0.isDir ? 0 : 1, $0.name) < ($1.isDir ? 0 : 1, $1.name) }
    }
    func download(path: String, to dest: URL) async throws {
        let data = try await pasv()
        let c = NWConnection(host: data.0, port: data.1, using: .tcp); c.start(queue: q)
        _ = try await cmd("RETR \(path)")
        let raw = try await readAll(c); _ = try await reply()
        try raw.write(to: dest)
    }
    private func pasv() async throws -> (NWEndpoint.Host, NWEndpoint.Port) {
        let r = try await cmd("PASV")
        let nums = r.split { !$0.isNumber }.compactMap { Int($0) }
        guard nums.count >= 6 else { throw err("PASV 解析失败：\(r)") }
        let host = "\(nums[0]).\(nums[1]).\(nums[2]).\(nums[3])"
        let port = UInt16(nums[4] * 256 + nums[5])
        return (NWEndpoint.Host(host), NWEndpoint.Port(rawValue: port)!)
    }
    private func cmd(_ s: String) async throws -> String {
        guard let conn else { throw err("未连接") }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            conn.send(content: Data((s + "\r\n").utf8), completion: .contentProcessed { e in
                if let e { c.resume(throwing: e) } else { c.resume() }
            })
        }
        return try await reply()
    }
    private func reply() async throws -> String {
        while true {
            if let i = buf.range(of: Data("\r\n".utf8)) {
                let line = String(decoding: buf[..<i.lowerBound], as: UTF8.self)
                buf.removeSubrange(..<i.upperBound)
                // multi-line replies: "220-..." continues, "220 ..." ends
                if line.count >= 4, Array(line)[3] == "-" { continue }
                if let code = Int(line.prefix(3)), code >= 400 { throw err(line) }
                return line
            }
            guard let conn else { throw err("未连接") }
            let chunk: Data = try await withCheckedThrowingContinuation { c in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { d, _, done, e in
                    if let e { c.resume(throwing: e) }
                    else if let d, !d.isEmpty { c.resume(returning: d) }
                    else { c.resume(throwing: self.err(done ? "连接关闭" : "无数据")) }
                }
            }
            buf += chunk
        }
    }
    private func readAll(_ c: NWConnection) async throws -> Data {
        var out = Data()
        while true {
            let (d, done): (Data, Bool) = try await withCheckedThrowingContinuation { cont in
                c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { d, _, done, e in
                    if let e { cont.resume(throwing: e) } else { cont.resume(returning: (d ?? Data(), done)) }
                }
            }
            out += d
            if done { break }
        }
        c.cancel(); return out
    }
    private func err(_ s: String) -> NSError { NSError(domain: "FTP", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
}

struct FTPView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @AppStorage("ftpHost") private var host = ""
    @AppStorage("ftpPort") private var port = "21"
    @AppStorage("ftpUser") private var user = ""
    @State private var pass = ""
    @State private var path = ""
    @State private var entries: [FTPEntry] = []
    @State private var status = ""
    @State private var busy = false
    @State private var busyLabel = "连接中…"
    private let client = FTPClient()
    var body: some View {
        List {
            Section("FTP 服务器") {
                LabeledContent("主机地址") {
                    TextField("主机地址", text: $host)
                        .textInputAutocapitalization(.never).disableAutocorrection(true)
                        .keyboardType(.URL).textContentType(.URL)
                        .multilineTextAlignment(.trailing).frame(minHeight: 44)
                        .accessibilityLabel("FTP 主机地址")
                }
                LabeledContent("端口") {
                    TextField("端口", text: $port).keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing).frame(minHeight: 44)
                        .accessibilityLabel("FTP 端口")
                }
                LabeledContent("用户名") {
                    TextField("留空匿名", text: $user)
                        .textInputAutocapitalization(.never).disableAutocorrection(true)
                        .textContentType(.username)
                        .multilineTextAlignment(.trailing).frame(minHeight: 44)
                        .accessibilityLabel("FTP 用户名，留空为匿名")
                }
                LabeledContent("密码") {
                    SecureField("密码", text: $pass)
                        .textContentType(.password)
                        .multilineTextAlignment(.trailing).frame(minHeight: 44)
                        .accessibilityLabel("FTP 密码")
                }
                Button { connect() } label: {
                    if busy {
                        HStack(spacing: 10) {
                            ProgressView().accessibilityHidden(true)
                            Text(busyLabel)
                        }
                    } else {
                        Text("连接")
                    }
                }
                .frame(minHeight: 44)
                .disabled(host.isEmpty || busy)
                if !status.isEmpty {
                    Text(status).font(.footnote)
                        .foregroundStyle(status.hasPrefix("失败") || status.hasPrefix("下载失败")
                                         ? Color.red : Color.secondary)
                }
            }
            if !entries.isEmpty || !path.isEmpty {
                Section(path.isEmpty ? "/" : path) {
                    if !path.isEmpty {
                        Button { path = (path as NSString).deletingLastPathComponent; reload() } label: {
                            Label {
                                Text("上一级").foregroundStyle(.primary)
                            } icon: {
                                Image(systemName: "arrow.up.left").foregroundStyle(.tint)
                            }
                        }
                        .frame(minHeight: 44)
                    }
                    ForEach(entries) { e in
                        Button { open(e) } label: {
                            Label {
                                Text(e.name).foregroundStyle(.primary)
                            } icon: {
                                Image(systemName: e.isDir ? "folder.fill" : "play.rectangle.fill").foregroundStyle(.tint)
                            }.lineLimit(2)
                        }
                        .frame(minHeight: 44)
                        .accessibilityLabel(e.isDir ? "文件夹，\(e.name)" : "视频，\(e.name)")
                        .accessibilityHint(e.isDir ? "打开这个文件夹" : "下载并播放")
                    }
                }
            }
        }.navigationTitle("FTP").navigationBarTitleDisplayMode(.inline).yuankuPageBackground()
    }
    private func connect() {
        busy = true; busyLabel = "连接中…"; status = ""
        Task {
            do {
                try await client.connect(host: host, port: UInt16(port) ?? 21, user: user, pass: pass)
                path = ""; entries = try await client.list(path: "")
                status = "已连接，\(entries.count) 项"
            } catch { status = "失败：\(error.localizedDescription)" }
            busy = false
        }
    }
    private func reload() {
        Task { do { entries = try await client.list(path: path) } catch { status = "失败：\(error.localizedDescription)" } }
    }
    private func open(_ e: FTPEntry) {
        let p = path.isEmpty ? e.name : path + "/" + e.name
        if e.isDir { path = p; reload(); return }
        busy = true; busyLabel = "下载中…"; status = "下载 \(e.name)…"
        Task {
            do {
                let dest = FileManager.default.temporaryDirectory.appendingPathComponent(e.name)
                try await client.download(path: p, to: dest)
                busy = false
                onPlay(dest, [PlaylistItem(url: dest, title: e.name)])
            } catch { busy = false; status = "下载失败：\(error.localizedDescription)" }
        }
    }
}

// MARK: - Wi-Fi 传输 (local HTTP upload page)
final class WiFiServer: ObservableObject {
    @Published var running = false
    @Published var received: [String] = []
    private var listener: NWListener?
    func start() {
        guard listener == nil else { return }
        let l = try? NWListener(using: .tcp, on: 8080)
        listener = l
        l?.newConnectionHandler = { [weak self] c in self?.handle(c) }
        l?.stateUpdateHandler = { [weak self] s in
            DispatchQueue.main.async { self?.running = (s == .ready) }
        }
        l?.start(queue: .global())
    }
    func stop() { listener?.cancel(); listener = nil; running = false }
    private func handle(_ c: NWConnection) {
        c.start(queue: .global())
        var data = Data()
        func recv() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] d, _, done, _ in
                guard let self else { return }
                if let d { data += d }
                let head = String(decoding: data.prefix(4096), as: UTF8.self)
                let isPost = head.hasPrefix("POST")
                var need = 0
                if let r = head.range(of: "Content-Length:"),
                   let end = head[r.upperBound...].firstIndex(of: "\r") {
                    need = Int(head[r.upperBound..<end].trimmingCharacters(in: .whitespaces)) ?? 0
                }
                let headEnd = data.range(of: Data("\r\n\r\n".utf8))?.upperBound ?? 0
                if isPost && data.count - headEnd < need && !done { recv(); return }
                if isPost { self.saveUpload(data) }
                let html = "<html><head><meta charset=utf-8><title>源库 Wi-Fi 传输</title></head><body style='font-family:sans-serif;padding:24px'><h2>源库 Wi-Fi 传输</h2><form method=POST enctype=multipart/form-data><input type=file name=file accept='video/*'><button>上传</button></form><p>\(isPost ? "上传完成，回到 App 点刷新。" : "")</p></body></html>"
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n" + html
                c.send(content: Data(resp.utf8), completion: .contentProcessed { _ in c.cancel() })
            }
        }
        recv()
    }
    private func saveUpload(_ data: Data) {
        guard let fnRange = data.range(of: Data("filename=\"".utf8)),
              let fnEnd = data[fnRange.upperBound...].firstIndex(of: 34) else { return }
        let name = String(decoding: data[fnRange.upperBound..<fnEnd], as: UTF8.self)
        guard !name.isEmpty,
              let headEnd = data.range(of: Data("\r\n\r\n".utf8), in: fnEnd..<data.count)?.upperBound else { return }
        var body = data[headEnd...]
        if let b = body.range(of: Data("\r\n--".utf8), options: .backwards) { body = body[..<b.lowerBound] }
        let dir = LocalFilesView.docsDir().appendingPathComponent("WiFiUploads")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent((name as NSString).lastPathComponent)
        LocalFilesView.unhideDoc(dest)
        try? Data(body).write(to: dest)
        DispatchQueue.main.async { self.received.append(dest.lastPathComponent) }
    }
    static func localIP() -> String {
        var addr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addr) == 0, let first = addr else { return "—" }
        defer { freeifaddrs(addr) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let name = String(cString: cur.pointee.ifa_name)
            if name == "en0", cur.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(cur.pointee.ifa_addr, socklen_t(cur.pointee.ifa_addr.pointee.sa_len),
                            &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                return String(cString: host)
            }
            p = cur.pointee.ifa_next
        }
        return "—"
    }
}

struct WiFiTransferView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @StateObject private var server = WiFiServer()
    @State private var files: [URL] = []
    @State private var filesLoaded = false
    // Build 57: uploaded files are app copies, so they get the
    // same delete as 本机档案 (previously this page had no
    // removal at all; the files were only deletable elsewhere).
    @State private var pendingDelete: URL?
    var body: some View {
        List {
            Section {
                if server.running {
                    Text("在同一 Wi-Fi 的电脑/手机浏览器打开：")
                    Text("http://\(WiFiServer.localIP()):8080")
                        .font(.headline.monospaced()).textSelection(.enabled)
                        .accessibilityLabel("上传地址 http://\(WiFiServer.localIP()):8080")
                } else {
                    HStack(spacing: 10) {
                        ProgressView().accessibilityHidden(true)
                        Text("启动中…")
                    }
                    .accessibilityLabel("Wi-Fi 传输启动中")
                }
                Text("选择视频上传，传完在本页或「本机档案」里播放。离开本页自动关闭。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("刷新已上传") { files = LocalFilesView.listDocs() }
                    .frame(minHeight: 44)
            }
            if filesLoaded && files.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("暂无已上传视频", systemImage: "wifi")
                    } description: {
                        Text("用浏览器打开上面的地址上传，传完点「刷新已上传」。")
                    } actions: {
                        Button("刷新已上传") { files = LocalFilesView.listDocs() }
                            .buttonStyle(.borderedProminent)
                            .frame(minHeight: 44)
                    }
                    .listRowBackground(Color.clear)
                }
            }
            if !files.isEmpty {
                Section("已上传 / 本机视频") {
                    ForEach(files, id: \.self) { u in
                        Button {
                            onPlay(u, files.map { PlaylistItem(url: $0, title: $0.lastPathComponent) })
                        } label: {
                            Label {
                                Text(u.lastPathComponent).foregroundStyle(.primary)
                            } icon: {
                                Image(systemName: "play.rectangle.fill").foregroundStyle(.tint)
                            }.lineLimit(2)
                        }
                        .frame(minHeight: 44)
                        .accessibilityLabel("视频，\(u.lastPathComponent)")
                        .accessibilityHint("播放这个视频")
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { pendingDelete = u } label: {
                                Label("删除文件", systemImage: "trash").foregroundStyle(.red)
                            }
                        }
                        .contextMenu {
                            Button(role: .destructive) { pendingDelete = u } label: {
                                Label("删除文件", systemImage: "trash").foregroundStyle(.red)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Wi-Fi 传输").navigationBarTitleDisplayMode(.inline)
        .yuankuPageBackground()
        .onAppear { server.start(); files = LocalFilesView.listDocs(); filesLoaded = true }
        .onDisappear { server.stop() }
        .onChange(of: server.received) { _ in files = LocalFilesView.listDocs() }
        .bottomConfirmationDialog("删除文件？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible) {
            Button("删除文件", role: .destructive) {
                if let u = pendingDelete { deleteUploaded(u) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("删除 App 里保存的副本并移除记录，不影响相册、文件 App 或服务端里的原件。")
        }
    }
    private func deleteUploaded(_ u: URL) {
        if let record = DownloadManager.shared.record(forFile: u) {
            DownloadManager.shared.remove(record, deleteFile: true)
        } else {
            try? FileManager.default.removeItem(at: u)
            LocalFilesView.unhideDoc(u)
        }
        AppLog.write("local", "wifi doc deleted name=\(u.lastPathComponent)")
        files = LocalFilesView.listDocs()
    }
}
