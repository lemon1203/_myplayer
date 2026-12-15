import SwiftUI
import UIKit

extension Notification.Name {
    static let rootScrollOffset = Notification.Name("RootScrollOffset")
}

extension View {
    /// 主页面 ScrollView 统一上报滚动偏移，给 RootView 做 dock 最小化。
    /// 使用 iOS 18+ ScrollGeometry：把内容顶部归一化为 0（向下滚动为正，顶部下拉橡皮筋为负）。
    /// 不再依赖背景 GeometryReader + PreferenceKey，避免嵌套 ScrollView / Lazy 容器里偏移不更新。
    func trackRootScroll() -> some View {
        self.onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.contentOffset.y + geo.contentInsets.top
        } action: { _, offset in
            NotificationCenter.default.post(
                name: .rootScrollOffset,
                object: NSNumber(value: Double(offset))
            )
        }
    }
}

/// 根视图：内容区 + 底部毛玻璃 tab bar
struct RootView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @ObservedObject private var tm = ThemeManager.shared
    @State private var tab: Tab = .media
    @State private var dockMinimized = false
    @State private var lastScrollOffset: CGFloat = 0

    // dock 完整态与最小化图标共用同一套尺寸，保证两者垂直中心严格一致。
    private let dockIconSize: CGFloat = 44
    private let dockMinBottomInset: CGFloat = 24
    private let dockItemHeight: CGFloat = 52
    private let dockVerticalPadding: CGFloat = 5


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

            if dockMinimized {
                minimizedTabBar
            } else {
                tabBar
            }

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
        .onReceive(NotificationCenter.default.publisher(for: .rootScrollOffset)) { note in
            guard let number = note.object as? NSNumber else { return }
            handleRootScroll(CGFloat(truncating: number))
        }
        .globalHUD()
    }

    private func syncSystemSettings() {
        if tm.appearance == "system" { tm.updateSystemScheme(colorScheme) }
        tm.updateAccessibility(reduceMotion: systemReduceMotion,
                               increaseContrast: colorContrast == .increased,
                               reduceTransparency: systemReduceTransparency)
    }

    /// 对齐 iPlayer：向下滚动内容后 dock 收成当前 tab 图标；回到顶部 / 顶部下拉橡皮筋时展开。
    /// offset 口径由 trackRootScroll 统一：顶部 = 0，向下滚动为正，顶部下拉橡皮筋为负。
    private func handleRootScroll(_ offset: CGFloat) {
        if !dockMinimized {
            // 只在继续向下滚（offset 增大）时收起；不要求单帧位移足够大，慢速滚动也能触发。
            if offset > 12, offset > lastScrollOffset {
                setDockMinimized(true)
            }
        } else if offset <= 6 {
            // 回到顶部（含顶部下拉回弹）立即恢复完整 dock；中途向上滚动但未到顶时保持收起。
            setDockMinimized(false)
        }
        lastScrollOffset = offset
    }

    private func setDockMinimized(_ value: Bool) {
        if tm.reduceMotion {
            dockMinimized = value
        } else {
            withAnimation(.easeInOut(duration: 0.18)) { dockMinimized = value }
        }
    }

    private var minimizedTabBar: some View {
        HStack {
            Button {
                setDockMinimized(false)
            } label: {
                Image(systemName: tab.icon)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Theme.accentAccessible)
                    .frame(width: dockIconSize, height: dockIconSize)
                    .liquidCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开导航栏")

            Spacer()
        }
        .padding(.leading, 22)
        .padding(.bottom, max(0, dockMinBottomInset - UIApplication.shared.bottomSafeInset))
    }

    /// 完整胶囊相对底部安全区默认位置需要下移 / 上移多少，才能让它的垂直中心
    /// 与最小化圆形图标完全同高。
    ///
    /// 最小化图标中心（相对安全区底边）= 其底部 padding + 图标半高；
    /// 完整胶囊中心（相对安全区底边）= 条目高一半 + 上下内边距。
    /// 两者之差就是唯一需要补偿的垂直偏移，不再写死「距底 19pt」。
    private var dockCenterAlignmentOffsetY: CGFloat {
        let iconBottomPadding = max(0, dockMinBottomInset - UIApplication.shared.bottomSafeInset)
        let minimizedCenter = iconBottomPadding + dockIconSize / 2
        let expandedCenter = dockItemHeight / 2 + dockVerticalPadding
        return expandedCenter - minimizedCenter
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases, id: \.rawValue) { t in
                tabButton(t)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, dockVerticalPadding)
        .liquidCapsule()
        .padding(.horizontal, 28)
        // 以最小化图标所在位置为锚点：展开 / 收起时两者垂直中心保持同一条水平线。
        // 胶囊比图标高，所以会从同一中心向上、向下各多延伸 9pt，而不是整体偏高。
        .offset(y: dockCenterAlignmentOffsetY)
    }

    private func tabButton(_ t: Tab) -> some View {
        Button {
            setDockMinimized(false)
            lastScrollOffset = 0
            if tm.reduceMotion {
                tab = t
            } else {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { tab = t }
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: t.icon)
                    .font(.body.weight(.medium))
                Text(t.title)
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(tab == t ? Theme.accent : Theme.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: dockItemHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(t.title)
        .accessibilityValue(tab == t ? "已选中" : "未选中")
        .accessibilityAddTraits(tab == t ? AccessibilityTraits.isSelected : AccessibilityTraits())
    }
}
