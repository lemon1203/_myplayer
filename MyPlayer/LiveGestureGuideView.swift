import UIKit

/// 手势控制引导层（对齐 iPlayer 截图）：纯展示，不拦截触摸。
final class LiveGestureGuideView: UIView {
    var topZone: CGRect = .zero { didSet { setNeedsDisplay(); setNeedsLayout() } }
    var lowerZone: CGRect = .zero { didSet { setNeedsDisplay(); setNeedsLayout() } }
    var progressZone: CGRect = .zero {
        didSet {
            let show = progressZone.width > 0 && progressZone.height > 0
            progressIcon.isHidden = !show
            progressTitle.isHidden = !show
            progressSubtitle.isHidden = !show
            setNeedsDisplay()
            setNeedsLayout()
        }
    }
    var topTitle = "下拉返回" {
        didSet {
            topLabel.text = topTitle
            setNeedsLayout()
        }
    }

    private let topIcon = UIImageView()
    private let topLabel = UILabel()
    private let brightnessIcon = UIImageView()
    private let brightnessTitle = UILabel()
    private let brightnessSubtitle = UILabel()
    private let volumeIcon = UIImageView()
    private let volumeTitle = UILabel()
    private let volumeSubtitle = UILabel()
    private let progressIcon = UIImageView()
    private let progressTitle = UILabel()
    private let progressSubtitle = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isHidden = true
        alpha = 0

        topIcon.image = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        topLabel.text = "下拉返回"
        brightnessIcon.image = UIImage(systemName: "sun.max", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular))
        brightnessTitle.text = "左半区上下滑动"
        brightnessSubtitle.text = "调节亮度"
        volumeIcon.image = UIImage(systemName: "speaker.wave.2", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular))
        volumeTitle.text = "右半区上下滑动"
        volumeSubtitle.text = "调节音量"
        progressIcon.image = UIImage(systemName: "arrow.left.and.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .regular))
        progressTitle.text = "底部左右滑动"
        progressSubtitle.text = "调节播放进度"
        for view in [progressIcon, progressTitle, progressSubtitle] { view.isHidden = true }

        for icon in [topIcon, brightnessIcon, volumeIcon, progressIcon] {
            icon.tintColor = UIColor.white.withAlphaComponent(0.56)
            icon.contentMode = .center
            addSubview(icon)
        }
        topLabel.font = .systemFont(ofSize: 13, weight: .regular)
        topLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        topLabel.textAlignment = .center
        brightnessTitle.font = .systemFont(ofSize: 13, weight: .regular)
        brightnessTitle.textColor = UIColor.white.withAlphaComponent(0.55)
        brightnessTitle.textAlignment = .center
        brightnessSubtitle.font = .systemFont(ofSize: 11, weight: .regular)
        brightnessSubtitle.textColor = UIColor.white.withAlphaComponent(0.38)
        brightnessSubtitle.textAlignment = .center
        volumeTitle.font = .systemFont(ofSize: 13, weight: .regular)
        volumeTitle.textColor = UIColor.white.withAlphaComponent(0.55)
        volumeTitle.textAlignment = .center
        volumeSubtitle.font = .systemFont(ofSize: 11, weight: .regular)
        volumeSubtitle.textColor = UIColor.white.withAlphaComponent(0.38)
        volumeSubtitle.textAlignment = .center
        progressTitle.font = .systemFont(ofSize: 13, weight: .regular)
        progressTitle.textColor = UIColor.white.withAlphaComponent(0.55)
        progressTitle.textAlignment = .center
        progressSubtitle.font = .systemFont(ofSize: 11, weight: .regular)
        progressSubtitle.textColor = UIColor.white.withAlphaComponent(0.38)
        progressSubtitle.textAlignment = .center
        addSubview(topLabel)
        addSubview(brightnessTitle)
        addSubview(brightnessSubtitle)
        addSubview(volumeTitle)
        addSubview(volumeSubtitle)
        addSubview(progressTitle)
        addSubview(progressSubtitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.25).cgColor)
        context.setLineWidth(1.5)
        context.setLineDash(phase: 0, lengths: [5, 5])
        for zone in [topZone, lowerZone, progressZone] where zone.width > 0 && zone.height > 0 {
            context.addPath(UIBezierPath(roundedRect: zone, cornerRadius: 18).cgPath)
        }
        context.strokePath()
        context.restoreGState()

        guard lowerZone.height > 0 else { return }
        context.saveGState()
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.20).cgColor)
        context.setLineWidth(1)
        let midX = lowerZone.midX
        context.move(to: CGPoint(x: midX, y: lowerZone.minY + 14))
        context.addLine(to: CGPoint(x: midX, y: lowerZone.maxY - 14))
        context.strokePath()
        context.restoreGState()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard topZone.width > 0, lowerZone.width > 0 else { return }

        let topTextWidth = ceil(topLabel.intrinsicContentSize.width)
        let topGroupWidth = 18 + 6 + topTextWidth
        let topStartX = topZone.midX - topGroupWidth / 2
        topIcon.frame = CGRect(x: topStartX, y: topZone.midY - 10, width: 18, height: 20)
        topLabel.frame = CGRect(x: topStartX + 24, y: topZone.midY - 10, width: topTextWidth, height: 20)

        let leftCenterX = lowerZone.minX + lowerZone.width * 0.25
        let rightCenterX = lowerZone.minX + lowerZone.width * 0.75
        let centerY = lowerZone.midY
        brightnessIcon.frame = CGRect(x: leftCenterX - 18, y: centerY - 36, width: 36, height: 26)
        brightnessTitle.frame = CGRect(x: leftCenterX - 75, y: centerY - 2, width: 150, height: 18)
        brightnessSubtitle.frame = CGRect(x: leftCenterX - 70, y: centerY + 17, width: 140, height: 16)
        volumeIcon.frame = CGRect(x: rightCenterX - 18, y: centerY - 36, width: 36, height: 26)
        volumeTitle.frame = CGRect(x: rightCenterX - 75, y: centerY - 2, width: 150, height: 18)
        volumeSubtitle.frame = CGRect(x: rightCenterX - 70, y: centerY + 17, width: 140, height: 16)

        guard progressZone.width > 0, progressZone.height > 0 else { return }
        let progressCenterX = progressZone.midX
        let progressCenterY = progressZone.midY
        progressIcon.frame = CGRect(x: progressCenterX - 18, y: progressCenterY - 36, width: 36, height: 26)
        progressTitle.frame = CGRect(x: progressCenterX - 75, y: progressCenterY - 2, width: 150, height: 18)
        progressSubtitle.frame = CGRect(x: progressCenterX - 70, y: progressCenterY + 17, width: 140, height: 16)
    }
}
