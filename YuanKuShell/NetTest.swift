import SwiftUI
import WebKit

// Build 76 (Scott 2026-12-25): 设置 › 网络测试 -- server
// handshake + throughput test against /api/nettest*.
// Shows handshake result, median latency, download/upload
// Mbps and the suggested quality tier (server policy,
// ~20% headroom). One-tap test with stage progress;
// optional auto-test when the page opens. The lock toggle
// pins playback to the recommendation as an overlay; the
// player's auto/manual selection underneath is preserved.
@MainActor
final class NetTestRunner: ObservableObject {
    @Published var running = false
    @Published var stage = ""
    @Published var progress: Double = 0
    @Published var handshakeText = "未测试"
    @Published var latencyText = "—"
    @Published var downloadText = "—"
    @Published var uploadText = "—"
    @Published var suggestionText = "—"
    @Published var errorText = ""

    private func request(base: URL, path: String,
                         cookies: [HTTPCookie],
                         timeout: TimeInterval = 30) -> URLRequest {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = timeout
        for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        return req
    }

    func run(serverURL: String) async {
        guard !running else { return }
        guard let base = URL(string: serverURL), !serverURL.isEmpty else {
            errorText = "未设置媒体服务器地址"
            return
        }
        running = true
        errorText = ""
        progress = 0
        // Reset results so a failed re-run never mixes stale
        // values from the previous run with a new error.
        handshakeText = "测试中…"
        latencyText = "—"
        downloadText = "—"
        uploadText = "—"
        suggestionText = "—"
        defer { running = false; stage = "" }
        let cookies = await WKWebsiteDataStore.default()
            .httpCookieStore.allCookies()
        do {
            // 1. Handshake
            stage = "服务端握手…"
            let t0 = Int(Date().timeIntervalSince1970 * 1000)
            var hsReq = request(base: base, path: "api/nettest",
                                cookies: cookies, timeout: 15)
            hsReq.url = URL(string: hsReq.url!.absoluteString
                            + "?t0=\(t0)")
            let (hsData, hsResp) = try await URLSession.shared.data(for: hsReq)
            guard (hsResp as? HTTPURLResponse)?.statusCode == 200,
                  let hs = (try? JSONSerialization.jsonObject(with: hsData))
                    as? [String: Any],
                  (hs["ok"] as? Bool) == true else {
                throw NetTestError.handshake(
                    (hsResp as? HTTPURLResponse)?.statusCode ?? 0)
            }
            let proto = (hs["protocolVersion"] as? String) ?? (hs["protocolVersion"] as? NSNumber)?.stringValue ?? "?"
            handshakeText = "握手成功 · 协议 \(proto)"
            progress = 0.2
            AppLog.write("nettest", "handshake ok protocol=\(proto)")

            // 2. Latency: 5 pings, median RTT
            stage = "测延迟…"
            var rtts: [Double] = []
            for _ in 0..<5 {
                let start = Date()
                let req = request(base: base, path: "api/nettest/ping",
                                  cookies: cookies, timeout: 15)
                let (_, resp) = try await URLSession.shared.data(for: req)
                if (resp as? HTTPURLResponse)?.statusCode == 200 {
                    rtts.append(Date().timeIntervalSince(start) * 1000)
                }
            }
            if !rtts.isEmpty {
                let sorted = rtts.sorted()
                let median = sorted[sorted.count / 2]
                latencyText = String(format: "%.0f ms（中位数）", median)
                AppLog.write("nettest",
                             "latency medianMs=\(Int(median)) samples=\(rtts.count)")
            }
            progress = 0.4

            // 3. Download: escalate tier while fast (<2s),
            //    stop when a tier takes long enough to measure.
            stage = "测下载吞吐…"
            var downMbps = 0.0
            for bytes in [262144, 1048576, 4194304] {
                var req = request(base: base, path: "api/nettest/download",
                                  cookies: cookies, timeout: 60)
                req.url = URL(string: req.url!.absoluteString
                              + "?bytes=\(bytes)")
                let start = Date()
                let (data, resp) = try await URLSession.shared.data(for: req)
                let elapsed = Date().timeIntervalSince(start)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, data.count == bytes,
                      elapsed > 0 else {
                    throw NetTestError.stage("下载测速", code)
                }
                downMbps = Double(bytes) * 8 / elapsed / 1_000_000
                if elapsed >= 2 { break }
            }
            if downMbps > 0 {
                downloadText = String(format: "%.1f Mbps", downMbps)
            }
            progress = 0.7

            // 4. Upload 256KB (1MB if very fast)
            stage = "测上传吞吐…"
            var upMbps = 0.0
            var uploadError = ""
            for bytes in [262144, 1048576] {
                var req = request(base: base, path: "api/nettest/upload",
                                  cookies: cookies, timeout: 60)
                req.httpMethod = "POST"
                req.setValue("application/octet-stream",
                             forHTTPHeaderField: "Content-Type")
                let payload = Data(count: bytes)
                let start = Date()
                let (data, resp) = try await URLSession.shared
                    .upload(for: req, from: payload)
                let elapsed = Date().timeIntervalSince(start)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, elapsed > 0 else {
                    uploadError = NetTestError.stage(
                        "上传测速", code).message
                    break
                }
                if let root = (try? JSONSerialization.jsonObject(with: data))
                    as? [String: Any],
                   let serverMbps = (root["mbps"] as? NSNumber)?.doubleValue,
                   serverMbps > 0 {
                    upMbps = serverMbps
                } else {
                    upMbps = Double(bytes) * 8 / elapsed / 1_000_000
                }
                if elapsed >= 2 { break }
            }
            if upMbps > 0 {
                uploadText = String(format: "%.1f Mbps", upMbps)
            }
            progress = 0.9

            // 5. Suggestion from server policy thresholds.
            // Persist the tier key so the player can lock to
            // it (build 76 锁定推荐码率, Scott 2026-12-25).
            if downMbps > 0 {
                let quality: String
                let qualityKey: String
                switch downMbps {
                case 6...: quality = "原画"; qualityKey = "original"
                case 3.9...: quality = "1080p"; qualityKey = "1080"
                case 2.4...: quality = "720p"; qualityKey = "720"
                case 1.0...: quality = "480p"; qualityKey = "480"
                default: quality = "360p 保底"; qualityKey = "360"
                }
                suggestionText = quality
                let defaults = UserDefaults.standard
                defaults.set(qualityKey,
                             forKey: "netTestRecommendedQuality")
                if defaults.bool(
                    forKey: "netTestLockRecommendedQuality") {
                    // Lock is an overlay in the player; the
                    // auto/manual selection underneath is
                    // preserved for when the lock turns off.
                    AppLog.write("nettest",
                        "locked quality -> \(qualityKey)")
                }
                AppLog.write("nettest",
                    "done down=\(String(format: "%.1f", downMbps))Mbps "
                    + "up=\(String(format: "%.1f", upMbps))Mbps "
                    + "suggest=\(quality)")
            }
            if !uploadError.isEmpty {
                errorText = uploadError
                AppLog.write("nettest", "partial \(uploadError)")
            }
            progress = 1
        } catch let e as NetTestError {
            errorText = e.message
            AppLog.write("nettest", "failed \(e.message)")
        } catch {
            errorText = "测试失败：\(error.localizedDescription)"
            AppLog.write("nettest", "failed \(error.localizedDescription)")
        }
    }

