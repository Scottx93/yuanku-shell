import SwiftUI
import UIKit

/// Build 49: background URLSession relaunch events for
/// downloads that finished while the app was killed.
/// Build 54: interface orientation. Settings govern the whole
/// app (gravity / portrait / landscape, default portrait); the
/// player's rotate button overrides only while playing, and
/// leaving playback restores the setting (portrait by default).
enum OrientationManager {
    static var playerOverride: UIInterfaceOrientationMask?
    static var setting: String {
        UserDefaults.standard.string(forKey: "interfaceOrientationMode") ?? "portrait"
    }
    static var settingMask: UIInterfaceOrientationMask {
        switch setting {
        case "gravity": return [.portrait, .landscapeLeft, .landscapeRight]
        case "landscape": return .landscape
        default: return .portrait
        }
    }
    static var mask: UIInterfaceOrientationMask { playerOverride ?? settingMask }
    @MainActor static func apply(request: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0 is UIWindowScene }) as? UIWindowScene else { return }
        scene.keyWindow?.rootViewController?
            .setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: request)) { _ in }
    }
    @MainActor static func setPlayerOverride(_ mask: UIInterfaceOrientationMask?) {
        playerOverride = mask
        // Exit (nil) returns to portrait unless settings lock
        // landscape; gravity may rotate again afterwards.
        apply(request: mask ?? (setting == "landscape" ? .landscapeRight : .portrait))
    }
    @MainActor static func settingChanged() {
        guard playerOverride == nil else { return }
        apply(request: setting == "landscape" ? .landscapeRight : .portrait)
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask { OrientationManager.mask }
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            DownloadManager.shared.backgroundCompletionHandler =
                completionHandler
            // Touching the manager reattaches to live tasks.
            _ = DownloadManager.shared.hasActiveDownloads
        }
    }
}

@main struct YuanKuShellApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self)
    private var appDelegate
    init() {
        // First-frame background follows the in-app appearance
        // setting (build 39): without this the window defaults to
        // white and flashes before SwiftUI paints, especially when
        // 夜间 is chosen in-app while iOS itself is light. The
        // launch screen colour is fixed dark for the same reason
        // (iOS picks its variant from the system appearance only
        // and cannot read the in-app setting).
        let mode = UserDefaults.standard.string(forKey: "appearanceMode") ?? "system"
        let dark: Bool
        switch mode {
        case "dark": dark = true
        case "light": dark = false
        default: dark = UITraitCollection.current.userInterfaceStyle == .dark
        }
        // Build 50: migrate the saved pre-generation engine to
        // WhisperKit and delete downloaded Whisper.cpp models.
        // Build 97: a self-test that crashed mid-playback
        // left its settings backup behind; restore the
        // user's quality/lock/nettest/translate settings
        // before anything reads them.
        SelfTestSettingsBackup.restoreIfNeeded()
        LegacyWhisperCppCleanup.run()
        // Build 95: loopback picture proxies listen before
        // first playback, never race first HLS/original.
        HLSPrefetchProxy.warmUp()
        OriginalRangeProxy.warmUp()
        // Build 77 (Scott 默认自动): one-time migration so
        // an earlier manual tier (e.g. 360) becomes 自动;
        // later manual choices are kept.
        if !UserDefaults.standard.bool(
            forKey: "qualityAutoDefaultMigrated77") {
            UserDefaults.standard.set(
                "auto", forKey: "playerQuality")
            UserDefaults.standard.set(
                true, forKey: "qualityAutoDefaultMigrated77")
        }
        // 资源库 --bg both ways (#101014 / #f4f5f7, AppTheme).
        UIWindow.appearance().backgroundColor =
            AppTheme.uiPageBackground(dark ? .dark : .light)
    }
    var body: some Scene {
        WindowGroup {
            ContentView()
                .tint(AppTheme.accent)
                // Build 51: receive shared subtitle archives
                // (.yksub / .srt) from Files/WeChat/AirDrop.
                .modifier(SubtitleArchiveImportModifier())
        }
    }
}
