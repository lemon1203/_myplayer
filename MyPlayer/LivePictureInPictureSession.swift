import UIKit

/// 第二层：KSME 直播退出型 PiP 的 App 页面外保活。
///
/// 对应旧 KSPictureInPictureController 的页面持有与恢复，但不再由 KSPlayer 子类
/// dismiss／present 页面，也不依赖 navigationController pop/push：
///   · 系统确认 PiP 已开始 → 播放页把自身交给本会话后 dismiss，不做正常关闭清理；
///   · 系统请求恢复 → 把同一个控制器重新 present 到原 presenter，完成后才回调 completion；
///   · 小窗 X → 管理器 didStop → 页面回调释放本会话引用；控制器 deinit 再走原有清理
///     （自有 player 停播；矩阵领养 player 只 onDetach 重绑回原格）。
///
/// 只有本类强持有被 PiP 接管的页面；Player 仍由页面强持有，管理器由 Player 强持有。
final class LivePictureInPictureSession {
    static let shared = LivePictureInPictureSession()

    private var controller: LiveUIKitPlayerController?
    private weak var presenter: UIViewController?
    private var restoring = false

    private init() {}

    func adopt(controller: LiveUIKitPlayerController, presenter: UIViewController?) {
        if let existing = self.controller, existing !== controller {
            AppLog.shared.log("直播 PiP 页面外保活：替换旧控制器引用")
        }
        self.controller = controller
        self.presenter = presenter
        restoring = false
        AppLog.shared.log("直播 PiP 页面外保活：由页面外会话持有单播控制器")
    }

    /// 返回 true 表示本会话接管了这次恢复（无论最终 completion 成功与否）。
    @discardableResult
    func restore(controller: LiveUIKitPlayerController,
                 completion: @escaping (Bool) -> Void) -> Bool {
        guard self.controller === controller else { return false }
        guard !restoring else {
            AppLog.shared.log("直播 PiP 恢复失败：已有恢复进行中")
            completion(false)
            return true
        }
        // 与原 KSPicture 的降级一致：presenter 失效，或已被别的页面占用时不赌 UIKit 会回调 completion。
        // 此时仍由本会话持有 controller，等系统 didStop 后再释放，避免恢复失败直接把播放器 deinit。
        guard let presenter,
              presenter.presentedViewController == nil,
              presenter.viewIfLoaded?.window != nil else {
            AppLog.shared.log("直播 PiP 恢复失败：原呈现宿主不可用或已被其他页面占用")
            completion(false)
            return true
        }

        // present 期间 UIKit 与本会话同时持有同一 controller；系统 didStop 后由 releaseIfHolding 释放会话引用。
        restoring = true
        AppLog.shared.log("直播 PiP 恢复界面：重新 present 同一单播控制器")
        presenter.present(controller, animated: true) {
            self.restoring = false
            AppLog.shared.log("直播 PiP 恢复界面完成 resumed=true")
            completion(true)
        }
        return true
    }

    /// 仅释放本会话持有的引用；真正清理由控制器离开会话后的既有生命周期负责。
    func releaseIfHolding(_ controller: LiveUIKitPlayerController) {
        guard self.controller === controller else { return }
        self.controller = nil
        self.presenter = nil
        restoring = false
        AppLog.shared.log("直播 PiP 页面外保活结束：释放单播控制器")
    }
}
