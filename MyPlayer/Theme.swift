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
    /// 全局背景：照 iPlayer 深浅色截图，顶部带主题色淡染，不是纯黑 / 纯白。
    static var bgGradient: LinearGradient {
        matrixBackground
    }

    /// 把主题色按 amount 混进底色，生成不透明渐变色，避免透明色叠到黑底。
    static func blend(_ base: Color, with tint: Color, amount: CGFloat) -> Color {
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        var tr: CGFloat = 0, tg: CGFloat = 0, tb: CGFloat = 0, ta: CGFloat = 0
        UIColor(base).getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        UIColor(tint).getRed(&tr, green: &tg, blue: &tb, alpha: &ta)
        let k = min(max(amount, 0), 1)
        return Color(.sRGB,
                     red: br + (tr - br) * k,
                     green: bg + (tg - bg) * k,
                     blue: bb + (tb - bb) * k,
                     opacity: 1)
    }

    /// 普通页面背景色，仍给需要纯色的地方使用；大页面背景优先用 bgGradient。
    static var bg: Color {
        ThemeManager.shared.isDark ? Color(hex: 0x0B0B0D) : Color(hex: 0xF7F7F9)
    }

    /// 矩阵页背景：iPlayer 深浅色截图都是主题色淡染背景，而不是纯黑 / 纯灰。
    static var matrixBackground: LinearGradient {
        let dark = ThemeManager.shared.isDark
        let top = dark
            ? blend(Color(hex: 0x0B0B0D), with: accent, amount: 0.14)
            : blend(Color(hex: 0xFFFDFE), with: accent, amount: 0.10)
        let mid = dark
            ? blend(Color(hex: 0x111113), with: accent, amount: 0.05)
            : blend(Color(hex: 0xFBF8F9), with: accent, amount: 0.04)
        let bottom = dark
            ? Color(hex: 0x0B0B0D)
            : Color(hex: 0xF5F5F7)
        return LinearGradient(colors: [top, mid, bottom],
                              startPoint: .top, endPoint: .bottom)
    }

    /// 矩阵空格子：深色是深灰卡片，浅色接近白卡片。
    static var matrixCellFill: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast || tm.reduceTransparency {
            return tm.isDark ? Color(hex: 0x161618) : .white
        }
        return tm.isDark ? Color(hex: 0x1C1C1E) : Color.white.opacity(0.92)
    }
    // MARK: 材质（内容层用半透明叠加，不用实心色块）
    static var cardFill: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast || tm.reduceTransparency {
            return tm.isDark ? Color(hex: 0x171719) : Color(hex: 0xF0F0F2)
        }
        return tm.isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.04)
    }
    static var cardStroke: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast {
            return tm.isDark ? Color.white.opacity(0.30) : Color.black.opacity(0.28)
        }
        return tm.isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.08)
    }
    static var cardPressed: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast || tm.reduceTransparency {
            return tm.isDark ? Color(hex: 0x242427) : Color(hex: 0xE4E4E8)
        }
        return tm.isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07)
    }

    /// 无封面时的默认封面底：iPlayer 是灰色占位，不用纯黑。
    static var coverPlaceholder: LinearGradient {
        let tm = ThemeManager.shared
        let colors = tm.isDark
            ? [Color(hex: 0x4A4A4F), Color(hex: 0x2C2C2E)]
            : [Color(hex: 0xAEAEB3), Color(hex: 0x8E8E93)]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static var coverPlaceholderIcon: Color {
        ThemeManager.shared.isDark ? Color.white.opacity(0.68) : Color(hex: 0x4A4A4F)
    }

    // MARK: 文字
    static var textPrimary: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast { return tm.isDark ? .white : .black }
        return tm.isDark ? .white : Color(hex: 0x1C1C1E)
    }
    static var textSecondary: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast {
            return tm.isDark ? Color(hex: 0xE1E1E6) : Color(hex: 0x3A3A3C)
        }
        return tm.isDark ? Color(hex: 0x9E9EA6) : Color(hex: 0x6E6E73)
    }
    static var textDecorative: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast {
            return tm.isDark ? Color(hex: 0xC7C7CC) : Color(hex: 0x48484A)
        }
        return tm.isDark ? Color(hex: 0x86868C) : Color(hex: 0x6E6E73)
    }
    static var textTertiary: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast {
            return tm.isDark ? Color(hex: 0xD1D1D6) : Color(hex: 0x3A3A3C)
        }
        return tm.isDark ? Color(hex: 0x86868C) : Color(hex: 0x6E6E73)
    }

    // MARK: 强调
    /// 强调色由用户在设置里选（默认玫红），改 ThemeManager.accentHex 全局生效
    static var accent: Color { ThemeManager.shared.accent }
    static var accentSoft: Color { ThemeManager.shared.accentSoft }

    /// 用作普通前景的强调色：保证和当前页面背景至少 4.5:1。
    /// 品牌色本身仍用于填充/选中背景，普通图标和文字用这个可访问变体。
    static var accentAccessible: Color { accessibleForeground(accent) }

    /// HUD / toast 的统一反色材质：深色主题用浅色半透明，浅色主题用深色半透明。
    static var inverseSurface: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast || tm.reduceTransparency {
            return tm.isDark ? Color(hex: 0x3A3A3C) : Color(hex: 0x1C1C1E)
        }
        return tm.isDark
            ? Color.white.opacity(0.16)
            : Color.black.opacity(0.78)
    }
    static var inverseText: Color { .white }

    /// 播放器叠层专用中性提亮：跟随系统浅色 / 深色外观，只用很轻的白色抬亮磨砂层。
    /// 浅色是乳白磨砂（配深色图标），深色是烟灰玻璃（配白色图标）；不再叠黑 tint 压暗。
    static var playerChromeTint: Color {
        let tm = ThemeManager.shared
        return tm.isDark ? Color.white.opacity(0.08) : Color.white.opacity(0.30)
    }

    /// 播放器叠层上的图标 / 文字前景：随深浅色外观切换，不再固定白色。
    static var playerChromeForeground: Color {
        ThemeManager.shared.isDark ? .white : Color(hex: 0x1C1C1E)
    }

    /// 播放器叠层上的次级前景（时间 / 网速 / 调试面板等）。
    static var playerChromeSecondary: Color {
        let tm = ThemeManager.shared
        return tm.isDark ? Color.white.opacity(0.84) : Color(hex: 0x1C1C1E).opacity(0.74)
    }

    /// 增强对比 / 减少透明时播放器控件的实心替身：浅色乳白、深色石墨灰，均不是近纯黑。
    static var playerChromeOpaque: Color {
        ThemeManager.shared.isDark ? Color(hex: 0x242426) : Color(hex: 0xF5F5F7)
    }

    /// 播放器玻璃悬浮阴影：浅色轻、深色略强。
    static var playerChromeShadow: Color {
        ThemeManager.shared.isDark ? Color.black.opacity(0.30) : Color.black.opacity(0.14)
    }

    /// 录制状态红点：浅色玻璃上用深红，深色玻璃上用系统亮红。
    static var recordingIndicator: Color {
        ThemeManager.shared.isDark ? Color(hex: 0xFF453A) : Color(hex: 0xD70015)
    }

    /// 录制状态绿点：浅色玻璃上用深绿，深色玻璃上用系统亮绿。
    static var recordingIndicatorGreen: Color {
        ThemeManager.shared.isDark ? Color(hex: 0x30D158) : Color(hex: 0x248A3D)
    }

    /// 普通页面功能层玻璃（dock / 工具条圆按钮等）的中性提亮：
    /// 浅色外观保持乳白磨砂感并在浅底上可辨，深色外观略微抬亮，不压成黑块。
    static var controlGlassTint: Color {
        let tm = ThemeManager.shared
        return tm.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.24)
    }

    /// 放在强调色上的文字：亮色主题色用深色字，深色主题色用白字。
    static var textOnAccent: Color { text(on: accent) }

    static func text(on color: Color) -> Color {
        let background = relativeLuminance(color)
        let darkText = Color(hex: 0x1C1C1E)
        let darkContrast = contrastRatio(background, relativeLuminance(darkText))
        let whiteContrast = contrastRatio(background, relativeLuminance(.white))
        return whiteContrast >= darkContrast ? .white : darkText
    }

    /// WCAG 2.x 相对亮度；先做 sRGB 线性化，不能直接用 gamma 编码值相加。
    private static func relativeLuminance(_ color: Color) -> CGFloat {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        if a < 1 {
            r = r * a + (1 - a)
            g = g * a + (1 - a)
            b = b * a + (1 - a)
        }
        let rl = linearized(r), gl = linearized(g), bl = linearized(b)
        return 0.2126 * rl + 0.7152 * gl + 0.0722 * bl
    }

    private static func linearized(_ channel: CGFloat) -> CGFloat {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }

    private static func contrastRatio(_ lhs: CGFloat, _ rhs: CGFloat) -> CGFloat {
        let lighter = max(lhs, rhs)
        let darker = min(lhs, rhs)
        return (lighter + 0.05) / (darker + 0.05)
    }

    static func text(onHex hex: String) -> Color {
        text(on: Color(hex: UInt32(hex, radix: 16) ?? 0xFFFFFF))
    }

    /// 把任意前景色调整到指定背景上满足最低对比度。
    /// 用户自选强调色和存储分类色可能很亮，直接做文字会低于 HIG 要求的 4.5:1。
    static func accessibleForeground(_ color: Color,
                                     against background: Color? = nil,
                                     minRatio: CGFloat = 4.5) -> Color {
        let bg = background ?? opaqueSurface
        let baseLuminance = relativeLuminance(bg)
        if contrastRatio(relativeLuminance(color), baseLuminance) >= minRatio { return color }

        let towardWhite = baseLuminance < 0.18
        let c = rgbComponents(color)
        for step in stride(from: CGFloat(0.08), through: 1.0, by: 0.08) {
            let r = towardWhite ? c.r + (1 - c.r) * step : c.r * (1 - step)
            let g = towardWhite ? c.g + (1 - c.g) * step : c.g * (1 - step)
            let b = towardWhite ? c.b + (1 - c.b) * step : c.b * (1 - step)
            let candidate = Color(.sRGB, red: r, green: g, blue: b, opacity: 1)
            if contrastRatio(relativeLuminance(candidate), baseLuminance) >= minRatio {
                return candidate
            }
        }
        return towardWhite ? .white : Color(hex: 0x1C1C1E)
    }

    /// 图形/图标只需 3:1；文字用 accessibleForeground 默认 4.5:1。
    static func accessibleIcon(_ color: Color) -> Color {
        accessibleForeground(color, minRatio: 3.0)
    }

    private static func rgbComponents(_ color: Color) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        if a < 1 {
            r = r * a + (1 - a)
            g = g * a + (1 - a)
            b = b * a + (1 - a)
        }
        return (r, g, b)
    }

    /// 唯一的"有彩色"：直播中状态。琥珀色，表达 ON AIR，只出现在一处
    static var live: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast {
            return tm.isDark ? Color(hex: 0x30D158) : Color(hex: 0x248A3D)
        }
        return Color(hex: 0x34C759)
    }

    /// 在线状态文字：绿色作为文字时必须比圆点/填充更深。
    static var liveText: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast {
            return tm.isDark ? Color(hex: 0x30D158) : Color(hex: 0x176B32)
        }
        return tm.isDark ? Color(hex: 0x30D158) : Color(hex: 0x248A3D)
    }

    /// 检测中状态文字/圆点：高对比下加深（浅色）或提亮（深色）。
    static var statusChecking: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast {
            return tm.isDark ? Color(hex: 0x5AC8FA) : Color(hex: 0x0A63B8)
        }
        return Color(hex: 0x3E9BFF)
    }

    /// 离线状态在封面/卡片上的实色底，高对比下用更深的灰。
    static var statusOfflineFill: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast {
            return tm.isDark ? Color(hex: 0x8E8E93) : Color(hex: 0x3A3A3C)
        }
        return Color(hex: 0x5E5E63)
    }

    // MARK: 图标（统一灰度，与相邻文字同重量）
    static var iconBg: Color { ThemeManager.shared.isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05) }
    static var iconSymbol: Color { ThemeManager.shared.isDark ? Color.white.opacity(0.85) : Color.black.opacity(0.75) }

    /// 分隔线：深色用淡白，浅色用淡黑。硬编码白色会在浅色主题下完全看不见。
    static var divider: Color {
        let tm = ThemeManager.shared
        if tm.increaseContrast {
            return tm.isDark ? Color.white.opacity(0.30) : Color.black.opacity(0.36)
        }
        return tm.isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.10)
    }

    /// 减弱透明/高对比时玻璃控件的实心替身；普通状态仍用系统材质。
    static var opaqueSurface: Color {
        ThemeManager.shared.isDark ? Color(hex: 0x242426) : Color(hex: 0xF7F7F9)
    }

    static var useOpaqueSurfaces: Bool {
        ThemeManager.shared.reduceTransparency || ThemeManager.shared.increaseContrast
    }

    static var highContrastStrokeWidth: CGFloat {
        ThemeManager.shared.increaseContrast ? 1.2 : 0.8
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
    static let navTitle   = Font.headline
    static let largeTitle = Font.largeTitle.weight(.bold)
    static let button     = Font.subheadline.weight(.semibold)
    static let caption    = Font.caption
    static let tiny       = Font.caption2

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
    @ObservedObject private var tm = ThemeManager.shared

    @ViewBuilder
    func body(content: Content) -> some View {
        if tm.reduceTransparency || tm.increaseContrast {
            content
                .background(Theme.opaqueSurface, in: Circle())
                .overlay(
                    Circle().strokeBorder(Theme.cardStroke,
                                          lineWidth: Theme.highContrastStrokeWidth)
                )
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        } else {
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
}

struct GlassCapsule: ViewModifier {
    @ObservedObject private var tm = ThemeManager.shared

    @ViewBuilder
    func body(content: Content) -> some View {
        if tm.reduceTransparency || tm.increaseContrast {
            content
                .background(Theme.opaqueSurface, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Theme.cardStroke,
                                           lineWidth: Theme.highContrastStrokeWidth)
                )
                .shadow(color: .black.opacity(0.20), radius: 10, y: 4)
        } else {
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
        if Theme.useOpaqueSurfaces {
            self.background(Theme.opaqueSurface, in: .circle)
                .overlay(Circle().strokeBorder(Theme.cardStroke,
                                               lineWidth: Theme.highContrastStrokeWidth))
        } else if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(Theme.controlGlassTint), in: .circle)
        } else {
            self.glassCircle()
        }
    }

    @ViewBuilder
    func liquidCapsule() -> some View {
        if Theme.useOpaqueSurfaces {
            self.background(Theme.opaqueSurface, in: .capsule)
                .overlay(Capsule().strokeBorder(Theme.cardStroke,
                                                lineWidth: Theme.highContrastStrokeWidth))
        } else if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(Theme.controlGlassTint), in: .capsule)
        } else {
            self.glassCapsule()
        }
    }

    /// 播放器叠层统一材质：系统原生自适应 Liquid Glass。
    /// 浅色外观 = 乳白磨砂 + 深色图标；深色外观 = 烟灰半透明玻璃 + 白色图标。
    /// 只用中性白提亮，不叠黑 tint，所以浅色不再深黑、深色不再近纯黑。
    @ViewBuilder
    private func playerChromeBackground<S: InsettableShape>(_ shape: S) -> some View {
        if Theme.useOpaqueSurfaces {
            self
                .background(Theme.playerChromeOpaque, in: shape)
                .overlay(
                    shape.strokeBorder(Theme.playerChromeForeground.opacity(0.22),
                                        lineWidth: Theme.highContrastStrokeWidth)
                )
                .shadow(color: Theme.playerChromeShadow, radius: 8, y: 3)
        } else if #available(iOS 26.0, *) {
            self
                .glassEffect(.regular.tint(Theme.playerChromeTint), in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.28), Color.white.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                )
                .shadow(color: Theme.playerChromeShadow, radius: 10, y: 4)
        } else {
            self
                .background(Theme.playerChromeOpaque.opacity(0.88), in: shape)
                .overlay(shape.strokeBorder(Theme.playerChromeForeground.opacity(0.20), lineWidth: 0.8))
                .shadow(color: Theme.playerChromeShadow, radius: 10, y: 4)
        }
    }

    func playerChromeCircle() -> some View {
        playerChromeBackground(Circle())
    }

    func playerChromeCapsule() -> some View {
        playerChromeBackground(Capsule())
    }

    func playerChromeRoundedRect(_ radius: CGFloat) -> some View {
        playerChromeBackground(RoundedRectangle(cornerRadius: radius, style: .continuous))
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
        if Theme.useOpaqueSurfaces {
            self.background(Theme.opaqueSurface,
                            in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(Theme.cardStroke,
                                      lineWidth: Theme.highContrastStrokeWidth)
                )
        } else if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(Theme.controlGlassTint), in: .rect(cornerRadius: radius))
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
    var accessibilityText: String?
    var accessibilityValue: String?
    var accessibilityTraits: AccessibilityTraits = []

    var body: some View {
        if let label = accessibilityText {
            tile
                .accessibilityElement()
                .accessibilityLabel(label)
                .accessibilityValue(accessibilityValue ?? "")
                .accessibilityAddTraits(accessibilityTraits)
        } else {
            tile.accessibilityHidden(true)   // 装饰，标签由相邻文字提供
        }
    }

    private var tile: some View {
        RoundedRectangle(cornerRadius: Theme.iconRadius, style: .continuous)
            .fill(bg)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: symbol)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(tint)
            )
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
                     bg: highlighted ? Theme.accentSoft : Theme.iconBg,
                     accessibilityText: "\(title)图标",
                     accessibilityValue: subtitle ?? "",
                     accessibilityTraits: highlighted ? .isSelected : [])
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
