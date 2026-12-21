import SwiftUI
import WebKit
import AVKit
import AVFoundation
import UniformTypeIdentifiers
import UIKit

enum ShellTab: Hashable {
    case library
    case smb
    case localFolder(UUID)
    case settings
    case add
}

/// Bridge to the already logged-in web page. App 设置 calls the
/// server APIs through this bridge following 源库服务端协议 0.1
/// (server/PROTOCOL-0.1.md): check HTTP status + ok, treat 503
/// maintenance:true as 功能更新中 (not auth/media failure), read
/// userdata as {ok, userdata} and POST the whole userdata object
/// back (whole-object replace, never a patch).
final class WebBridge: ObservableObject {
    weak var webView: WKWebView?

    func eval(_ js: String, arguments: [String: Any] = [:]) async throws -> String {
        guard let webView else { throw NSError(domain: "源库", code: 1, userInfo: [NSLocalizedDescriptionKey: "网页尚未加载，请先打开资源库并登录"]) }
        let result = try await webView.callAsyncJavaScript(js, arguments: arguments, in: nil, contentWorld: .page)
        return (result as? String) ?? "\(result ?? "")"
    }
}

struct ContentView: View {
    @AppStorage("serverURL") private var serverURL: String = ""  // first run: user enters own server (no personal default)
    @AppStorage("appearanceMode") private var appearanceMode: String = "system"
    @Environment(\.colorScheme) private var systemScheme
    private var preferredScheme: ColorScheme? {
        switch appearanceMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
    /// Effective theme pushed into the embedded web page (data-theme on
    /// <html>): light/dark from the setting, or the live iOS scheme when
    /// following the system, so the page matches the App immediately.
    private var webTheme: String {
        switch appearanceMode {
        case "light": return "light"
        case "dark": return "dark"
        default: return systemScheme == .dark ? "dark" : "light"
        }
    }
    @StateObject private var bridge = WebBridge()
    @StateObject private var smbStore = SMBStore.shared
    @StateObject private var folderStore = LocalFolderStore.shared
    @State private var playerURL: URL?
    @State private var playlist: [PlaylistItem] = []
    @State private var reloadToken = UUID()
    @State private var selectedTab: ShellTab = .library
    @State private var loadError: String?
    @State private var webLoaded = false
    @State private var serverNotConnected = false
    @State private var showAddStorage = false
    /// Page background (#f4f5f7 light / #111318 dark, matching web --bg)
    /// fills the whole screen incl. status-bar area: no colour split.
    private var pageBg: Color {
        webTheme == "dark" ? Color(red: 0.067, green: 0.075, blue: 0.094)
                           : Color(red: 0.957, green: 0.961, blue: 0.969)
    }

    /// Official tab bar (v7.9): built with Xcode 27 / iOS 27 SDK on
    /// the xcode-27 runner, so TabRole.prominent exists. The + tab
    /// gets the system separated glass circle and the bar adapts to
    /// iPhone Duo fold/unfold automatically. On iOS < 27 the role is
    /// nil and + is an ordinary tab (no custom bar, no overlap).
    private var addTabRole: TabRole? {
        if #available(iOS 27.0, *) { return .prominent }
        return nil
    }
    @State private var lastTab: ShellTab = .library

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("资源库", systemImage: "archivebox.fill", value: ShellTab.library) {
            ZStack(alignment: .bottom) {
                pageBg.ignoresSafeArea()
                if serverURL.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "server.rack").font(.system(size: 34))
                        Text("尚未添加媒体来源").font(.headline)
                        Text("点击右下角 + 添加源库媒体服务器、SMB 或本机档案。")
                            .font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                        Button("点 + 添加") { showAddStorage = true }.font(.body.weight(.semibold))
                        Button("去设置") { selectedTab = .settings }
                    }.padding(24)
                } else {
                WebView(playerURL: $playerURL, playlist: $playlist, loadError: $loadError, webLoaded: $webLoaded, serverURL: serverURL, bridge: bridge, webTheme: webTheme)
                    .id(reloadToken)
                    // Full-bleed: page bg runs under the status bar
                    // (no white/grey split); web header/backbar pad
                    // content with env(safe-area-inset-top).
                    .ignoresSafeArea()
                    .task(id: reloadToken) {
                        // Only a fresh reload waits for connection.
                        // This task also re-runs when the player
                        // fullScreenCover is dismissed; resetting
                        // webLoaded there made the 6s timer fire
                        // and falsely show 服务器未连接 on exit.
                        guard !webLoaded else { return }
                        serverNotConnected = false
                        try? await Task.sleep(nanoseconds: 6_000_000_000)
                        if !webLoaded && loadError == nil {
                            serverNotConnected = true
                            AppLog.write("server", "connection timeout 6s url=\(serverURL) loadError=\(loadError ?? "none")")
                        }
                    }
                }
                if !serverURL.isEmpty && (serverNotConnected || loadError != nil) {
                    VStack(spacing: 14) {
                        Image(systemName: "wifi.slash").font(.system(size: 34))
                        Text("服务器未连接").font(.headline)
                        Text("请确认电脑已开机、源库服务正在运行，且手机与电脑在同一 Wi-Fi。")
                            .font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                        if let loadError {
                            Text(loadError).font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center)
                        }
                        Text(serverURL).font(.footnote).foregroundColor(.secondary)
                        HStack(spacing: 24) {
                            Button("去设置") { selectedTab = .settings }
                            Button("重试") {
                                AppLog.write("server", "retry tapped url=\(serverURL) lastError=\(loadError ?? "none")")
                                loadError = nil
                                webLoaded = false
                                serverNotConnected = false
                                reloadToken = UUID()
                            }
                            .font(.body.weight(.semibold))
                        }
                    }
                    .padding(22)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .padding(.horizontal, 32)
                    .padding(.bottom, 110)
                }
            }
            }
            if !smbStore.servers.isEmpty {
                Tab("SMB", systemImage: "server.rack", value: ShellTab.smb) {
                    SMBTabView(store: smbStore) { url, list in playlist = list; playerURL = url }
                            }
            }
            ForEach(folderStore.folders) { folder in
                Tab(folder.name, systemImage: "folder.fill", value: ShellTab.localFolder(folder.id)) {
                    LocalFolderTabView(folder: folder) { url, list in playlist = list; playerURL = url }
                }
            }
            Tab("设置", systemImage: "gearshape.fill", value: ShellTab.settings) {
            SettingsTabView(serverURL: $serverURL, bridge: bridge) {
                AppLog.write("server", "reload from settings url=\(serverURL)")
                loadError = nil
                webLoaded = false
                serverNotConnected = false
                reloadToken = UUID()
                selectedTab = .library
            }
            }
            Tab("新增", systemImage: "plus", value: ShellTab.add, role: addTabRole) {
                Color.clear
            }
        }
        .onChange(of: selectedTab) { tab in
            if tab == .add {
                showAddStorage = true
                selectedTab = lastTab
            } else {
                lastTab = tab
            }
        }
        .fullScreenCover(item: Binding(get: { playerURL.map { IdentifiedURL(url: $0) } }, set: { playerURL = $0?.url })) { item in
            LivePlayerView(url: item.url, playlist: playlist, bridge: bridge)
        }
        .onChange(of: smbStore.servers.isEmpty) { empty in
            if empty && selectedTab == .smb { selectedTab = .library }
        }
        .sheet(isPresented: $showAddStorage) {
            AddStorageView { url, list in playlist = list; playerURL = url }
        }
        .preferredColorScheme(preferredScheme)
    }
}


// MARK: - 设置 (web settings integrated, web saving unchanged)

struct SettingsTabView: View {
    @Binding var serverURL: String
    @ObservedObject var bridge: WebBridge
    var onSave: () -> Void

    @State private var draft: String = ""
    @State private var language: String = "zh"
    @State private var sources: [String] = []
    @State private var newSource: String = ""
    @State private var status: String = "正在读取网页设置…（电脑离线时仍显示全部设置项）"
    @State private var backupInfo: String = "最近备份：电脑开机后读取"
    @State private var backupName: String = ""
    @State private var backupDownloadURL: URL?
    @State private var showLicenses = false
    @State private var ed2kInfo: String = ""
    @State private var ed2kExportURL: URL?
    // Backup progress bars (v6.7): nil = hidden
    @State private var backupProgress: Double? = nil
    @State private var rescanMsg: String = ""
    @State private var rescanning: Bool = false
    @State private var backupStage: String = ""
    @State private var backupStageBase: String = ""
    @State private var ed2kProgress: Double? = nil
    @State private var ed2kStage: String = ""
    @AppStorage("playerEngine") private var playerEngine: String = "avplayer"
    @AppStorage("videoPiPEnabled") private var videoPiPEnabled: Bool = true
    @AppStorage("pregenPiPEnabled") private var pregenPiPEnabled: Bool = true
    @AppStorage("videoProtectionEnabled") private var videoProtectionEnabled: Bool = true
    @State private var busy = false
    @State private var forceRefreshInFlight = false
    @State private var forceRefreshPending = false
    @State private var ed2kPolling = false
    @State private var ed2kBackupInFlight = false
    // User management (server /api/users; admin-only, enforced server-side)
    @State private var meName: String = ""
    @State private var meRole: String = ""   // "admin" / "user" / "" unknown (offline)
    @State private var users: [[String: Any]] = []
    @State private var newUserName: String = ""
    @State private var newUserPassword: String = ""
    @State private var newUserConfirmPassword: String = ""
    @State private var newUserRole: String = "user"
    @State private var resetUserName: String = ""
    @State private var resetPassword: String = ""
    @State private var resetConfirmPassword: String = ""
    @State private var renameUserName: String = ""
    @State private var renameNewName: String = ""
    @State private var ownCurrentPassword: String = ""
    @State private var ownNewPassword: String = ""
    @State private var ownConfirmPassword: String = ""
    @State private var userToDelete: String = ""
    @State private var confirmDeleteUser = false
    @State private var guideCopied = false
    // Next-level user management sheet + authorization expiry (regular users)
    @State private var showUserMgmt = false
    @State private var showAuthMgmt = false
    @State private var showNewUser = false
    @State private var meExpiresAt: Double? = nil
    @State private var newUserDuration: String = "30"   // days, "0"=permanent, "custom"
    @State private var newUserCustomDate: Date = Date().addingTimeInterval(30 * 86400)
    @State private var expiryDuration: [String: String] = [:]
    @State private var expiryDate: [String: Date] = [:]
    // Player pre-cache (local only, default on)
    @AppStorage("preCacheEnabled") private var preCacheEnabled: Bool = true
    @AppStorage("preCacheSizeMB") private var preCacheSizeMB: Int = 1024
    @AppStorage("preCacheSeconds") private var preCacheSeconds: Int = 60
    @ObservedObject private var preCache = PlayerPrecacheManager.shared
    @AppStorage("appearanceMode") private var appearanceMode: String = "system"
    @AppStorage("defaultTranslateEnabled") private var defaultTranslateEnabled: Bool = true
    @AppStorage("showOriginalSubtitle") private var showOriginalSubtitle: Bool = true
    @AppStorage("aiSubtitleLanguages") private var aiSubtitleLanguages: String = "en,ja,ko,zh"
    @State private var showAISubtitles = false
    @State private var showPregenManage = false
    @State private var showAppLog = false
    @State private var showYuanKuSettings = false
    @ObservedObject private var smbStore = SMBStore.shared
    @Environment(\.colorScheme) private var colorScheme


