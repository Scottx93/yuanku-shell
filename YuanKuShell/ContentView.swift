import SwiftUI
import WebKit
#if canImport(Translation)
import Translation
#endif
import AVFoundation
import UniformTypeIdentifiers
import UIKit

/// App-wide page colours (build 57, Scott 2026-12-24
/// 「夜间背景色和资源库夜间底色一致」+「浅色也做颜色
/// 一致」): every native page sits on the 资源库 web
/// page's own --bg -- #101014 dark / #f4f5f7 light --
/// instead of each surface's system shade (grouped
/// black, sheet grey, material tint all differed).
/// Cards keep a discernible step using the web --card
/// (#1d1d24 / #ffffff) and --card2 (#23232c / #eceef2),
/// so hierarchy survives the unification. Single source:
/// change a colour here, never per page. The web page
/// itself is untouched (its CSS already carries these).
enum AppTheme {
    /// Accent (build 68 Scott 2026-12-25 Apple Watch
    /// screenshot「夜间按苹果这个黄色」): dark is Apple
    /// system orange-yellow #FF9F0A (the 编辑 tint),
    /// synced with library index.html dark --accent /
    /// --accent-text. Light (Scott 2026-12-25「浅色用现在
    /// 这版夜间的黄色」): #f5b301, the previous night yellow,
    /// synced with library light --accent / --accent-text.
    static let accent = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 255/255, green: 159/255,
                      blue: 10/255, alpha: 1)  // #FF9F0A
            : UIColor(red: 245/255, green: 179/255,
                      blue: 1/255, alpha: 1)   // #f5b301
    })
    static func pageBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 16/255, green: 16/255, blue: 20/255)  // #101014
            : Color(red: 0.957, green: 0.961, blue: 0.969)  // #f4f5f7
    }
    static func cardBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 29/255, green: 29/255, blue: 36/255)  // #1d1d24
            : Color.white                                   // #ffffff
    }
    static func cardSecondaryBackground(
        _ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 35/255, green: 35/255, blue: 44/255)  // #23232c
            : Color(red: 0.925, green: 0.933, blue: 0.949)  // #eceef2
    }
    /// Preview-page night palette (build 62 Scott
    /// 2026-12-24 「这个页面的配色做全局夜间配色」),
    /// reconciled with 资源库 dark CSS and unified:
    /// page #101014 / card #1d1d24 / card2 #23232c /
    /// line #2b2b35 / text #f5f5f7 / muted #9c9ca8 /
    /// faint #8e8e9a / selection #3a3a46 / accent
    /// #FF9F0A (build 68). Light values are the existing library
    /// light palette, unchanged.
    static func primaryText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 245/255, green: 245/255,
                    blue: 247/255)  // #f5f5f7
            : Color(red: 23/255, green: 26/255,
                    blue: 32/255)   // #171a20
    }
    static func mutedText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 156/255, green: 156/255,
                    blue: 168/255)  // #9c9ca8
            : Color(red: 95/255, green: 104/255,
                    blue: 120/255)  // #5f6878
    }
    static func faintText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 142/255, green: 142/255,
                    blue: 154/255)  // #8e8e9a
            : Color(red: 95/255, green: 104/255,
                    blue: 120/255)  // #5f6878
    }
    static func line(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 43/255, green: 43/255,
                    blue: 53/255)   // #2b2b35
            : Color(red: 217/255, green: 221/255,
                    blue: 229/255)  // #d9dde5
    }
    static func selection(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 58/255, green: 58/255,
                    blue: 70/255)   // #3a3a46
            : Color(white: 0.30)
    }
    /// Build 68 (Scott 2026-12-25 「这个按钮选中色是反了？」):
    /// one selected style everywhere in Settings -- deep-grey
    /// pill (selection above) with accent label/icon:
    /// dark Apple #FF9F0A, light 资源库黄 #f5b301 (build 68
    /// Scott「夜间按苹果这个黄色」, light unchanged).
    /// Before, 外观 capsule selected was tertiarySystemFill
    /// (grey on light) while 界面方向 segmented selected was
    /// white on a grey track, so the two read inverted.
    /// Light #f5b301 matches the light accent (build 68).
    static let selectionForeground = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 255/255, green: 159/255,
                      blue: 10/255, alpha: 1)  // #FF9F0A
            : UIColor(red: 245/255, green: 179/255,
                      blue: 1/255, alpha: 1)   // #f5b301
    })
    static func uiPageBackground(_ scheme: ColorScheme) -> UIColor {
        scheme == .dark
            ? UIColor(red: 16/255, green: 16/255,
                      blue: 20/255, alpha: 1)  // #101014
            : UIColor(red: 0.957, green: 0.961, blue: 0.969,
                      alpha: 1)
    }
}

/// Page background = 资源库 --bg in both appearances.
/// Apply to each page's root List / Form / ScrollView /
/// Group (inside its NavigationStack, and on pushed
/// destinations too): hides the scroll view's own system
/// background, fills behind it (incl. safe areas), and
/// paints the navigation bar + sheet presentation the
/// same colour so no band of a different shade shows at
/// the top or around a sheet. The floating tab bar is
/// deliberately left to the system glass (build 57 tab
/// design); row/card fills stay a step above the page.
private struct YuankuPageBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        let page = AppTheme.pageBackground(colorScheme)
        content
            .scrollContentBackground(.hidden)
            .background(page.ignoresSafeArea())
            .toolbarBackground(page, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .presentationBackground(page)
            .presentationCornerRadius(28)
            .tint(AppTheme.accent)
    }
}

/// Card fill = web --card, one step above the page.
private struct YuankuCardBackground<S: Shape>: ViewModifier {
    var shape: S
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content.background(
            AppTheme.cardBackground(colorScheme), in: shape)
    }
}

/// Bottom action bar on the page colour (was system
/// .bar material, a different shade from --bg), with
/// the hairline .bar used to draw.
private struct YuankuBarBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content
            .background(AppTheme.pageBackground(colorScheme))
            .overlay(alignment: .top) {
                Rectangle().fill(AppTheme.line(colorScheme))
                    .frame(height: 0.5)
            }
    }
}

extension View {
    func yuankuPageBackground() -> some View {
        modifier(YuankuPageBackground())
    }
    func yuankuCardBackground<S: Shape>(in shape: S) -> some View {
        modifier(YuankuCardBackground(shape: shape))
    }
    func yuankuBarBackground() -> some View {
        modifier(YuankuBarBackground())
    }
}

/// HIG minimum tap target (44pt) for icon / small text buttons.
private extension View {
    func higIconTapTarget() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
    func higTextTapTarget() -> some View {
        frame(minHeight: 44).contentShape(Rectangle())
    }
    /// Build 64 (Scott 2026-12-24 排版): compact unified
    /// settings rhythm -- 44pt rows with 3pt list insets.
    /// Before, 52pt rows plus default list insets plus
    /// 6pt vertical padding plus a 42pt indent left over
    /// from the old grouped layout made every subpage
    /// row tall, loose and pushed far from the card edge.
    func settingsRow() -> some View {
        frame(minHeight: 44).contentShape(Rectangle())
            .listRowInsets(EdgeInsets(top: 3, leading: 20,
                                      bottom: 3, trailing: 20))
    }
    func settingsExpandedRow() -> some View {
        settingsRow()
    }
}

/// Build 43 settings glyphs: plain monochrome SF Symbols, no
/// black tile/background (build 42's 38x38 black squares are
/// gone). `.primary` is pure white on the dark grouped rows
/// and pure black on light ones, so the glyph stays visible
/// in both appearances; one style for 字幕 / 播放 / 源库 /
/// 外观 / App 日志.
private struct SettingsGlyph: View {
    var systemName: String
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 20, weight: .regular))
            .foregroundStyle(.primary)
            .frame(width: 30, height: 30)
            .accessibilityHidden(true)
    }
}

/// Build 45: 源库 C 象形 logo （圆角框藏 Y) restored for the
/// 资源库 tab and the 设置「源库」row (build 43's plain-SF pass
/// had swapped it for generic archivebox). Template image, so
/// `.primary` tints it pure white on dark / pure black on
/// light, same monochrome style as SettingsGlyph.
private struct YuankuLogoGlyph: View {
    var body: some View {
        Image("YuankuLogo")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: 22, height: 22)
            .frame(width: 30, height: 30)
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
    }
}

/// Build 57: one chevron for every settings disclosure /
/// navigation row -- same size, weight, colour and trailing
/// frame, rotating only for in-place folds.
private struct SettingsChevron: View {
    var expanded: Bool? = nil
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 18, alignment: .trailing)
            .rotationEffect(.degrees(expanded == true ? 90 : 0))
            .accessibilityHidden(true)
    }
}

