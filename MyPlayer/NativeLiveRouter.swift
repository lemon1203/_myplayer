import SwiftUI
import UIKit

/// 按 KSPlayer iOS Demo 的呈现结构：App 根页面由真正的 UIKit UINavigationController 持有，
/// 正常直播播放页作为 UIViewController push 进同一个导航栈。
/// KSPictureInPictureController 的 popViewController / pushViewController 直接作用于这个 UIKit 栈，
/// 不再与 SwiftUI NavigationStack(path:) 的内部状态冲突。
final class NativeLiveRouter {
    static let shared = NativeLiveRouter()
    private weak var navigationController: UINavigationController?
    private var playerController: UIHostingController<AnyView>?
    private init() {}

    func install(navigationController: UINavigationController) {
        self.navigationController = navigationController
        navigationController.setNavigationBarHidden(true, animated: false)
    }

    @MainActor
    func push(item: StreamItem) {
        guard let navigationController else { return }
        // 先把上一页播放控制器从栈里清掉，避免连续点击叠多个播放页
        if let existing = playerController, navigationController.viewControllers.contains(existing) {
            navigationController.popToRootViewController(animated: false)
        }
        let playerView = LiveStreamView(
            item: item,
            onSwitchToAV: { avItem in
                NativeLiveRouter.shared.pop(animated: false)
                DispatchQueue.main.async {
                    StreamStore.shared.pendingAVPlayback = avItem
                }
            },
            onRequestClose: {
                NativeLiveRouter.shared.pop(animated: true)
            }
        )
        .environmentObject(StreamStore.shared)
        let host = UIHostingController(rootView: AnyView(playerView))
        host.view.backgroundColor = .black
        playerController = host
        navigationController.pushViewController(host, animated: true)
    }

    @MainActor
    func pop(animated: Bool = true) {
        guard let navigationController else { return }
        if navigationController.viewControllers.count > 1 {
            navigationController.popViewController(animated: animated)
        }
    }
}

/// App 根宿主：UINavigationController(rootViewController: UIHostingController(RootView))。
struct UIKitNavigationRoot<Content: View>: UIViewControllerRepresentable {
    let content: Content
    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .black
        let nav = UINavigationController(rootViewController: host)
        nav.setNavigationBarHidden(true, animated: false)
        nav.view.backgroundColor = .black
        NativeLiveRouter.shared.install(navigationController: nav)
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}
}
