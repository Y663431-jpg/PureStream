import SwiftUI
import UIKit

/// 外观模式偏好（默认跟随系统，不在 Info.plist 写死深色，深色模式下呈现纯正 OLED 黑 #000000 与深灰卡片 #161618）
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case dark
    case light

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .dark: return "深色纯黑"
        case .light: return "浅色"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }
}

/// 极简视觉主题色：深色严格使用 OLED 纯黑 (#000000) 与深灰卡片 (#161618)，浅色自动适配系统语义色
enum PureTheme {
    static let background = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0, green: 0, blue: 0, alpha: 1) // #000000
            : UIColor.systemGroupedBackground
    })

    static let cardBackground = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 24.0 / 255.0, alpha: 1) // #161618
            : UIColor.secondarySystemGroupedBackground
    })

    static let elevatedSurface = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 28.0 / 255.0, green: 28.0 / 255.0, blue: 30.0 / 255.0, alpha: 1) // #1C1C1E
            : UIColor.tertiarySystemGroupedBackground
    })

    static let tabBarBackground = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0, green: 0, blue: 0, alpha: 1) // #000000 纯黑不透明
            : UIColor.systemBackground
    })

    static let hairlineBorder = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.08)
            : UIColor.black.withAlphaComponent(0.06)
    })

    static let invertedText = Color(UIColor.systemBackground)

    static let liveDot = Color(red: 0.19, green: 0.82, blue: 0.35)
    static let accent = Color(red: 0.24, green: 0.52, blue: 0.98)
}

/// 胶囊悬浮控件玻璃材质兼容修饰器（兼顾 iOS 16+ 优雅降级与系统原生折射质感）
struct AdaptiveGlassCapsuleModifier: ViewModifier {
    var tintColor: Color? = nil

    func body(content: Content) -> some View {
        content
            .background {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay {
                        if let tintColor {
                            Capsule().fill(tintColor.opacity(0.22))
                        }
                    }
                    .overlay {
                        Capsule().strokeBorder(PureTheme.hairlineBorder, lineWidth: 0.7)
                    }
            }
    }
}

extension View {
    func adaptiveGlassCapsule(tint: Color? = nil) -> some View {
        modifier(AdaptiveGlassCapsuleModifier(tintColor: tint))
    }
}
