import AVFoundation
import SwiftUI
import UIKit

/// 承载 KSME 显示层的 SwiftUI 包装（矩阵格与全屏宿主共用）。
struct LiveSurface: UIViewRepresentable {
    let view: UIView
    /// 矩阵格的显式尺寸；全屏宿主传 .zero，表示跟随 bounds。
    var size: CGSize = .zero

    func makeUIView(context: Context) -> UIView {
        let host = LiveSurfaceHostView(frame: .zero)
        host.backgroundColor = .clear
        host.clipsToBounds = true
        context.coordinator.install(view, in: host, size: size)
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let host = uiView as? LiveSurfaceHostView else { return }
        context.coordinator.install(view, in: host, size: size)
        if let layer = context.coordinator.current?.layer as? AVSampleBufferDisplayLayer,
           layer.status == .failed {
            layer.flush()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        private(set) weak var current: UIView?

        func install(_ view: UIView, in host: LiveSurfaceHostView, size: CGSize) {
            // 同一播放器在 2×2 → 3×3 时格子的 UIView 会被 SwiftUI 复用；
            // 同时检查宿主是否更换，并直接按目标尺寸重排显示层，避免沿用旧尺寸。
            if current !== view || view.superview !== host {
                current = view
                view.translatesAutoresizingMaskIntoConstraints = true
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                host.contentView = view
            }
            host.contentSize = size
            host.setNeedsLayout()
            host.layoutIfNeeded()
        }
    }
}

/// 显示层宿主：显式按目标尺寸设置子 view frame。
/// SwiftUI 切换矩阵列数时会复用前两格的宿主，直接重排比依赖 autoresizing / Auto Layout 更稳。
final class LiveSurfaceHostView: UIView {
    var contentView: UIView? {
        didSet {
            if let old = oldValue, old !== contentView { old.removeFromSuperview() }
            if let contentView, contentView.superview !== self { addSubview(contentView) }
            setNeedsLayout()
        }
    }

    var contentSize: CGSize = .zero {
        didSet {
            if oldValue != contentSize { setNeedsLayout() }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let contentView else { return }
        let target = contentSize.width > 0 && contentSize.height > 0 ? contentSize : bounds.size
        guard target.width > 0, target.height > 0 else { return }
        let rect = CGRect(origin: .zero, size: target)
        if contentView.frame != rect { contentView.frame = rect }
    }
}