    enum NetTestError: Error {
        case handshake(Int)
        case stage(String, Int)
        var message: String {
            switch self {
            case .handshake(401): return "握手失败：未登录，先在资源库登录"
            case .handshake(403): return "握手失败：服务端拒绝（API key 不允许测速）"
            case .handshake(503): return "握手失败：服务端维护中（HTTP 503），稍后再试"
            case .handshake(let code): return "握手失败：HTTP \(code)，服务端可能未更新"
            case .stage(let name, 401): return "\(name)失败：未登录，先在资源库登录"
            case .stage(let name, 429): return "\(name)失败：测速忙，稍后再试"
            case .stage(let name, 503): return "\(name)失败：服务端维护中（HTTP 503），稍后再试"
            case .stage(let name, let code): return "\(name)失败：HTTP \(code)"
            }
        }
    }
}

struct NetTestSettingsContent: View {
    let serverURL: String
    @StateObject private var runner = NetTestRunner()
    /// Build 76: lock playback quality to the latest
    /// speed-test recommendation; player manual switching
    /// is disabled while on (Scott 2026-12-25).
    @AppStorage("netTestLockRecommendedQuality")
    private var lockRecommended: Bool = false
    @AppStorage("netTestRecommendedQuality")
    private var recommendedQuality: String = ""
    private var recommendedLabel: String {
        switch recommendedQuality {
        case "1080": return "1080p"
        case "720": return "720p"
        case "480": return "480p"
        case "360": return "360p 保底"
        case "original": return "原画"
        default: return "未测速"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            netRow("服务端握手", runner.handshakeText)
            netRow("延迟", runner.latencyText)
            netRow("下载吞吐", runner.downloadText)
            netRow("上传吞吐", runner.uploadText)
            netRow("建议码率档", runner.suggestionText)
            if runner.running {
                ProgressView(value: runner.progress)
                Text(runner.stage)
                    .font(.footnote).foregroundColor(.secondary)
            }
            if !runner.errorText.isEmpty {
                Text(runner.errorText)
                    .font(.footnote).foregroundColor(.red)
            }
            Button {
                Task { await runner.run(serverURL: serverURL) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "speedometer")
                        .font(.system(size: 16, weight: .semibold))
                    Text(runner.running ? "测试中…" : "开始测试")
                        .font(.body)
                }
            }
            .disabled(runner.running)
            Toggle(isOn: $lockRecommended) {
                HStack(spacing: 8) {
                    Image(systemName: lockRecommended
                          ? "lock.fill" : "lock.open")
                        .font(.system(size: 16, weight: .semibold))
                    Text("锁定推荐码率").font(.body)
                }
            }
            .sensoryFeedback(.selection, trigger: lockRecommended)
            .onChange(of: lockRecommended) { _, on in
                // Overlay only: playerQuality (自动/手动) is
                // left untouched and resumes when unlocked.
                AppLog.write("nettest",
                    "lock recommended quality \(on ? "on" : "off")"
                    + " tier=\(recommendedQuality)")
            }
            Text(lockRecommended
                 ? (recommendedQuality.isEmpty
                    ? "已锁定：先测速，播放码率将锁定为测速建议档，优先于播放页自动/手动选择。"
                    : "已锁定为\(recommendedLabel)：优先于播放页自动/手动选择，重新测速会自动更新锁定档，关闭恢复原选择。")
                 : "开启后播放码率锁定为最近测速建议档（当前：\(recommendedLabel)），优先于自动/手动，关闭恢复原选择。")
                .font(.footnote).foregroundColor(.secondary)
            Text("测速走当前连接（含链式代理），结果即实际播放链路。建议档已留约 20% 余量。")
                .font(.footnote).foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
        .onAppear {
            // Build 77 (Scott): always auto-test on open,
            // no switch.
            Task { await runner.run(serverURL: serverURL) }
        }
    }

    private func netRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.body)
            Spacer()
            Text(value).font(.body).foregroundColor(.secondary)
        }
    }
}
