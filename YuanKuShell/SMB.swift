import SwiftUI
import Foundation
import Darwin
import Security
import AVFoundation
import UniformTypeIdentifiers
import AMSMB2
import CryptoKit
import UIKit

// MARK: - SMB server configs (passwords in Keychain only)

struct SMBServerConfig: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String = "SMB"
    var address: String = ""
    var username: String = ""
    var port: Int = 445
    var share: String = ""
    var path: String = ""
    var domain: String = ""
    var createdAt: Date = Date()

    var displayName: String { name.trimmingCharacters(in: .whitespaces).isEmpty ? "SMB" : name }
    var subtitle: String {
        var parts = [address]
        if !share.isEmpty { parts.append(share) }
        if !path.isEmpty { parts.append(path) }
        return parts.filter { !$0.isEmpty }.joined(separator: " / ")
    }
}

enum SMBKeychain {
    private static let service = "com.scott.yuanku.smb"
    static func password(for id: UUID) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func setPassword(_ password: String, for id: UUID) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString
        ]
        SecItemDelete(base as CFDictionary)
        guard !password.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
    static func delete(for id: UUID) { setPassword("", for: id) }
}

@MainActor
final class SMBStore: ObservableObject {
    static let shared = SMBStore()
    @Published private(set) var servers: [SMBServerConfig] = []
    private let key = "smbServers.v1"

    init() { load() }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([SMBServerConfig].self, from: data) else {
            servers = []
            return
        }
        servers = decoded
    }
    private func persist() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    func save(_ config: SMBServerConfig, password: String) {
        if let i = servers.firstIndex(where: { $0.id == config.id }) {
            servers[i] = config
        } else {
            servers.append(config)
        }
        SMBKeychain.setPassword(password, for: config.id)
        persist()
    }
    func delete(_ config: SMBServerConfig) {
        servers.removeAll { $0.id == config.id }
        SMBKeychain.delete(for: config.id)
        persist()
    }
    func config(id: UUID) -> SMBServerConfig? { servers.first { $0.id == id } }

    /// Thread-safe lookup for the resource loader / thumbnail generator,
    /// which run off the main actor. Reads the same persisted configs.
    nonisolated static func configFromDefaults(id: UUID) -> SMBServerConfig? {
        guard let data = UserDefaults.standard.data(forKey: "smbServers.v1"),
              let decoded = try? JSONDecoder().decode([SMBServerConfig].self, from: data)
        else { return nil }
        return decoded.first { $0.id == id }
    }
}

// MARK: - SMB client (AMSMB2, SMB2/3)

struct SMBEntry: Identifiable, Equatable {
    var name: String
    var isDirectory: Bool
    var size: Int64
    var modified: Date?
    var id: String { name }
    var isVideo: Bool {
        ["mp4", "mov", "m4v", "mkv", "avi", "wmv", "ts", "m2ts", "webm", "mpg", "mpeg", "flv", "rmvb"]
            .contains((name as NSString).pathExtension.lowercased())
    }
}

