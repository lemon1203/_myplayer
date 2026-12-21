import SwiftUI
import UIKit

/// 第三层：正常直播的 SwiftUI 呈现请求。
///
/// 值与入口范围、条目、是否领养矩阵播放器绑定；Hashable 仅按本次展示 id，
/// 这样同一请求可在 PiP 恢复时重新入栈，而不会另起播放器。
struct NativeLiveRoute: Identifiable, Hashable {
    let id: UUID
    let item: StreamItem
    let scope: LibraryScope
    let adoptedPlayer: LivePlayer?
    let adoptedSlot: Int?
    /// 系统 zoom 的匹配源 id，对应来源卡片／矩阵格的 matchedTransitionSource。
    let sourceID: String
    let onItemChanged: ((StreamItem) -> Void)?
    let onDetach: (() -> Void)?
    let onPictureInPictureBegan: (() -> Void)?
    let onPictureInPictureResumed: (() -> Void)?
    let onPictureInPictureTerminated: (() -> Void)?

    init(item: StreamItem,
         scope: LibraryScope,
         sourceID: String,
         adoptedPlayer: LivePlayer? = nil,
         adoptedSlot: Int? = nil,
         onItemChanged: ((StreamItem) -> Void)? = nil,
         onDetach: (() -> Void)? = nil,
         onPictureInPictureBegan: (() -> Void)? = nil,
         onPictureInPictureResumed: (() -> Void)? = nil,
         onPictureInPictureTerminated: (() -> Void)? = nil) {
        self.id = UUID()
        self.item = item
        self.scope = scope
        self.sourceID = sourceID
        self.adoptedPlayer = adoptedPlayer
        self.adoptedSlot = adoptedSlot
        self.onItemChanged = onItemChanged
        self.onDetach = onDetach
        self.onPictureInPictureBegan = onPictureInPictureBegan
        self.onPictureInPictureResumed = onPictureInPictureResumed
        self.onPictureInPictureTerminated = onPictureInPictureTerminated
    }

    static func == (lhs: NativeLiveRoute, rhs: NativeLiveRoute) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// SwiftUI 导航 destination 内容：承载同一套 UIKit 播控页，但退页／恢复由 binding 驱动。
struct NativeLivePlayerDestination: View {
    let route: NativeLiveRoute
    let store: StreamStore
    let namespace: Namespace.ID
    let onDismissRequested: () -> Void
    let onRestoreRequested: () -> Void
    let onExternalAVRequested: (StreamItem) -> Void
    let onHostDismantled: () -> Void

    @State private var hostBox = NativeLiveHostBox()

    var body: some View {
        let box = hostBox
        NativeLivePlayerHost(route: route,
                             store: store,
                             hostBox: hostBox,
                             onDismissRequested: onDismissRequested,
                             onRestoreRequested: onRestoreRequested,
                             onExternalAVRequested: onExternalAVRequested,
                             onHostDismantled: onHostDismantled)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                LivePopGestureBridge(
                    shouldIntercept: { [weak box] in
                        box?.controller?.shouldInterceptSwiftUISystemEdgePop() == true
                    },
                    onEdgeBack: { [weak box] in
                        box?.controller?.handleSwiftUISystemEdgeBack()
                    }
                )
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
            }
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(.hidden, for: .tabBar)
            .navigationTransition(.zoom(sourceID: route.sourceID, in: namespace))
    }
}

/// SwiftUI 视图更新期间只写弱引用，手势回调再读取当前控制器。
final class NativeLiveHostBox {
    weak var controller: LiveUIKitPlayerController?
}

private struct NativeLivePlayerHost: UIViewControllerRepresentable {
    let route: NativeLiveRoute
    let store: StreamStore
    let hostBox: NativeLiveHostBox
    let onDismissRequested: () -> Void
    let onRestoreRequested: () -> Void
    let onExternalAVRequested: (StreamItem) -> Void
    let onHostDismantled: () -> Void

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.routeID = route.id
        return coordinator
    }

    func makeUIViewController(context: Context) -> LiveUIKitPlayerController {
        let controller: LiveUIKitPlayerController
        let restored = LivePictureInPictureSession.shared.claimRestoredController(routeID: route.id)
        let wasRestored = restored != nil
        if let restored {
            controller = restored
            AppLog.shared.log("直播 PiP 恢复：SwiftUI 重新入栈并取回同一 UIKit 控制器")
        } else {
            controller = LiveUIKitPlayerController(
                item: route.item,
                store: store,
                adopting: route.adoptedPlayer,
                libraryScope: route.scope,
                externalDisplay: route.adoptedPlayer == nil ? nil : SBDisplayView(),
                onItemChanged: route.onItemChanged,
                onDetach: route.onDetach
            )
        }
        installHostCallbacks(on: controller, hostToken: context.coordinator.hostToken)
        context.coordinator.controller = controller
        hostBox.controller = controller
        if wasRestored {
            controller.didReattachSwiftUIHostAfterPictureInPicture(
                routeID: route.id, hostToken: context.coordinator.hostToken)
        }
        return controller
    }

    func updateUIViewController(_ controller: LiveUIKitPlayerController, context: Context) {
        installHostCallbacks(on: controller, hostToken: context.coordinator.hostToken)
        // 极快 PiP 恢复时 SwiftUI 可能复用尚未销毁的旧 host，只走 update 而不重新 make；
        // 仅当控制器明确在等待恢复入栈时交回所有权，不能在首次 detach 的普通 update 误清保活。
        if controller.isAwaitingSwiftUIRestoreAttachment(routeID: route.id),
           LivePictureInPictureSession.shared.claimRestoredController(routeID: route.id) === controller {
            controller.didReattachSwiftUIHostAfterPictureInPicture(
                routeID: route.id, hostToken: context.coordinator.hostToken)
        }
        context.coordinator.controller = controller
        hostBox.controller = controller
    }

    static func dismantleUIViewController(_ controller: LiveUIKitPlayerController,
                                          coordinator: Coordinator) {
        coordinator.controller = nil
        controller.dismantleSwiftUIHost(routeID: coordinator.routeID,
                                        hostToken: coordinator.hostToken)
    }

    private func installHostCallbacks(on controller: LiveUIKitPlayerController, hostToken: UUID) {
        controller.installSwiftUIHost(
            routeID: route.id,
            hostToken: hostToken,
            onRequestDismiss: onDismissRequested,
            onRequestRestore: onRestoreRequested,
            onRequestExternalAV: onExternalAVRequested,
            onHostDismantled: onHostDismantled,
            onPictureInPictureBegan: route.onPictureInPictureBegan,
            onPictureInPictureResumed: route.onPictureInPictureResumed,
            onPictureInPictureTerminated: route.onPictureInPictureTerminated
        )
    }

    final class Coordinator {
        weak var controller: LiveUIKitPlayerController?
        var routeID: UUID?
        let hostToken = UUID()
    }
}