/// Build 57 refined segmented control (外观 / 界面方向 / 角色):
/// official proportions instead of the stock segmented
/// picker's oversized label -- 3pt track inset, 10pt inner
/// radius inside a 13pt track, subheadline labels, medium
/// secondary unselected. 44pt tall overall. Build 68:
/// selected = deep-grey pill + 资源库黄 label, same as the
/// 外观 capsule (was white pill on grey track, inverted
/// against the capsule's grey selected fill).
private struct SettingsSegmentedControl: View {
    var options: [(value: String, label: String)]
    @Binding var selection: String
    var accessibilityLabel: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let selected = selection == option.value
                Button {
                    withAnimation(reduceMotion ? nil
                                  : .easeInOut(duration: 0.18)) {
                        selection = option.value
                    }
                } label: {
                    Text(option.label)
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected
                                         ? AppTheme.selectionForeground
                                         : .secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 10,
                                                 style: .continuous)
                                    .fill(AppTheme.selection(colorScheme))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.label)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color(.tertiarySystemFill),
                    in: RoundedRectangle(cornerRadius: 13,
                                         style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Build 57 refined seek-duration row: label left, value in
/// a quiet filled capsule (subheadline semibold + small
/// up/down chevron) instead of the stock menu picker's
/// oversized blue value. The menu itself stays native with
/// checkmarks.
private struct SeekDurationRow: View {
    var title: String
    @Binding var selection: Int
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.body).foregroundStyle(.primary)
            Spacer()
            Menu {
                Picker(title, selection: $selection) {
                    ForEach([3, 5, 10, 15, 20, 30, 45, 60], id: \.self) { sec in
                        Text("\(sec) 秒").tag(sec)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text("\(selection) 秒")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(AppTheme.cardSecondaryBackground(colorScheme),
                            in: RoundedRectangle(cornerRadius: 10,
                                                 style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue("\(selection) 秒")
        }
    }
}

enum ShellTab: Hashable {
    case library
    /// Build 49: SMB + 本机文件夹 tabs merged into one
    /// 文件 tab (unified source list inside).
    case files
    case tasks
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
    /// Build 42: the 资源库 WKWebView is kept alive across tab
    /// switches / representable remakes so returning to 资源库
    /// never reloads or flashes white. The bridge (a root
    /// StateObject, app-lifetime) owns the cached view and its
    /// coordinator; an explicit reload (new reloadToken) or a
    /// serverURL change still loads fresh in makeUIView.
    var cachedWebView: WKWebView?
    var cachedCoordinator: WebView.Coordinator?
    var cachedServerURL: String?
    var cachedReloadToken: UUID?

    func eval(_ js: String, arguments: [String: Any] = [:]) async throws -> String {
        guard let webView else { throw NSError(domain: "源库", code: 1, userInfo: [NSLocalizedDescriptionKey: "网页尚未加载，请先打开资源库并登录"]) }
        let result = try await webView.callAsyncJavaScript(js, arguments: arguments, in: nil, contentWorld: .page)
        return (result as? String) ?? "\(result ?? "")"
    }

    /// Re-check the 资源库 list's 「字幕」 badges against the
    /// on-device pregenerated tracks (build 31). The page only
    /// ever learns which of its own rels have a local track;
    /// nothing is sent to the server, and the web page in a
    /// browser is unchanged.
    func refreshSubtitleBadges() {
        webView?.evaluateJavaScript(
            "window.__yuankuRefreshSubtitleBadges && window.__yuankuRefreshSubtitleBadges()",
            completionHandler: nil)
    }
}

struct ContentView: View {
    @AppStorage("serverURL") private var serverURL: String = ""  // first run: user enters own server (no personal default)
    @AppStorage("appearanceMode") private var appearanceMode: String = "system"
    @AppStorage("showLibraryTab") private var showLibraryTab: Bool = true
    @AppStorage("showFilesTab") private var showFilesTab: Bool = true
    @AppStorage("showTasksTab") private var showTasksTab: Bool = true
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
    @ObservedObject private var pregenManager = PregenManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var smbStore = SMBStore.shared
    @StateObject private var folderStore = LocalFolderStore.shared
    @State private var playerURL: URL?
    @State private var playlist: [PlaylistItem] = []
    @State private var reloadToken = UUID()
    @State private var selectedTab: ShellTab = .library
    @State private var loadError: String?
    @State private var webLoaded = false
    @State private var serverNotConnected = false
    // Build 50 connection UX: retry backoff + LAN hint.
    @State private var retryCount = 0
    @State private var retryWaiting = false
    private var serverIsPrivateLAN: Bool {
        guard let host = URL(string: serverURL)?.host else { return false }
        return host.hasPrefix("10.") || host.hasPrefix("192.168.")
            || host.hasPrefix("172.16.") || host.hasPrefix("172.17.")
            || host.hasPrefix("172.18.") || host.hasPrefix("172.19.")
            || host.hasPrefix("172.2") || host.hasPrefix("172.30.")
            || host.hasPrefix("172.31.") || host.hasSuffix(".local")
    }
    @State private var showAddStorage = false
    /// Page background (#f4f5f7 light / #101014 dark, matching web --bg)
    /// fills the whole screen incl. status-bar area: no colour split.
    private var pageBg: Color {
        AppTheme.pageBackground(webTheme == "dark" ? .dark : .light)
    }

    /// Build 57 button refinement: tab icons are one family
    /// (template 源库 logo + filled SF symbols 文件/任务/设置,
    /// plain + for the prominent action), one system label
    /// size/weight and the system selected tint; the +
    /// circle's size and shadow are the system's prominent
    /// tab treatment, deliberately not custom-drawn, so it
    /// stays the official glass instead of a lookalike.
    /// Official tab bar, built with the iOS 27 SDK (Xcode 27 on
    /// the xcode-27 runner). On iOS 27 the + entry uses
    /// TabRole.prominent (separate glass circle beside the tab
    /// pill); on older systems it is an ordinary bottom tab.
    /// Tapping it is intercepted below to present AddStorageView
    /// and restore the previous tab, so it behaves as an action,
    /// not a page. No custom bar, so nothing overlaps the
    /// system tab bar.
    private var addTabRole: TabRole? {
        if #available(iOS 27.0, *) { return .prominent }
        return nil
    }
    @State private var lastTab: ShellTab = .library

    var body: some View {
        TabView(selection: $selectedTab) {
            if showLibraryTab {
            Tab("资源库", image: "YuankuLogo", value: ShellTab.library) {
            ZStack(alignment: .bottom) {
                pageBg.ignoresSafeArea()
                if serverURL.isEmpty {
                    ContentUnavailableView {
                        Label("尚未添加媒体来源", systemImage: "externaldrive.fill")
                    } description: {
                        Text("添加源库媒体服务器、SMB 或本机档案后，这里会显示你的视频。")
                    } actions: {
                        Button("新增储存位置") { showAddStorage = true }
                            .buttonStyle(.borderedProminent)
                            .higTextTapTarget()
                    }
                } else {
                WebView(playerURL: $playerURL, playlist: $playlist, loadError: $loadError, webLoaded: $webLoaded, serverURL: serverURL, bridge: bridge, webTheme: webTheme, reloadToken: reloadToken)
                    .id(reloadToken)
                    // Build 77 (Scott 开屏被工具栏遮挡): keep the
                    // web view below the top safe area so the web
                    // header is never under the status bar/toolbar;
                    // pageBg behind still fills the top (no split).
                    // env(safe-area-inset-top) inside WKWebView was
                    // not reliably clearing it on first screen.
                    .ignoresSafeArea(.container,
                                     edges: [.bottom, .leading, .trailing])
                    .task(id: reloadToken) {
                        // Only a fresh reload waits for connection.
                        // This task also re-runs when the player
                        // fullScreenCover is dismissed; resetting
                        // webLoaded there made the 6s timer fire
                        // and falsely show 服务器未连接 on exit.
                        guard !webLoaded else { return }
                        serverNotConnected = false
                        // Build 50: a cancelled sleep returns
                        // instantly; without this check every
                        // retry/reload logged a false
                        // "connection timeout 6s" 20ms later
                        // (log 2026-12-24, 24x).
                        do {
                            try await Task.sleep(nanoseconds: 6_000_000_000)
                        } catch { return }
                        guard !Task.isCancelled else { return }
                        if !webLoaded && loadError == nil {
                            serverNotConnected = true
                            AppLog.write("server", "connection timeout 6s url=\(serverURL) loadError=\(loadError ?? "none")")
                        }
                    }
                }
                if !serverURL.isEmpty && (serverNotConnected || loadError != nil) {
                    VStack(spacing: 14) {
                        Image(systemName: "wifi.slash").font(.largeTitle)
                            .accessibilityHidden(true)
                        Text("服务器未连接").font(.headline)
                        Text(serverIsPrivateLAN
                             ? "家里网络不可达：请确认已连家里 Wi-Fi，或在外面先开启 VPN 回家，再重试。"
                             : "请确认电脑已开机、源库服务正在运行，且手机与电脑在同一 Wi-Fi。")
                            .font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                        if let loadError {
                            Text(loadError).font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                        }
                        Text(serverURL).font(.footnote).foregroundColor(.secondary)
                        HStack(spacing: 24) {
                            Button("去设置") { selectedTab = .settings }
                                .higTextTapTarget()
                            Button(retryWaiting ? "重试中…" : "重试") {
                                // Build 50 backoff: 0/2/4/8s cap
                                // instead of hammering an
                                // unreachable LAN address.
                                let delay = [0.0, 2, 4, 8][min(retryCount, 3)]
                                retryCount += 1
                                AppLog.write("server", "retry tapped url=\(serverURL) lastError=\(loadError ?? "none") attempt=\(retryCount) backoffSec=\(delay) privateLAN=\(serverIsPrivateLAN)")
                                loadError = nil
                                webLoaded = false
                                serverNotConnected = false
                                retryWaiting = true
                                Task { @MainActor in
                                    if delay > 0 {
                                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                                    }
                                    retryWaiting = false
                                    reloadToken = UUID()
                                }
                            }
                            .disabled(retryWaiting)
                            .font(.body.weight(.semibold))
                            .higTextTapTarget()
                        }
                    }
                    .padding(22)
                    .yuankuCardBackground(in: RoundedRectangle(cornerRadius: 20))
                    .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
                    .padding(.horizontal, 32)
                    .padding(.bottom, 110)
                }
            }
            }
            }
            // Build 49 (Scott): bottom SMB renamed 文件;
            // added SMB / 本机文件夹 / 本机文档 / 下载 /
            // 相册 all live inside it, no per-source tabs.
            if showFilesTab {
            Tab("文件", systemImage: "folder.fill", value: ShellTab.files) {
                FilesTabView { url, list in playlist = list; playerURL = url }
            }
            }
            if showTasksTab {
            Tab("任务", systemImage: "captions.bubble.fill", value: ShellTab.tasks) {
                GenerationTasksView()
            }
            .badge(pregenManager.taskBadgeText.map { Text($0) })
            .accessibilityLabel(Text(pregenManager.taskBadgeText.map { "任务，任务进度 \($0)" } ?? "任务"))
            }
            Tab("设置", systemImage: "gearshape.fill", value: ShellTab.settings) {
            SettingsTabView(serverURL: $serverURL, bridge: bridge) {
                AppLog.write("server", "reload from settings url=\(serverURL)")
                loadError = nil
                webLoaded = false
                serverNotConnected = false
                reloadToken = UUID()
                if showLibraryTab { selectedTab = .library }
            }
            }
            Tab("新增", systemImage: "plus", value: ShellTab.add, role: addTabRole) {
                Color.clear
            }
            .accessibilityLabel(Text("新增储存位置"))
        }
        // Build 78 (Scott 「底栏半透明压内容」): opaque tab
        // bar on the page colour so scrolling content no
        // longer shows through it; pages keep bottom
        // scroll margins so last rows clear the bar.
        .toolbarBackground(pageBg, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .onChange(of: showLibraryTab) { _, on in
            if !on && selectedTab == .library { selectedTab = .settings }
        }
        .onAppear { if !showLibraryTab && selectedTab == .library { selectedTab = .settings } }
        .onChange(of: showFilesTab) { _, on in
            if !on && selectedTab == .files { selectedTab = showLibraryTab ? .library : .settings }
        }
        .onChange(of: showTasksTab) { _, on in
            if !on && selectedTab == .tasks { selectedTab = showLibraryTab ? .library : .settings }
        }
        .onChange(of: selectedTab) { tab in
            if tab == .add {
                showAddStorage = true
                selectedTab = lastTab
            } else {
                lastTab = tab
                // Back on 资源库 (e.g. after deleting a local
                // track in 设置): refresh 字幕 badges.
                if tab == .library { bridge.refreshSubtitleBadges() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .yuankuLocalSubtitlesChanged)) { _ in
            // Generation finished / local track deleted:
            // refresh list badges without a page reload.
            bridge.refreshSubtitleBadges()
        }
        .onChange(of: playerURL) { url in
            // Leaving the player: a track may have been
            // generated or deleted inside it.
            if url == nil { bridge.refreshSubtitleBadges() }
        }
        .fullScreenCover(item: Binding(get: { playerURL.map { IdentifiedURL(url: $0) } }, set: { playerURL = $0?.url })) { item in
            LivePlayerView(url: item.url, playlist: playlist, bridge: bridge)
                .onAppear { AlbumWorkGate.setPaused(true) }
                .onDisappear { AlbumWorkGate.setPaused(false) }
        }
        .sheet(isPresented: $showAddStorage) {
            AddStorageView { url, list in playlist = list; playerURL = url }
        }
        // Build 51 first-generation model choice (root host:
        // batch / redo / retained from the task page).
        .sheet(isPresented: Binding(
            get: { pregenManager.modelChoiceHost == .root },
            set: { if !$0 { pregenManager.cancelModelChoice() } })) {
            WhisperModelChoiceView(
                initial: pregenManager.modelChoiceInitial,
                onChoose: { pregenManager.confirmModelChoice($0) },
                onCancel: { pregenManager.cancelModelChoice() })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .preferredColorScheme(preferredScheme)
        .onChange(of: scenePhase) { _, phase in
            // Build 40: an active task keeps the generation
            // PiP up by default (keep-alive); backgrounding
            // retries even after an in-app manual close, and
            // becoming active reconciles launch-restored jobs.
            // Auto float never steals a manual video PiP.
            if phase == .inactive {
                // Last foreground chance to float keep-alive
                // PiP; starting it after backgrounding is
                // refused by AVKit (-1001).
                pregenManager.appWillResignActive()
            } else if phase == .background {
                pregenManager.appDidBackground()
            } else if phase == .active {
                // Launch-restored batch / returning to the app:
                // ensure keep-alive PiP matches task activity;
                // also re-arms the realtime-subtitle pause gate.
                pregenManager.appDidBecomeActive()
            }
        }
        #if canImport(Translation)
        // Separate session for background cue translation; the
        // playing video's realtime session is untouched.
        .translationTask(pregenManager.translationConfig) { session in
            await PregenManager.shared.translatePending(session)
        }
        #endif
    }
}


/// Merged 本机 tab shown when more than one local folder is
/// added, so folders cannot overflow the tab bar. One folder
/// keeps its own tab (existing behaviour).
struct LocalFoldersMergedView: View {
    var folders: [LocalFolder]
    var onPlay: (URL, [PlaylistItem]) -> Void

    var body: some View {
        NavigationStack {
            List(folders) { folder in
                NavigationLink {
                    LocalFolderListView(dir: folder.url, title: folder.name, onPlay: onPlay)
                } label: {
                    Label(folder.name, systemImage: "folder.fill").lineLimit(2)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("文件夹，\(folder.name)")
                .accessibilityHint("打开这个文件夹")
            }
            .navigationTitle("本机")
            .yuankuPageBackground()
        }
    }
}

/// Generation tasks page (build 40, user approved mockup):
/// the task list lives in its own bottom-nav tab with a
/// progress badge (e.g. 4/13); the floating progress
/// capsule/card is gone, so browsing is never covered.
/// PiP entry stays here; Settings no longer shows tasks.
/// Build 48: every button inside this List is
/// .borderless -- with the default style a List row
/// holding several buttons fires neighbouring actions
/// too (tapping 重新生成 also popped 取消任务).
struct GenerationTasksView: View {
    @ObservedObject private var pregenManager = PregenManager.shared
    @ObservedObject private var downloadManager = DownloadManager.shared
    @State private var confirmClearCompletedTasks = false
    @State private var confirmClearFailedTasks = false
    @State private var confirmCancelGeneration = false
    @State private var confirmDismissRetained = false
    @State private var queuedIndexToCancel: Int? = nil
    @State private var queuedTitleToCancel: String = ""

    private var failedTaskCount: Int {
        pregenManager.recentTasks.filter { $0.status == "失败" }.count
    }

    /// Build 42: duplicate failed records (same title + status)
    /// collapse into one row with a count; other statuses pass
    /// through unchanged, newest first.
    private var dedupedRecords: [(record: PregenManager.TaskRecord, count: Int)] {
        var result: [(record: PregenManager.TaskRecord, count: Int)] = []
        var failedIndexByKey: [String: Int] = [:]
        for rec in pregenManager.recentTasks {
            guard rec.status == "失败" else {
                result.append((record: rec, count: 1))
                continue
            }
            let key = rec.title + "\u{1}" + rec.status
            if let idx = failedIndexByKey[key] {
                result[idx].count += 1
            } else {
                failedIndexByKey[key] = result.count
                result.append((record: rec, count: 1))
            }
        }
        return result
    }

    /// Swipe-delete one (deduped) failed row: removes every
    /// record folded into that row so it does not reappear with
    /// a smaller count. Assumed PregenManager API (build 42,
    /// implemented in LiveTranslate.swift by the other lane):
    /// deleteRecord(id:) / clearFailedRecords().
    private func deleteFailedRecord(_ rec: PregenManager.TaskRecord) {
        let ids = pregenManager.recentTasks
            .filter { $0.status == "失败" && $0.title == rec.title }
            .map(\.id)
        for id in ids { pregenManager.deleteRecord(id: id) }
    }

    private var isCompletelyEmpty: Bool {
        pregenManager.recentTasks.isEmpty
            && !pregenManager.generating
            && !pregenManager.batchActive
            && pregenManager.batchQueue.isEmpty
            && !pregenManager.retainedFailed
            && downloadManager.records.isEmpty
            && downloadManager.notice.isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
            if isCompletelyEmpty {
                ContentUnavailableView {
                    Label("暂无任务", systemImage: "captions.bubble.fill")
                } description: {
                    Text("字幕生成和视频下载任务都显示在这里。在视频列表点「批量生成字幕」多选，或点「下载」下载到本机。")
                }
            } else {
            List {
                DownloadTasksSection()
                if pregenManager.generating {
                    Section("正在生成") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: "captions.bubble.fill")
                                    .foregroundColor(AppTheme.accent)
                                Text(pregenManager.batchActive
                                     ? pregenManager.batchLabel : "生成字幕中")
                                    .font(.subheadline.weight(.semibold))
                                Text("\(Int(pregenManager.progress * 100))%")
                                    .font(.footnote).foregroundColor(.secondary)
                                    .monospacedDigit()
                                Spacer()
                                Button { pregenManager.enterPiP() } label: {
                                    Image(systemName: "pip.enter")
                                        .higIconTapTarget()
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("任务小窗")
                            }
                            Text(pregenManager.title)
                                .font(.subheadline).lineLimit(2)
                            ProgressView(value: pregenManager.progress)
                            if pregenManager.pausedForLive {
                                // Build 40: realtime subtitles
                                // hold the Neural Engine /
                                // translation service, so
                                // generation waits at the next
                                // chunk boundary; progress and
                                // the keep-alive PiP stay.
                                Label {
                                    Text("已暂停：实时字幕使用中，关闭实时字幕后自动恢复")
                                        .foregroundColor(.primary)
                                } icon: {
                                    Image(systemName: "pause.circle.fill")
                                        .foregroundColor(.orange)
                                }
                                .font(.footnote)
                            }
                            if !pregenManager.pipNotice.isEmpty {
                                Text(pregenManager.pipNotice)
                                    .font(.footnote).foregroundColor(.primary)
                            }
                            HStack {
                                Text(pregenManager.phase.isEmpty
                                     ? "生成中…" : pregenManager.phase)
                                    .font(.footnote).foregroundColor(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Button(pregenManager.batchActive
                                       ? "取消整批" : "取消", role: .destructive) {
                                    confirmCancelGeneration = true
                                }
                                .font(.footnote.weight(.semibold))
                                .higTextTapTarget()
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                if pregenManager.retainedFailed {
                    Section("未完成") {
                        VStack(alignment: .leading, spacing: 6) {
                            Label {
                                Text("字幕生成未完成（任务已保留）")
                                    .foregroundColor(.primary)
                            } icon: {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.orange)
                            }
                            .font(.subheadline.weight(.semibold))
                            Text(pregenManager.title)
                                .font(.subheadline).lineLimit(2)
                            if !pregenManager.errorText.isEmpty {
                                Text(pregenManager.errorText)
                                    .font(.footnote).foregroundColor(.secondary)
                                    .lineLimit(3)
                            }
                            HStack(spacing: 16) {
                                Button("继续生成") {
                                    pregenManager.continueRetained()
                                }
                                .font(.footnote.weight(.semibold))
                                .higTextTapTarget()
                                .buttonStyle(.borderless)
                                Button("重新生成") {
                                    pregenManager.regenerateRetained()
                                }
                                .font(.footnote.weight(.semibold))
                                .higTextTapTarget()
                                .buttonStyle(.borderless)
                                Spacer()
                                Button("取消任务", role: .destructive) {
                                    confirmDismissRetained = true
                                }
                                .font(.footnote)
                                .higTextTapTarget()
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                if !pregenManager.batchQueue.isEmpty {
                    Section("排队中") {
                        ForEach(Array(pregenManager.batchQueue.enumerated()),
                                id: \.offset) { idx, item in
                            HStack(spacing: 10) {
                                Image(systemName: "clock")
                                    .foregroundColor(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).font(.subheadline).lineLimit(2)
                                    Text("排队中 · 第 \(idx + 1) 个")
                                        .font(.footnote).foregroundColor(.secondary)
                                }
                                Spacer()
                                Button("取消", role: .destructive) {
                                    queuedIndexToCancel = idx
                                    queuedTitleToCancel = item.title
                                }
                                .font(.footnote.weight(.semibold))
                                .higTextTapTarget()
                                .buttonStyle(.borderless)
                                .accessibilityLabel("取消排队任务，\(item.title)")
                            }
                        }
                    }
                }
                Section {
                    ForEach(dedupedRecords, id: \.record.id) { entry in
                        let rec = entry.record
                        HStack(spacing: 10) {
                            Image(systemName: rec.status == "已完成"
                                  ? "checkmark.circle.fill"
                                  : "exclamationmark.circle.fill")
                                .foregroundColor(rec.status == "已完成"
                                                 ? .green : .orange)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.title).font(.subheadline).lineLimit(2)
                                Text("\(rec.status) · \(rec.model)"
                                     + (entry.count > 1 ? " · \(entry.count) 次" : ""))
                                    .font(.footnote).foregroundColor(.secondary)
                            }
                            Spacer()
                            if rec.status == "失败" {
                                Button("重做") { pregenManager.redoFailed(rec) }
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(AppTheme.accent)
                                    .higTextTapTarget()
                                .buttonStyle(.borderless)
                                    .accessibilityLabel("重做，\(rec.title)")
                            }
                            if rec.status == "已完成", let vid = rec.videoID,
                               let srt = PregenSubtitleCache.exportSRT(
                                   videoID: vid, title: rec.title) {
                                ShareLink(item: srt) {
                                    Image(systemName: "square.and.arrow.up")
                                        .higIconTapTarget()
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("分享字幕 SRT，\(rec.title)")
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if rec.status == "失败" {
                                Button("删除", role: .destructive) {
                                    deleteFailedRecord(rec)
                                }
                                .accessibilityLabel("删除失败记录，\(rec.title)")
                            }
                        }
                        .contextMenu {
                            if rec.status == "失败" {
                                Button("删除失败记录", role: .destructive) {
                                    deleteFailedRecord(rec)
                                }
                            }
                        }
                    }
                    if !pregenManager.taskListMessage.isEmpty {
                        Text(pregenManager.taskListMessage)
                            .font(.footnote).foregroundColor(.primary)
                    }
                } header: {
                    HStack {
                        Text("生成记录")
                        Spacer()
                        // Build 42: 清除失败 (only failed) and
                        // the trash icon (only completed) sit
                        // beside the header when applicable.
                        if failedTaskCount > 0 {
                            Button("清除失败", role: .destructive) {
                                confirmClearFailedTasks = true
                            }
                            .font(.footnote.weight(.semibold))
                            .higTextTapTarget()
                                .buttonStyle(.borderless)
                            .accessibilityLabel("清除失败任务记录，共 \(failedTaskCount) 条")
                        }
                        if pregenManager.completedTaskCount > 0 {
                            Button {
                                confirmClearCompletedTasks = true
                            } label: {
                                Image(systemName: "trash").foregroundStyle(.red)
                                    .higIconTapTarget()
                            }
                            .accessibilityLabel("清除已完成任务记录")
                        }
                    }
                }
            }
            }
            }
            .navigationTitle("任务")
            .yuankuPageBackground()
            .bottomConfirmationDialog(
                "清除已完成任务记录？",
                isPresented: $confirmClearCompletedTasks,
                titleVisibility: .visible) {
                Button("清除 \(pregenManager.completedTaskCount) 条已完成记录",
                       role: .destructive) {
                    pregenManager.clearCompletedTasks()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只清除已完成记录，失败记录保留；已生成字幕不受影响。")
            }
            .bottomConfirmationDialog(
                "清除失败记录？",
                isPresented: $confirmClearFailedTasks,
                titleVisibility: .visible) {
                Button("清除 \(failedTaskCount) 条失败记录",
                       role: .destructive) {
                    pregenManager.clearFailedRecords()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只清除失败记录；已完成记录和已生成字幕不受影响。")
            }
            .bottomConfirmationDialog(
                pregenManager.batchActive ? "取消整批生成？" : "取消生成？",
                isPresented: $confirmCancelGeneration,
                titleVisibility: .visible) {
                Button(pregenManager.batchActive ? "取消整批" : "取消生成",
                       role: .destructive) {
                    pregenManager.cancel()
                }
                Button("继续生成", role: .cancel) {}
            } message: {
                Text(pregenManager.batchActive
                     ? "当前与排队任务都会取消；已完成字幕不受影响。"
                     : "当前生成将停止；已完成字幕不受影响。")
            }
            .bottomConfirmationDialog(
                "取消这个未完成任务？",
                isPresented: $confirmDismissRetained,
                titleVisibility: .visible) {
                Button("取消任务", role: .destructive) {
                    pregenManager.dismissRetained()
                }
                Button("保留任务", role: .cancel) {}
            } message: {
                Text("任务记录将被移除；已完成字幕不受影响。")
            }
            .bottomConfirmationDialog(
                "取消排队任务？",
                isPresented: Binding(
                    get: { queuedIndexToCancel != nil },
                    set: { if !$0 { queuedIndexToCancel = nil } }),
                titleVisibility: .visible) {
                Button("取消排队", role: .destructive) {
                    if let idx = queuedIndexToCancel,
                       idx < pregenManager.batchQueue.count,
                       pregenManager.batchQueue[idx].title == queuedTitleToCancel {
                        pregenManager.cancelQueued(at: idx)
                    }
                    queuedIndexToCancel = nil
                }
                Button("保留排队", role: .cancel) { queuedIndexToCancel = nil }
            } message: {
                Text("该视频将从生成队列移除。")
            }
        }
    }
}

// MARK: - 设置 (web settings integrated, web saving unchanged)

struct SettingsTabView: View {
    @Binding var serverURL: String
    @ObservedObject var bridge: WebBridge
    var onSave: () -> Void

    @State private var draft: String = ""
    @State private var sources: [String] = []
    @State private var newSource: String = ""
    @State private var status: String = "正在读取网页设置…（电脑离线时仍显示全部设置项）"
    @State private var backupInfo: String = "最近备份：电脑开机后读取"
    @State private var backupName: String = ""
    @State private var backupDownloadURL: URL?
    @State private var showBackupMover = false
    @State private var showLicenses = false
    // Easter egg: tap the version footer 4 times in a row.
    @State private var versionTapCount = 0
    @State private var lastVersionTap: Date? = nil
    @State private var showDavidAnthony = false
    // Backup progress bars (v6.7): nil = hidden
    @State private var backupProgress: Double? = nil
    @State private var rescanMsg: String = ""
    @State private var rescanning: Bool = false
    @State private var backupStage: String = ""
    @State private var backupStageBase: String = ""
    @AppStorage("videoPiPEnabled") private var videoPiPEnabled: Bool = true
    @AppStorage("pregenPiPEnabled") private var pregenPiPEnabled: Bool = true
    @State private var busy = false
    @State private var forceRefreshInFlight = false
    @State private var forceRefreshPending = false
    // User management (server /api/users; admin-only, enforced server-side)
    @AppStorage("cachedMeName") private var meName: String = ""
    @AppStorage("cachedMeRole") private var meRole: String = ""   // cached last account; refreshed from /api/users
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
    // Build 42: 缓存管理 only shows the persistent image cache
    // (usage + one-tap clear). The temporary video/image
    // precache logic keeps running with its stored defaults;
    // it is simply no longer managed from Settings.
    @ObservedObject private var persistentImages = PersistentImageCache.shared
    // Build 58 dd 式设置: groups are subpages; only the
    // in-page sub-folds below （媒体来源/数据备份/Muse
    // 说明/播放器按钮） still fold in place, default shut.
    @State private var showMediaSources = false
    @State private var showDataBackup = false
    @State private var showBackupImporter = false
    @State private var pendingImportURL: URL? = nil
    @State private var confirmImportBackup = false
    @State private var showMuseGuide = false
    // 播放组内「播放器按钮」11 个显隐开关的子折叠，默认收起。
    @State private var showPlayerButtonSettings = false
    @AppStorage("appearanceMode") private var appearanceMode: String = "system"
    @AppStorage("showLibraryTab") private var showLibraryTab: Bool = true
    @AppStorage("showFilesTab") private var showFilesTab: Bool = true
    @AppStorage("showTasksTab") private var showTasksTab: Bool = true
    @AppStorage("interfaceOrientationMode") private var interfaceOrientationMode: String = "portrait"
    @AppStorage("defaultTranslateEnabled") private var defaultTranslateEnabled: Bool = true
    @AppStorage("showOriginalSubtitle") private var showOriginalSubtitle: Bool = true
    @AppStorage("aiSubtitleLanguages") private var aiSubtitleLanguages: String = "en,ja,ko,zh"
    @AppStorage("serverAudioExtractEnabled") private var serverAudioExtractEnabled: Bool = true
    // Build 55 player chrome: seek step + per-button visibility
    // (设置 › 播放). Keys/defaults mirror LivePlayerView exactly.
    // Build 56 split: separate 快进/快退 steps; new
    // keys default 0 = unset -> legacy combined value
    // is the initial for both (migration), then each
    // picker writes only its own key.
    @AppStorage("playerSeekStepSeconds") private var playerSeekStepSeconds: Int = 10
    @AppStorage("playerSeekForwardSeconds") private var playerSeekForwardSeconds: Int = 0
    @AppStorage("playerSeekBackwardSeconds") private var playerSeekBackwardSeconds: Int = 0
    @AppStorage("playerShowAirPlay") private var playerShowAirPlay: Bool = true
    @AppStorage("playerShowAspect") private var playerShowAspect: Bool = true
    @AppStorage("playerShowSubtitleButton") private var playerShowSubtitleButton: Bool = true
    @AppStorage("playerShowEpisodes") private var playerShowEpisodes: Bool = true
    @AppStorage("playerShowSpeed") private var playerShowSpeed: Bool = true
    @AppStorage("playerShowNext") private var playerShowNext: Bool = true
    // No side seek buttons (Scott 2026-12-24):
    // double-tap left/right half seeks, YouTube style.
    @AppStorage("playerShowLock") private var playerShowLock: Bool = true
    @AppStorage("playerShowRotate") private var playerShowRotate: Bool = true
    @AppStorage("playerShowMore") private var playerShowMore: Bool = true
    // 日志与反馈 (Scott 2026-12-25): recognizer startup stage
    // pill on the player, default off; on = diagnostic display.
    // Key/default mirror LivePlayerView exactly.
    @AppStorage("showRecognizerStartupHint") private var showRecognizerStartupHint: Bool = false
    // Build 74 网络自适应: auto (default) measures the link
    // and picks 首帧优先/均衡/深缓冲; manual pins a tier.
    @AppStorage("remoteAdaptiveMode") private var remoteAdaptiveMode: String = "auto"
    @State private var netAdaptSummary: String = ""
    private var seekForwardBinding: Binding<Int> {
        Binding(
            get: { [3, 5, 10, 15, 20, 30, 45, 60]
                .contains(playerSeekForwardSeconds)
                ? playerSeekForwardSeconds
                : ([3, 5, 10, 15, 20, 30, 45, 60]
                    .contains(playerSeekStepSeconds)
                    ? playerSeekStepSeconds : 10) },
            set: { playerSeekForwardSeconds = $0 })
    }
    private var seekBackwardBinding: Binding<Int> {
        Binding(
            get: { [3, 5, 10, 15, 20, 30, 45, 60]
                .contains(playerSeekBackwardSeconds)
                ? playerSeekBackwardSeconds
                : ([3, 5, 10, 15, 20, 30, 45, 60]
                    .contains(playerSeekStepSeconds)
                    ? playerSeekStepSeconds : 10) },
            set: { playerSeekBackwardSeconds = $0 })
    }
    @State private var showAISubtitles = false
    @State private var showPregenManage = false
    @State private var showAppLog = false
    @State private var showSelfTest = false
    @ObservedObject private var smbStore = SMBStore.shared
    @ObservedObject private var pregenManager = PregenManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmClearPersistentImages = false
    @State private var sourceToRemove: String = ""
    @State private var confirmRemoveSource = false
    @State private var confirmLogout = false

    // Build 59 (Scott 2026-12-24 点击后错乱跳转): explicit
    // navigation state. The dd 四宫格 put four NavigationLinks
    // in ONE List row, so List row tap handling made taps land
    // on the wrong destination. Now every entry is a plain
    // Button that appends its own route; one
    // navigationDestination resolves each route to exactly
    // its subpage, and back pops the path normally.
    private enum SettingsRoute: Hashable {
        case playback, aiSubtitles, appearance, cache
        case mediaServer, logFeedback, about, netTest
    }
    @State private var settingsPath: [SettingsRoute] = []


    private var museGuideText: String {
        """
把这一整段复制给你的 Muse，它就能帮你操作你自己的源库。

一、我的环境（复制时把尖括号换成你的）
- 我的源库服务器地址：__SERVER__
- 运行服务器的电脑：<电脑名/IP>，源库数据与视频目录：<你自己的目录>
- 我是管理员 / 普通用户：<管理员>
- 你可以通过我授权的方式操作这台电脑；需要密码时走安全入口，不要让我把密码发在聊天里，也不要保存或复述密码。
- 服务只在局域网使用，不要把端口转发到公网。

二、操作规矩
- 先看清现状再动手：接口与数据格式以我提供的服务端协议文档为准，没有文档就先只读检查、向我确认，不要猜接口。
- 改任何数据文件前先备份，改完核对条数没丢，并验证页面和主要功能正常。
- 修改期间显示「功能更新中」，不要让用户看到白屏或半成品。
- 不要改动现有排版和已定的交互，除非我明确要求；只改我点名的那一处。
- 删除、覆盖、批量改名等不可逆操作，先给我清单确认再执行；视频删除是永久删除、不能恢复。
- 整理视频只看文件名/大小/参数，不打开看内容；临时扫描清单用完删除，不要把文件名记进长期记忆。
- 身份不确定的演员/厂牌信息不要猜，宁可留空并报告；公开信息只用可靠来源。

三、你可以这样吩咐 Muse（例子）
- 「帮我把没头像的演员补上高清头像，人脸居中完整显示，写回源库」
- 「整理我的视频目录：按规则改名，查重复和损坏，修不了的标记出来」
- 「看看播放问题报告，把有问题的视频修复后标记完成」
- 「备份一次源库并验证能恢复」「给我加一个普通用户账号」

四、完成后这样汇报
- 做了什么、改了哪些文件、备份在哪、验证结果、没做成的和原因、下一步需要我确认什么。
- 长任务分段报告进度：已完成/总数、当前阶段、失败数，不要让我猜是不是卡住了。
""".replacingOccurrences(of: "__SERVER__", with: serverURL)
    }

    var body: some View {
        NavigationStack(path: $settingsPath) {
        // Build 43: native inset-grouped List (system row
        // height / separators / materials, Liquid Glass on
        // iOS 27) instead of the build 42 gradient + custom
        // cards with big black blocks. 客户端 / 媒体服务器
        // are native section headers, so the large 设置 title
        // is no longer clipped by the navigation bar (the
        // toolbar background is left to the system). Every
        // entry from build 42 is kept exactly once: 字幕管理
        // only in the 字幕 group, 任务小窗 only in the 播放
        // group, 原文对照 name unchanged; 字幕 / 播放 / 源库
        // stay folded groups.
        // Build 57 (Scott 2026-12-24 设置页异常): each group
        // is its own inset-grouped Section = its own rounded
        // card (white on light, dark grey on dark) with
        // system separators. Before, 外观/字幕/播放/App 日志
        // all lived in ONE 客户端 section, so expanded rows
        // scattered down one giant card with no grouping, a
        // standalone grey 「播放器按钮」 title row duplicated
        // the fold row below it, and footnote rows broke the
        // separator rhythm. Now: 外观+界面方向 one card,
        // 字幕 one card, 播放 one card (expanded content
        // stays inside it), App 日志 its own card; expanded
        // rows indent to their group title.
        // Build 58 dd 式设置 (Scott 2026-12-24 预览第 10 区
        // 确认方向, 本地待确认未编译): 顶部「偏好设定」白色
        // 大圆角卡四宫格 (播放设定/AI字幕/外观/缓存管理),
        // 下方「更多」列表 (媒体服务器/日志与反馈/关于源库)。下载不在设置 (在文件页),
        // 不放下载行; 问题反馈改名日志与反馈 (导出日志/
        // 查看日志)。全部原有功能保留一次: 字幕开关在
        // AI字幕, 服务端音频抽取在媒体服务器, 字幕管理/端侧模型在
        // AI字幕, 账号/用户管理在媒体服务器, Muse 说明在关于源库,
        // 服务器/来源/备份在媒体服务器, 版本/许可在关于。
        // 资源库排版不变; 底色仍与资源库一致。
        List {
            Section {
                HStack(spacing: 0) {
                    settingsGridItem(title: "播放设定",
                                     systemName: "play.rectangle", route: .playback)
                    settingsGridItem(title: "AI字幕",
                                     systemName: "captions.bubble", route: .aiSubtitles)
                    settingsGridItem(title: "外观",
                                     systemName: "circle.lefthalf.filled", route: .appearance)
                    settingsGridItem(title: "缓存管理",
                                     systemName: "internaldrive", route: .cache)
                }
                .padding(.vertical, 4)
            } header: {
                Text("偏好设定")
            }

            Section {
                // Build 60 (Scott 2026-12-24): 地址不在列表显示,
                // 点进媒体服务器子页才显示。
                settingsNavRow(title: "媒体服务器", systemName: "server.rack", route: .mediaServer)
                settingsNavRow(title: "日志与反馈", systemName: "doc.text", route: .logFeedback)
                settingsNavRow(title: "网络测试", systemName: "speedometer", route: .netTest)
                // Build 60 (Scott 2026-12-24): 版本不在列表显示,
                // 点进关于源库子页才显示。
                settingsNavRow(title: "关于源库", systemName: "info.circle", route: .about)
            } header: {
                Text("更多")
            }
        }
        .listStyle(.insetGrouped)
        .environment(\.defaultMinListRowHeight, 44)
        .listSectionSpacing(12)
        // Build 57: the iOS 27 floating tab bar (pill + the
        // prominent + circle) overlays the list's bottom;
        // without scroll-content bottom margin the last rows
        // (e.g. 快进时长 when 播放 is expanded) sit under it
        // and cannot be scrolled clear. 104pt clears the
        // bar plus its bottom margin.
        .contentMargins(.bottom, 104, for: .scrollContent)
        .contentMargins(.top, 4, for: .scrollContent)
        // Pull-to-refresh (user 2026-12-21): both 资源库 and
        // 设置 refresh by pulling down at the top, instead of
        // force-refreshing on every tab switch.
        .refreshable { await forceRefresh() }
        .navigationDestination(for: SettingsRoute.self) { route in
            switch route {
            case .playback:
                settingsSubpage("播放设定") {
                    Section { playbackSettingsContent }
                }
            case .aiSubtitles:
                settingsSubpage("AI字幕") {
                    Section { aiSubtitleSettingsContent }
                }
            case .appearance:
                settingsSubpage("外观") {
                    Section { appearanceSettingsContent }
                }
            case .cache:
                settingsSubpage("缓存管理") {
                    Section { cacheSettingsContent }
                }
            case .mediaServer:
                settingsSubpage("媒体服务器") {
                    Section { mediaServerSettingsContent; accountSettingsContent }
                }
            case .logFeedback:
                settingsSubpage("日志与反馈") {
                    Section { logFeedbackContent }
                }
            case .netTest:
                settingsSubpage("网络测试") {
                    Section { NetTestSettingsContent(serverURL: serverURL) }
                }
            case .about:
                settingsSubpage("关于源库") {
                    Section { aboutSettingsContent; museGuideSettingsContent }
                }
            }
        }
        // Build 44: no 设置 title at all (Scott) -- hide the
        // navigation bar so the 客户端 section header sits at
        // the safe-area top instead of sliding clipped under
        // a transparent collapsed-title bar.
        .navigationTitle("")
        .yuankuPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .bottomConfirmationDialog(
            "清理持久图片？",
            isPresented: $confirmClearPersistentImages,
            titleVisibility: .visible) {
            Button("清理持久图片", role: .destructive) {
                persistentImages.clearAll()
                persistentImages.refreshUsage()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除本机持久图片（当前 \(persistentImages.usageText)），之后会重新下载。")
        }
        .bottomConfirmationDialog(
            "删除来源文件夹「\(sourceToRemove)」？",
            isPresented: $confirmRemoveSource,
            titleVisibility: .visible) {
            Button("删除来源文件夹", role: .destructive) {
                let src = sourceToRemove
                Task { await removeSource(src) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只移除来源，不删除视频文件。")
        }
        }
        .onAppear {
            persistentImages.start(serverURL: serverURL)
            persistentImages.refreshUsage()
            Task { await forceRefresh() }
        }
        .sheet(isPresented: $showUserMgmt) { userMgmtSheet }
        .sheet(isPresented: $showAISubtitles) { AISubtitleSettingsView(bridge: bridge) }
        .sheet(isPresented: $showPregenManage) { PregenSubtitleManageView(bridge: bridge) }
        .sheet(isPresented: $showAppLog) { AppLogView() }
        .sheet(isPresented: $showSelfTest) { SelfTestView(serverURL: serverURL) }
        .sheet(isPresented: $showLicenses) { LicensesView() }
        .overlay {
            if showDavidAnthony {
                ZStack(alignment: .topTrailing) {
                    Color.black.opacity(0.88)
                        .ignoresSafeArea()
                        .onTapGesture { dismissDavidAnthony() }
                    Image("DavidAnthony")
                        .resizable()
                        .scaledToFit()
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture { dismissDavidAnthony() }
                        .accessibilityLabel("David Anthony")
                    Button {
                        dismissDavidAnthony()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(.white.opacity(0.9))
                            .higIconTapTarget()
                    }
                    .accessibilityLabel("关闭")
                    .padding(.top, 12)
                    .padding(.trailing, 12)
                }
                .transition(.opacity)
            }
        }
    }


    // MARK: - dd 式设置子页 (build 59 本地, 待 Scott 确认)

    private func settingsGridItem(
        title: String, systemName: String, route: SettingsRoute
    ) -> some View {
        Button { settingsPath.append(route) } label: {
            VStack(spacing: 8) {
                Image(systemName: systemName)
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(height: 30)
                Text(title).font(.subheadline)
                    .foregroundStyle(.primary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func settingsNavRow(
        title: String, systemName: String, subtitle: String = "",
        route: SettingsRoute
    ) -> some View {
        Button { settingsPath.append(route) } label: {
            HStack(spacing: 12) {
                SettingsGlyph(systemName: systemName)
                Text(title).font(.body).foregroundStyle(.primary)
                Spacer()
                if !subtitle.isEmpty {
                    Text(subtitle).font(.footnote)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                SettingsChevron()
            }
            .settingsRow()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(subtitle.isEmpty ? title : "\(title)，\(subtitle)")
    }

    private func settingsSubpage<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        List { content() }
            .listStyle(.insetGrouped)
            .environment(\.defaultMinListRowHeight, 44)
            .listSectionSpacing(12)
            .contentMargins(.bottom, 104, for: .scrollContent)
            .navigationTitle(title)
            .yuankuPageBackground()
            .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var appearanceSettingsContent: some View {
// dd 外观子页 (Scott 2026-12-24 预览第 10 区):
// 浅色/夜间/跟随系统大胶囊 (图标+字), 软件语言
// 胶囊行 (跟随系统, 无假选择), 界面方向, 菜单栏
// 开关 (资源库/文件/任务真开关; 设置常显不列)。
// App 图标保持现状, 不做选择。
VStack(alignment: .leading, spacing: 12) {
    HStack(spacing: 2) {
        ForEach(Array([("light", "浅色", "sun.max"),
                       ("dark", "夜间", "moon"),
                       ("system", "跟随系统", "circle.lefthalf.filled")]
                      .enumerated()), id: \.offset) { _, opt in
            let selected = appearanceMode == opt.0
            Button {
                withAnimation(reduceMotion ? nil
                              : .easeInOut(duration: 0.18)) {
                    appearanceMode = opt.0
                }
            } label: {
                VStack(spacing: 5) {
                    Image(systemName: opt.2)
                        .font(.system(size: 20, weight: .regular))
                    Text(opt.1)
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(selected
                                 ? AppTheme.selectionForeground
                                 : .secondary)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background {
                    if selected {
                        Capsule(style: .continuous)
                            .fill(AppTheme.selection(colorScheme))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(opt.1)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
    .padding(4)
    .overlay(Capsule(style: .continuous)
        .stroke(Color(.separator), lineWidth: 1))
    .accessibilityElement(children: .contain)
    .accessibilityLabel("外观模式")
}
.padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))

VStack(alignment: .leading, spacing: 10) {
    Text("软件语言").font(.footnote.weight(.semibold))
        .foregroundColor(.secondary)
    HStack(spacing: 12) {
        Image(systemName: "globe")
            .font(.system(size: 18, weight: .regular))
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
        Text("跟随系统").font(.body)
        Spacer()
    }
    .padding(.horizontal, 16)
    .frame(minHeight: 48)
    .overlay(Capsule(style: .continuous)
        .stroke(Color(.separator), lineWidth: 1))
    .accessibilityElement(children: .combine)
    .accessibilityLabel("软件语言，跟随系统")
}
.padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))

VStack(alignment: .leading, spacing: 12) {
    HStack(spacing: 12) {
        SettingsGlyph(systemName: "rotate.right")
        Text("界面方向").font(.headline)
    }
    SettingsSegmentedControl(
        options: [("gravity", "自动旋转"),
                  ("portrait", "竖屏"),
                  ("landscape", "横屏")],
        selection: $interfaceOrientationMode,
        accessibilityLabel: "界面方向")
    .onChange(of: interfaceOrientationMode) { _, _ in
        OrientationManager.settingChanged()
    }
}
.padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))

VStack(alignment: .leading, spacing: 0) {
    Text("菜单栏").font(.footnote.weight(.semibold))
        .foregroundColor(.secondary)
        .padding(.bottom, 6)
    Toggle("资源库", isOn: $showLibraryTab)
        .font(.body).settingsRow()
        .sensoryFeedback(.selection, trigger: showLibraryTab)
    Toggle("文件", isOn: $showFilesTab)
        .font(.body).settingsRow()
        .sensoryFeedback(.selection, trigger: showFilesTab)
    Toggle("任务", isOn: $showTasksTab)
        .font(.body).settingsRow()
        .sensoryFeedback(.selection, trigger: showTasksTab)
    Text("设置常显，避免找不到入口。")
        .font(.footnote).foregroundColor(.secondary)
}
.padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
    }

    @ViewBuilder private var aiSubtitleSettingsContent: some View {
    // Build 59 (Scott 2026-12-24 去掉一般): 字幕总开关
    // 归 AI字幕 (原在一般)。
    Toggle("默认开启翻译", isOn: $defaultTranslateEnabled)
        .font(.body).settingsExpandedRow()
        .sensoryFeedback(.selection, trigger: defaultTranslateEnabled)
    Toggle("原文对照", isOn: $showOriginalSubtitle)
        .font(.body).settingsExpandedRow()
        .sensoryFeedback(.selection, trigger: showOriginalSubtitle)
    Button { showPregenManage = true } label: {
        HStack(spacing: 12) {
            Text("字幕管理").font(.body).foregroundColor(.primary)
            Spacer()
            SettingsChevron()
        }
        .settingsExpandedRow()
    }
    .buttonStyle(.plain)
    .accessibilityHint("管理本机已生成的字幕")
    Button { showAISubtitles = true } label: {
        HStack(spacing: 12) {
            Text("端侧翻译模型").font(.body).foregroundColor(.primary)
            Spacer()
            SettingsChevron()
        }
        .settingsExpandedRow()
    }
    .buttonStyle(.plain)
    .accessibilityHint("管理识别与翻译模型")
    }

    @ViewBuilder private var playbackSettingsContent: some View {
    // Build 74 网络自适应 (Scott: 根据实时连接质量自动调整):
    // auto measures throughput/latency/first-frame/stalls
    // and adjusts start cache, parallelism, precache,
    // cover size and who yields to playback; manual pins
    // one tier. Current tier + metrics shown for diagnosis.
    VStack(alignment: .leading, spacing: 8) {
        Text("网络自适应").font(.body)
        SettingsSegmentedControl(
            options: [("auto", "自动"),
                      ("firstFrame", "首帧优先"),
                      ("balanced", "均衡"),
                      ("deep", "深缓冲")],
            selection: $remoteAdaptiveMode,
            accessibilityLabel: "网络自适应")
        .onChange(of: remoteAdaptiveMode) { _, _ in
            RemoteAdaptive.shared.modeChanged()
            DownloadManager.shared.playbackYieldChanged()
            netAdaptSummary = RemoteAdaptive.shared.summaryText
        }
        Text(netAdaptSummary.isEmpty
             ? RemoteAdaptive.shared.summaryText
             : netAdaptSummary)
            .font(.footnote).foregroundColor(.secondary)
        Text("自动按实测吞吐、延迟、首帧与卡顿分档：慢链路首帧优先、封面与下载让路，局域网深缓冲。播放中调整不中断播放，下次打开生效。")
            .font(.footnote).foregroundColor(.secondary)
    }
    .settingsExpandedRow()
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
    .onAppear {
        netAdaptSummary = RemoteAdaptive.shared.summaryText
    }
    // Order inside the 播放 card: the two 小窗
    // switches first, then the 播放器按钮 fold
    // (the name appears once -- no grey group
    // title above it, no count label), then
    // 快退时长 above 快进时长. 缓存管理 moved
    // to the folded 其他 card below.
    VStack(alignment: .leading, spacing: 3) {
        // Scott 2026-12-24: this switch is
        // ONLY 退后台自动启动. Off never
        // hides the 更多选单 小窗 entry and
        // never blocks/stops a manual start
        // from there; it only stops the
        // video floating by itself when the
        // app backgrounds. Task PiP separate.
        Toggle("退后台启动小窗", isOn: $videoPiPEnabled)
            .font(.body)
            .sensoryFeedback(.selection, trigger: videoPiPEnabled)
            .onChange(of: videoPiPEnabled) { _, _ in
                // Refresh the AVPlayer auto-
                // from-inline flag live; VLC
                // reads the default in its
                // auto-start guard. A window
                // already floating (manual)
                // is left alone.
                PiPManager.shared.refreshAutoStartSetting()
                // Build 112: VLC path source-blocks via
                // drawable policy; refresh it live too.
                VLCEngine.current?.refreshPiPAutoStartPolicy()
            }
        Text("关闭后不自动开小窗；更多选单（或顶栏替换为小窗时）仍可手动启动。")
            .font(.footnote).foregroundColor(.secondary)
    }
    .settingsExpandedRow()
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
    VStack(alignment: .leading, spacing: 3) {
        Toggle("任务小窗", isOn: $pregenPiPEnabled)
            .font(.body)
            .sensoryFeedback(.selection, trigger: pregenPiPEnabled)
            .onChange(of: pregenPiPEnabled) { _, on in
                PregenManager.shared.autoPiPToggleChanged(enabled: on)
            }
        Text("关闭后切后台会中断生成与下载。")
            .font(.footnote).foregroundColor(.secondary)
    }
    .settingsExpandedRow()
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
    // 按钮显隐开关折叠进「播放器按钮」子组，
    // 默认收起，无数量标签。
    Button {
        withAnimation(reduceMotion ? nil : .default) {
            showPlayerButtonSettings.toggle()
        }
    } label: {
        HStack(spacing: 12) {
            Text("播放器按钮")
                .font(.body)
                .foregroundColor(.primary)
            Spacer()
            SettingsChevron(expanded: showPlayerButtonSettings)
        }
        .settingsExpandedRow()
    }
    .buttonStyle(.plain)
    .accessibilityLabel("播放器按钮")
    .accessibilityValue(showPlayerButtonSettings ? "已展开" : "已收起")
    .accessibilityHint(showPlayerButtonSettings ? "点按收起" : "点按展开")
    if showPlayerButtonSettings {
    Toggle("投屏入口", isOn: $playerShowAirPlay)
        .font(.body).padding(.leading, 16).settingsRow()
        .sensoryFeedback(.selection, trigger: playerShowAirPlay)
    Toggle("画面适配按钮（顶栏位置）", isOn: $playerShowAspect)
        .font(.body).padding(.leading, 16).settingsRow()
        .sensoryFeedback(.selection, trigger: playerShowAspect)
    Text("长按顶栏该按钮可替换为投屏或小窗，再长按换回；此开关控制该位置显隐，「投屏入口」只控制更多选单里的投屏。")
        .font(.footnote).foregroundColor(.secondary)
        .padding(.leading, 16).settingsRow()
    Toggle("字幕按钮", isOn: $playerShowSubtitleButton)
        .font(.body).padding(.leading, 16).settingsRow()
        .sensoryFeedback(.selection, trigger: playerShowSubtitleButton)
    Toggle("选集按钮", isOn: $playerShowEpisodes)
        .font(.body).padding(.leading, 16).settingsRow()
        .sensoryFeedback(.selection, trigger: playerShowEpisodes)
    Toggle("倍速按钮", isOn: $playerShowSpeed)
        .font(.body).padding(.leading, 16).settingsRow()
        .sensoryFeedback(.selection, trigger: playerShowSpeed)
    Toggle("下一集按钮", isOn: $playerShowNext)
        .font(.body).padding(.leading, 16).settingsRow()
        .sensoryFeedback(.selection, trigger: playerShowNext)
    Toggle("锁定按钮", isOn: $playerShowLock)
        .font(.body).padding(.leading, 16).settingsRow()
        .sensoryFeedback(.selection, trigger: playerShowLock)
    Toggle("旋转按钮", isOn: $playerShowRotate)
        .font(.body).padding(.leading, 16).settingsRow()
        .sensoryFeedback(.selection, trigger: playerShowRotate)
    Toggle("更多选单", isOn: $playerShowMore)
        .font(.body).padding(.leading, 16).settingsRow()
        .sensoryFeedback(.selection, trigger: playerShowMore)
    }
    SeekDurationRow(title: "快退时长",
                    selection: seekBackwardBinding)
        .settingsExpandedRow()
        .sensoryFeedback(.selection, trigger: playerSeekBackwardSeconds)
    SeekDurationRow(title: "快进时长",
                    selection: seekForwardBinding)
        .settingsExpandedRow()
        .sensoryFeedback(.selection, trigger: playerSeekForwardSeconds)
    }

    @ViewBuilder private var cacheSettingsContent: some View {
    VStack(alignment: .leading, spacing: 3) {
        Text("缓存管理")
            .font(.footnote.weight(.semibold))
            .foregroundColor(.secondary)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("持久图片").font(.body).foregroundColor(.primary)
                if !persistentImages.detailText.isEmpty {
                    Text(persistentImages.detailText)
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            Spacer()
            Text(persistentImages.usageText)
                .font(.footnote).foregroundColor(.secondary)
        }
    }
    .settingsExpandedRow()
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
    .accessibilityElement(children: .combine)
    .accessibilityLabel("持久图片占用，\(persistentImages.usageText)")
    .onAppear {
        persistentImages.start(serverURL: serverURL)
        persistentImages.refreshUsage()
    }
    Button("清理持久图片", role: .destructive) {
        confirmClearPersistentImages = true
    }
    .font(.body)
    .frame(maxWidth: .infinity, alignment: .leading)
    .settingsExpandedRow()
    }

    @ViewBuilder private var mediaServerSettingsContent: some View {
    VStack(alignment: .leading, spacing: 10) {
        Text("源库服务器地址").font(.body.weight(.semibold))
        TextField("如 192.168.1.10:8765", text: $draft)
            .keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
            .textContentType(.URL)
            .accessibilityLabel("源库服务器地址")
            .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
        HStack {
            Button("清除") { draft = "" }
                .higTextTapTarget()
                .accessibilityLabel("清除服务器地址输入")
            Spacer()
            Button("保存") { serverURL = ServerSettingsView.normalize(draft); onSave() }
                .font(.body.weight(.semibold))
                .higTextTapTarget()
        }
    }
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))

    // Build 59 (Scott 2026-12-24 去掉一般): 服务端音频
    // 抽取归媒体服务器 (原在一般)。Build 44: protocol
    // 0.3 server-side audio extraction for pregeneration;
    // off falls back to local extraction.
    VStack(alignment: .leading, spacing: 4) {
        Toggle("服务端音频抽取", isOn: $serverAudioExtractEnabled)
            .font(.body)
            .sensoryFeedback(.selection, trigger: serverAudioExtractEnabled)
        Text("关闭后改在本机抽取。")
            .font(.footnote).foregroundColor(.secondary)
    }
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))

    // 服务端媒体来源 (user 2026-12-21 设置分大类):
    // 来源文件夹与重新扫描在服务端。
    settingsSubFoldHeader(title: "媒体来源",
                          expanded: showMediaSources) {
        withAnimation(reduceMotion ? nil : .default) {
            showMediaSources.toggle()
        }
    }
    if showMediaSources {
    VStack(alignment: .leading, spacing: 4) {
        if meRole != "user" {
        Text("来源文件夹").font(.subheadline.weight(.semibold))
        if sources.isEmpty {
            Text("暂无来源文件夹。").font(.footnote).foregroundColor(.secondary)
        }
        ForEach(sources, id: \.self) { src in
            HStack {
                Text(src).font(.footnote).lineLimit(2)
                Spacer()
                Button(role: .destructive) {
                    sourceToRemove = src
                    confirmRemoveSource = true
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .foregroundColor(.red)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("删除来源文件夹，\(src)")
            }
        }
        HStack {
            TextField("如 <视频目录>", text: $newSource)
                .autocapitalization(.none).disableAutocorrection(true)
                .accessibilityLabel("新增来源文件夹路径")
                .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
            Button("添加") {
                let v = newSource.trimmingCharacters(in: .whitespaces)
                guard !v.isEmpty else { return }
                Task { if await addSource(v) { newSource = "" } }
            }
            .higTextTapTarget()
        }
        Button(rescanning ? "扫描中…" : "重新扫描") { Task { await rescan() } }
            .disabled(rescanning)
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        if !rescanMsg.isEmpty { Text(rescanMsg).font(.footnote).foregroundColor(.secondary) }
        }
        if meRole == "user" {
            Text("由管理员管理。").font(.footnote).foregroundColor(.secondary)
        }
    }
    .padding(.leading, 16)
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
    }

    if meRole != "user" {
    settingsSubFoldHeader(title: "数据备份",
                          expanded: showDataBackup) {
        withAnimation(reduceMotion ? nil : .default) {
            showDataBackup.toggle()
        }
    }
    if showDataBackup {
    VStack(alignment: .leading, spacing: 4) {
        if !backupInfo.isEmpty {
            Text(backupInfo).font(.footnote).foregroundColor(.secondary)
        }
        // Build 62 (Scott 2026-12-24): exactly three actions.
        // 备份 only generates on the server; 下载 only downloads
        // the latest backup; 恢复 only restores a chosen zip.
        // No chained download/import after generating a backup.
        Button("备份") { Task { await backup() } }
            .disabled(backupProgress != nil)
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        Button("下载") { Task { await downloadBackup() } }
            .disabled(backupName.isEmpty || backupProgress != nil)
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        Button("恢复") { showBackupImporter = true }
            .disabled(backupProgress != nil)
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        if let backupProgress {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: backupProgress, total: 1.0)
                    .tint(AppTheme.accent)
                Text("\(backupStage) \(Int(backupProgress * 100))%")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
        Text("含图片、评价、标签、封面。")
            .font(.footnote).foregroundColor(.secondary)
    }
    .fileImporter(isPresented: $showBackupImporter,
                  allowedContentTypes: [.zip]) { result in
        if case .success(let url) = result {
            pendingImportURL = url
            confirmImportBackup = true
        }
    }
    .fileMover(isPresented: $showBackupMover,
               file: backupDownloadURL) { result in
        switch result {
        case .success:
            status = "下载完成"
            backupDownloadURL = nil
        case .failure:
            status = "下载未保存，可重新点「下载」"
        }
    }
    .confirmationDialog("恢复会覆盖服务端现有评分、标签、评价、封面和照片，恢复前服务端会自动留一份当前数据。确认恢复？",
                        isPresented: $confirmImportBackup, titleVisibility: .visible) {
        Button("确认恢复", role: .destructive) {
            if let url = pendingImportURL { Task { await restoreBackup(url) } }
            pendingImportURL = nil
        }
        Button("取消", role: .cancel) { pendingImportURL = nil }
    }
    .padding(.leading, 16)
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
    }
    }
    }

    // Build 59 (Scott 2026-12-24 去掉隐私保护): 账号/用户管理归媒体服务器, Muse 说明归关于源库。
    // Build 62 (Scott 2026-12-24): 标题行与蓝色入口行去重 -- 只留一行,
    // 标题 + 当前账号副标 + chevron, 整行点按跳转。
    @ViewBuilder private var accountSettingsContent: some View {
    Button {
        if !meName.isEmpty { showUserMgmt = true } else { Task { await forceRefresh() } }
    } label: {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(meRole == "admin" ? "用户管理" : "账号设置")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(meName.isEmpty ? "未读取到账号信息，点按重试。" : "当前账号：\(meName)（\(meRole == "admin" ? "管理员" : "普通用户")）\(meExpiryText.isEmpty ? "" : " · " + meExpiryText)")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Spacer()
            if !meName.isEmpty { SettingsChevron() }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))


    }

    @ViewBuilder private var museGuideSettingsContent: some View {
    settingsSubFoldHeader(title: "如何用 Muse 操作",
                          expanded: showMuseGuide) {
        withAnimation(reduceMotion ? nil : .default) {
            showMuseGuide.toggle()
        }
    }
    if showMuseGuide {
    VStack(alignment: .leading, spacing: 4) {
        Text("尖括号换成你自己的。")
            .font(.footnote).foregroundColor(.secondary)
        Button(guideCopied ? "已复制" : "复制说明") {
            UIPasteboard.general.string = museGuideText
            guideCopied = true
        }
        .font(.body.weight(.semibold))
        .higTextTapTarget()
        .sensoryFeedback(.success, trigger: guideCopied)
        DisclosureGroup("查看说明全文") {
            Text(museGuideText)
                .font(.footnote)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.body).frame(minHeight: 44)
    }
    .padding(.leading, 16)
    .padding(.vertical, 2)
    .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
    }
    }

    @ViewBuilder private var logFeedbackContent: some View {
        Button { showSelfTest = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "stethoscope")
                    .font(.system(size: 16, weight: .semibold))
                Text("自动化自测").font(.body).foregroundColor(.primary)
                Spacer()
                SettingsChevron()
            }
            .settingsRow()
        }
        .buttonStyle(.plain)
        .accessibilityHint("一键检查播放、字幕、代理、码率逻辑和最近日志证据")
        Button { showAppLog = true } label: {
            HStack(spacing: 12) {
                Text("导出日志").font(.body).foregroundColor(.primary)
                Spacer()
                SettingsChevron()
            }
            .settingsRow()
        }
        .buttonStyle(.plain)
        .accessibilityHint("查看、复制或分享导出 App 日志")
        Toggle("显示识别启动提示", isOn: $showRecognizerStartupHint)
            .font(.body).settingsRow()
            .sensoryFeedback(.selection, trigger: showRecognizerStartupHint)
            .accessibilityHint("开启后播放页显示启动端侧识别等字幕启动状态，便于排查")
        Text("默认关闭。开启后播放页显示「启动端侧识别…」等字幕启动状态，便于排查；播放或字幕出问题时，先导出日志再反馈。")
            .font(.footnote).foregroundColor(.secondary)
            .listRowInsets(EdgeInsets(top: 3, leading: 20, bottom: 3, trailing: 20))
    }

    @ViewBuilder private var aboutSettingsContent: some View {
HStack(spacing: 6) {
    Text("源库 v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
        .higTextTapTarget()
        .onTapGesture {
            let now = Date()
            if let last = lastVersionTap, now.timeIntervalSince(last) <= 2 {
                versionTapCount += 1
            } else {
                versionTapCount = 1
            }
            lastVersionTap = now
            if versionTapCount >= 4 {
                versionTapCount = 0
                lastVersionTap = nil
                if reduceMotion {
                    showDavidAnthony = true
                } else {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        showDavidAnthony = true
                    }
                }
            }
        }
    Text("·")
    Button("开源许可") { showLicenses = true }
        .buttonStyle(.plain)
        .higTextTapTarget()
}
.font(.footnote).foregroundColor(.secondary)
.frame(maxWidth: .infinity, alignment: .center)
.listRowBackground(Color.clear)
.listRowSeparator(.hidden)
    }

    private func dismissDavidAnthony() {
        if reduceMotion {
            showDavidAnthony = false
        } else {
            withAnimation(.easeInOut(duration: 0.25)) {
                showDavidAnthony = false
            }
        }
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
        .font(.body).frame(minHeight: 44)
    }

    private var userMgmtSheet: some View {
        NavigationStack {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("当前账号：\(meName)（\(meRole == "admin" ? "管理员" : "普通用户")）\(meExpiryText.isEmpty ? "" : " · " + meExpiryText)")
                    .font(.footnote).foregroundColor(.secondary)
                if !status.isEmpty {
                    Text(status).font(.footnote).foregroundColor(.secondary)
                }
                if meRole == "admin" {
                    Button("授权管理 ›") { showAuthMgmt = true }
                        .font(.body.weight(.semibold))
                        .higTextTapTarget()
                    Divider()
                }
                if !meName.isEmpty {
                    SecureField("当前密码", text: $ownCurrentPassword)
                        .textContentType(.password)
                        .accessibilityLabel("当前密码")
                        .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                    SecureField("新密码（至少 6 位）", text: $ownNewPassword)
                        .textContentType(.newPassword)
                        .accessibilityLabel("新密码，至少 6 位")
                        .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                    SecureField("再次填写新密码", text: $ownConfirmPassword)
                        .textContentType(.newPassword)
                        .accessibilityLabel("再次填写新密码")
                        .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                    if !ownConfirmPassword.isEmpty && ownConfirmPassword != ownNewPassword {
                        Text("两次填写的新密码不一致").font(.footnote.weight(.semibold)).foregroundColor(.primary)
                    }
                    HStack {
                        Spacer()
                        Button("保存修改") { Task { await changeOwnPassword() } }
                            .higTextTapTarget()
                    }
                    Button("退出登录", role: .destructive) { confirmLogout = true }
                        .higTextTapTarget()
                }
            }
            .padding(20)
        }
        .navigationTitle(meRole == "admin" ? "用户管理" : "账号设置")
        .yuankuPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { showUserMgmt = false }
                    .higTextTapTarget()
            }
        }
        .bottomConfirmationDialog(
            "退出登录？",
            isPresented: $confirmLogout,
            titleVisibility: .visible) {
            Button("退出登录", role: .destructive) {
                showUserMgmt = false
                Task { await logout() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出后需重新登录；本机字幕不受影响。")
        }
        .sheet(isPresented: $showAuthMgmt) { authMgmtSheet }
        }
    }

    // Next-next level: 授权管理 — per-user 改用户名/改密码, role,
    // authorization duration, delete; 新建用户 below. Own 修改密码/logout
    // stay in the previous level (用户管理 / 账号设置).
    private var authMgmtSheet: some View {
        NavigationStack {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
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
                                        .font(.footnote).foregroundColor(.secondary)
                                }
                                Spacer()
                                Button("改用户名") { renameUserName = name; renameNewName = name }
                                    .font(.footnote).higTextTapTarget()
                                    .accessibilityLabel("改用户名，\(name)")
                                Button("改密码") { resetUserName = name; resetPassword = ""; resetConfirmPassword = "" }
                                    .font(.footnote).higTextTapTarget()
                                    .accessibilityLabel("改密码，\(name)")
                                if !legacy && name != meName {
                                    Button(role == "admin" ? "设为普通" : "设为管理员") {
                                        Task { await manageUser(action: "setRole", username: name, role: role == "admin" ? "user" : "admin") }
                                    }
                                    .font(.footnote).higTextTapTarget()
                                    .accessibilityLabel("\(role == "admin" ? "设为普通用户" : "设为管理员")，\(name)")
                                    Button(role: .destructive) {
                                        userToDelete = name; confirmDeleteUser = true
                                    } label: {
                                        Image(systemName: "trash").foregroundStyle(.red)
                                            .higIconTapTarget()
                                    }
                                    .accessibilityLabel("删除用户，\(name)")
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
                                            .font(.body).frame(minHeight: 44)
                                        }
                                        Button("保存授权") {
                                            let epoch = expiryEpoch(duration: expiryDuration[name] ?? "30",
                                                                    custom: expiryDate[name] ?? Date().addingTimeInterval(30 * 86400))
                                            Task { await manageUser(action: "setExpiry", username: name, expiry: epoch) }
                                        }
                                        .font(.body.weight(.semibold))
                                        .higTextTapTarget()
                                        .accessibilityLabel("保存授权，\(name)")
                                    }
                                }
                                .font(.body).frame(minHeight: 44)
                            }
                    }
                    Divider()
                }
                if !renameUserName.isEmpty {
                    HStack {
                        TextField("把 \(renameUserName) 改为（字母/数字/._-）", text: $renameNewName)
                            .autocapitalization(.none).disableAutocorrection(true)
                            .textContentType(.username)
                            .accessibilityLabel("新用户名")
                            .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                        Button("保存用户名") {
                            Task { await manageUser(action: "rename", username: renameUserName, newUsername: renameNewName.trimmingCharacters(in: .whitespaces)) }
                        }
                        .higTextTapTarget()
                    }
                    Text("改名后该用户需重新登录。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if !resetUserName.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        SecureField("给 \(resetUserName) 的新密码（至少 6 位）", text: $resetPassword)
                            .textContentType(.newPassword)
                            .accessibilityLabel("给 \(resetUserName) 的新密码，至少 6 位")
                            .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                        SecureField("再次填写新密码", text: $resetConfirmPassword)
                            .textContentType(.newPassword)
                            .accessibilityLabel("再次填写新密码")
                            .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                        if !resetConfirmPassword.isEmpty && resetConfirmPassword != resetPassword {
                            Text("两次填写的新密码不一致").font(.footnote.weight(.semibold)).foregroundColor(.primary)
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
                            .higTextTapTarget()
                        }
                    }
                }
                    Button("新建用户 ›") { showNewUser = true }
                        .font(.body.weight(.semibold))
                        .higTextTapTarget()
            }
            .padding(20)
        }
        .navigationTitle("授权管理")
        .yuankuPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { showAuthMgmt = false }
                    .higTextTapTarget()
            }
        }
        .sheet(isPresented: $showNewUser) { newUserSheet }
        .bottomConfirmationDialog("删除用户 \(userToDelete)？", isPresented: $confirmDeleteUser, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                Task { await manageUser(action: "delete", username: userToDelete) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("该账号将被永久删除，无法恢复，现有登录立即失效。")
        }
        }
    }


    // Next level under 授权管理: 新建用户 — add-user form only.
    private var newUserSheet: some View {
        NavigationStack {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !status.isEmpty {
                    Text(status).font(.footnote).foregroundColor(.secondary)
                }
                TextField("新用户名（字母/数字/._-）", text: $newUserName)
                    .autocapitalization(.none).disableAutocorrection(true)
                    .textContentType(.username)
                    .accessibilityLabel("新用户名")
                    .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                SecureField("新用户密码（至少 6 位）", text: $newUserPassword)
                    .textContentType(.newPassword)
                    .accessibilityLabel("新用户密码，至少 6 位")
                    .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                SecureField("再次填写新密码", text: $newUserConfirmPassword)
                    .textContentType(.newPassword)
                    .accessibilityLabel("再次填写新密码")
                    .padding(12).frame(minHeight: 44).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                if !newUserConfirmPassword.isEmpty && newUserConfirmPassword != newUserPassword {
                    Text("两次填写的新密码不一致").font(.footnote.weight(.semibold)).foregroundColor(.primary)
                }
                SettingsSegmentedControl(
                    options: [("user", "普通用户"),
                              ("admin", "管理员")],
                    selection: $newUserRole,
                    accessibilityLabel: "角色")
                if newUserRole != "admin" {
                    durationPicker($newUserDuration)
                    if newUserDuration == "custom" {
                        DatePicker("到期时间", selection: $newUserCustomDate)
                            .font(.body).frame(minHeight: 44)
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
                    }
                    .font(.body.weight(.semibold))
                    .higTextTapTarget()
                }
                Text("普通用户可浏览、播放、评分；管理功能仅管理员。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            .padding(20)
        }
        .navigationTitle("新建用户")
        .yuankuPageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { showNewUser = false }
                    .higTextTapTarget()
            }
        }
        }
    }

    /// Build 57 sub-fold row inside an expanded group
    /// （源库里的媒体来源 / 数据备份 / 如何用 Muse 操作）:
    /// semibold title + rotating chevron, tap to expand or
    /// collapse in place; callers animate.
    private func settingsSubFoldHeader(
        title: String, expanded: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundColor(.primary)
                Spacer()
                SettingsChevron(expanded: expanded)
            }
            .settingsRow()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(expanded ? "已展开" : "已收起")
        .accessibilityHint(expanded ? "点按收起" : "点按展开")
    }

    // MARK: JS bridge actions (same APIs as the web page)

    private func run(_ label: String, _ js: String, arguments: [String: Any] = [:],
                     quiet: Bool = false) async -> String? {
        busy = true; defer { busy = false }
        do {
            let out = try await bridge.eval(js, arguments: arguments)
            if !quiet { status = label + "完成" }  // never dump raw JSON into the UI
            return out
        } catch {
            if quiet {
                AppLog.write("settings", "background js failed label=\(label) error=\(error.localizedDescription)")
            } else {
                status = label + "失败：" + error.localizedDescription
            }
            return nil
        }
    }

    /// Pull-to-refresh (v7.1): re-reads server state
    /// with cache bypass — account, sources, latest backup
    /// and local cache usage. Overlapping
    /// triggers coalesce into at most one extra run.
    private func forceRefresh() async {
        if forceRefreshInFlight { forceRefreshPending = true; return }
        forceRefreshInFlight = true
        defer { forceRefreshInFlight = false }
        repeat {
            forceRefreshPending = false
            draft = serverURL
            persistentImages.start(serverURL: serverURL)
            persistentImages.refreshUsage()
            AppLog.write("settings", "pull refresh")
            await load()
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
        return JSON.stringify({u:u, s:s, b:b, us:us});
        """
        guard let out = await run("读取设置", js, quiet: true),
              let data = out.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { await loadAccountDirect(); return }
        let uEnv = root["u"] as? [String: Any]
        let userdata = (uEnv?["data"] as? [String: Any])?["userdata"] as? [String: Any]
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
        // Build 64: 资源库 tab hidden at launch -> no WKWebView,
        // bridge eval fails and me stayed empty though logged in.
        // Fall back to a direct /api/users fetch carrying the
        // WKWebView cookie store session.
        if meName.isEmpty { await loadAccountDirect() }
        // Maintenance / auth / offline are different states (§3.6, §9.4).
        if let err = Self.apiErrorText(uEnv) {
            status = err == "服务端无响应"
                ? "电脑离线：设置项已显示，开机登录后自动同步"
                : err
        } else {
            status = "设置已与网页同步读取"
        }
    }


    private func loadAccountDirect() async {
        guard let base = URL(string: serverURL), !serverURL.isEmpty else { return }
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        var req = URLRequest(url: base.appendingPathComponent("api/users"))
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 4
        for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let me = root["me"] as? [String: Any] else { return }
        meName = (me["username"] as? String) ?? meName
        meRole = (me["role"] as? String) ?? meRole
        meExpiresAt = (me["expiresAt"] as? NSNumber)?.doubleValue
        users = (root["users"] as? [[String: Any]]) ?? users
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

    private func finishBackupProgress(ok: Bool, stage: String = "备份完成") async {
        backupProgress = ok ? 1.0 : nil
        if ok {
            backupStageBase = stage
            backupStage = stage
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

    /// 备份 (v6.8): native URLSession with hard timeouts instead
    /// of the WKWebView JS fetch (no timeout -> infinite 90% when the
    /// network switched / server busy). Pre-checks the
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
            // Build 62: generating a backup stops here. It does
            // not download or restore/import anything automatically.
            await finishBackupProgress(ok: true, stage: "备份完成")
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
            await fail("备份失败：服务端超时无响应（可能在忙，或网络已切换），进度已停止，可重试")
        }
    }

    static func backupFileName(_ value: Any?) -> String? {
        guard let dict = value as? [String: Any] else { return nil }
        let latest = (dict["latest"] as? [String: Any]) ?? dict
        return latest["name"] as? String
    }

    /// Download latest backup zip to this phone (cookies from the
    /// logged-in web view), then offer the system save-location picker.
    private func downloadBackup() async {
        guard backupProgress == nil else { return }
        guard !backupName.isEmpty, let base = URL(string: serverURL),
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            status = "下载失败：还没有备份，先点「备份」"; return
        }
        // Protocol 0.1 §2/§8.4: query values percent-encoded.
        comps.path = "/api/backup/download"
        comps.queryItems = [URLQueryItem(name: "name", value: backupName)]
        guard let url = comps.url else {
            status = "下载失败：服务器地址无效"; return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let cookies = await bridge.webView?.configuration.websiteDataStore.httpCookieStore.allCookies(),
           !cookies.isEmpty {
            req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        let ticker = startBackupTicker(stage: "下载中…")
        defer { ticker.cancel() }
        do {
            let (tmp, resp) = try await URLSession.shared.download(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                ticker.cancel(); backupProgress = nil
                status = "下载失败：" + (code == 401 ? "未登录或授权已过期"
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
            status = "下载完成（\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))），请选择保存位置"
            AppLog.write("backup", "downloaded \(backupName) bytes=\(size)")
            ticker.cancel()
            backupProgress = nil
            showBackupMover = true
        } catch {
            ticker.cancel(); backupProgress = nil
            status = "下载失败：" + error.localizedDescription
        }
    }

    /// Build 60/62: restore a chosen local backup zip server-side.
    /// Server validates + snapshots current data first; only data
    /// files are restored, never server.py / index.html.
    private func restoreBackup(_ fileURL: URL) async {
        guard backupProgress == nil else { return }
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            status = "恢复失败：读不到所选文件"; return
        }
        guard var req = await backupRequest("api/backup/import", method: "POST", timeout: 180) else {
            status = "恢复失败：服务器地址无效"; return
        }
        req.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        let ticker = startBackupTicker(stage: "恢复中…")
        defer { ticker.cancel() }
        do {
            let (respData, resp) = try await URLSession.shared.upload(for: req, from: data)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let dict = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any]
            guard code == 200, (dict?["ok"] as? Bool) == true else {
                ticker.cancel(); backupProgress = nil
                status = "恢复失败：" + ((dict?["error"] as? String) ?? "服务器返回 \(code)")
                return
            }
            let n = (dict?["restored"] as? NSNumber)?.intValue ?? 0
            status = "恢复完成：恢复 \(n) 个文件，刷新资源库查看"
            AppLog.write("backup", "imported \(fileURL.lastPathComponent) files=\(n)")
            ticker.cancel()
            await finishBackupProgress(ok: true, stage: "恢复完成")
        } catch {
            ticker.cancel(); backupProgress = nil
            status = "恢复失败：" + error.localizedDescription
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
        NavigationStack {
            Form {
                Section(header: Text("源库服务器地址")) {
                    TextField("如 192.168.1.10:8765", text: $draft)
                        .keyboardType(.URL).autocapitalization(.none).disableAutocorrection(true)
                        .textContentType(.URL)
                        .accessibilityLabel("源库服务器地址")
                        .frame(minHeight: 44)
                }
                Section {
                    Button("清除") { draft = "" }
                        .higTextTapTarget()
                        .accessibilityLabel("清除服务器地址输入")
                }
            }
            .navigationTitle(title)
            .yuankuPageBackground()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.higTextTapTarget()
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { serverURL = Self.normalize(draft); onSave(); dismiss() }
                        .higTextTapTarget()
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
    // var (not let): album playlist items start as
    // yuanku-photo:// placeholders and the player
    // backfills the resolved file URL on first open.
    var url: URL
    var title: String
    /// Build 82 album swipe: PHAsset localIdentifier
    /// for album-grid items. Non-nil + yuanku-photo://
    /// url = not yet resolved; the player lazily
    /// requestAVAssets it on switch instead of the
    /// grid resolving hundreds of iCloud originals
    /// up front.
    var photoAssetID: String? = nil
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
    /// Build 57 影片详情 (web DATA.videos, read-only display):
    /// meta.code 番号 (only when the server matched metadata;
    /// never parsed out of the filename), file size / mtime
    /// (file date -- the server has no release-date field),
    /// pixel size, and userdata videoTags. All optional: a
    /// missing field is omitted in the detail panel, never
    /// invented. Non-server sources leave them empty.
    var code: String? = nil
    var fileSize: Int64 = 0
    var fileMtime: Int64 = 0
    var pixelWidth: Int = 0
    var pixelHeight: Int = 0
    var tags: [String] = []
    var id: String { url.absoluteString }
}

/// WKUserContentController retains its message handlers;
/// this weak proxy avoids retaining the coordinator (and
/// through it the whole view tree) for the web view's life.
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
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
    /// Explicit reload identity: only a new token (save / retry)
    /// or a serverURL change reloads the kept-alive web view.
    let reloadToken: UUID
    func makeCoordinator() -> Coordinator {
        // Reuse the kept-alive coordinator so its message
        // handlers / delegate stay valid across remakes.
        if let cached = bridge.cachedCoordinator {
            cached.parent = self
            return cached
        }
        let coordinator = Coordinator(self)
        bridge.cachedCoordinator = coordinator
        return coordinator
    }
    func makeUIView(context: Context) -> WKWebView {
        // Build 42 keep-alive: tab switches / representable
        // remakes return the same WKWebView (no reload, no
        // white flash); only an explicit reload token or a
        // server change loads fresh, with the themed
        // background already in place.
        if let wv = bridge.cachedWebView {
            context.coordinator.parent = self
            wv.navigationDelegate = context.coordinator
            applyTheme(to: wv)
            bridge.webView = wv
            if bridge.cachedServerURL != serverURL
                || bridge.cachedReloadToken != reloadToken {
                bridge.cachedServerURL = serverURL
                bridge.cachedReloadToken = reloadToken
                if let url = URL(string: serverURL) {
                    wv.load(URLRequest(url: url))
                }
            }
            return wv
        }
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
          var css = '#settingsBtn{display:none !important;}'
            + 'html{background:#101014;}'
            + 'html[data-theme="light"]{background:#f4f5f7;}';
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
        // 「字幕」 badge on list cards whose video already has a
        // pregenerated track ON THIS iPhone (build 31). The
        // server cannot know (tracks are local-only and the App
        // never uploads the list), so the App injects this:
        // the page posts the rels it rendered, native answers
        // which have a local track, JS marks those cards.
        // Browser use of the web page is untouched.
        let subtitleBadgeJS = """
        (function(){
          if (window.__yuankuSubtitleBadgeInstalled) return;
          window.__yuankuSubtitleBadgeInstalled = true;
          var known = {};    // rel -> true/false
          var pending = {};  // rel -> true (asked, awaiting answer)
          var timer = null;
          function injectCSS(){
            if (document.getElementById('yuanku-sub-badge-css')) return;
            var s = document.createElement('style');
            s.id = 'yuanku-sub-badge-css';
            s.textContent = '.yuanku-sub-badge{background:#1565c0;color:#fff;'
              + 'border-radius:5px;padding:1px 6px;font-weight:700;font-size:11px;cursor:pointer;}'
              + '.yuanku-sub-badge.yuanku-sub-high{background:linear-gradient(135deg,#f6c453,#d48806);'
              + 'color:#3a2400;box-shadow:0 0 0 1px rgba(212,136,6,.55);}';
            (document.head || document.documentElement).appendChild(s);
          }
          function apply(){
            var links = document.querySelectorAll('a[data-video-rel]');
            for (var i = 0; i < links.length; i++) {
              var rel = links[i].dataset.videoRel;
              if (!(rel in known)) continue;
              var card = links[i].closest('.vitem') || links[i].parentElement;
              if (!card) continue;
              var meta = card.querySelector('.vmeta');
              if (!meta) continue;
              var badge = meta.querySelector('.yuanku-sub-badge');
              if (known[rel] && !badge) {
                badge = document.createElement('span');
                meta.insertBefore(badge, meta.firstChild);
              } else if (!known[rel] && badge) {
                badge.remove(); badge = null;
              }
              if (badge) {
                var high = known[rel] === 2;
                var cls = 'yuanku-sub-badge' + (high ? ' yuanku-sub-high' : '');
                if (badge.className !== cls) badge.className = cls;
                var txt = high ? '高精字幕' : '字幕';
                if (badge.textContent !== txt) badge.textContent = txt;
                badge.title = '点击播放';
              }
            }
          }
          function scan(){
            injectCSS();
            var links = document.querySelectorAll('a[data-video-rel]');
            if (!links.length) return;
            var ask = [];
            for (var i = 0; i < links.length; i++) {
              var rel = links[i].dataset.videoRel;
              if (rel && !(rel in known) && !pending[rel]) {
                pending[rel] = true;
                ask.push(rel);
              }
            }
            apply();
            if (ask.length && window.webkit && window.webkit.messageHandlers
                && window.webkit.messageHandlers.yuankuSubtitleBadge) {
              window.webkit.messageHandlers.yuankuSubtitleBadge.postMessage(ask);
            }
          }
          function schedule(){
            if (timer) return;
            timer = setTimeout(function(){ timer = null; scan(); }, 150);
          }
          window.__yuankuSubtitleBadgeResult = function(checked, matched, high){
            var hit = {}, hi = {};
            (matched || []).forEach(function(r){ hit[r] = true; });
            (high || []).forEach(function(r){ hi[r] = true; });
            (checked || []).forEach(function(r){
              known[r] = hi[r] ? 2 : (hit[r] ? 1 : 0);
              delete pending[r];
            });
            apply();
          };
          window.__yuankuRefreshSubtitleBadges = function(){
            known = {}; pending = {};
            schedule();
          };
          document.addEventListener('DOMContentLoaded', schedule);
          new MutationObserver(schedule).observe(
            document.documentElement, {childList:true, subtree:true});
          schedule();
        })();
        """
        cfg.userContentController.addUserScript(
            WKUserScript(source: subtitleBadgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        cfg.userContentController.add(
            WeakScriptMessageHandler(context.coordinator),
            name: "yuankuSubtitleBadge")
        // Resolution gold badge (build 57, Scott 2026-12-24
        // 「4k 以上不管什么 都给4k金标」): the web page's
        // resBadge renders every resolution as the same
        // accent-yellow .badge, and its resTag ladder is
        // height-only, so cropped 4K (3840x1600) shows as
        // a plain "2K". Shell-only injection, layout
        // untouched -- badge colour/text only:
        //   * 4K-and-above (long side >= 3840 or short
        //     side >= 2160; 8K >= 7680 / >= 4320), HDR or
        //     SDR, any codec/source: gold shimmer badge,
        //     relabelled 4K/8K when resTag said less, and
        //     the .vmeta "3840x1600 2K" label corrected
        //     to 4K in gold text.
        //   * Below 4K: plain white/grey badge (page
        //     --card2/--muted/--line, so light and dark
        //     both read), label unchanged.
        // Same thresholds as ResolutionLabel in
        // LiveTranslate.swift -- keep them in sync.
        // Browser use of the web page is untouched; a
        // server-side resTag fix would supersede this.
        let resolutionGoldJS = #"""
        (function(){
          if (window.__yuankuResGoldInstalled) return;
          window.__yuankuResGoldInstalled = true;
          var timer = null, cachedSrc = null, byRel = {};
          function injectCSS(){
            if (document.getElementById('yuanku-res-gold-css')) return;
            var s = document.createElement('style');
            s.id = 'yuanku-res-gold-css';
            s.textContent =
              '.badge{background:var(--card2);color:var(--muted);'
              + 'box-shadow:inset 0 0 0 1px var(--line);}'
              + '.badge.yuanku-gold-4k{color:#3a2400;'
              + 'background:linear-gradient(110deg,#b7791f,#d48806 25%,'
              + '#f6c453 45%,#fff2b0 55%,#f6c453 65%,#d48806 85%,#b7791f);'
              + 'background-size:200% 100%;'
              + 'box-shadow:0 0 0 1px rgba(212,136,6,.65),'
              + '0 0 3px rgba(246,196,83,.28);'
              + 'animation:yuanku-gold-flow 2.8s linear infinite;}'
              + '.yuanku-gold-text{font-weight:700;color:#b7791f;'
              + 'background:linear-gradient(110deg,#b7791f,#d48806 30%,'
              + '#f6c453 50%,#d48806 70%,#b7791f);'
              + 'background-size:200% 100%;'
              + '-webkit-background-clip:text;background-clip:text;'
              + '-webkit-text-fill-color:transparent;'
              + 'animation:yuanku-gold-flow 2.8s linear infinite;}'
              + '@keyframes yuanku-gold-flow{'
              + 'from{background-position:200% 0;}'
              + 'to{background-position:-100% 0;}}'
              + '@media (prefers-reduced-motion: reduce){'
              + '.badge.yuanku-gold-4k,.yuanku-gold-text{animation:none;}}';
            (document.head || document.documentElement).appendChild(s);
          }
          function labelFor(w, h){
            var dims = [w, h].filter(function(n){ return n > 0; });
            if (!dims.length) return '';
            var long = Math.max.apply(null, dims);
            var short = Math.min.apply(null, dims);
            if (long >= 7680 || short >= 4320) return '8K';
            if (long >= 3840 || short >= 2160) return '4K';
            if (long >= 2560 || short >= 1440) return '2K';
            if (long >= 1920 || short >= 1080) return '1080p';
            if (long >= 1280 || short >= 720) return '720p';
            if (long >= 854 || short >= 480) return '480p';
            return short + 'p';
          }
          function isGold(t){ return t === '4K' || t === '8K'; }
          function videoMap(){
            var videos = null;
            try { videos = DATA.videos || null; } catch(e){}
            if (!videos) return {};
            if (cachedSrc !== videos) {
              cachedSrc = videos; byRel = {};
              for (var i = 0; i < videos.length; i++) {
                if (videos[i] && videos[i].rel) byRel[videos[i].rel] = videos[i];
              }
            }
            return byRel;
          }
          function setGold(el, cls, on){
            if (el.classList.contains(cls) !== on) {
              el.classList.toggle(cls, on);
            }
          }
          function apply(){
            injectCSS();
            var map = videoMap();
            var links = document.querySelectorAll('a[data-video-rel]');
            var seen = [];
            for (var i = 0; i < links.length; i++) {
              var v = map[links[i].dataset.videoRel];
              var label = v ? labelFor(v.width || 0, v.height || 0) : '';
              var badge = links[i].querySelector('.badge');
              if (badge) {
                seen.push(badge);
                if (label && badge.textContent !== label) {
                  badge.textContent = label;
                }
                setGold(badge, 'yuanku-gold-4k',
                        isGold(label || badge.textContent));
              }
              if (!label) continue;
              var card = links[i].closest('.vitem')
                || links[i].parentElement;
              var meta = card && card.querySelector('.vmeta');
              if (!meta) continue;
              var spans = meta.querySelectorAll('span');
              for (var j = 0; j < spans.length; j++) {
                var m = spans[j].textContent
                  .match(/^(\d+)×(\d+)\s+(\S+)$/);
                if (!m) continue;
                var want = m[1] + '×' + m[2] + ' ' + label;
                if (spans[j].textContent !== want) {
                  spans[j].textContent = want;
                }
                setGold(spans[j], 'yuanku-gold-text', isGold(label));
              }
            }
            // Any .badge outside a video link: judge by its
            // own text (4K/8K gold, the rest plain via CSS).
            var all = document.querySelectorAll('.badge');
            for (var k = 0; k < all.length; k++) {
              if (seen.indexOf(all[k]) >= 0) continue;
              setGold(all[k], 'yuanku-gold-4k',
                      isGold(all[k].textContent));
            }
          }
          function schedule(){
            if (timer) return;
            timer = setTimeout(function(){ timer = null; apply(); }, 150);
          }
          document.addEventListener('DOMContentLoaded', schedule);
          new MutationObserver(schedule).observe(
            document.documentElement, {childList:true, subtree:true});
          schedule();
        })();
        """#
        cfg.userContentController.addUserScript(
            WKUserScript(source: resolutionGoldJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        // Batch pregeneration (build 38): the list multi-select
        // posts [{rel,url,title,region}]; native queues them.
        cfg.userContentController.add(
            WeakScriptMessageHandler(context.coordinator),
            name: "yuankuBatchPregen")
        // Build 49 downloads: single (card long-press menu /
        // 修改弹窗 button, injected below) and batch (the
        // multi-select bar's 下载 button in the page script,
        // shell-gated like yuankuBatchPregen) post
        // [{rel,url,title,region,size}] here.
        cfg.userContentController.add(
            WeakScriptMessageHandler(context.coordinator),
            name: "yuankuDownload")
        let downloadJS = #"""
        (function(){
          if (window.__yuankuDownloadInstalled) return;
          window.__yuankuDownloadInstalled = true;
          function handler(){
            return window.webkit && window.webkit.messageHandlers
              && window.webkit.messageHandlers.yuankuDownload;
          }
          function fmtSize(n){
            if (!n) return '大小未知';
            var u = ['B','KB','MB','GB'], i = 0;
            while (n >= 1024 && i < 3) { n /= 1024; i++; }
            return n.toFixed(i ? 1 : 0) + ' ' + u[i];
          }
          function itemOf(card){
            var link = card.querySelector('a[data-video-rel]');
            if (!link) return null;
            var rel = link.dataset.videoRel, v = null, region = '';
            try { v = (DATA.videos || []).find(function(x){ return x.rel === rel; }); } catch(e){}
            try { region = videoRegion(v); } catch(e){}
            if (region !== 'asia' && region !== 'west') region = '';
            return { rel: rel, url: link.href,
                     title: (v && v.name) || link.textContent.trim(),
                     region: region, size: (v && v.size) || 0 };
          }
          // Build 73 (Scott 2026-12-25 long-press download):
          // window.confirm never shows in WKWebView without a
          // WKUIDelegate (it silently returns false), so the
          // build-49 download confirm always cancelled. Use an
          // in-page sheet instead -- this also fixes batch and
          // edit-modal downloads.
          function toast(msg){
            var old = document.getElementById('yuanku-dl-toast');
            if (old) old.remove();
            var t = document.createElement('div');
            t.id = 'yuanku-dl-toast';
            t.textContent = msg;
            t.style.cssText = 'position:fixed;left:50%;transform:translateX(-50%);'
              + 'bottom:calc(120px + env(safe-area-inset-bottom));z-index:10001;'
              + 'background:rgba(0,0,0,.85);color:#fff;padding:11px 18px;'
              + 'border-radius:999px;font-size:14px;max-width:88vw;'
              + 'white-space:nowrap;overflow:hidden;text-overflow:ellipsis';
            document.body.appendChild(t);
            setTimeout(function(){ t.remove(); }, 3200);
          }
          window.__yuankuDownloadToast = toast;
          function confirmDownload(items){
            if (!items.length || !handler()) return;
            var total = items.reduce(function(a, it){ return a + (it.size || 0); }, 0);
            var title = items.length === 1
              ? '下载视频到本机？' : '下载已选 ' + items.length + ' 部到本机？';
            var detail = items.length === 1
              ? items[0].title + '\n' + fmtSize(total)
              : '总大小 ' + fmtSize(total);
            var ov = document.createElement('div');
            ov.style.cssText = 'position:fixed;inset:0;background:rgba(0,0,0,.6);'
              + 'z-index:10000;display:flex;align-items:center;'
              + 'justify-content:center;padding:24px';
            ov.innerHTML = '<div style="background:var(--card,#1c1c1e);color:var(--text,#fff);'
              + 'border-radius:16px;padding:20px;max-width:420px;width:100%">'
              + '<div style="font-weight:700;font-size:17px;margin-bottom:10px"></div>'
              + '<div style="opacity:.85;word-break:break-all;white-space:pre-line;margin-bottom:8px"></div>'
              + '<div style="opacity:.65;font-size:13px;margin-bottom:18px">'
              + '下完在「文件 · 下载到本机」离线播放，任务在「任务」页看进度。</div>'
              + '<div style="display:flex;gap:10px;justify-content:flex-end">'
              + '<button data-x style="padding:10px 18px;border-radius:10px">取消</button>'
              + '<button data-ok style="padding:10px 18px;border-radius:10px;'
              + 'background:var(--accent,#f5b301);color:#111;border:0;font-weight:700">下载</button>'
              + '</div></div>';
            ov.querySelector('div div:nth-child(1)').textContent = title;
            ov.querySelector('div div:nth-child(2)').textContent = detail;
            document.body.appendChild(ov);
            var xBtn = ov.querySelector('[data-x]');
            var okBtn = ov.querySelector('[data-ok]');
            xBtn.innerHTML = icon('cancel') + '<span>取消</span>';
            okBtn.innerHTML = icon('download') + '<span>下载</span>';
            [xBtn, okBtn].forEach(function(b){
              b.style.display = 'inline-flex';
              b.style.alignItems = 'center';
              b.style.gap = '7px';
            });
            xBtn.onclick = function(){ ov.remove(); };
            ov.onclick = function(ev){ if (ev.target === ov) ov.remove(); };
            okBtn.onclick = function(){
              ov.remove();
              handler().postMessage(items);
            };
          }
          window.__yuankuConfirmDownload = confirmDownload;
          // Long-press a card: action menu with 下载视频.
          // Build 73 fixes: tolerate small finger drift (any
          // touchmove used to cancel), and swallow the click
          // fired on release (it played the video and closed
          // the menu). Download state comes from native via
          // window.__yuankuDownloadState {rel: completed|active}.
          var pressTimer = null, pressX = 0, pressY = 0;
          var suppressClickUntil = 0;
          var style = document.createElement('style');
          style.textContent = '.vitem{-webkit-touch-callout:none}'
            + '.vitem img{-webkit-user-drag:none}';
          document.head.appendChild(style);
          function closeMenu(){
            var m = document.getElementById('yuanku-dl-menu');
            if (m) m.remove();
          }
          // Build 73 icon style (Scott 2026-12-25): linear
          // SVG matching the App's SF Symbols -- 20px,
          // currentColor stroke, round caps/joins, no emoji
          // or text glyphs (the old download/check glyphs
          // rendered in a different typeface/weight).
          function icon(name){
            var paths = {
              download: '<path d="M12 3v10"/><path d="m7.5 9.5 4.5 4.5 4.5-4.5"/>'
                + '<path d="M4 16.5V19a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2.5"/>',
              check: '<circle cx="12" cy="12" r="8.5"/><path d="m8.2 12.4 2.6 2.6 5-5.4"/>',
              progress: '<circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/>',
              detail: '<circle cx="12" cy="12" r="8.5"/><path d="M12 11v5"/><path d="M12 7.6h.01"/>',
              cancel: '<path d="m6 6 12 12M18 6 6 18"/>'
            };
            return '<svg width="20" height="20" viewBox="0 0 24 24" fill="none"'
              + ' stroke="currentColor" stroke-width="1.8"'
              + ' stroke-linecap="round" stroke-linejoin="round"'
              + ' aria-hidden="true" style="flex:0 0 auto">'
              + paths[name] + '</svg>';
          }
          function menuBtn(iconName, label, fn, disabled){
            var b = document.createElement('button');
            b.type = 'button';
            b.innerHTML = icon(iconName)
              + '<span></span>';
            b.querySelector('span').textContent = label;
            b.disabled = !!disabled;
            b.style.cssText = 'display:flex;align-items:center;gap:10px;'
              + 'width:100%;text-align:left;'
              + 'padding:13px 12px;border:0;background:none;color:inherit;'
              + 'font-size:15px;cursor:pointer;'
              + (disabled ? 'opacity:.45' : '');
            if (!disabled) b.onclick = function(){ closeMenu(); fn(); };
            return b;
          }
          function openMenu(card, x, y){
            closeMenu();
            var item = itemOf(card);
            if (!item) return;
            if (navigator.vibrate) navigator.vibrate(10);
            var state = (window.__yuankuDownloadState || {})[item.rel] || '';
            var m = document.createElement('div');
            m.id = 'yuanku-dl-menu';
            m.style.cssText = 'position:fixed;z-index:9999;width:240px;'
              + 'background:var(--card,#1c1c1e);color:var(--text,#fff);'
              + 'border:1px solid var(--line,#333);border-radius:14px;'
              + 'box-shadow:0 10px 32px rgba(0,0,0,.4);padding:6px;'
              + 'left:' + Math.max(8, Math.min(x, innerWidth - 256)) + 'px;'
              + 'top:' + Math.max(8, Math.min(y, innerHeight - 230)) + 'px';
            var head = document.createElement('div');
            head.textContent = item.title;
            head.style.cssText = 'padding:9px 12px 4px;font-size:13px;'
              + 'opacity:.65;white-space:nowrap;overflow:hidden;'
              + 'text-overflow:ellipsis';
            m.appendChild(head);
            if (state === 'completed') {
              m.appendChild(menuBtn('check', '已下载到本机', null, true));
            } else if (state === 'active') {
              m.appendChild(menuBtn('progress', '下载中 · 任务页看进度', null, true));
            } else {
              m.appendChild(menuBtn('download',
                '下载视频（' + fmtSize(item.size) + '）',
                function(){ confirmDownload([item]); }));
            }
            m.appendChild(menuBtn('detail', '查看详情', function(){
              location.hash = 'video=' + encodeURIComponent(item.rel);
            }));
            m.appendChild(menuBtn('cancel', '取消', function(){}));
            document.body.appendChild(m);
            setTimeout(function(){
              document.addEventListener('click', function(ev){
                if (!m.contains(ev.target)) closeMenu();
              }, {once:true});
            }, 50);
          }
          document.addEventListener('touchstart', function(e){
            var card = e.target.closest && e.target.closest('.vitem');
            if (!card || e.target.closest('button,input,select,textarea,.vstars')) return;
            if (document.querySelector('.vitem.batch-sel')) return;
            var t = e.touches[0];
            pressX = t.clientX; pressY = t.clientY;
            pressTimer = setTimeout(function(){
              pressTimer = null;
              suppressClickUntil = Date.now() + 900;
              openMenu(card, pressX, pressY);
            }, 500);
          }, {passive:true});
          document.addEventListener('touchmove', function(e){
            if (!pressTimer) return;
            var t = e.touches[0];
            if (Math.abs(t.clientX - pressX) > 14
                || Math.abs(t.clientY - pressY) > 14) {
              clearTimeout(pressTimer); pressTimer = null;
            }
          }, {passive:true});
          ['touchend','touchcancel'].forEach(function(ev){
            document.addEventListener(ev, function(){
              if (pressTimer) { clearTimeout(pressTimer); pressTimer = null; }
            }, {passive:true});
          });
          // Swallow the release click after a long press so it
          // neither plays the video nor closes the menu.
          document.addEventListener('click', function(e){
            if (Date.now() < suppressClickUntil
                && !e.target.closest('#yuanku-dl-menu')) {
              e.preventDefault();
              e.stopPropagation();
              suppressClickUntil = 0;
            }
          }, true);
          document.addEventListener('contextmenu', function(e){
            var card = e.target.closest && e.target.closest('.vitem');
            if (!card) return;
            e.preventDefault();
            suppressClickUntil = Date.now() + 900;
            openMenu(card, e.clientX, e.clientY);
          });
          // 修改弹窗: add a 下载到本机 button beside the cover
          // actions when the modal opens (rel from its title /
          // cover img), shell-only injection.
          var lastEditRel = '';
          document.addEventListener('click', function(e){
            var b = e.target.closest && e.target.closest('[data-edit-rel]');
            if (b) lastEditRel = b.dataset.editRel;
          }, true);
          function decorateEditModal(){
            var modal = document.getElementById('videoEditModal');
            if (!modal || modal.querySelector('.yuanku-dl-btn')) return;
            var rel = lastEditRel;
            if (!rel) return;
            var v = null, region = '';
            try { v = (DATA.videos || []).find(function(x){ return x.rel === rel; }); } catch(e){}
            try { region = videoRegion(v); } catch(e){}
            if (region !== 'asia' && region !== 'west') region = '';
            var btn = document.createElement('button');
            btn.type = 'button';
            btn.className = 'yuanku-dl-btn';
            btn.innerHTML = icon('download') + '<span>下载到本机</span>';
            btn.style.cssText = 'display:inline-flex;align-items:center;gap:8px;'
              + 'margin:10px 0;padding:10px 16px;'
              + 'border-radius:10px;border:1px solid var(--line,#333);'
              + 'background:var(--card,#1c1c1e);color:var(--text,#fff);'
              + 'font-size:14px;font-weight:700;cursor:pointer';
            btn.onclick = function(){
              var link = document.querySelector(
                'a[data-video-rel="' + CSS.escape(rel) + '"]');
              confirmDownload([{ rel: rel,
                url: link ? link.href
                  : new URL('../' + rel.split('/').map(encodeURIComponent).join('/'),
                            location.href).href,
                title: (v && v.name) || rel, region: region,
                size: (v && v.size) || 0 }]);
            };
            var anchor = modal.querySelector('#veCover')
              || modal.querySelector('label') || modal;
            anchor.parentNode.insertBefore(btn, anchor.nextSibling);
          }
          var decorTimer = null;
          new MutationObserver(function(){
            if (decorTimer) return;
            decorTimer = setTimeout(function(){
              decorTimer = null;
              try { decorateEditModal(); } catch(e){}
            }, 150);
          }).observe(document.documentElement,
                     {childList:true, subtree:true});
        })();
        """#
        cfg.userContentController.addUserScript(
            WKUserScript(source: downloadJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        // Build 43 persistent image cache in the web list,
        // build 104 cover originals: list cover <img>s (the
        // page still emits /api/thumb?type=cover&w=480 URLs)
        // are intercepted before that thumbnail is downloaded
        // -- src setter / setAttribute override plus an
        // immediate MutationObserver scan that swaps in a
        // placeholder, aborting any parser-started thumb
        // fetch -- and are served the server cover ORIGINAL
        // from the on-device cache (yuanku-cache://), scaled
        // down by the page CSS. A cache miss keeps the
        // placeholder (weak links never block the list) while
        // ensureForWeb downloads /api/cover in the background;
        // the result swaps in when it lands. If that download
        // fails, the fallback is the /api/cover original URL
        // itself, never the 480 thumb. The cover key carries
        // the sha8 version (rel#<sha8> from v= / rel#), so a
        // replaced cover misses the old entry. Actor photos
        // keep the build 43 behaviour exactly (w=240 thumb,
        // original URL stays on a miss, late swap).
        // Only list images: lightbox/viewer/modal images
        // and wide (>420pt) images are never rewritten, so
        // the original-image lightbox and login cookies are
        // untouched. The server page itself is unchanged;
        // this exists only inside the App web view.
        let imageCacheJS = #"""
        (function(){
          if (window.__yuankuImageCacheInstalled) return;
          window.__yuankuImageCacheInstalled = true;
          var hits = {};    // kind\nkey -> yuanku-cache:// url
          var pending = {}; // kind\nkey -> [img] awaiting native
          var asked = {};   // kind\nkey -> true (message sent)
          var dead = {};    // ensure failed / cache load failed
          var timer = null;
          var lastScan = 0;
          var PLACEHOLDER = 'data:image/gif;base64,'
            + 'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';
          // Build 104: stop the 480 thumb at the source. Any
          // JS-assigned cover-thumb src becomes the placeholder
          // (original URL stashed for scan) so no thumbnail
          // request is ever issued; parser-inserted <img>s
          // (innerHTML) bypass this and are placeholder-swapped
          // by the immediate observer scan, aborting the fetch.
          function isCoverThumb(raw){
            try {
              var u = new URL(raw, location.href);
              return u.pathname.indexOf('/api/thumb') >= 0
                && u.searchParams.get('type') === 'cover';
            } catch (e) { return false; }
          }
          function stashPlaceholder(img, raw){
            img.dataset.ykOrig = new URL(raw, location.href).href;
            img.removeAttribute('onerror');
            img.onerror = null;
            img.dataset.ykPlaceholder = '1';
          }
          try {
            var srcDesc = Object.getOwnPropertyDescriptor(
              HTMLImageElement.prototype, 'src');
            if (srcDesc && srcDesc.set && srcDesc.configurable) {
              Object.defineProperty(HTMLImageElement.prototype, 'src', {
                configurable: true, enumerable: srcDesc.enumerable,
                get: srcDesc.get,
                set: function(v){
                  if (isCoverThumb(v)) {
                    stashPlaceholder(this, v);
                    srcDesc.set.call(this, PLACEHOLDER);
                    schedule();
                  } else {
                    srcDesc.set.call(this, v);
                  }
                }
              });
            }
            var origSetAttr = Element.prototype.setAttribute;
            Element.prototype.setAttribute = function(name, value){
              if (this.tagName === 'IMG'
                  && String(name).toLowerCase() === 'src'
                  && isCoverThumb(value)) {
                stashPlaceholder(this, value);
                origSetAttr.call(this, 'src', PLACEHOLDER);
                schedule();
                return;
              }
              return origSetAttr.call(this, name, value);
            };
          } catch (e) {}
          function coverOriginalUrl(key){
            var m = String(key).match(/^(.*)#([0-9a-f]{8,64})$/);
            return '/api/cover?rel=' + encodeURIComponent(key)
              + (m ? '&v=' + m[2] : '');
          }
          function applyFallback(img){
            // Ensure failed: load the /api/cover original
            // directly (still never the 480 thumb). A failure
            // here removes the img, as the page's own onerror
            // would have.
            delete img.dataset.ykPlaceholder;
            img.onerror = function(){ img.remove(); };
            if (img.dataset.ykFallback) img.src = img.dataset.ykFallback;
          }
          // Build 49: actor-photo version (?v=/?t=, or a
          // version already inside the file value) is part
          // of the cache key, so a same-name photo replace
          // misses the old entry instead of showing stale
          // for 24h. Build 104: covers likewise -- the sha8
          // from v= (thumb URL) or rel#<sha8> (/api/cover URL)
          // is part of the cover key.
          function coverKey(rel, u){
            var v = u.searchParams.get('v') || '';
            var m = String(rel).match(/^(.*)#([0-9a-fA-F]{8,64})$/);
            var base = m ? m[1] : rel;
            if (!v && m) v = m[2];
            return v ? base + '#' + v.toLowerCase() : base;
          }
          function photoKey(file, u){
            var v = u.searchParams.get('v') || u.searchParams.get('t') || '';
            var q = file.indexOf('?');
            if (q >= 0) {
              var inner = new URLSearchParams(file.slice(q + 1));
              v = v || inner.get('v') || inner.get('t') || '';
              file = file.slice(0, q);
            }
            return v ? file + '#' + v : file;
          }
          function parse(raw){
            if (!raw) return null;
            var u;
            try { u = new URL(raw, location.href); } catch (e) { return null; }
            if (u.protocol === 'yuanku-cache:' || u.protocol === 'data:'
                || u.protocol === 'blob:') return null;
            var w = parseInt(u.searchParams.get('w') || '', 10);
            var p = u.pathname;
            if (p.indexOf('/api/thumb') >= 0) {
              var type = u.searchParams.get('type');
              // Build 104: any cover thumb width is intercepted
              // (the cached file is the original either way);
              // large views are excluded by isLargeView.
              if (type === 'cover') {
                var rel = u.searchParams.get('rel');
                if (rel) return {kind:'cover', key:coverKey(rel, u)};
              }
              if (type === 'photo' || type === 'actorPhoto') {
                var f = u.searchParams.get('file');
                if (f && !(w > 240)) return {kind:'photo', key:photoKey(f, u)};
              }
              // No/unknown type: infer from the parameter.
              var rel0 = u.searchParams.get('rel');
              if (rel0) return {kind:'cover', key:coverKey(rel0, u)};
              var f0 = u.searchParams.get('file');
              if (f0 && !(w > 240)) return {kind:'photo', key:photoKey(f0, u)};
              return null;
            }
            if (p.indexOf('/api/cover') >= 0) {
              var rel2 = u.searchParams.get('rel');
              if (rel2) return {kind:'cover', key:coverKey(rel2, u)};
              // Path form /api/cover/<rel>: a wrong guess only
              // costs one ensure 404, then the original loads.
              var rest = p.slice(p.indexOf('/api/cover') + 10)
                .replace(/^\/+/, '');
              if (rest) {
                try { rest = decodeURIComponent(rest); } catch (e) {}
                return {kind:'cover', key:coverKey(rest, u)};
              }
              return null;
            }
            if (p.indexOf('/api/photo') >= 0) {
              var f2 = u.searchParams.get('file');
              if (f2 && !(w > 240)) return {kind:'photo', key:photoKey(f2, u)};
              return null;
            }
            var m = p.match(/\/photos\/([^\/]+\.(?:jpg|jpeg|png|webp))$/i);
            if (m && !(w > 240)) {
              var name = m[1];
              try { name = decodeURIComponent(name); } catch (e) {}
              return {kind:'photo', key:photoKey('photos/' + name, u)};
            }
            return null;
          }
          function isLargeView(img){
            if (/(lightbox|viewer|fullscreen|full-image|original|zoom)/i
                .test((img.id || '') + ' ' + (img.className || ''))) return true;
            if (img.closest && img.closest(
                '#lightbox,.lightbox,[id*="lightbox" i],[class*="lightbox" i],'
                + '[class*="viewer" i],[id*="viewer" i],[class*="modal" i],'
                + '[class*="fullscreen" i]')) return true;
            var r = img.getBoundingClientRect
              ? img.getBoundingClientRect() : null;
            return !!(r && r.width > 420);
          }
          function swap(img, url){
            if (!img.dataset.ykErr) {
              img.dataset.ykErr = '1';
              img.addEventListener('error', function(){
                // Cache file evicted between check and load:
                // fall back once (cover: /api/cover original,
                // never the 480 thumb; photo: its thumb URL),
                // and do not swap this image again on this page.
                if (img.src.indexOf('yuanku-cache:') === 0
                    && (img.dataset.ykFallback || img.dataset.ykOrig)) {
                  var id = img.dataset.ykId;
                  if (id) { dead[id] = true; delete hits[id]; }
                  applyFallback(img);
                }
              });
            }
            delete img.dataset.ykPlaceholder;
            if (img.hasAttribute('srcset')) img.removeAttribute('srcset');
            if (img.hasAttribute('sizes')) img.removeAttribute('sizes');
            delete img.dataset.ykFor;
            img.src = url;
          }
          function candidate(img){
            var raw = img.currentSrc || img.src || '';
            var c = parse(raw);
            if (c) return {info:c, raw:raw};
            // Build 104: src already placeholder-swapped by
            // the setter override; the stashed thumb URL is
            // the identity (it is never loaded).
            if (raw === PLACEHOLDER && img.dataset.ykOrig) {
              c = parse(img.dataset.ykOrig);
              if (c) return {info:c, raw:img.dataset.ykOrig};
            }
            var lazy = img.getAttribute('data-src')
              || img.getAttribute('data-original') || '';
            c = parse(lazy);
            if (c) return {info:c, raw:new URL(lazy, location.href).href};
            var ss = img.getAttribute('srcset') || '';
            if (ss) {
              var first = ss.split(',')[0].trim().split(/\s+/)[0];
              c = parse(first);
              if (c) return {info:c, raw:new URL(first, location.href).href};
            }
            return null;
          }
          function scan(){
            var imgs = document.querySelectorAll('img');
            var ask = [], askSeen = {};
            for (var i = 0; i < imgs.length; i++) {
              var img = imgs[i];
              if (img.src && img.src.indexOf('yuanku-cache:') === 0) continue;
              if (isLargeView(img)) continue;
              var cand = candidate(img);
              if (!cand) continue;
              var id = cand.info.kind + '\n' + cand.info.key;
              if (img.dataset.ykFor === id + '|' + cand.raw) continue;
              img.dataset.ykFor = id + '|' + cand.raw;
              img.dataset.ykId = id;
              img.dataset.ykOrig = cand.raw;
              img.dataset.ykFallback = cand.info.kind === 'cover'
                ? coverOriginalUrl(cand.info.key) : cand.raw;
              if (hits[id]) { swap(img, hits[id]); continue; }
              if (dead[id]) {
                if (cand.info.kind === 'cover') applyFallback(img);
                continue;
              }
              if (cand.info.kind === 'cover') {
                // Placeholder first, original downloads in the
                // background: the list never waits on a weak
                // link, and replacing src aborts any thumb
                // fetch the parser already started. The page's
                // onerror="this.remove()" must not fire for
                // the placeholder/aborted thumb.
                img.removeAttribute('onerror');
                img.onerror = null;
                if (img.src !== PLACEHOLDER) {
                  img.dataset.ykPlaceholder = '1';
                  img.src = PLACEHOLDER;
                }
              }
              (pending[id] = pending[id] || []).push(img);
              if (!asked[id] && !askSeen[id]) {
                askSeen[id] = true;
                ask.push({kind:cand.info.kind, key:cand.info.key});
              }
            }
            if (!ask.length) return;
            var send = ask.slice(0, 300);
            var sent = {};
            send.forEach(function(a){
              var id = a.kind + '\n' + a.key;
              sent[id] = true;
              asked[id] = true;
            });
            // Over the per-message cap: release the rest so a
            // later mutation re-asks instead of stranding them.
            ask.slice(300).forEach(function(a){
              var id = a.kind + '\n' + a.key;
              (pending[id] || []).forEach(function(img){
                delete img.dataset.ykFor;
              });
              delete pending[id];
            });
            if (window.webkit && window.webkit.messageHandlers
                && window.webkit.messageHandlers.yuankuImageCache) {
              window.webkit.messageHandlers.yuankuImageCache
                .postMessage(send);
            }
          }
          window.__yuankuImageCacheResult = function(list){
            (list || []).forEach(function(e){
              var id = e.kind + '\n' + e.key;
              delete asked[id];
              var imgs = pending[id] || [];
              delete pending[id];
              if (!e.url) {
                dead[id] = true;
                if (e.kind === 'cover') {
                  imgs.forEach(function(img){
                    if (img.dataset.ykId === id) applyFallback(img);
                  });
                }
                return;
              }
              hits[id] = e.url;
              imgs.forEach(function(img){
                if (img.dataset.ykId !== id) return;
                if (img.src && img.src.indexOf('yuanku-cache:') === 0) return;
                // Late ensure result: the original already
                // loaded fine, swapping would only flicker.
                // Future renders hit via `hits` immediately.
                // A placeholder cover always swaps: it is
                // waiting for exactly this original.
                if (e.late && img.complete && img.naturalWidth > 0
                    && !img.dataset.ykPlaceholder) return;
                if (isLargeView(img)) return;
                swap(img, e.url);
              });
            });
          };
          function schedule(){
            // Build 104: scan (near-)immediately so parser-
            // inserted cover thumbs are placeholder-swapped
            // before their fetch gets anywhere; throttle to
            // one scan per 30ms with a trailing run.
            var now = Date.now();
            if (now - lastScan >= 30) { lastScan = now; scan(); return; }
            if (timer) return;
            timer = setTimeout(function(){
              timer = null; lastScan = Date.now(); scan();
            }, 30);
          }
          document.addEventListener('DOMContentLoaded', schedule);
          new MutationObserver(schedule).observe(
            document.documentElement,
            {childList:true, subtree:true, attributes:true,
             attributeFilter:['src', 'data-src', 'srcset']});
          schedule();
        })();
        """#
        cfg.userContentController.addUserScript(
            WKUserScript(source: imageCacheJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        // Build 74: hand the adaptive tier to the library
        // page (grid page size; cover thumb width only shapes
        // the URL the page emits -- build 104 intercepts it
        // and downloads the cover original instead, so the
        // width no longer decides what is fetched). The page
        // falls back to a connection estimate in a plain
        // browser; a tier change applies on the next reload.
        let netParams = RemoteAdaptive.shared.params
        let netTierJS = "window.__yuankuNetTier='"
            + RemoteAdaptive.shared.currentTier.key + "';"
            + "window.__yuankuCoverW=\(netParams.coverThumbWidth);"
            + "window.__yuankuPageSize=\(netParams.libraryPageSize);"
        cfg.userContentController.addUserScript(
            WKUserScript(source: netTierJS,
                         injectionTime: .atDocumentStart,
                         forMainFrameOnly: true)
        )
        cfg.userContentController.add(
            WeakScriptMessageHandler(context.coordinator),
            name: "yuankuImageCache")
        // Build 43: serve persistent-cache list thumbnails
        // from the sandbox (WKWebView cannot read file://
        // from an http page). Registered before the web view
        // is created; the kept-alive web view keeps it across
        // tab switches and server changes.
        cfg.setURLSchemeHandler(PersistentImageCacheSchemeHandler.shared,
                                forURLScheme: PersistentImageCacheSchemeHandler.scheme)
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
        // Themed background is set before the first load so
        // the page never paints over white.
        applyTheme(to: wv)
        bridge.webView = wv
        bridge.cachedWebView = wv
        bridge.cachedServerURL = serverURL
        bridge.cachedReloadToken = reloadToken
        if let url = URL(string: serverURL) { wv.load(URLRequest(url: url)) }
        return wv
    }
    /// Preset every surface behind/around the page to the
    /// themed page background (#101014 dark / #f4f5f7 light)
    /// so loading, tab switches and overscroll never flash
    /// white. isOpaque=false lets the container's pageBg show
    /// through until the page paints.
    func applyBackground(to wv: WKWebView) {
        let bg: UIColor = webTheme == "dark"
            ? AppTheme.uiPageBackground(.dark)
            : AppTheme.uiPageBackground(.light)
        wv.isOpaque = false
        wv.backgroundColor = bg
        wv.scrollView.backgroundColor = bg
        wv.underPageBackgroundColor = bg
        wv.overrideUserInterfaceStyle = webTheme == "dark" ? .dark : .light
        wv.scrollView.refreshControl?.backgroundColor = bg
    }
    func applyTheme(to wv: WKWebView) {
        applyBackground(to: wv)
        wv.evaluateJavaScript("window.__yuankuSetTheme && window.__yuankuSetTheme('\(webTheme)')", completionHandler: nil)
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        bridge.webView = uiView
        // Re-assert the themed background on every update
        // (cheap, no JS): re-attachment after a tab switch
        // must never expose a white surface.
        applyBackground(to: uiView)
        // Appearance changed in 设置 (or iOS scheme changed while
        // following the system): re-theme the loaded page immediately,
        // no reload needed.
        if context.coordinator.appliedTheme != webTheme {
            context.coordinator.appliedTheme = webTheme
            applyTheme(to: uiView)
        }
    }
    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        /// 字幕 badge lookup (build 31): the page posts the rels
        /// it rendered; answer which have a pregenerated track
        /// on this iPhone, using the same videoID ("rel:"+rel)
        /// and cache key playback uses. One directory index per
        /// batch, hashing off the main thread, so a thousand-
        /// card list never stalls scrolling. Nothing leaves
        /// the device.
        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            if message.name == "yuankuImageCache" {
                // Build 43: page asks which list images are in
                // the persistent cache. Hits are answered at
                // once with a yuanku-cache:// URL to swap in;
                // misses are ensured in the background
                // (deduped/capped in ensureForWeb) and answered
                // late -- covers show a placeholder meanwhile
                // and swap in the downloaded ORIGINAL (build
                // 104), photos keep their thumb URL meanwhile.
                // Nothing is sent to the server here beyond the
                // cache's own cover-original / photo-thumb fetch.
                guard let raw = message.body as? [[String: Any]],
                      let webView = message.webView else { return }
                var seen = Set<String>()
                let asks: [(kind: String, key: String)] =
                    raw.prefix(300).compactMap { d in
                        guard let kind = d["kind"] as? String,
                              kind == "cover" || kind == "photo",
                              let key = d["key"] as? String,
                              !key.isEmpty, key.count < 1024,
                              seen.insert(kind + "|" + key).inserted
                        else { return nil }
                        return (kind, key)
                    }
                guard !asks.isEmpty else { return }
                // The ensure path needs a started cache (base /
                // handshake); start is idempotent per server.
                if !parent.serverURL.isEmpty,
                   !PersistentImageCache.shared.hasStartedServer {
                    PersistentImageCache.shared
                        .start(serverURL: parent.serverURL)
                }
                Task { @MainActor in
                    var hits: [[String: Any]] = []
                    var misses: [(kind: String, key: String)] = []
                    for ask in asks {
                        let cached = ask.kind == "cover"
                            ? PersistentImageCache.shared
                                .cachedCoverURL(rel: ask.key)
                            : PersistentImageCache.shared
                                .cachedPhotoURL(file: ask.key)
                        if cached != nil {
                            hits.append([
                                "kind": ask.kind, "key": ask.key,
                                "url": Self.imageCacheURL(
                                    kind: ask.kind, key: ask.key),
                                "late": false,
                            ])
                        } else {
                            misses.append(ask)
                        }
                    }
                    Self.sendImageCacheResult(hits, to: webView)
                    for miss in misses {
                        Task { @MainActor in
                            let url = await PersistentImageCache.shared
                                .ensureForWeb(kind: miss.kind,
                                              key: miss.key)
                            Self.sendImageCacheResult([[
                                "kind": miss.kind, "key": miss.key,
                                "url": url == nil
                                    ? NSNull()
                                    : Self.imageCacheURL(
                                        kind: miss.kind, key: miss.key),
                                "late": true,
                            ]], to: webView)
                        }
                    }
                }
                return
            }
            if message.name == "yuankuDownload" {
                guard let raw = message.body as? [[String: Any]] else { return }
                let items: [DownloadRequestItem] = raw.prefix(500).compactMap { d in
                    guard let url = d["url"] as? String,
                          URL(string: url) != nil,
                          let rel = d["rel"] as? String, !rel.isEmpty
                    else { return nil }
                    let title = (d["title"] as? String) ?? ""
                    let region = (d["region"] as? String)
                        .flatMap { ["asia", "west"].contains($0) ? $0 : nil }
                    let size = (d["size"] as? NSNumber)?.int64Value ?? 0
                    return DownloadRequestItem(
                        rel: rel, url: url,
                        title: title.isEmpty ? rel : title,
                        region: region, size: size)
                }
                AppLog.write("download", "bridge received items=\(items.count)")
                let webView = message.webView
                Task { @MainActor in
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    let result = DownloadManager.shared.enqueue(items)
                    let msg: String
                    if result.added > 0 {
                        msg = result.skipped > 0
                            ? "已加入下载队列 \(result.added) 部，跳过已下载/队列中 \(result.skipped) 部 · 任务页看进度"
                            : "已加入下载队列 · 任务页看进度"
                    } else if !DownloadManager.shared.notice.isEmpty {
                        msg = DownloadManager.shared.notice
                    } else {
                        msg = "已下载或已在队列中"
                    }
                    Self.pushDownloadState(to: webView, toast: msg)
                }
                return
            }
            if message.name == "yuankuBatchPregen" {
                guard let raw = message.body as? [[String: Any]] else { return }
                let items: [PregenManager.BatchItem] = raw.prefix(500).compactMap { d in
                    guard let url = d["url"] as? String,
                          URL(string: url) != nil else { return nil }
                    let title = (d["title"] as? String) ?? ""
                    let region = (d["region"] as? String)
                        .flatMap { ["asia", "west"].contains($0) ? $0 : nil }
                    let rel = (d["rel"] as? String)
                        .flatMap { $0.isEmpty ? nil : $0 }
                    return PregenManager.BatchItem(
                        url: url,
                        title: title.isEmpty ? (URL(string: url)?.lastPathComponent ?? url) : title,
                        region: region, rel: rel)
                }
                AppLog.write("pregen", "batch bridge received items=\(items.count)")
                Task { @MainActor in
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    PregenManager.shared.startBatch(items)
                }
                return
            }
            guard message.name == "yuankuSubtitleBadge",
                  let rels = message.body as? [String], !rels.isEmpty,
                  let webView = message.webView else { return }
            let batch = Array(rels.prefix(2000))
            DispatchQueue.global(qos: .userInitiated).async {
                let index = PregenSubtitleCache.localIndex()
                let matched = batch.filter {
                    PregenSubtitleCache.hasLocalTrack(
                        videoID: "rel:" + $0, index: index)
                }
                let high = matched.filter {
                    PregenSubtitleCache.hasHighPrecisionTrack(
                        videoID: "rel:" + $0, index: index)
                }
                guard let checkedJSON = try? JSONSerialization.data(
                        withJSONObject: batch),
                      let matchedJSON = try? JSONSerialization.data(
                        withJSONObject: matched),
                      let highJSON = try? JSONSerialization.data(
                        withJSONObject: high),
                      let checked = String(data: checkedJSON, encoding: .utf8),
                      let hits = String(data: matchedJSON, encoding: .utf8),
                      let highs = String(data: highJSON, encoding: .utf8)
                else { return }
                DispatchQueue.main.async {
                    webView.evaluateJavaScript(
                        "window.__yuankuSubtitleBadgeResult && "
                        + "window.__yuankuSubtitleBadgeResult(\(checked), \(hits), \(highs))",
                        completionHandler: nil)
                }
            }
        }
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
        /// yuanku-cache://cover?rel=... / photo?file=...
        /// (build 43; served by PersistentImageCacheSchemeHandler).
        private static func imageCacheURL(kind: String,
                                          key: String) -> String {
            var comps = URLComponents()
            comps.scheme = PersistentImageCacheSchemeHandler.scheme
            comps.host = kind
            comps.queryItems = [URLQueryItem(
                name: kind == "cover" ? "rel" : "file", value: key)]
            return comps.url?.absoluteString
                ?? "\(PersistentImageCacheSchemeHandler.scheme)://\(kind)"
        }
        @MainActor
        private static func sendImageCacheResult(
            _ entries: [[String: Any]], to webView: WKWebView) {
            guard !entries.isEmpty,
                  let data = try? JSONSerialization.data(
                    withJSONObject: entries),
                  let json = String(data: data, encoding: .utf8)
            else { return }
            webView.evaluateJavaScript(
                "window.__yuankuImageCacheResult && "
                + "window.__yuankuImageCacheResult(\(json))",
                completionHandler: nil)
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
                    // first (a locked actor classification beats the folder),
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
                        var vtags=[];
                        try{ vtags=(rel&&typeof videoTagsOf==='function')?videoTagsOf(rel):[]; }catch(e){}
                        return {url:a.href, rel:rel||'',
                                title:((v&&v.name)||(a.textContent||'').trim()).slice(0,120),
                                region:v?regionFor(v):'',
                                studio:studio,
                                actors:(v&&v.actors)||[],
                                code:(v&&v.meta&&v.meta.code)||'',
                                size:(v&&v.size)||0,
                                mtime:(v&&v.mtime)||0,
                                width:(v&&v.width)||0,
                                height:(v&&v.height)||0,
                                tags:vtags};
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
                                let code = (dict["code"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                                items.append(PlaylistItem(url: parsed,
                                                          title: t.isEmpty ? parsed.lastPathComponent : t,
                                                          region: region, studio: studio, actors: actors,
                                                          rel: rel, code: code,
                                                          fileSize: (dict["size"] as? NSNumber)?.int64Value ?? 0,
                                                          fileMtime: (dict["mtime"] as? NSNumber)?.int64Value ?? 0,
                                                          pixelWidth: (dict["width"] as? NSNumber)?.intValue ?? 0,
                                                          pixelHeight: (dict["height"] as? NSNumber)?.intValue ?? 0,
                                                          tags: (dict["tags"] as? [String]) ?? []))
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
        /// Build 73: tell the page which rels are already
        /// downloaded / in the queue so the long-press menu
        /// shows 已下载/下载中 instead of offering a duplicate,
        /// and optionally toast the enqueue result in-page
        /// (the native notice only shows on the 任务 tab).
        @MainActor
        static func pushDownloadState(to webView: WKWebView?,
                                      toast: String? = nil) {
            guard let webView else { return }
            let state = DownloadManager.shared.webStateByRel()
            guard let data = try? JSONSerialization.data(
                    withJSONObject: state),
                  let json = String(data: data, encoding: .utf8)
            else { return }
            var js = "window.__yuankuDownloadState = \(json);"
            if let toast,
               let tdata = try? JSONSerialization.data(
                    withJSONObject: [toast]),
               let tjson = String(data: tdata, encoding: .utf8) {
                js += "window.__yuankuDownloadToast && "
                    + "window.__yuankuDownloadToast(\(tjson)[0]);"
            }
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            refreshControl?.endRefreshing()
            if failureCount > 0 {
                AppLog.write("server", "connection recovered after \(failureCount) failure(s) url=\(webView.url?.absoluteString ?? parent.serverURL)")
                failureCount = 0
            }
            parent.loadError = nil
            parent.webLoaded = true
            // Build 43: handshake + prefetch the persistent
            // image cache once the page (and its login
            // cookie) is up, not only from 设置. Idempotent;
            // silent when logged out / offline / old server.
            let cacheServerURL = parent.serverURL
            if !cacheServerURL.isEmpty {
                Task { @MainActor in
                    PersistentImageCache.shared.start(
                        serverURL: cacheServerURL)
                }
            }
            // The document-start script carries the theme from when the
            // web view was created; re-apply the current one after each
            // navigation (e.g. login redirect) in case it changed since.
            appliedTheme = parent.webTheme
            parent.applyTheme(to: webView)
            Task { @MainActor in
                Self.pushDownloadState(to: webView)
            }
        }
    }
}


struct LicensesView: View {
    @Environment(\.dismiss) var dismiss
    private let items: [(String, String, String)] = [
        ("VLCKit 4.0.0-b1 / libVLC", "LGPL-2.1 or later", "VideoLAN 官方播放库（官方 SPM 包），VLC 引擎以独立动态框架形式随 App 提供，未修改。源码：code.videolan.org/videolan/VLCKit"),
        ("FFmpeg", "LGPL-2.1 or later", "VLCKit 内含 FFmpeg 解码库（libavcodec/libavformat 等），以动态库形式提供，未修改。源码：ffmpeg.org"),
        ("AMSMB2 / libsmb2", "LGPL-2.1", "SMB2/3 客户端，动态框架形式提供。源码：github.com/amosavian/AMSMB2、github.com/sahlberg/libsmb2"),
        ("WhisperKit / Whisper 模型", "MIT", "预生成字幕的语音识别（CoreML / 神经引擎）。源码：github.com/argmaxinc/argmax-oss-swift"),
        ("Apple Speech / Translation", "Apple 系统框架", "实时 AI 字幕的识别与翻译由 iOS 系统端侧模型完成，模型由系统管理，不随 App 分发。"),
    ]
    var body: some View {
        NavigationStack {
            List(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.0).font(.headline)
                    Text(item.1).font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                    Text(item.2).font(.footnote).foregroundColor(.secondary)
                }.padding(.vertical, 4)
            }
            .navigationTitle("开源许可")
            .yuankuPageBackground()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.higTextTapTarget()
                }
            }
        }
    }
}