enum SMBClient {
    /// v8.1: every SMB network call runs detached (never on the
    /// main actor) with a hard timeout, so a hung server/share
    /// cannot freeze the whole app (user: SMB 卡死, Settings
    /// could not even share the log).
    static func withTimeout<T>(_ seconds: Double, _ op: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(priority: .userInitiated) { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw NSError(domain: "SMB", code: 408,
                              userInfo: [NSLocalizedDescriptionKey: "SMB 连接超时，请检查服务器和 Wi-Fi"])
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw NSError(domain: "SMB", code: 408,
                              userInfo: [NSLocalizedDescriptionKey: "SMB 连接超时"])
            }
            return result
        }
    }

    static func manager(config: SMBServerConfig, password: String) throws -> SMB2Manager {
        var host = config.address.trimmingCharacters(in: .whitespaces)
        if host.lowercased().hasPrefix("smb://") { host = String(host.dropFirst(6)) }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        var comps = URLComponents()
        comps.scheme = "smb"
        comps.host = host
        if config.port != 445, config.port > 0 { comps.port = config.port }
        guard !host.isEmpty, let url = comps.url else {
            throw NSError(domain: "SMB", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "地址无效，请填写服务器 IP 或主机名"])
        }
        let user = config.username.trimmingCharacters(in: .whitespaces)
        let credential = URLCredential(user: user.isEmpty ? "guest" : user,
                                       password: password, persistence: .forSession)
        let domain = config.domain.trimmingCharacters(in: .whitespaces)
        guard let manager = domain.isEmpty
                ? SMB2Manager(url: url, credential: credential)
                : SMB2Manager(url: url, domain: domain, credential: credential) else {
            throw NSError(domain: "SMB", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "地址无效，请检查服务器地址"])
        }
        return manager
    }

    static func friendlyError(_ error: Error) -> String {
        if let posix = error as? POSIXError {
            switch posix.code.rawValue {
            case EPERM, EACCES:
                return "登录失败或无权限：请检查用户名、密码和共享权限（\(posix.localizedDescription)）"
            case ENOENT:
                return "共享或路径不存在：请检查共享名称和路径（\(posix.localizedDescription)）"
            case ETIMEDOUT, EHOSTUNREACH, ENETUNREACH, ECONNREFUSED:
                return "连接不上服务器：请确认设备已开机、与手机同一 Wi-Fi、地址和端口正确（\(posix.localizedDescription)）"
            default:
                return posix.localizedDescription
            }
        }
        return error.localizedDescription
    }

    static func listShares(config: SMBServerConfig, password: String) async throws -> [String] {
        let t0 = Date()
        AppLog.write("smb", "listShares start host=\(config.address) port=\(config.port)")
        do {
            let shares = try await withTimeout(20) {
                let manager = try manager(config: config, password: password)
                return try await manager.listShares(enumerateHidden: false)
            }
            AppLog.write("smb", "listShares done count=\(shares.count) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            return shares.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        } catch {
            AppLog.write("smb", "listShares failed ms=\(Int(Date().timeIntervalSince(t0) * 1000)) error=\(friendlyError(error))")
            throw error
        }
    }

    static func listDirectory(config: SMBServerConfig, password: String,
                              share: String, path: String) async throws -> [SMBEntry] {
        let t0 = Date()
        AppLog.write("smb", "list start host=\(config.address) share=\(share) path=\(path)")
        let entries: [[URLResourceKey: Any]]
        do {
            entries = try await withTimeout(25) {
                let mgr = try manager(config: config, password: password)
                try await mgr.connectShare(name: share)
                let found = try await mgr.contentsOfDirectory(atPath: normalized(path), recursive: false)
                try? await mgr.disconnectShare()
                return found
            }
        } catch {
            AppLog.write("smb", "list failed share=\(share) path=\(path) ms=\(Int(Date().timeIntervalSince(t0) * 1000)) error=\(friendlyError(error))")
            throw error
        }
        AppLog.write("smb", "list done share=\(share) path=\(path) count=\(entries.count) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
        return entries.compactMap { entry in
            guard let name = entry[.nameKey] as? String, name != ".", name != ".." else { return nil }
            let isDir = (entry[.isDirectoryKey] as? Bool)
                ?? ((entry[.isDirectoryKey] as? NSNumber)?.boolValue ?? false)
            let size = (entry[.fileSizeKey] as? NSNumber)?.int64Value ?? 0
            let modified = entry[.contentModificationDateKey] as? Date
            return SMBEntry(name: name, isDirectory: isDir, size: size, modified: modified)
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Rename/move within the share (build 29 supplement).
    static func rename(config: SMBServerConfig, password: String,
                       share: String, fromPath: String, toPath: String) async throws {
        try await withTimeout(25) {
            let mgr = try manager(config: config, password: password)
            try await mgr.connectShare(name: share)
            try await mgr.moveItem(atPath: normalized(fromPath),
                                   toPath: normalized(toPath))
            try? await mgr.disconnectShare()
        }
        AppLog.write("smb", "rename share=\(share) from=\(fromPath) to=\(toPath)")
    }

    /// Delete a file or folder (build 29 supplement; UI confirms
    /// before calling — deletion is permanent on the server).
    static func delete(config: SMBServerConfig, password: String,
                       share: String, path: String) async throws {
        try await withTimeout(25) {
            let mgr = try manager(config: config, password: password)
            try await mgr.connectShare(name: share)
            try await mgr.removeItem(atPath: normalized(path))
            try? await mgr.disconnectShare()
        }
        AppLog.write("smb", "delete share=\(share) path=\(path)")
    }

    static func test(config: SMBServerConfig, password: String) async throws -> String {
        if config.share.trimmingCharacters(in: .whitespaces).isEmpty {
            let shares = try await listShares(config: config, password: password)
            return "连接成功，发现 \(shares.count) 个共享"
        }
        let entries = try await listDirectory(config: config, password: password,
                                              share: config.share, path: config.path)
        return "连接成功，\(config.share) 里有 \(entries.count) 项"
    }

    static func normalized(_ path: String) -> String {
        var p = path.replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespaces)
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p.isEmpty ? "/" : "/" + p
    }

    static func join(_ base: String, _ name: String) -> String {
        let b = base.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return b.isEmpty ? name : b + "/" + name
    }

    /// Region for default AI subtitles, from share/path/name hints.
    static func region(config: SMBServerConfig, share: String, path: String, name: String) -> String? {
        let text = "\(config.displayName) \(share) \(path) \(name)".lowercased()
        if text.contains("亚洲") || text.contains("日语") || text.contains("日本")
            || text.contains("japan") || text.contains("fc2") || text.contains("danji")
            || name.range(of: "[\\u{3040}-\\u{30ff}]", options: .regularExpression) != nil {
            return "asia"
        }
        if text.contains("欧美") || text.contains("english") || text.contains("west") {
            return "west"
        }
        return nil
    }
}

// MARK: - Streaming playback (AVAssetResourceLoader over SMB range reads)

final class SMBResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let config: SMBServerConfig
    private let password: String
    private let share: String
    private let path: String
    private let size: Int64
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private let lock = NSLock()
    // v8.1: ONE manager per loader, reads serialized. Creating a
    // fresh manager + connectShare for every AVPlayer range
    // request (plus thumbnail reads) saturated the server and
    // SMB videos never started.
    private var sharedManager: SMB2Manager?
    private var connected = false
    private var readChain: Task<Void, Never>?
    private var loggedFirstRequest = false
    private var totalBytes: Int64 = 0

    init(config: SMBServerConfig, password: String, share: String, path: String, size: Int64) {
        self.config = config
        self.password = password
        self.share = share
        self.path = path
        self.size = size
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            let ext = (path as NSString).pathExtension
            info.contentType = UTType(filenameExtension: ext)?.identifier ?? UTType.movie.identifier
            info.contentLength = size
            info.isByteRangeAccessSupported = true
        }
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let start = dataRequest.requestedOffset
        let length: Int64
        if dataRequest.requestsAllDataToEndOfResource {
            length = max(size - start, 0)
        } else {
            length = Int64(dataRequest.requestedLength)
        }
        guard start >= 0, length > 0, size == 0 || start < size else {
            loadingRequest.finishLoading()
            return true
        }
        let end = size > 0 ? min(start + length, size) : start + length
        let id = ObjectIdentifier(loadingRequest)
        lock.lock()
        if !loggedFirstRequest {
            loggedFirstRequest = true
            AppLog.write("player", "smb load start share=\(share) size=\(size) ext=\((path as NSString).pathExtension)")
        }
        let previous = readChain
        let task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                if sharedManager == nil {
                    sharedManager = try SMBClient.manager(config: config, password: password)
                }
                guard let manager = sharedManager else { throw NSError(domain: "SMB", code: 2) }
                if !connected {
                    try await SMBClient.withTimeout(20) { try await manager.connectShare(name: self.share) }
                    connected = true
                    AppLog.write("player", "smb connected share=\(share)")
                }
                var offset = max(start, dataRequest.currentOffset)
                let chunkSize: Int64 = 512 * 1024
                while offset < end, !Task.isCancelled {
                    let chunkEnd = min(offset + chunkSize, end)
                    let chunk = try await SMBClient.withTimeout(30) {
                        try await manager.contents(atPath: SMBClient.normalized(self.path), range: offset..<chunkEnd)
                    }
                    if chunk.isEmpty { break }
                    dataRequest.respond(with: chunk)
                    offset += Int64(chunk.count)
                    totalBytes += Int64(chunk.count)
                }
                if !Task.isCancelled { loadingRequest.finishLoading() }
            } catch {
                connected = false
                sharedManager = nil
                AppLog.write("player", "smb load failed share=\(share) offset=\(start) error=\(SMBClient.friendlyError(error))")
                if !Task.isCancelled { loadingRequest.finishLoading(with: error) }
            }
            lock.lock(); tasks.removeValue(forKey: id); lock.unlock()
        }
        readChain = task
        lock.unlock()
        lock.lock(); tasks[id] = task; lock.unlock()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let id = ObjectIdentifier(loadingRequest)
        lock.lock(); let task = tasks.removeValue(forKey: id); lock.unlock()
        task?.cancel()
    }
    func cancelAll() {
        lock.lock(); let all = Array(tasks.values); tasks.removeAll(); lock.unlock()
        all.forEach { $0.cancel() }
    }
}

/// Everything needed to open one SMB file directly: VLC gets
/// `vlcURL` (real smb://, percent-encoded, credentials in
/// memory only), FFmpeg gets the descriptor itself and reads
/// by range over AMSMB2 (its build has no network stack, and
/// re-parsing credentials out of a URL was fragile).
struct SMBMediaDescriptor {
    let config: SMBServerConfig
    let password: String
    let share: String
    let path: String
    let size: Int64
    var vlcURL: URL? {
        var host = config.address.trimmingCharacters(in: .whitespaces)
        if host.lowercased().hasPrefix("smb://") { host = String(host.dropFirst(6)) }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        var port = config.port
        // Address typed as host:port: split it out, a colon in
        // URLComponents.host makes the whole URL nil.
        if !host.hasPrefix("["), let colon = host.lastIndex(of: ":"),
           let p = Int(host[host.index(after: colon)...]) {
            if port == 445 { port = p }
            host = String(host[..<colon])
        }
        guard !host.isEmpty else { return nil }
        // Manual percent-encoding: URLComponents with a space /
        // backslash in path or user silently produced nil, so
        // VLC received the yuanku-smb:// placeholder and errored
        // instantly (build 16 log 2026-12-22).
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-._~"))
        func enc(_ s: String) -> String {
            s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
        }
        let user = config.username.trimmingCharacters(in: .whitespaces)
        let domain = config.domain.trimmingCharacters(in: .whitespaces)
        let login = user.isEmpty ? "guest"
            : (domain.isEmpty ? user : domain + "\\" + user)
        var auth = enc(login)
        if !password.isEmpty { auth += ":" + enc(password) }
        let portPart = (port > 0 && port != 445) ? ":\(port)" : ""
        let pathPart = ([share] + path.split(separator: "/").map(String.init))
            .map(enc).joined(separator: "/")
        return URL(string: "smb://\(auth)@\(host)\(portPart)/\(pathPart)")
    }
}

enum SMBStreaming {
    private static var loaders: [URL: SMBResourceLoader] = [:]
    private static let lock = NSLock()

