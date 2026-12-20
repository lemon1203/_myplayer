import UIKit

/// UIKit 播放页的播放器控件玻璃背景。
///
/// 对照 `Theme.swift` 的 `playerChromeBackground`：
///   · iOS 26：系统 `UIGlassEffect(.regular)` + App 固定白 8% tint；
///   · 低版本：系统 `.systemUltraThinMaterialDark`；
///   · 增强对比/减少透明：`Theme.playerChromeOpaque` 实心底。
/// 玻璃只负责背景材质，不参与按钮命中或任何播放/PiP 逻辑。
final class LiveGlassSurfaceView: UIView {
    enum RadiusRule {
        case capsule
        case fixed(CGFloat)
    }

    static let installedTag = 0x4D504752

    private let radiusRule: RadiusRule
    private let showsRimAndShadow: Bool
    private let effectView = UIVisualEffectView()
    private let rimLayer = CAGradientLayer()
    private let rimMask = CAShapeLayer()
    private var appliedOpaque: Bool?

    init(radiusRule: RadiusRule, showsRimAndShadow: Bool = true) {
        self.radiusRule = radiusRule
        self.showsRimAndShadow = showsRimAndShadow
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        if !showsRimAndShadow { isOpaque = false }
        // 播放器 chrome 固定深色玻璃与白图标，不跟随 App 主题切换（对齐 Theme.playerChromeBackground）。
        overrideUserInterfaceStyle = .dark
        backgroundColor = .clear
        clipsToBounds = false
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = showsRimAndShadow ? 0.30 : 0
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 4)

        effectView.isUserInteractionEnabled = false
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.tintColor = UIColor.white.withAlphaComponent(0.08)
            glass.isInteractive = false
            effectView.effect = glass
        } else {
            effectView.effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        }
        addSubview(effectView)

        rimLayer.startPoint = CGPoint(x: 0, y: 0)
        rimLayer.endPoint = CGPoint(x: 1, y: 1)
        rimMask.fillColor = UIColor.clear.cgColor
        rimMask.strokeColor = UIColor.black.cgColor
        rimLayer.mask = rimMask
        rimLayer.isHidden = !showsRimAndShadow
        layer.addSublayer(rimLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func install(on control: UIView, radiusRule: RadiusRule = .capsule) {
        if control.viewWithTag(installedTag) is LiveGlassSurfaceView { return }
        control.backgroundColor = .clear
        control.clipsToBounds = false
        let surface = LiveGlassSurfaceView(radiusRule: radiusRule)
        surface.tag = installedTag
        surface.translatesAutoresizingMaskIntoConstraints = false
        control.insertSubview(surface, at: 0)
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: control.topAnchor),
            surface.leadingAnchor.constraint(equalTo: control.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: control.trailingAnchor),
            surface.bottomAnchor.constraint(equalTo: control.bottomAnchor),
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }

        let radius: CGFloat
        switch radiusRule {
        case .capsule:
            radius = min(size.width, size.height) / 2
        case .fixed(let value):
            radius = min(value, min(size.width, size.height) / 2)
        }

        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        effectView.frame = bounds
        effectView.layer.cornerRadius = radius
        effectView.layer.cornerCurve = .continuous
        effectView.clipsToBounds = true

        let opaque = UIAccessibility.isReduceTransparencyEnabled || UIAccessibility.isDarkerSystemColorsEnabled
        if appliedOpaque != opaque {
            appliedOpaque = opaque
            effectView.isHidden = opaque
            backgroundColor = opaque ? UIColor(red: 36.0 / 255.0, green: 36.0 / 255.0, blue: 38.0 / 255.0, alpha: 1) : .clear
            layer.shadowRadius = opaque ? 8 : 10
            layer.shadowOffset = CGSize(width: 0, height: opaque ? 3 : 4)
        }

        guard showsRimAndShadow else {
            layer.shadowOpacity = 0
            return
        }

        rimLayer.frame = bounds
        let highContrast = UIAccessibility.isDarkerSystemColorsEnabled
        if opaque {
            let stroke = UIColor.white.withAlphaComponent(0.22).cgColor
            rimLayer.colors = [stroke, stroke]
            rimMask.lineWidth = highContrast ? 1.2 : 0.8
        } else {
            rimLayer.colors = [
                UIColor.white.withAlphaComponent(0.28).cgColor,
                UIColor.white.withAlphaComponent(0.06).cgColor,
            ]
            rimMask.lineWidth = 0.8
        }
        let rimRect = bounds.insetBy(dx: 0.4, dy: 0.4)
        rimMask.frame = bounds
        rimMask.path = UIBezierPath(roundedRect: rimRect, cornerRadius: max(0, radius - 0.4)).cgPath
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
    }
}
