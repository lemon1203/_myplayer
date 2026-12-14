import SwiftUI
import UIKit

/// 设计系统
///
/// 依据 Apple HIG（references/hig），逐条对应：
///
/// · typography.md —— 字号走语义样式，跟随 Dynamic Type；最小 11pt；小字不用 Light/Thin
/// · color.md      —— 语义色，一个颜色只表达一件事；不硬编码系统色值
/// · layout.md     —— 尊重安全区，靠留白和分组表达层级，不靠线框
/// · accessibility.md —— 点击区 ≥44×44pt；≤17pt 文字对比度 ≥4.5:1；图标控件有文字标签
/// · branding.md   —— 品牌色留给主操作与状态，其余让内容（封面）提供色彩
///
/// 配色决策（有理由，不是默认值）：
///   这是个看视频的工具。UI 保持中性黑白灰，让封面图提供全部色彩——
///   Apple TV app 就是这么做的。唯一的有彩色是"直播中"的琥珀点，
///   它表达一个真实状态（ON AIR），且只出现在一处（boldness spent in one place）。
enum Theme {

    // MARK: 背景
    /// 近黑但不到纯黑，避免 OLED 上的"死黑"边界感；浅色模式换近白
    static var bgGradient: LinearGradient {
        let c = ThemeManager.shared.isDark
            ? [Color(hex: 0x0B0B0D), Color(hex: 0x111114), Color(hex: 0x0B0B0D)]
            : [Color(hex: 0xF2F2F7), Color(hex: 0xFFFFFF), Color(hex: 0xF2F2F7)]
        return LinearGradient(colors: c, startPoint: .top, endPoint: .bottom)
    }
    static var bg: Color { ThemeManager.shared.isDark ? Color(hex: 0x0B0B0D) : Color(hex: 0xF2F2F7) }

    // MARK: 材质（内容层用半透明叠加，不用实心色块）
    static var cardFill: Color { ThemeManager.shared.isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.04) }
    static var cardStroke: Color { ThemeManager.shared.isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.08) }
    static var cardPressed: Color { ThemeManager.shared.isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07) }

    // MARK: 文字
    static var textPrimary: Color { ThemeManager.shared.isDark ? .white : Color(hex: 0x1C1C1E) }
    static var textSecondary: Color { ThemeManager.shared.isDark ? Color(hex: 0x9E9EA6) : Color(hex: 0x6E6E73) }
    static var textDecorative: Color { ThemeManager.shared.isDark ? Color(hex: 0x86868C) : Color(hex: 0x8E8E93) }
    static var textTertiary: Color { textDecorative }

    // MARK: 强调
    /// 强调色由用户在设置里选（默认玫红），改 ThemeManager.accentHex 全局生效
    static var accent: Color { ThemeManager.shared.accent }
    static var accentSoft: Color { ThemeManager.shared.accentSoft }

    /// HUD / toast 的统一反色材质：深色主题用浅色半透明，浅色主题用深色半透明。
    static var inverseSurface: Color {
        ThemeManager.shared.isDark
            ? Color.white.opacity(0.16)
            : Color.black.opacity(0.78)
    }
    static var inverseText: Color { .white }

    /// 放在强调色上的文字：亮色主题色用深色字，深色主题色用白字。
    static var textOnAccent: Color { text(on: accent) }

    static func text(on color: Color) -> Color {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return luminance > 0.62 ? Color(hex: 0x1C1C1E) : .white
    }

    static func text(onHex hex: String) -> Color {
        text(on: Color(hex: UInt32(hex, radix: 16) ?? 0xFFFFFF))
    }

    /// 唯一的"有彩色"：直播中状态。琥珀色，表达 ON AIR，只出现在一处
    static let live = Color(hex: 0x34C759)

    // MARK: 图标（统一灰度，与相邻文字同重量）
    static var iconBg: Color { ThemeManager.shared.isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05) }
    static var iconSymbol: Color { ThemeManager.shared.isDark ? Color.white.opacity(0.85) : Color.black.opacity(0.75) }

    /// 分隔线：深色用淡白，浅色用淡黑。硬编码白色会在浅色主题下完全看不见。
    static var divider: Color {
        ThemeManager.shared.isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.10)
    }

    /// 通用叠层：深色主题叠白、浅色主题叠黑。
    /// 用于占位背景、按钮底色、卡片描边这类"在底色上再加一层"的场景。
    static func overlay(_ opacity: Double) -> Color {
        ThemeManager.shared.isDark
            ? Color.white.opacity(opacity)
            : Color.black.opacity(min(0.5, opacity * 1.6))
    }

    // MARK: 尺寸
    static let cardRadius: CGFloat   = 18
    static let innerRadius: CGFloat  = 12
    static let iconSize: CGFloat     = 32
    static let iconRadius: CGFloat   = 9
    /// HIG accessibility：默认 44×44pt，最小 28×28pt
    static let rowMinHeight: CGFloat = 44
    static let hPad: CGFloat         = 18
    static let cardGap: CGFloat      = 10
    static let groupGap: CGFloat     = 26

    // MARK: 图标尺寸（只有四档，和相邻文字配对）
    //
    // 文字 17pt → 图标 20   文字 15pt → 图标 18
    // 文字 13pt → 图标 16   空状态/大图标 52
    static let iconInline: CGFloat = 20    // 配 headline / body
    static let iconSmall: CGFloat  = 18    // 配 subheadline
    static let iconTiny: CGFloat   = 16    // 配 footnote / caption
    static let iconBar: CGFloat    = 20    // 工具栏、tab bar、控制栏
    static let iconHero: CGFloat   = 52    // 空状态主图标

    // MARK: 字体
    // 全部走语义样式或 relativeTo，保证跟随 Dynamic Type 缩放
    static let groupTitle = Font.footnote
    static let rowTitle   = Font.body
    static let rowValue   = Font.body
    static let rowSub     = Font.footnote
    static let badge      = Font.caption2.weight(.bold)

}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

