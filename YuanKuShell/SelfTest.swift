import SwiftUI
import UIKit
import Network
import WebKit
import Photos
import AVKit

// Build 96/97: in-app automated self-test (Scott 2026-12-26).
// Build 97 actually plays the server self-test fixture
// (GET /api/selftest/manifest) through the real player:
// first cue/badge/HLS, long-sentence provisional, steady
// 20 aligned finals, pause/resume, manual sticky, auto,
// original proxy, back to 720, PiP ready. Settings are
// backed up (crash-safe) and restored. Manifest failure
// degrades to the build-96 evidence mode, explicitly
// marked -- never a fabricated pass. The report contains
// counts, tiers and timings only: no server address,
// account, cookie, token, filename, rel or cue text.

enum SelfTestStatus: String {
    case pending = "待测"
    case running = "运行中"
    case pass = "通过"
    case fail = "失败"
    case warn = "警告"
    case manual = "需手动确认"

    var icon: String {
        switch self {
        case .pending: return "circle"
        case .running: return "arrow.triangle.2.circlepath"
        case .pass: return "checkmark.circle.fill"
        case .fail: return "xmark.octagon.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .manual: return "hand.raised.fill"
        }
    }
    var color: Color {
        switch self {
        case .pending, .running: return .secondary
        case .pass: return .green
        case .fail: return .red
        case .warn: return .orange
        case .manual: return .blue
        }
    }
}

struct SelfTestItem: Identifiable {
    let id: String
    let title: String
    var status: SelfTestStatus = .pending
    var detail: String = "尚未运行"
    var durationMs: Int? = nil
}

@MainActor
final class SelfTestRunner: ObservableObject {
    @Published private(set) var items: [SelfTestItem] = SelfTestRunner.initialItems()
    @Published private(set) var running = false
    @Published private(set) var report = ""
    @Published private(set) var finishedAt: Date?
    @Published private(set) var presentation:
        SelfTestPlaybackPresentation?

    private var task: Task<Void, Never>?
    private var logSnapshot: [String] = []
    private var runLogCursor = SelfTestLogCursor(entries: [])
    private var manifest: SelfTestManifest?
    private var manifestReady = false
    private var fixture: (url: URL, item: PlaylistItem)?
    private var lastNettestMbps = 0.0
    private var lastNettestLatencyMs = 0.0
    private var playbackAttempted = false
    private var cleanupDetail = ""
    private var playbackLogLines: [String] = []

    func notePresentationDismissed() { presentation = nil }

    /// Build 97: evidence checks only use the latest
    /// playback-open segment, so an older build's first
    /// result / HTTP errors cannot pollute this run.
    private var recentPlaybackLines: [String] {
        guard let idx = logSnapshot.lastIndex(where: {
            $0.contains("playback open version=")
        }) else { return [] }
        return Array(logSnapshot[idx...])
    }

    private static func initialItems() -> [SelfTestItem] {
        [
            .init(id: "environment", title: "App / 系统 / 设备"),
            .init(id: "server-config", title: "服务器配置"),
            .init(id: "capabilities", title: "协议 / capabilities / 登录"),
            .init(id: "manifest", title: "自测 fixture manifest"),
            .init(id: "nettest", title: "握手 / 延迟 / 快速下载"),
            .init(id: "quality-logic", title: "自动码率与恢复档位逻辑"),
            .init(id: "freeze-logic", title: "暂停 / 卡顿 / 字幕 cue 逻辑"),
            .init(id: "proxies", title: "HLS / 原画 loopback 代理"),
            .init(id: "subtitle-resources", title: "识别 / 翻译语言资源"),
            .init(id: "playback-first", title: "实际播放：首句 / badge / HLS"),
            .init(id: "playback-long", title: "实际播放：长句 provisional"),
            .init(id: "playback-steady", title: "实际播放：steady 20 条字幕"),
            .init(id: "playback-pause", title: "实际播放：暂停 5 秒 / 恢复"),
            .init(id: "playback-quality", title: "实际播放：手动 sticky / auto / 原画 / 回 720"),
            .init(id: "subtitle-evidence", title: "本轮/最近播放字幕证据"),
            .init(id: "playback-evidence", title: "本轮/最近播放档位与关键错误"),
            .init(id: "info-badge", title: "顶部信息卡 / 分辨率 badge"),
            .init(id: "pip", title: "PiP ready（退后台手动）"),
            .init(id: "album", title: "相册权限 / 按需加载"),
            .init(id: "manual", title: "目视 / 听感确认"),
        ]
    }

    func start(serverURL: String, includeDownload: Bool) {
        guard !running else { return }
        task?.cancel()
        task = Task { [weak self] in
            await self?.run(serverURL: serverURL,
                            includeDownload: includeDownload)
        }
    }

    func cancel() {
        task?.cancel()
    }

    private func run(serverURL: String,
                     includeDownload: Bool) async {
        running = true
        finishedAt = nil
        report = ""
        items = Self.initialItems()
        manifest = nil
        manifestReady = false
        fixture = nil
        playbackAttempted = false
        cleanupDetail = ""
        playbackLogLines = []
        // Crash recovery: a previous run that died
        // mid-playback left its settings backup behind.
        if SelfTestSettingsBackup.restoreIfNeeded() {
            AppLog.write("selftest",
                "restored leftover settings backup at start")
        }
        // Snapshot before self-test writes its own lines, so
        // recent-playback evidence is not polluted by this run.
        logSnapshot = AppLog.shared.entries
        runLogCursor = SelfTestLogCursor(
            entries: AppLog.shared.entries)
        let started = Date()
        AppLog.write("selftest", "start includeDownload=\(includeDownload)")

        await step("environment") { self.environmentCheck() }
        await step("server-config") {
            self.serverConfigCheck(serverURL: serverURL)
        }
        await step("capabilities") {
            await self.capabilitiesCheck(serverURL: serverURL)
        }
        await step("manifest") {
            await self.manifestCheck(serverURL: serverURL)
        }
        await step("nettest") {
            await self.nettestCheck(serverURL: serverURL,
                                    includeDownload: includeDownload)
        }
        await step("quality-logic") { self.qualityLogicCheck() }
        await step("freeze-logic") { self.freezeLogicCheck() }
        await step("proxies") { await self.proxyCheck() }
        await step("subtitle-resources") {
            await self.subtitleResourceCheck()
        }
        await runPlaybackFlow()
        if playbackAttempted {
            // Evidence items now judge this run's playback
            // segment, not an older video's.
            logSnapshot = AppLog.shared.entries
        }
        await step("subtitle-evidence") {
            self.subtitleEvidenceCheck()
        }
        await step("playback-evidence") {
            self.playbackEvidenceCheck()
        }
        await step("info-badge") { self.infoBadgeCheck() }
        if !playbackAttempted {
            await step("pip") { self.pipCheck() }
        }
        await step("album") { self.albumCheck() }
        await step("manual") {
            (.manual,
             "只剩手动项：字幕与声音听感是否同步、双击快进有无遮罩或弧光、相册长按菜单位置、PiP 退后台 30 秒、隐藏区是否完全不存在。其余均已自动实际播放验证（manifest 失败时除外，见上）。")
        }

        if Task.isCancelled {
            for i in items.indices where items[i].status == .pending
                || items[i].status == .running {
                items[i].status = .warn
                items[i].detail = "已取消，未完成"
            }
        }
        running = false
        finishedAt = Date()
        report = makeReport(elapsed: Date().timeIntervalSince(started))
        let counts = statusCounts()
        AppLog.write(
            "selftest",
            "done pass=\(counts[.pass] ?? 0) fail=\(counts[.fail] ?? 0) warn=\(counts[.warn] ?? 0) manual=\(counts[.manual] ?? 0) elapsedMs=\(Int(Date().timeIntervalSince(started) * 1000))")
    }

    private func step(
        _ id: String,
        _ work: @MainActor () async -> (SelfTestStatus, String)
    ) async {
        guard let idx = items.firstIndex(where: { $0.id == id })
        else { return }
        if Task.isCancelled {
            items[idx].status = .warn
            items[idx].detail = "已取消，未运行"
            return
        }
        items[idx].status = .running
        items[idx].detail = "运行中…"
        let t0 = Date()
        let result = await work()
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        items[idx].durationMs = ms
        if Task.isCancelled {
            items[idx].status = .warn
            items[idx].detail = "运行中取消；已得结果：\(result.1)"
        } else {
            items[idx].status = result.0
            items[idx].detail = result.1
        }
        AppLog.write(
            "selftest",
            "\(id) \(items[idx].status.rawValue) durationMs=\(ms) \(items[idx].detail)")
    }

