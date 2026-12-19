import UIKit

/// 正常直播单播入口：与 KSPlayer 官方 `DetailViewController` 相同的纯 UIKit
/// `UIViewController` 播放宿主，由系统标准 modal presentation 呈现。
/// 不从 SwiftUI `UIViewControllerRepresentable` 包装 SwiftUI 播放页。
@MainActor
enum LiveUIKitPresenter {
    static func present(item: StreamItem, store: StreamStore = .shared,
                        scope: LibraryScope = .normal) {
        guard let presenter = PlayerChrome.topViewController() else {
            AppLog.shared.log("直播页呈现失败：找不到顶层 UIViewController")
            return
        }
        if presenter is LiveUIKitPlayerController { return }
        let controller = LiveUIKitPlayerController(item: item, store: store, libraryScope: scope)
        presenter.present(controller, animated: true)
    }

    /// 矩阵单格进入单播：沿用已在播的 LivePlayer，不重启连接；进入/退出时只切换 KSPlayer 输出视图的宿主，
    /// 与原矩阵采用的 bindDisplayView 约定一致。PiP 仍由 KSPlayer 原生 true 路径处理。
    static func presentAdopting(item: StreamItem, player: LivePlayer, store: StreamStore = .shared,
                                scope: LibraryScope = .normal,
                                onItemChanged: @escaping (StreamItem) -> Void,
                                onDetach: @escaping () -> Void) {
        guard let presenter = PlayerChrome.topViewController() else {
            AppLog.shared.log("矩阵单播呈现失败：找不到顶层 UIViewController")
            return
        }
        if presenter is LiveUIKitPlayerController { return }
        player.pipPopsPlayerPage = true
        let controller = LiveUIKitPlayerController(item: item, store: store, adopting: player,
                                                  libraryScope: scope,
                                                  externalDisplay: SBDisplayView(),
                                                  onItemChanged: onItemChanged,
                                                  onDetach: onDetach)
        presenter.present(controller, animated: true)
    }
}