// MARK: - Liquid Glass 修饰符
//
// 单纯的 .ultraThinMaterial 只是普通毛玻璃（iOS 15 那套）。
// Liquid Glass 的观感来自三层叠加：
//   1. 材质模糊（透出背后内容）
//   2. 边缘高光（左上亮、右下暗，模拟光线折射）
//   3. 悬浮阴影（把玻璃托起来，不是贴在内容上）

struct GlassCircle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: Circle())
            .overlay(
                Circle().strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.34), Color.white.opacity(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
            )
            .shadow(color: .black.opacity(0.32), radius: 14, y: 5)
    }
}

struct GlassCapsule: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.30), Color.white.opacity(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
            )
            .shadow(color: .black.opacity(0.34), radius: 16, y: 6)
    }
}

extension View {
    func glassCircle() -> some View { modifier(GlassCircle()) }
    func glassCapsule() -> some View { modifier(GlassCapsule()) }
    }

// MARK: - 系统 Liquid Glass（iOS 26+）
//
// iOS 26 起 SwiftUI 有了系统的玻璃材质：真实折射、真实高光、和系统 UI 一致的观感。
// 低版本退回上面的模拟实现。需要 Xcode 26 / iOS 26 SDK 才能编译这一段。

extension View {
    @ViewBuilder
    func liquidCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: .circle)
        } else {
            self.glassCircle()
        }
    }

    @ViewBuilder
    func liquidCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: .capsule)
        } else {
            self.glassCapsule()
        }
    }

    /// 固定高对比 toast / HUD 胶囊：覆盖浅色页面和亮视频画面时都能读。
    func inverseCapsule() -> some View {
        self
            .background(Theme.inverseSurface, in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6)
            )
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }

    /// 固定圆角的毛玻璃（大尺寸面板用：胶囊在高度大时两端圆角会过大）
    @ViewBuilder
    func liquidRoundedRect(_ radius: CGFloat) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: radius))
        } else {
            self
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.30), Color.white.opacity(0.05)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing),
                            lineWidth: 0.8)
                )
                .shadow(color: .black.opacity(0.32), radius: 14, y: 5)
        }
    }

}

// MARK: - 卡片

struct GlassCard<Content: View>: View {
    var radius: CGFloat = Theme.cardRadius
    var padding: CGFloat = 0
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Theme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 0.5)
            )
    }
}

// MARK: - 图标

struct IconTile: View {
    let symbol: String
    var tint: Color = Theme.iconSymbol
    var bg: Color = Theme.iconBg
    var size: CGFloat = Theme.iconSize

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.iconRadius, style: .continuous)
            .fill(bg)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(tint)
            )
            .accessibilityHidden(true)   // 装饰，标签由相邻文字提供
    }
}

// MARK: - 分组

struct RowDivider: View {
    var inset: CGFloat = 62
    var body: some View {
        Rectangle()
            .fill(Theme.divider)
            .frame(height: 0.5)
            .padding(.leading, inset)
            .accessibilityHidden(true)
    }
}

/// 设置行
struct SettingRow<Trailing: View>: View {
    let symbol: String
    let title: String
    var subtitle: String? = nil
    var highlighted: Bool = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 13) {
            IconTile(symbol: symbol,
                     tint: highlighted ? Theme.accent : Theme.iconSymbol,
                     bg: highlighted ? Theme.accentSoft : Theme.iconBg)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.rowTitle)
                    .foregroundStyle(Theme.textPrimary)
                if let s = subtitle {
                    Text(s)
                        .font(Theme.rowSub)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 10)
            trailing
        }
        .frame(minHeight: Theme.rowMinHeight)
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

// MARK: - 空状态

// MARK: - 直播状态点

// MARK: - 安全区

extension UIApplication {
    /// 底部安全区高度（有 Home 指示条的机型是 34pt，SE 这类是 0）
    var bottomSafeInset: CGFloat {
        (connectedScenes.compactMap { $0 as? UIWindowScene })
            .first?.windows.first?.safeAreaInsets.bottom ?? 0
    }
}
