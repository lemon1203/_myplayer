import SwiftUI
import UIKit

/// 根视图：主页 dock 使用 iOS 26 原生 TabView + Liquid Glass tab bar。
/// 图标尺寸、选中底片、最小化形态、命中区域、玻璃材质与深浅色适配全部由系统负责，
/// 不再手绘 HStack / Capsule 或自行计算滚动收起位置。
struct RootView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @ObservedObject private var tm = ThemeManager.shared
    @State private var tab: HomeTab = .media
    /// 正常直播播放页：按 KSPlayer SwiftUI Demo（TracyApp/ContentView）用 NavigationStack push，
    /// 让 KSPlayer 原生 PiP 的 navigationController.pop/push 与 SwiftUI 状态保持同步。
    @State private var mediaPath: [StreamItem] = []

    enum HomeTab: Hashable {
        case media, record, shot, settings
    }

    var body: some View {
        TabView(selection: $tab) {
            Tab("媒体", systemImage: "play.tv.fill", value: HomeTab.media) {
                NavigationStack(path: $mediaPath) {
                    tabPage { MediaView(nativePath: $mediaPath) }
                        .navigationDestination(for: StreamItem.self) { item in
                            LiveStreamView(item: item,
                                           onSwitchToAV: { avItem in
                                               mediaPath.removeAll()
                                               DispatchQueue.main.async { store.pendingAVPlayback = avItem }
                                           },
                                           onRequestClose: {
                                               if !mediaPath.isEmpty { mediaPath.removeLast() }
                                           })
                                .toolbar(.hidden, for: .tabBar)
                        }
                }
            }
            Tab("录像", systemImage: "video.fill", value: HomeTab.record) {
                tabPage { RecordsView() }
            }
            Tab("截图", systemImage: "photo.fill", value: HomeTab.shot) {
                tabPage { ShotsView() }
            }
            Tab("设置", systemImage: "gearshape.fill", value: HomeTab.settings) {
                tabPage { SettingsView() }
            }
        }
        .tint(Theme.accentAccessible)
        // iOS 26 系统行为：向下滚动时 tab bar 自动收成左下角当前 tab 图标，点击图标 / 回到顶部恢复。
        .tabBarMinimizeBehavior(.onScrollDown)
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
        .fullScreenCover(item: $store.pendingAVPlayback) { item in
            AVStreamView(item: item).environmentObject(store)
        }
        .globalHUD()
    }

    /// 每个 tab 的内容层沿用 App 的主题色淡染渐变；玻璃 tab bar 浮在其上。
    private func tabPage<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ZStack {
            Theme.bgGradient.ignoresSafeArea()
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func syncSystemSettings() {
        if tm.appearance == "system" { tm.updateSystemScheme(colorScheme) }
        tm.updateAccessibility(reduceMotion: systemReduceMotion,
                               increaseContrast: colorContrast == .increased,
                               reduceTransparency: systemReduceTransparency)
    }
}
