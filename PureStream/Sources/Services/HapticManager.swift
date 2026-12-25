import UIKit
import Combine

@MainActor
final class HapticManager: ObservableObject {
    static let shared = HapticManager()

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: enabledKey)
        }
    }

    private let enabledKey = "PureStream.HapticsEnabled.v1"
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let selectionGenerator = UISelectionFeedbackGenerator()
    private let notificationGenerator = UINotificationFeedbackGenerator()
    private var lastTriggerTime: TimeInterval = 0
    private let minInterval: TimeInterval = 0.06

    private init() {
        if UserDefaults.standard.object(forKey: enabledKey) == nil {
            UserDefaults.standard.set(true, forKey: enabledKey)
        }
        self.isEnabled = UserDefaults.standard.bool(forKey: enabledKey)
        prepareAll()
    }

    func prepareAll() {
        lightImpact.prepare()
        mediumImpact.prepare()
        selectionGenerator.prepare()
        notificationGenerator.prepare()
    }

    private func shouldFire() -> Bool {
        guard isEnabled else { return false }
        let now = CACurrentMediaTime()
        guard now - lastTriggerTime >= minInterval else { return false }
        lastTriggerTime = now
        return true
    }

    func tap() {
        guard shouldFire() else { return }
        lightImpact.impactOccurred()
        lightImpact.prepare()
    }

    func impact() {
        guard shouldFire() else { return }
        mediumImpact.impactOccurred()
        mediumImpact.prepare()
    }

    func selection() {
        guard shouldFire() else { return }
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }

    func success() {
        guard shouldFire() else { return }
        notificationGenerator.notificationOccurred(.success)
        notificationGenerator.prepare()
    }

    func error() {
        guard shouldFire() else { return }
        notificationGenerator.notificationOccurred(.error)
        notificationGenerator.prepare()
    }
}
