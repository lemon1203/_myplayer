import SwiftUI
import UIKit
import AVFoundation

/// 播放页共用组件：直播页与录像回放页使用同一套底栏按钮和全屏逻辑，
/// 避免两处各写一份导致视觉与行为不一致。
enum PlayerChrome {

    /// 切换横竖屏。与「自动旋转」设置解耦：手动全屏始终生效。
    static func toggleFullscreen() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let landscape = scene.interfaceOrientation.isLandscape
        let target: UIInterfaceOrientationMask = landscape ? .portrait : .landscapeRight

        AppDelegate.manualOrientation = target
        AppDelegate.allowRotation = false

        topViewController()?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target))
    }

    /// 当前最顶层 VC（SwiftUI 的 fullScreenCover 也是 VC present 出来的）
    static func topViewController(from base: UIViewController? = nil) -> UIViewController? {
        let vc: UIViewController?
        if let base = base {
            vc = base
        } else {
            vc = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first(where: { $0.isKeyWindow })?.rootViewController
        }
        guard let v = vc else { return nil }
        if let presented = v.presentedViewController { return topViewController(from: presented) }
        if let nav = v as? UINavigationController { return topViewController(from: nav.visibleViewController) }
        if let tab = v as? UITabBarController { return topViewController(from: tab.selectedViewController) }
        return v
    }
}

/// 底栏图标按钮：统一 20pt / 44 高触控区，与直播页完全一致
struct PlayerIconButton: View {
    let symbol: String
    let label: String
    var tint: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
        }
        .accessibilityLabel(label)
    }
}

/// 顶栏圆形按钮（返回、导出、更多等）
struct PlayerCircleButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .liquidCircle()
        }
        .accessibilityLabel(label)
    }
}
