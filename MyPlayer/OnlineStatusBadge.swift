import SwiftUI

/// 在线状态三态：探测完成前不展示任何标记。
enum OnlineStatusState: Equatable {
    case online
    case offline
    case checking
    case hidden
}

/// 全 App 共用的在线状态标记。
/// 设置页的“极简圆点 / 文字胶囊”只由这里决定，避免首页卡片再叠一层旧圆点。
struct OnlineStatusBadge: View {
    let state: OnlineStatusState
    var compact: Bool = false
    /// 仅用于设置页「标记样式」预览：强制展示某一种样式，不改全局 @AppStorage。
    var forcedStyle: Int? = nil

    @AppStorage("onlineStatusBadgeStyle") private var style: Int = 0

    @ViewBuilder
    var body: some View {
        if state == .hidden {
            EmptyView()
        } else if (forcedStyle ?? style) == 0 {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .padding(compact ? 0 : 7)
                .shadow(color: .black.opacity(compact ? 0 : 0.35),
                        radius: compact ? 0 : 1.5)
                .accessibilityElement()
                .accessibilityLabel("在线状态")
                .accessibilityValue(text)
                .accessibilityAddTraits(.updatesFrequently)
        } else {
            Text(text)
                .font(.caption2.weight(.bold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(capsuleFill, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                )
                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                .padding(compact ? 0 : 6)
                .accessibilityElement()
                .accessibilityLabel("在线状态")
                .accessibilityValue(text)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private var color: Color {
        switch state {
        case .online: return Theme.live
        case .offline: return Theme.textTertiary
        case .checking: return Theme.statusChecking
        case .hidden: return .clear
        }
    }

    /// 文字胶囊用实色底，避免在封面或浅色卡片上和文字糊在一起。
    private var capsuleFill: Color {
        switch state {
        case .online: return Color(hex: 0x1E7A33)
        case .offline: return Theme.statusOfflineFill
        case .checking: return Color(hex: 0x0A63B8)
        case .hidden: return .clear
        }
    }

    private var text: String {
        switch state {
        case .online: return "在线"
        case .offline: return "离线"
        case .checking: return "检测中"
        case .hidden: return ""
        }
    }

    /// 统一三态计算：不支持探测 / 本地 / 声网 / 尚未探测 → 不展示标记。
    static func state(for item: StreamItem, checking: Bool) -> OnlineStatusState {
        if checking { return .checking }

        let low = item.url.lowercased()
        let probeable = !low.hasPrefix("file://")
            && !low.contains("artc://")
            && StreamProbe.kind(of: item.url) != .unsupported
        guard probeable, let online = item.isOnline else { return .hidden }
        return online ? .online : .offline
    }
}
