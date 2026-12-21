import SwiftUI
import PhotosUI
import Network
import UniformTypeIdentifiers

// 新增网络储存 (user 2026-12-21): nav-bar + opens this page.
// SMB reuses existing store/form; FTP/local/Wi-Fi/link functional;
// cloud drives need OAuth app registration, shown with说明 for now.
struct AddStorageView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var smbStore = SMBStore.shared
    @ObservedObject private var folderStore = LocalFolderStore.shared
    @State private var cloudNote: String?
    @State private var pickingFolder = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { SMBSettingsView(store: smbStore) } label: {
                        row("SMB", "server.rack", .teal,
                            smbStore.servers.isEmpty ? "未添加" : "\(smbStore.servers.count) 台服务器")
                    }
                    NavigationLink { FTPView(onPlay: play) } label: {
                        row("FTP", "arrow.up.arrow.down.circle.fill", .orange, "浏览并播放")
                    }
                    NavigationLink { LocalFilesView(onPlay: play) } label: {
                        row("本机档案", "iphone", .blue, "相册 / 文件 App / 本机视频")
                    }
                    Button { pickingFolder = true } label: {
                        row("添加本机文件夹", "folder.fill", .yellow,
                            folderStore.folders.isEmpty
                                ? "选整个文件夹，底部出现页签"
                                : "已添加 \(folderStore.folders.count) 个文件夹页签")
                    }
                    .buttonStyle(.plain)
                    NavigationLink { WiFiTransferView(onPlay: play) } label: {
                        row("Wi-Fi 传输", "wifi", .green, "浏览器上传到本机")
                    }
                    NavigationLink { OpenLinkView(onPlay: play) } label: {
                        row("开启连结", "link.circle.fill", .purple, "输入视频网址播放")
                    }
                }
                Section("云端储存") {
                    cloudRow("OneDrive", "cloud.fill", .blue)
                    cloudRow("Google Drive", "triangle.fill", .yellow)
                    cloudRow("Dropbox", "shippingbox.fill", .indigo)
                }
            }
            .navigationTitle("新增网络储存")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder],
                          allowsMultipleSelection: false) { r in
                guard case .success(let urls) = r, let u = urls.first else { return }
                if folderStore.add(url: u) { dismiss() }
            }
            .alert("云端储存", isPresented: Binding(get: { cloudNote != nil }, set: { if !$0 { cloudNote = nil } })) {
                Button("知道了", role: .cancel) { cloudNote = nil }
            } message: { Text(cloudNote ?? "") }
        }
    }
    private func play(_ url: URL, _ list: [PlaylistItem]) { dismiss(); onPlay(url, list) }
    private func row(_ t: String, _ icon: String, _ c: Color, _ sub: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundColor(c).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(t)
                Text(sub).font(.caption).foregroundColor(.secondary)
            }
        }.padding(.vertical, 4)
    }
    private func cloudRow(_ t: String, _ icon: String, _ c: Color) -> some View {
        Button {
            cloudNote = "\(t) 需要先在 \(t) 开发者后台注册 OAuth 应用（Client ID/回调地址）才能登录授权，目前尚未接入。可先用 SMB、FTP、Wi-Fi 传输或开启连结播放。"
        } label: { row(t, icon, c, "尚未接入 · 点看说明") }
        .buttonStyle(.plain)
    }
}

private let videoExts = ["mp4","mov","m4v","mkv","wmv","avi","flv","ts","webm","mpg","mpeg","rmvb","3gp"]

