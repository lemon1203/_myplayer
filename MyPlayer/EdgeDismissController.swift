import UIKit

/// 左边缘交互式返回的进度判定（与呈现机制无关的纯逻辑）。
///
/// 交叉验证（Apple 文档 + 成熟项目）：
///  · Apple `UIPercentDrivenInteractiveTransition`：`update(_:)` 推进、`finish()`/`cancel()` 收尾；
///    交互式转场可用 `completionSpeed`/`completionCurve` 决定完成动画。
///  · Apple `UIScreenEdgePanGestureRecognizer` 说明：用 `.left` 复刻系统 leading-edge 返回手势。
///  · `lynx56/HamburgerMenu` (MIT)：`.changed` 用 `abs(translation.x)/view.bounds.width` 作进度，
///    `.ended` 用 `shouldFinish` 决定完成/取消。
///  · `Touchwonders/Transition` (MIT, 2620★)：modal 边缘手势默认 `completionThreshold = 1/3`，
///    并提供 velocity flick（足够速度即使未到阈值也完成）。
///
/// 两页呈现机制不同（直播页 UIKit `present` / 录屏页 SwiftUI `fullScreenCover`），且都保留
/// 「退出自动画中画」语义（退出可能是进 PiP 而非 dismiss），因此不替换系统 transitioningDelegate，
/// 而是用本控制器判定交互进度，由各页把进度映射为根视图位移，松手 `finish`/`cancel` 走系统动画。
@MainActor
struct EdgeDismissController {
    static let completionThreshold: CGFloat = 1.0 / 3.0

    /// Apple UIKit 默认交互式转场完成时长（0.25s），与项目 chrome 0.2s 区分，遵循系统返回手感。
    static let completionDuration: TimeInterval = 0.25

    /// 触发 flick 的最小速度（pt/s）：Touchwonders/Transition 默认量级，用于未达阈值但快速甩手完成。
    static let flickVelocity: CGFloat = 800

    static func progress(translationX: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        return min(1, max(0, translationX / width))
    }

    static func shouldComplete(progress: CGFloat, velocityX: CGFloat, translationX: CGFloat) -> Bool {
        if translationX >= 64, velocityX >= flickVelocity { return true }
        return progress >= completionThreshold
    }

    /// SwiftUI DragGesture 无 velocity，改用「预测终点仍将前进的距离」等效 flick：
    /// 预测终点已越过半屏且当前已过最小位移，视为快速甩手完成。
    static func shouldCompleteSwiftUI(progress: CGFloat, predictedEndX: CGFloat, translationX: CGFloat) -> Bool {
        if translationX >= 64, predictedEndX >= 0.5 { return true }
        return progress >= completionThreshold
    }
}
