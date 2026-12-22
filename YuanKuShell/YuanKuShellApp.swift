import SwiftUI
import UIKit

@main struct YuanKuShellApp: App {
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
        UIWindow.appearance().backgroundColor = dark
            ? UIColor(red: 0.067, green: 0.075, blue: 0.094, alpha: 1)   // #111318
            : UIColor(red: 0.957, green: 0.961, blue: 0.969, alpha: 1)   // #f4f5f7
    }
    var body: some Scene { WindowGroup { ContentView() } }
}
