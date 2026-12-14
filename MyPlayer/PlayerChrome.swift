import SwiftUI
import UIKit
import AVFoundation

/// 播放页共用组件：直播页与录像回放页使用同一套底栏按钮和全屏逻辑，
/// 避免两处各写一份导致视觉与行为不一致。
enum PlayerChrome {

    /// 切换横竖屏。与「自动旋转」设置解耦：手动全屏始终生效。
    static func toggleFullscreen() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let landscape = scene.effectiveGeometry.interfaceOrientation.isLandscape
        if landscape {
            restoreOrientationAfterFullscreen(scene: scene)
            return
        }
        let target: UIInterfaceOrientationMask = .landscapeRight

        AppDelegate.manualOrientation = target
        AppDelegate.allowRotation = false

        topViewController()?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target))
    }

    /// 退出播放页或退出全屏后恢复 App 正常方向策略。
    static func restoreOrientationAfterFullscreen() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        restoreOrientationAfterFullscreen(scene: scene)
    }

    private static func restoreOrientationAfterFullscreen(scene: UIWindowScene) {
        let autoRotate = UserDefaults.standard.object(forKey: "autoRotate") == nil
            ? true
            : UserDefaults.standard.bool(forKey: "autoRotate")
        AppDelegate.manualOrientation = .portrait
        AppDelegate.allowRotation = autoRotate
        topViewController()?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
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
                .font(.body.weight(.medium))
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
    /// 覆盖在视频上时用白色；覆盖在普通页面上用 Theme.textPrimary（浅色主题下可见）
    var tint: Color = .white
    /// 视频叠层上使用深色着色玻璃，避免浅色主题下白图标看不清。
    var overMedia: Bool = false
    let action: () -> Void

    @ViewBuilder
    var body: some View {
        Button(action: action) {
            if overMedia {
                icon.playerChromeCircle()
            } else {
                icon.liquidCircle()
            }
        }
        .accessibilityLabel(label)
    }

    private var icon: some View {
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .foregroundStyle(tint)
            .frame(width: 44, height: 44)
    }
}

/// 多选圆环：iPlayer 风格。
/// 未选中：白色圆环；选中：主题色实心圆 + 半透明白勾。
struct SelectRing: View {
    let isSelected: Bool
    var size: CGFloat = 22
    var label: String = "选择"

    var body: some View {
        ZStack {
            if isSelected {
                Circle()
                    .fill(Theme.accent)
                Image(systemName: "checkmark")
                    .font(.body.weight(.bold))
                    .foregroundStyle(Color.white.opacity(0.92))
            } else {
                Circle()
                    .strokeBorder(Color.white.opacity(0.95), lineWidth: 2.2)
            }
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
            .accessibilityLabel(label)
            .accessibilityValue(isSelected ? "已选中" : "未选中")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// iPlayer 风格选择完成按钮：玻璃圆底 + 主题色勾。
struct SelectionDoneButton: View {
    let label: String
    let action: () -> Void
    var enabled: Bool = true

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Theme.overlay(0.06))
                Image(systemName: "checkmark")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Theme.accentAccessible)
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
            .liquidCircle()
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .tint(.white)
        .accessibilityLabel(label)
    }
}

/// 系统分享面板（多选导出/分享用）
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 顶栏文字胶囊按钮（"选择"/"完成"这类），与圆形按钮同为毛玻璃材质
struct PlayerCapsuleButton: View {
    let title: String
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isOn ? Theme.accent : Theme.textPrimary)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .liquidCapsule()
        }
        .accessibilityLabel(title)
    }
}
