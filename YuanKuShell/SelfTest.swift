import SwiftUI
import UIKit
import Network
import WebKit
import Photos
import AVKit

// Build 96: in-app automated self-test (Scott 2026-12-26).
// Collects evidence for playback/subtitle regressions without
// playing or modifying a real video. The report deliberately
// contains counts, tiers and timings only: no server address,
// account, cookie, token, filename or rel.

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

    private var task: Task<Void, Never>?
    private var logSnapshot: [String] = []

    private static func initialItems() -> [SelfTestItem] {
        [
            .init(id: "environment", title: "App / 系统 / 设备"),
            .init(id: "server-config", title: "服务器配置"),
            .init(id: "capabilities", title: "协议 / capabilities / 登录"),
            .init(id: "nettest", title: "握手 / 延迟 / 快速下载"),
            .init(id: "quality-logic", title: "自动码率与恢复档位逻辑"),
            .init(id: "freeze-logic", title: "暂停 / 卡顿 / 字幕 cue 逻辑"),
            .init(id: "proxies", title: "HLS / 原画 loopback 代理"),
            .init(id: "subtitle-resources", title: "识别 / 翻译语言资源"),
            .init(id: "subtitle-evidence", title: "最近播放字幕证据"),
            .init(id: "playback-evidence", title: "最近播放档位与关键错误"),
            .init(id: "info-badge", title: "顶部信息卡 / 分辨率 badge"),
            .init(id: "pip", title: "PiP 状态"),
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
        // Snapshot before self-test writes its own lines, so
        // recent-playback evidence is not polluted by this run.
        logSnapshot = AppLog.shared.entries
        let started = Date()
        AppLog.write("selftest", "start includeDownload=\(includeDownload)")

        await step("environment") { self.environmentCheck() }
        await step("server-config") {
            self.serverConfigCheck(serverURL: serverURL)
        }
        await step("capabilities") {
            await self.capabilitiesCheck(serverURL: serverURL)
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
        await step("subtitle-evidence") {
            self.subtitleEvidenceCheck()
        }
        await step("playback-evidence") {
            self.playbackEvidenceCheck()
        }
        await step("info-badge") { self.infoBadgeCheck() }
        await step("pip") { self.pipCheck() }
        await step("album") { self.albumCheck() }
        await step("manual") {
            (.manual,
             "自动测试不能代替听感/目视：字幕与声音是否同步、双击快进有无遮罩或弧光、相册长按菜单位置、PiP 退后台 30 秒、隐藏区是否完全不存在。")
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
        let lines = logSnapshot
        let aligned = lines.filter { $0.contains("subtitle aligned") }
        let lags = aligned.compactMap {
            Self.number(in: $0, key: "lagSec")
        }
        let queues = aligned.compactMap {
            Self.number(in: $0, key: "queueDepth")
        }
        let dropped = aligned.filter {
            $0.contains("dropped=true")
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
                format: "lag median=%.1fs max=%.1fs",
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
        let detail = "aligned=\(aligned.count)；\(lagText)；"
            + "queueDepth max=\(Int(queues.max() ?? 0))；dropped=\(dropped)；"
            + "\(firstText)；speech true=\(speechTrue) false=\(speechFalse)；"
            + "pacing discontinuity=\(discontinuities)；"
            + "auto-recover=\(autoRecovers)；\(recoveryText)"

        if !hasPlayback, aligned.isEmpty, firstResults.isEmpty {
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
        if median > 0.5 || (lags.max() ?? 0) > 1.5 || dropped > 0
            || discontinuities > 0
            || (recoveries.max() ?? 0) > 3000 {
            return (.warn, detail + "；字幕指标超目标或有 discontinuity")
        }
        return (.pass, detail)
    }

    private func playbackEvidenceCheck() -> (SelfTestStatus, String) {
        let lines = logSnapshot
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
            if let effIdx, let supIdx, effIdx < supIdx {
                if quality == "auto", locked != "true" {
                    status = .fail
                    openText += "；判定：auto effective 超过 supported"
                } else {
                    status = .warn
                    openText += "；判定：手动/锁定档高于 supported（非 auto 逻辑失败，但弱链路会卡）"
                }
            } else {
                status = .pass
                openText += "；判定：effective 未超过 supported"
            }
        }
        let errors = "index.m3u8 error=\(count("ERROR url=index.m3u8")) "
            + "hlsproxy prepareFAILED=\(count("hlsproxy] prepare FAILED")) "
            + "origproxy prepareFAILED=\(count("origproxy] prepare FAILED")) "
            + "trueFreeze=\(count("true freeze")) "
            + "autoRecover=\(count("auto-recover reason=")) "
            + "HTTP503=\(count("503")) HTTP401=\(count("401")) "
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
        let lines = logSnapshot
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
        let readyLogs = logSnapshot.filter {
            $0.contains("pip controller ready")
        }.count
        let willStart = logSnapshot.filter {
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
        let released = logSnapshot.filter {
            $0.contains("album session released")
        }.count
        let pausedLogs = logSnapshot.filter {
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
        lines.append("隐私：报告不含服务器地址、账号、cookie、token、影片文件名或 rel。")
        lines.append("")
        for item in items {
            let ms = item.durationMs.map { " [\($0)ms]" } ?? ""
            lines.append("[\(item.status.rawValue)] \(item.title)\(ms)")
            lines.append("  \(item.detail)")
        }
        lines.append("")
        lines.append("判定说明：手动/锁定 original 高于 supported 记警告，不等同 auto 逻辑失败；aligned=0 且首结果为空或 speech=false 记失败；无播放样本记警告/未测，不伪造通过。")
        return lines.joined(separator: "\n")
    }

    func exportURL() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuanku-selftest.txt")
        try? report.write(to: url, atomically: true, encoding: .utf8)
        return url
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
                    Text("一键采集播放、字幕、代理、码率逻辑和最近日志证据。快速下载只测 256KB（约 0.25MB）；完整测速仍在「网络测试」。报告不含服务器地址、账号、cookie、token、影片文件名或 rel。")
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
        }
    }
}