    private var museGuideText: String {
        """
把这一整段复制给你的 Muse，它就能按下面的接口帮你操作你自己的源库。

一、先说清你的环境（复制时把尖括号换成你的）
- 我的源库服务器地址：__SERVER__
- 运行服务器的电脑：<Windows 电脑名/IP，如 192.168.1.10>，源库数据在 <源库数据目录>\\，视频在 <视频目录>\\（如不同请改）
- 服务端程序：C:\\Users\\<用户名>\\.actor-browser\\server.py，端口 8765，计划任务 ActorBrowserServer
- 我是管理员 / 普通用户：<管理员>
- 你可以通过 SSH / 远程桌面 / 已登录的浏览器操作这台电脑；需要密码时走安全入口，不要让我把密码发在聊天里，也不要保存或复述密码。

二、系统结构
- 页面颜色跟随系统外观：网页端按浏览器/系统的浅色/夜间（prefers-color-scheme）自动切换，App 设置里的外观（跟随系统/浅色/夜间）同时作用于内嵌网页（给 html 设置 data-theme），改外观不要写死深色、黄色强调保留。网页端和 App 共用同一服务端；评分、标签、评价、观看次数、地区分类、照片覆盖都存在服务端 userdata.json，不要只改浏览器 localStorage。演员分类在「演员设置」里选自动/亚洲/欧美后要点「保存」才锁定（保存自动会把系统判断结果写成 actorRegionOverrides 手动覆盖，重新扫描/文件夹变化不会改）；没保存就关闭会丢弃选择。自动判断顺序：公开信息出生地/国家 → 名字文字（假名/谚文/汉字）→ 亚洲厂牌 → 视频文件夹多数，文件夹只是兜底（例如出生日本神户的 Zen Goken 即使视频在欧美文件夹也判亚洲）；已锁定的手动分类永远优先，不要覆盖。 厂牌页签（演员右边）：厂牌按视频文件夹第二级自动识别（悠斗/KAKA/ZEN 是演员名文件夹不是厂牌，永不列为厂牌，其视频按番号归属如 OND/XIK→G@MES，识别不了归未识别；通用文件夹用文件名前缀兜底，识别不了只归「亚洲未识别厂牌」/「欧美未识别厂牌」两组）；未识别演员的视频同样只分「亚洲未识别演员」/「欧美未识别演员」两组（按顶层文件夹分，不按厂牌拆组，rescan.py 生成、前端也会合并旧数据），分亚洲/欧美（按顶层文件夹自动判断）；厂牌 logo 在 logos/、简介在 index.html 的 STUDIO_INFO（只填官方可靠来源，缺失显示暂无公开资料+首字母头像，不要猜）；管理员点厂牌详情的 logo 可手动上传并自由裁切（拖动+滑杆缩放），经 POST /api/studio-logo?id=<asia:厂牌名|west:厂牌名>（JPEG 原始字节 ≤5MB，普通用户 403）写入 logos/custom-*.jpg，覆盖路径存 userdata.json 的 studioLogoOverrides（键同 studioTags），重新扫描/部署不丢失，备份 zip 含 logos/ 与 userdata.json；厂牌标签显示在详情亚洲/欧美徽标旁，列表卡片同样；厂牌详情影片默认按清晰度逆序（高→低），可切换按文件大小或按日期，排序旁有正序/逆序切换（正序为低→高/小→大/旧→新，逆序反之，默认逆序保持原方向），演员详情视频排序含按文件大小、同样有正序/逆序，播放顺序跟随显示顺序；「未评分」页签保留全部/亚洲/欧美选项，排序一行（「视频排序」小标识在这一排左上方）：排序下拉（按分辨率/按文件大小/按日期）+ 正序/逆序 + 厂牌下拉（默认项就叫「厂牌」/已有厂牌不带部数、按首字母 A-Z 排序（中文名按拼音排在字母名后，未分类最后）且选项不再显示亚洲/欧美后缀，地区由上方全部/亚洲/欧美大分类决定/亚洲与欧美未分类厂牌保留区分，这是唯一额外筛选）+ 部数，不要再加清晰度/演员状态/搜索等筛选栏，播放顺序跟随筛选后的显示顺序；筛选/排序按钮宽度随选中文字动态变化（两字标签小框、长厂牌名才变宽；装得下时完整显示，只有整排会超出容器时才截断：未评分筛选行永不换行、无横向滚动（排序+正序/逆序+厂牌+部数同一排，框宽=文字实测宽×1.03+内边距（含自绘箭头区，appearance:none 去掉 iOS 原生 select 额外内边距）+边框+8px 缓冲；超宽时先缩厂牌框、再缩排序框，省略号截断）），演员/厂牌详情排序行同样按文字定宽；厂牌分类和演员一样在「厂牌设置」弹窗里可选自动/亚洲/欧美（厂牌详情顶部设置旁的「厂牌设置」按钮，无齿轮；详情页不再有内嵌分类卡），点保存才锁定，没保存关闭丢弃选择，存 userdata.json 的 studioRegionOverrides（键为厂牌稳定 id「asia:厂牌名」/「west:厂牌名」，id 不随分类改变，所以厂牌标签/logo 自动跟随，徽标和亚洲/欧美筛选按锁定分类，重新扫描不回退；未识别厂牌两组不设分类）；App 播放器 AI 字幕默认开启翻译并跟随视频地区自动辨识（欧美英语→简体中文、亚洲日语→简体中文，演员锁定分类优先，如 Zen Goken 按亚洲；设置里「默认开启翻译」可关，播放器手动关闭本次播放有效，手动选语言只对当前视频有效、滑动后恢复自动）；字幕菜单按系统 AI 字幕样式（AI 字幕标题+当前语言→简体中文、红色关闭 AI 字幕、将字幕翻译为简体中文、影片原声识别模型：自动辨识/英语/日语/韩语/中文，模型未下载要标注，中文原声直接显示原文）；字幕语言判定必须按当前视频确定性解析（视频自身演员分类严格多数→所属页面演员→手动厂牌地区→厂牌→文件夹→页签，隐藏列表链接不进播放列表），切换/手动选语言只重启一次且迟到异步结果按 generation+视频 URL 丢弃；AI 字幕菜单勾选落在实际使用的语言（自动辨识解析出的英语/日语带「自动」标记，手动选择立即移动勾选）；字幕必须是滚动字幕：只显示最新一句（最近约3.5秒语音段、按标点切分取最后一句），中文最多2行+原文1行，新句替换旧句永不堆积，约2.5秒无新语音自动清屏，final 后更快清；端侧字幕遵循苹果官方规范：iOS 26+ 用 SpeechAnalyzer+SpeechTranscriber（volatile 结果替换、final 为最新句）、AssetInventory 查状态/预留/下载/释放预留、Translation LanguageAvailability+prepareTranslation，SFSpeechRecognizer 只作旧系统兜底，管理页用系统术语（已安装/可下载/释放预留），不造假模型状态；设置卡片只保留功能说明+默认开启翻译+管理端侧翻译选项入口；端侧设置可参考 LiveTranscriber（iamwilliamli，Source Available License 1.0，非 OSI；只借鉴 API 用法/模式如 installedLocales 快速检查、Automatic 优先 Apple Speech，不复制其代码，商业衍生需署名）和 KSPlayer（只参考 UI 行为，付费功能不复制）；字幕低延迟：SpeechTranscriber volatile+fastResults、音频 tap 直通、翻译 partial 约150ms 节流并取消过期任务（序号+原文校验丢弃迟到结果）、预热识别与翻译 session、停顿分段、拖动/倍速变化清屏重同步，目标延迟预算识别约0.3-0.8s+节流0.15s+翻译约0.1-0.4s；App 设置有「AI 字幕」页：将字幕翻译为简体中文、开启影片时自动启用 AI 字幕开关（默认开）、影片原声识别模型网格（英语/日语/韩语/中文/粤语/法语/德语/西班牙语等，点卡片启用/停用并持久化，播放器菜单只显示已启用语言；已下载绿勾+删除、未下载可下载，状态查系统真实接口 SFSpeechRecognizer 本地支持+Translation LanguageAvailability，iOS 26+ 另查/下载 AssetInventory 语音模型；模型由系统管理只在本机运行，删除只能释放 App 预留并说明、不要造假删除翻译模型）；App 设置分「客户端」（上，只存本机：外观/AI 字幕/播放/本机来源/App 日志/开源许可）与「媒体服务器」（下，点「源库」展开源库设置：服务器地址/用户管理/语言/媒体来源/数据备份/Muse 说明，与网页同步）；新增网络储存分媒体服务器（源库/Emby/Jellyfin/Plex/飞牛，后四者尚未接入）/局域网存储 SMB/本机，云端储存/FTP/开启连结入口已关闭；源库「媒体来源」卡管来源文件夹与重新扫描，客户端「本机来源」提示 SMB 等连接：可添加多台 SMB2/3 服务器（地址/用户名/密码/名称，进阶设定端口默认 445、共享名称选填留空先列共享、路径、域；密码只存本机钥匙串，不要写进 UserDefaults/日志/备份），有服务器时底部导航自动出现 SMB 页签（资源库/SMB/设置），SMB 页多台服务器卡片网格、长按编辑/连接测试/删除，浏览共享和文件夹，视频用现有播放器按当前文件夹顺序上下滑播放、AI 字幕按路径/共享名推断地区，播放走 AMSMB2 字节范围流式读取可拖动、不整部下载；SMB 文件夹页右上角排序菜单：文件夹排序（名称/日期/大小/类型，勾选当前项，状态持久化）+ 文件夹降序/升序切换 + 刷新（下拉也可刷新），文件夹永远在前、组内按所选排序；顶部搜索当前文件夹只过滤当前列表；视频行左缩略图（AVAssetImageGenerator 经 SMB 资源加载器取约 10% 处帧，内存+磁盘缓存上限 200MB、并发 2、占位图）、文件名、大小 · 日期；播放列表跟随排序/搜索后的显示顺序；播放器底部控制上方左侧有「评分」玻璃胶囊五星：显示当前视频评分、点星评分、再点同星清除、上下滑更新；网页视频经 bridge 写服务端 userdata videoRatings 并刷新页面状态，SMB 视频评分按服务器+共享+路径存本机；经常观看页演员先显示 3 排（按当前网格列数算，点「更多」每次再加 3 排）、视频先显示 10 个（点「更多」每次再加 10 个），都按观看次数降序，播放顺序跟随显示顺序；每部视频行的「复制路径/修改/删除」按钮永远同一排成组，空间不够整组下移右对齐，永不拆开；厂牌标签存在 userdata.json 的 studioTags（键为「asia:厂牌名」/「west:厂牌名」），与演员标签 tags 是两个独立命名空间，筛选互不混合，不要把厂牌标签写进 tags。
- App 播放与小窗：设置「播放」卡含播放控制栏（视频小窗/字幕生成小窗开关，默认开）、播放引擎（系统播放器默认 / VLC 广格式）、播放缓存。系统播放器与 VLC 都支持视频小窗（顶栏小窗图标；小窗只显示画面、不显示字幕浮层，点小窗回 App，点关闭会先停小窗）。VLC 小窗靠官方 VLCKit 4（当前 4.0.0-b1，VideoLAN 官方 SPM，product 与 import 都是 VLCKit）的 VLCPictureInPictureDrawable：drawable 必须实现 mediaController 与 pictureInPictureReady，PiP 里的播放/暂停/快进退要同时驱动 VLC 与静音同步的 AVPlayer 字幕源；不要降回 MobileVLCKit 3.x（如 tylerjonesio 包），3.x 没有 PiP。VLC 模式双引擎：VLC 出画面+声音，AVPlayer 静音同步、音频 tap 喂苹果流式识别（v5.6 字幕基准不变，不要改管线）；选系统播放器时 AVPlayer 打不开的格式（WMV/TS/MKV 等）自动改用 VLC 独立播放、不用手动切换设置并后台自动生成字幕（libVLC sout 抽音频到本机、Whisper 识别、苹果翻译，存本机，生成完按 VLC 时钟显示，退出播放器会取消生成）；正常格式预生成仍只靠手动「生成字幕」，生成字幕只存本机并优先于实时字幕，正常播放始终苹果流式、Whisper 只做预生成（Base/Small，CoreML 加速）。字幕生成小窗是加高 PiP，显示半高 App 图标、视频标题、百分比和底部进度线，进入时视频暂停、只显示字幕小窗不开视频小窗，可切其他 App 继续生成；与视频小窗不能同时存在。LiveContainer 里 PiP 可能测不了，要正式签名安装后真机验证。资源库与设置都是顶部下拉刷新（切 tab 不自动刷新，设置底部没有刷新按钮）。数据备份卡：备份到本地/下载备份/分享备份带进度条；视频保护（ed2k）是开关，服务端计算保存、App 端不计算，完整备份含 ed2k.json；独立「备份 ed2k 链接」按真实厂牌拆分，未分类归亚洲未分类厂牌/欧美未分类厂牌；全部生成显示服务端真实进度；导出/导入已删除（与备份重复）。
- <源库数据目录>\\index.html 网页；data.js 演员/视频数据（const DATA = {...}，actors[] 含 name/count/videos/photo/info，photo 为 null 表示没头像）；info.json 公开信息；reviews.json 网友评价；photos\\ 头像；backups\\ 本地备份；reports.json 播放问题报告队列。
- 登录凭据在 C:\\Users\\<用户名>\\.actor-browser\\auth.txt（主管理员）和 users.json（其他用户，密码哈希）；备份不含凭据，不要把凭据写进备份或发给任何人。
- 只在局域网使用，不要把 8765 端口转发到公网（HTTP 明文）。

三、接口（都要登录；管理员接口普通用户会返回 403。完整规范见服务端协议 0.1 server/PROTOCOL-0.1.md：先看 HTTP 状态码再解析 JSON，503 且 maintenance:true 是功能更新中、不要误报账号失效；API 读取用 no-store）
- GET /api/users 当前账号，管理员还能看到用户列表
- POST /api/users 用户管理（管理员；设置页只显示当前用户，点「用户管理」进下一级，改用户名/改密码/角色/授权时长/删除在「授权管理」里，添加用户在「授权管理 › 新建用户」里），JSON：action=create/delete/setRole/setPassword/rename/setExpiry/changeOwnPassword，字段 username/password/role(user|admin)，rename 另带 newUsername（可改主管理员；改名/改密后该用户现有会话立即失效，改自己需重新登录）；普通用户可设授权到期 expiresAt（epoch 秒，null=永久）或 durationDays（天数），过期后不能登录、现有会话立即失效，管理员无到期
- GET/POST /api/userdata 读/写评分、标签、视频评分、评价、观看次数等：GET 返回 {ok,userdata}；POST 是整份允许字段替换（不是 patch），必须先 GET、保留不改的分区、再提交完整 userdata 对象，省略分区可能被清空；videoActorOverrides/videoStudioOverrides/actorRenames 以服务端为准
- GET /api/sources 来源文件夹；POST /api/sources {action:add|remove,path}（管理员，路径须在 D 盘且存在）
- POST /api/rescan 重新扫描来源文件夹重建 data.js（管理员，同步长请求、无进度接口，只能显示已等待秒数；成功 {ok,output,error}，视频/演员计数只在 output 文本里、不是顶层字段）
- POST /api/backup 生成完整本地备份 zip（管理员）；GET /api/backup/latest 最近备份；GET /api/backup/download?name=xxx 下载
- POST /api/studio-logo?id=<asia:厂牌名|west:厂牌名> 上传厂牌 logo（管理员，普通用户 403）：请求体 JPEG 原始字节 ≤5MB，写入 logos/custom-*.jpg 并把覆盖路径写进 userdata.json 的 studioLogoOverrides，返回 path
- POST /api/photo?name=<演员名> 上传头像（管理员）：请求体是 JPEG 原始字节，≤5MB；写入 photos\\<slug>.jpg 并返回 path，但不会自动改 data.js，写入后把 photoOverrides[<演员名>] = \"<path>?t=<epoch>\" 同步到 userdata
- POST /api/actor/rename {old,new} 演员改名（管理员）：同步评分/标签/评价/照片/公开信息，MP4 演员标签后台更新；改成已存在的演员名会被拒绝，不合并
- POST /api/video/edit {rel,studio:{name,region:asia|west},actors:[...]} 修改单个视频厂牌/演员（管理员，普通用户 403）：视频行「修改」按钮，厂牌在「已有厂牌选择」列表搜索点选（带亚洲/欧美和视频数），或在「手动添加新厂牌」手动输入（空且未点选=未分类厂牌，亚洲/欧美未分类常驻），演员搜索已有添加或手动输入、支持多位；存 userdata.json videoStudioOverrides/videoActorOverrides（键 rel，重新扫描保留），后台同步 MP4/MOV/M4V 元数据 artist/album/album_artist/grouping，MKV 等跳过。
- POST /api/delete {rel} 删除视频（管理员）：只允许 <视频目录> 内，永久删除真实文件、不能恢复（不是移入「已删除」文件夹），调用前必须明确确认
- POST /api/report 提交播放问题 {file:<视频rel>,issue,note,position:<秒>}；GET /api/reports 看报告队列（管理员）；POST /api/report/resolve {id} 标记已修复（管理员）
- GET /api/ed2k 已保存链接+扫描进度；POST /api/ed2k {rel} 服务端计算保存单部；POST /api/ed2k/scan 后台全部生成后轮询 GET 进度（均管理员，App 端不计算哈希）

四、你可以这样吩咐 Muse（例子）
- 「帮我把没头像的演员从厂牌官网抓高清头像，人脸居中完整显示，写回源库」
- 「整理 <视频目录>：按 厂牌 番号 标题 演员 改名，4K 加前缀，查重复和损坏，修不了的标损」
- 「看看播放问题报告队列，把有问题的视频修复后标记完成」
- 「把 Zen Goken 和 OnlyFans Zen Goken 合并成一个人」
- 「备份一次源库并验证能恢复」「给我加一个普通用户账号」

五、抓头像的规矩
- 优先厂牌官网/演员本人官网，其次官方宣传图；身份不确定的不要猜，宁可留空并报告。
- 裁成正方形（600×600 或更高），人脸居中、完整在圆框内，只露脸/脖子/肩膀。
- 写回用 POST /api/photo，再把返回 path 以 photoOverrides[<演员名>]=\"<path>?t=<epoch>\" 同步到 userdata（不要只改 data.js 的 photo）；改数据文件前先备份，改完验证页面能打开、头像显示。

六、改网页/服务端时的规矩
- 修改期间先挂「功能更新中」页面，不要让用户看到白屏或半成品；改完验证登录页和主要功能正常再恢复。
- 改任何数据文件前先备份（带日期后缀），改完核对条数（演员/视频/评分/标签/照片数）没丢。
- 不要改动现有排版和已定的交互，除非我明确要求；只改我点名的那一处。
- 删除、覆盖、批量改名、动电池/系统设置等不可逆操作，先给我清单确认再执行；视频删除是永久删除、不能恢复。
- 整理视频只看文件名/大小/参数，不打开看内容；临时扫描清单用完删除，不要把文件名记进长期记忆。

七、完成后这样汇报
- 做了什么、改了哪些文件、备份在哪、验证结果（页面状态码/条数/抽查）、没做成的和原因、下一步需要我确认什么。
- 长任务分段报告进度：已完成/总数、当前阶段、失败数，不要让我猜是不是卡住了。
""".replacingOccurrences(of: "__SERVER__", with: serverURL)
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.05, green: 0.07, blue: 0.11),
                       Color(red: 0.08, green: 0.08, blue: 0.12),
                       Color(red: 0.11, green: 0.07, blue: 0.10)]
                    : [Color(red: 0.86, green: 0.93, blue: 0.98),
                       Color(red: 0.96, green: 0.95, blue: 0.98),
                       Color(red: 0.99, green: 0.92, blue: 0.94)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ).ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("设置").font(.system(size: 40, weight: .bold)).padding(.top, 24)
                    Text("客户端设置在本机 · 媒体服务器设置点源库进入").font(.subheadline.weight(.semibold)).foregroundColor(.secondary)
                    if !status.isEmpty {
                        Text(status).font(.footnote).foregroundColor(.secondary)
                    }

                    categoryHeader("客户端", "只保存在这台设备，不与服务端同步。端侧字幕翻译也在这一类。")

                    card {
                        Label("外观", systemImage: "circle.lefthalf.filled").font(.headline)
                        Picker("外观模式", selection: $appearanceMode) {
                            Text("跟随系统").tag("system")
                            Text("浅色").tag("light")
                            Text("夜间").tag("dark")
                        }
                        .pickerStyle(.segmented)
                        Text("夜间模式为深色外观；默认跟随系统。外观同时作用于资源库页面。").font(.footnote).foregroundColor(.secondary)
                    }

                    card {
                        Label("AI 字幕翻译", systemImage: "sparkles").font(.headline)
                        Text("播放时在本机识别原声并翻译为简体或繁体中文字幕。")
                            .font(.footnote).foregroundColor(.secondary)
                        Toggle("默认开启翻译", isOn: $defaultTranslateEnabled)
                        Toggle("显示源语言字幕", isOn: $showOriginalSubtitle)
                        Button { showPregenManage = true } label: {
                            HStack(spacing: 12) {
                                Text("预生成字幕").foregroundColor(.primary)
                                Spacer()
                                Text("管理")
                                    .font(.footnote).foregroundColor(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Text("打开视频先预热字幕管线并立即播放，字幕随后跟上，不会默认暂停等待。")
                            .font(.footnote).foregroundColor(.secondary)
                        Button { showAISubtitles = true } label: {
                            HStack(spacing: 12) {
                                Text("管理端侧翻译选项").foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    card {
                        Label("播放", systemImage: "play.rectangle").font(.headline)

                        Text("播放控制栏").font(.subheadline.weight(.semibold))
                        Toggle("视频小窗模式", isOn: $videoPiPEnabled)
                        Toggle("字幕生成小窗模式", isOn: $pregenPiPEnabled)
                        Text("视频小窗：系统播放器与 VLC 播放时都可小窗并切到其他 App（小窗只显示画面）。字幕生成小窗：生成字幕时点小窗图标进入加高小窗，显示 App 图标、标题和生成百分比，进入时视频暂停、只显示字幕小窗不开视频小窗，可切到其他 App 继续生成。")
                            .font(.footnote).foregroundColor(.secondary)

                        Divider()

                        Text("播放引擎").font(.subheadline.weight(.semibold))
                        Picker("播放引擎", selection: $playerEngine) {
                            Text("系统播放器（AI 字幕）").tag("avplayer")
                            Text("VLC / FFmpeg（广格式）").tag("vlc")
                        }
                        Text("系统播放器支持实时 AI 字幕、预生成字幕、小窗和 SMB；VLC（VLCKit 4，内含 FFmpeg 解码）可播 MKV/WMV/AVI 等更多格式（网页视频），同样支持小窗，实时 AI 字幕照常（静音同步音频喂识别器，字幕管线不变）；SMB 视频自动用系统播放器。选系统播放器时，WMV/MKV/TS 等系统打不开的格式会自动改用 VLC 播放，不用手动切换。")
                            .font(.footnote).foregroundColor(.secondary)

                        Divider()

                        Text("播放缓存").font(.subheadline.weight(.semibold))
                        Toggle("预先缓存", isOn: $preCacheEnabled)
                        Picker("缓存上限", selection: $preCacheSizeMB) {
                            Text("256 MB").tag(256)
                            Text("512 MB").tag(512)
                            Text("1 GB").tag(1024)
                            Text("2 GB").tag(2048)
                        }
                        Picker("预缓存时长", selection: $preCacheSeconds) {
                            Text("15 秒").tag(15)
                            Text("30 秒").tag(30)
                            Text("60 秒").tag(60)
                            Text("120 秒").tag(120)
                        }
                        HStack {
                            Text("当前缓存：\(preCache.usageText)").font(.footnote).foregroundColor(.secondary)
                            Spacer()
                            Button("清空缓存") { preCache.clearAll() }
                        }
                        Text("默认开启，大缓存（默认 1 GB / 预缓存 60 秒）让 4K 等高码率视频在局域网也顺畅播放，接近 ddPlayer 的缓冲水平。播放时预先准备下一部开头、保留上一部停止点，并预热字幕翻译；划过后只保留上一部/当前/下一部，退出播放自动清空。只缓存片段，不缓存整部视频。")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    .onAppear { preCache.refreshUsage() }

                    card {
                        Label("本机来源", systemImage: "externaldrive").font(.headline)
                        Text("媒体服务器/SMB/本机档案/Wi-Fi 传输：点底部导航栏右侧 + 新增网络储存。连接信息只保存在这台设备。")
                            .font(.footnote).foregroundColor(.secondary)
                    }

                    card {
                        Button { showAppLog = true } label: {
                            HStack(spacing: 12) {
                                Label("App 日志", systemImage: "doc.text.magnifyingglass").font(.headline)
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Text("字幕管线诊断日志（不含字幕内容），可复制或分享给 Edison 排查。")
                            .font(.footnote).foregroundColor(.secondary)
                    }

                    card {
                        Button { showLicenses = true } label: {
                            HStack(spacing: 12) {
                                Label("开源许可", systemImage: "doc.text").font(.headline)
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }

                    categoryHeader("媒体服务器", "点源库查看源库媒体服务器的设置，与网页设置同步。")

                    card {
                        Button { withAnimation { showYuanKuSettings.toggle() } } label: {
                            HStack(spacing: 12) {
                                Text("Y").font(.system(size: 18, weight: .bold)).foregroundColor(.white)
                                    .frame(width: 38, height: 38)
                                    .background(Color.black, in: RoundedRectangle(cornerRadius: 9))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("源库").font(.headline).foregroundColor(.primary)
                                    Text(serverURL.isEmpty ? "未添加 · 点开设置服务器地址" : serverURL)
                                        .font(.footnote).foregroundColor(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: showYuanKuSettings ? "chevron.down" : "chevron.right")
                                    .font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if showYuanKuSettings {
                    card {
                        Label("源库服务器地址", systemImage: "server.rack").font(.headline)
                        TextField("如 192.168.1.10:8765", text: $draft)
                            .keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
                            .padding(12).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                        Text("填你自己源库服务器的 IP:端口（如 192.168.1.10:8765）或完整网址。保存后立即重新加载资源库。")
                            .font(.footnote).foregroundColor(.secondary)
                        HStack {
                            Button("清除") { draft = "" }
                            Spacer()
                            Button("保存") { serverURL = ServerSettingsView.normalize(draft); onSave() }
                                .font(.body.weight(.semibold))
                        }
                    }


                    card {
                        Label(meRole == "admin" ? "用户管理" : "账号", systemImage: "person.2").font(.headline)
                        if meName.isEmpty {
                            Text("电脑开机并在资源库登录后显示账号。").font(.footnote).foregroundColor(.secondary)
                        } else {
                            Text("当前账号：\(meName)（\(meRole == "admin" ? "管理员" : "普通用户")）\(meExpiryText.isEmpty ? "" : " · " + meExpiryText)")
                                .font(.footnote).foregroundColor(.secondary)
                            Button(meRole == "admin" ? "用户管理 ›" : "账号设置 ›") { showUserMgmt = true }
                                .font(.body.weight(.semibold))
                        }
                    }

                    card {
                        Label("语言 / Language", systemImage: "globe").font(.headline)
                        Picker("语言", selection: $language) {
                            Text("中文").tag("zh")
                            Text("English").tag("en")
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: language) { newValue in Task { await setLanguage(newValue) } }
                        Text("与网页设置同步，保存在服务端。").font(.footnote).foregroundColor(.secondary)
                    }

                    // 服务端媒体来源 (user 2026-12-21 设置分大类):
                    // 来源文件夹与重新扫描在服务端；SMB 等本机来源在客户端大类。
                    card {
                        Label("媒体来源", systemImage: "folder").font(.headline)
                        if meRole != "user" {
                        Text("来源文件夹").font(.subheadline.weight(.semibold))
                        if sources.isEmpty {
                            Text("离线显示默认来源；电脑开机并登录后自动同步。").font(.footnote).foregroundColor(.secondary)
                        }
                        ForEach(sources, id: \.self) { src in
                            HStack {
                                Text(src).font(.footnote).lineLimit(2)
                                Spacer()
                                Button(role: .destructive) {
                                    Task { await removeSource(src) }
                                } label: { Image(systemName: "minus.circle.fill") }
                            }
                        }
                        HStack {
                            TextField("如 <视频目录>", text: $newSource)
                                .autocapitalization(.none).disableAutocorrection(true)
                                .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                            Button("添加") {
                                let v = newSource.trimmingCharacters(in: .whitespaces)
                                guard !v.isEmpty else { return }
                                Task { if await addSource(v) { newSource = "" } }
                            }
                        }
                        Button(rescanning ? "扫描中…" : "重新扫描") { Task { await rescan() } }.disabled(rescanning)
                        if !rescanMsg.isEmpty { Text(rescanMsg).font(.footnote).foregroundColor(.secondary) }
                        }
                        if meRole == "user" {
                            Text("来源文件夹由管理员在服务端管理。").font(.footnote).foregroundColor(.secondary)
                        }
                    }

                    if meRole != "user" { card {
                        Label("数据备份", systemImage: "clock.arrow.circlepath").font(.headline)
                        if !backupInfo.isEmpty {
                            Text(backupInfo).font(.footnote).foregroundColor(.secondary)
                        }
                        HStack {
                            Button("备份到本地") { Task { await backup() } }
                                .disabled(backupProgress != nil)
                            Spacer()
                            Button("下载备份") { Task { await downloadBackup() } }
                                .disabled(backupName.isEmpty || backupProgress != nil)
                            if let backupDownloadURL {
                                ShareLink(item: backupDownloadURL) { Text("分享备份") }
                            }
                        }
                        if let backupProgress {
                            VStack(alignment: .leading, spacing: 4) {
                                ProgressView(value: backupProgress, total: 1.0)
                                    .tint(.yellow)
                                Text("\(backupStage) \(Int(backupProgress * 100))%")
                                    .font(.footnote).foregroundColor(.secondary)
                            }
                        }
                        Divider()
                        Toggle("视频保护（ed2k）", isOn: $videoProtectionEnabled)
                        if videoProtectionEnabled {
                            if !ed2kInfo.isEmpty {
                                Text(ed2kInfo).font(.footnote).foregroundColor(.secondary)
                            }
                            // Separate standalone ed2k backup button (v6.7)
                            Button { Task { await backupEd2k() } } label: {
                                Label("备份 ed2k 链接", systemImage: "link")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.yellow)
                            .foregroundColor(.black)
                            if let ed2kProgress {
                                VStack(alignment: .leading, spacing: 4) {
                                    ProgressView(value: ed2kProgress, total: 1.0)
                                        .tint(.yellow)
                                    Text("\(ed2kStage) \(Int(ed2kProgress * 100))%")
                                        .font(.footnote).foregroundColor(.secondary)
                                }
                            }
                            HStack {
                                Button("查看已保存") { Task { await ed2kStatus() } }
                                Spacer()
                                Button("全部生成") { Task { await ed2kScan() } }
                                if let ed2kExportURL {
                                    ShareLink(item: ed2kExportURL) { Text("分享 ed2k 备份") }
                                }
                            }
                        }
                        Text("完整备份在电脑服务端生成，含图片、评价、标签和视频保护 ed2k 链接（ed2k.json），一并备份。视频保护在服务端计算保存，App 端不计算；开启后播放器 … 菜单可保存当前视频。")
                            .font(.footnote).foregroundColor(.secondary)
                    } }

                    card {
                        Label("如何用 Muse 操作", systemImage: "sparkles").font(.headline)
                        Text("把下面整段说明复制给你的 Muse，它就能按接口帮你操作你自己的源库（抓头像、整理视频、修播放问题、备份、用户管理）。服务器地址已自动填好，尖括号里换成你自己的。")
                            .font(.footnote).foregroundColor(.secondary)
                        Button(guideCopied ? "已复制" : "复制说明") {
                            UIPasteboard.general.string = museGuideText
                            guideCopied = true
                        }.font(.body.weight(.semibold))
                        DisclosureGroup("查看说明全文") {
                            Text(museGuideText)
                                .font(.caption)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    }

                    Text("源库 v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
                        .font(.footnote).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            // Pull-to-refresh (user 2026-12-21): both 资源库 and
            // 设置 refresh by pulling down at the top, instead of
            // force-refreshing on every tab switch.
            .refreshable { await forceRefresh() }
        }
        .onAppear { Task { await forceRefresh() } }
        .sheet(isPresented: $showUserMgmt) { userMgmtSheet }
        .sheet(isPresented: $showAISubtitles) { AISubtitleSettingsView(bridge: bridge) }
        .sheet(isPresented: $showPregenManage) { PregenSubtitleManageView(bridge: bridge) }
        .sheet(isPresented: $showAppLog) { AppLogView() }
        .sheet(isPresented: $showLicenses) { LicensesView() }
    }


    // Next level: all user forms live here; Settings shows current user only.
    private var meExpiryText: String {
        guard meRole == "user", let exp = meExpiresAt else { return meRole == "user" ? "永久" : "" }
        let d = Date(timeIntervalSince1970: exp)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
        return (exp <= Date().timeIntervalSince1970 ? "已过期 · " : "") + "授权到期 " + f.string(from: d)
    }

    private func expiryText(_ u: [String: Any]) -> String {
        let role = (u["role"] as? String) ?? "user"
        let legacy = (u["legacy"] as? Bool) ?? false
        if legacy || role == "admin" { return "" }
        guard let exp = (u["expiresAt"] as? NSNumber)?.doubleValue else { return "永久" }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
        return (exp <= Date().timeIntervalSince1970 ? "已过期 · " : "") + "授权到期 " + f.string(from: Date(timeIntervalSince1970: exp))
    }

    // -1 = permanent; otherwise epoch seconds
    private func expiryEpoch(duration: String, custom: Date) -> Double {
        if duration == "custom" { return custom.timeIntervalSince1970 }
        let days = Double(duration) ?? 0
        return days > 0 ? Date().timeIntervalSince1970 + days * 86400 : -1
    }

    @ViewBuilder
    private func durationPicker(_ selection: Binding<String>) -> some View {
        Picker("授权时长", selection: selection) {
            Text("永久").tag("0")
            Text("1 天").tag("1")
            Text("7 天").tag("7")
            Text("30 天").tag("30")
            Text("90 天").tag("90")
            Text("1 年").tag("365")
            Text("自定义日期").tag("custom")
        }
    }

    private var userMgmtSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(meRole == "admin" ? "用户管理" : "账号设置").font(.title2.weight(.bold))
                    Spacer()
                    Button("关闭") { showUserMgmt = false }
                }
                Text("当前账号：\(meName)（\(meRole == "admin" ? "管理员" : "普通用户")）\(meExpiryText.isEmpty ? "" : " · " + meExpiryText)")
                    .font(.footnote).foregroundColor(.secondary)
                if !status.isEmpty {
                    Text(status).font(.footnote).foregroundColor(.secondary)
                }
                if meRole == "admin" {
                    Button("授权管理 ›") { showAuthMgmt = true }
                        .font(.body.weight(.semibold))
                    Divider()
                }
                if !meName.isEmpty {
                    SecureField("当前密码", text: $ownCurrentPassword)
                        .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    SecureField("新密码（至少 6 位）", text: $ownNewPassword)
                        .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    SecureField("再次填写新密码", text: $ownConfirmPassword)
                        .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    if !ownConfirmPassword.isEmpty && ownConfirmPassword != ownNewPassword {
                        Text("两次填写的新密码不一致").font(.footnote).foregroundColor(.red)
                    }
                    HStack {
                        Spacer()
                        Button("保存修改") { Task { await changeOwnPassword() } }
                    }
                    Button("退出登录", role: .destructive) { showUserMgmt = false; Task { await logout() } }
                }
            }
            .padding(20)
        }
        .sheet(isPresented: $showAuthMgmt) { authMgmtSheet }
    }

    // Next-next level: 授权管理 — per-user 改用户名/改密码, role,
    // authorization duration, delete; 新建用户 below. Own 修改密码/logout
    // stay in the previous level (用户管理 / 账号设置).
    private var authMgmtSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("授权管理").font(.title2.weight(.bold))
                    Spacer()
                    Button("关闭") { showAuthMgmt = false }
                }
                if !status.isEmpty {
                    Text(status).font(.footnote).foregroundColor(.secondary)
                }
                ForEach(users.indices, id: \.self) { i in
                    let u = users[i]
                    let name = (u["username"] as? String) ?? ""
                    let role = (u["role"] as? String) ?? "user"
                    let legacy = (u["legacy"] as? Bool) ?? false
                    VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name).font(.body.weight(.semibold))
                                    Text((legacy ? "主管理员" : (role == "admin" ? "管理员" : "普通用户")) + (expiryText(u).isEmpty ? "" : " · " + expiryText(u)))
                                        .font(.caption).foregroundColor(.secondary)
                                }
                                Spacer()
                                Button("改用户名") { renameUserName = name; renameNewName = name }.font(.footnote)
                                Button("改密码") { resetUserName = name; resetPassword = ""; resetConfirmPassword = "" }.font(.footnote)
                                if !legacy && name != meName {
                                    Button(role == "admin" ? "设为普通" : "设为管理员") {
                                        Task { await manageUser(action: "setRole", username: name, role: role == "admin" ? "user" : "admin") }
                                    }.font(.footnote)
                                    Button(role: .destructive) {
                                        userToDelete = name; confirmDeleteUser = true
                                    } label: { Image(systemName: "trash") }
                                }
                            }
                            if role != "admin" {
                                DisclosureGroup("授权时间") {
                                    VStack(alignment: .leading, spacing: 8) {
                                        durationPicker(Binding(
                                            get: { expiryDuration[name] ?? "30" },
                                            set: { expiryDuration[name] = $0 }))
                                        if (expiryDuration[name] ?? "30") == "custom" {
                                            DatePicker("到期时间", selection: Binding(
                                                get: { expiryDate[name] ?? Date().addingTimeInterval(30 * 86400) },
                                                set: { expiryDate[name] = $0 }))
                                        }
                                        Button("保存授权") {
                                            let epoch = expiryEpoch(duration: expiryDuration[name] ?? "30",
                                                                    custom: expiryDate[name] ?? Date().addingTimeInterval(30 * 86400))
                                            Task { await manageUser(action: "setExpiry", username: name, expiry: epoch) }
                                        }.font(.body.weight(.semibold))
                                    }
                                }.font(.footnote)
                            }
                    }
                    Divider()
                }
                if !renameUserName.isEmpty {
                    HStack {
                        TextField("把 \(renameUserName) 改为（字母/数字/._-）", text: $renameNewName)
                            .autocapitalization(.none).disableAutocorrection(true)
                            .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        Button("保存用户名") {
                            Task { await manageUser(action: "rename", username: renameUserName, newUsername: renameNewName.trimmingCharacters(in: .whitespaces)) }
                        }
                    }
                    Text("改名后该用户现有登录失效，需用新用户名重新登录。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if !resetUserName.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        SecureField("给 \(resetUserName) 的新密码（至少 6 位）", text: $resetPassword)
                            .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        SecureField("再次填写新密码", text: $resetConfirmPassword)
                            .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        if !resetConfirmPassword.isEmpty && resetConfirmPassword != resetPassword {
                            Text("两次填写的新密码不一致").font(.footnote).foregroundColor(.red)
                        }
                        HStack {
                            Spacer()
                            Button("保存修改") {
                                if resetPassword != resetConfirmPassword {
                                    status = "两次填写的新密码不一致"
                                } else {
                                    Task { await manageUser(action: "setPassword", username: resetUserName, password: resetPassword) }
                                }
                            }
                        }
                    }
                }
                    Button("新建用户 ›") { showNewUser = true }
                        .font(.body.weight(.semibold))
            }
            .padding(20)
        }
        .sheet(isPresented: $showNewUser) { newUserSheet }
        .confirmationDialog("删除用户 \(userToDelete)？", isPresented: $confirmDeleteUser, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                Task { await manageUser(action: "delete", username: userToDelete) }
            }
            Button("取消", role: .cancel) {}
        }
    }


    // Next level under 授权管理: 新建用户 — add-user form only.
    private var newUserSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("新建用户").font(.title2.weight(.bold))
                    Spacer()
                    Button("关闭") { showNewUser = false }
                }
                if !status.isEmpty {
                    Text(status).font(.footnote).foregroundColor(.secondary)
                }
                TextField("新用户名（字母/数字/._-）", text: $newUserName)
                    .autocapitalization(.none).disableAutocorrection(true)
                    .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                SecureField("新用户密码（至少 6 位）", text: $newUserPassword)
                    .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                SecureField("再次填写新密码", text: $newUserConfirmPassword)
                    .padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                if !newUserConfirmPassword.isEmpty && newUserConfirmPassword != newUserPassword {
                    Text("两次填写的新密码不一致").font(.footnote).foregroundColor(.red)
                }
                Picker("角色", selection: $newUserRole) {
                    Text("普通用户").tag("user")
                    Text("管理员").tag("admin")
                }.pickerStyle(.segmented)
                if newUserRole != "admin" {
                    durationPicker($newUserDuration)
                    if newUserDuration == "custom" {
                        DatePicker("到期时间", selection: $newUserCustomDate)
                    }
                }
                HStack {
                    Spacer()
                    Button("添加用户") {
                        if newUserPassword != newUserConfirmPassword {
                            status = "两次填写的新密码不一致"
                        } else {
                            let epoch = newUserRole == "admin" ? -1 : expiryEpoch(duration: newUserDuration, custom: newUserCustomDate)
                            Task {
                                await manageUser(action: "create", username: newUserName.trimmingCharacters(in: .whitespaces), password: newUserPassword, role: newUserRole, expiry: epoch)
                                if newUserName.isEmpty { showNewUser = false }
                            }
                        }
                    }.font(.body.weight(.semibold))
                }
                Text("普通用户可浏览、播放、评分和报告问题；删除视频、来源文件夹、备份和用户管理仅管理员。授权到期后普通用户不能登录，现有会话立即失效。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            .padding(20)
        }
    }

    // 设置大类标题 (user 2026-12-21): 客户端在上、服务端在下。
    private func categoryHeader(_ title: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.weight(.bold))
            Text(note).font(.footnote).foregroundColor(.secondary)
        }
        .padding(.top, 10)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .foregroundColor(.primary)
            .background((colorScheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.78)),
                        in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24)
                .stroke(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.08), lineWidth: 1))
            .shadow(color: .black.opacity(0.06), radius: 12, x: 0, y: 4)
    }

    // MARK: JS bridge actions (same APIs as the web page)

    private func run(_ label: String, _ js: String, arguments: [String: Any] = [:]) async -> String? {
        busy = true; defer { busy = false }
        do {
            let out = try await bridge.eval(js, arguments: arguments)
            status = label + "完成"  // never dump raw JSON into the UI
            return out
        } catch {
            status = label + "失败：" + error.localizedDescription
            return nil
        }
    }

    /// Pull-to-refresh (v7.1): re-reads server state
    /// with cache bypass — account, sources, latest backup, ed2k
    /// count/scan progress (resuming the progress poll if a scan
    /// is running server-side) and local cache usage. Overlapping
    /// triggers coalesce into at most one extra run.
    private func forceRefresh() async {
        if forceRefreshInFlight { forceRefreshPending = true; return }
        forceRefreshInFlight = true
        defer { forceRefreshInFlight = false }
        repeat {
            forceRefreshPending = false
            draft = serverURL
            preCache.refreshUsage()
            AppLog.write("settings", "pull refresh")
            await load()
            await ed2kStatus(updateStatus: false)
        } while forceRefreshPending
    }

    /// Protocol 0.1 §3.3/3.4/3.6: judge by HTTP status + ok first;
    /// 503 maintenance:true is 功能更新中, never an auth failure.
    /// Returns a user-facing message for a failed API envelope.
    private static func apiErrorText(_ env: [String: Any]?) -> String? {
        guard let env else { return "服务端无响应" }
        let status = (env["_status"] as? NSNumber)?.intValue ?? 0
        let data: [String: Any] = (env["data"] as? [String: Any]) ?? env
        if status == 503, (data["maintenance"] as? Bool) == true {
            return "功能更新中，稍等一下再试"
        }
        if status == 401 { return "未登录或授权已过期，请到资源库重新登录" }
        if status == 403 { return "需要管理员权限" }
        if status != 200 || (data["ok"] as? Bool) != true {
            if let err = data["error"] as? String, !err.isEmpty { return err }
            return status == 0 ? "服务端无响应" : "服务器返回 \(status)"
        }
        return nil
    }

    private func load() async {
        // Protocol 0.1: GET /api/userdata -> {ok, userdata:{prefs:{lang}}},
        // GET /api/sources -> {ok, sources:[...]},
        // GET /api/backup/latest -> {ok, latest:{name,size,mtime}|null},
        // GET /api/users -> {ok, me:{username,role,expiresAt}, users:[...]}.
        // Reads use no-store (§3.5); status is checked before parsing (§3.2).
        let js = """
        const j = async (u) => { try { const c = new AbortController(); setTimeout(() => c.abort(), 4000);
          const r = await fetch(u, {signal: c.signal, cache: 'no-store'});
          const d = await r.json().catch(() => null);
          return {_status: r.status, data: d}; } catch(e) { return {_status: 0, data: null}; } };
        const u = await j('/api/userdata');
        const s = await j('/api/sources');
        const b = await j('/api/backup/latest');
        const us = await j('/api/users');
        return JSON.stringify({u:u, s:s, b:b, us:us,
          lsLang:(localStorage.getItem('actorLang')||localStorage.getItem('language')||localStorage.getItem('lang')||'')});
        """
        guard let out = await run("读取设置", js),
              let data = out.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let uEnv = root["u"] as? [String: Any]
        let userdata = (uEnv?["data"] as? [String: Any])?["userdata"] as? [String: Any]
        let prefs = userdata?["prefs"] as? [String: Any]
        if let lang = (prefs?["lang"] as? String) ?? (root["lsLang"] as? String), !lang.isEmpty {
            language = lang.lowercased().hasPrefix("en") ? "en" : "zh"
        }
        if let list = ((root["s"] as? [String: Any])?["data"] as? [String: Any])?["sources"] as? [String] {
            sources = list
        } else if let list = userdata?["sources"] as? [String] {
            sources = list
        }
        let bData = (root["b"] as? [String: Any])?["data"] as? [String: Any]
        if let formatted = Self.formatBackup(bData) {
            backupInfo = formatted
            backupName = Self.backupFileName(bData) ?? backupName
        }
        let usData = (root["us"] as? [String: Any])?["data"] as? [String: Any]
        if let me = usData?["me"] as? [String: Any] {
            meName = (me["username"] as? String) ?? ""
            meRole = (me["role"] as? String) ?? ""
            meExpiresAt = (me["expiresAt"] as? NSNumber)?.doubleValue
            users = (usData?["users"] as? [[String: Any]]) ?? []
        }
        // Maintenance / auth / offline are different states (§3.6, §9.4).
        if let err = Self.apiErrorText(uEnv) {
            status = err == "服务端无响应"
                ? "电脑离线：设置项已显示，开机登录后自动同步"
                : err
        } else {
            status = "设置已与网页同步读取"
        }
    }

    /// Apply a POST /api/users envelope {_status, data, me, users}.
    /// Returns true only on HTTP 200 + ok:true.
    @discardableResult
    private func applyUsers(_ out: String?) -> Bool {
        guard let out, let data = out.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            status = "用户管理：服务端无响应"
            return false
        }
        if let list = root["users"] as? [[String: Any]] { users = list }
        if let me = root["me"] as? [String: Any] {
            meName = (me["username"] as? String) ?? meName
            meRole = (me["role"] as? String) ?? meRole
            meExpiresAt = (me["expiresAt"] as? NSNumber)?.doubleValue
        }
        if let err = Self.apiErrorText(root) {
            status = "用户管理：" + err
            return false
        }
        return true
    }

    private func manageUser(action: String, username: String, password: String = "", role: String = "user", expiry: Double = -2, newUsername: String = "") async {
        let wasSelf = (username == meName)
        // Protocol 0.1 §8.1: send only the fields the action defines;
        // admins never carry an expiry, role must be user|admin.
        let js = """
        let payload;
        if (action === 'create') {
          payload = {action: action, username: username, password: password,
                     role: (role === 'admin' ? 'admin' : 'user')};
          if (payload.role !== 'admin') {
            if (expiry >= 0) payload.expiresAt = Math.floor(expiry);
            else if (expiry === -1) payload.expiresAt = null;
          }
        } else if (action === 'delete') {
          payload = {action: action, username: username};
        } else if (action === 'setRole') {
          payload = {action: action, username: username,
                     role: (role === 'admin' ? 'admin' : 'user')};
        } else if (action === 'setPassword') {
          payload = {action: action, username: username, password: password};
        } else if (action === 'rename') {
          payload = {action: action, username: username, newUsername: newUsername};
        } else if (action === 'setExpiry') {
          payload = {action: action, username: username,
                     expiresAt: expiry >= 0 ? Math.floor(expiry) : null};
        } else {
          return JSON.stringify({_status: 400, data: {ok: false, error: '未知操作'}});
        }
        const p = await fetch('/api/users', {method:'POST', cache: 'no-store',
          headers:{'Content-Type':'application/json'}, body: JSON.stringify(payload)});
        const d = await p.json().catch(() => null);
        let me = null, users = null;
        if (p.ok && d && d.ok) {
          if (Array.isArray(d.users)) users = d.users;
          const u = await fetch('/api/users', {cache: 'no-store'});
          const ud = await u.json().catch(() => null);
          if (u.ok && ud && ud.ok) { me = ud.me || null; users = ud.users || users; }
        }
        return JSON.stringify({_status: p.status, data: d, me: me, users: users});
        """
        let out = await run("用户管理", js, arguments: ["action": action, "username": username, "password": password, "role": role, "expiry": expiry, "newUsername": newUsername])
        let ok = applyUsers(out)
        guard ok else { return }
        if action == "create" { newUserName = ""; newUserPassword = ""; newUserConfirmPassword = "" }
        if action == "setPassword" { resetUserName = ""; resetPassword = ""; resetConfirmPassword = "" }
        if action == "rename" { renameUserName = ""; renameNewName = "" }
        // Renaming/resetting yourself invalidates your own session (§4.3);
        // the server also flags relogin:true in that case.
        let relogin = (out ?? "").contains("\"relogin\":true") || (out ?? "").contains("\"relogin\": true")
        if wasSelf && (action == "rename" || action == "setPassword" || relogin) {
            showAuthMgmt = false
            showUserMgmt = false
            await logout()
            status = "已修改，请用新用户名/新密码重新登录"
        }
    }

    private func changeOwnPassword() async {
        guard ownNewPassword == ownConfirmPassword else {
            status = "两次填写的新密码不一致"
            return
        }
        let js = """
        const p = await fetch('/api/users', {method:'POST', cache: 'no-store',
          headers:{'Content-Type':'application/json'},
          body: JSON.stringify({action: 'changeOwnPassword', currentPassword: cur, newPassword: newPw})});
        const d = await p.json().catch(() => null);
        return JSON.stringify({_status: p.status, data: d});
        """
        let out = await run("修改密码", js, arguments: ["cur": ownCurrentPassword, "newPw": ownNewPassword])
        guard applyUsers(out) else { return }  // keep fields on failure
        ownCurrentPassword = ""; ownNewPassword = ""; ownConfirmPassword = ""
        // §8.1: success carries relogin:true, old session is invalid (§4.3).
        showUserMgmt = false
        await logout()
        status = "密码已修改，请用新密码重新登录"
    }

    private func logout() async {
        _ = await run("退出登录", "await fetch('/logout', {cache: 'no-store'}).catch(() => null); location.href = '/login'; return '已退出';")
        meName = ""; meRole = ""; users = []; meExpiresAt = nil
    }

    private func setLanguage(_ lang: String) async {
        // Protocol 0.1 §8.2: GET {ok,userdata}, change only
        // userdata.prefs.lang, POST the whole userdata object back.
        let js = """
        const r = await fetch('/api/userdata', {cache: 'no-store'});
        const d = await r.json().catch(() => null);
        if (!r.ok || !d || !d.ok || !d.userdata || typeof d.userdata !== 'object') {
          return JSON.stringify({_status: r.status, data: d});
        }
        const u = d.userdata;
        if (!u.prefs || typeof u.prefs !== 'object') u.prefs = {};
        u.prefs.lang = lang;
        const p = await fetch('/api/userdata', {method:'POST', cache: 'no-store',
          headers:{'Content-Type':'application/json'}, body: JSON.stringify(u)});
        const pd = await p.json().catch(() => null);
        if (p.ok && pd && pd.ok) {
          localStorage.setItem('actorLang', lang);
          localStorage.setItem('language', lang); localStorage.setItem('lang', lang);
          location.reload();
        }
        return JSON.stringify({_status: p.status, data: pd});
        """
        let out = await run("语言已保存到服务端", js, arguments: ["lang": lang])
        if let out, let data = out.data(using: .utf8),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let err = Self.apiErrorText(root) {
            status = "语言保存失败：" + err
        }
    }

    /// Protocol 0.1 §8.3: POST /api/sources {action:add|remove, path}
    /// one folder at a time; the response list is authoritative.
    /// (The old whole-list body and userdata.sources write were not
    /// protocol fields and were silently discarded by the server.)
    private func changeSource(action: String, path: String) async -> Bool {
        let js = """
        const p = await fetch('/api/sources', {method:'POST', cache: 'no-store',
          headers:{'Content-Type':'application/json'},
          body: JSON.stringify({action: action, path: path})});
        const d = await p.json().catch(() => null);
        return JSON.stringify({_status: p.status, data: d});
        """
        let out = await run(action == "add" ? "添加来源文件夹" : "移除来源文件夹", js,
                            arguments: ["action": action, "path": path])
        guard let out, let data = out.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            status = "来源文件夹保存失败：服务端无响应"
            return false
        }
        if let err = Self.apiErrorText(root) {
            status = "来源文件夹保存失败：" + err
            return false
        }
        if let list = (root["data"] as? [String: Any])?["sources"] as? [String] {
            sources = list
        }
        status = "来源文件夹已保存，重新扫描后生效"
        return true
    }

    private func addSource(_ path: String) async -> Bool {
        await changeSource(action: "add", path: path)
    }

    private func removeSource(_ path: String) async {
        _ = await changeSource(action: "remove", path: path)
    }

    private func rescan() async {
        guard !rescanning else { return }
        rescanning = true
        let start = Date()
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                rescanMsg = "扫描中… \(Int(Date().timeIntervalSince(start)))s"
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        // Protocol 0.1 §8.3: synchronous, no progress API (elapsed
        // seconds only); counts live in output text, not top level.
        let js = """
        const p = await fetch('/api/rescan', {method:'POST', cache: 'no-store'});
        const d = await p.json().catch(() => null);
        let counts = '';
        if (d && typeof d.output === 'string') {
          try { const o = JSON.parse(d.output.trim().split('\\n').pop());
            if (o && o.videos != null && o.actors != null) {
              counts = o.videos + ' 部视频 / ' + o.actors + ' 位演员';
            } } catch(e) {}
        }
        if (p.ok && d && d.ok) location.reload();
        return JSON.stringify({_status: p.status, data: d, counts: counts});
        """
        let r = await run("重新扫描", js)
        ticker.cancel()
        let sec = Int(Date().timeIntervalSince(start))
        if let r, let data = r.data(using: .utf8),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let err = Self.apiErrorText(root) {
                rescanMsg = "扫描失败：\(err) (\(sec)s)"
            } else {
                let counts = (root["counts"] as? String) ?? ""
                rescanMsg = counts.isEmpty
                    ? "扫描完成 (\(sec)s)，刷新查看"
                    : "扫描完成 (\(sec)s，\(counts))，刷新查看"
            }
        } else {
            rescanMsg = "扫描失败：服务端无响应 (\(sec)s)"
        }
        rescanning = false
    }

    /// Ticker for server-side backup (no server progress API): bar
    /// advances to 90% while waiting, caller sets 100% on return.
    /// Keeps ticking past 90% with elapsed seconds so a slow server
    /// never looks frozen (v6.8: user stuck at 90% on 4G, old JS
    /// fetch had no timeout and waited forever).
    private func startBackupTicker(stage: String) -> Task<Void, Never> {
        backupStageBase = stage
        backupStage = stage
        backupProgress = 0.05
        let started = Date()
        return Task { @MainActor in
            while !Task.isCancelled, backupProgress != nil {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled, let cur = backupProgress else { break }
                if cur < 0.9 {
                    backupProgress = min(0.9, cur + 0.07)
                }
                let elapsed = Int(Date().timeIntervalSince(started))
                backupStage = elapsed >= 5
                    ? "\(backupStageBase) 已等待 \(elapsed)s"
                    : backupStageBase
            }
        }
    }

    private func finishBackupProgress(ok: Bool) async {
        backupProgress = ok ? 1.0 : nil
        if ok {
            backupStageBase = "备份完成"
            backupStage = "备份完成"
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            backupProgress = nil
        }
    }

    private func backupRequest(_ path: String, method: String, timeout: TimeInterval) async -> URLRequest? {
        guard let base = URL(string: serverURL),
              let url = URL(string: path, relativeTo: base) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let cookies = await bridge.webView?.configuration.websiteDataStore.httpCookieStore.allCookies(),
           !cookies.isEmpty {
            req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        return req
    }

    private func backupJSON(_ req: URLRequest) async throws -> [String: Any] {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        // Protocol 0.1 §3.3/3.4/3.6: status first, then ok;
        // 503 maintenance:true is 功能更新中, not an auth failure.
        if code == 503, (dict["maintenance"] as? Bool) == true {
            throw NSError(domain: "源库", code: code,
                          userInfo: [NSLocalizedDescriptionKey: "功能更新中，稍等一下再试"])
        }
        guard code == 200, (dict["ok"] as? Bool) == true else {
            let msg: String
            switch code {
            case 401: msg = "未登录或授权已过期，请到资源库重新登录"
            case 403: msg = "需要管理员权限"
            default: msg = (dict["error"] as? String) ?? "服务器返回 \(code)"
            }
            throw NSError(domain: "源库", code: code,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return dict
    }

    /// 备份到本地 (v6.8): native URLSession with hard timeouts instead
    /// of the WKWebView JS fetch (no timeout -> infinite 90% when the
    /// network switched / server busy with ed2k scan). Pre-checks the
    /// server, POSTs with 45s timeout, and if the response is lost
    /// polls /api/backup/latest for a new backup name before failing.
    /// Progress always clears: success, failure or timeout.
    private func backup() async {
        guard backupProgress == nil else { return }
        let ticker = startBackupTicker(stage: "连接服务端…")
        defer { ticker.cancel() }
        func fail(_ message: String) async {
            ticker.cancel()
            backupProgress = nil
            status = message
            AppLog.write("backup", "failed: \(message)")
        }
        func succeed(_ dict: [String: Any]) async {
            guard let formatted = Self.formatBackup(dict) else {
                await fail("备份失败：服务端返回异常，可重试")
                return
            }
            backupInfo = formatted
            backupName = Self.backupFileName(dict) ?? backupName
            status = "备份完成：" + formatted.replacingOccurrences(of: "最近备份：", with: "")
            AppLog.write("backup", "done \(backupName)")
            ticker.cancel()
            await finishBackupProgress(ok: true)
        }
        // Pre-check + record previous backup name (8s, fail fast).
        var previousName = backupName
        do {
            guard let req = await backupRequest("api/backup/latest", method: "GET", timeout: 8) else {
                await fail("备份失败：服务器地址无效，先在设置里填好地址")
                return
            }
            let latest = try await backupJSON(req)
            previousName = Self.backupFileName(latest) ?? previousName
        } catch {
            let ns = error as NSError
            await fail(ns.domain == "源库"
                ? "备份失败：" + ns.localizedDescription
                : "备份失败：连不上服务端（检查同一 Wi-Fi、电脑开机、服务端运行），可重试")
            return
        }
        backupStageBase = "服务端生成备份中…"
        AppLog.write("backup", "start previous=\(previousName)")
        do {
            guard let req = await backupRequest("api/backup", method: "POST", timeout: 45) else {
                await fail("备份失败：服务器地址无效，先在设置里填好地址")
                return
            }
            let dict = try await backupJSON(req)
            await succeed(dict)
        } catch {
            // Response lost / timed out: server may still finish.
            // Poll latest for a new name up to ~45s before failing.
            backupStageBase = "请求超时，确认服务端是否已生成…"
            AppLog.write("backup", "post error \(error.localizedDescription), polling latest")
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let req = await backupRequest("api/backup/latest", method: "GET", timeout: 5),
                      let latest = try? await backupJSON(req),
                      let name = Self.backupFileName(latest),
                      !name.isEmpty, name != previousName else { continue }
                await succeed(latest)
                return
            }
            await fail("备份失败：服务端超时无响应（可能在忙 ed2k 生成，或网络已切换），进度已停止，可重试")
        }
    }

    /// Studio bucket for an ed2k item, mirroring the web studio tab
    /// (index.html videoStudioOf/autoStudioNameOfVideo) so the split
    /// matches what user sees there. rel is
    /// video/<亚洲|欧美>/<厂牌文件夹>/<file> — v6.7 took component[1]
    /// (the region) as the studio, so 131 Asian links showed as
    /// "1 个厂牌" (v6.9 fix). Generic folders （新建文件夹/其他/Other)
    /// and actor-name folders （悠斗/KAKA/ZEN) are NOT studios: filename
    /// prefix / OND-XIK code fallback, else unclassified, split into
    /// 亚洲未分类厂牌 / 欧美未分类厂牌 exactly like the web.
    static func ed2kStudioBucket(rel: String, override: [String: Any]?) -> String {
        let parts = rel.split(separator: "/").map(String.init)
        var region = ""
        var folder = ""
        if let idx = parts.firstIndex(where: { $0 == "亚洲" || $0 == "欧美" }) {
            region = parts[idx] == "亚洲" ? "asia" : "west"
            if idx + 1 < parts.count - 1 { folder = parts[idx + 1] }
        }
        func unclassified(_ r: String) -> String {
            r == "asia" ? "亚洲未分类厂牌" : r == "west" ? "欧美未分类厂牌" : "未分类厂牌"
        }
        if let override {
            let name = (override["name"] as? String) ?? ""
            let oRegion = (override["region"] as? String) ?? ""
            if !name.isEmpty { return name }
            return unclassified(oRegion == "asia" || oRegion == "west" ? oRegion : region)
        }
        let alias: [String: String] = [
            "KristenBjorn": "Kristen Bjorn", "Men at play": "MenAtPlay",
            "MENatPLAY": "MenAtPlay", "Peter Fever": "PeterFever",
            "PeterFever": "PeterFever", "FC": "FC2", "FC2": "FC2",
            "东京生活": "东京生活", "東京生活": "东京生活",
            "Raw Fuck Club": "Raw Fuck Club", "RawFuckClub": "Raw Fuck Club",
            "Cutler's Den": "Cutler's Den", "Hot Older Male": "Hot Older Male",
            "Raging Stallion": "Raging Stallion",
            "Lucas Entertainment": "Lucas Entertainment", "TitanMen": "TitanMen",
            "TimTales": "TimTales", "JapanBoyz": "JapanBoyz",
            "Randy Blue": "Randy Blue", "Bound Gods": "Bound Gods",
            "Falcon": "Falcon Studios", "Kink Men": "Kink Men",
            "OnlyFans": "OnlyFans", "DANJI": "DANJI", "HUNK": "HUNK",
            "Vfactory": "Vfactory", "G@MES": "G@MES", "BUMP": "BUMP",
            "BRAVO": "BRAVO", "blc": "blc", "MEN": "MEN", "Butch": "Butch",
            "TheGuySite": "TheGuySite", "FuckerMate": "FuckerMate",
            "JFree": "JFree", "MenOver30": "MenOver30", "Fist": "Fist",
            "淫行": "淫行",
        ]
        var filename = parts.last ?? ""
        for prefix in ["4K ", "修 ", "损 "] where filename.hasPrefix(prefix) {
            filename = String(filename.dropFirst(prefix.count))
        }
        if ["悠斗", "KAKA", "ZEN"].contains(folder) {
            let upper = filename.uppercased()
            let code = upper.hasPrefix("GV-") ? String(upper.dropFirst(3)) : upper
            for p in ["OND", "XIK"] where code.hasPrefix(p) {
                let rest = code.dropFirst(p.count)
                if let first = rest.first, first.isNumber { return "G@MES" }
            }
            return unclassified(region)
        }
        if ["新建文件夹 (5)", "新建文件夹", "其他", "Other", "other", ""].contains(folder) {
            for key in alias.keys.sorted(by: { $0.count > $1.count })
            where filename.lowercased().hasPrefix(key.lowercased()) {
                return alias[key] ?? key
            }
            return unclassified(region)
        }
        return alias[folder] ?? folder
    }

    /// Standalone ed2k backup (v6.7): fetch saved links from server
    /// (App does no hashing), write yuanku-ed2k.txt, offer share.
    private func backupEd2k() async {
        ed2kBackupInFlight = true
        defer { ed2kBackupInFlight = false }
        ed2kStage = "从服务端读取 ed2k…"
        ed2kProgress = 0.1
        let js = """
        const r = await fetch('/api/ed2k', {cache: 'no-store'});
        const d = await r.json().catch(() => null);
        if (!r.ok || !d || !d.ok) {
          return JSON.stringify({_status: r.status, data: d});
        }
        const ur = await fetch('/api/userdata', {cache: 'no-store'});
        const u = await ur.json().catch(() => null);
        const ud = (u && u.userdata) || {};
        return JSON.stringify({_status: 200, data: {ok: true},
          items: d.items || {}, scan: d.scan || {},
          overrides: ud.videoStudioOverrides || {}});
        """
        let out = await run("备份 ed2k 链接", js)
        let root = (try? JSONSerialization.jsonObject(
            with: (out ?? "").data(using: .utf8) ?? Data())) as? [String: Any]
        guard let root, Self.apiErrorText(root) == nil else {
            ed2kProgress = nil
            status = "备份 ed2k 失败：" + (Self.apiErrorText(root) ?? "服务端无响应")
            return
        }
        ed2kProgress = 0.6
        ed2kStage = "按厂牌拆分写入…"
        let items = (root["items"] as? [String: Any]) ?? [:]
        let overrides = (root["overrides"] as? [String: Any]) ?? [:]
        // Split by studio with the web studio-tab rules (v6.9):
        // rel video/<地区>/<厂牌文件夹>/<file>, alias/generic/actor-folder
        // handling, unclassified split 亚洲/欧美 and sorted last.
        var byStudio: [String: [String]] = [:]
        for (rel, value) in items {
            guard let link = (value as? [String: Any])?["link"] as? String else { continue }
            let studio = Self.ed2kStudioBucket(
                rel: rel, override: overrides[rel] as? [String: Any])
            byStudio[studio, default: []].append(link)
        }
        let studios = byStudio.keys.sorted {
            let aUn = $0.contains("未分类厂牌"), bUn = $1.contains("未分类厂牌")
            if aUn != bUn { return bUn }
            return $0.localizedCompare($1) == .orderedAscending
        }
        let totalLines = byStudio.values.reduce(0) { $0 + $1.count }
        // Folder with one txt per studio + grouped 全部.txt
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yuanku-ed2k-by-studio", isDirectory: true)
        do {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var grouped: [String] = []
            for (idx, studio) in studios.enumerated() {
                let links = (byStudio[studio] ?? []).sorted()
                let safe = studio.replacingOccurrences(of: "/", with: "-")
                    .replacingOccurrences(of: ":", with: "-")
                try links.joined(separator: "\n").write(
                    to: dir.appendingPathComponent("\(safe).txt"), atomically: true, encoding: .utf8)
                grouped.append("# \(studio) (\(links.count))")
                grouped.append(contentsOf: links)
                grouped.append("")
                ed2kProgress = 0.6 + 0.35 * Double(idx + 1) / Double(max(studios.count, 1))
                ed2kStage = "按厂牌拆分写入… \(studio) \(idx + 1)/\(studios.count)"
            }
            try grouped.joined(separator: "\n").write(
                to: dir.appendingPathComponent("全部.txt"), atomically: true, encoding: .utf8)
            // Also keep single grouped file for simple sharing
            let single = FileManager.default.temporaryDirectory.appendingPathComponent("yuanku-ed2k.txt")
            try grouped.joined(separator: "\n").write(to: single, atomically: true, encoding: .utf8)
            ed2kExportURL = dir
            ed2kInfo = "已保存 \(items.count) 条 ed2k 链接 · \(studios.count) 个厂牌组"
            ed2kProgress = 1.0
            ed2kStage = "ed2k 备份完成（\(totalLines) 条 · \(studios.count) 个厂牌组），点「分享 ed2k 备份」保存"
            status = ed2kStage
            AppLog.write("backup", "ed2k backup lines=\(totalLines) studios=\(studios.count)")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            ed2kProgress = nil
        } catch {
            ed2kProgress = nil
            status = "备份 ed2k 失败：" + error.localizedDescription
        }
    }

    static func backupFileName(_ value: Any?) -> String? {
        guard let dict = value as? [String: Any] else { return nil }
        let latest = (dict["latest"] as? [String: Any]) ?? dict
        return latest["name"] as? String
    }

    private func ed2kStatus(updateStatus: Bool = true) async {
        let js = """
        const r = await fetch('/api/ed2k', {cache: 'no-store'});
        const d = await r.json().catch(() => null);
        if (!r.ok || !d || !d.ok) return JSON.stringify({_status: r.status, data: d});
        return JSON.stringify(Object.assign({_status: 200}, d));
        """
        guard let out = await run("视频保护器", js),
              let data = out.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let err = Self.apiErrorText(root) {
            if updateStatus { status = "视频保护器：" + err }
            return
        }
        let running = applyEd2kState(root)
        if updateStatus { status = ed2kInfo }
        // Scan running server-side but no poller (app reopened /
        // switched back): resume the real progress bar (v7.1).
        if running && !ed2kPolling && !ed2kBackupInFlight {
            Task { await pollEd2kProgress() }
        }
    }

    /// Apply one /api/ed2k payload to the card; returns scan running.
    @discardableResult
    private func applyEd2kState(_ root: [String: Any]) -> Bool {
        let items = (root["items"] as? [String: Any]) ?? [:]
        let scan = (root["scan"] as? [String: Any]) ?? [:]
        let running = (scan["running"] as? Bool) ?? false
        let done = (scan["done"] as? NSNumber)?.intValue ?? 0
        let total = (scan["total"] as? NSNumber)?.intValue ?? 0
        ed2kInfo = "已保存 \(items.count) 条 ed2k 链接" + (running ? " · 全部生成中 \(done)/\(total)" : "")
        if !ed2kBackupInFlight {
            if running {
                if total > 0 {
                    ed2kProgress = min(1.0, Double(done) / Double(total))
                    ed2kStage = "服务端生成 ed2k 中 \(done)/\(total) · 已保存 \(items.count) 条"
                }
            } else if ed2kProgress != nil && !ed2kPolling {
                // Finished while away: don't leave a stale bar.
                ed2kProgress = nil
            }
        }
        if !items.isEmpty {
            let lines = items.values.compactMap { ($0 as? [String: Any])?["link"] as? String }.sorted()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("yuanku-ed2k.txt")
            try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            if ed2kExportURL == nil { ed2kExportURL = url }
        }
        return running
    }

    private func ed2kScan() async {
        let js = """
        const p = await fetch('/api/ed2k/scan', {method:'POST', cache: 'no-store'});
        const d = await p.json().catch(() => null);
        return JSON.stringify({_status: p.status, data: d});
        """
        let out = await run("视频保护器全部生成", js)
        let root = (try? JSONSerialization.jsonObject(
            with: (out ?? "").data(using: .utf8) ?? Data())) as? [String: Any]
        if let err = Self.apiErrorText(root) {
            ed2kInfo = "全部生成未开始：" + err
            status = ed2kInfo
            return
        }
        ed2kInfo = "已开始在服务端后台全部生成（大文件逐个计算哈希）"
        status = ed2kInfo
        ed2kStage = "服务端生成 ed2k 中…"
        ed2kProgress = 0
        await pollEd2kProgress()
    }

    /// Real progress bar: poll server scan done/total every 2s
    /// (v6.7). Single poller only; force refresh resumes it when
    /// a scan is already running (v7.1).
    private func pollEd2kProgress() async {
        guard !ed2kPolling else { return }
        ed2kPolling = true
        defer { ed2kPolling = false }
        for _ in 0..<1800 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let poll = """
            const r = await fetch('/api/ed2k', {cache: 'no-store'});
            const d = await r.json().catch(() => null);
            if (!r.ok || !d || !d.ok) return JSON.stringify({_status: r.status, data: d});
            return JSON.stringify(Object.assign({_status: 200}, d));
            """
            guard let out = await run("视频保护器", poll),
                  let data = out.data(using: .utf8),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  Self.apiErrorText(root) == nil else {
                ed2kProgress = nil
                break
            }
            let running = applyEd2kState(root)
            if !running {
                let items = (root["items"] as? [String: Any]) ?? [:]
                ed2kProgress = 1.0
                ed2kStage = "ed2k 全部生成完成（\(items.count) 条）"
                status = ed2kStage
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                ed2kProgress = nil
                break
            }
        }
    }

    /// Download latest backup zip to this phone (cookies from the
    /// logged-in web view), then offer ShareLink to save it.
    private func downloadBackup() async {
        guard backupProgress == nil else { return }
        guard !backupName.isEmpty, let base = URL(string: serverURL),
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            status = "下载备份失败：还没有备份，先点「备份到本地」"; return
        }
        // Protocol 0.1 §2/§8.4: query values percent-encoded.
        comps.path = "/api/backup/download"
        comps.queryItems = [URLQueryItem(name: "name", value: backupName)]
        guard let url = comps.url else {
            status = "下载备份失败：服务器地址无效"; return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let cookies = await bridge.webView?.configuration.websiteDataStore.httpCookieStore.allCookies(),
           !cookies.isEmpty {
            req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        let ticker = startBackupTicker(stage: "下载备份中…")
        defer { ticker.cancel() }
        do {
            let (tmp, resp) = try await URLSession.shared.download(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                ticker.cancel(); backupProgress = nil
                status = "下载备份失败：" + (code == 401 ? "未登录或授权已过期"
                    : code == 403 ? "需要管理员权限"
                    : code == 503 ? "功能更新中，稍等一下再试"
                    : code == 404 ? "备份文件不存在，先重新备份"
                    : "服务器返回 \(code)")
                return
            }
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent(backupName)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            backupDownloadURL = dest
            let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
            status = "备份已下载到手机（\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))），点「分享备份」保存"
            AppLog.write("backup", "downloaded \(backupName) bytes=\(size)")
            ticker.cancel()
            backupStageBase = "下载完成"
            backupStage = "下载完成"
            await finishBackupProgress(ok: true)
        } catch {
            ticker.cancel(); backupProgress = nil
            status = "下载备份失败：" + error.localizedDescription
        }
    }

    static func formatBackup(_ value: Any?) -> String? {
        guard let dict = value as? [String: Any] else { return nil }
        let latest = (dict["latest"] as? [String: Any]) ?? dict
        let name = latest["name"] as? String
        let size = (latest["size"] as? NSNumber)?.int64Value
        var mtime = (latest["mtime"] as? NSNumber)?.doubleValue
        if let m = mtime, m > 10_000_000_000 { mtime = m / 1000 }
        guard name != nil || size != nil || mtime != nil else { return nil }
        var parts: [String] = []
        if let mtime, mtime > 0 {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "yyyy-MM-dd HH:mm"
            parts.append(f.string(from: Date(timeIntervalSince1970: mtime)))
        }
        if let size {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        var text = "最近备份：" + (parts.isEmpty ? "已备份" : parts.joined(separator: " · "))
        if let name, !name.isEmpty { text += "\n" + name }
        return text
    }

}

struct ServerSettingsView: View {
    var title: String = "服务器设置"
    @Binding var serverURL: String
    var onSave: () -> Void
    @Environment(\.dismiss) var dismiss
    @State private var draft: String = ""

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("源库服务器地址")) {
                    TextField("如 192.168.1.10:8765", text: $draft)
                        .keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
                }
                Section { Button("清除") { draft = "" } }
            }
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { serverURL = Self.normalize(draft); onSave(); dismiss() }
                }
            }
            .onAppear { draft = serverURL }
        }
    }

    static func normalize(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "" }
        if !t.lowercased().hasPrefix("http://") && !t.lowercased().hasPrefix("https://") { t = "http://" + t }
        if !t.hasSuffix("/") { t += "/" }
        return t
    }
}

