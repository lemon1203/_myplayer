import SwiftUI
import UIKit
import AVFoundation

/// 自绘播放器底栏的统一锚点（主页 dock 已改由系统原生 TabView 管理）。
/// 直播 / AV / 录像回放的底部控制按钮行都以 `anchorCenterFromBottom` 为同一条垂直中心线。
enum DockLayout {
    static let controlHeight: CGFloat = 44
    static let minBottomInset: CGFloat = 24

    /// 播放器底栏统一的垂直中心，距物理屏幕底边的距离。
    static func anchorCenterFromBottom(inset: CGFloat = UIApplication.shared.bottomSafeInset) -> CGFloat {
        max(inset, minBottomInset) + controlHeight / 2
    }

    /// 播放器底栏：已知底部控制行（44pt 高）中心距其胶囊 / 面板底边多少时，
    /// 计算外层 `.padding(.bottom,)` 需要的值（安全区坐标系，可为负）。
    /// 负数只让装饰性玻璃底板与内边距伸入底部安全区，按钮本身仍完整留在安全区内，命中区随真实布局移动。
    static func bottomPaddingForControlCenter(centerOffsetFromBottom: CGFloat,
                                              inset: CGFloat = UIApplication.shared.bottomSafeInset) -> CGFloat {
        anchorCenterFromBottom(inset: inset) - centerOffsetFromBottom - inset
    }
}

/// 播放页共用组件：直播页与录像回放页使用同一套底栏按钮和全屏逻辑，
/// 避免两处各写一份导致视觉与行为不一致。
enum PlayerChrome {

    /// 自绘播放页控件自动淡出的统一时长（对齐 iPlayer 的无操作 5 秒）。
    /// 完整控件与锁定后临时露出的解锁按钮共用同一规范值。
    static let controlsAutoHideDelay: TimeInterval = 5
    /// 媒体库/录像库/截图册退出编辑或选择模式的弯钩返回箭头；普通二级页关闭仍用 xmark，页面返回仍用直三角。
    static let returnSymbol = "arrow.uturn.backward"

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
    var tint: Color = Theme.playerChromeForeground
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity)
                .frame(height: DockLayout.controlHeight)
        }
        .accessibilityLabel(label)
    }
}

/// 顶栏圆形按钮（返回、导出、更多等）
struct PlayerCircleButton: View {
    let symbol: String
    let label: String
    /// 覆盖在视频上时跟随深浅色切换（浅色深字 / 深色白字）；普通页面可显式传 Theme.textPrimary。
    var tint: Color = Theme.playerChromeForeground
    /// 视频叠层上使用深色着色玻璃，避免浅色主题下白图标看不清。
    var overMedia: Bool = false
    let action: () -> Void

    @ViewBuilder
    var body: some View {
        if overMedia {
            // 覆盖视频的自定义媒体 chrome：固定深色玻璃，沿用自绘层。
            Button(action: action) {
                symbolImage
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .playerChromeCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        } else {
            // 普通主页 / 文件夹圆形按钮：交给 iOS 26 原生 GlassButtonStyle，
            // 符号大小、玻璃、按压态与命中由系统负责，不再用 liquidCircle 仿制。
            Button(action: action) {
                symbolImage
            }
            .buttonStyle(.glass)
            .accessibilityLabel(label)
        }
    }

    private var symbolImage: some View {
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .foregroundStyle(tint)
            .contentShape(Circle())
    }
}

/// 多选圆环：iPlayer 风格。
/// 未选中：白色圆环；选中：主题色实心圆 + 透明勾（镂空，透出下方封面 / 截图 / 录像缩略图）。
struct SelectRing: View {
    let isSelected: Bool
    var size: CGFloat = 22
    var label: String = "选择"

    var body: some View {
        ZStack {
            if isSelected {
                // 用 destinationOut 把勾从主题色圆盘里挖掉，而不是画一个白勾。
                // compositingGroup 隔离混合，只挖圆盘，不会影响下层卡片内容。
                ZStack {
                    Circle()
                        .fill(Theme.accent)
                    Image(systemName: "checkmark")
                        .font(.body.weight(.bold))
                        .foregroundStyle(Color.black)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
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

/// 顶部「全选 / 取消全选」互动勾，对齐 iPlayer：
/// 没有任何选中项 = 玻璃圆底上只有主题色圆环 + 主题色勾；
/// 有选中项 = 主题色实心圆 + 白色勾，让用户一眼看出已进入选中状态。
struct SelectionToggleButton: View {
    let label: String
    var isOn: Bool = false
    let action: () -> Void
    var enabled: Bool = true

    var body: some View {
        Button(action: action) {
            ZStack {
                if isOn {
                    Circle()
                        .fill(Theme.accent)
                        .frame(width: 26, height: 26)
                    Image(systemName: "checkmark")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.96))
                } else {
                    Circle()
                        .strokeBorder(Theme.accentAccessible, lineWidth: 2.4)
                        .frame(width: 26, height: 26)
                    Image(systemName: "checkmark")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(Theme.accentAccessible)
                }
            }
            .contentShape(Circle())
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "已选中内容" : "未选中内容")
        .accessibilityAddTraits(isOn ? AccessibilityTraits.isSelected : AccessibilityTraits())
    }
}

/// 系统分享请求：把待分享内容随 Identifiable 一起交给 `.sheet(item:)`。
/// 不能只靠一个 Bool + 另一个 @State 数组：sheet 首次构建时可能读到还未刷新的空数组，
/// 表现为第一次弹出空白分享面板、第二次才出现应用图标和分享选项。
struct SharePayload: Identifiable {
    let id = UUID()
    let items: [Any]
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
