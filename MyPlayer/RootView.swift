import SwiftUI

/// 根视图：内容区 + 底部毛玻璃 tab bar
struct RootView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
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
            Theme.bgGradient.ignoresSafeArea()

            Group {
                switch tab {
                case .media:    MediaView()
                case .record:   RecordsView()
                case .shot:     ShotsView()
                case .settings: SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            tabBar

        }
        .tint(Theme.accentAccessible)
        .preferredColorScheme(tm.preferredColorScheme)
        .onAppear {
            syncSystemSettings()
        }
        .onChange(of: colorScheme) { scheme in
            if tm.appearance == "system" { tm.updateSystemScheme(scheme) }
        }
        .onChange(of: systemReduceMotion) { _ in syncSystemSettings() }
        .onChange(of: colorContrast) { _ in syncSystemSettings() }
        .onChange(of: systemReduceTransparency) { _ in syncSystemSettings() }
        .globalHUD()
    }

    private func syncSystemSettings() {
        if tm.appearance == "system" { tm.updateSystemScheme(colorScheme) }
        tm.updateAccessibility(reduceMotion: systemReduceMotion,
                               increaseContrast: colorContrast == .increased,
                               reduceTransparency: systemReduceTransparency)
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases, id: \.rawValue) { t in
                Button {
                    if tm.reduceMotion {
                        tab = t
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { tab = t }
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.icon)
                            .font(.system(size: Theme.iconBar,
                                          weight: .medium,
                                          relativeTo: .body))
                        Text(t.title)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(tab == t ? Theme.accent : Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(t.title)
                .accessibilityValue(tab == t ? "已选中" : "未选中")
                .accessibilityAddTraits(tab == t ? .isSelected : [])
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
