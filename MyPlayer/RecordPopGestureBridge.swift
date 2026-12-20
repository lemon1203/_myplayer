import UIKit
import SwiftUI

/// 拦截系统导航的左边缘返回手势：退出自动画中画开启时，在页面被系统 pop 之前
/// 先启动 PiP 并把播放器交给页面外保活会话，这样左滑返回和点返回按钮语义一致。
///
/// 不替换系统返回手势本身，只在 shouldBegin 时插入 PiP 启动；系统缩放转场与跟手动画照常。
@MainActor
struct RecordPopGestureBridge: UIViewRepresentable {
    let shouldStartPiP: () -> Bool
    let startPiP: () -> Void

    final class BridgeView: UIView {
        var shouldStartPiP: (() -> Bool)?
        var startPiP: (() -> Void)?
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var bridge: BridgeView?

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer is UIScreenEdgePanGestureRecognizer,
                  let bridge,
                  bridge.shouldStartPiP?() == true else { return true }
            bridge.startPiP?()
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: BridgeView, context: Context) {
        view.shouldStartPiP = shouldStartPiP
        view.startPiP = startPiP
        context.coordinator.bridge = view
        DispatchQueue.main.async {
            guard let nav = view.recordNavigationController,
                  let pop = nav.interactivePopGestureRecognizer,
                  pop.delegate !== context.coordinator else { return }
            pop.delegate = context.coordinator
        }
    }
}

private extension UIView {
    var recordNavigationController: UINavigationController? {
        var responder: UIResponder? = self
        while let next = responder {
            if let nav = next as? UINavigationController { return nav }
            responder = next.next
        }
        return nil
    }
}