    /// Build a player item that streams the SMB file by byte range, so
    /// seeking works without downloading the whole file. Only the ranges
    /// AVPlayer asks for are read; nothing is cached to disk here.
    static func makeAsset(for rawItem: PlaylistItem) -> AVURLAsset? {
        let item = repaired(rawItem)
        guard let serverID = item.smbServerID,
              let share = item.smbShare, let path = item.smbPath,
              let config = SMBStore.configFromDefaults(id: serverID) else { return nil }
        let loader = SMBResourceLoader(config: config,
                                       password: SMBKeychain.password(for: serverID),
                                       share: share, path: path, size: item.smbSize)
        let asset = AVURLAsset(url: item.url)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "yuanku.smb.loader"))
        lock.lock()
        loaders[item.url] = loader
        if loaders.count > 6, let oldest = loaders.keys.first(where: { $0 != item.url }) {
            loaders.removeValue(forKey: oldest)
        }
        lock.unlock()
        return asset
    }

    /// Rebuild SMB fields from the yuanku-smb:// placeholder
    /// when the playlist item lost them (cover presented before
    /// the playlist state landed: VLC got the placeholder and
    /// errored instantly, user 2026-12-22). Host = server UUID,
    /// path = /share/relative/path.
    static func repaired(_ item: PlaylistItem) -> PlaylistItem {
        guard item.smbServerID == nil,
              item.url.scheme == "yuanku-smb",
              let host = item.url.host,
              let serverID = UUID(uuidString: host) else { return item }
        let parts = item.url.path.split(separator: "/").map {
            String($0).removingPercentEncoding ?? String($0)
        }
        guard let share = parts.first, parts.count > 1 else { return item }
        var fixed = item
        fixed.smbServerID = serverID
        fixed.smbShare = share
        fixed.smbPath = parts.dropFirst().joined(separator: "/")
        AppLog.write("player", "smb item repaired from placeholder share=\(share) name=\(item.title)")
        return fixed
    }

    static func descriptor(for rawItem: PlaylistItem) -> SMBMediaDescriptor? {
        let item = repaired(rawItem)
        guard let serverID = item.smbServerID,
              let share = item.smbShare, let path = item.smbPath,
              let config = SMBStore.configFromDefaults(id: serverID) else {
            if item.smbServerID != nil {
                AppLog.write("player", "smb descriptor failed: config/share/path missing name=\(item.title)")
            }
            return nil
        }
        return SMBMediaDescriptor(
            config: config, password: SMBKeychain.password(for: serverID),
            share: share, path: path, size: item.smbSize)
    }

    /// Real smb:// URL for the VLC engine: libVLC's smb2 access
    /// module opens it directly, credentials from Keychain
    /// embedded percent-encoded (memory only, never logged).
    static func vlcURL(for item: PlaylistItem) -> URL? {
        guard let d = descriptor(for: item) else { return nil }
        let url = d.vlcURL
        AppLog.write("player", "smb vlc url scheme=\(url?.scheme ?? "nil") host=\(url?.host ?? "-") share=\(d.share) name=\(item.title)")
        return url
    }

    /// Drop thumbnail/preview range loaders so they cannot
    /// compete with VLC + FFmpeg for the SMB session on play.
    static func cancelLoaders() {
        lock.lock(); let all = Array(loaders.values); loaders.removeAll(); lock.unlock()
        all.forEach { $0.cancelAll() }
    }

    static func makeItem(for item: PlaylistItem) -> AVPlayerItem? {
        guard let asset = makeAsset(for: item) else { return nil }
        let playerItem = AVPlayerItem(asset: asset)
        // Same automatic deep buffer as HTTP playback; SMB is
        // LAN-only, so always the deep 60s Wi-Fi size.
        playerItem.preferredForwardBufferDuration = 60
        playerItem.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        return playerItem
    }
}


// MARK: - SMB video thumbnails (bounded memory + disk cache)

enum SMBThumbnails {
    private static let memory = NSCache<NSString, UIImage>()
    private static var inFlight: [String: Task<UIImage?, Never>] = [:]
    private static let lock = NSLock()
    // v8.1: async gate. The old DispatchSemaphore.wait() ran in
    // a Task inheriting the main actor, so the second thumbnail
    // blocked the main thread forever = whole app frozen.
    private actor Gate {
        private var busy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func acquire() async {
            if !busy { busy = true; return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            if waiters.isEmpty { busy = false }
            else { waiters.removeFirst().resume() }
        }
    }
    private static let gate = Gate()
    /// dd-style image cache cap, user-set in Settings.
    private static var diskLimit: Int64 {
        let mb = UserDefaults.standard
            .object(forKey: "imageCacheSizeMB") as? Int ?? 200
        return Int64(mb) * 1024 * 1024
    }
    /// 预缓存图片 (Settings 缓存管理, default on): thumbnails
    /// are generated ahead and kept on disk. Off = on-demand
    /// only, memory cache, nothing written to disk (already
    /// cached images are left alone until cleared).
    static var preCacheImages: Bool {
        UserDefaults.standard.object(forKey: "preCacheImagesEnabled") as? Bool ?? true
    }

    /// Total bytes of cached thumbnail images (Settings cache
    /// management, ddPlayer-style image cache row).
    static func usageBytes() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskDir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(Int64(0)) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }


    private static var diskDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("SMBThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func key(config: SMBServerConfig, share: String, path: String,
                    size: Int64, modified: Date?) -> String {
        let raw = "\(config.id.uuidString)|\(share)|\(path)|\(size)|\(modified?.timeIntervalSince1970 ?? 0)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func image(config: SMBServerConfig, share: String, path: String,
                      entry: SMBEntry) async -> UIImage? {
        let k = key(config: config, share: share, path: path, size: entry.size, modified: entry.modified)
        if let hit = memory.object(forKey: k as NSString) { return hit }
        let file = diskDir.appendingPathComponent(k + ".jpg")
        let diskImage: UIImage? = preCacheImages ? await Task.detached(priority: .utility) { () -> UIImage? in
            guard let data = try? Data(contentsOf: file) else { return nil }
            return UIImage(data: data)
        }.value : nil
        if let img = diskImage {
            memory.setObject(img, forKey: k as NSString)
            return img
        }
        if Task.isCancelled { return nil }
        lock.lock()
        if let existing = inFlight[k] {
            lock.unlock()
            return await existing.value
        }
        let task = Task.detached(priority: .utility) { () -> UIImage? in
            // Throttle (user 2026-12-21 SMB page lag): one at a
            // time, small delay so fast scrolling does not queue a
            // burst of SMB range reads competing with browsing.
            try? await Task.sleep(nanoseconds: 180_000_000)
            if Task.isCancelled {
                lock.lock(); inFlight.removeValue(forKey: k); lock.unlock()
                return nil
            }
            await gate.acquire()
            if Task.isCancelled {
                await gate.release()
                lock.lock(); inFlight.removeValue(forKey: k); lock.unlock()
                return nil
            }
            let t0 = Date()
            let img = await withTaskGroup(of: UIImage?.self) { group in
                group.addTask { await generate(config: config, share: share, path: path, entry: entry) }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            await gate.release()
            AppLog.write("smb", "thumbnail \(img == nil ? "failed" : "done") name=\(entry.name) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            if preCacheImages, let img, let data = img.jpegData(compressionQuality: 0.72) {
                try? data.write(to: file, options: .atomic)
                pruneDisk()
                memory.setObject(img, forKey: k as NSString)
            }
            lock.lock(); inFlight.removeValue(forKey: k); lock.unlock()
            return img
        }
        inFlight[k] = task
        lock.unlock()
        return await task.value
    }

    private static func generate(config: SMBServerConfig, share: String,
                                 path: String, entry: SMBEntry) async -> UIImage? {
        var comps = URLComponents()
        comps.scheme = "yuanku-smb"
        comps.host = config.id.uuidString
        comps.path = "/" + share + "/" + path
        guard let url = comps.url else { return nil }
        let item = PlaylistItem(url: url, title: entry.name,
                                smbServerID: config.id, smbShare: share,
                                smbPath: path, smbSize: entry.size)
        guard let asset = SMBStreaming.makeAsset(for: item) else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 256, height: 144)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 5, preferredTimescale: 600)
        var seconds = 5.0
        if let duration = try? await asset.load(.duration) {
            let total = CMTimeGetSeconds(duration)
            if total.isFinite, total > 0 {
                seconds = min(max(total * 0.1, 1), max(total - 1, 0.5))
            }
        }
        for t in [seconds, 5.0, 1.0, 0.5] {
            if Task.isCancelled { return nil }
            let time = CMTime(seconds: t, preferredTimescale: 600)
            // Playback starting cancels thumbnail tasks; make
            // the generator itself stop so its SMB range reads
            // release the session immediately, not at timeout.
            let cg = await withTaskCancellationHandler {
                try? await generator.image(at: time).image
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
            if let cg { return UIImage(cgImage: cg) }
        }
        return nil
    }