// MARK: - 开启连结
struct OpenLinkView: View {
    var onPlay: (URL, [PlaylistItem]) -> Void
    @State private var link = ""
    var body: some View {
        Form {
            Section("视频网址") {
                TextField("https://…/video.mp4", text: $link)
                    .autocapitalization(.none).disableAutocorrection(true).keyboardType(.URL)
                Button("播放") {
                    var t = link.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.lowercased().hasPrefix("http") { t = "https://" + t }
                    guard let u = URL(string: t) else { return }
                    onPlay(u, [PlaylistItem(url: u, title: u.lastPathComponent)])
                }.disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Section { Text("支持直链视频（MP4/MOV/MKV/WMV 等），播放与 AI 字幕走现有播放器。").font(.footnote).foregroundColor(.secondary) }
        }.navigationTitle("开启连结").navigationBarTitleDisplayMode(.inline)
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
    @ObservedObject private var folderStore = LocalFolderStore.shared
    var body: some View {
        List {
            Button { pickingPhotos = true } label: {
                Label(importingPhotos ? "正在从相册导入…" : "从相册添加视频",
                      systemImage: "photo.on.rectangle.angled")
            }
            .disabled(importingPhotos)
            Button { importing = true } label: { Label("从文件 App 选择视频", systemImage: "folder.badge.plus") }
            Button { pickingFolder = true } label: {
                Label("添加本机文件夹（底部页签）", systemImage: "folder.fill")
            }
            if !status.isEmpty {
                Text(status).font(.footnote).foregroundColor(.secondary)
            }
            if !folderStore.folders.isEmpty {
                Section("本机文件夹页签") {
                    ForEach(folderStore.folders) { folder in
                        HStack {
                            Label(folder.name, systemImage: "folder.fill").lineLimit(1)
                            Spacer()
                            Button(role: .destructive) { folderStore.remove(folder) } label: {
                                Image(systemName: "trash")
                            }
                        }
                    }
                }
            }
            if !docs.isEmpty {
                Section("本机已存视频") {
                    ForEach(docs, id: \.self) { u in
                        Button { play(u) } label: {
                            Label(u.lastPathComponent, systemImage: "play.rectangle.fill").lineLimit(2)
                        }
                    }
                }
            }
        }
        .navigationTitle("本机档案").navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie, .data],
                      allowsMultipleSelection: false) { r in
            guard case .success(let urls) = r, let u = urls.first else { return }
            let scoped = u.startAccessingSecurityScopedResource()
            let dest = Self.docsDir().appendingPathComponent(u.lastPathComponent)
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
                var imported: [URL] = []
                for item in items {
                    if let movie = try? await item.loadTransferable(type: ImportedMovie.self) {
                        imported.append(movie.url)
                    }
                }
                await MainActor.run {
                    importingPhotos = false
                    photoItems = []
                    docs = Self.listDocs()
                    status = imported.isEmpty ? "相册导入失败" : "已从相册导入 \(imported.count) 个视频"
                    AppLog.write("local", "photos import done count=\(imported.count)")
                    if let first = imported.first { play(first) }
                }
            }
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { r in
            guard case .success(let urls) = r, let u = urls.first else { return }
            status = folderStore.add(url: u)
                ? "已添加文件夹页签：\(u.lastPathComponent)" : "添加文件夹失败"
        }
        .onAppear { docs = Self.listDocs() }
    }
    private func play(_ u: URL) {
        let list = (docs.isEmpty ? [u] : docs).map { PlaylistItem(url: $0, title: $0.lastPathComponent) }
        onPlay(u, list)
    }
    static func docsDir() -> URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d
    }
    static func listDocs() -> [URL] {
        let fm = FileManager.default
        var out: [URL] = []
        for dir in [docsDir(), docsDir().appendingPathComponent("WiFiUploads")] {
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            out += items.filter { videoExts.contains($0.pathExtension.lowercased()) }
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
            if FileManager.default.fileExists(atPath: dest.path) {
                let stamp = Int(Date().timeIntervalSince1970)
                dest = dir.appendingPathComponent(
                    "\(dest.deletingPathExtension().lastPathComponent)-\(stamp).\(dest.pathExtension)")
            }
            try FileManager.default.copyItem(at: received.file, to: dest)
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
    private let client = FTPClient()
    var body: some View {
        List {
            Section("FTP 服务器") {
                TextField("主机地址", text: $host).autocapitalization(.none).disableAutocorrection(true)
                TextField("端口", text: $port).keyboardType(.numberPad)
                TextField("用户名（留空匿名）", text: $user).autocapitalization(.none).disableAutocorrection(true)
                SecureField("密码", text: $pass)
                Button(busy ? "连接中…" : "连接") { connect() }.disabled(host.isEmpty || busy)
                if !status.isEmpty { Text(status).font(.footnote).foregroundColor(.secondary) }
            }
            if !entries.isEmpty || !path.isEmpty {
                Section(path.isEmpty ? "/" : path) {
                    if !path.isEmpty {
                        Button { path = (path as NSString).deletingLastPathComponent; reload() } label: {
                            Label("上一级", systemImage: "arrow.up.left")
                        }
                    }
                    ForEach(entries) { e in
                        Button { open(e) } label: {
                            Label(e.name, systemImage: e.isDir ? "folder.fill" : "play.rectangle.fill").lineLimit(2)
                        }
                    }
                }
            }
        }.navigationTitle("FTP").navigationBarTitleDisplayMode(.inline)
    }
    private func connect() {
        busy = true; status = ""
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
        busy = true; status = "下载 \(e.name)…"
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
    var body: some View {
        List {
            Section {
                Text(server.running ? "在同一 Wi-Fi 的电脑/手机浏览器打开：" : "启动中…")
                if server.running {
                    Text("http://\(WiFiServer.localIP()):8080").font(.headline).textSelection(.enabled)
                }
                Text("选择视频上传，传完在本页或「本机档案」里播放。离开本页自动关闭。")
                    .font(.footnote).foregroundColor(.secondary)
                Button("刷新已上传") { files = LocalFilesView.listDocs() }
            }
            if !files.isEmpty {
                Section("已上传 / 本机视频") {
                    ForEach(files, id: \.self) { u in
                        Button {
                            onPlay(u, files.map { PlaylistItem(url: $0, title: $0.lastPathComponent) })
                        } label: { Label(u.lastPathComponent, systemImage: "play.rectangle.fill").lineLimit(2) }
                    }
                }
            }
        }
        .navigationTitle("Wi-Fi 传输").navigationBarTitleDisplayMode(.inline)
        .onAppear { server.start(); files = LocalFilesView.listDocs() }
        .onDisappear { server.stop() }
        .onChange(of: server.received) { _ in files = LocalFilesView.listDocs() }
    }
}
