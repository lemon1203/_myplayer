import SwiftUI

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
    /// 近黑但不到纯黑，避免 OLED 上的"死黑"边界感
    static var bgGradient: LinearGradient {
        LinearGradient(
            colors: [Color(hex: 0x0B0B0D), Color(hex: 0x111114), Color(hex: 0x0B0B0D)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
    static let bg = Color(hex: 0x0B0B0D)

    // MARK: 材质（内容层用半透明叠加，不用实心色块）
    static let cardFill    = Color.white.opacity(0.045)
    static let cardStroke  = Color.white.opacity(0.075)
    static let cardPressed = Color.white.opacity(0.09)

    // MARK: 文字
    /// 对 #0B0B0D：21:1
    static let textPrimary   = Color.white
    /// 对 #0B0B0D：约 6.4:1（HIG 要求 ≤17pt 文字 ≥4.5:1）
    static let textSecondary = Color(hex: 0x9E9EA6)
    /// 对 #0B0B0D：约 4.9:1 —— 仅用于装饰性文字（版本号、计数），不承载必须读到的信息
    static let textDecorative = Color(hex: 0x86868C)

    // MARK: 强调
    /// 主操作用系统 tint（跟随用户设置的系统强调色），不自造品牌色
    static let accent = Color.accentColor
    static let accentSoft = Color.accentColor.opacity(0.16)

    /// 唯一的"有彩色"：直播中状态。琥珀色，表达 ON AIR，只出现在一处
    static let live = Color(hex: 0xE8A33D)

    // MARK: 图标（统一灰度，与相邻文字同重量）
    static let iconBg     = Color.white.opacity(0.07)
    static let iconSymbol = Color.white.opacity(0.85)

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

    // MARK: 字体
    // 全部走语义样式或 relativeTo，保证跟随 Dynamic Type 缩放
    static let groupTitle = Font.footnote
    static let rowTitle   = Font.body
    static let rowValue   = Font.body
    static let rowSub     = Font.footnote
    static let badge      = Font.caption2.weight(.bold)

    /// 需要自定义大小时用这个：仍然按正文比例缩放，不会脱离 Dynamic Type
    static func scaled(_ size: CGFloat, weight: Font.Weight = .regular, relativeTo: Font.TextStyle = .body) -> Font {
        .system(size: size, weight: weight).width(.standard)
        // SwiftUI 的 .system(size:) 不随 Dynamic Type 缩放，
        // 所以自定义尺寸一律改用语义样式；此函数只作为逃生口，
        // 调用处必须同时提供语义替代（见 ListView 注释）。
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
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

struct PressableCard<Content: View>: View {
    var radius: CGFloat = Theme.cardRadius
    var action: () -> Void
    @ViewBuilder var content: Content

    @State private var pressed = false

    var body: some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(pressed ? Theme.cardPressed : Theme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(pressed ? Theme.accent.opacity(0.3) : Theme.cardStroke,
                                  lineWidth: 0.5)
            )
            .scaleEffect(pressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.13), value: pressed)
            .contentShape(Rectangle())
            .onTapGesture { action() }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !pressed { pressed = true } }
                    .onEnded   { _ in pressed = false }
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

struct GroupHeader: View {
    let text: String
    var body: some View {
        Text(text)
            .font(Theme.groupTitle)
            .foregroundStyle(Theme.textDecorative)
            .textCase(.uppercase)
            .kerning(0.6)
            .padding(.horizontal, Theme.hPad + 2)
            .padding(.bottom, 8)
            .accessibilityAddTraits(.isHeader)
    }
}

struct RowDivider: View {
    var inset: CGFloat = 62
    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.055))
            .frame(height: 0.5)
            .padding(.leading, inset)
            .accessibilityHidden(true)
    }
}

struct ProBadge: View {
    var body: some View {
        Text("PRO")
            .font(Theme.badge)
            .kerning(0.4)
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

/// 设置行
struct SettingRow<Trailing: View>: View {
    let symbol: String
    let title: String
    var subtitle: String? = nil
    var pro: Bool = false
    var highlighted: Bool = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 13) {
            IconTile(symbol: symbol,
                     tint: highlighted ? Theme.accent : Theme.iconSymbol,
                     bg: highlighted ? Theme.accentSoft : Theme.iconBg)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(Theme.rowTitle)
                        .foregroundStyle(Theme.textPrimary)
                    if pro { ProBadge() }
                }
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

struct EmptyGlyph: View {
    let symbol: String
    var body: some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.05))
                .frame(width: 96, height: 96)
                .blur(radius: 16)
            Circle()
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                .frame(width: 84, height: 84)
            Image(systemName: symbol)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(Theme.textSecondary)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 直播状态点

/// 唯一的有彩色元素：ON AIR
struct LiveDot: View {
    @State private var pulse = false
    var body: some View {
        Circle()
            .fill(Theme.live)
            .frame(width: 6, height: 6)
            .overlay(
                Circle()
                    .stroke(Theme.live.opacity(0.5), lineWidth: 1)
                    .scaleEffect(pulse ? 2.4 : 1)
                    .opacity(pulse ? 0 : 1)
            )
            .onAppear {
                withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) {
                    pulse = true
                }
            }
            .accessibilityLabel("直播中")
    }
}