    private static func pruneDisk() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: diskDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
        else { return }
        var rows: [(URL, Int64, Date)] = files.compactMap { url in
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url, Int64(v?.fileSize ?? 0), v?.contentModificationDate ?? .distantPast)
        }
        var total = rows.reduce(Int64(0)) { $0 + $1.1 }
        rows.sort { $0.2 < $1.2 }
        for row in rows where total > diskLimit {
            try? fm.removeItem(at: row.0)
            total -= row.1
        }
    }

    static func cancel(config: SMBServerConfig, share: String, path: String, entry: SMBEntry) {
        let k = key(config: config, share: share, path: path, size: entry.size, modified: entry.modified)
        lock.lock()
        let task = inFlight.removeValue(forKey: k)
        lock.unlock()
        task?.cancel()
    }

    /// Stop every queued thumbnail read (e.g. playback starting)
    /// so SMB bandwidth/connections go to the player.
    static func cancelAll() {
        lock.lock()
        let tasks = Array(inFlight.values)
        inFlight.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    static func clearAll() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: diskDir)
    }
}

struct SMBThumbnailView: View {
    var config: SMBServerConfig
    var share: String
    var path: String
    var entry: SMBEntry
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(.tertiarySystemGroupedBackground))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "play.rectangle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 96, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
        .task(id: path) {
            image = await SMBThumbnails.image(config: config, share: share, path: path, entry: entry)
        }
        .onDisappear {
            if image == nil {
                SMBThumbnails.cancel(config: config, share: share, path: path, entry: entry)
            }
        }
    }
}

// MARK: - SMB tab (server cards)

struct SMBTabView: View {
    @ObservedObject var store: SMBStore
    var onPlay: (URL, [PlaylistItem]) -> Void = { _, _ in }
    @State private var sortByName = true
    @State private var editing: SMBServerConfig?
    @State private var adding = false
    @State private var testStatus: [UUID: String] = [:]
    @State private var pendingDelete: SMBServerConfig?

