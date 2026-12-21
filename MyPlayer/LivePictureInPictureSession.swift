import UIKit

/// 直播退出型 PiP 的 App 页面外保活（第二层建立，第三层改为配合 SwiftUI binding）。
///
///   · 系统确认 PiP 已开始 → 播放页交本会话强持有，随后通知 SwiftUI 把导航状态置 nil；
///   · 系统请求恢复 → 同一 route id 重新入栈，NativeLivePlayerHost 从本会话取回同一控制器；
///   · 小窗 X → 管理器 didStop → 页面回调释放引用；控制器 deinit 走原清理终态。
///
/// 不再由本会话调用 UIKit present；呈现与退页全部归 SwiftUI NavigationStack。
final class LivePictureInPictureSession {
    static let shared = LivePictureInPictureSession()

    private var controller: LiveUIKitPlayerController?
    private var routeID: UUID?

    private init() {}

    func adopt(controller: LiveUIKitPlayerController, routeID: UUID) {
        if let existing = self.controller, existing !== controller {
            AppLog.shared.log("直播 PiP 页面外保活：替换旧控制器引用")
        }
        self.controller = controller
        self.routeID = routeID
        AppLog.shared.log("直播 PiP 页面外保活：由页面外会话持有单播控制器")
    }

    func isHolding(_ controller: LiveUIKitPlayerController) -> Bool {
        self.controller === controller
    }

    /// SwiftUI 对同一 route id 重新入栈时取回原页面控制器；所有权交回 UIViewRepresentable／UIKit。
    func claimRestoredController(routeID: UUID) -> LiveUIKitPlayerController? {
        guard self.routeID == routeID, let controller else { return nil }
        self.controller = nil
        self.routeID = nil
        AppLog.shared.log("直播 PiP 恢复：同一 route 重新入栈，控制器交回 SwiftUI 宿主")
        return controller
    }

    /// 仅释放本会话持有的引用；真正清理由控制器离开会话后的既有生命周期负责。
    func releaseIfHolding(_ controller: LiveUIKitPlayerController) {
        guard self.controller === controller else { return }
        self.controller = nil
        self.routeID = nil
        AppLog.shared.log("直播 PiP 页面外保活结束：释放单播控制器")
    }
}
