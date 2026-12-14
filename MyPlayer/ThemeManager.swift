import SwiftUI
import UIKit

/// 主题管理：强调色 + 显示模式，全局立即生效
final class ThemeManager: ObservableObject {
    static let shared = ThemeManager()

    /// iPlayer 截图里的第一个主题色，也是新安装默认选中色。
    static let defaultAccentHex = "DB576A"
    /// 旧版本默认值；老用户继续沿用，只有从没设置过时才落到新默认值。
    private static let legacyDefaultAccentHex = "FF4D6A"

    /// 强调色（十六进制，不含 #）
    @Published var accentHex: String {
        didSet { UserDefaults.standard.set(accentHex, forKey: "accentHex") }
    }

    /// 显示模式：system / light / dark
    @Published var appearance: String {
        didSet {
            UserDefaults.standard.set(appearance, forKey: "appearanceMode")
            if appearance == "system" { refreshSystemScheme() }
        }
    }

    /// 由 SwiftUI 根视图同步进来的系统深浅色；system 模式用它，避免读取渲染时序不稳的 UITraitCollection.current。
    @Published private(set) var systemIsDark = false

    /// 由 RootView 从 SwiftUI 辅助功能环境值同步；初值从 UIKit 读取，避免首帧闪动。
    @Published var reduceMotion = UIAccessibility.isReduceMotionEnabled
    @Published var increaseContrast = UIAccessibility.isDarkerSystemColorsEnabled
    @Published var reduceTransparency = UIAccessibility.isReduceTransparencyEnabled

    private init() {
        systemIsDark = UIScreen.main.traitCollection.userInterfaceStyle == .dark
        let saved = UserDefaults.standard.string(forKey: "accentHex")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let usingCustomAccent = UserDefaults.standard.bool(forKey: "useCustomAccent")

        var normalized = saved.map { $0.isEmpty ? Self.defaultAccentHex : $0 }
            ?? Self.defaultAccentHex
        // 旧版本默认值不在新采样色板里；没有启用自定义色时迁移到色板第一项。
        if !usingCustomAccent, normalized.uppercased() == Self.legacyDefaultAccentHex {
            normalized = Self.defaultAccentHex
            UserDefaults.standard.set(normalized, forKey: "accentHex")
        }
        accentHex = normalized
        appearance = UserDefaults.standard.string(forKey: "appearanceMode") ?? "system"
    }

    var accent: Color {
        Color(hex: UInt32(accentHex, radix: 16)
              ?? UInt32(Self.defaultAccentHex, radix: 16)!
        )
    }
    var accentSoft: Color { accent.opacity(0.16) }

    var appearanceLabel: String {
        switch appearance {
        case "light": return "浅色"
        case "dark":  return "深色"
        default:      return "系统"
        }
    }

    var resolvedColorScheme: ColorScheme {
        switch appearance {
        case "light": return .light
        case "dark":  return .dark
        default:      return systemIsDark ? .dark : .light
        }
    }

    /// 给 SwiftUI preferredColorScheme 用：system 返回 nil，让系统真正接管状态栏和外观。
    var preferredColorScheme: ColorScheme? {
        switch appearance {
        case "light": return .light
        case "dark":  return .dark
        default:      return nil
        }
    }

    /// 兼容旧调用：现在总是返回确定的 colorScheme，避免不同步。
    var colorScheme: ColorScheme? { resolvedColorScheme }

    func updateSystemScheme(_ scheme: ColorScheme) {
        let next = scheme == .dark
        if systemIsDark != next { systemIsDark = next }
    }

    func refreshSystemScheme() {
        let dark = UIScreen.main.traitCollection.userInterfaceStyle == .dark
        updateSystemScheme(dark ? .dark : .light)
    }

    /// RootView 在 onAppear / onChange 中把系统辅助功能设置同步进主题状态。
    func updateAccessibility(reduceMotion: Bool, increaseContrast: Bool, reduceTransparency: Bool) {
        if self.reduceMotion != reduceMotion { self.reduceMotion = reduceMotion }
        if self.increaseContrast != increaseContrast { self.increaseContrast = increaseContrast }
        if self.reduceTransparency != reduceTransparency { self.reduceTransparency = reduceTransparency }
    }

    /// 当前实际是否深色：显式选择优先，system 跟随系统
    var isDark: Bool {
        switch appearance {
        case "light": return false
        case "dark":  return true
        default:
            return systemIsDark
        }
    }

    static let appearances: [(String, String)] = [
        ("system", "跟随系统"),
        ("light",  "浅色"),
        ("dark",   "深色"),
    ]

    static let palette: [(name: String, hex: String)] = [
        ("玫红", "DB576A"), ("深玫红", "C63360"), ("珊瑚", "D2483D"),
        ("橘红", "E25D32"), ("琥珀", "EC9134"), ("金黄", "F4B63F"),
        ("柠檬黄", "F6D957"), ("黄绿", "C1C950"), ("草绿", "5B9E51"),
        ("青绿", "55BDA6"), ("青蓝", "4DA9BE"), ("天蓝", "4498E0"),
        ("蓝", "4086DE"), ("靛蓝", "3B48A6"), ("紫", "812CA3"),
        ("紫红", "9E4DB6"), ("亮紫", "D04DF3"), ("石墨", "757575")
    ]
}
