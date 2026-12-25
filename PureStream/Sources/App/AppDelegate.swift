import UIKit
import AVFoundation

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        configureAudioSession()
        LocalHLSProxy.shared.start()
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            // 音频会话配置失败不阻断启动
        }
    }

    @MainActor
    static func updateOrientation(
        lock mask: UIInterfaceOrientationMask,
        request target: UIInterfaceOrientationMask? = nil
    ) {
        orientationLock = mask

        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return
        }

        if let rootVC = windowScene.windows.first(where: \.isKeyWindow)?.rootViewController {
            rootVC.setNeedsUpdateOfSupportedInterfaceOrientations()
        }

        if let target {
            let preferences = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: target)
            windowScene.requestGeometryUpdate(preferences) { _ in }
        }
    }
}
