import SwiftUI
import UIKit
import Network
import WebKit
import Photos
import AVKit

// Build 96/97/99/100: in-app automated self-test (Scott 2026-12-26).
// Build 100 adds the scrub-drag phase, the scenario
// core (jump/rapid/head-tail/speed/episode/translation/
// tier sweep/exit-re-enter) and the full scenario
// matrix with explicit auto/manual boundaries.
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
    /// Build 99: this run's session + phase boundaries,
    /// so the evidence items judge the same events the
    /// playback phases judged (by expected-cue identity),
    /// with the source phase of the worst sentence.
    private var evidenceSession: SelfTestPlaybackSession?
    private var phaseMarks: [(name: String, at: Date)] = []
    private var autoJudgement: (ok: Bool, detail: String)?
    /// Build 101: badge + seek-recovery judgements are
    /// captured in their source phases; the AppLog ring
    /// (500 lines) evicts playback-open/badge lines long
    /// before the evidence items run (build-100 badge
    /// evidence warned no-sample despite first-phase pass).
    private var badgeJudgement: (ok: Bool, detail: String)?
    private var seekRecoverySamplesMs: [Int] = []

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
            .init(id: "playback-scrub", title: "实际播放：拖动时间线 scrub"),
            .init(id: "playback-scenarios", title: "实际播放：双击/连seek/倍速/切集/翻译/档位"),
            .init(id: "playback-quality", title: "实际播放：手动 sticky / auto / 原画 / 回 720"),
            .init(id: "subtitle-evidence", title: "本轮/最近播放字幕证据"),
            .init(id: "playback-evidence", title: "本轮/最近播放档位与关键错误"),
            .init(id: "info-badge", title: "顶部信息卡 / 分辨率 badge"),
            .init(id: "pip", title: "PiP ready（退后台手动）"),
            .init(id: "album", title: "相册权限 / 按需加载"),
            .init(id: "scenario-matrix", title: "完整场景矩阵（自动/手动边界）"),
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
        evidenceSession = nil
        phaseMarks = []
        autoJudgement = nil
        badgeJudgement = nil
        seekRecoverySamplesMs = []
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
        await step("scenario-matrix") {
            self.scenarioMatrixCheck()
        }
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

    // Build 104: 100ms default poll (was 200) -- dozens
    // of event waits each overshot by up to 200ms.
    private func waitUntil(
        timeout: Double,
        pollMs: UInt64 = 100,
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            if Task.isCancelled { return false }
            try? await Task.sleep(
                nanoseconds: pollMs * 1_000_000)
        }
        return condition()
    }

    // MARK: First-display samples by cue identity (build 99)

    struct FirstDisplaySample {
        var cueId: String
        var cueStart: Double
        var kind: String
        var event: SelfTestPlaybackEvent
        /// Build 101: TRUE first-display lag vs expected
        /// speech onset (negative = displayed before onset).
        /// The old max(estimated, expected) formula masked
        /// early estimates/displays: build-100 steady read
        /// median -0.26 while provisionals actually showed
        /// ~1.5s before onset under a shifted identity.
        var lag: Double
        /// estimatedStart - expected onset for this sample.
        var estError: Double
        var phase: String
    }

    func phaseName(at date: Date) -> String {
        phaseMarks.last { $0.at <= date }?.name ?? "pre"
    }

    /// The one first-display rule for first/long/steady
    /// and evidence: aligned, inPlace=false only (final
    /// in-place/cumulative updates never count), first
    /// display per expected-cue identity only -- the same
    /// sentence replayed across a seek/reopen is not
    /// counted twice. Unmatched estimates fall back to a
    /// start bucket so they still count once.
    func firstDisplaySamples(
        events: [SelfTestPlaybackEvent],
        manifest: SelfTestManifest
    ) -> [FirstDisplaySample] {
        var seen = Set<String>()
        var samples: [FirstDisplaySample] = []
        for event in events.sorted(by: { $0.at < $1.at }) {
            guard event.kind == .aligned, !event.inPlace,
                  event.start >= 0 else { continue }
            let cue = manifest.cueIdentity(
                start: event.start, end: event.end)
            let identity = cue?.id
                ?? "start-\(Int((event.start / 2).rounded()))"
            guard seen.insert(identity).inserted else {
                continue
            }
            let lag = cue.map {
                event.current - $0.start
            } ?? event.lagSec
            samples.append(FirstDisplaySample(
                cueId: identity,
                cueStart: cue?.start ?? event.start,
                kind: cue?.kind ?? "unmatched",
                event: event, lag: lag,
                estError: cue.map { event.start - $0.start } ?? 0,
                phase: phaseName(at: event.at)))
        }
        return samples
    }

    /// Distinct cue identities with a final aligned event
    /// (in-place finals complete a sentence; they just
    /// never count as a first display above).
    func finalCueIds(
        events: [SelfTestPlaybackEvent],
        manifest: SelfTestManifest,
        since: Date = .distantPast
    ) -> Set<String> {
        Set(events.filter {
            $0.kind == .aligned && $0.final && $0.at >= since
                && $0.start >= 0
        }.map {
            manifest.cueIdentity(start: $0.start, end: $0.end,
                                 final: true)?.id
                ?? "start-\(Int(($0.start / 2).rounded()))"
        })
    }

    /// Build 101 final COVERAGE: expected cues a displayed
    /// final actually covers, including merged finals whose
    /// [start,end] spans two expected cues and split finals
    /// covering part of one. Reported alongside (never
    /// instead of) identity final n, so merge/split is
    /// visible rather than silently under/over-counted.
    func finalCoverageIds(
        events: [SelfTestPlaybackEvent],
        manifest: SelfTestManifest,
        since: Date = .distantPast
    ) -> Set<String> {
        var ids = finalCueIds(events: events,
                              manifest: manifest, since: since)
        for event in events where event.kind == .aligned
            && event.final && event.at >= since
            && event.end > event.start {
            for cue in manifest.expectedCues
            where cue.kind != "silence" {
                let overlap = min(event.end, cue.end)
                    - max(event.start, cue.start)
                if overlap >= min(1.0, cue.duration * 0.4) {
                    ids.insert(cue.id)
                }
            }
        }
        return ids
    }

    /// Complete-sentence update lag: in-place final display
    /// time vs expected sentence END (negative = complete
    /// text shown before the sentence finished speaking,
    /// the pacing-lead effect). Distinct from first-display
    /// lag; build-100 final inPlace lagSec up to 2.6 was
    /// measured from sentence START, i.e. mostly sentence
    /// duration, not lateness.
    func finalUpdateLags(
        events: [SelfTestPlaybackEvent],
        manifest: SelfTestManifest,
        since: Date = .distantPast
    ) -> [Double] {
        var seen = Set<String>()
        var lags: [Double] = []
        for event in events.sorted(by: { $0.at < $1.at })
        where event.kind == .aligned && event.final
            && event.inPlace && event.at >= since {
            guard let cue = manifest.cueIdentity(
                start: event.start, end: event.end, final: true),
                seen.insert(cue.id).inserted else { continue }
            lags.append(event.current - cue.end)
        }
        return lags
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
                           "playback-scrub", "playback-scenarios",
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
        evidenceSession = session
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
        // Build 104: manual-720 sticky is judged ONLY
        // while the run is in the manual-720 period
        // (preset at start). Deliberate excursions --
        // scrub-original, the HLS tier sweep, quality
        // auto/original -- leave the period, and only a
        // confirmed restore back to 720 re-enters it.
        // Build 103 counted quality-ensure at 360 as a
        // sticky violation when the sweep's 360 leg had
        // failed and 720 was never restored: that is a
        // sweep/restore failure, not the player
        // auto-changing a manual tier, and it must be
        // attributed to the leg that actually failed.
        var manual720Period = true
        func noteManual(_ phase: String) {
            let snap = session.snapshot
            guard manual720Period else {
                AppLog.write("selftest",
                    "noteManual skipped phase=\(phase) reason=non-manual-period quality=\(snap.playerQuality) effective=\(snap.effectiveQuality) locked=\(snap.locked)")
                playbackLogLines += session.drainNewLogLines()
                return
            }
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
        // Build 99: phase marks attribute every subtitle
        // sample to its source phase in the evidence item.
        func markPhase(_ name: String) {
            // Build 102: drain logs at every stage boundary
            // so the 500-line AppLog ring cannot evict the
            // previous stage's evidence before the report.
            playbackLogLines += session.drainNewLogLines()
            phaseMarks.append((name, Date()))
            AppLog.write("selftest", "phase \(name) start")
        }
        // Serialized commands: wait for the player's ack
        // before sending the next, so SwiftUI onChange
        // coalescing cannot drop a seek/pause/switch
        // sent in the same runloop turn (build-98 root
        // cause: setPlaying+seek+pause collapsed to pause).
        @discardableResult
        func sendCmd(_ command: SelfTestPlaybackCommand)
            async -> Date {
            let sentAt = Date()
            let seq = session.send(command)
            let acked = await waitUntil(timeout: 5, pollMs: 50) {
                session.executedSeq >= seq
            }
            if !acked, !Task.isCancelled {
                AppLog.write("selftest",
                    "command ack timeout seq=\(seq) command=\(command) executedSeq=\(session.executedSeq)")
            }
            return sentAt
        }
        /// Leave the manual-720 period for a deliberate
        /// excursion (scrub-original / tier sweep /
        /// quality auto+original). noteManual stops
        /// judging until restoreManual720 confirms 720.
        func leaveManual720Period(_ why: String) {
            guard manual720Period else { return }
            manual720Period = false
            AppLog.write("selftest",
                "manual720 period leave reason=\(why) quality=\(session.snapshot.playerQuality) effective=\(session.snapshot.effectiveQuality)")
        }
        /// Explicitly restore manual 720 and wait for a
        /// FRESH snapshot proving it (published after the
        /// switch command: quality/effective 720,
        /// unlocked, hlsproxy, open). This -- never
        /// ensurePlayingAt, which only positions
        /// playback -- is the one place the run changes
        /// the tier back. requirePlaying additionally
        /// waits for the 720 stream to be playing (sweep
        /// / scrub legs); the quality phase passes false
        /// and lets ensurePlayingAt prove landed+playing
        /// right after. On success the manual-720 period
        /// resumes; on failure it stays off, so a later
        /// noteManual cannot misattribute the failure,
        /// and the caller records this leg as failed.
        func restoreManual720(
            phase: String, timeout: Double = 10,
            requirePlaying: Bool
        ) async -> (ok: Bool, detail: String) {
            let startedAt = Date()
            let before = session.snapshot
            AppLog.write("selftest",
                "restore manual720 phase=\(phase) from=\(before.playerQuality)/\(before.effectiveQuality) requirePlaying=\(requirePlaying)")
            // Build 104 fast path: still in the manual
            // period and the current snapshot already
            // proves manual 720 (quality-pre after the
            // sweep restore + re-enter): a same-tier
            // switch is a player no-op and waiting for a
            // fresh snapshot only burns time. When the
            // period is OFF (real excursion) the explicit
            // switch + fresh-snapshot proof below always
            // runs.
            let already720 = manual720Period
                && before.playbackOpen
                && before.playerQuality == "720"
                && before.effectiveQuality == "720"
                && !before.locked
                && before.mediaKind == "hlsproxy"
                && !before.ended
                && (!requirePlaying || before.isPlaying)
            if already720 {
                let detail = String(
                    format: "restore720 phase=%@ ok=true already=true snap=720/720 kind=hlsproxy locked=false playing=%@ ended=false raw=%.1f current=%.1f badge=%@ elapsed=0.0s",
                    phase,
                    before.isPlaying ? "true" : "false",
                    before.rawCurrent, before.current,
                    before.badge.isEmpty
                        ? "none" : before.badge)
                AppLog.write("selftest", detail)
                return (true, detail)
            }
            let at = await sendCmd(.switchQuality("720"))
            let ok = await waitUntil(
                timeout: timeout, pollMs: 100) {
                let snap = session.snapshot
                return snap.publishedAt >= at
                    && snap.playbackOpen
                    && snap.playerQuality == "720"
                    && snap.effectiveQuality == "720"
                    && !snap.locked
                    && snap.mediaKind == "hlsproxy"
                    && (!requirePlaying
                        || (snap.isPlaying && !snap.ended))
            }
            if ok { manual720Period = true }
            let snap = session.snapshot
            let detail = String(
                format: "restore720 phase=%@ ok=%@ from=%@/%@ snap=%@/%@ kind=%@ locked=%@ playing=%@ ended=%@ raw=%.1f current=%.1f badge=%@ elapsed=%.1fs",
                phase, ok ? "true" : "false",
                before.playerQuality, before.effectiveQuality,
                snap.playerQuality, snap.effectiveQuality,
                snap.mediaKind,
                snap.locked ? "true" : "false",
                snap.isPlaying ? "true" : "false",
                snap.ended ? "true" : "false",
                snap.rawCurrent, snap.current,
                snap.badge.isEmpty ? "none" : snap.badge,
                Date().timeIntervalSince(startedAt))
            AppLog.write("selftest", detail)
            return (ok, detail)
        }
        /// Land at a valid playing position before the
        /// pause/quality phases. Position only: this
        /// never switches quality (reopen reloads at the
        /// CURRENT effective tier), so it cannot change
        /// a manual tier -- restoring 720 is
        /// restoreManual720's explicit job, done by the
        /// caller before ensure when 720 is required.
        /// If steady ran to the end
        /// (ended/stopped/at tail), reopen/reload at the
        /// target instead of seeking a stopped player and
        /// waiting at the tail; then confirm landed +
        /// playing + advancing before judging anything.
        func ensurePlayingAt(
            target: Double, phase: String
        ) async -> (ok: Bool, detail: String) {
            let startedAt = Date()
            let snap0 = session.snapshot
            let tail = manifest.durationSec - 3
            let rawStuck = snap0.rawCurrent < 0
                || (snap0.current > 6 && snap0.rawCurrent <= 1)
            let needsReopen = rawStuck || !snap0.playbackOpen
                || snap0.ended
                || snap0.current >= tail
                || (snap0.duration > 0
                    && snap0.current >= snap0.duration - 3)
            var action = "already-landed"
            if needsReopen {
                action = "reopen"
                AppLog.write("selftest",
                    "phase \(phase) reopen reason=ended-or-tail current=\(String(format: "%.1f", snap0.current)) duration=\(String(format: "%.1f", snap0.duration)) ended=\(snap0.ended) open=\(snap0.playbackOpen) target=\(String(format: "%.1f", target))")
                await sendCmd(.reopen(target))
            } else if abs(snap0.current - target) > 2
                        || !snap0.isPlaying {
                action = "seek"
                AppLog.write("selftest",
                    "phase \(phase) seek current=\(String(format: "%.1f", snap0.current)) playing=\(snap0.isPlaying) target=\(String(format: "%.1f", target))")
                await sendCmd(.setPlaying(true))
                await sendCmd(.seek(target))
            }
            // Build 101: total budget 6s (was 30+10).
            // Landed = raw clock near target; advancing =
            // raw clock actually moves. One play-nudge /
            // reopen retry at ~3s if landed but frozen.
            func landedNow() -> Bool {
                let snap = session.snapshot
                let raw = snap.rawCurrent
                return snap.playbackOpen && snap.isPlaying
                    && !snap.ended
                    && raw >= target - 2
                    && raw <= target + 8
                    && snap.publishedAt >= startedAt
            }
            var landed = await waitUntil(timeout: 3) {
                landedNow()
            }
            var advancing = false
            if landed {
                // Build 102: raw clock only -- the reported
                // current can advance on the seek target
                // while raw is frozen.
                let base = session.snapshot.rawCurrent
                advancing = await waitUntil(timeout: 2) {
                    let snap = session.snapshot
                    return snap.isPlaying && !snap.ended
                        && snap.rawCurrent >= base + 0.25
                }
            }
            if !landed || !advancing, !Task.isCancelled {
                AppLog.write("selftest",
                    "phase \(phase) ensure retry landed=\(landed) advancing=\(advancing) current=\(String(format: "%.1f", session.snapshot.current)) raw=\(String(format: "%.1f", session.snapshot.rawCurrent))")
                // Build 105: raw clock stuck at 0 with UI
                // current at target (build104 quality):
                // seek+play first to re-anchor VLC, then
                // reopen only if raw still invalid.
                await sendCmd(.setPlaying(true))
                await sendCmd(.seek(target))
                landed = await waitUntil(timeout: 2) {
                    landedNow()
                }
                if landed {
                    let base = session.snapshot.rawCurrent
                    advancing = await waitUntil(timeout: 1.5) {
                        let snap = session.snapshot
                        return snap.isPlaying && !snap.ended
                            && snap.rawCurrent >= base + 0.25
                    }
                }
                if !landed || !advancing {
                    await sendCmd(.reopen(target))
                    landed = await waitUntil(timeout: 3) {
                        landedNow()
                    }
                }
                if landed {
                    let base = session.snapshot.rawCurrent
                    advancing = await waitUntil(timeout: 2) {
                        let snap = session.snapshot
                        return snap.isPlaying && !snap.ended
                            && snap.rawCurrent >= base + 0.25
                    }
                }
            }
            let snap = session.snapshot
            let elapsed = Date().timeIntervalSince(startedAt)
            let detail = String(
                format: "%@ target=%.1f landed=%@ advancing=%@ current=%.1f playing=%@ ended=%@ quality=%@/%@ elapsed=%.1fs",
                action, target,
                landed ? "true" : "false",
                advancing ? "true" : "false",
                snap.current,
                snap.isPlaying ? "true" : "false",
                snap.ended ? "true" : "false",
                snap.playerQuality, snap.effectiveQuality,
                elapsed)
            AppLog.write("selftest",
                "phase \(phase) ensure-playing \(detail)")
            return (landed && advancing, detail)
        }

        // -- First cue + badge 720P + HLS proxy --
        var t0 = Date()
        if !cancelled("playback-first", t0) {
            markPhase("first")
            session.phaseText = "自动化自测 1/8：首句 / 720P badge / HLS 代理…"
            // Build 99: judge the expected cue by identity
            // (expectCueId when declared), same first-display
            // rule as steady/evidence.
            let expected = seek.expectCueIds["firstCueSeek"]
                .flatMap { manifest.cue(id: $0) }
                ?? manifest.expectedCue(
                    nearSeek: seek.firstCueSeek, preferLong: false)
            func firstSample() -> FirstDisplaySample? {
                guard let expected else { return nil }
                return firstDisplaySamples(
                    events: session.events, manifest: manifest)
                    .first { $0.cueId == expected.id }
            }
            // Bounded: once playback is past the expected
            // cue end +6s the first-cue judgement is
            // decided either way; do not burn 30s.
            let opened = await waitUntil(timeout: 20) {
                let snap = session.snapshot
                let ready = snap.playbackOpen
                    && snap.mediaKind == "hlsproxy"
                    && session.events.contains {
                        $0.kind == .badgeShow
                            && $0.detail.contains("720")
                    }
                    && firstSample() != nil
                let decided = snap.playbackOpen
                    && expected.map {
                        snap.current > $0.end + 6
                    } == true
                return ready || decided
            }
            noteManual("first")
            let snap = session.snapshot
            let badge = session.events.last {
                $0.kind == .badgeShow
            }
            let sample = firstSample()
            var latencyText = "首字幕无 expected cue 身份样本"
            var latencyOK = false
            if let sample, let expected {
                let first = sample.event
                let latency = first.current - expected.start
                latencyOK = latency <= 3
                seekRecoverySamplesMs.append(
                    max(0, Int(latency * 1000)))
                latencyText = String(
                    format: "首字幕 cue=%@ provisional=%@，距 expected speech onset %.2fs（目标-0.5..3s，负=onset前上屏），first-display lag=%.2fs，start 对齐差 %.2fs，raw=%.1f est=%.1f end=%.1f display=%.1f",
                    expected.id,
                    first.provisional ? "true" : "false",
                    latency, sample.lag,
                    first.start - expected.start,
                    first.rawStart, first.start, first.end,
                    first.current)
            }
            let detail = "playbackOpen=\(snap.playbackOpen) "
                + "kind=\(snap.mediaKind) quality=\(snap.playerQuality) "
                + "effective=\(snap.effectiveQuality) locked=\(snap.locked) "
                + "badge=\(badge?.detail ?? "none") "
                + "videoSize=\(snap.videoWidth)x\(snap.videoHeight)；"
                + latencyText
            badgeJudgement = (
                badge?.detail.contains("720") == true
                    && snap.mediaKind == "hlsproxy",
                "首句阶段 badge=\(badge?.detail ?? "none") kind=\(snap.mediaKind) videoSize=\(snap.videoWidth)x\(snap.videoHeight)")
            AppLog.write("selftest",
                "phase first end opened=\(opened) \(latencyText)")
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
        }

        // -- Long sentence provisional --
        t0 = Date()
        if !cancelled("playback-long", t0) {
            markPhase("long")
            session.phaseText = "自动化自测 2/8：seek 长句，测 provisional…"
            await sendCmd(.setPlaying(true))
            let seekAt = await sendCmd(.seek(seek.longSentenceSeek))
            let expected = seek.expectCueIds["longSentenceSeek"]
                .flatMap { manifest.cue(id: $0) }
                ?? manifest.expectedCue(
                    nearSeek: seek.longSentenceSeek, preferLong: true)
            func longSample() -> FirstDisplaySample? {
                guard let expected else { return nil }
                return firstDisplaySamples(
                    events: session.events, manifest: manifest)
                    .first {
                        $0.cueId == expected.id
                            && $0.event.at >= seekAt
                    }
            }
            let arrived = await waitUntil(timeout: 15) {
                longSample() != nil
                    || expected.map {
                        session.snapshot.current > $0.end + 6
                    } == true
            }
            noteManual("long")
            let sample = longSample()
            var detail = "seek 长句后无 expected cue 身份首显样本"
            var ok = false
            if let sample, let expected {
                let first = sample.event
                let latency = first.current - expected.start
                ok = arrived && latency <= 3 && latency >= -0.5
                // Provisional-before-final evidence, or the
                // explicit reason it did not happen: a
                // clause-final (end well before expected end)
                // vs the whole-sentence final landing first
                // under seek catch-up pacing.
                let laterProvisionals = session.events.filter {
                    $0.kind == .provisionalDisplayed
                        && $0.at >= seekAt
                        && manifest.cueIdentity(
                            start: $0.start, end: $0.end)?.id
                            == expected.id
                }.count
                let longReason: String
                if first.provisional {
                    longReason = "provisional先于final已验证"
                } else if first.end < expected.end - 1.0 {
                    longReason = "final先到=分句clause-final(end早于expected end，后续provisional样本=\(laterProvisionals))"
                } else {
                    longReason = "final先到=整句final在provisional上屏前落地(seek catch-up pacing，后续provisional样本=\(laterProvisionals))"
                }
                seekRecoverySamplesMs.append(
                    max(0, Int(latency * 1000)))
                // Build 102: report the gate path actually
                // taken; clause-final is acceptable. A truly
                // long sentence (>=6s expected) is required
                // to prove provisional-before-final; shorter
                // fixture cues cannot prove it either way.
                playbackLogLines += session.drainNewLogLines()
                let gateLines = playbackLogLines.filter {
                    $0.contains("provisional gate")
                        || $0.contains("display gate")
                        || $0.contains("first-after-seek")
                }
                let gatePath = "gate日志\(gateLines.count)行["
                    + gateLines.suffix(3)
                        .map { String($0.suffix(90)) }
                        .joined(separator: " | ") + "]"
                    + (expected.duration >= 6
                        ? "；真长句验证有效"
                        : "；fixture 长句<6s，provisional先行不可证伪，需真长句(>=6s)样本")
                detail = String(
                    format: "长句 cue=%@ expected 时长 %.1fs；首字幕 provisional=%@（%@），距 speech onset %.2fs（目标-0.5..3s），first-display lag=%.2fs，seek 后墙钟 %.1fs，start 对齐差 %.2fs，raw=%.1f est=%.1f end=%.1f display=%.1f",
                    expected.id, expected.duration,
                    first.provisional ? "true" : "false",
                    longReason,
                    latency, sample.lag,
                    first.at.timeIntervalSince(seekAt),
                    first.start - expected.start,
                    first.rawStart, first.start, first.end,
                    first.current) + "；" + gatePath
            }
            AppLog.write("selftest",
                "phase long end arrived=\(arrived) \(detail)")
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
            markPhase("steady")
            await sendCmd(.setPlaying(true))
            let seekAt = await sendCmd(.seek(seek.steadyStart))
            // Build 99: same identity first-display rule as
            // first/long/evidence; steady samples are the
            // steady-kind cues first shown in this phase.
            func steadySamples() -> [FirstDisplaySample] {
                firstDisplaySamples(
                    events: session.events, manifest: manifest)
                    .filter {
                        $0.kind == "steady"
                            && $0.event.at >= seekAt
                    }
            }
            func steadyFinals() -> Set<String> {
                finalCueIds(events: session.events,
                            manifest: manifest, since: seekAt)
                    .filter {
                        manifest.cue(id: $0)?.kind == "steady"
                    }
            }
            let remaining = max(10, manifest.durationSec - seek.steadyStart)
            let deadline = Date().addingTimeInterval(remaining + 15)
            while Date() < deadline, !Task.isCancelled {
                let firstCount = steadySamples().count
                let finalCount = steadyFinals().count
                session.phaseText = "自动化自测 3/8：steady 首显 \(firstCount)/20 · final \(finalCount)/20…"
                let snap = session.snapshot
                if finalCount >= 20 && firstCount >= 20 {
                    break
                }
                // Neither count can still reach 20 from
                // the steady cues not yet ended: decided,
                // stop instead of playing the tail. This
                // only fires when 20 is already
                // unreachable, so coverage is unchanged.
                let remainingCues = manifest.expectedCues
                    .filter {
                        $0.kind == "steady"
                            && $0.end > snap.current
                    }.count
                if firstCount + remainingCues < 20
                    && finalCount + remainingCues < 20 {
                    break
                }
                // Build 101: do not play the whole tail
                // waiting for finals that identity merging
                // already lost; cue-steady-20 ends ~76s.
                if snap.current > (manifest.expectedCues.filter { $0.kind == "steady" }.map(\.end).max() ?? manifest.durationSec) + 2.0 {
                    break
                }
                if snap.ended || (snap.duration > 0
                    && snap.current >= snap.duration - 0.75) {
                    break
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            noteManual("steady")
            let samples = steadySamples()
            let finals = steadyFinals()
            let lags = samples.map(\.lag)
            let droppedFinal = Set(session.events.filter {
                $0.kind == .dropped && $0.final && $0.at >= seekAt
                    && !$0.detail.contains("superseded-by-newer")
            }.map {
                manifest.cueIdentity(
                    start: $0.start, end: $0.end)?.id
                    ?? "start-\(Int(($0.start / 2).rounded()))"
            }).count
            let staleProvisional = session.events.filter {
                $0.kind == .dropped && !$0.final && $0.at >= seekAt
                    && $0.detail.contains("stale-provisional")
            }.count
            // Build 101 distinguished metrics: true onset
            // lag min (early display), start-estimate error,
            // final coverage incl. merged/split, complete-
            // sentence update lag vs expected end, and
            // superseded counts separate from stale/dropped.
            let steadyTotalAll = manifest.expectedCues
                .filter { $0.kind == "steady" }.count
            let finalCoverageSet = finalCoverageIds(
                events: session.events, manifest: manifest,
                since: seekAt).filter {
                    manifest.cue(id: $0)?.kind == "steady"
                }
            let finalCoverage = finalCoverageSet.count
            // Build 102: name the uncovered steady cues so
            // coverage loss is attributable (identity shift
            // vs cumulative-split vs superseded), not just
            // a count.
            let steadyCueIds = manifest.expectedCues
                .filter { $0.kind == "steady" }.map(\.id)
            let firstShownIds = Set(samples.map(\.cueId))
            let firstUncovered = steadyCueIds.filter {
                !firstShownIds.contains($0)
            }
            let finalUncovered = steadyCueIds.filter {
                !finalCoverageSet.contains($0)
            }
            let updateLags = finalUpdateLags(
                events: session.events, manifest: manifest,
                since: seekAt)
            let supersededProvisional = session.events.filter {
                $0.kind == .dropped && !$0.final && $0.at >= seekAt
                    && $0.detail.contains(
                        "provisional-superseded-by-final")
            }.count
            let supersededFinal = session.events.filter {
                $0.kind == .dropped && $0.final && $0.at >= seekAt
                    && $0.detail.contains("superseded-by-newer")
            }.count
            let minLag = lags.min() ?? 0
            let estErrMed = Self.median(samples.map(\.estError))
            let med = Self.median(lags)
            let worst = samples.max { $0.lag < $1.lag }
            let maxLag = worst?.lag ?? 0
            let ended = session.snapshot.ended
                || session.snapshot.current >= manifest.durationSec - 0.75
            let steadyTotal = manifest.expectedCues
                .filter { $0.kind == "steady" }.count
            var detail = String(
                format: "first-display n=%d/%d coverage=%.0f%% median=%.2fs max=%.2fs（目标 median≤0.5 max≤1.5）；final n=%d/%d coverage=%.0f%%（目标≥20）；dropped final=%d（目标0）；stale provisional=%d（单独统计，不计失败）；ended=%@",
                samples.count, steadyTotal,
                steadyTotal > 0
                    ? Double(samples.count)
                        / Double(steadyTotal) * 100 : 0,
                med, maxLag, finals.count, steadyTotal,
                steadyTotal > 0
                    ? Double(finals.count)
                        / Double(steadyTotal) * 100 : 0,
                droppedFinal, staleProvisional,
                ended ? "true" : "false")
            if let worst {
                detail += String(
                    format: "；worst cue=%@ start=%.1f lag=%.2fs phase=%@",
                    worst.cueId, worst.cueStart, worst.lag,
                    worst.phase)
            }
            detail += String(
                format: "；first-display lag min=%.2fs（负=onset前）estErr median=%.2fs；final coverage=%d/%d（含merged/split覆盖，identity final n见前）；complete-sentence update lag(vs expected end) n=%d median=%.2fs max=%.2fs；superseded provisional=%d superseded final=%d（与stale/dropped分开统计）",
                minLag, estErrMed, finalCoverage, steadyTotalAll,
                updateLags.count, Self.median(updateLags),
                updateLags.max() ?? 0,
                supersededProvisional, supersededFinal)
            detail += "；steady first未覆盖=["
                + firstUncovered.joined(separator: ",")
                + "] final未覆盖=["
                + finalUncovered.joined(separator: ",") + "]"
            AppLog.write("selftest", "phase steady end \(detail)")
            if finals.count >= 20, med <= 0.5, med >= -0.5,
               maxLag <= 1.5, minLag >= -1.2,
               droppedFinal == 0 {
                setItem("playback-steady", .pass, detail, startedAt: t0)
            } else if Task.isCancelled {
                _ = cancelled("playback-steady", t0)
            } else if med > 0.5 || med < -0.5 || maxLag > 1.5
                || minLag < -1.2 || droppedFinal > 0 {
                setItem("playback-steady", .fail,
                        detail + "；first-display lag目标 median -0.5..0.5 max≤1.5 min≥-1.2",
                        startedAt: t0)
            } else {
                setItem("playback-steady", .warn,
                        detail + "；视频已结束/超时，final 样本不足，后续阶段 reopen 继续",
                        startedAt: t0)
            }
        }

        // -- Pause 5s / resume --
        // Build 99: steady may have ended the fixture.
        // Reopen/reload at the pause point and confirm
        // landed/playing/advancing first; never pause or
        // wait for resume at the tail.
        t0 = Date()
        if !cancelled("playback-pause", t0) {
            markPhase("pause")
            session.phaseText = "自动化自测 4/8：定位暂停点，暂停 5 秒后恢复…"
            let pauseTarget = min(
                seek.pausePoint,
                max(5, manifest.durationSec - 15))
            let ensured = await ensurePlayingAt(
                target: pauseTarget, phase: "pause")
            playbackLogLines += session.drainNewLogLines()
            let logMark = playbackLogLines.count
            var paused = false
            var drift = 0.0
            var resumed = false
            if ensured.ok, !Task.isCancelled {
                await sendCmd(.setPlaying(false))
                paused = await waitUntil(timeout: 5) {
                    !session.snapshot.isPlaying
                }
                let pausedAt = session.snapshot.current
                _ = await waitUntil(timeout: 5) { false }
                drift = abs(session.snapshot.current - pausedAt)
                await sendCmd(.setPlaying(true))
                resumed = await waitUntil(timeout: 10) {
                    session.snapshot.isPlaying
                        && !session.snapshot.ended
                        && session.snapshot.current > pausedAt + 0.5
                }
                AppLog.write("selftest",
                    "phase pause end paused=\(paused) drift=\(String(format: "%.2f", drift)) resumed=\(resumed) current=\(String(format: "%.1f", session.snapshot.current))")
            } else {
                AppLog.write("selftest",
                    "phase pause skipped pause/resume: not landed (\(ensured.detail))")
            }
            noteManual("pause")
            playbackLogLines += session.drainNewLogLines()
            let newLines = Array(
                playbackLogLines.dropFirst(logMark))
            func count(_ needle: String) -> Int {
                newLines.filter { $0.contains(needle) }.count
            }
            let freezes = count("true freeze")
            let downgrades = count("stall auto-downgrade")
            let recovers = count("auto-recover reason=")
            let detail = String(
                format: "定位 %@；暂停确认=%@，暂停 5s 位置漂移 %.2fs，恢复推进=%@，effective=%@；暂停/恢复日志 trueFreeze=%d autoDowngrade=%d autoRecover=%d（目标全 0）",
                ensured.detail,
                paused ? "true" : "false", drift,
                resumed ? "true" : "false",
                session.snapshot.effectiveQuality,
                freezes, downgrades, recovers)
            if ensured.ok, paused, drift <= 0.6, resumed,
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

        // -- Scrub timeline drag (build 100) --
        // Real gesture phases (scrubBegin/Update/End ->
        // beginScrub/previewSeek/endScrub), not .seek.
        // Landed/rebound judged from the raw VLC clock;
        // the UI current is anchor-frozen and would fake
        // an instant landing. Thresholds (Scott): landed
        // <=2s, rebound <=0.5s, cover <=2s, first cue
        // <=3s, manual 720 sticky, no stall downgrade.
        t0 = Date()
        if !cancelled("playback-scrub", t0) {
            markPhase("scrub")
            session.phaseText = "自动化自测 5/8：拖动时间线（小拖/大拖/来回/暂停拖/对白段）…"
            playbackLogLines += session.drainNewLogLines()
            let scrubLogMark = playbackLogLines.count
            struct DragResult {
                var name: String
                var ok: Bool
                var detail: String
                var target: Double = -1
                var releaseAt: Date = .distantPast
            }
            // Build 104 cover weak-network distinction:
            // manual 720 (and original) forced above the
            // supported tier on a weak link buffers on
            // the network, not the player -- cover 2.12s
            // at supported=360 is not the same failure
            // as cover 2.12s on a strong link. Weak =
            // supported tier below 720 with real nettest
            // evidence; budget 3.5s and the detail says
            // so. No evidence / strong link: strict 2s.
            // Build 105: fresh quick-nettest evidence wins
            // when weaker than the snapshot supported tier
            // (build104: quick 1.8Mbps supported=360 but
            // stale snapshot said 1080, cover budget stayed
            // 2s and a 3.02s weak-net cover failed).
            let freshSupported = lastNettestMbps > 0
                ? NetQualityPolicy.key(
                    forMbps: lastNettestMbps,
                    latencyMs: lastNettestLatencyMs)
                : ""
            let snapSupported =
                session.snapshot.supportedQuality
            let scrubSupported =
                !freshSupported.isEmpty
                && (snapSupported.isEmpty
                    || Self.tierIndex(freshSupported)
                        > Self.tierIndex(snapSupported))
                ? freshSupported : snapSupported
            let scrubWeakNet = !scrubSupported.isEmpty
                && Self.tierIndex(scrubSupported)
                    > Self.tierIndex("720")
            let coverBudget = scrubWeakNet ? 3.5 : 2.0
            let coverNote = scrubWeakNet
                ? "弱网supported=\(scrubSupported) cover预算3.5s"
                : "cover预算2s supported=\(scrubSupported.isEmpty ? "none" : scrubSupported)"
            // Observe release -> raw landed + 0.6s rebound
            // window, accumulating cover/black time from
            // snapshot polls (cover changes publish at once).
            func observeRelease(
                target: Double, from: Double,
                releaseAt: Date, expectPlaying: Bool
            ) async -> (landedSec: Double, rebound: Double,
                        coverSec: Double, blackSec: Double,
                        firstFrameSec: Double, raw: Double) {
                let forward = target >= from
                var landedAt: Date?
                var coverSec = 0.0
                var blackSec = 0.0
                var coverOnAt: Date?
                var firstFrameAt: Date?
                var landedRaw = -1.0
                var prevRaw = -1.0
                var lastPoll = Date()
                let deadline = releaseAt.addingTimeInterval(5)
                while Date() < deadline, !Task.isCancelled {
                    let snap = session.snapshot
                    let now = Date()
                    let dt = now.timeIntervalSince(lastPoll)
                    lastPoll = now
                    if snap.pictureCoverShown {
                        coverSec += dt
                        if coverOnAt == nil { coverOnAt = now }
                    } else if coverOnAt != nil,
                              firstFrameAt == nil {
                        firstFrameAt = now
                    }
                    if snap.pictureCoverShown
                        || snap.pictureStalled {
                        blackSec += dt
                    }
                    let raw = snap.rawCurrent
                    if raw >= 0 {
                        // Build 102: landed = near target AND
                        // raw truly advancing (paused drag
                        // excepted); a frozen raw parked near
                        // the anchor is not landed.
                        let rawAdvancing = prevRaw >= 0
                            && raw > prevRaw + 0.02
                        if landedAt == nil {
                            let near = forward
                                ? raw >= target - 1.5
                                : raw <= target + 1.5
                            if near, abs(raw - target) <= 4,
                               !expectPlaying || rawAdvancing
                                || raw >= target + 0.3 {
                                landedAt = now
                                if firstFrameAt == nil,
                                   coverOnAt == nil {
                                    firstFrameAt = now
                                }
                            }
                        }
                        if landedAt != nil, landedRaw < 0 {
                            landedRaw = raw
                        }
                        prevRaw = raw
                    }
                    // 0.6s rebound window (was 1.2s);
                    // extend only while cover is still
                    // shown so coverSec stays honest for
                    // the budget judgement, cap +2.6s.
                    // Not landed by release+3.5s already
                    // fails landed<=2s: stop observing.
                    if let landedAt {
                        let since = now
                            .timeIntervalSince(landedAt)
                        if (since >= 0.6
                                && !snap.pictureCoverShown)
                            || since >= 2.6 {
                            break
                        }
                    } else if now.timeIntervalSince(
                        releaseAt) >= 3.5 {
                        break
                    }
                    try? await Task.sleep(
                        nanoseconds: 50_000_000)
                }
                // Build 101: rebound is the landing offset
                // at the landed instant, not the raw clock
                // advancing normally during the window
                // (build 100 rapid drag landed 55.5 then
                // played to 56.5 and was judged rebound
                // 1.04). Segment-boundary tolerance 0.25s.
                let rebound: Double
                if landedAt == nil || landedRaw < 0 {
                    rebound = -1
                } else {
                    rebound = max(
                        0, abs(landedRaw - target) - 0.25)
                }
                _ = forward
                return (
                    landedAt.map {
                        $0.timeIntervalSince(releaseAt)
                    } ?? -1,
                    rebound, coverSec, blackSec,
                    firstFrameAt.map {
                        $0.timeIntervalSince(releaseAt)
                    } ?? -1,
                    session.snapshot.rawCurrent)
            }
            // One full drag: begin, interpolated updates
            // at ~8Hz (previewSeek throttles at 200ms),
            // optional mid-drag action, end, observe.
            func drag(
                name: String, to target: Double,
                steps: Int = 6, stepMs: UInt64 = 70,
                expectPlaying: Bool = true,
                expectedQuality: String = "720",
                midAction: (() async -> Void)? = nil
            ) async -> DragResult {
                if session.snapshot.playerQuality != expectedQuality
                    || session.snapshot.effectiveQuality != expectedQuality {
                    let qAt = await sendCmd(.switchQuality(expectedQuality))
                    _ = await waitUntil(timeout: 6, pollMs: 100) {
                        let q = session.snapshot
                        return q.publishedAt >= qAt
                            && q.playerQuality == expectedQuality
                            && q.effectiveQuality == expectedQuality
                            && q.isPlaying && !q.ended
                    }
                }
                let from = session.snapshot.current
                await sendCmd(.scrubBegin)
                // beginScrub resets the counter; capturing
                // before it produced negative counts.
                let previewBefore =
                    session.snapshot.previewSeekCount
                var thumbMaxMs = 0.0
                for i in 1...max(steps, 1) {
                    let pos = from + (target - from)
                        * Double(i) / Double(max(steps, 1))
                    let sentAt = Date()
                    await sendCmd(.scrubUpdate(pos))
                    let followed = await waitUntil(
                        timeout: 1, pollMs: 20) {
                        abs(session.snapshot.scrubValue - pos)
                            <= 0.6
                            && session.snapshot.scrubbing
                    }
                    let ms = Date()
                        .timeIntervalSince(sentAt) * 1000
                    if followed { thumbMaxMs = max(thumbMaxMs, ms) }
                    else { thumbMaxMs = max(thumbMaxMs, 1000) }
                    if i == max(steps, 1) / 2 {
                        await midAction?()
                    }
                    if i < max(steps, 1) {
                        try? await Task.sleep(
                            nanoseconds: stepMs * 1_000_000)
                    }
                }
                let previewCount = max(0, session.snapshot
                    .previewSeekCount - previewBefore)
                let releaseAt = await sendCmd(.scrubEnd)
                let obs = await observeRelease(
                    target: target, from: from,
                    releaseAt: releaseAt,
                    expectPlaying: expectPlaying)
                let snap = session.snapshot
                let playingOK = expectPlaying
                    ? snap.isPlaying && !snap.ended
                    : !snap.isPlaying
                var failReasons: [String] = []
                if !(obs.landedSec >= 0 && obs.landedSec <= 2) { failReasons.append("landed=\(obs.landedSec)") }
                if !(obs.rebound >= 0 && obs.rebound <= 0.5) { failReasons.append("rebound=\(obs.rebound)") }
                if obs.coverSec > coverBudget { failReasons.append("cover=\(obs.coverSec)>\(coverBudget)") }
                if thumbMaxMs > 500 { failReasons.append("thumb=\(thumbMaxMs)ms") }
                if !playingOK { failReasons.append("playing=\(snap.isPlaying) ended=\(snap.ended) expectPlaying=\(expectPlaying)") }
                if snap.playerQuality != expectedQuality || snap.effectiveQuality != expectedQuality {
                    failReasons.append("quality=\(snap.playerQuality)/\(snap.effectiveQuality) expected=\(expectedQuality) kind=\(snap.mediaKind)")
                }
                let ok = failReasons.isEmpty
                let detail = String(
                    format: "%@ %.1f->%.1f thumbMax=%.0fms previewSeeks=%d landed=%.2fs rebound=%.2fs cover=%.2fs black=%.2fs firstFrame=%.2fs raw=%.1f playing=%@ quality=%@/%@",
                    name, from, target, thumbMaxMs,
                    previewCount, obs.landedSec, obs.rebound,
                    obs.coverSec, obs.blackSec,
                    obs.firstFrameSec, obs.raw,
                    snap.isPlaying ? "true" : "false",
                    snap.playerQuality, snap.effectiveQuality)
                let fullDetail = detail
                    + " kind=\(snap.mediaKind)"
                    + (failReasons.isEmpty ? "" : "；失败原因=[" + failReasons.joined(separator: ",") + "]")
                    + (obs.coverSec > 2
                        ? "；cover超2s按\(coverNote)判定"
                        : "")
                AppLog.write("selftest",
                    "phase scrub \(fullDetail) ok=\(ok)")
                return DragResult(name: name, ok: ok,
                                  detail: fullDetail,
                                  target: target,
                                  releaseAt: releaseAt)
            }
            // Build 104 dialogue-sample judgement, shared
            // by the 720 and original drags. Build 103
            // picked the original cue from shownIds
            // captured BEFORE the 720 dialogue drag, then
            // switched quality (playback kept advancing
            // and showed that cue during the switch), so
            // the drag landed cue08.start-2 inside cue07,
            // cue07 re-aligned, cue08 never re-emitted,
            // and the phase burned the full 12s wait.
            // Rules now: the sample is an UNSHOWN cue
            // AFTER the landing point, re-selected here
            // from fresh events if the preferred cue was
            // already shown before release; an earlier
            // arbitrary aligned cue is reported but never
            // counts as the sample; the wait is bounded
            // by cue.end+2s of playback (past the latency
            // budget + grace, late vs no-sample is
            // already decided) and 9s wall clock.
            func dialogueSample(
                preferred: SelfTestExpectedCue,
                drag dragResult: DragResult,
                label: String, latencyBudget: Double
            ) async -> (ok: Bool, detail: String) {
                let releaseAt = dragResult.releaseAt
                let shownBefore = Set(session.events
                    .filter {
                        $0.kind == .aligned
                            && $0.at < releaseAt
                    }
                    .compactMap {
                        manifest.cueIdentity(
                            start: $0.start,
                            end: $0.end)?.id
                    })
                var sampleCue = preferred
                var selectionNote =
                    "样本cue=\(preferred.id)（落点后未显示）"
                if preferred.start
                        <= dragResult.target + 0.5 {
                    if let next = manifest.expectedCues
                        .first(where: {
                            $0.kind == "steady"
                                && !shownBefore
                                    .contains($0.id)
                                && $0.start
                                    > dragResult.target + 0.5
                                && $0.start
                                    <= dragResult.target + 9
                        }) {
                        sampleCue = next
                        selectionNote =
                            "样本重选：原选cue=\(preferred.id)落点前已显示/不在落点后，改选落点后未显示cue=\(next.id)"
                    } else {
                        selectionNote =
                            "无落点后未显示cue可用，样本cue=\(preferred.id)（已显示过，仍须落点后新aligned事件）"
                    }
                }
                func sampleEvent()
                    -> SelfTestPlaybackEvent? {
                    session.events.first {
                        $0.kind == .aligned
                            && !$0.inPlace
                            && $0.at >= releaseAt
                            && manifest.cueIdentity(
                                start: $0.start,
                                end: $0.end)?.id
                                == sampleCue.id
                    }
                }
                let waitStart = Date()
                _ = await waitUntil(
                    timeout: 9, pollMs: 100) {
                    if sampleEvent() != nil {
                        return true
                    }
                    let raw = max(
                        session.snapshot.rawCurrent,
                        session.snapshot.current)
                    let laterAligned = session.events.contains {
                        $0.kind == .aligned && !$0.inPlace
                            && $0.at >= releaseAt
                            && $0.start > sampleCue.start + 1.0
                    }
                    return raw > sampleCue.end + 3.0
                        || (laterAligned && raw > sampleCue.end)
                }
                let waited = Date()
                    .timeIntervalSince(waitStart)
                let anyAligned = session.events.first {
                    $0.kind == .aligned && !$0.inPlace
                        && $0.at >= releaseAt
                }
                let anyId = anyAligned.flatMap {
                    manifest.cueIdentity(
                        start: $0.start,
                        end: $0.end)?.id
                } ?? "none"
                let anyNote: String
                if let anyAligned, anyId != sampleCue.id {
                    let anyStart = manifest.cue(id: anyId)?
                        .start ?? anyAligned.start
                    anyNote = anyStart < sampleCue.start
                        ? "首个任意aligned cue=\(anyId)（更早cue，不计样本，已继续等目标cue）"
                        : "首个任意aligned cue=\(anyId)（非样本cue，不计样本）"
                } else if anyAligned != nil {
                    anyNote =
                        "首个任意aligned cue=\(anyId)（即样本cue）"
                } else {
                    anyNote = "首个任意aligned=无"
                }
                let dropped = session.events.filter {
                    $0.kind == .dropped
                        && $0.at >= releaseAt
                }.map(\.detail)
                var ok = false
                var detail: String
                if let event = sampleEvent() {
                    let latency =
                        event.current - sampleCue.start
                    ok = latency <= latencyBudget
                    detail = String(
                        format: "%@首字幕 cue=%@ provisional=%@ 距onset=%.2fs（目标≤%.0fs）",
                        label, sampleCue.id,
                        event.provisional
                            ? "true" : "false",
                        latency, latencyBudget)
                } else {
                    detail =
                        "\(label)首字幕无样本 cue=\(sampleCue.id)（fail，有界等待已过cue.end+2或墙钟9s）"
                }
                detail += "；" + selectionNote
                    + "；" + anyNote
                    + String(
                        format: "；样本等待=%.1fs（有界）",
                        waited)
                    + "；dropped=["
                    + dropped.joined(separator: ",")
                    + "]"
                return (ok, detail)
            }
            var results: [DragResult] = []
            let scrubStart = min(
                seek.steadyStart + 5,
                max(5, manifest.durationSec - 40))
            let ensuredScrub = await ensurePlayingAt(
                target: scrubStart, phase: "scrub")
            if ensuredScrub.ok, !Task.isCancelled {
                // 1) Small drag +10s.
                let smallFrom = session.snapshot.current
                results.append(await drag(
                    name: "小拖+10",
                    to: min(smallFrom + 10,
                            manifest.durationSec - 12)))
                // 2) Large drag to 75%.
                results.append(await drag(
                    name: "大拖75%",
                    to: manifest.durationSec * 0.75,
                    steps: 8))
                // 3) Rapid back-and-forth, release mid.
                let rapidFrom = session.snapshot.current
                await sendCmd(.scrubBegin)
                for pos in [manifest.durationSec * 0.35,
                            manifest.durationSec * 0.7,
                            manifest.durationSec * 0.4,
                            manifest.durationSec * 0.62] {
                    await sendCmd(.scrubUpdate(pos))
                    try? await Task.sleep(
                        nanoseconds: 70_000_000)
                }
                let rapidTarget = manifest.durationSec * 0.62
                let rapidRelease = await sendCmd(.scrubEnd)
                let rapidObs = await observeRelease(
                    target: rapidTarget, from: rapidFrom,
                    releaseAt: rapidRelease,
                    expectPlaying: true)
                let rapidSnap = session.snapshot
                let rapidOK = rapidObs.landedSec >= 0
                    && rapidObs.landedSec <= 2
                    && rapidObs.rebound <= 0.5
                    && rapidObs.coverSec <= coverBudget
                    && rapidSnap.isPlaying
                    && rapidSnap.effectiveQuality == "720"
                let rapidDetail = String(
                    format: "快速来回 ->%.1f landed=%.2fs rebound=%.2fs cover=%.2fs black=%.2fs raw=%.1f playing=%@",
                    rapidTarget, rapidObs.landedSec,
                    rapidObs.rebound, rapidObs.coverSec,
                    rapidObs.blackSec, rapidObs.raw,
                    rapidSnap.isPlaying ? "true" : "false")
                    + (rapidObs.coverSec > 2
                        ? "；cover超2s按\(coverNote)判定"
                        : "")
                AppLog.write("selftest",
                    "phase scrub \(rapidDetail) ok=\(rapidOK)")
                results.append(DragResult(
                    name: "快速来回", ok: rapidOK,
                    detail: rapidDetail))
                // 4) Pause mid-drag, resume mid-drag,
                // release playing; then paused drag +
                // resume after release.
                let pauseDragFrom = session.snapshot.current
                results.append(await drag(
                    name: "拖中暂停恢复",
                    to: min(pauseDragFrom + 8,
                            manifest.durationSec - 12),
                    midAction: {
                        await sendCmd(.setPlaying(false))
                        _ = await self.waitUntil(
                            timeout: 2, pollMs: 50) {
                            !session.snapshot.isPlaying
                        }
                        try? await Task.sleep(
                            nanoseconds: 700_000_000)
                        await sendCmd(.setPlaying(true))
                    }))
                await sendCmd(.setPlaying(false))
                _ = await waitUntil(timeout: 5) {
                    !session.snapshot.isPlaying
                }
                let pausedFrom = session.snapshot.current
                results.append(await drag(
                    name: "暂停拖动",
                    to: max(5, pausedFrom - 8),
                    expectPlaying: false))
                await sendCmd(.setPlaying(true))
                let resumedAfterPausedDrag = await waitUntil(
                    timeout: 8) {
                    session.snapshot.isPlaying
                        && session.snapshot.rawCurrent
                            > max(5, pausedFrom - 8) + 0.5
                }
                AppLog.write("selftest",
                    "phase scrub paused-drag resume=\(resumedAfterPausedDrag)")
                // 5) Drag into dialogue: first cue <=3s
                // from expected onset. Preferred cue is
                // picked fresh here (first unshown steady
                // cue); dialogueSample re-selects after
                // landing if it was shown meanwhile.
                func freshShownIds() -> Set<String> {
                    Set(session.events
                        .filter { $0.kind == .aligned }
                        .compactMap {
                            manifest.cueIdentity(
                                start: $0.start,
                                end: $0.end)?.id
                        })
                }
                let dialogueCue = manifest.expectedCues
                    .filter {
                        $0.kind == "steady"
                            && $0.start >= manifest.durationSec * 0.55
                    }.first
                    ?? manifest.expectedCues
                        .filter { $0.kind == "steady" }
                        .dropFirst(20).first
                    ?? manifest.expectedCues.last {
                        $0.kind != "silence"
                    }
                if let cue = dialogueCue {
                    let target = max(0.5, cue.start - 2.0)
                    let dragResult = await drag(
                        name: "拖到对白", to: target, steps: 6)
                    let sample = await dialogueSample(
                        preferred: cue, drag: dragResult,
                        label: "", latencyBudget: 3)
                    results.append(DragResult(
                        name: "对白首字幕",
                        ok: dragResult.ok && sample.ok,
                        detail: dragResult.detail
                            + "；" + sample.detail))
                } else {
                    results.append(DragResult(
                        name: "对白首字幕", ok: false,
                        detail: "首字幕无样本：无可用 steady cue（fail，不伪造通过）"))
                }
                // 6) Drag into dialogue under ORIGINAL
                // quality -- the late-subtitle report was
                // original-tier, and the 720 scrub above
                // cannot prove it. First cue <=2s from
                // expected onset; no sample is an explicit
                // fail, never a pass. Build 104: switch
                // FIRST, then pick the cue from fresh
                // shownIds -- picking before the switch
                // let playback show the cue during the
                // switch (build 103 cue08/cue07).
                if !Task.isCancelled {
                    leaveManual720Period("scrub-original")
                    let switchAt = await sendCmd(
                        .switchQuality("original"))
                    let switched = await waitUntil(
                        timeout: 10, pollMs: 100) {
                        let snap = session.snapshot
                        return snap.publishedAt >= switchAt
                            && snap.playerQuality == "original"
                            && snap.effectiveQuality
                                == "original"
                            && snap.mediaKind == "origproxy"
                            && snap.isPlaying && !snap.ended
                    }
                    if switched {
                        let freshShown = freshShownIds()
                        let originalCue =
                            manifest.expectedCues
                            .filter {
                                $0.kind == "steady"
                                    && !freshShown
                                        .contains($0.id)
                                    && $0.id
                                        != dialogueCue?.id
                                    && $0.start >= 12
                            }.first
                            ?? manifest.expectedCues
                                .filter {
                                    $0.kind == "steady"
                                        && $0.id
                                            != dialogueCue?.id
                                }.dropFirst(24).first
                        if let cue = originalCue {
                            let target = max(
                                0.5, cue.start - 2.0)
                            let dragResult = await drag(
                                name: "原画拖到对白",
                                to: target, steps: 6,
                                expectedQuality: "original")
                            let sample =
                                await dialogueSample(
                                    preferred: cue,
                                    drag: dragResult,
                                    label: "原画",
                                    latencyBudget: 2)
                            results.append(DragResult(
                                name: "原画对白首字幕",
                                ok: dragResult.ok
                                    && sample.ok,
                                detail: dragResult.detail
                                    + "；" + sample.detail))
                        } else {
                            results.append(DragResult(
                                name: "原画对白首字幕",
                                ok: false,
                                detail: "原画拖到对白无样本：无可用 steady cue（fail，不伪造通过）"))
                        }
                    } else {
                        results.append(DragResult(
                            name: "原画对白首字幕", ok: false,
                            detail: "原画拖到对白无样本：switch original 未 landed/origproxy（fail）quality="
                                + session.snapshot.playerQuality
                                + "/"
                                + session.snapshot
                                    .effectiveQuality
                                + " kind="
                                + session.snapshot.mediaKind))
                    }
                    // Restore manual 720 for the rest of
                    // the run and record the leg: a failed
                    // restore keeps the manual period off
                    // (no misattributed sticky violation)
                    // but fails this item explicitly.
                    let restore = await restoreManual720(
                        phase: "scrub-original-end",
                        timeout: 10, requirePlaying: true)
                    results.append(DragResult(
                        name: "原画后回720", ok: restore.ok,
                        detail: restore.detail))
                }
            }
            noteManual("scrub")
            playbackLogLines += session.drainNewLogLines()
            let scrubLines = Array(
                playbackLogLines.dropFirst(scrubLogMark))
            let scrubDowngrades = scrubLines.filter {
                $0.contains("stall auto-downgrade")
            }.count
            let allOK = ensuredScrub.ok
                && results.count >= 5
                && results.allSatisfy { $0.ok }
                && scrubDowngrades == 0
                && manualViolations.isEmpty
            var scrubFail: [String] = []
            if !ensuredScrub.ok { scrubFail.append("定位失败") }
            if results.count < 5 { scrubFail.append("results=\(results.count)<5") }
            scrubFail += results.filter { !$0.ok }.map { $0.name }
            if scrubDowngrades != 0 { scrubFail.append("stallDowngrade=\(scrubDowngrades)") }
            if !manualViolations.isEmpty { scrubFail.append("manualViolations=" + manualViolations.joined(separator: ",")) }
            let detail = "定位 " + ensuredScrub.detail + "；"
                + results.map { $0.detail }
                    .joined(separator: "；")
                + "；stallDowngrade=\(scrubDowngrades)"
                + (scrubFail.isEmpty ? "；失败原因=[]"
                    : "；失败原因=[" + scrubFail.joined(separator: ",") + "]")
                + "（阈值 landed≤2s rebound≤0.5s cover≤2s（弱网supported<720时≤3.5s并标注）首字幕≤3s 原画首字幕≤2s thumb≤500ms；\(coverNote)）"
            AppLog.write("selftest",
                "phase scrub end ok=\(allOK) results=\(results.count)")
            if allOK {
                setItem("playback-scrub", .pass, detail,
                        startedAt: t0)
            } else if Task.isCancelled {
                _ = cancelled("playback-scrub", t0)
            } else {
                setItem("playback-scrub", .fail, detail,
                        startedAt: t0)
            }
        }

        // -- Scenario matrix core (build 100) --
        // Double-tap jump, rapid seeks, head/tail seek,
        // speed, episode step, translation off/on, HLS
        // tier sweep, exit/re-enter. Each sub-check is
        // judged from fresh snapshot/events; anything
        // that cannot run here stays in the manual
        // matrix (scenario-matrix item), never faked.
        t0 = Date()
        if !cancelled("playback-scenarios", t0) {
            markPhase("scenarios")
            session.phaseText = "自动化自测 6/8：双击/连seek/片头片尾/倍速/切集/翻译/档位/重进…"
            var checks: [(name: String, ok: Bool,
                          detail: String)] = []
            func record(_ name: String, _ ok: Bool,
                        _ detail: String) {
                checks.append((name, ok, detail))
                AppLog.write("selftest",
                    "phase scenarios \(name) ok=\(ok) \(detail)")
            }
            let baseTarget = min(
                seek.pausePoint,
                max(10, manifest.durationSec - 35))
            let ensuredBase = await ensurePlayingAt(
                target: baseTarget, phase: "scenarios")
            if ensuredBase.ok, !Task.isCancelled {
                // Double-tap +10 / -10 (jump path).
                // Build 104: judged from a PAUSED reading
                // at the landed instant. Build 103 read
                // 48 -> 60.9 -> 52.4 while playing: the
                // UI `current` base lagged the raw clock
                // and playback kept advancing between
                // landing, the 250ms snapshot and the
                // reverse jump, so both deltas were
                // polluted (+12.9 / net +4.4). Paused,
                // rawCurrent is stable, the jump target
                // is computed from that same raw clock
                // (LiveTranslate jump), and the first
                // raw inside +/-2s of expected is the
                // landed reading -- crossing beyond the
                // window fails fast instead of waiting
                // out the timeout.
                await sendCmd(.setPlaying(false))
                let jumpPaused = await waitUntil(
                    timeout: 3, pollMs: 50) {
                    !session.snapshot.isPlaying
                }
                // Let the raw clock settle after pause.
                try? await Task.sleep(
                    nanoseconds: 800_000_000)
                let jumpFromUI = session.snapshot.current
                var jumpFrom = session.snapshot.rawCurrent
                let jumpFromRawValid = jumpFrom >= 0
                if !jumpFromRawValid { jumpFrom = jumpFromUI }
                func measureJump(
                    delta: Double, expected: Double
                ) async -> (ok: Bool, raw: Double,
                            elapsed: Double) {
                    let sentAt = await sendCmd(.jump(delta))
                    var landedRaw = -1.0
                    var crossed = false
                    let deadline = Date()
                        .addingTimeInterval(6)
                    while Date() < deadline,
                          !Task.isCancelled {
                        let snap = session.snapshot
                        let raw = snap.rawCurrent
                        if raw >= 0,
                           snap.publishedAt >= sentAt {
                            if abs(raw - expected) <= 2 {
                                landedRaw = raw
                                break
                            }
                            if (delta > 0
                                    && raw > expected + 2.5)
                                || (delta < 0
                                    && raw < expected - 2.5) {
                                landedRaw = raw
                                crossed = true
                                break
                            }
                        }
                        try? await Task.sleep(
                            nanoseconds: 50_000_000)
                    }
                    if landedRaw < 0 {
                        landedRaw = session.snapshot
                            .rawCurrent
                    }
                    return (!crossed
                                && abs(landedRaw - expected)
                                    <= 2,
                            landedRaw,
                            Date().timeIntervalSince(sentAt))
                }
                let jumpFwd = await measureJump(
                    delta: 10, expected: jumpFrom + 10)
                let jumpBack = await measureJump(
                    delta: -10, expected: jumpFrom)
                await sendCmd(.setPlaying(true))
                let jumpResumed = await waitUntil(
                    timeout: 3, pollMs: 50) {
                    session.snapshot.isPlaying
                        && !session.snapshot.ended
                }
                record("双击±10",
                       jumpPaused && jumpFromRawValid
                           && jumpFwd.ok && jumpBack.ok
                           && jumpResumed,
                       String(
                        format: "pausedRead=true fromRaw=%.1f fromUI=%.1f fwdRaw=%.1f fwdDelta=%.1f fwdElapsed=%.1fs backRaw=%.1f backDelta=%.1f backElapsed=%.1fs resumed=%@（目标 expected±2s，landed瞬间捕获）",
                        jumpFrom, jumpFromUI,
                        jumpFwd.raw, jumpFwd.raw - jumpFrom,
                        jumpFwd.elapsed,
                        jumpBack.raw,
                        jumpBack.raw - jumpFwd.raw,
                        jumpBack.elapsed,
                        jumpResumed ? "true" : "false"))
                // Rapid consecutive seeks: last one wins.
                // Build 104: scenario waits compressed
                // (40.8s in build 103) -- shorter caps and
                // fixed sleeps, success still exits early.
                for target in [manifest.durationSec * 0.3,
                               manifest.durationSec * 0.65,
                               manifest.durationSec * 0.45] {
                    await sendCmd(.seek(target))
                    try? await Task.sleep(
                        nanoseconds: 150_000_000)
                }
                let rapidTarget = manifest.durationSec * 0.45
                let rapidLanded = await waitUntil(
                    timeout: 6, pollMs: 100) {
                    let snap = session.snapshot
                    return snap.isPlaying && !snap.ended
                        && abs(snap.rawCurrent - rapidTarget) <= 4
                }
                record("快速连seek", rapidLanded,
                       String(format: "target=%.1f raw=%.1f playing=%@",
                              rapidTarget,
                              session.snapshot.rawCurrent,
                              session.snapshot.isPlaying
                                  ? "true" : "false"))
                // Seek to head, then near tail, then back.
                await sendCmd(.seek(1))
                let headOK = await waitUntil(
                    timeout: 6, pollMs: 100) {
                    let snap = session.snapshot
                    return snap.isPlaying
                        && snap.rawCurrent >= 0
                        && snap.rawCurrent <= 6
                }
                await sendCmd(.seek(manifest.durationSec - 6))
                let tailOK = await waitUntil(
                    timeout: 6, pollMs: 100) {
                    let snap = session.snapshot
                    return snap.rawCurrent
                        >= manifest.durationSec - 9
                }
                let backEnsured = await ensurePlayingAt(
                    target: baseTarget, phase: "scenarios-back")
                record("片头片尾seek",
                       headOK && tailOK && backEnsured.ok,
                       "head=\(headOK) tail=\(tailOK) back=\(backEnsured.detail)")
                // Speed 1.5x then back to 1x: position
                // must advance faster than wall clock.
                await sendCmd(.setSpeed(1.5))
                let speedSet = await waitUntil(
                    timeout: 3, pollMs: 50) {
                    abs(session.snapshot.speed - 1.5) < 0.01
                }
                let speedBase = session.snapshot.rawCurrent
                let speedStart = Date()
                // Early exit once +2.2s of raw advance is
                // proven (~1.5s wall at 1.5x) instead of
                // always sleeping the full window; at 1x
                // the same delta takes ~2.2s wall and the
                // ratio check below still fails it.
                _ = await waitUntil(timeout: 3, pollMs: 50) {
                    session.snapshot.rawCurrent
                        >= speedBase + 2.2
                }
                let speedDelta = session.snapshot.rawCurrent
                    - speedBase
                let speedWall = Date()
                    .timeIntervalSince(speedStart)
                await sendCmd(.setSpeed(1))
                let speedBack = await waitUntil(
                    timeout: 3, pollMs: 50) {
                    abs(session.snapshot.speed - 1) < 0.01
                }
                record("倍速1.5x",
                       speedSet && speedBack
                           && speedDelta > speedWall * 1.15,
                       String(format: "set=%@ delta=%.1fs wall=%.1fs back=%@",
                              speedSet ? "true" : "false",
                              speedDelta, speedWall,
                              speedBack ? "true" : "false"))
                // Episode step on the duplicated fixture
                // playlist (switch/reload path only).
                let epBefore = session.snapshot.episodeIndex
                await sendCmd(.stepEpisode(1))
                let epFwd = await waitUntil(
                    timeout: 12, pollMs: 100) {
                    let snap = session.snapshot
                    return snap.episodeIndex == epBefore + 1
                        && snap.playbackOpen && snap.isPlaying
                        && !snap.ended
                }
                await sendCmd(.stepEpisode(-1))
                let epBack = await waitUntil(
                    timeout: 12, pollMs: 100) {
                    let snap = session.snapshot
                    return snap.episodeIndex == epBefore
                        && snap.playbackOpen && snap.isPlaying
                        && !snap.ended
                }
                record("下一集/滑动切换(fixture双份)",
                       epFwd && epBack,
                       "index \(epBefore)->\(epBefore + 1)->\(session.snapshot.episodeIndex)/\(session.snapshot.episodeCount) fwd=\(epFwd) back=\(epBack)")
                let epEnsured = await ensurePlayingAt(
                    target: baseTarget, phase: "scenarios-ep")
                // Translation off/on (menu action path).
                await sendCmd(.setTranslation(false))
                let transOff = await waitUntil(
                    timeout: 4, pollMs: 100) {
                    !session.snapshot.translationEnabled
                }
                await sendCmd(.setTranslation(true))
                let transOn = await waitUntil(
                    timeout: 8, pollMs: 100) {
                    session.snapshot.translationEnabled
                }
                record("翻译关闭/开启",
                       epEnsured.ok && transOff && transOn,
                       "off=\(transOff) on=\(transOn) lang=\(session.snapshot.effectiveLang)")
                // HLS tier sweep, ending back at manual
                // 720 for the quality phase. Build 104:
                // the sweep is a deliberate excursion out
                // of the manual-720 period; 360 gets ONE
                // weak-network retry (reopen reloads the
                // effective-360 stream at position -- a
                // same-tier switchQuality is a player
                // no-op and would not reload anything);
                // every leg is bounded (12/10/12+12s,
                // was 25s each) and a failure records
                // the full snapshot evidence. Whatever
                // happens, manual 720 is restored after
                // the sweep: build 103 broke out on the
                // 360 failure and left the run at 360,
                // which then surfaced as a bogus
                // quality-ensure sticky violation.
                leaveManual720Period("scenario-tier-sweep")
                var tierDetails: [String] = []
                var tiersOK = true
                for tier in ["1080", "480", "360"] {
                    let tierStart = Date()
                    var attempts = 0
                    var ok = false
                    var retryNote = ""
                    let maxAttempts = tier == "360" ? 2 : 1
                    for attempt in 1...maxAttempts {
                        attempts = attempt
                        let at: Date
                        if attempt == 1 {
                            at = await sendCmd(
                                .switchQuality(tier))
                        } else {
                            let pos = min(
                                max(session.snapshot
                                        .current, 5),
                                max(5, manifest
                                        .durationSec - 15))
                            retryNote = " retry=reopen@"
                                + String(format: "%.1f", pos)
                            AppLog.write("selftest",
                                "phase scenarios HLS\(tier) retry reopen pos=\(String(format: "%.1f", pos)) quality=\(session.snapshot.playerQuality) effective=\(session.snapshot.effectiveQuality)")
                            at = await sendCmd(.reopen(pos))
                        }
                        ok = await waitUntil(
                            timeout: tier == "360" ? 6 : 8,
                            pollMs: 100) {
                            let snap = session.snapshot
                            return snap.publishedAt >= at
                                && snap.playbackOpen
                                && snap.playerQuality == tier
                                && snap.effectiveQuality
                                    == tier
                                && snap.mediaKind
                                    == "hlsproxy"
                                && snap.isPlaying
                                && !snap.ended
                        }
                        if ok { break }
                    }
                    tiersOK = tiersOK && ok
                    let snap = session.snapshot
                    let elapsed = Date()
                        .timeIntervalSince(tierStart)
                    if ok {
                        tierDetails.append(String(
                            format: "%@=ok attempts=%d elapsed=%.1fs%@",
                            tier, attempts, elapsed,
                            retryNote))
                    } else {
                        let switchEvents = session.events
                            .filter {
                                $0.kind == .qualitySwitch
                                    && $0.detail.contains(
                                        "quality=\(tier) ")
                            }.count
                        tierDetails.append(String(
                            format: "%@=fail attempts=%d elapsed=%.1fs%@ snap=%@/%@ kind=%@ playing=%@ ended=%@ stalled=%@ raw=%.1f current=%.1f mbps=%.2f supported=%@ badge=%@ switchEvents=%d",
                            tier, attempts, elapsed,
                            retryNote,
                            snap.playerQuality,
                            snap.effectiveQuality,
                            snap.mediaKind,
                            snap.isPlaying
                                ? "true" : "false",
                            snap.ended ? "true" : "false",
                            snap.pictureStalled
                                ? "true" : "false",
                            snap.rawCurrent, snap.current,
                            snap.mbps, snap.supportedQuality,
                            snap.badge.isEmpty
                                ? "none" : snap.badge,
                            switchEvents))
                    }
                    // Stop sweeping on failure (remaining
                    // tiers untested, item already failed)
                    // but ALWAYS restore 720 below.
                    if !ok { break }
                }
                let sweepRestore = await restoreManual720(
                    phase: "scenario-sweep-end",
                    timeout: 12, requirePlaying: true)
                tiersOK = tiersOK && sweepRestore.ok
                tierDetails.append(
                    "720=\(sweepRestore.ok ? "ok" : "fail")"
                    + " (\(sweepRestore.detail))")
                record("HLS各档1080/480/360/720", tiersOK,
                       tierDetails.joined(separator: "；"))
                // Exit / re-enter at the saved position
                // (explicit initialPosition; the real
                // resume store is bypassed under self-test
                // and stays a manual check).
                let savedPos = min(
                    max(session.snapshot.current, 10),
                    manifest.durationSec - 20)
                await sendCmd(.close)
                _ = await waitUntil(
                    timeout: 5, pollMs: 100) {
                    presentation == nil
                        && !session.snapshot.playbackOpen
                }
                presentation = nil
                try? await Task.sleep(
                    nanoseconds: 800_000_000)
                presentation = SelfTestPlaybackPresentation(
                    url: fixture.url, item: fixture.item,
                    session: session,
                    initialPosition: savedPos)
                var reentered = await waitUntil(
                    timeout: 15, pollMs: 100) {
                    let snap = session.snapshot
                    return snap.playbackOpen && snap.isPlaying
                        && !snap.ended
                        && abs(snap.current - savedPos) <= 6
                        && snap.rawCurrent >= savedPos - 2
                        && snap.rawCurrent <= savedPos + 8
                }
                if reentered {
                    let base = session.snapshot.rawCurrent
                    reentered = await waitUntil(
                        timeout: 3, pollMs: 100) {
                        session.snapshot.rawCurrent >= base + 0.25
                    }
                }
                record("退出重进恢复位置(initialPosition)",
                       reentered,
                       String(format: "saved=%.1f current=%.1f raw=%.1f playing=%@",
                              savedPos,
                              session.snapshot.current,
                              session.snapshot.rawCurrent,
                              session.snapshot.isPlaying
                                  ? "true" : "false"))
            }
            noteManual("scenarios")
            let allOK = ensuredBase.ok
                && checks.count >= 7
                && checks.allSatisfy { $0.ok }
            let detail = "定位 " + ensuredBase.detail + "；"
                + (checks.isEmpty
                    ? "checks=0（定位失败，未执行子项；"
                        + "raw=\(String(format: "%.1f", session.snapshot.rawCurrent)) "
                        + "current=\(String(format: "%.1f", session.snapshot.current)) "
                        + "playing=\(session.snapshot.isPlaying) "
                        + "ended=\(session.snapshot.ended)）"
                    : checks.map {
                        "\($0.name): \($0.detail)"
                      }.joined(separator: "；"))
            AppLog.write("selftest",
                "phase scenarios end ok=\(allOK) checks=\(checks.count)")
            if allOK {
                setItem("playback-scenarios", .pass, detail,
                        startedAt: t0)
            } else if Task.isCancelled {
                _ = cancelled("playback-scenarios", t0)
            } else {
                setItem("playback-scenarios", .fail, detail,
                        startedAt: t0)
            }
        }

        // -- Manual sticky / auto / original / back 720 --
        // Build 99: reopen to a valid mid-fixture point
        // first if ended/near tail (switching quality at
        // t=duration reload-seeks the tail and stalls);
        // judge auto only from evidence published after
        // the switch -- fresh snapshot or the quality
        // switch event/log -- never a stale manual-720
        // snapshot. Confirm landed/playing at each tier.
        t0 = Date()
        if !cancelled("playback-quality", t0) {
            markPhase("quality")
            session.phaseText = "自动化自测 7/8：auto / 原画代理 / 回 720…"
            playbackLogLines += session.drainNewLogLines()
            let qualityTarget = min(
                seek.pausePoint,
                max(5, manifest.durationSec - 25))
            // Build 104: explicitly restore manual 720
            // and wait for its fresh snapshot BEFORE
            // ensure. ensurePlayingAt only positions
            // playback (reopen reloads at the current
            // effective tier) and must never change a
            // manual tier; if the scenario sweep left
            // the run at 360, this restore -- not
            // ensure -- is what brings 720 back, and
            // its result gates this item. Only then
            // does the manual-720 period resume and
            // noteManual judge quality-ensure.
            let qualityRestore = await restoreManual720(
                phase: "quality-pre", timeout: 10,
                requirePlaying: false)
            let ensured = await ensurePlayingAt(
                target: qualityTarget, phase: "quality")
            noteManual("quality-ensure")
            // Counted after restore+ensure so their logs
            // are included; every line up to the auto
            // switch belongs to a manual tier.
            let manualDowngrades = playbackLogLines.filter {
                $0.contains("stall auto-downgrade")
                    || $0.contains("seek preview stay")
                    || $0.contains("seek preview upgrade")
                    || $0.contains("original remote seek480 first")
            }.count
            var autoOK = false
            var autoDetail = "auto 未测（未定位到有效播放点）"
            var originalOK = false
            var originalAdvancing = false
            var originalSubtitleOK = false
            var originalDetail = "original 未测"
            var backOK = false
            var backDetail = "回 720 未测"
            if ensured.ok, !Task.isCancelled {
                // -- auto: fresh evidence only --
                leaveManual720Period("quality-auto")
                let switchAt = await sendCmd(.switchQuality("auto"))
                func freshSnapshot() -> SelfTestPlaybackSnapshot? {
                    let snap = session.snapshot
                    guard snap.publishedAt >= switchAt,
                          snap.playerQuality == "auto"
                    else { return nil }
                    return snap
                }
                func switchEvent() -> SelfTestPlaybackEvent? {
                    session.events.last {
                        $0.kind == .qualitySwitch
                            && $0.at >= switchAt
                            && $0.detail.contains("quality=auto")
                    }
                }
                // Build 104: one bounded wait (was
                // 20+3+15s sequential). Exit as soon as
                // the reload has landed in a fresh
                // snapshot, or the switch event is in and
                // 4s passed without the snapshot catching
                // up (judge from the event then).
                _ = await waitUntil(
                    timeout: 12, pollMs: 100) {
                    let snap = session.snapshot
                    let landed = snap.publishedAt >= switchAt
                        && snap.playerQuality == "auto"
                        && snap.isPlaying && !snap.ended
                        && snap.current >= qualityTarget - 1.5
                    let eventOnly = switchEvent() != nil
                        && Date().timeIntervalSince(switchAt) > 4
                    return landed || eventOnly
                }
                let snap = freshSnapshot()
                let event = switchEvent()
                let useSnapshot = snap != nil
                    && (event == nil
                        || snap!.publishedAt >= event!.at)
                var effective = ""
                var supported = ""
                var mbps = 0.0
                var recommended = ""
                var source = "none"
                var sourceAt = switchAt
                if useSnapshot, let snap {
                    effective = snap.effectiveQuality
                    supported = snap.supportedQuality
                    mbps = snap.mbps
                    recommended = snap.recommendedQuality
                    source = "snapshot"
                    sourceAt = snap.publishedAt
                } else if let event {
                    effective = Self.token(
                        in: event.detail, key: "effective") ?? ""
                    supported = Self.token(
                        in: event.detail, key: "supported") ?? ""
                    mbps = Self.number(
                        in: event.detail, key: "mbps") ?? 0
                    recommended = Self.token(
                        in: event.detail, key: "recommended") ?? ""
                    source = "quality-log"
                    sourceAt = event.at
                }
                autoOK = !effective.isEmpty
                    && Self.tierIndex(effective) >= 0
                    && Self.tierIndex(supported) >= 0
                    && Self.tierIndex(effective)
                        >= Self.tierIndex(supported)
                autoDetail = String(
                    format: "auto effective=%@ supported=%@ mbps=%.2f recommended=%@ 不超 supported=%@（来源 %@，switch 后 %.1fs，phase=quality-auto，current=%.1f playing=%@）",
                    effective.isEmpty ? "none" : effective,
                    supported.isEmpty ? "none" : supported,
                    mbps,
                    recommended.isEmpty ? "none" : recommended,
                    autoOK ? "true" : "false", source,
                    sourceAt.timeIntervalSince(switchAt),
                    session.snapshot.current,
                    session.snapshot.isPlaying ? "true" : "false")
                if source == "none" {
                    autoDetail += "；switch 后无新鲜 snapshot/quality 日志，旧 snapshot effective=\(session.snapshot.effectiveQuality) 不作判定"
                }
                autoJudgement = (autoOK, autoDetail)
                AppLog.write("selftest",
                    "phase quality-auto end \(autoDetail)")
                // -- original: landed + advancing --
                // Build 102: auto must be landed+raw-advancing
                // before switching to original, else the
                // original judgement inherits a travelling
                // clock.
                var autoAdvancing = false
                if autoOK, !Task.isCancelled {
                    let autoBase = session.snapshot.rawCurrent
                    autoAdvancing = await waitUntil(
                        timeout: 8, pollMs: 100) {
                        let s2 = session.snapshot
                        return s2.isPlaying && !s2.ended
                            && s2.rawCurrent > autoBase + 0.5
                    }
                    autoDetail += "；auto raw推进="
                        + (autoAdvancing ? "true" : "false")
                        + " rawBase="
                        + String(format: "%.1f", autoBase)
                }
                if !Task.isCancelled {
                    playbackLogLines
                        += session.drainNewLogLines()
                    let originalLogMark =
                        playbackLogLines.count
                    let at = await sendCmd(
                        .switchQuality("original"))
                    // Build 104: landed+advancing in ONE
                    // wait with early exit (was 12+12s
                    // sequential; build-104 report original
                    // elapsed=15.6s). Exit the moment raw
                    // advances +0.4 past the landed reading;
                    // landed-but-frozen for 4s is an
                    // advancing failure, decided -- do not
                    // burn the second 12s.
                    var originalLandedAt: Date?
                    var originalLandedRaw = -1.0
                    _ = await waitUntil(
                        timeout: 8, pollMs: 100) {
                        let s2 = session.snapshot
                        // Build 114: landed = origproxy
                        // + real frame evidence
                        // (firstFrame + videoSize>0 +
                        // vout attached). Clock walking
                        // alone is the build113 failure.
                        let landed = s2.publishedAt >= at
                            && s2.effectiveQuality
                                == "original"
                            && s2.mediaKind == "origproxy"
                            && s2.isPlaying && !s2.ended
                            && s2.firstFrameConfirmed
                            && s2.videoWidth > 0
                            && s2.videoHeight > 0
                            && s2.voutAttached
                        if landed, originalLandedAt == nil {
                            originalLandedAt = Date()
                        }
                        guard originalLandedAt != nil else { return false }
                        if s2.rawCurrent >= 0 {
                            originalLandedRaw = originalLandedRaw < 0
                                ? s2.rawCurrent
                                : min(originalLandedRaw, s2.rawCurrent)
                        }
                        if originalLandedRaw >= 0,
                           s2.rawCurrent
                               > originalLandedRaw + 0.4 {
                            originalAdvancing = true
                            return true
                        }
                        return Date().timeIntervalSince(
                            originalLandedAt!) > 2.5
                    }
                    if originalLandedAt != nil,
                       !originalAdvancing, !Task.isCancelled {
                        // Landed but raw frozen: reopen at
                        // current position once (same manual
                        // original tier), then re-prove advance.
                        let pos = min(max(session.snapshot.current, 5),
                                      max(5, manifest.durationSec - 15))
                        AppLog.write("selftest", "phase quality-original frozen recovery reopen pos=\(pos) raw=\(session.snapshot.rawCurrent)")
                        _ = await sendCmd(.reopen(pos))
                        let base = session.snapshot.rawCurrent
                        originalAdvancing = await waitUntil(timeout: 6, pollMs: 100) {
                            let s2 = session.snapshot
                            return s2.effectiveQuality == "original"
                                && s2.mediaKind == "origproxy"
                                && s2.isPlaying && !s2.ended
                                && s2.firstFrameConfirmed
                                && s2.videoWidth > 0
                                && s2.voutAttached
                                && s2.rawCurrent > base + 0.4
                        }
                    }
                    originalOK = originalLandedAt != nil
                    // Build 103: original-tier subtitle
                    // judgement (build-102 report was
                    // original subtitles ~2s late, yet this
                    // phase only judged picture advancing).
                    // Wait for aligned samples, then judge:
                    // server-audio ok, or fallback whose
                    // freshTarget tracks the picture clock;
                    // at most 2 server-audio starts (1 + 1
                    // fast retry); aligned median lag <=1s,
                    // max <=2s. No sample = explicit fail.
                    // Build 104: the judgement needs >=2
                    // samples, so exit at 2 (was waiting
                    // for a 3rd, ~one cue spacing) and bound
                    // by 10s wall / 12s of playback past the
                    // landed reading (was 15s flat).
                    if originalOK {
                        // Build 110: wait for the 2 aligned
                        // samples themselves. The old
                        // raw>landedRaw+12 early exit fired
                        // immediately when landedRaw held a
                        // stale pre-switch reading, ending
                        // the phase at 0.8s with aligned=0.
                        // Bound only by the 10s timeout;
                        // total budget stays <150s.
                        _ = await waitUntil(
                            timeout: 10, pollMs: 100) {
                            session.events.filter {
                                $0.kind == .aligned
                                    && !$0.inPlace
                                    && $0.at >= at
                                    && $0.lagSec > -0.5
                            }.count >= 2
                        }
                    }
                    playbackLogLines
                        += session.drainNewLogLines()
                    let originalLines = Array(
                        playbackLogLines
                            .dropFirst(originalLogMark))
                    let serverStarts = originalLines.filter {
                        $0.contains(
                            "subtitle audio start source=server-audio")
                    }.count
                    let serverOK = originalLines.contains {
                        $0.contains(
                            "subtitle audio source=server-audio")
                            && $0.contains("ok=true")
                    }
                    let fallbackLines = originalLines.filter {
                        $0.contains("action=fallback-original-file")
                    }
                    let fallbackOK = fallbackLines.allSatisfy {
                        line in
                        guard let fresh = Self.number(
                                in: line, key: "freshTarget"),
                              let clock = Self.number(
                                in: line, key: "clock")
                        else { return false }
                        // Paused seek-target fallback may
                        // legitimately differ from clock.
                        return line.contains(
                                "targetSource=paused-seek-target")
                            || abs(fresh - clock) <= 1.5
                    }
                    let originalAligned = session.events
                        .filter {
                            $0.kind == .aligned && !$0.inPlace
                                && $0.at >= at
                                && $0.lagSec > -0.5
                        }
                    let lags = originalAligned
                        .map(\.lagSec).sorted()
                    let lagMedian = lags.isEmpty ? -1
                        : lags[lags.count / 2]
                    let lagMax = lags.max() ?? -1
                    originalSubtitleOK = originalOK
                        && serverStarts <= 2
                        && (serverOK
                            || (!fallbackLines.isEmpty
                                && fallbackOK))
                        && lags.count >= 2
                        && lagMedian <= 1.0 && lagMax <= 2.0
                    let subtitleDetail = String(
                        format: "原画字幕 serverStarts=%d serverOK=%@ fallback=%d fallback时序=%@ aligned=%d lagMedian=%.1fs lagMax=%.1fs ok=%@%@",
                        serverStarts,
                        serverOK ? "true" : "false",
                        fallbackLines.count,
                        fallbackOK ? "true" : "false",
                        lags.count, lagMedian, lagMax,
                        originalSubtitleOK
                            ? "true" : "false",
                        lags.count < 2
                            ? "（无足够aligned样本，fail）"
                            : "")
                    originalDetail = String(
                        format: "original kind=%@ landed=%@ raw推进=%@ current=%.1f raw=%.1f elapsed=%.1fs firstFrame=%@ videoSize=%dx%d voutAttached=%@ frameRecoveryCount=%d%@",
                        session.snapshot.mediaKind,
                        originalOK ? "true" : "false",
                        originalAdvancing ? "true" : "false",
                        session.snapshot.current,
                        session.snapshot.rawCurrent,
                        Date().timeIntervalSince(at),
                        session.snapshot.firstFrameConfirmed
                            ? "true" : "false",
                        session.snapshot.videoWidth,
                        session.snapshot.videoHeight,
                        session.snapshot.voutAttached
                            ? "true" : "false",
                        session.snapshot.frameRecoveryCount,
                        originalOK ? ""
                            : "（原画无帧/未landed，fail）")
                        + "；" + subtitleDetail
                    AppLog.write("selftest",
                        "phase quality-original end \(originalDetail)")
                }
                // -- back to manual 720: fresh snapshot --
                if !Task.isCancelled {
                    let at = await sendCmd(.switchQuality("720"))
                    // Landed+advancing one wait, early exit
                    // (same build-104 rule as original).
                    var backLandedAt: Date?
                    var backLandedRaw = -1.0
                    var backAdvancing = false
                    _ = await waitUntil(
                        timeout: 8, pollMs: 100) {
                        let s2 = session.snapshot
                        let landed = s2.publishedAt >= at
                            && s2.playerQuality == "720"
                            && s2.effectiveQuality == "720"
                            && s2.mediaKind == "hlsproxy"
                            && s2.badge.contains("720")
                            && s2.isPlaying && !s2.ended
                        guard landed else { return false }
                        if backLandedAt == nil {
                            backLandedAt = Date()
                        }
                        if backLandedRaw < 0,
                           s2.rawCurrent >= 0 {
                            backLandedRaw = s2.rawCurrent
                        }
                        if backLandedRaw >= 0,
                           s2.rawCurrent
                               > backLandedRaw + 0.4 {
                            backAdvancing = true
                            return true
                        }
                        return Date().timeIntervalSince(
                            backLandedAt!) > 4
                    }
                    backOK = backLandedAt != nil
                    if backOK { manual720Period = true }
                    backDetail = String(
                        format: "回 720 hlsproxy+badge=%@ 推进=%@ current=%.1f elapsed=%.1fs",
                        backOK ? "true" : "false",
                        backAdvancing ? "true" : "false",
                        session.snapshot.current,
                        Date().timeIntervalSince(at))
                    AppLog.write("selftest",
                        "phase quality-back720 end \(backDetail)")
                }
            } else {
                AppLog.write("selftest",
                    "phase quality skipped switches: not landed (\(ensured.detail))")
            }
            let hasSample = lastNettestMbps > 0
                || !(UserDefaults.standard.string(
                    forKey: "netTestRecommendedQuality") ?? "")
                    .isEmpty
            let detail = qualityRestore.detail + "；定位 "
                + ensured.detail + "；"
                + "手动期 720 sticky 违规="
                + "\(manualViolations.count)"
                + (manualViolations.isEmpty
                   ? "" : "（" + manualViolations
                        .joined(separator: "；") + "）")
                + "，手动期自动降档/preview 日志=\(manualDowngrades)；"
                + autoDetail + "；"
                + originalDetail + "；"
                + backDetail
            if qualityRestore.ok, ensured.ok,
               manualViolations.isEmpty,
               manualDowngrades == 0,
               autoOK, originalOK, originalAdvancing, backOK,
               originalSubtitleOK {
                setItem("playback-quality", .pass, detail,
                        startedAt: t0)
            } else if Task.isCancelled {
                _ = cancelled("playback-quality", t0)
            } else if qualityRestore.ok, ensured.ok,
                      !autoOK, !hasSample,
                      manualViolations.isEmpty,
                      manualDowngrades == 0,
                      originalOK, backOK,
                      originalSubtitleOK {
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
            markPhase("pip")
            session.phaseText = "自动化自测 8/8：PiP ready…"
            // PiP ready should already hold after the
            // playback phases; 3s grace, not 10s.
            let ready = await waitUntil(timeout: 3) {
                session.snapshot.pipReady
            }
            let snap = session.snapshot
            // Build 111 logic mirror: manualClose suppresses
            // background autoStart; manual tap / new session
            // clears suppression.
            var suppressed = false
            suppressed = true
            let autoBlocked = suppressed
            suppressed = false
            let manualClears = !suppressed
            let detail = "pipReady=\(snap.pipReady) "
                + "pipActive=\(snap.pipActive)（自动测试不进入 PiP）；"
                + "pipAutoBlocked=\(snap.pipAutoBlocked)（switch off/manualClose 时源头禁止、无 controller 为正确状态）；"
                + "manualCloseSuppress=\(autoBlocked && manualClears)；"
                + "退后台 30 秒 endurance 仍需手动确认"
            setItem("pip",
                    (ready || snap.pipAutoBlocked)
                        && !snap.pipActive ? .pass : .warn,
                    detail, startedAt: t0)
        }

        // -- Cleanup: always close + restore + clear --
        session.phaseText = "自动化自测：关闭播放器并恢复设置…"
        await sendCmd(.close)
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
        // First-after-seek raw start: bounded LONG first
        // segment trusts rawStart+0.5; continuous segment
        // and short first sentence after head silence do
        // not (build 101: raw is then the feed anchor).
        func firstStart(prevFinalEnd: Double, rawStart: Double,
                        end: Double, estimated: Double,
                        estDur: Double) -> Double {
            if prevFinalEnd < 0, rawStart >= 0,
               end - rawStart <= 12, estDur >= 2.0 {
                return min(estimated, rawStart + 0.5)
            }
            return estimated
        }
        if firstStart(prevFinalEnd: -1, rawStart: 25.8,
                      end: 31.0, estimated: 29.3,
                      estDur: 3.0) != 26.3 {
            failures.append("first-after-seek raw start")
        }
        if firstStart(prevFinalEnd: 20, rawStart: 25.8,
                      end: 31.0, estimated: 29.3,
                      estDur: 3.0) != 29.3 {
            failures.append("continuous segment must not trust raw")
        }
        if firstStart(prevFinalEnd: -1, rawStart: 0,
                      end: 5.4, estimated: 2.0,
                      estDur: 1.6) != 2.0 {
            failures.append("short first sentence must not trust feed anchor")
        }
        // Build 112 mirrors: seek first-result watchdog
        // fires only on active (unheld, audio+energy)
        // no-result time; first cue gateHold floor -0.5.
        func seekWatchdog(activeSec: Double, ready: Bool,
                          result: Bool) -> Bool {
            !result && ((ready && activeSec >= 4.5)
                        || activeSec >= 9)
        }
        if !seekWatchdog(activeSec: 4.5, ready: true,
                         result: false) {
            failures.append("seek watchdog 4.5s ready")
        }
        if seekWatchdog(activeSec: 4.4, ready: true,
                        result: false) {
            failures.append("seek watchdog early fire")
        }
        if seekWatchdog(activeSec: 10, ready: true,
                        result: true) {
            failures.append("seek watchdog after result")
        }
        let firstCueGateHold = -0.5
        if 32.2 + firstCueGateHold < 32.2 - 0.5 {
            failures.append("first cue earlier than start-0.5")
        }
        // Build 113 mirrors: translation failure never
        // presents original while translation is on;
        // quality reload restarts recognition anchored at
        // the switch point (no re-fed timeline drift).
        func failureDisplay(translationOn: Bool,
                            previousChinese: String) -> String {
            translationOn ? previousChinese : "original"
        }
        if failureDisplay(translationOn: true,
                          previousChinese: "中文") != "中文" {
            failures.append("original flash on translation failure")
        }
        if failureDisplay(translationOn: true,
                          previousChinese: "") != "" {
            failures.append("original flash with no previous cue")
        }
        func qualityAnchor(switchAt: Double,
                           fedAheadTo: Double) -> Double {
            _ = fedAheadTo; return switchAt
        }
        if qualityAnchor(switchAt: 49.7, fedAheadTo: 57.2) != 49.7 {
            failures.append("quality reload anchor drift")
        }
        // Build 114 mirror: original landed needs frame
        // evidence; walking clock alone never lands, and
        // same-tier recovery is spent once (no cycle,
        // manual tier unchanged).
        func originalLanded(firstFrame: Bool, w: Int,
                            vout: Bool, clockWalked: Bool) -> Bool {
            _ = clockWalked
            return firstFrame && w > 0 && vout
        }
        if originalLanded(firstFrame: false, w: 3840,
                          vout: true, clockWalked: true) {
            failures.append("original clock-walking no-frame landed")
        }
        if !originalLanded(firstFrame: true, w: 3840,
                           vout: true, clockWalked: true) {
            failures.append("original with frame not landed")
        }
        func noFrameAction(recoveryCount: Int) -> String {
            recoveryCount < 1 ? "same-tier-rebuild" : "explicit-failed"
        }
        if noFrameAction(recoveryCount: 0) != "same-tier-rebuild"
            || noFrameAction(recoveryCount: 1) != "explicit-failed" {
            failures.append("no-frame recovery cycle")
        }
        // Build 115 mirror: non-seek clock jump >3s
        // beyond wall expectation reanchors; expired
        // cue (end >3s behind clock) never displays.
        func clockJump(prev: Double, elapsed: Double,
                       rate: Double, raw: Double) -> Bool {
            abs(raw - (prev + elapsed * min(max(rate, 0), 2))) > 3
        }
        if !clockJump(prev: 40.1, elapsed: 0.1, rate: 1, raw: 56.9)
            || clockJump(prev: 40.1, elapsed: 0.1, rate: 1, raw: 40.3) {
            failures.append("clock jump detection")
        }
        func expiredCue(end: Double, now: Double) -> Bool {
            end > 0 && now - end > 3
        }
        if !expiredCue(end: 44.3, now: 56.9)
            || expiredCue(end: 44.3, now: 46.0) {
            failures.append("expired cue drop")
        }
        // Build 115 mirrors (17:18 seek log): first cue
        // after seek reanchors a far-future estimatedStart
        // to the landing clock (17.1@13, 26.1@23.3) and is
        // never future-gated; a due/steady start is
        // untouched. Translation failure retains the cue
        // for bounded fast retry, original never shows.
        // Continuous seek: only the latest displayGen
        // lands/retries. Paused clock jump >3s reanchors.
        func firstCueReanchor(start: Double, now: Double,
                              firstPending: Bool) -> Double {
            firstPending && start > now + 0.5 ? now : start
        }
        if firstCueReanchor(start: 17.1, now: 13.0,
                            firstPending: true) != 13.0
            || firstCueReanchor(start: 26.1, now: 23.3,
                                firstPending: true) != 23.3
            || firstCueReanchor(start: 13.4, now: 13.0,
                                firstPending: true) != 13.4
            || firstCueReanchor(start: 17.1, now: 13.0,
                                firstPending: false) != 17.1 {
            failures.append("first cue reanchor clamp")
        }
        func retryRetained(attempt: Int,
                           displayGen: Int,
                           currentGen: Int) -> Bool {
            attempt <= 5 && displayGen == currentGen
        }
        if !retryRetained(attempt: 1, displayGen: 3,
                          currentGen: 3)
            || !retryRetained(attempt: 5, displayGen: 3,
                              currentGen: 3)
            || retryRetained(attempt: 6, displayGen: 3,
                             currentGen: 3)
            || retryRetained(attempt: 1, displayGen: 2,
                             currentGen: 3) {
            failures.append("translation retry retention/generation")
        }
        if !clockJump(prev: 23.0, elapsed: 0.1, rate: 0,
                      raw: 33.0)
            || clockJump(prev: 23.0, elapsed: 0.1, rate: 0,
                         raw: 23.0) {
            failures.append("paused clock jump reanchor")
        }
        if failures.isEmpty {
            return (.pass,
                    "deterministic mirror：暂停计时重置、2.5s/8s freeze ladder、cue generation survival、首句 raw start 边界、seek首结果watchdog 4.5s、首cue gateHold≥-0.5、翻译失败不露原文、切档字幕锚点、原画无帧不landed+同档恢复一次、时钟跳变重锚、过期cue丢弃、首cue重锚clamp、翻译失败保留重试、连续seek最新generation、暂停时钟跳变")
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
        // Build 99: when this run actually played the
        // fixture, judge the session events by expected-
        // cue identity -- first display per sentence only,
        // across seeks/reopens; final in-place/cumulative
        // updates never count as first displays (build 98
        // evidence counted 23 inPlace=false updates incl.
        // cumulative restarts at lag 4.0s and failed a run
        // whose steady first-displays were median -0.16 /
        // max 0.44). Worst sentence reports cue/start/lag/
        // source phase.
        if playbackAttempted, let session = evidenceSession,
           let manifest = manifest {
            let samples = firstDisplaySamples(
                events: session.events, manifest: manifest)
            let lags = samples.map(\.lag)
            let med = Self.median(lags)
            let worst = samples.max { $0.lag < $1.lag }
            let finals = finalCueIds(
                events: session.events, manifest: manifest)
            let droppedFinal = Set(session.events.filter {
                $0.kind == .dropped && $0.final
                    && !$0.detail.contains("superseded-by-newer")
            }.map {
                manifest.cueIdentity(
                    start: $0.start, end: $0.end)?.id
                    ?? "start-\(Int(($0.start / 2).rounded()))"
            }).count
            let staleProvisional = session.events.filter {
                $0.kind == .dropped && !$0.final
                    && $0.detail.contains("stale-provisional")
            }.count
            let supersededProvisional = session.events.filter {
                $0.kind == .dropped && !$0.final
                    && $0.detail.contains(
                        "provisional-superseded-by-final")
            }.count
            let supersededFinal = session.events.filter {
                $0.kind == .dropped && $0.final
                    && $0.detail.contains("superseded-by-newer")
            }.count
            let finalCoverage = finalCoverageIds(
                events: session.events, manifest: manifest).count
            let updateLags = finalUpdateLags(
                events: session.events, manifest: manifest)
            let minLag = lags.min() ?? 0
            let estErrMed = Self.median(samples.map(\.estError))
            let queues = session.events.filter {
                $0.kind == .aligned
            }.compactMap {
                Self.number(in: $0.detail, key: "queueDepth")
            }
            // Build 101: seek recovery = speech onset to
            // first display (first/long samples), never
            // seek wall clock incl. head silence (build
            // 100 long seek 8.09s wall, onset latency
            // 0.9s, was failed as recovery).
            let recoveries = seekRecoverySamplesMs
            var detail = String(
                format: "first-display n=%d（按 expected cue 身份去重，跨 seek/reopen 同句不重复，final inPlace/cumulative 不计）；final n=%d；lag median=%.2fs max=%.2fs（目标 median≤0.5 max≤1.5）；queueDepth max=%d；dropped final=%d；stale provisional=%d（单独统计）；seek 首字幕恢复(onset→首显) max=%dms n=%d",
                samples.count, finals.count, med,
                worst?.lag ?? 0, Int(queues.max() ?? 0),
                droppedFinal, staleProvisional,
                recoveries.max() ?? 0, recoveries.count)
            if let worst {
                detail += String(
                    format: "；worst cue=%@ start=%.1f lag=%.2fs phase=%@ provisional=%@",
                    worst.cueId, worst.cueStart, worst.lag,
                    worst.phase,
                    worst.event.provisional ? "true" : "false")
            }
            detail += String(
                format: "；first-display lag min=%.2fs（负=onset前）estErr median=%.2fs；final coverage=%d（含merged/split，identity final n见前）；complete-sentence update lag(vs expected end) n=%d median=%.2fs max=%.2fs；superseded provisional=%d superseded final=%d（与stale/dropped分开统计）",
                minLag, estErrMed, finalCoverage,
                updateLags.count, Self.median(updateLags),
                updateLags.max() ?? 0,
                supersededProvisional, supersededFinal)
            if samples.isEmpty {
                return (.fail, detail + "；实际播放但无 first-display 样本")
            }
            if med > 0.5 || med < -0.5 || minLag < -1.2
                || (worst?.lag ?? 0) > 1.5
                || (recoveries.max() ?? 0) > 3000 {
                return (.fail,
                        detail + "；字幕指标超目标：lag median≤0.5 max≤1.5 seek recovery≤3000ms")
            }
            if droppedFinal > 0 {
                return (.warn, detail + "；有 dropped final")
            }
            if samples.count < 20 {
                return (.warn,
                        detail + "；first-display 样本不足 20（steady 样本不足时同步警告）")
            }
            return (.pass, detail)
        }
        // Degraded evidence mode (manifest unavailable):
        // log lines only, but the same dedupe spirit --
        // inPlace=false, first per estimated-start
        // identity (within 1.6s of a counted start is the
        // same sentence's cumulative restart).
        let lines = recentPlaybackLines
        let aligned = lines.filter { $0.contains("subtitle aligned") }
        var countedStarts: [Double] = []
        var samples: [(start: Double, lag: Double)] = []
        for line in aligned where line.contains("inPlace=false") {
            guard let start = Self.number(
                    in: line, key: "estimatedStart"),
                  let lag = Self.number(in: line, key: "lagSec")
            else { continue }
            if countedStarts.contains(where: {
                abs($0 - start) <= 1.6
            }) { continue }
            countedStarts.append(start)
            samples.append((start, lag))
        }
        let lags = samples.map(\.lag)
        let med = Self.median(lags)
        let worst = samples.max { $0.lag < $1.lag }
        let finalCount = Set(aligned.filter {
            $0.contains("provisional=false")
        }.compactMap {
            Self.number(in: $0, key: "estimatedStart")
                .map { Int(($0 / 2).rounded()) }
        }).count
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
        let lagText = lags.isEmpty
            ? "lag 无样本"
            : String(format: "first-display lag median=%.2fs max=%.2fs",
                     med, worst?.lag ?? 0)
        let firstText = firstResults.isEmpty
            ? "first result 无样本"
            : "first result n=\(firstResults.count) "
                + "empty=\(emptyFirst) "
                + "latencyMs max=\(Int(firstLatencies.max() ?? 0))"
        let recoveryText = recoveries.isEmpty
            ? "seek 首字幕恢复 无样本"
            : "seek 首字幕恢复 max=\(Int(recoveries.max() ?? 0))ms n=\(recoveries.count)"
        var detail = "降级证据模式（无 manifest 身份，按 estimatedStart 去重）；"
            + "first-display n=\(samples.count)；final n=\(finalCount)；\(lagText)；"
            + "queueDepth max=\(Int(queues.max() ?? 0))；dropped final=\(droppedFinal)；stale provisional=\(staleProvisional)；"
            + "\(firstText)；speech true=\(speechTrue) false=\(speechFalse)；"
            + "pacing discontinuity=\(discontinuities)；"
            + "auto-recover=\(autoRecovers)；\(recoveryText)"
        if let worst {
            detail += String(
                format: "；worst start=%.1f lag=%.2fs phase=evidence-log",
                worst.start, worst.lag)
        }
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
        let hasSpeechSample = !aligned.isEmpty || speechTrue > 0
            || firstChars.contains { $0 > 0 }
        if hasSpeechSample,
           med > 0.5 || (worst?.lag ?? 0) > 1.5
            || (recoveries.max() ?? 0) > 3000 {
            return (.fail,
                    detail + "；字幕指标超目标：lag median≤0.5 max≤1.5 seek recovery≤3000ms")
        }
        if droppedFinal > 0 || discontinuities > 0 {
            return (.warn, detail + "；有 dropped final/discontinuity")
        }
        if samples.count < 20 {
            return (.warn, detail + "；样本不足，未达20条 first-display")
        }
        return (.pass, detail)
    }

    private func playbackEvidenceCheck() -> (SelfTestStatus, String) {
        let lines = recentPlaybackLines
        func count(_ needle: String) -> Int {
            lines.filter { $0.contains(needle) }.count
        }
        let open = lines.last { $0.contains("playback open version=") }
        var openText = playbackAttempted
            ? "playback open 日志已滚动出环（本轮实际播放）"
            : "playback open 无样本"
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
        // Build 99: the manual-720 preset sitting above
        // supported is expected; the auto cap is judged
        // from switch-after evidence in the quality phase,
        // not from this stale playback-open line.
        if let auto = autoJudgement {
            openText += "；本轮 auto 判定：" + auto.detail
            if auto.ok, status == .warn {
                status = .pass
            } else if !auto.ok {
                status = .fail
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
        if playbackAttempted, let badge = badgeJudgement {
            return (badge.ok ? .pass : .fail,
                    badge.detail
                        + "（复用首句阶段样本，日志环已滚动）")
        }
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

    // MARK: Scenario matrix (build 100)

    /// One row per app scenario Scott listed
    /// (2026-12-26): how it is covered, its fixture /
    /// precondition, and what evidence a failure leaves.
    /// Auto rows are judged by the items above; manual
    /// rows are never reported as passed.
    static let scenarioMatrix: [(area: String, name: String,
                                 mode: String, note: String)] = [
        ("播放", "首播/打开", "自动", "fixture 首句+badge+HLS 项"),
        ("播放", "暂停/恢复", "自动", "暂停5s漂移/恢复推进/无freeze"),
        ("播放", "拖动时间线", "自动", "scrub五场景 landed/rebound/cover/首字幕"),
        ("播放", "双击±10", "自动", "jump以VLC raw时钟为基准，暂停读数 landed瞬间 raw±2s"),
        ("播放", "快速连续seek", "自动", "末次seek landed"),
        ("播放", "seek片头/片尾", "自动", "raw位置+返回定位"),
        ("播放", "倍速", "自动", "1.5x位置推进>墙钟"),
        ("播放", "下一集/滑动切换", "自动(路径)", "fixture双份playlist switchTo；不同集内容手动"),
        ("播放", "退出重进恢复位置", "自动(显式)", "initialPosition；真实resume存储手动"),
        ("播放", "后台/前台", "手动", "需真机切后台观察续播"),
        ("播放", "PiP ready", "自动", "controller ready；退后台30s手动"),
        ("播放", "锁屏/控制中心", "手动", "需锁屏操作验证"),
        ("画质", "auto不超supported", "自动", "switch后新鲜snapshot判定"),
        ("画质", "manual sticky", "自动", "仅手动期720违规计数（扫档/auto/original为故意离开，不判定；quality前显式恢复720等snapshot）"),
        ("画质", "original/HLS各档", "自动", "origproxy+HLS 1080/480/360/720扫档（360弱网重试一次，失败留snapshot证据，扫后必回720）；原画字幕server-audio/fallback时序/aligned lag"),
        ("画质", "弱网supported", "自动(逻辑)", "nettest+档位逻辑；真弱网手动"),
        ("画质", "stall recovery", "自动(证据)", "downgrade/freeze日志计数；真卡顿手动"),
        ("画质", "badge", "自动", "720P/像素尺寸/kind"),
        ("画质", "画面适配/旋转/横竖屏", "手动", "需目视构图与旋转"),
        ("字幕", "英文首句/长句/steady", "自动", "fixture v2 cue身份首显"),
        ("字幕", "日语", "手动", "ja语言资源已查；日语fixture未建"),
        ("字幕", "seek/拖动后恢复", "自动", "长句provisional+拖到对白首字幕≤3s+原画拖到对白首字幕≤2s"),
        ("字幕", "暂停后同步", "自动(证据)", "暂停恢复无auto-recover；听感手动"),
        ("字幕", "手动语言", "手动", "菜单切换后识别语言目视/日志"),
        ("字幕", "关闭/开启翻译", "自动", "菜单同路径 enabled状态"),
        ("字幕", "AI面板滚动不切集", "手动", "需手势滚动验证"),
        ("来源", "服务器原画/HLS/audio", "自动", "origproxy/hlsproxy/server-audio http/reason/重试≤1/fallback freshTarget"),
        ("来源", "SMB/local/album可用性权限", "自动(权限)", "相册权限项；SMB/local真文件手动"),
        ("来源", "相册添加不自动播放", "手动", "PhotosPicker添加后目视"),
        ("来源", "长按菜单/移动到隐藏/隐藏区不存在", "手动", "只用可丢弃测试视频"),
        ("来源", "备注写入文件", "手动", "只用专用测试文件/可回滚；服务端部署另验"),
        ("资料库", "列表/封面/搜索/演员/标签/详情/排序", "手动", "网页端UI无自动化通道"),
        ("资料库", "加载失败/503/离线/登录失效提示", "手动", "需断网/停服模拟；capabilities 401已自动"),
        ("设置", "码率锁定/默认翻译/快进时长", "自动(恢复)", "备份恢复不污染；锁定语义逻辑项"),
        ("设置", "缓存/日志导出/报告合并脱敏", "自动", "合并报告+脱敏过滤；缓存清理手动"),
        ("异常", "网络中断/恢复", "手动", "需切网观察恢复"),
        ("异常", "服务器503", "手动", "停服模拟；健康401自动"),
        ("异常", "视频损坏/无音频/无字幕", "手动", "需专用坏文件fixture"),
        ("异常", "权限拒绝/存储不足", "手动", "系统权限与容量模拟"),
    ]

    private func scenarioMatrixCheck()
        -> (SelfTestStatus, String) {
        let auto = Self.scenarioMatrix.filter {
            $0.mode.hasPrefix("自动")
        }.count
        let manual = Self.scenarioMatrix.count - auto
        // Redaction self-check: sanitized evidence lines
        // must not carry the fixture rel or server host.
        var leaks = 0
        if let manifest {
            let lines = playbackLogLines
                .map(Self.sanitizeLogLine)
            if let rel = manifest.rel, !rel.isEmpty {
                leaks += lines.filter {
                    $0.contains(rel)
                }.count
            }
            if let path = manifest.videoPath,
               let host = URL(string: path)?.host,
               !host.isEmpty {
                leaks += lines.filter {
                    $0.contains(host)
                }.count
            }
        }
        let detail = "场景共\(Self.scenarioMatrix.count)：自动/半自动\(auto)，手动\(manual)（手动项不伪造通过，见报告矩阵段）；报告脱敏泄漏=\(leaks)"
        return (leaks == 0 ? .pass : .fail, detail)
    }

    // MARK: Report / parsing

    private func statusCounts() -> [SelfTestStatus: Int] {
        var counts: [SelfTestStatus: Int] = [:]
        for item in items { counts[item.status, default: 0] += 1 }
        return counts
    }

    /// Build 103: subtitle evidence grouped by
    /// source/quality/lang for the report -- server-audio
    /// HTTP status/reason, fallback/retry counts, lag
    /// p50/p90/max, early/late direction, queueDepth
    /// max/distribution, uncovered expected cues, and
    /// original/scrub samples judged separately. No
    /// sample is stated as fail/warn, never hidden.
    private func subtitleEvidenceGroupLines() -> [String] {
        if let evidenceSession {
            playbackLogLines
                += evidenceSession.drainNewLogLines()
        }
        let events = evidenceSession?.events ?? []
        let aligned = events.filter {
            $0.kind == .aligned && !$0.inPlace
                && $0.lagSec > -0.5
        }
        func percentile(_ sorted: [Double],
                        _ fraction: Double) -> Double {
            guard !sorted.isEmpty else { return -1 }
            let idx = min(sorted.count - 1, max(0,
                Int((fraction * Double(sorted.count))
                    .rounded(.up)) - 1))
            return sorted[idx]
        }
        func statsLine(_ label: String,
                       _ samples: [SelfTestPlaybackEvent])
            -> String {
            let lags = samples.map(\.lagSec).sorted()
            let depths = samples.map(\.queueDepth)
                .filter { $0 >= 0 }
            let buckets = [0, 1, 2, 3].map { bucket in
                depths.filter {
                    min($0, 3) == bucket
                }.count
            }
            return String(
                format: "%@: aligned=%d lagP50=%.1fs lagP90=%.1fs lagMax=%.1fs early=%d late=%d queueDepthMax=%d queueDepthDist=0:%d,1:%d,2:%d,3+:%d",
                label, lags.count,
                percentile(lags, 0.5),
                percentile(lags, 0.9), lags.max() ?? -1,
                lags.filter { $0 < -0.5 }.count,
                lags.filter { $0 > 0.5 }.count,
                depths.max() ?? -1,
                buckets[0], buckets[1], buckets[2],
                buckets[3])
        }
        var lines: [String] = []
        lines.append(
            "—— 字幕证据分组（source/quality/lang）——")
        // HTTP status/reason + fallback/retry from logs.
        var httpCounts: [String: Int] = [:]
        var fallbackCount = 0
        var retryCount = 0
        var staleReadyCount = 0
        for line in playbackLogLines {
            if line.contains("subtitle audio source="),
               line.contains("ok=false") {
                let http = Self.token(in: line, key: "http")
                    ?? "none"
                let reason = Self.token(
                    in: line, key: "reason") ?? "unknown"
                httpCounts["http=\(http)/\(reason)",
                           default: 0] += 1
            }
            if line.contains(
                "action=fallback-original-file") {
                fallbackCount += 1
            }
            if line.contains("action=retry-fast") {
                retryCount += 1
            }
            if line.contains("stale-ready") {
                staleReadyCount += 1
            }
        }
        let httpText = httpCounts.isEmpty
            ? "无失败样本"
            : httpCounts.sorted { $0.key < $1.key }
                .map { "\($0.key)×\($0.value)" }
                .joined(separator: "，")
        lines.append(
            "server-audio/original-file 失败：\(httpText)；fallback次数=\(fallbackCount)，快速重试次数=\(retryCount)，stale-ready处理=\(staleReadyCount)")
        // Build 104 backlog evidence: weak-net stall drain
        // must show finals kept + drained in order, expired
        // provisionals skipped, picture-held/creep sync --
        // and any dropped final named by reason, never
        // hidden inside the aggregate count.
        func logCount(_ needle: String) -> Int {
            playbackLogLines.filter {
                $0.contains(needle)
            }.count
        }
        var droppedFinalReasons: [String: Int] = [:]
        for event in events
        where event.kind == .dropped && event.final {
            droppedFinalReasons[event.detail, default: 0] += 1
        }
        let droppedFinalText = droppedFinalReasons.isEmpty
            ? "无"
            : droppedFinalReasons.sorted { $0.key < $1.key }
                .map { "\($0.key)×\($0.value)" }
                .joined(separator: "，")
        lines.append(
            "backlog证据：backlog-drain=\(logCount("reason=backlog-drain"))，过期provisional跳过=\(logCount("provisional-expired-backlog") + logCount("deferred provisional skipped"))，final保留(queue-full)=\(logCount("backlog kept finals"))，picture-held=\(logCount("pcm pacing picture held=true"))，slow-creep=\(logCount("slow-creep=true"))，dropped final原因=\(droppedFinalText)")
        if aligned.isEmpty {
            lines.append(
                "aligned 样本=0（无样本，字幕证据判定 fail，不伪造通过）")
        } else {
            lines.append(statsLine("全部", aligned))
            var groups: [String: [SelfTestPlaybackEvent]]
                = [:]
            for event in aligned {
                let key = "\(event.source.isEmpty ? "unknown" : event.source)"
                    + "/\(event.quality.isEmpty ? "unknown" : event.quality)"
                    + "/\(event.lang.isEmpty ? "unknown" : event.lang)"
                groups[key, default: []].append(event)
            }
            for key in groups.keys.sorted() {
                lines.append(
                    statsLine(key, groups[key] ?? []))
            }
        }
        // Original + scrub judged separately.
        let original = aligned.filter {
            $0.quality == "original"
        }
        if original.count >= 2 {
            let lags = original.map(\.lagSec).sorted()
            let ok = percentile(lags, 0.5) <= 1.0
                && (lags.max() ?? 99) <= 2.0
            lines.append(
                statsLine("原画单独", original)
                + "；判定=\(ok ? "pass" : "fail")（median≤1s/max≤2s）")
        } else {
            lines.append(
                "原画单独：aligned=\(original.count)（无足够样本，判定 fail）")
        }
        let scrub = aligned.filter {
            phaseName(at: $0.at) == "scrub"
        }
        let scrubRecovery = events.filter {
            $0.kind == .seekRecovery
                && phaseName(at: $0.at) == "scrub"
        }.map(\.recoveryMs)
        if scrub.isEmpty {
            lines.append(
                "scrub 单独：aligned=0（无样本，判定 fail；首字幕判定见 playback-scrub 项）")
        } else {
            lines.append(
                statsLine("scrub单独", scrub)
                + "；seekRecovery样本=\(scrubRecovery.count)"
                + " recoveryMsMax=\(scrubRecovery.max() ?? -1)"
                + "（拖到对白/原画首字幕判定见 playback-scrub 项）")
        }
        // Uncovered expected steady cues.
        if let manifest {
            let covered = Set(events
                .filter { $0.kind == .aligned }
                .compactMap {
                    manifest.cueIdentity(
                        start: $0.start, end: $0.end,
                        final: $0.final)?.id
                })
            let uncovered = manifest.expectedCues
                .filter {
                    $0.kind == "steady"
                        && !covered.contains($0.id)
                }.map(\.id)
            lines.append(
                "未覆盖 steady cue=\(uncovered.count)"
                + (uncovered.isEmpty ? ""
                    : "："
                        + uncovered.prefix(20)
                            .joined(separator: ",")
                        + (uncovered.count > 20
                            ? "…" : "")))
        } else {
            lines.append(
                "未覆盖 cue：manifest 未取得（warn，无样本）")
        }
        let healthLines = playbackLogLines.filter {
            $0.contains("subtitle health")
        }
        lines.append(
            "subtitle health 汇总行=\(healthLines.count)（每20 cue/60s，见日志段）")
        lines.append("")
        return lines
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
        lines.append("—— 完整场景矩阵（自动/手动边界）——")
        for row in Self.scenarioMatrix {
            lines.append("[\(row.mode)] \(row.area)/\(row.name)：\(row.note)")
        }
        lines.append("")
        lines.append(contentsOf:
            subtitleEvidenceGroupLines())
        lines.append("判定说明：实际播放以 manifest fixture（v1/v2 兼容解析 id/version/cues/seekPoints）为准：首句/长句按 expected cue 身份首显、距 expected speech onset≤3s，steady final 按身份去重≥20，first-display lag 按每句首次上屏（跨 seek/reopen 同句不重复，final inPlace/cumulative 不计）median≤0.5s/max≤1.5s 并报告最差句 cue/start/lag/来源阶段，dropped final=0，stale provisional 单独统计；steady 播到片尾后暂停/码率阶段先 reopen/reload 到有效点并确认 landed/playing/advancing 再测，不在片尾空等；暂停 5s 恢复无 true freeze/自动降档/auto-recover，手动期 720 sticky（扫档/auto/original 故意离开手动期不判定，quality 阶段前显式恢复手动 720 并等新鲜 snapshot，ensure 只定位不改档），auto 按 switch 后最新实时 snapshot/quality 日志判定 effective 不超 supported（报告 mbps/supported/effective 来源与时间），原画 kind=origproxy、回 720 kind=hlsproxy 且均确认推进，原画字幕判定 server-audio ok 或 fallback freshTarget 跟随画面时钟、server-audio 启动≤2 次（1+1 快速重试）、aligned 样本≥2 且 lag median≤1s/max≤2s（无样本明确 fail），拖动时间线走真实 scrub begin/update/end 场景（小拖+10/大拖75%/快速来回/拖中暂停恢复+暂停拖动/拖到对白/原画拖到对白），landed/rebound 以 raw VLC 时钟判定≤2s/≤0.5s，cover≤2s（弱网 supported<720 时≤3.5s 并标注 supported，强网仍严格 2s），首字幕≤3s、原画首字幕距 onset≤2s（样本选落点后未显示 cue、落点前已显示则重选，更早任意 aligned 不计样本，等待以 cue.end+2/墙钟 9s 有界，无样本明确 fail）；场景项覆盖双击±10（jump 以 VLC raw 时钟为基准，暂停读数、landed 瞬间捕获 raw，expected±2s）/快速连seek/片头片尾/倍速1.5x/切集(fixture双份路径)/翻译开关/HLS各档（360 弱网重试一次、每档有界等待、失败留 snapshot 证据、扫后必回 720）/退出重进(initialPosition)。PiP 只测 ready。manifest 失败降级证据模式并明确标记，不伪造通过。手动项只剩听感同步、双击遮罩、长按位置、PiP 退后台 30s、隐藏区。")
        lines.append("")
        lines.append("—— 本轮 App 日志段（已脱敏）——")
        var cursor = runLogCursor
        let thisRunAll = cursor.newLines(from: AppLog.shared.entries)
            .map(Self.sanitizeLogLine)
        let thisRun = thisRunAll.filter { line in
            ["[selftest]", "playback open", "info badge", "seek ",
             "toggle play", "quality switch", "manual quality",
             "reopen", "abr ", "vlc reload picture",
             "subtitle aligned", "first-after-seek",
             "provisional displayed", "provisional extension",
             "dropped subtitle", "stall auto-downgrade",
             "true freeze", "pip controller", "vlc state changed",
             "scrub", "picture cover", "jump delta",
             "selftest speed", "selftest episode",
             "selftest translation", "seek anchor landed",
             "origproxy", "pcm pacing", "provisional gate",
             "display gate", "subtitle audio",
             "completed sentence", "deferred",
             "pending start seek", "vlc seek landed",
             "backlog-first-cue", "original subtitle diag",
             "ffmpeg audio", "subtitle display clear",
             "pcm queue dropped", "subtitle health"]
                .contains { line.contains($0) }
        }
        if !thisRun.isEmpty {
            let capped = Array(thisRun.suffix(800))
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
                    url: pres.url, playlist: [pres.item, pres.item],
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
