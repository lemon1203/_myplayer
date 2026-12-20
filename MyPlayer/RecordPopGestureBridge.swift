import UIKit
import SwiftUI

/// 录屏回放页左边缘返回接管。
///
/// 之前用自己的 UIScreenEdgePanGestureRecognizer 抢系统手势，实际会被
/// UINavigationController.interactivePopGestureRecognizer 先吃掉，导致左滑从不触发。
/// 正确做法是直接接管系统返回手势的 delegate：
///  · 退出自动画中画开启 → 手势开始时走 requestExit()（PiP 真正成功才关页），并阻止系统直接 pop；
///  · 关闭 → 完全不干预，系统原生缩放返回照常。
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

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer is UIScreenEdgePanGestureRecognizer,
                  let bridge,
                  bridge.shouldIntercept?() == true else { return true }
            RecordAppLog.shared.log("左边缘返回手势触发，改走 requestExit（PiP 成功才关页）")
            bridge.onEdgeBack?()
            // 阻止系统直接 pop；PiP 成功后由 requestExit 内部的 dismiss 关页。
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        context.coordinator.bridge = view
        return view
    }

    func updateUIView(_ view: BridgeView, context: Context) {
        view.shouldIntercept = shouldIntercept
        view.onEdgeBack = onEdgeBack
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
