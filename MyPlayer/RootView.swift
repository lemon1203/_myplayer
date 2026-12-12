import SwiftUI

/// 根视图：内容区 + 底部毛玻璃 tab bar
struct RootView: View {
    @EnvironmentObject var store: StreamStore
    @ObservedObject private var tm = ThemeManager.shared
    @State private var tab: Tab = .media

    enum Tab: Int, CaseIterable {
        case media, record, shot, settings
        var title: String {
            switch self {
            case .media: return "媒体"
            case .record: return "录像"
            case .shot: return "截图"
            case .settings: return "设置"
            }
        }
        var icon: String {
            switch self {
            case .media: return "play.rectangle.fill"
            case .record: return "video.fill"
            case .shot: return "photo.fill"
            case .settings: return "gearshape.fill"
            }
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.bg.ignoresSafeArea()

            Group {
                switch tab {
                case .media:    MediaView()
                case .record:   PlaceholderView(title: "录像库",
                                                icon: "video",
                                                empty: "暂无录像",
                                                detail: "在播放过程中录制的片段会存储在这里")
                case .shot:     PlaceholderView(title: "截图册",
                                                icon: "photo.on.rectangle",
                                                empty: "暂无截图",
                                                detail: "在播放过程中截取的画面会陈列在这里")
                case .settings: SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(tm.accentHex)          // 主题色变化时重建内容区，tab 状态保留

            tabBar
        }
        .tint(tm.accent)
        .preferredColorScheme(tm.colorScheme)
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases, id: \.rawValue) { t in
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { tab = t }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.icon)
                            .font(.system(size: Theme.iconBar, weight: .medium))
                        Text(t.title)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(tab == t ? Theme.accent : Color.white.opacity(0.5))
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(t.title)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5))
        .padding(.horizontal, 28)
        .padding(.bottom, 8)
    }
}

/// 录像 / 截图的占位页
struct PlaceholderView: View {
    let title: String
    let icon: String
    let empty: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 20)
                .padding(.top, 14)

            Spacer()

            VStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: Theme.iconHero, weight: .ultraLight))
                    .foregroundStyle(Color.white.opacity(0.28))
                Text(empty)
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)

            Spacer()
            Spacer()
        }
    }
}