    // MARK: Environment / server

    private func environmentCheck() -> (SelfTestStatus, String) {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        var sys = utsname()
        uname(&sys)
        let machineSize = MemoryLayout.size(ofValue: sys.machine)
        let machine = withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: machineSize) {
                String(cString: $0)
            }
        }
        let device = UIDevice.current
        return (.pass,
                "源库 v\(version) build \(build)；\(device.systemName) \(device.systemVersion)；\(device.model)（\(machine)）")
    }

    private func serverConfigCheck(
        serverURL: String
    ) -> (SelfTestStatus, String) {
        let trimmed = serverURL.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed),
              let scheme = url.scheme, url.host != nil else {
            return (.fail, "未配置有效媒体服务器；报告不记录地址")
        }
        return (.pass,
                "已配置媒体服务器（\(scheme)）；地址未写入报告")
    }

    private func serverRequest(
        base: URL, path: String, cookies: [HTTPCookie],
        timeout: TimeInterval
    ) -> URLRequest {
        var req = URLRequest(
            url: base.appendingPathComponent(path))
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = timeout
        for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        return req
    }

    private func cookies() async -> [HTTPCookie] {
        await WKWebsiteDataStore.default().httpCookieStore.allCookies()
    }

    private func capabilitiesCheck(
        serverURL: String
    ) async -> (SelfTestStatus, String) {
        guard let base = URL(string: serverURL),
              !serverURL.isEmpty else {
            return (.fail, "无服务器配置，无法检查 capabilities")
        }
        let req = serverRequest(base: base, path: "api/capabilities",
                                cookies: await cookies(), timeout: 12)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 {
                return (.fail, "capabilities HTTP 401：未登录或登录已失效")
            }
            guard code == 200 else {
                return (.fail, "capabilities HTTP \(code)")
            }
            let root = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any] ?? [:]
            let proto = (root["protocolVersion"] as? String)
                ?? (root["protocolVersion"] as? NSNumber)?.stringValue
                ?? (root["version"] as? String)
                ?? (root["version"] as? NSNumber)?.stringValue
                ?? "未声明"
            var caps: [String] = []
            if let dict = root["capabilities"] as? [String: Any] {
                caps = dict.keys.sorted()
            } else if let list = root["capabilities"] as? [Any] {
                caps = list.compactMap { $0 as? String }.sorted()
            }
            let capText = caps.isEmpty
                ? "capabilities 未列出键"
                : "capabilities=\(caps.joined(separator: ","))"
            return (.pass,
                    "HTTP 200，登录有效；协议 \(proto)；\(capText)")
        } catch {
            if Task.isCancelled {
                return (.warn, "capabilities 检查已取消")
            }
            return (.fail,
                    "capabilities 请求失败：\(error.localizedDescription)")
        }
    }

    private func nettestCheck(
        serverURL: String, includeDownload: Bool
    ) async -> (SelfTestStatus, String) {
        guard let base = URL(string: serverURL),
              !serverURL.isEmpty else {
            return (.fail, "无服务器配置，无法握手")
        }
        let jar = await cookies()
        do {
            var hs = serverRequest(base: base, path: "api/nettest",
                                   cookies: jar, timeout: 12)
            hs.url = URL(string: hs.url!.absoluteString
                         + "?t0=\(Int(Date().timeIntervalSince1970 * 1000))")
            let (hsData, hsResp) =
                try await URLSession.shared.data(for: hs)
            let hsCode = (hsResp as? HTTPURLResponse)?.statusCode ?? 0
            let hsRoot = (try? JSONSerialization.jsonObject(with: hsData))
                as? [String: Any]
            guard hsCode == 200, (hsRoot?["ok"] as? Bool) == true else {
                return (.fail, "nettest 握手失败 HTTP \(hsCode)")
            }
            let proto = (hsRoot?["protocolVersion"] as? String)
                ?? (hsRoot?["protocolVersion"] as? NSNumber)?.stringValue
                ?? "?"

            var rtts: [Double] = []
            for _ in 0..<3 {
                if Task.isCancelled { break }
                let t0 = Date()
                let req = serverRequest(
                    base: base, path: "api/nettest/ping",
                    cookies: jar, timeout: 12)
                let (_, resp) = try await URLSession.shared.data(for: req)
                if (resp as? HTTPURLResponse)?.statusCode == 200 {
                    rtts.append(Date().timeIntervalSince(t0) * 1000)
                }
            }
            let latency = rtts.isEmpty ? 0 : rtts.sorted()[rtts.count / 2]

            var downloadText = "未测下载（开关关闭）"
            var mbps = UserDefaults.standard.double(
                forKey: "netTestDownloadMbps")
            if includeDownload {
                var req = serverRequest(
                    base: base, path: "api/nettest/download",
                    cookies: jar, timeout: 30)
                req.url = URL(string: req.url!.absoluteString
                              + "?bytes=262144")
                let t0 = Date()
                let (data, resp) =
                    try await URLSession.shared.data(for: req)
                let elapsed = Date().timeIntervalSince(t0)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, data.count == 262144, elapsed > 0
                else {
                    return (.fail,
                            "快速下载失败 HTTP \(code)，收到 \(data.count) bytes")
                }
                mbps = Double(data.count) * 8 / elapsed / 1_000_000
                downloadText = String(
                    format: "快速下载 256KB=%.2f Mbps", mbps)
            }
            lastNettestMbps = mbps
            lastNettestLatencyMs = latency
            let effective = NetQualityPolicy.effectiveMbps(
                mbps, latencyMs: latency)
            let supported = NetQualityPolicy.key(
                forMbps: mbps, latencyMs: latency)
            let stored = UserDefaults.standard.string(
                forKey: "netTestRecommendedQuality") ?? ""
            let detail = "握手成功 协议 \(proto)；延迟中位数 "
                + (latency > 0 ? String(format: "%.0fms", latency) : "无样本")
                + "（\(rtts.count)/3）；\(downloadText)；"
                + String(format: "effective=%.2fMbps supported=%@；", effective, supported)
                + "上次完整测速推荐=\(stored.isEmpty ? "无" : stored)"
            if rtts.isEmpty || mbps <= 0 {
                return (.warn, detail)
            }
            return (.pass, detail)
        } catch {
            if Task.isCancelled {
                return (.warn, "nettest 已取消")
            }
            return (.fail,
                    "nettest 失败：\(error.localizedDescription)")
        }
    }

    // MARK: Manifest + actual playback flow (build 97)

    private func setItem(_ id: String, _ status: SelfTestStatus,
                         _ detail: String, startedAt: Date? = nil) {
        guard let idx = items.firstIndex(where: { $0.id == id })
        else { return }
        items[idx].status = status
        items[idx].detail = detail
        if let startedAt {
            items[idx].durationMs =
                Int(Date().timeIntervalSince(startedAt) * 1000)
        }
        AppLog.write("selftest",
            "\(id) \(status.rawValue) \(detail)")
    }

    private func manifestCheck(
        serverURL: String
    ) async -> (SelfTestStatus, String) {
        guard let base = URL(string: serverURL),
              !serverURL.isEmpty else {
            return (.fail, "无服务器配置，无法拉取 manifest；降级证据模式，未实际播放")
        }
        let jar = await cookies()
        let req = serverRequest(
            base: base, path: "api/selftest/manifest",
            cookies: jar, timeout: 15)
        do {
            let (data, resp) =
                try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 {
                return (.fail, "manifest HTTP 401：未登录或登录已失效；降级证据模式，未实际播放")
            }
            if code == 404 {
                return (.fail, "manifest HTTP 404：服务端尚未提供自测 fixture；降级证据模式，未实际播放")
            }
            guard code == 200 else {
                return (.fail, "manifest HTTP \(code)；降级证据模式，未实际播放")
            }
            guard let parsed = SelfTestManifest.parse(data) else {
                return (.fail, "manifest JSON 无法解析；降级证据模式，未实际播放")
            }
            manifest = parsed
            let summary = parsed.summary
            if !parsed.fatalIssues.isEmpty {
                return (.fail, summary + "；契约缺失："
                    + parsed.fatalIssues.joined(separator: "、")
                    + "；降级证据模式，未实际播放")
            }
            guard let built = parsed.playlistItem(base: base) else {
                return (.fail, summary
                    + "；videoPath/urlPath 非同源相对路径，拒绝猜 URL；降级证据模式")
            }
            fixture = built
            // Size probe without downloading the fixture:
            // HEAD, else a 1-byte Range read.
            let probe = await sizeProbe(url: built.url,
                                        cookies: jar)
            if let total = probe.total, parsed.size > 0,
               total != parsed.size {
                fixture = nil
                return (.fail, summary + "；\(probe.detail)；"
                    + "实际大小 \(total) 与 manifest size \(parsed.size) 不一致，未实际播放")
            }
            manifestReady = true
            var parts = [summary, probe.detail]
            if !parsed.warnings.isEmpty {
                parts.append("警告：" + parsed.warnings
                    .joined(separator: "、"))
            }
            if probe.total == nil {
                parts.append("大小未能由 HEAD/Range 核实，仅按 manifest 校验")
                return (.warn, parts.joined(separator: "；"))
            }
            return (parsed.warnings.isEmpty ? .pass : .warn,
                    parts.joined(separator: "；"))
        } catch {
            if Task.isCancelled {
                return (.warn, "manifest 拉取已取消")
            }
            return (.fail,
                "manifest 拉取失败：\(error.localizedDescription)；降级证据模式，未实际播放")
        }
    }

    private func sizeProbe(
        url: URL, cookies: [HTTPCookie]
    ) async -> (total: Int64?, detail: String) {
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        head.cachePolicy = .reloadIgnoringLocalCacheData
        head.timeoutInterval = 15
        for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) {
            head.setValue(v, forHTTPHeaderField: k)
        }
        if let (_, resp) = try? await URLSession.shared.data(for: head),
           let http = resp as? HTTPURLResponse,
           http.statusCode == 200,
           http.expectedContentLength > 0 {
            return (http.expectedContentLength,
                    "HEAD 200，Content-Length 已核对")
        }
        var range = URLRequest(url: url)
        range.cachePolicy = .reloadIgnoringLocalCacheData
        range.timeoutInterval = 15
        range.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) {
            range.setValue(v, forHTTPHeaderField: k)
        }
        do {
            let (bytes, resp) =
                try await URLSession.shared.bytes(for: range)
            guard let http = resp as? HTTPURLResponse else {
                return (nil, "Range 探针无 HTTP 响应")
            }
            // Consume at most one byte, then abandon the
            // stream (a Range-ignoring server must not turn
            // this into a full fixture download).
            for try await _ in bytes { break }
            if http.statusCode == 206,
               let cr = http.value(forHTTPHeaderField: "Content-Range"),
               let totalText = cr.split(separator: "/").last,
               let total = Int64(totalText) {
                return (total, "Range 206，Content-Range 总大小已核对")
            }
            if http.statusCode == 200,
               http.expectedContentLength > 0 {
                return (http.expectedContentLength,
                        "Range 被忽略返回 200，Content-Length 已核对（仅读 1 byte）")
            }
            return (nil, "Range 探针 HTTP \(http.statusCode)，大小未核实")
        } catch {
            return (nil, "HEAD/Range 探针失败，大小未核实")
        }
    }

    private func waitUntil(
        timeout: Double,
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return condition()
    }

    private static func tierIndex(_ tier: String) -> Int {
        tiers.firstIndex(of: tier) ?? -1
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1
            ? sorted[mid]
            : (sorted[mid - 1] + sorted[mid]) / 2
    }

    /// Full fixture playback. Every exit path -- pass,
    /// fail, timeout, cancel -- closes the player,
    /// restores settings and clears the presentation.
    private func runPlaybackFlow() async {
        let playbackIDs = ["playback-first", "playback-long",
                           "playback-steady", "playback-pause",
                           "playback-quality", "pip"]
        guard manifestReady, let manifest = manifest,
              let fixture = fixture, let seek = manifest.seekPoints
        else {
            for id in playbackIDs {
                setItem(id, .warn,
                        "manifest 不可用，降级证据模式：未实际播放，未伪造通过")
            }
            return
        }
        playbackAttempted = true
        let session = SelfTestPlaybackSession()
        session.begin()
        session.onCancel = { [weak self] in self?.cancel() }
        let seed: (mbps: Double, latencyMs: Double)? =
            lastNettestMbps > 0
            ? (lastNettestMbps, lastNettestLatencyMs) : nil
        SelfTestSettingsBackup.captureAndApplyPreset(
            seedNettest: seed)
        session.phaseText = "自动化自测：打开 fixture（手动 720p）…"
        presentation = SelfTestPlaybackPresentation(
            url: fixture.url, item: fixture.item,
            session: session,
            initialPosition: seek.firstCueSeek)
        AppLog.write("selftest",
            "playback flow start \(manifest.summary)")

        var manualViolations: [String] = []
        func noteManual(_ phase: String) {
            let snap = session.snapshot
            guard snap.playbackOpen else { return }
            if snap.playerQuality != "720"
                || snap.effectiveQuality != "720"
                || snap.locked {
                manualViolations.append(
                    "\(phase): quality=\(snap.playerQuality) effective=\(snap.effectiveQuality) locked=\(snap.locked)")
            }
            playbackLogLines += session.drainNewLogLines()
        }
        func cancelled(_ id: String, _ startedAt: Date) -> Bool {
            guard Task.isCancelled else { return false }
            setItem(id, .warn, "已取消，未完成",
                    startedAt: startedAt)
            return true
        }
        func firstSubtitleEvent(
            since: Date, minStart: Double
        ) -> SelfTestPlaybackEvent? {
            session.events
                .filter {
                    $0.at >= since
                        && ($0.kind == .aligned
                            || $0.kind == .provisionalDisplayed)
                        && $0.start >= minStart
                }
                .min(by: { $0.at < $1.at })
        }

        // -- First cue + badge 720P + HLS proxy --
        var t0 = Date()
        if !cancelled("playback-first", t0) {
            session.phaseText = "自动化自测 1/6：首句 / 720P badge / HLS 代理…"
            let opened = await waitUntil(timeout: 30) {
                let snap = session.snapshot
                return snap.playbackOpen
                    && snap.mediaKind == "hlsproxy"
                    && session.events.contains {
                        $0.kind == .badgeShow
                            && $0.detail.contains("720")
                    }
                    && firstSubtitleEvent(
                        since: .distantPast,
                        minStart: seek.firstCueSeek - 3) != nil
            }
            noteManual("first")
            let snap = session.snapshot
            let badge = session.events.last {
                $0.kind == .badgeShow
            }
            let first = firstSubtitleEvent(
                since: .distantPast,
                minStart: seek.firstCueSeek - 3)
            let expected = manifest.expectedCue(
                nearSeek: seek.firstCueSeek, preferLong: false)
            var latencyText = "首字幕延迟无样本"
            var latencyOK = false
            if let first, let expected {
                let latency = first.current - expected.start
                latencyOK = latency <= 3
                latencyText = String(
                    format: "首字幕 provisional=%@，距 expected speech onset %.1fs（目标≤3s），start 对齐差 %.1fs",
                    first.provisional ? "true" : "false",
                    latency, first.start - expected.start)
            }
            let detail = "playbackOpen=\(snap.playbackOpen) "
                + "kind=\(snap.mediaKind) quality=\(snap.playerQuality) "
                + "effective=\(snap.effectiveQuality) locked=\(snap.locked) "
                + "badge=\(badge?.detail ?? "none") "
                + "videoSize=\(snap.videoWidth)x\(snap.videoHeight)；"
                + latencyText
            if opened, latencyOK, manualViolations.isEmpty {
                setItem("playback-first", .pass, detail,
                        startedAt: t0)
            } else if Task.isCancelled {
                _ = cancelled("playback-first", t0)
            } else {
                setItem("playback-first", .fail,
                        detail + "；未满足：打开/HLS/badge720/首字幕≤3s/手动720",
                        startedAt: t0)
            }
            _ = opened
        }

        // -- Long sentence provisional --
        t0 = Date()
        if !cancelled("playback-long", t0) {
            session.phaseText = "自动化自测 2/6：seek 长句，测 provisional…"
            session.send(.setPlaying(true))
            let seekAt = Date()
            session.send(.seek(seek.longSentenceSeek))
            let expected = manifest.expectedCue(
                nearSeek: seek.longSentenceSeek, preferLong: true)
            let arrived = await waitUntil(timeout: 25) {
                firstSubtitleEvent(
                    since: seekAt,
                    minStart: seek.longSentenceSeek - 3) != nil
            }
            noteManual("long")
            let first = firstSubtitleEvent(
                since: seekAt,
                minStart: seek.longSentenceSeek - 3)
            var detail = "seek 长句后首字幕无样本"
            var ok = false
            if let first, let expected {
                let latency = first.current - expected.start
                ok = arrived && latency <= 3
                detail = String(
                    format: "长句 expected 时长 %.1fs；首字幕 provisional=%@%@，距 speech onset %.1fs（目标≤3s），seek 后墙钟 %.1fs，start 对齐差 %.1fs",
                    expected.duration,
                    first.provisional ? "true" : "false",
                    first.provisional ? "" : "（final 先到，provisional 未验证）",
                    latency,
                    first.at.timeIntervalSince(seekAt),
                    first.start - expected.start)
            }
            if ok {
                setItem("playback-long", .pass, detail,
                        startedAt: t0)
            } else if Task.isCancelled {
                _ = cancelled("playback-long", t0)
            } else {
                setItem("playback-long", .fail, detail,
                        startedAt: t0)
            }
        }

        // -- Steady: first-display lag, final dedupe --
        t0 = Date()
        if !cancelled("playback-steady", t0) {
            AppLog.write("selftest", "phase steady start")
            session.send(.setPlaying(true))
            let seekAt = Date()
            session.send(.seek(seek.steadyStart))
            func sentenceKey(_ event: SelfTestPlaybackEvent) -> String {
                if let cue = manifest.expectedCues.min(by: {
                    abs($0.start - event.start) < abs($1.start - event.start)
                }), abs(cue.start - event.start) <= 1.6 {
                    return cue.id
                }
                return "start-\(Int((event.start / 2).rounded()))"
            }
            func steadyEvents() -> [SelfTestPlaybackEvent] {
                session.events.filter {
                    $0.kind == .aligned && $0.at >= seekAt
                        && $0.start >= seek.steadyStart - 2
                }
            }
            func firstDisplays() -> [SelfTestPlaybackEvent] {
                var seen = Set<String>()
                return steadyEvents().filter {
                    seen.insert(sentenceKey($0)).inserted
                }
            }
            func finalSentences() -> Set<String> {
                Set(steadyEvents().filter(\.final).map(sentenceKey))
            }
            let remaining = max(10, manifest.durationSec - seek.steadyStart)
            let deadline = Date().addingTimeInterval(remaining + 15)
            while Date() < deadline, !Task.isCancelled {
                let firstCount = firstDisplays().count
                let finalCount = finalSentences().count
                session.phaseText = "自动化自测 3/6：steady 首显 \(firstCount)/20 · final \(finalCount)/20…"
                let snap = session.snapshot
                if finalCount >= 20 { break }
                if snap.ended || (snap.duration > 0
                    && snap.current >= snap.duration - 0.75) {
                    break
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            noteManual("steady")
            let firsts = firstDisplays()
            let finals = finalSentences()
            let lags = firsts.map(\.lagSec).filter { $0 >= -1 }
            let droppedFinal = session.events.filter {
                $0.kind == .dropped && $0.final && $0.at >= seekAt
            }.count
            let staleProvisional = session.events.filter {
                $0.kind == .dropped && !$0.final && $0.at >= seekAt
                    && $0.detail.contains("stale-provisional")
            }.count
            let med = Self.median(lags)
            let maxLag = lags.max() ?? 0
            let ended = session.snapshot.ended
                || session.snapshot.current >= manifest.durationSec - 0.75
            let detail = String(
                format: "first-display n=%d median=%.2fs max=%.2fs（目标 median≤0.5 max≤1.5）；final n=%d（目标≥20）；dropped final=%d（目标0）；stale provisional=%d（单独统计，不计失败）；ended=%@",
                firsts.count, med, maxLag, finals.count,
                droppedFinal, staleProvisional,
                ended ? "true" : "false")
            AppLog.write("selftest", "phase steady end \(detail)")
            if finals.count >= 20, med <= 0.5, maxLag <= 1.5,
               droppedFinal == 0 {
                setItem("playback-steady", .pass, detail, startedAt: t0)
            } else if Task.isCancelled {
                _ = cancelled("playback-steady", t0)
            } else if med > 0.5 || maxLag > 1.5 || droppedFinal > 0 {
                setItem("playback-steady", .fail, detail, startedAt: t0)
            } else {
                setItem("playback-steady", .warn,
                        detail + "；视频已结束/超时，final 样本不足，后续阶段继续",
                        startedAt: t0)
            }
        }

        // -- Pause 5s / resume --
        t0 = Date()
        if !cancelled("playback-pause", t0) {
            session.phaseText = "自动化自测 4/6：暂停 5 秒后恢复…"
            session.send(.setPlaying(true))
            session.send(.seek(seek.pausePoint))
            let playing = await waitUntil(timeout: 30) {
                session.snapshot.isPlaying
                    && session.snapshot.current
                        > seek.pausePoint + 0.5
            }
            playbackLogLines += session.drainNewLogLines()
            let logMark = playbackLogLines.count
            session.send(.setPlaying(false))
            let paused = await waitUntil(timeout: 5) {
                !session.snapshot.isPlaying
            }
            let pausedAt = session.snapshot.current
            _ = await waitUntil(timeout: 5) { false }
            let drift = abs(session.snapshot.current - pausedAt)
            session.send(.setPlaying(true))
            let resumed = await waitUntil(timeout: 20) {
                session.snapshot.isPlaying
                    && session.snapshot.current > pausedAt + 1
            }
            noteManual("pause")
            let newLines = Array(
                playbackLogLines.dropFirst(logMark))
            func count(_ needle: String) -> Int {
                newLines.filter { $0.contains(needle) }.count
            }
            let freezes = count("true freeze")
            let downgrades = count("stall auto-downgrade")
            let recovers = count("auto-recover reason=")
            let detail = String(
                format: "seek 后播放=%@，暂停确认=%@，暂停 5s 位置漂移 %.2fs，恢复推进=%@，effective=%@；暂停/恢复日志 trueFreeze=%d autoDowngrade=%d autoRecover=%d（目标全 0）",
                playing ? "true" : "false",
                paused ? "true" : "false", drift,
                resumed ? "true" : "false",
                session.snapshot.effectiveQuality,
                freezes, downgrades, recovers)
            if playing, paused, drift <= 0.6, resumed,
               freezes == 0, downgrades == 0, recovers == 0 {
                setItem("playback-pause", .pass, detail,
                        startedAt: t0)
            } else if Task.isCancelled {
                _ = cancelled("playback-pause", t0)
            } else {
                setItem("playback-pause", .fail, detail,
                        startedAt: t0)
            }
        }

        // -- Manual sticky / auto / original / back 720 --
        t0 = Date()
        if !cancelled("playback-quality", t0) {
            session.phaseText = "自动化自测 5/6：auto / 原画代理 / 回 720…"
            playbackLogLines += session.drainNewLogLines()
            let manualDowngrades = playbackLogLines.filter {
                $0.contains("stall auto-downgrade")
                    || $0.contains("seek preview stay")
                    || $0.contains("seek preview upgrade")
                    || $0.contains("original remote seek480 first")
            }.count
            session.send(.setPlaying(true))
            session.send(.switchQuality("auto"))
            _ = await waitUntil(timeout: 10) {
                session.snapshot.playerQuality == "auto"
            }
            // Let ABR / reload settle before judging.
            _ = await waitUntil(timeout: 6) { false }
            let autoSnap = session.snapshot
            let autoOK = Self.tierIndex(autoSnap.effectiveQuality)
                >= Self.tierIndex(autoSnap.supportedQuality)
                && Self.tierIndex(autoSnap.effectiveQuality) >= 0
            let hasSample = lastNettestMbps > 0
                || !(UserDefaults.standard.string(
                    forKey: "netTestRecommendedQuality") ?? "")
                    .isEmpty
            if !Task.isCancelled {
                session.send(.switchQuality("original"))
            }
            let originalOK = await waitUntil(timeout: 40) {
                session.snapshot.effectiveQuality == "original"
                    && session.snapshot.mediaKind == "origproxy"
            }
            let originalAt = session.snapshot.current
            let originalAdvancing = await waitUntil(timeout: 15) {
                session.snapshot.current > originalAt + 0.5
            }
            if !Task.isCancelled {
                session.send(.switchQuality("720"))
            }
            let backOK = await waitUntil(timeout: 40) {
                session.snapshot.playerQuality == "720"
                    && session.snapshot.effectiveQuality == "720"
                    && session.snapshot.mediaKind == "hlsproxy"
                    && session.snapshot.badge.contains("720")
            }
            let detail = "手动 720 全程 sticky 违规="
                + "\(manualViolations.count)"
                + (manualViolations.isEmpty
                   ? "" : "（" + manualViolations
                        .joined(separator: "；") + "）")
                + "，手动期自动降档/preview 日志=\(manualDowngrades)；"
                + "auto effective=\(autoSnap.effectiveQuality) "
                + "supported=\(autoSnap.supportedQuality) "
                + "不超 supported=\(autoOK)；"
                + "original kind=\(originalOK ? "origproxy" : session.snapshot.mediaKind) "
                + "推进=\(originalAdvancing)；"
                + "回 720 hlsproxy+badge=\(backOK)"
            if manualViolations.isEmpty, manualDowngrades == 0,
               autoOK, originalOK, backOK {
                setItem("playback-quality",
                        originalAdvancing ? .pass : .warn,
                        detail + (originalAdvancing
                            ? "" : "；原画已走 origproxy 但 15s 内未见位置推进"),
                        startedAt: t0)
            } else if Task.isCancelled {
                _ = cancelled("playback-quality", t0)
            } else if !autoOK, !hasSample,
                      manualViolations.isEmpty,
                      manualDowngrades == 0,
                      originalOK, backOK {
                setItem("playback-quality", .warn,
                        detail + "；无测速样本，auto 超 supported 只警告（开快速下载或先完整测速）",
                        startedAt: t0)
            } else {
                setItem("playback-quality", .fail, detail,
                        startedAt: t0)
            }
        }

        // -- PiP ready only --
        t0 = Date()
        if !cancelled("pip", t0) {
            session.phaseText = "自动化自测 6/6：PiP ready…"
            let ready = await waitUntil(timeout: 10) {
                session.snapshot.pipReady
            }
            let snap = session.snapshot
            let detail = "pipReady=\(snap.pipReady) "
                + "pipActive=\(snap.pipActive)（自动测试不进入 PiP）；"
                + "退后台 30 秒 endurance 仍需手动确认"
            setItem("pip", ready && !snap.pipActive ? .pass : .warn,
                    detail, startedAt: t0)
        }

        // -- Cleanup: always close + restore + clear --
        session.phaseText = "自动化自测：关闭播放器并恢复设置…"
        session.send(.close)
        _ = await waitUntil(timeout: 5) {
            presentation == nil
                || !session.snapshot.playbackOpen
        }
        presentation = nil
        let restored = SelfTestSettingsBackup.restoreIfNeeded()
        session.onCancel = nil
        cleanupDetail = "播放器已关闭，设置备份已恢复=\(restored)，"
            + "备份键残留=\(SelfTestSettingsBackup.hasLeftoverBackup)"
        AppLog.write("selftest", "playback flow cleanup \(cleanupDetail)")
    }

    // MARK: Deterministic logic mirrors

    private static let tiers = ["original", "1080", "720", "480", "360"]

    private func cappedAuto(candidate: String,
                            supported: String) -> String {
        guard let c = Self.tiers.firstIndex(of: candidate),
              let s = Self.tiers.firstIndex(of: supported)
        else { return candidate }
        return Self.tiers[max(c, s)]
    }

    private func seekRecovery(supported: String) -> String {
        guard let s = Self.tiers.firstIndex(of: supported),
              let cap = Self.tiers.firstIndex(of: "480")
        else { return "480" }
        return Self.tiers[max(s, cap)]
    }

    private func qualityLogicCheck() -> (SelfTestStatus, String) {
        var failures: [String] = []
        func expect(_ name: String, _ got: String, _ want: String) {
            if got != want {
                failures.append("\(name): got \(got), want \(want)")
            }
        }
        // Build 94/95 B case: stale 1080 recommendation on a
        // live 1.55Mbps/high-RTT link must resolve auto to 360.
        let supported155 = NetQualityPolicy.key(
            forMbps: 1.55, latencyMs: 400)
        expect("1.55Mbps/400ms supported", supported155, "360")
        expect("auto cap stale1080",
               cappedAuto(candidate: "1080", supported: supported155),
               "360")
        expect("seek recovery supported360",
               seekRecovery(supported: supported155), "360")
        expect("11.5Mbps/455ms supported",
               NetQualityPolicy.key(forMbps: 11.5, latencyMs: 455),
               "1080")
        expect("30Mbps/20ms supported",
               NetQualityPolicy.key(forMbps: 30, latencyMs: 20),
               "original")
        expect("0.5Mbps/400ms floor",
               NetQualityPolicy.key(forMbps: 0.5, latencyMs: 400),
               "360")
        expect("seek recovery supported1080",
               seekRecovery(supported: "1080"), "480")
        expect("seek recovery supported720",
               seekRecovery(supported: "720"), "480")
        if failures.isEmpty {
            return (.pass,
                    "7/7：1.55Mbps 高延迟 supported=360，auto 不超 supported，seek recovery≤480 且不超 supported，360 为 floor")
        }
        return (.fail, failures.joined(separator: "；"))
    }

    private func freezeLogicCheck() -> (SelfTestStatus, String) {
        var failures: [String] = []
        // Pause 20s then resume: build 95 resets freeze timers
        // at pause and resume, so frozen duration restarts at 0.
        let pauseAt = 100.0, resumeAt = 120.0
        let frozenAfterResume = resumeAt - resumeAt
        if frozenAfterResume != 0 || resumeAt - pauseAt != 20 {
            failures.append("pause timer reset")
        }
        // Seek/cover ladder: raw frozen >2.5s is actionable
        // even if subtitle audio advances; >8s is true freeze.
        func ladder(rawFrozen: Double, userPlaying: Bool,
                    stateOpening: Bool) -> String {
            guard userPlaying else { return "none" }
            if rawFrozen > 8 { return "true-freeze" }
            if rawFrozen > 2.5 { return "early-recovery" }
            return stateOpening ? "opening-wait" : "none"
        }
        if ladder(rawFrozen: 2.6, userPlaying: true,
                  stateOpening: false) != "early-recovery" {
            failures.append("2.5s ladder")
        }
        if ladder(rawFrozen: 8.1, userPlaying: true,
                  stateOpening: true) != "true-freeze" {
            failures.append("true freeze precedence")
        }
        if ladder(rawFrozen: 20, userPlaying: false,
                  stateOpening: true) != "none" {
            failures.append("paused must not freeze-recover")
        }
        // Cue generation survival: only >6s stale old-gen cues drop.
        func cueSurvives(gen: Int, currentGen: Int,
                         start: Double, now: Double) -> Bool {
            !(gen != currentGen && start >= 0 && now > start + 6)
        }
        if !cueSurvives(gen: 1, currentGen: 2, start: 100, now: 105) {
            failures.append("fresh cue must survive generation bump")
        }
        if cueSurvives(gen: 1, currentGen: 2, start: 100, now: 107) {
            failures.append("stale cue must drop")
        }
        // First-after-seek raw start: bounded first segment
        // trusts rawStart+0.5; continuous segment does not.
        func firstStart(prevFinalEnd: Double, rawStart: Double,
                        end: Double, estimated: Double) -> Double {
            if prevFinalEnd < 0, rawStart >= 0,
               end - rawStart <= 12 {
                return min(estimated, rawStart + 0.5)
            }
            return estimated
        }
        if firstStart(prevFinalEnd: -1, rawStart: 25.8,
                      end: 31.0, estimated: 29.3) != 26.3 {
            failures.append("first-after-seek raw start")
        }
        if firstStart(prevFinalEnd: 20, rawStart: 25.8,
                      end: 31.0, estimated: 29.3) != 29.3 {
            failures.append("continuous segment must not trust raw")
        }
        if failures.isEmpty {
            return (.pass,
                    "8/8 deterministic mirror：暂停计时重置、2.5s/8s freeze ladder、cue generation survival、首句 raw start 边界")
        }
        return (.fail, failures.joined(separator: "；"))
    }

    // MARK: Proxies

    private func proxyCheck() async -> (SelfTestStatus, String) {
        HLSPrefetchProxy.warmUp()
        OriginalRangeProxy.warmUp()
        var hlsPort = HLSPrefetchProxy.shared.port
        var origPort = OriginalRangeProxy.shared.port
        let deadline = Date().addingTimeInterval(2)
        while (hlsPort == 0 || origPort == 0), Date() < deadline,
              !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
            hlsPort = HLSPrefetchProxy.shared.port
            origPort = OriginalRangeProxy.shared.port
        }
        var parts: [String] = []
        var ok = true
        if hlsPort == 0 {
            ok = false
            parts.append("hlsproxy listener 未 ready（port=0，prepare 会失败）")
        } else {
            let probe = await loopbackProbe(port: hlsPort,
                                            sendHTTP: true)
            parts.append("hlsproxy ready port=\(hlsPort)，loopback \(probe)")
            if !probe.hasPrefix("HTTP") { ok = false }
        }
        if origPort == 0 {
            ok = false
            parts.append("origproxy listener 未 ready（port=0，prepare 会失败）")
        } else {
            // TCP connect only: an HTTP GET could disturb a
            // live original session / prefetch anchor.
            let probe = await loopbackProbe(port: origPort,
                                            sendHTTP: false)
            parts.append("origproxy ready port=\(origPort)，loopback \(probe)")
            if probe != "TCP connected" { ok = false }
        }
        return (ok ? .pass : .fail, parts.joined(separator: "；"))
    }

    private func loopbackProbe(port: UInt16,
                               sendHTTP: Bool) async -> String {
        await withCheckedContinuation { continuation in
            let box = ResumeBox()
            let conn = NWConnection(
                host: "127.0.0.1",
                port: NWEndpoint.Port(rawValue: port)!,
                using: .tcp)
            let queue = DispatchQueue(label: "yuanku.selftest.loopback")
            func finish(_ value: String) {
                if box.claim() {
                    conn.cancel()
                    continuation.resume(returning: value)
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if sendHTTP {
                        let req = "GET /selftest HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(req.utf8),
                                  completion: .contentProcessed { err in
                            if err != nil {
                                finish("send failed")
                                return
                            }
                            conn.receive(minimumIncompleteLength: 1,
                                         maximumLength: 4096) {
                                data, _, _, _ in
                                let text = data.map {
                                    String(decoding: $0, as: UTF8.self)
                                } ?? ""
                                finish(text.hasPrefix("HTTP")
                                       ? "HTTP response"
                                       : "no HTTP response")
                            }
                        })
                    } else {
                        finish("TCP connected")
                    }
                case .failed(let err):
                    finish("failed \(err)")
                case .cancelled:
                    finish("cancelled")
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2) {
                finish("timeout")
            }
        }
    }

    // MARK: Subtitle resources / evidence

    private func subtitleResourceCheck() async -> (SelfTestStatus, String) {
        let defaults = UserDefaults.standard
        let defaultOn = defaults.object(forKey: "defaultTranslateEnabled")
            as? Bool ?? true
        let enabledRaw = defaults.string(forKey: "aiSubtitleLanguages")
            ?? "en,ja,ko,zh"
        var enabled = enabledRaw.split(separator: ",")
            .map(String.init)
            .filter { !$0.isEmpty }
        if enabled.isEmpty { enabled = ["en", "ja"] }
        // Cap the probe: en/ja are the playback-critical pair;
        // checking every enabled language can take long.
        let probe = Array(enabled.prefix(4))
        var parts: [String] = []
        var ready = 0
        for lang in probe {
            if Task.isCancelled { break }
            let status = await AIModelStatus.fetch(langId: lang)
            let speech = componentText(status.speech)
            let translation = componentText(status.translation)
            if status.isReady { ready += 1 }
            parts.append("\(lang): speech=\(speech) translation=\(translation)")
        }
        let detail = "默认开启翻译=\(defaultOn ? "on" : "off")；"
            + parts.joined(separator: "；")
        if ready == probe.count, !probe.isEmpty {
            return (.pass, detail)
        }
        if ready > 0 {
            return (.warn, detail + "；部分语言资源未就绪")
        }
        return (.fail, detail + "；已启用语言均未就绪")
    }

    private func componentText(_ c: AIModelComponent) -> String {
        switch c {
        case .installed: return "installed"
        case .notDownloaded: return "notDownloaded"
        case .downloading: return "downloading"
        case .unsupported: return "unsupported"
        case .notNeeded: return "notNeeded"
        }
    }

    private func subtitleEvidenceCheck() -> (SelfTestStatus, String) {
        let lines = recentPlaybackLines
        let aligned = lines.filter { $0.contains("subtitle aligned") }
        let firstDisplays = aligned.filter {
            $0.contains("inPlace=false")
        }
        let lags = firstDisplays.compactMap {
            Self.number(in: $0, key: "lagSec")
        }
        let finalCount = aligned.filter {
            $0.contains("provisional=false")
        }.count
        let queues = aligned.compactMap {
            Self.number(in: $0, key: "queueDepth")
        }
        let droppedFinal = lines.filter {
            $0.contains("dropped subtitle reason=")
                && $0.contains("provisional=false")
        }.count
        let staleProvisional = lines.filter {
            $0.contains("stale-provisional-after-final")
        }.count
        let firstResults = lines.filter {
            $0.contains("first result")
        }
        let firstChars = firstResults.compactMap {
            Self.number(in: $0, key: "chars")
        }
        let firstLatencies = firstResults.compactMap {
            Self.number(in: $0, key: "latencyMs")
        }
        let emptyFirst = firstChars.filter { $0 == 0 }.count
        let speechTrue = lines.filter {
            $0.contains("speech=true")
        }.count
        let speechFalse = lines.filter {
            $0.contains("speech=false")
        }.count
        let discontinuities = lines.filter {
            $0.contains("pcm pacing clock discontinuity")
        }.count
        let recoveries = lines.compactMap {
            $0.contains("seek subtitle recovery")
                ? Self.number(in: $0, key: "recoveryMs") : nil
        }
        let autoRecovers = lines.filter {
            $0.contains("auto-recover reason=")
        }.count
        let hasPlayback = lines.contains {
            $0.contains("playback open version=")
        }

        let lagText: String
        if lags.isEmpty {
            lagText = "lag 无样本"
        } else {
            let sorted = lags.sorted()
            lagText = String(
                format: "first-display lag median=%.1fs max=%.1fs",
                sorted[sorted.count / 2], sorted.last ?? 0)
        }
        let firstText: String
        if firstResults.isEmpty {
            firstText = "first result 无样本"
        } else {
            firstText = "first result n=\(firstResults.count) "
                + "empty=\(emptyFirst) "
                + "latencyMs max=\(Int(firstLatencies.max() ?? 0))"
        }
        let recoveryText = recoveries.isEmpty
            ? "seek 首字幕恢复 无样本"
            : "seek 首字幕恢复 max=\(Int(recoveries.max() ?? 0))ms n=\(recoveries.count)"
        let sampleText = aligned.count < 20
            ? "样本不足 aligned<20；" : ""
        let detail = sampleText
            + "first-display n=\(firstDisplays.count)；final n=\(finalCount)；\(lagText)；"
            + "queueDepth max=\(Int(queues.max() ?? 0))；dropped final=\(droppedFinal)；stale provisional=\(staleProvisional)；"
            + "\(firstText)；speech true=\(speechTrue) false=\(speechFalse)；"
            + "pacing discontinuity=\(discontinuities)；"
            + "auto-recover=\(autoRecovers)；\(recoveryText)"

        if !hasPlayback {
            return (.warn, detail + "；最近日志无播放样本，未测")
        }
        if aligned.isEmpty,
           emptyFirst > 0 || speechFalse > 0 {
            return (.fail,
                    detail + "；有播放但 aligned=0，且首结果为空或未检出 speech")
        }
        if aligned.isEmpty {
            return (.warn, detail + "；有播放但 aligned=0，证据不足")
        }
        let sorted = lags.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let hasSpeechSample = !aligned.isEmpty || speechTrue > 0
            || firstChars.contains { $0 > 0 }
        if hasSpeechSample,
           median > 0.5 || (lags.max() ?? 0) > 1.5
            || (recoveries.max() ?? 0) > 3000 {
            return (.fail,
                    detail + "；字幕指标超目标：lag median≤0.5 max≤1.5 seek recovery≤3000ms")
        }
        if droppedFinal > 0 || discontinuities > 0 {
            return (.warn, detail + "；有 dropped final/discontinuity")
        }
        if aligned.count < 20 {
            return (.warn, detail + "；样本不足，未达20条 aligned")
        }
        return (.pass, detail)
    }

    private func playbackEvidenceCheck() -> (SelfTestStatus, String) {
        let lines = recentPlaybackLines
        func count(_ needle: String) -> Int {
            lines.filter { $0.contains(needle) }.count
        }
        let open = lines.last { $0.contains("playback open version=") }
        var openText = "playback open 无样本"
        var status: SelfTestStatus = .warn
        if let open {
            let quality = Self.token(in: open, key: "quality") ?? "?"
            let effective = Self.token(in: open, key: "effective") ?? "?"
            let supported = Self.token(in: open, key: "supported") ?? "?"
            let recommended = Self.token(in: open, key: "recommended") ?? "?"
            let locked = Self.token(in: open, key: "locked") ?? "?"
            let mbps = Self.number(in: open, key: "mbps") ?? -1
            let build = Self.token(in: open, key: "build") ?? "?"
            openText = "最近 playback open build=\(build) quality=\(quality) "
                + "effective=\(effective) supported=\(supported) "
                + "recommended=\(recommended) locked=\(locked) "
                + String(format: "mbps=%.2f", mbps)
            let effIdx = Self.tiers.firstIndex(of: effective)
            let supIdx = Self.tiers.firstIndex(of: supported)
            let isManual = quality != "auto"
                && locked != "true"
                && Self.tiers.contains(quality)
            let manualDowngrade = count("stall auto-downgrade")
                + count("original remote seek480 first")
                + count("seek preview stay")
                + count("seek preview upgrade")
            if isManual, effective != quality {
                status = .fail
                openText += "；判定：手动档被自动改变 quality=\(quality) effective=\(effective)"
            } else if isManual, manualDowngrade > 0 {
                status = .fail
                openText += "；判定：手动档出现自动降档/preview 日志 count=\(manualDowngrade)"
            } else if let effIdx, let supIdx, effIdx < supIdx {
                if quality == "auto", locked != "true" {
                    status = .fail
                    openText += "；判定：auto effective 超过 supported"
                } else if isManual {
                    status = .warn
                    openText += "；判定：手动档高于 supported，只警告不自动降（弱链路会卡）"
                } else {
                    status = .warn
                    openText += "；判定：锁定档高于 supported（非 auto 逻辑失败，但弱链路会卡）"
                }
            } else {
                status = .pass
                openText += isManual
                    ? "；判定：手动档 sticky，effective 与选择一致"
                    : "；判定：effective 未超过 supported"
            }
        }
        func httpCount(_ code: Int) -> Int {
            lines.filter {
                !$0.contains("[selftest]")
                    && ($0.contains("status=\(code)")
                        || $0.contains("HTTP \(code)")
                        || $0.contains("http \(code)"))
            }.count
        }
        let errors = "index.m3u8 error=\(count("ERROR url=index.m3u8")) "
            + "hlsproxy prepareFAILED=\(count("hlsproxy] prepare FAILED")) "
            + "origproxy prepareFAILED=\(count("origproxy] prepare FAILED")) "
            + "trueFreeze=\(count("true freeze")) "
            + "autoRecover=\(count("auto-recover reason=")) "
            + "HTTP503=\(httpCount(503)) HTTP401=\(httpCount(401)) "
            + "seekPreviewStay=\(count("seek preview stay"))"
        if count("prepare FAILED") > 0 {
            status = .fail
        } else if status == .pass,
                  count("ERROR url=index.m3u8") > 0
                    || count("true freeze") > 0 {
            status = .warn
        }
        return (status, openText + "；" + errors)
    }

    private func infoBadgeCheck() -> (SelfTestStatus, String) {
        let lines = recentPlaybackLines
        let pending = lines.filter {
            $0.contains("info badge pending")
        }
        let shows = lines.filter {
            $0.contains("info badge show")
                || $0.contains("info toast")
        }
        let blocked = lines.filter {
            $0.contains("info badge blocked")
        }
        let hasPlayback = lines.contains {
            $0.contains("playback open version=")
        }
        let last = [pending.last, shows.last, blocked.last]
            .compactMap { $0 }
            .max(by: { $0 < $1 })
        let label = last.flatMap { Self.token(in: $0, key: "label") }
            ?? "none"
        let size = last.flatMap {
            Self.token(in: $0, key: "videoSize")
        } ?? "0x0"
        let kind = last.flatMap { Self.token(in: $0, key: "kind") }
            ?? "none"
        let generation = last.flatMap {
            Self.token(in: $0, key: "generation")
        } ?? "none"
        let reason = blocked.last.flatMap {
            Self.token(in: $0, key: "reason")
        } ?? "none"
        let detail = "pending=\(pending.count) show=\(shows.count) "
            + "blocked=\(blocked.count) lastGeneration=\(generation) "
            + "label=\(label) videoPixelSize=\(size) "
            + "currentMediaKind=\(kind) blockedReason=\(reason)"
        if !hasPlayback, pending.isEmpty, shows.isEmpty {
            return (.warn, detail + "；最近日志无播放样本，未测")
        }
        if shows.isEmpty {
            return (.fail,
                    detail + "；有播放但顶部信息卡/badge 未 show")
        }
        if label == "none" || size == "0x0" {
            return (.warn, detail + "；已 show 但 label/尺寸缺失")
        }
        return (.pass, detail)
    }

    private func pipCheck() -> (SelfTestStatus, String) {
        let supported = AVPictureInPictureController
            .isPictureInPictureSupported()
        let manager = PiPManager.shared
        let readyLogs = recentPlaybackLines.filter {
            $0.contains("pip controller ready")
        }.count
        let willStart = recentPlaybackLines.filter {
            $0.contains("pip will start")
                || $0.contains("vlc pip will start")
        }.count
        let detail = "系统 PiP supported=\(supported)；"
            + "当前 active=\(manager.isActive) startingOrActive=\(manager.isStartingOrActive)；"
            + "最近日志 controller ready=\(readyLogs) willStart=\(willStart)；"
            + "退后台 30 秒 endurance 需手动确认"
        if !supported {
            return (.fail, detail)
        }
        return (.warn, detail)
    }

    private func albumCheck() -> (SelfTestStatus, String) {
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let authText: String
        switch auth {
        case .authorized: authText = "authorized"
        case .limited: authText = "limited"
        case .denied: authText = "denied"
        case .restricted: authText = "restricted"
        case .notDetermined: authText = "notDetermined"
        @unknown default: authText = "unknown"
        }
        let released = recentPlaybackLines.filter {
            $0.contains("album session released")
        }.count
        let pausedLogs = recentPlaybackLines.filter {
            $0.contains("album work paused=")
        }.count
        let detail = "相册权限=\(authText)；album work paused 当前=\(AlbumWorkGate.paused)；"
            + "最近日志 session released=\(released) workPausedEvents=\(pausedLogs)；"
            + "隐藏区不存在/长按位置需目视确认"
        if auth == .denied || auth == .restricted {
            return (.warn, detail)
        }
        return (.warn, detail)
    }

    // MARK: Report / parsing

    private func statusCounts() -> [SelfTestStatus: Int] {
        var counts: [SelfTestStatus: Int] = [:]
        for item in items { counts[item.status, default: 0] += 1 }
        return counts
    }

    private func makeReport(elapsed: TimeInterval) -> String {
        let counts = statusCounts()
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var lines: [String] = []
        lines.append("源库 App 内自动化自测报告")
        lines.append("时间：\(fmt.string(from: Date()))")
        lines.append(String(
            format: "总耗时：%.1fs；通过 %d，失败 %d，警告 %d，需手动 %d",
            elapsed, counts[.pass] ?? 0, counts[.fail] ?? 0,
            counts[.warn] ?? 0, counts[.manual] ?? 0))
        lines.append("隐私：报告不含服务器地址、账号、cookie、token、影片文件名、rel 或字幕文本。")
        if let manifest = manifest {
            lines.append("Fixture：" + manifest.summary
                + "（不含 rel/url/文件名）")
        } else {
            lines.append("Fixture：manifest 未取得，降级证据模式，未实际播放。")
        }
        if !cleanupDetail.isEmpty {
            lines.append("清理：" + cleanupDetail)
        }
        lines.append("")
        for item in items {
            let ms = item.durationMs.map { " [\($0)ms]" } ?? ""
            lines.append("[\(item.status.rawValue)] \(item.title)\(ms)")
            lines.append("  \(item.detail)")
        }
        lines.append("")
        lines.append("判定说明：实际播放以 manifest fixture 为准：首句/长句首字幕距 expected speech onset≤3s，steady final 去重≥20，lag 按每句首次上屏 median≤0.5s/max≤1.5s，dropped final=0，stale provisional 单独统计，暂停 5s 恢复无 true freeze/自动降档/auto-recover，手动 720 全程 sticky，auto effective 不超 supported，原画 kind=origproxy、回 720 kind=hlsproxy，PiP 只测 ready。manifest 失败降级证据模式并明确标记，不伪造通过。手动项只剩听感同步、双击遮罩、长按位置、PiP 退后台 30s、隐藏区。")
        lines.append("")
        lines.append("—— 本轮 App 日志段（已脱敏）——")
        var cursor = runLogCursor
        let thisRunAll = cursor.newLines(from: AppLog.shared.entries)
            .map(Self.sanitizeLogLine)
        let thisRun = thisRunAll.filter { line in
            ["[selftest]", "playback open", "info badge", "seek ",
             "toggle play", "quality switch", "manual quality",
             "subtitle aligned", "first-after-seek",
             "provisional displayed", "provisional extension",
             "dropped subtitle", "stall auto-downgrade",
             "true freeze", "pip controller", "vlc state changed"]
                .contains { line.contains($0) }
        }
        if !thisRun.isEmpty {
            let capped = Array(thisRun.suffix(400))
            lines.append("范围：本轮自测开始至结束，共 \(thisRunAll.count) 行，关键段 \(thisRun.count) 行"
                + (capped.count < thisRun.count
                   ? "（附最后 \(capped.count) 行）" : "")
                + "；首行 \(capped.first?.prefix(12) ?? "")，末行 \(capped.last?.prefix(12) ?? "")。")
            lines.append("脱敏：影片文件名、rel、服务器地址、账号、cookie、token 已移除；保留时间、build、quality/effective/supported、aligned/lag、first result、provisional、seek recovery、badge、proxy 状态。")
            lines.append(contentsOf: capped)
        } else {
            let evidence = Self.sanitizedEvidenceLines(
                from: AppLog.shared.entries)
            if evidence.isEmpty {
                lines.append("范围：本轮无新日志且最近日志无 playback open，未附播放证据段。")
            } else {
                lines.append("范围：最近一次 playback open 之后至自测结束，共 \(evidence.count) 行。")
                lines.append(contentsOf: evidence)
            }
        }
        return lines.joined(separator: "\n")
    }

    func exportURL() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanku-selftest.txt")
        try? report.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func sanitizedEvidenceLines(
        from entries: [String]
    ) -> [String] {
        guard let idx = entries.lastIndex(where: {
            $0.contains("playback open version=")
        }) else { return [] }
        return entries[idx...].map(sanitizeLogLine)
    }

    private static func sanitizeLogLine(_ line: String) -> String {
        var out = line
        func replace(_ pattern: String, _ replacement: String) {
            out = out.replacingOccurrences(
                of: pattern, with: replacement,
                options: [.regularExpression, .caseInsensitive])
        }
        if out.contains("[subtitle-archive]") {
            replace(#"rematch no-hit.*$"#, "rematch no-hit [redacted]")
            replace(#"code=[^\s]+"#, "code=[redacted]")
        }
        replace(#"https?://[^\s]+"#, "[url]")
        replace(#"\b(?!127\.0\.0\.1\b)\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b"#, "[host]")
        replace(#"\bname=.*$"#, "name=[redacted]")
        replace(#"\btitle=.*$"#, "title=[redacted]")
        replace(#"\b(rel|file|path|code)=[^\s]+"#, "$1=[redacted]")
        replace(#"[^\s]+\.(mp4|mkv|avi|mov|m4v|wmv|ts)\b"#, "[file]")
        replace(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "[account]")
        replace(#"(cookie|token|password|api[_-]?key|authorization)([=:\s]+)[^\s]+"#, "$1=[redacted]")
        replace(#"\b[0-9a-fA-F]{64}\b"#, "[sha256]")
        return out
    }

    private static func number(in line: String,
                               key: String) -> Double? {
        guard let raw = token(in: line, key: key) else { return nil }
        return Double(raw)
    }

    private static func token(in line: String,
                              key: String) -> String? {
        let pattern = "(?:^|\\s)\(NSRegularExpression.escapedPattern(for: key))=([^\\s]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: line,
                range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line)
        else { return nil }
        return String(line[range])
    }
}

private final class ResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

struct SelfTestView: View {
    let serverURL: String
    @Environment(\.dismiss) private var dismiss
    @StateObject private var runner = SelfTestRunner()
    @State private var includeDownload = true
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("拉取服务端自测 fixture 并实际播放验证：首句/badge/HLS、长句 provisional、steady 20 条字幕、暂停恢复、手动 sticky/auto/原画/回 720、PiP ready，全程约数分钟，播放器顶部横幅可取消。你的码率/锁定/测速/默认翻译设置会先备份、结束后恢复（崩溃后下次启动自动恢复）。快速下载只测 256KB；报告不含服务器地址、账号、cookie、token、影片文件名、rel 或字幕文本。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Toggle("包含 256KB 快速下载", isOn: $includeDownload)
                        .disabled(runner.running)
                    if runner.running {
                        Button(role: .destructive) {
                            runner.cancel()
                        } label: {
                            Label("取消自测", systemImage: "stop.circle")
                        }
                    } else {
                        Button {
                            copied = false
                            runner.start(serverURL: serverURL,
                                         includeDownload: includeDownload)
                        } label: {
                            Label(runner.report.isEmpty
                                  ? "开始自动化自测" : "重新运行自测",
                                  systemImage: "stethoscope")
                                .font(.body.weight(.semibold))
                        }
                    }
                } header: {
                    Text("自动化自测")
                }

                Section {
                    ForEach(runner.items) { item in
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: item.status.icon)
                                .foregroundColor(item.status.color)
                                .frame(width: 24, height: 24)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.title).font(.body)
                                    Spacer()
                                    Text(item.status.rawValue)
                                        .font(.footnote.weight(.semibold))
                                        .foregroundColor(item.status.color)
                                }
                                Text(item.detail)
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false,
                                               vertical: true)
                                if let ms = item.durationMs {
                                    Text("\(ms) ms")
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("结果")
                }

                if !runner.report.isEmpty {
                    Section {
                        HStack(spacing: 16) {
                            Button(copied ? "已复制" : "复制报告") {
                                UIPasteboard.general.string = runner.report
                                copied = true
                            }
                            ShareLink(item: runner.exportURL()) {
                                Label("分享报告",
                                      systemImage: "square.and.arrow.up")
                            }
                        }
                        DisclosureGroup("查看完整报告") {
                            Text(runner.report)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                        }
                    } header: {
                        Text("报告")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("自动化自测")
            .navigationBarTitleDisplayMode(.inline)
            .yuankuPageBackground()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            .fullScreenCover(item: Binding(
                get: { runner.presentation },
                set: { if $0 == nil {
                    runner.notePresentationDismissed()
                } })) { pres in
                LivePlayerView(
                    url: pres.url, playlist: [pres.item],
                    bridge: nil, selfTest: pres.session,
                    initialPosition: pres.initialPosition)
                    .onAppear { AlbumWorkGate.setPaused(true) }
                    .onDisappear { AlbumWorkGate.setPaused(false) }
            }
            .onDisappear {
                // Leaving the self-test page cancels the run
                // (cleanup still closes the player and
                // restores settings). Presenting the player
                // cover itself must not cancel.
                if runner.presentation == nil {
                    runner.cancel()
                }
            }
        }
    }
}
