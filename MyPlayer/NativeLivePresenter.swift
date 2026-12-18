import SwiftUI
import UIKit

/// 正常直播播放页的 UIKit 宿主呈现器。
///
/// 为什么不用 SwiftUI `.fullScreenCover`：KSPlayer 原生 PiP 的 `KSPictureInPictureController.start(view:)`
/// 依赖 UIKit 的 `viewController.navigationController` / `presentingViewController` 来 dismiss/pop，
/// 恢复时再 `present` 原来的 view controller。SwiftUI fullScreenCover 不满足这个前提；
/// 用 UIHostingController 从当前顶层控制器 present，KSPlayer 的完整 PiP 实现即可按原设计工作。
@MainActor
final class NativeLivePresenter {
    static let shared = NativeLivePresenter()

    private weak var presentedController: UIViewController?
    /// UIKit 宿主路径下由 presenter 强持有 controller，LiveStreamView 通过 @ObservedObject 订阅它；
    /// 避免手工 UIHostingController 里 @StateObject 生命周期与更新异常。
    private var activeController: LivePlayerController?
    private init() {}

    func present(item: StreamItem, store: StreamStore,
                 onSwitchToAV: @escaping (StreamItem) -> Void) {
        guard let top = Self.topViewController() else { return }
        let controller = LivePlayerController(player: LivePlayer())
        activeController = controller
        let root = LiveStreamView(
            item: item,
            controller: controller,
            onSwitchToAV: { [weak self] avItem in
                self?.dismiss(animated: false) {
                    onSwitchToAV(avItem)
                }
            },
            onRequestClose: { [weak self] in
                self?.dismiss(animated: true)
            }
        ).environmentObject(store)
        // 使用系统标准 UIHostingController（不要子类化覆盖 prefersStatusBarHidden：
        // 真机出现过子类化后 SwiftUI @State/@Published 更新全部不重绘、胶囊停在初始 00:00/0 KB/s 的问题）。
        // 状态栏外观由 SwiftUI `.statusBarHidden(true)` + modalPresentationCapturesStatusBarAppearance 控制。
        let host = UIHostingController(rootView: root)
        host.modalPresentationStyle = .fullScreen
        host.modalPresentationCapturesStatusBarAppearance = true
        host.view.backgroundColor = .black
        presentedController = host
        top.present(host, animated: true)
    }

    func dismiss(animated: Bool = true, completion: (() -> Void)? = nil) {
        guard let vc = presentedController else {
            completion?()
            return
        }
        if vc.presentingViewController != nil {
            vc.dismiss(animated: animated, completion: completion)
        } else {
            completion?()
        }
    }

    private static func topViewController(base: UIViewController? = nil) -> UIViewController? {
        let root = base ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: \.isKeyWindow)?
            .rootViewController
        guard let root else { return nil }
        if let nav = root as? UINavigationController {
            return topViewController(base: nav.visibleViewController ?? nav)
        }
        if let tab = root as? UITabBarController {
            return topViewController(base: tab.selectedViewController ?? tab)
        }
        if let presented = root.presentedViewController {
            return topViewController(base: presented)
        }
        return root
    }
}
