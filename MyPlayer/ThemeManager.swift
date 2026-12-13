import SwiftUI
import UIKit

/// 主题管理：强调色 + 显示模式，全局立即生效
final class ThemeManager: ObservableObject {
    static let shared = ThemeManager()

    /// 强调色（十六进制，不含 #）
    @Published var accentHex: String {
        didSet { UserDefaults.standard.set(accentHex, forKey: "accentHex") }
    }

    /// 显示模式：system / light / dark
    @Published var appearance: String {
        didSet { UserDefaults.standard.set(appearance, forKey: "appearanceMode") }
    }

    private init() {
        accentHex = UserDefaults.standard.string(forKey: "accentHex") ?? "FF4D6A"
        appearance = UserDefaults.standard.string(forKey: "appearanceMode") ?? "system"
    }

    var accent: Color { Color(hex: UInt32(accentHex, radix: 16) ?? 0xFF4D6A) }
    var accentSoft: Color { accent.opacity(0.16) }

    var appearanceLabel: String {
        switch appearance {
        case "light": return "浅色"
        case "dark":  return "深色"
        default:      return "系统"
        }
    }

    var colorScheme: ColorScheme? {
        switch appearance {
        case "light": return .light
        case "dark":  return .dark
        default:      return nil
        }
    }

    /// 当前实际是否深色：显式选择优先，system 跟随系统
    var isDark: Bool {
        switch appearance {
        case "light": return false
        case "dark":  return true
        default:
            return UITraitCollection.current.userInterfaceStyle == .dark
        }
    }

    static let appearances: [(String, String)] = [
        ("system", "跟随系统"),
        ("light",  "浅色"),
        ("dark",   "深色"),
    ]

    static let palette: [(name: String, hex: String)] = [
        ("玫红", "FF4D6A"),
        ("珊瑚", "FF7A5C"),
        ("琥珀", "F5A623"),
        ("草绿", "34C759"),
        ("青碧", "32D0C6"),
        ("天蓝", "3B9DFF"),
        ("靛蓝", "5E5CE6"),
        ("紫罗兰", "AF52DE"),
        ("石墨", "8E8E93"),
        ("纯白", "FFFFFF"),
    ]
}
