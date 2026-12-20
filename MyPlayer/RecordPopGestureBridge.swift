import UIKit
import SwiftUI

/// 录屏回放页左边缘返回接管：
/// 退出自动画中画开启时，系统左滑 pop 会绕过 requestExit()，导致「没进 PiP 却关页」。
/// 这里在那种情况下禁用系统 interactivePopGestureRecognizer，改用自己的边缘手势走
/// requestExit()（它保证 PiP 真正启动后才关页，失败就留在原页）。
/// 关闭退出自动画中画时完全不干预，系统原生缩放返回照常。
@MainActor
struct RecordPopGestureBridge: UIViewRepresentable {
    let shouldIntercept: () -> Bool
    let onEdgeBack: () -> Void

    final class BridgeView: UIView {
        var shouldIntercept: (() -> Bool)?
        var onEdgeBack: (() -> Void)?
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var bridge: BridgeView?
        private var systemPopWasEnabled = true

        @objc func edgePanned(_ gesture: UIScreenEdgePanGestureRecognizer) {
            guard gesture.state == .ended else { return }
            guard bridge?.shouldIntercept?() == true else { return }
            let dx = gesture.translation(in: gesture.view)
            guard dx.x >= 64, dx.x > abs(dx.y) else { return }
            RecordAppLog.shared.log("左边缘返回手势触发 dx=\(Int(dx.x))，走 requestExit")
            bridge?.onEdgeBack?()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // 退出自动画中画关闭时让系统原生返回手势照常工作，不互相阻塞。
            true
        }

        func setSystemPop(_ enabled: Bool, for nav: UINavigationController) {
            guard let pop = nav.interactivePopGestureRecognizer else { return }
            if enabled {
                pop.isEnabled = systemPopWasEnabled
            } else {
                systemPopWasEnabled = pop.isEnabled
                pop.isEnabled = false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.backgroundColor = .clear
        let edge = UIScreenEdgePanGestureRecognizer(target: context.coordinator,
                                                     action: #selector(Coordinator.edgePanned(_:)))
        edge.edges = .left
        edge.delegate = context.coordinator
        edge.cancelsTouchesInView = false
        view.addGestureRecognizer(edge)
        context.coordinator.bridge = view
        return view
    }

    func updateUIView(_ view: BridgeView, context: Context) {
        view.shouldIntercept = shouldIntercept
        view.onEdgeBack = onEdgeBack
        let intercept = shouldIntercept()
        DispatchQueue.main.async {
            guard let nav = view.recordNavigationController else { return }
            context.coordinator.setSystemPop(!intercept, for: nav)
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
