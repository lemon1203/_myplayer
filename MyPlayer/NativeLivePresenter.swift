import SwiftUI
import UIKit

/// UIKit 宿主控制器：让 SwiftUI 播放页的状态栏隐藏真正作用到 presented VC（与之前 fullScreenCover 布局一致，
/// 避免顶部中央时间/网速胶囊被状态栏/Dynamic Island 遮住）。
final class PlayerHostingController<Content: View>: UIHostingController<Content> {
    override var prefersStatusBarHidden: Bool { true }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
}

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
    private init() {}

    func present(item: StreamItem, store: StreamStore,
                 onSwitchToAV: @escaping (StreamItem) -> Void) {
        guard let top = Self.topViewController() else { return }
        let root = LiveStreamView(
            item: item,
            onSwitchToAV: { [weak self] avItem in
                self?.dismiss(animated: false) {
                    onSwitchToAV(avItem)
                }
            },
            onRequestClose: { [weak self] in
                self?.dismiss(animated: true)
            }
        ).environmentObject(store)
        let host = PlayerHostingController(rootView: root)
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
