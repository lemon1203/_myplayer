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
                case .record:   RecordsView()
                case .shot:     ShotsView()
                case .settings: SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 个性化页内改主题时保持当前页面身份，避免 sheet 被强制收掉跳回主菜单；
            // 其它 tab 仍按主题 key 重建，确保静态 Theme 颜色即时刷新。
            .id(tab == .settings ? "settings-stable" : tm.accentHex + "|" + tm.appearance)

            tabBar

        }
        .tint(tm.accent)
        .preferredColorScheme(tm.colorScheme)
        .globalHUD()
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
                    .foregroundStyle(tab == t ? Theme.accent : Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(t.title)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .liquidCapsule()
        .padding(.horizontal, 28)
        // 浮动胶囊压进底部安全区：实测参考 App 距屏幕底 ≈ 19.5pt，
        // 若只在安全区内（34pt + 8pt = 42pt）会明显偏高。
        .padding(.bottom, 19)
        .ignoresSafeArea(.container, edges: .bottom)
    }
}