struct IdentifiedURL: Identifiable { let url: URL; var id: String { url.absoluteString } }

struct PlaylistItem: Identifiable, Equatable {
    let url: URL
    var title: String
    /// "asia" / "west" from the web page (actor/studio classification
    /// first, folder fallback); drives default translation language.
    var region: String? = nil
    var studio: String? = nil
    var actors: [String] = []
    /// SMB playback: url is a yuanku-smb:// placeholder handled by
    /// SMBStreaming's resource loader (byte-range reads over SMB).
    var smbServerID: UUID? = nil
    var smbShare: String? = nil
    var smbPath: String? = nil
    var smbSize: Int64 = 0
    /// Web video rel path, key for server userdata videoRatings.
    var rel: String? = nil
    var id: String { url.absoluteString }
}

struct VideoPlayerView: View {
    let url: URL
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VideoPlayer(player: AVPlayer(url: url))
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                Button("关闭") { dismiss() }.font(.footnote).padding(.horizontal, 10).padding(.vertical, 6).background(.black.opacity(0.5)).foregroundColor(.white).cornerRadius(8).padding(.leading, 12).padding(.top, 64)
            }
    }
}

struct WebView: UIViewRepresentable {
    @Binding var playerURL: URL?
    @Binding var playlist: [PlaylistItem]
    @Binding var loadError: String?
    @Binding var webLoaded: Bool
    let serverURL: String
    let bridge: WebBridge
    /// "light" / "dark" effective appearance; applied to the page as
    /// data-theme on <html> so page colors follow the App setting.
    let webTheme: String
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        // In-app only: hide the web page's own 设置 button (#settingsBtn),
        // since web settings are integrated into the App 设置 tab.
        // The web page itself is unchanged for browser use.
        // 演员设置 (#actorSettingsBtn) stays visible.
        let hideSettingsJS = """
        (function(){
          window.__yuankuShell = true;
          window.__yuankuSetTheme = function(mode){
            if (mode === 'light' || mode === 'dark') {
              document.documentElement.setAttribute('data-theme', mode);
            } else {
              document.documentElement.removeAttribute('data-theme');
            }
          };
          window.__yuankuSetTheme('\(webTheme)');
          var css = '#settingsBtn{display:none !important;}';
          function inject(){
            if (document.getElementById('yuanku-shell-hide-settings')) return;
            var s = document.createElement('style');
            s.id = 'yuanku-shell-hide-settings';
            s.textContent = css;
            (document.head || document.documentElement).appendChild(s);
          }
          inject();
          document.addEventListener('DOMContentLoaded', inject);
          if (location.hash === '#settings') {
            history.replaceState(null, '', location.pathname + location.search);
          }
          window.addEventListener('hashchange', function(){
            inject();
            if (location.hash === '#settings') location.hash = '';
          });
          new MutationObserver(inject).observe(document.documentElement, {childList:true, subtree:true});
        })();
        """
        cfg.userContentController.addUserScript(
            WKUserScript(source: hideSettingsJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        // Pull-to-refresh (user 2026-12-21): pulling down at the
        // top of 资源库 reloads the page from the server.
        wv.scrollView.alwaysBounceVertical = true
        let refresh = UIRefreshControl()
        refresh.addTarget(context.coordinator, action: #selector(Coordinator.pullRefresh(_:)), for: .valueChanged)
        wv.scrollView.refreshControl = refresh
        context.coordinator.refreshControl = refresh
        applyTheme(to: wv)
        bridge.webView = wv
        if let url = URL(string: serverURL) { wv.load(URLRequest(url: url)) }
        return wv
    }
    func applyTheme(to wv: WKWebView) {
        // Match the page background so there is no white/black flash
        // behind the page while it loads or switches appearance.
        let bg: UIColor = webTheme == "dark"
            ? UIColor(red: 0.067, green: 0.075, blue: 0.094, alpha: 1)   // #111318
            : UIColor(red: 0.957, green: 0.961, blue: 0.969, alpha: 1)   // #f4f5f7
        wv.backgroundColor = bg
        wv.scrollView.backgroundColor = bg
        wv.evaluateJavaScript("window.__yuankuSetTheme && window.__yuankuSetTheme('\(webTheme)')", completionHandler: nil)
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        bridge.webView = uiView
        // Appearance changed in 设置 (or iOS scheme changed while
        // following the system): re-theme the loaded page immediately,
        // no reload needed.
        if context.coordinator.appliedTheme != webTheme {
            context.coordinator.appliedTheme = webTheme
            applyTheme(to: uiView)
        }
    }
    class Coordinator: NSObject, WKNavigationDelegate {
        var parent: WebView
        var appliedTheme: String
        weak var refreshControl: UIRefreshControl?
        @objc func pullRefresh(_ sender: UIRefreshControl) {
            guard let wv = parent.bridge.webView else { sender.endRefreshing(); return }
            AppLog.write("server", "pull refresh url=\(wv.url?.absoluteString ?? parent.serverURL)")
            if wv.url == nil, let url = URL(string: parent.serverURL) {
                wv.load(URLRequest(url: url))
            } else {
                wv.reloadFromOrigin()
            }
            // Safety: never leave the spinner hanging if the reload
            // neither finishes nor fails (e.g. server stalls).
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak sender] in
                sender?.endRefreshing()
            }
        }
        init(_ p: WebView) { parent = p; appliedTheme = p.webTheme }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url {
                let ext = url.pathExtension.lowercased()
                if ["mp4", "mov", "m4v", "m3u8", "mkv", "wmv", "avi", "flv", "ts", "webm", "mpg", "mpeg", "rmvb"].contains(ext) {
                    decisionHandler(.cancel)
                    // Playlist = video links currently shown, in DOM order,
                    // i.e. the page's current sort/filter order. Each item
                    // also carries region/studio/actors for default
                    // translation: current actor's locked classification
                    // first (Zen Goken is Asia despite the west folder),
                    // then the video's actors, studio classification,
                    // folder （亚洲/欧美）, page region tab, filename script.
                    let js = """
                    JSON.stringify((function(){
                      var valid=function(r){return r==='asia'||r==='west'?r:'';};
                      var actorByName={}, videoByRel={}, videoIdxByRel={}, studioByVideo={};
                      try{ (DATA.actors||[]).forEach(function(a){actorByName[a.name]=a;}); }catch(e){}
                      try{ (DATA.videos||[]).forEach(function(v,i){videoByRel[v.rel]=v; videoIdxByRel[v.rel]=i;}); }catch(e){}
                      try{ buildStudios().forEach(function(st){ (st.videos||[]).forEach(function(i){studioByVideo[i]=st;}); }); }catch(e){}
                      var hash=location.hash||'';
                      var pageActor=null, pageStudio=null, pageRegion='';
                      try{
                        if(hash.indexOf('#actor=')===0) pageActor=actorByName[decodeURIComponent(hash.slice(7))]||null;
                        if(hash.indexOf('#studio=')===0){ var sid=decodeURIComponent(hash.slice(8));
                          pageStudio=buildStudios().find(function(s){return s.id===sid;})||null; }
                        if(hash==='#unrated') pageRegion=valid(unratedRegion);
                        else if(hash==='#studios'||hash.indexOf('#studio=')===0) pageRegion=valid(studioRegion);
                        else if(!hash) pageRegion=valid(actorRegion);
                      }catch(e){}
                      function actorRegionOf(a){
                        if(!a) return '';
                        if(a.unknown) return valid(a.unknownRegion);
                        try{ return valid(regionOf(a)); }catch(e){ return ''; }
                      }
                      function regionFor(v){
                        var r=actorRegionOf(pageActor); if(r) return r;
                        var names=(v&&v.actors)||[];
                        var counts={asia:0,west:0};
                        names.forEach(function(n){ var ar=actorRegionOf(actorByName[n]); if(ar) counts[ar]++; });
                        if(counts.asia||counts.west) return counts.asia>=counts.west?'asia':'west';
                        if(pageStudio) return valid(pageStudio.region);
                        var st=v?studioByVideo[videoIdxByRel[v.rel]]:null;
                        if(st&&st.name) return valid(st.region);
                        try{ var eff=videoStudioOf(v); if(eff&&eff.override) return valid(eff.region); }catch(e){}
                        try{ r=valid(videoRegion(v)); if(r) return r; }catch(e){}
                        if(pageRegion) return pageRegion;
                        var fn=String((v&&v.name)||'');
                        if(/[\\u3040-\\u30ff\\u31f0-\\u31ff\\uac00-\\ud7af\\u4e00-\\u9fff]/.test(fn)) return 'asia';
                        return 'west';
                      }
                      var links=Array.from(document.querySelectorAll('a[data-video-rel]'))
                        .filter(function(a){ return a.getClientRects().length>0; });
                      if(!links.length) links=Array.from(document.querySelectorAll('a[href]'))
                        .filter(function(a){return /\\.(mp4|mov|m4v|m3u8)(\\?|$)/i.test(a.href);});
                      return links.map(function(a){
                        var rel=a.dataset?a.dataset.videoRel:'';
                        var v=rel?videoByRel[rel]:null;
                        var studio='';
                        try{ studio=v?(videoStudioOf(v).name||''):''; }catch(e){}
                        return {url:a.href, rel:rel||'',
                                title:((v&&v.name)||(a.textContent||'').trim()).slice(0,120),
                                region:v?regionFor(v):'',
                                studio:studio,
                                actors:(v&&v.actors)||[]};
                      });
                    })())
                    """
                    webView.evaluateJavaScript(js) { [weak self] result, _ in
                        var items: [PlaylistItem] = []
                        if let text = result as? String,
                           let data = text.data(using: .utf8),
                           let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                            var seen = Set<String>()
                            for dict in arr {
                                guard let u = dict["url"] as? String, let parsed = URL(string: u),
                                      !seen.contains(u) else { continue }
                                seen.insert(u)
                                let t = (dict["title"] as? String) ?? ""
                                let region = (dict["region"] as? String).flatMap { ["asia", "west"].contains($0) ? $0 : nil }
                                let studio = (dict["studio"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                                let actors = (dict["actors"] as? [String]) ?? []
                                let rel = (dict["rel"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                                items.append(PlaylistItem(url: parsed,
                                                          title: t.isEmpty ? parsed.lastPathComponent : t,
                                                          region: region, studio: studio, actors: actors,
                                                          rel: rel))
                            }
                        }
                        if !items.contains(where: { $0.url == url }) {
                            items = [PlaylistItem(url: url, title: url.lastPathComponent)]
                        }
                        DispatchQueue.main.async {
                            self?.parent.playlist = items
                            self?.parent.playerURL = url
                        }
                    }
                    return
                }
            }
            decisionHandler(.allow)
        }
        private var failureCount = 0
        private func logFailure(_ kind: String, _ webView: WKWebView, _ error: Error) {
            let ns = error as NSError
            // Cancelled navigations are not disconnects: tapping a
            // video cancels its navigation (we intercept it for the
            // native player) and WebKit reports NSURLErrorCancelled,
            // which used to surface as 服务器未连接 after exiting
            // the player.
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                AppLog.write("server", "navigation cancelled (ignored) kind=\(kind)")
                return
            }
            failureCount += 1
            let failing = (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
                ?? webView.url?.absoluteString ?? parent.serverURL
            AppLog.write("server", "connection failed kind=\(kind) attempt=\(failureCount) url=\(failing) serverURL=\(parent.serverURL) domain=\(ns.domain) code=\(ns.code) \(error.localizedDescription)")
            parent.loadError = error.localizedDescription
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            refreshControl?.endRefreshing()
            logFailure("provisional", webView, error)
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            refreshControl?.endRefreshing()
            logFailure("navigation", webView, error)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            refreshControl?.endRefreshing()
            if failureCount > 0 {
                AppLog.write("server", "connection recovered after \(failureCount) failure(s) url=\(webView.url?.absoluteString ?? parent.serverURL)")
                failureCount = 0
            }
            parent.loadError = nil
            parent.webLoaded = true
            // The document-start script carries the theme from when the
            // web view was created; re-apply the current one after each
            // navigation (e.g. login redirect) in case it changed since.
            appliedTheme = parent.webTheme
            parent.applyTheme(to: webView)
        }
    }
}


struct LicensesView: View {
    @Environment(\.dismiss) var dismiss
    private let items: [(String, String, String)] = [
        ("VLCKit 4.0.0-b1 / libVLC", "LGPL-2.1 or later", "VideoLAN 官方播放库（官方 SPM 包），VLC 引擎以独立动态框架形式随 App 提供，未修改。源码：code.videolan.org/videolan/VLCKit"),
        ("FFmpeg", "LGPL-2.1 or later", "VLCKit 内含 FFmpeg 解码库（libavcodec/libavformat 等），以动态库形式提供，未修改。源码：ffmpeg.org"),
        ("AMSMB2 / libsmb2", "LGPL-2.1", "SMB2/3 客户端，动态框架形式提供。源码：github.com/amosavian/AMSMB2、github.com/sahlberg/libsmb2"),
        ("SwiftWhisper / whisper.cpp / Whisper 模型", "MIT", "预生成字幕的语音识别。源码：github.com/exPHAT/SwiftWhisper、github.com/ggerganov/whisper.cpp"),
        ("Apple Speech / Translation", "Apple 系统框架", "实时 AI 字幕的识别与翻译由 iOS 系统端侧模型完成，模型由系统管理，不随 App 分发。"),
    ]
    var body: some View {
        NavigationView {
            List(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.0).font(.headline)
                    Text(item.1).font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                    Text(item.2).font(.footnote).foregroundColor(.secondary)
                }.padding(.vertical, 4)
            }
            .navigationTitle("开源许可")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}
