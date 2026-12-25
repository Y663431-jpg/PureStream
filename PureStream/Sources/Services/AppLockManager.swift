import Foundation
import LocalAuthentication
import Combine

@MainActor
final class AppLockManager: ObservableObject {
    static let shared = AppLockManager()

    @Published var isLockEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isLockEnabled, forKey: lockEnabledKey)
            if !isLockEnabled {
                isLocked = false
                isPrivacyShieldActive = false
            }
        }
    }

    @Published private(set) var isLocked: Bool = false
    @Published private(set) var isPrivacyShieldActive: Bool = false
    @Published private(set) var isAuthenticating: Bool = false
    @Published private(set) var lastErrorMessage: String?

    private let lockEnabledKey = "PureStream.AppLockEnabled.v1"
    private var didMoveToBackground = false

    private init() {
        let saved = UserDefaults.standard.bool(forKey: lockEnabledKey)
        self.isLockEnabled = saved
        if saved {
            self.isLocked = true
            self.isPrivacyShieldActive = true
        }
    }

    var biometryDisplayName: String {
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        switch context.biometryType {
        case .faceID:
            return "Face ID / 面容解锁"
        case .touchID:
            return "Touch ID / 指纹解锁"
        default:
            return "生物识别 / 设备密码解锁"
        }
    }

    func handleSceneDidEnterBackground() {
        guard isLockEnabled else { return }
        didMoveToBackground = true
        isLocked = true
        isPrivacyShieldActive = true
    }

    func handleSceneWillResignActive() {
        guard isLockEnabled else { return }
        isPrivacyShieldActive = true
    }

    func handleSceneDidBecomeActive() {
        guard isLockEnabled else {
            isLocked = false
            isPrivacyShieldActive = false
            return
        }

        if isLocked || didMoveToBackground {
            didMoveToBackground = false
            isLocked = true
            isPrivacyShieldActive = true
            Task {
                await authenticate()
            }
        } else {
            isPrivacyShieldActive = false
        }
    }

    func authenticate() async {
        guard isLockEnabled, !isAuthenticating else { return }
        isAuthenticating = true
        lastErrorMessage = nil
        defer { isAuthenticating = false }

        let context = LAContext()
        context.localizedCancelTitle = "取消"
        context.localizedFallbackTitle = "使用设备密码"

        let reason = "验证身份以解锁 PureStream"
        var authError: NSError?

        let policy: LAPolicy
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError) {
            policy = .deviceOwnerAuthenticationWithBiometrics
        } else if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) {
            policy = .deviceOwnerAuthentication
        } else {
            lastErrorMessage = authError?.localizedDescription ?? "当前设备未启用生物识别或锁屏密码"
            isLocked = false
            isPrivacyShieldActive = false
            return
        }

        do {
            let success = try await evaluate(context: context, policy: policy, reason: reason)
            if success {
                isLocked = false
                isPrivacyShieldActive = false
                HapticManager.shared.success()
            }
        } catch {
            // 若生物识别被拒绝或失败，允许用户点击按钮用设备密码再次验证
            if policy == .deviceOwnerAuthenticationWithBiometrics,
               let laError = error as? LAError,
               laError.code == .userFallback {
                do {
                    let fallbackContext = LAContext()
                    let ok = try await evaluate(context: fallbackContext, policy: .deviceOwnerAuthentication, reason: reason)
                    if ok {
                        isLocked = false
                        isPrivacyShieldActive = false
                        HapticManager.shared.success()
                        return
                    }
                } catch {
                    lastErrorMessage = error.localizedDescription
                }
            } else {
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    private func evaluate(context: LAContext, policy: LAPolicy, reason: String) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            context.evaluatePolicy(policy, localizedReason: reason) { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: success)
                }
            }
        }
    }
}
