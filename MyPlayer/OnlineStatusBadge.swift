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

    @AppStorage("onlineStatusBadgeStyle") private var style: Int = 0

    @ViewBuilder
    var body: some View {
        if state == .hidden {
            EmptyView()
        } else if style == 0 {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .padding(compact ? 0 : 7)
                .shadow(color: .black.opacity(compact ? 0 : 0.35),
                        radius: compact ? 0 : 1.5)
        } else {
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundStyle(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(color.opacity(0.16), in: Capsule())
                .padding(compact ? 0 : 6)
        }
    }

    private var color: Color {
        switch state {
        case .online: return Theme.live
        case .offline: return Theme.textTertiary
        case .checking: return Color(hex: 0x3E9BFF)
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
