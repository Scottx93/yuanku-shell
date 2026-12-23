import SwiftUI
import UIKit

/// Build 49: background URLSession relaunch events for
/// downloads that finished while the app was killed.
final class AppDelegate: NSObject, UIApplicationDelegate {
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
        LegacyWhisperCppCleanup.run()
        UIWindow.appearance().backgroundColor = dark
            ? UIColor(red: 0.067, green: 0.075, blue: 0.094, alpha: 1)   // #111318
            : UIColor(red: 0.957, green: 0.961, blue: 0.969, alpha: 1)   // #f4f5f7
    }
    var body: some Scene {
        WindowGroup {
            ContentView()
                // Build 51: receive shared subtitle archives
                // (.yksub / .srt) from Files/WeChat/AirDrop.
                .modifier(SubtitleArchiveImportModifier())
        }
    }
}
