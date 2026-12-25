import SwiftUI

@main
struct PureStreamApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @StateObject private var sourceManager = SourceManager.shared
    @StateObject private var libraryManager = LibraryManager.shared
    @StateObject private var lockManager = AppLockManager.shared
    @StateObject private var haptics = HapticManager.shared
    @StateObject private var hlsProxy = LocalHLSProxy.shared

    @AppStorage("PureStream.AppearanceMode.v1") private var appearanceRaw: String = AppearanceMode.system.rawValue

    private var appearanceMode: AppearanceMode {
        AppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(sourceManager)
                .environmentObject(libraryManager)
                .environmentObject(lockManager)
                .environmentObject(haptics)
                .environmentObject(hlsProxy)
                .preferredColorScheme(appearanceMode.preferredColorScheme)
        }
    }
}