    private var sorted: [SMBServerConfig] {
        sortByName
            ? store.servers.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            : store.servers.sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if sorted.isEmpty {
                        ContentUnavailableView {
                            Label("还没有 SMB 服务器", systemImage: "server.rack")
                        } description: {
                            Text("添加局域网里的 SMB 服务器后，就能在这里浏览共享文件夹并播放视频。密码只保存在本机钥匙串。")
                        } actions: {
                            Button("添加 SMB 服务器") { adding = true }
                                .buttonStyle(.borderedProminent)
                                .frame(minHeight: 44)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                    } else {
                        HStack {
                            Text("储存位置").font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                            Menu {
                                Button { sortByName = true } label: {
                                    if sortByName {
                                        Label("按名称", systemImage: "checkmark")
                                    } else {
                                        Text("按名称")
                                    }
                                }
                                Button { sortByName = false } label: {
                                    if !sortByName {
                                        Label("按添加时间", systemImage: "checkmark")
                                    } else {
                                        Text("按添加时间")
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text("排序").font(.subheadline)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption)
                                        .accessibilityHidden(true)
                                }
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel("排序")
                            .accessibilityValue(sortByName ? "按名称" : "按添加时间")
                        }
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                            GridItem(.flexible(), spacing: 14)], spacing: 14) {
                            ForEach(sorted) { server in
                                NavigationLink {
                                    SMBBrowseView(config: server,
                                                  share: server.share.isEmpty ? nil : server.share,
                                                  path: server.path)
                                } label: {
                                    SMBServerCard(server: server, status: testStatus[server.id])
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(cardAccessibilityLabel(server))
                                .accessibilityHint("打开这个服务器")
                                .accessibilityActions {
                                    Button("编辑") { editing = server }
                                    Button("连接测试") { test(server) }
                                    Button("删除", role: .destructive) { pendingDelete = server }
                                }
                                .contextMenu {
                                    Button { editing = server } label: {
                                        Label("编辑", systemImage: "pencil")
                                    }
                                    Button { test(server) } label: {
                                        Label("连接测试", systemImage: "bolt.horizontal.circle")
                                    }
                                    Button(role: .destructive) { pendingDelete = server } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        Text("长按卡片可编辑、连接测试或删除。密码只保存在本机钥匙串。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("SMB")
            .navigationBarTitleDisplayMode(.large)
            .sensoryFeedback(.selection, trigger: sortByName)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { adding = true } label: {
                        Image(systemName: "plus.circle.fill").font(.title2)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("新增网络储存")
                }
            }
        }
        .sheet(isPresented: $adding) {
            AddStorageView(onPlay: onPlay)
        }
        .sheet(item: $editing) { server in
            SMBEditView(config: server, isNew: false) { store.load() }
        }
        .bottomConfirmationDialog("删除这个 SMB 服务器？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let pendingDelete { store.delete(pendingDelete) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("只删除 App 里的连接配置和钥匙串密码，不删除服务器上的文件。")
        }
    }

    private func cardAccessibilityLabel(_ server: SMBServerConfig) -> String {
        var parts = ["SMB 服务器", server.displayName, server.subtitle]
        if let status = testStatus[server.id], !status.isEmpty { parts.append(status) }
        return parts.joined(separator: "，")
    }

    private func test(_ server: SMBServerConfig) {
        testStatus[server.id] = "测试中…"
        Task {
            do {
                let result = try await SMBClient.test(
                    config: server, password: SMBKeychain.password(for: server.id))
                await MainActor.run { testStatus[server.id] = result }
            } catch {
                await MainActor.run { testStatus[server.id] = SMBClient.friendlyError(error) }
            }
        }
    }
}

struct SMBServerCard: View {
    var server: SMBServerConfig
    var status: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "server.rack")
                .font(.title)
                .foregroundStyle(.teal)
                .accessibilityHidden(true)
            Spacer(minLength: 24)
            Text(server.displayName).font(.headline).foregroundStyle(.primary)
                .lineLimit(1)
            Text(server.subtitle).font(.caption).foregroundStyle(.secondary)
                .lineLimit(2)
            if let status, !status.isEmpty {
                HStack(spacing: 4) {
                    if status == "测试中…" {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    }
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 132, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20))
        .contentShape(Rectangle())
    }
}

// MARK: - Browse shares / folders, play videos

enum SMBFolderSort: String, CaseIterable {
    case name, date, size, type
    var label: String {
        switch self {
        case .name: return "名称"
        case .date: return "日期"
        case .size: return "大小"
        case .type: return "类型"
        }
    }
}

struct SMBBrowseView: View {
    var config: SMBServerConfig
    var share: String?
    var path: String

    @State private var shares: [String] = []
    @State private var entries: [SMBEntry] = []
    @State private var loading = true
    @State private var errorText = ""
    @State private var playlist: [PlaylistItem] = []
    @State private var playItem: PlaylistItem?
    @State private var searchText = ""
    @State private var renameEntry: SMBEntry?
    @State private var renameText = ""
    @State private var deleteEntry: SMBEntry?
    @State private var opError = ""
    // Build 43 batch subtitle generation: multi-select mode
    // over this folder's videos. Selection is by entry name
    // (unique within a folder); generatedNames marks videos
    // that already have a local track (badge + 全选跳过).
    @State private var selecting = false
    @State private var selectedNames: Set<String> = []
    @State private var generatedNames: Set<String> = []
    @State private var highGeneratedNames: Set<String> = []
    @State private var batchQueuedCount: Int?
    // Build 45 batch delete over the same multi-select.
    @State private var confirmBatchDelete = false
    @State private var batchDeleting = false
    @State private var batchDeleteReport = ""
    @AppStorage("smbFolderSort") private var sortRaw = SMBFolderSort.name.rawValue
    @AppStorage("smbFolderDescending") private var descending = false

    private var sort: SMBFolderSort { SMBFolderSort(rawValue: sortRaw) ?? .name }

    private var title: String {
        if let share {
            let last = path.split(separator: "/").last.map(String.init)
            return last ?? share
        }
        return config.displayName
    }

    private func matches(_ name: String) -> Bool {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return true }
        return name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Folders always first; within each group the chosen sort applies.
    private var displayed: [SMBEntry] {
        let filtered = entries.filter { matches($0.name) }
        func before(_ a: SMBEntry, _ b: SMBEntry) -> Bool {
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let result: Bool
            switch sort {
            case .name:
                result = a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .date:
                result = (a.modified ?? .distantPast) < (b.modified ?? .distantPast)
            case .size:
                result = a.size < b.size
            case .type:
                let ea = (a.name as NSString).pathExtension.lowercased()
                let eb = (b.name as NSString).pathExtension.lowercased()
                result = ea == eb
                    ? a.name.localizedStandardCompare(b.name) == .orderedAscending
                    : ea < eb
            }
            return descending ? !result : result
        }
        return filtered.sorted(by: before)
    }

    private var displayedShares: [String] {
        let filtered = shares.filter { matches($0) }
        let sorted = filtered.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return descending ? Array(sorted.reversed()) : sorted
    }

    private var videos: [SMBEntry] { displayed.filter { !$0.isDirectory && $0.isVideo } }

    var body: some View {
        List {
            if loading {
                HStack(spacing: 10) {
                    ProgressView().accessibilityHidden(true)
                    Text("连接中…").foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("正在连接 SMB 服务器")
            } else if !errorText.isEmpty {
                ContentUnavailableView {
                    Label("连接失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorText)
                } actions: {
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if share == nil {
                if displayedShares.isEmpty {
                    if searchText.isEmpty {
                        ContentUnavailableView {
                            Label("没有发现共享文件夹", systemImage: "externaldrive.badge.questionmark")
                        } description: {
                            Text("服务器没有返回可浏览的共享文件夹。")
                        } actions: {
                            Button("重新连接") { Task { await load() } }
                                .buttonStyle(.borderedProminent)
                                .frame(minHeight: 44)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else {
                        ContentUnavailableView {
                            Label("没有匹配的共享文件夹", systemImage: "magnifyingglass")
                        } description: {
                            Text("没有与「\(searchText)」匹配的共享文件夹。")
                        } actions: {
                            Button("清除搜索") { searchText = "" }
                                .buttonStyle(.borderedProminent)
                                .frame(minHeight: 44)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
                ForEach(displayedShares, id: \.self) { name in
                    NavigationLink {
                        SMBBrowseView(config: config, share: name, path: config.path)
                    } label: {
                        Label(name, systemImage: "externaldrive.connected.to.line.below")
                            .frame(minHeight: 44)
                    }
                    .accessibilityLabel("共享文件夹，\(name)")
                    .accessibilityHint("打开这个共享文件夹")
                }
            } else {
                if displayed.isEmpty {
                    if searchText.isEmpty {
                        ContentUnavailableView {
                            Label("这个文件夹是空的", systemImage: "folder")
                        } description: {
                            Text("里面没有可浏览的文件夹或视频。")
                        } actions: {
                            Button("刷新") { Task { await load() } }
                                .buttonStyle(.borderedProminent)
                                .frame(minHeight: 44)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else {
                        ContentUnavailableView {
                            Label("没有匹配项", systemImage: "magnifyingglass")
                        } description: {
                            Text("当前文件夹没有与「\(searchText)」匹配的项目。")
                        } actions: {
                            Button("清除搜索") { searchText = "" }
                                .buttonStyle(.borderedProminent)
                                .frame(minHeight: 44)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
                ForEach(displayed) { entry in
                    if entry.isDirectory {
                        NavigationLink {
                            SMBBrowseView(config: config, share: share,
                                          path: SMBClient.join(path, entry.name))
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder.fill")
                                    .font(.title2).foregroundStyle(.tint)
                                    .frame(width: 96, height: 54)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name).foregroundStyle(.primary).lineLimit(2)
                                    if let modified = entry.modified {
                                        Text(Self.dateText(modified))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .disabled(selecting)
                        .opacity(selecting ? 0.5 : 1)
                        .accessibilityLabel("文件夹，\(entry.name)")
                        .accessibilityHint(selecting ? "多选模式下不能打开文件夹" : "打开这个文件夹")
                        .accessibilityActions { fileAccessibilityActions(entry) }
                        .contextMenu { fileMenu(entry) }
                    } else if entry.isVideo {
                        Button {
                            if selecting { toggleSelection(entry) }
                            else { play(entry) }
                        } label: {
                            HStack(spacing: 12) {
                                if selecting {
                                    Image(systemName: selectedNames.contains(entry.name)
                                          ? "checkmark.circle.fill"
                                          : (generatedNames.contains(entry.name)
                                             ? "captions.bubble.fill" : "circle"))
                                        .font(.title3)
                                        .foregroundStyle(selectedNames.contains(entry.name)
                                                         ? Color.accentColor : Color.secondary)
                                        .frame(width: 28)
                                        .accessibilityHidden(true)
                                }
                                if let share {
                                    SMBThumbnailView(config: config, share: share,
                                                     path: SMBClient.join(path, entry.name),
                                                     entry: entry)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name).foregroundStyle(.primary).lineLimit(2)
                                    HStack(spacing: 6) {
                                        Text(metaText(entry))
                                            .font(.caption).foregroundStyle(.secondary)
                                        if generatedNames.contains(entry.name) {
                                            let high = highGeneratedNames
                                                .contains(entry.name)
                                            Text(high ? "高精字幕" : "字幕")
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(high
                                                    ? Color(red: 0.23, green: 0.14, blue: 0)
                                                    : Color.white)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background {
                                                    if high {
                                                        LinearGradient(
                                                            colors: [Color(red: 0.96, green: 0.77, blue: 0.33),
                                                                     Color(red: 0.83, green: 0.53, blue: 0.02)],
                                                            startPoint: .topLeading,
                                                            endPoint: .bottomTrailing)
                                                    } else {
                                                        Color(red: 0.08, green: 0.40, blue: 0.75)
                                                    }
                                                }
                                                .clipShape(RoundedRectangle(cornerRadius: 5))
                                                .accessibilityHidden(true)
                                        }
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                            .opacity(1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("视频，\(entry.name)，\(metaText(entry))\(generatedNames.contains(entry.name) ? (highGeneratedNames.contains(entry.name) ? "，高精字幕" : "，已有字幕") : "")\(selecting ? (selectedNames.contains(entry.name) ? "，已选" : "，未选") : "")")
                        .accessibilityHint(selecting
                            ? (generatedNames.contains(entry.name)
                               ? "已有字幕，生成时会跳过，可勾选删除" : "点按勾选或取消")
                            : "播放这个视频")
                        .accessibilityActions { fileAccessibilityActions(entry) }
                        .contextMenu { fileMenu(entry) }
                    } else {
                        HStack(spacing: 12) {
                            Image(systemName: "doc").font(.title3).foregroundStyle(.secondary)
                                .frame(width: 96, height: 54)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name).foregroundStyle(.secondary).lineLimit(2)
                                Text(metaText(entry))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .opacity(selecting ? 0.5 : 1)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("文件，\(entry.name)，\(metaText(entry))，不支持播放")
                        .accessibilityActions { fileAccessibilityActions(entry) }
                        .contextMenu { fileMenu(entry) }
                    }
                }
            }
        }
        .alert("重命名", isPresented: Binding(
            get: { renameEntry != nil },
            set: { if !$0 { renameEntry = nil } })) {
            TextField("新名称", text: $renameText)
                .accessibilityLabel("新名称")
            Button("取消", role: .cancel) { renameEntry = nil }
            Button("确定") {
                if let entry = renameEntry { performRename(entry) }
                renameEntry = nil
            }
        } message: {
            Text(renameEntry?.name ?? "")
        }
        .bottomConfirmationDialog(
            "删除「\(deleteEntry?.name ?? "")」？",
            isPresented: Binding(
                get: { deleteEntry != nil },
                set: { if !$0 { deleteEntry = nil } }),
            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let entry = deleteEntry { performDelete(entry) }
                deleteEntry = nil
            }
            Button("取消", role: .cancel) { deleteEntry = nil }
        } message: {
            Text("将从 SMB 服务器永久删除，无法恢复。")
        }
        .alert("操作失败", isPresented: Binding(
            get: { !opError.isEmpty },
            set: { if !$0 { opError = "" } })) {
            Button("好", role: .cancel) { opError = "" }
        } message: {
            Text(opError)
        }
        .alert("已加入生成队列", isPresented: Binding(
            get: { batchQueuedCount != nil },
            set: { if !$0 { batchQueuedCount = nil } })) {
            Button("好", role: .cancel) { batchQueuedCount = nil }
        } message: {
            Text("\(batchQueuedCount ?? 0) 个视频将依次生成字幕，可在「任务」页查看进度。已有字幕的已跳过。")
        }
        .bottomConfirmationDialog(
            "删除已选 \(selectedNames.count) 个视频？",
            isPresented: $confirmBatchDelete,
            titleVisibility: .visible) {
            Button("删除 \(selectedNames.count) 个", role: .destructive) {
                performBatchDelete()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从 SMB 服务器永久删除这 \(selectedNames.count) 个视频文件，无法恢复。")
        }
        .alert("批量删除", isPresented: Binding(
            get: { !batchDeleteReport.isEmpty },
            set: { if !$0 { batchDeleteReport = "" } })) {
            Button("好", role: .cancel) { batchDeleteReport = "" }
        } message: {
            Text(batchDeleteReport)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .yuankuLocalSubtitlesChanged)) { _ in
            refreshGenerated()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索当前文件夹")
        .toolbar {
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        selecting = false
                        selectedNames = []
                    }
                    .frame(minHeight: 44)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("全选本页") { selectAllDisplayed() }
                        .frame(minHeight: 44)
                        .disabled(selectableVideos.isEmpty)
                }
            } else {
            if share != nil && !videos.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("选择") {
                        selecting = true
                        refreshGenerated()
                    }
                    .frame(minHeight: 44)
                    .accessibilityHint("多选视频批量生成字幕或删除")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Section {
                        ForEach(SMBFolderSort.allCases, id: \.rawValue) { option in
                            Button {
                                sortRaw = option.rawValue
                            } label: {
                                if sort == option {
                                    Label(option.label, systemImage: "checkmark")
                                } else {
                                    Text(option.label)
                                }
                            }
                        }
                    } header: {
                        Label("文件夹排序", systemImage: "folder")
                    }
                    Divider()
                    Button {
                        descending.toggle()
                    } label: {
                        Label(descending ? "文件夹升序" : "文件夹降序",
                              systemImage: descending ? "arrow.up" : "arrow.down")
                    }
                    Divider()
                    Button {
                        Task { await load() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down.circle")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("排序与刷新")
            }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                HStack(spacing: 12) {
                    Text("已选 \(selectedNames.count)")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityLabel("已选 \(selectedNames.count) 个视频")
                    Spacer()
                    Button("全选本页") { selectAllDisplayed() }
                        .frame(minHeight: 44)
                        .disabled(selectableVideos.isEmpty || batchDeleting)
                    Button(role: .destructive) {
                        confirmBatchDelete = true
                    } label: {
                        Text(batchDeleting ? "删除中…" : "删除")
                            .foregroundStyle(.red)
                    }
                    .frame(minHeight: 44)
                    .disabled(selectedNames.isEmpty || batchDeleting)
                    .accessibilityLabel("删除已选 \(selectedNames.count) 个视频")
                    Button("开始生成") { startBatchGeneration() }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                        .disabled(!hasGeneratableSelection || batchDeleting)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
        .refreshable { await load() }
        .task { await load() }
        .fullScreenCover(item: $playItem) { item in
            LivePlayerView(url: item.url, playlist: playlist, bridge: nil)
        }
    }

    @ViewBuilder
    private func fileMenu(_ entry: SMBEntry) -> some View {
        if entry.isVideo && share != nil && !selecting {
            Button {
                selecting = true
                refreshGenerated()
                selectedNames = [entry.name]
            } label: {
                Label("多选生成/删除", systemImage: "checklist")
            }
        }
        Button {
            renameText = entry.name
            renameEntry = entry
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button(role: .destructive) {
            deleteEntry = entry
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    /// VoiceOver equivalent of the long-press file menu.
    @ViewBuilder
    private func fileAccessibilityActions(_ entry: SMBEntry) -> some View {
        if entry.isVideo && share != nil && !selecting {
            Button("多选生成/删除") {
                selecting = true
                refreshGenerated()
                selectedNames = [entry.name]
            }
        }
        Button("重命名") {
            renameText = entry.name
            renameEntry = entry
        }
        Button("删除", role: .destructive) { deleteEntry = entry }
    }

    private func performRename(_ entry: SMBEntry) {
        guard let share else { return }
        let newName = renameText.trimmingCharacters(in: .whitespaces)
        guard !newName.isEmpty, newName != entry.name,
              !newName.contains("/") else { return }
        Task {
            do {
                try await SMBClient.rename(
                    config: config,
                    password: SMBKeychain.password(for: config.id),
                    share: share,
                    fromPath: SMBClient.join(path, entry.name),
                    toPath: SMBClient.join(path, newName))
                await load()
            } catch {
                opError = SMBClient.friendlyError(error)
            }
        }
    }

    private func performDelete(_ entry: SMBEntry) {
        guard let share else { return }
        Task {
            do {
                try await SMBClient.delete(
                    config: config,
                    password: SMBKeychain.password(for: config.id),
                    share: share,
                    path: SMBClient.join(path, entry.name))
                await load()
            } catch {
                opError = SMBClient.friendlyError(error)
            }
        }
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日"
        return f.string(from: date)
    }

    private func metaText(_ entry: SMBEntry) -> String {
        var parts = [ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)]
        if let modified = entry.modified { parts.append(Self.dateText(modified)) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        if Task.isCancelled { return }
        loading = true
        errorText = ""
        let password = SMBKeychain.password(for: config.id)
        do {
            if let share {
                entries = try await SMBClient.listDirectory(
                    config: config, password: password, share: share, path: path)
            } else {
                shares = try await SMBClient.listShares(config: config, password: password)
            }
        } catch {
            errorText = SMBClient.friendlyError(error)
        }
        loading = false
        selectedNames.formIntersection(Set(entries.map(\.name)))
        refreshGenerated()
    }

    // MARK: Build 43 batch subtitle generation

    /// Videos on this page （当前排序/搜索结果）. 全选本页
    /// includes already-generated ones (batch delete needs
    /// them); generation filters them out at queue time.
    private var selectableVideos: [SMBEntry] { videos }

    private var hasGeneratableSelection: Bool {
        selectedNames.contains { !generatedNames.contains($0) }
    }

    private func toggleSelection(_ entry: SMBEntry) {
        if selectedNames.contains(entry.name) {
            selectedNames.remove(entry.name)
        } else {
            selectedNames.insert(entry.name)
        }
    }

    private func selectAllDisplayed() {
        selectedNames.formUnion(selectableVideos.map(\.name))
    }

    /// Same PlaylistItem construction play() uses, so batch
    /// items carry identical url/region/SMB fields.
    private func playlistItem(for entry: SMBEntry,
                              share: String) -> PlaylistItem {
        let videoPath = SMBClient.join(path, entry.name)
        var comps = URLComponents()
        comps.scheme = "yuanku-smb"
        comps.host = config.id.uuidString
        comps.path = "/" + share + "/" + videoPath
        let url = comps.url ?? URL(string: "yuanku-smb://\(config.id.uuidString)")!
        return PlaylistItem(
            url: url, title: entry.name,
            region: SMBClient.region(config: config, share: share,
                                     path: path, name: entry.name),
            smbServerID: config.id, smbShare: share,
            smbPath: videoPath, smbSize: entry.size)
    }

    /// Mark videos that already have a local subtitle track.
    /// Two identities are checked: the player's
    /// "smb:<server>|<share>|<path>" (single-video generation)
    /// and the yuanku-smb:// placeholder URL that
    /// PregenManager.advanceBatch currently keys batch tracks
    /// by (next.rel ?? next.url). Checking both keeps the
    /// badge / 全选跳过 correct whichever path generated the
    /// track; aligning advanceBatch to the smb: identity is
    /// a LiveTranslate change outside this file (build 43).
    private func refreshGenerated() {
        guard let share else {
            generatedNames = []
            highGeneratedNames = []
            return
        }
        let candidates = entries
            .filter { !$0.isDirectory && $0.isVideo }
            .map { entry in
                (name: entry.name,
                 playerID: "smb:\(config.id.uuidString)|\(share)|\(SMBClient.join(path, entry.name))",
                 batchID: playlistItem(for: entry, share: share)
                    .url.absoluteString)
            }
        guard !candidates.isEmpty else {
            generatedNames = []
            highGeneratedNames = []
            return
        }
        Task.detached(priority: .utility) {
            let index = PregenSubtitleCache.localIndex()
            let hit = Set(candidates.filter {
                PregenSubtitleCache.hasLocalTrack(videoID: $0.playerID,
                                                 index: index)
                    || PregenSubtitleCache.hasLocalTrack(
                        videoID: $0.batchID, index: index)
            }.map(\.name))
            let high = Set(candidates.filter {
                PregenSubtitleCache.hasHighPrecisionTrack(
                    videoID: $0.playerID, index: index)
                    || PregenSubtitleCache.hasHighPrecisionTrack(
                        videoID: $0.batchID, index: index)
            }.map(\.name))
            await MainActor.run {
                generatedNames = hit
                highGeneratedNames = high
            }
        }
    }

    /// Queue the selection through the same batch pipeline as
    /// the 资源库 list multi-select (PregenManager.startBatch;
    /// BatchItem mirrors the web bridge's construction plus
    /// the SMB fields). Order follows the page; selections
    /// hidden by the current search are appended. Capped at
    /// 500 like the web bridge. Already-generated videos are
    /// filtered here and again inside startBatch.
    private func startBatchGeneration() {
        guard let share else { return }
        let onPage = displayed.filter {
            $0.isVideo && selectedNames.contains($0.name)
                && !generatedNames.contains($0.name)
        }
        let onPageNames = Set(onPage.map(\.name))
        let offPage = entries.filter {
            $0.isVideo && selectedNames.contains($0.name)
                && !generatedNames.contains($0.name)
                && !onPageNames.contains($0.name)
        }
        let chosen = Array((onPage + offPage).prefix(500))
        guard !chosen.isEmpty else { return }
        let items = chosen.map { entry in
            PregenManager.BatchItem(
                url: playlistItem(for: entry, share: share)
                    .url.absoluteString,
                title: entry.name,
                region: SMBClient.region(config: config, share: share,
                                         path: path, name: entry.name),
                rel: nil,
                smbServerID: config.id.uuidString,
                smbShare: share,
                smbPath: SMBClient.join(path, entry.name),
                smbSize: entry.size)
        }
        AppLog.write("pregen",
                     "smb batch queued from browse count=\(items.count) share=\(share)")
        // Held for the first-generation model choice sheet:
        // nothing queued yet, so no 已排队 alert.
        if PregenManager.shared.startBatch(items) {
            batchQueuedCount = items.count
        }
        selecting = false
        selectedNames = []
    }

    /// Build 45: delete the multi-select one by one from
    /// the SMB server. Successes leave the list/selection;
    /// failures stay selected and are reported by name.
    private func performBatchDelete() {
        guard let share, !batchDeleting else { return }
        let names = displayed.filter {
            $0.isVideo && selectedNames.contains($0.name)
        }.map(\.name)
        let onPage = Set(names)
        let targets = names + entries.filter {
            $0.isVideo && selectedNames.contains($0.name)
                && !onPage.contains($0.name)
        }.map(\.name)
        guard !targets.isEmpty else { return }
        batchDeleting = true
        let password = SMBKeychain.password(for: config.id)
        Task {
            var deleted: [String] = []
            var failed: [(String, String)] = []
            for name in targets {
                do {
                    try await SMBClient.delete(
                        config: config, password: password,
                        share: share,
                        path: SMBClient.join(path, name))
                    deleted.append(name)
                } catch {
                    failed.append((name, SMBClient.friendlyError(error)))
                }
            }
            AppLog.write("smb",
                "batch delete done deleted=\(deleted.count) failed=\(failed.count) share=\(share)")
            entries.removeAll { deleted.contains($0.name) }
            selectedNames = Set(failed.map(\.0))
            generatedNames.subtract(deleted)
            highGeneratedNames.subtract(deleted)
            batchDeleting = false
            if failed.isEmpty {
                selecting = false
                batchDeleteReport = "已删除 \(deleted.count) 个视频。"
            } else {
                let detail = failed.prefix(5)
                    .map { "「\($0.0)」：\($0.1)" }
                    .joined(separator: "\n")
                let more = failed.count > 5
                    ? "\n…等 \(failed.count) 个失败" : ""
                batchDeleteReport =
                    "已删除 \(deleted.count) 个，失败 \(failed.count) 个（仍保留勾选）：\n"
                    + detail + more
            }
            await load()
            // load() intersects selection with the refreshed
            // list; restore failed names that still exist.
            selectedNames = Set(failed.map(\.0))
                .intersection(Set(entries.map(\.name)))
            if !selectedNames.isEmpty { selecting = true }
        }
    }

    private func play(_ entry: SMBEntry) {
        guard let share else { return }
        SMBThumbnails.cancelAll()
        SMBStreaming.cancelLoaders()
        AppLog.write("player", "smb play name=\(entry.name) size=\(entry.size)")
        playlist = videos.map { playlistItem(for: $0, share: share) }
        let chosen = playlist.first { $0.title == entry.name }
        // Wait for the SMB connection to answer before
        // presenting, and let the playlist state land first:
        // presenting in the same update raced and the player
        // sometimes got a bare placeholder item (2026-12-22).
        Task { @MainActor in
            _ = try? await SMBClient.listDirectory(
                config: config, password: SMBKeychain.password(for: config.id),
                share: share, path: path)
            AppLog.write("player", "smb connection ready, presenting name=\(entry.name)")
            playItem = chosen
        }
    }
}

// MARK: - Settings manage page

struct SMBSettingsView: View {
    @ObservedObject var store: SMBStore
    @Environment(\.dismiss) private var dismiss
    @State private var editing: SMBServerConfig?
    @State private var adding = false
    @State private var pendingDelete: SMBServerConfig?
    @State private var testStatus: [UUID: String] = [:]

    var body: some View {
        NavigationStack {
            List {
                if store.servers.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("还没有 SMB 服务器", systemImage: "server.rack")
                        } description: {
                            Text("添加后，底部导航栏会自动出现 SMB 页签，可直接浏览共享文件夹播放。")
                        } actions: {
                            Button("添加 SMB 服务器") { adding = true }
                                .buttonStyle(.borderedProminent)
                                .frame(minHeight: 44)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
                ForEach(store.servers) { server in
                    HStack(spacing: 12) {
                        Image(systemName: "server.rack").font(.title3)
                            .foregroundStyle(.teal)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.displayName)
                            Text(server.subtitle).font(.caption).foregroundStyle(.secondary)
                            if let status = testStatus[server.id], !status.isEmpty {
                                HStack(spacing: 4) {
                                    if status == "测试中…" {
                                        ProgressView().controlSize(.small)
                                            .accessibilityHidden(true)
                                    }
                                    Text(status).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Spacer()
                        Button("编辑") { editing = server }
                            .frame(minWidth: 44, minHeight: 44)
                            .accessibilityLabel("编辑 \(server.displayName)")
                    }
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .contain)
                    .accessibilityActions {
                        Button("编辑") { editing = server }
                        Button("连接测试") { test(server) }
                        Button("删除", role: .destructive) { pendingDelete = server }
                    }
                    .contextMenu {
                        Button { editing = server } label: { Label("编辑", systemImage: "pencil") }
                        Button { test(server) } label: {
                            Label("连接测试", systemImage: "bolt.horizontal.circle")
                        }
                        Button(role: .destructive) { pendingDelete = server } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
                Section {
                    Button { adding = true } label: {
                        Label("添加 SMB 服务器", systemImage: "plus.circle.fill")
                    }
                    .frame(minHeight: 44)
                } footer: {
                    Text("支持 SMB2/3。共享名称留空时先列出服务器上的共享文件夹；填写后直接打开。密码只保存在本机钥匙串，不写入设置文件。")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .navigationTitle("SMB 连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        .sheet(isPresented: $adding) {
            SMBEditView(config: SMBServerConfig(), isNew: true) { store.load() }
        }
        .sheet(item: $editing) { server in
            SMBEditView(config: server, isNew: false) { store.load() }
        }
        .bottomConfirmationDialog("删除这个 SMB 服务器？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let pendingDelete { store.delete(pendingDelete) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("只删除 App 里的连接配置和钥匙串密码，不删除服务器上的文件。")
        }
    }

    private func test(_ server: SMBServerConfig) {
        testStatus[server.id] = "测试中…"
        Task {
            do {
                let result = try await SMBClient.test(
                    config: server, password: SMBKeychain.password(for: server.id))
                await MainActor.run { testStatus[server.id] = result }
            } catch {
                await MainActor.run { testStatus[server.id] = SMBClient.friendlyError(error) }
            }
        }
    }
}

// MARK: - Add / edit form (matches screenshot)

struct SMBEditView: View {
    @State var config: SMBServerConfig
    var isNew: Bool
    var onSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password: String = ""
    @State private var showPassword = false
    @State private var portText: String = "445"
    @State private var showAdvanced = true
    @State private var testing = false
    @State private var status = ""
    // Explicit focus (user 2026-12-21: keyboard would not appear
    // when editing SMB): tapping anywhere in a field box focuses
    // its text field, and focus is logged for diagnosis.
    private enum Field: Hashable { case address, username, password, name, port, share, path, domain }
    @FocusState private var focusedField: Field?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    field("地址") {
                        TextField("如 192.168.1.10", text: $config.address)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .frame(minHeight: 44)
                            .accessibilityLabel("SMB 服务器地址")
                            .focused($focusedField, equals: .address)
                    }
                    .onTapGesture { focusedField = .address }
                    Text("登录").font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    field("用户名") {
                        TextField("留空为访客 guest", text: $config.username)
                            .textContentType(.username)
                            .frame(minHeight: 44)
                            .accessibilityLabel("用户名，留空为访客 guest")
                            .focused($focusedField, equals: .username)
                    }
                    .onTapGesture { focusedField = .username }
                    field("密码") {
                        HStack {
                            if showPassword {
                                TextField("", text: $password)
                                    .textContentType(.password)
                                    .frame(minHeight: 44)
                                    .accessibilityLabel("密码")
                                    .focused($focusedField, equals: .password)
                            } else {
                                SecureField("", text: $password)
                                    .textContentType(.password)
                                    .frame(minHeight: 44)
                                    .accessibilityLabel("密码")
                                    .focused($focusedField, equals: .password)
                            }
                            Button { showPassword.toggle() } label: {
                                Image(systemName: showPassword ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(showPassword ? "隐藏密码" : "显示密码")
                        }
                    }
                    Text("名称").font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    field(nil) {
                        TextField("SMB", text: $config.name)
                            .frame(minHeight: 44)
                            .accessibilityLabel("服务器名称")
                            .focused($focusedField, equals: .name)
                    }
                    .onTapGesture { focusedField = .name }

                    VStack(alignment: .leading, spacing: 14) {
                        Button {
                            withAnimation(reduceMotion ? nil : .default) {
                                showAdvanced.toggle()
                            }
                        } label: {
                            HStack {
                                Text("进阶设定").font(.headline).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel("进阶设定")
                        .accessibilityValue(showAdvanced ? "已展开" : "已收起")
                        .accessibilityHint(showAdvanced ? "收起进阶设定" : "展开进阶设定")
                        if showAdvanced {
                            advancedRow("端口") {
                                TextField("445", text: $portText).keyboardType(.numberPad)
                                    .frame(minHeight: 44)
                                    .accessibilityLabel("端口")
                                    .focused($focusedField, equals: .port)
                            }
                            advancedRow("共享名称") {
                                TextField("选填", text: $config.share)
                                    .frame(minHeight: 44)
                                    .accessibilityLabel("共享名称，选填")
                                    .focused($focusedField, equals: .share)
                            }
                            Text("留空可浏览服务器上的共享文件夹；也可填写共享名称直接开启。")
                                .font(.footnote).foregroundStyle(.secondary)
                            advancedRow("路径") {
                                TextField("选填", text: $config.path)
                                    .frame(minHeight: 44)
                                    .accessibilityLabel("路径，选填")
                                    .focused($focusedField, equals: .path)
                            }
                            advancedRow("域") {
                                TextField("选填", text: $config.domain)
                                    .frame(minHeight: 44)
                                    .accessibilityLabel("域，选填")
                                    .focused($focusedField, equals: .domain)
                            }
                        }
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 20))

                    Button {
                        Task { await runTest() }
                    } label: {
                        HStack(spacing: 10) {
                            if testing {
                                ProgressView().accessibilityHidden(true)
                            }
                            Text(testing ? "测试中…" : "连接测试")
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .disabled(testing || config.address.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel(testing ? "正在测试连接" : "连接测试")
                    if !status.isEmpty {
                        Text(status).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityLabel("连接测试结果，\(status)")
                    }
                    Text("密码只保存在本机钥匙串。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(isNew ? "添加 SMB" : "编辑 SMB")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(config.address.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .onAppear {
            password = SMBKeychain.password(for: config.id)
            portText = String(config.port)
        }
    }

    private func field<Content: View>(_ label: String?,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let label {
                Text(label).font(.caption).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            content()
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16))
    }

    private func advancedRow<Content: View>(_ label: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 16) {
            Text(label)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: 76, alignment: .leading)
                .accessibilityHidden(true)
            content()
                .lineLimit(1)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
        }
        .frame(minHeight: 44)
    }

    private func currentConfig() -> SMBServerConfig {
        var c = config
        c.address = c.address.trimmingCharacters(in: .whitespaces)
        c.username = c.username.trimmingCharacters(in: .whitespaces)
        c.share = c.share.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        c.path = c.path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        c.domain = c.domain.trimmingCharacters(in: .whitespaces)
        if c.name.trimmingCharacters(in: .whitespaces).isEmpty { c.name = "SMB" }
        c.port = Int(portText) ?? 445
        if c.port <= 0 || c.port > 65535 { c.port = 445 }
        return c
    }

    private func runTest() async {
        testing = true
        status = ""
        let c = currentConfig()
        AppLog.write("smb", "edit test start host=\(c.address) port=\(c.port) share=\(c.share) path=\(c.path)")
        do {
            status = try await SMBClient.test(config: c, password: password)
            AppLog.write("smb", "edit test done \(status)")
        } catch {
            status = SMBClient.friendlyError(error)
            AppLog.write("smb", "edit test failed \(status)")
        }
        testing = false
    }

    private func save() {
        let c = currentConfig()
        AppLog.write("smb", "edit save host=\(c.address) port=\(c.port) share=\(c.share) isNew=\(isNew)")
        SMBStore.shared.save(c, password: password)
        onSave()
        dismiss()
    }
}
