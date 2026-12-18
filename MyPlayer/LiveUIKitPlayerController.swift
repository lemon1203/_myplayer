import AVFoundation
import AVKit
import Combine
import UIKit

/// 纯 UIKit 模态播放页承载的直播界面。
///
/// 播放/PiP/录制内核完全沿用现有 LivePlayer → KSMEPlayerAdapter → vendored KSPlayer。
/// 页面直接由 UIViewController 承载，配合 KSPlayer `isPipPopViewController = true`：
///   · PiP 启动：KSPlayer 原生 dismiss 当前页，露出真正的 SwiftUI 媒体库；
///   · PiP 恢复：KSPlayer 原生重新 present 同一个 UIKit 页面；
///   · 从 PiP 关闭：页面释放、播放器随之清理，不需要自定义恢复通知/轮询/播放器托管。
/// 这里是原 SwiftUI LiveStreamView 业务控件的 UIKit 移植，不包含自研播放或 PiP 状态机。
final class LiveUIKitPlayerController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private let store: StreamStore
    private var current: StreamItem
    private let player: LivePlayer
    private let ownsPlayer: Bool
    private let externalDisplay: SBDisplayView?
    private let onItemChanged: ((StreamItem) -> Void)?
    private let onDetachFromAdoptedPlayer: (() -> Void)?
    private let onExternalAVSwitch: ((StreamItem) -> Void)?

    private var didStartPlayback = false
    private var didFinish = false

    // MARK: 播放状态（由 LivePlayer 回调驱动）
    private var stateName = "idle"
    private var detail: String?
    private var fps: Double = 0
    private var bytes: Int = 0
    private var speed: Double = 0
    private var isPlaying = false
    private var metrics = PlaybackMetrics()

    // MARK: 业务状态
    private var gesturesEnabled = true
    private var gestureActive = false
    private var gestureStartVolume: Float = 1
    private var gestureStartBrightness: CGFloat = 0.5
    private var panStartX: CGFloat = 0
    private var lockHintShown = false
    private var volume: Float = 1
    private var fillMode = 0
    private var recording = false
    private var recordStartedAt: Date?
    private var controlsVisible = true
    private var lockOnlyVisible = false
    private var showMoreMenu = false
    private var showPlaylist = false
    private var showDebug = false

    private var hideControlsTask: DispatchWorkItem?
    private var hideLockOnlyTask: DispatchWorkItem?
    private var hintClearTask: DispatchWorkItem?
    private var toastClearTask: DispatchWorkItem?
    private var toastToken: UInt64 = 0
    private var uiTimer: Timer?
    private var feedbackCancellable: AnyCancellable?

    // MARK: 视图
    private let gestureLayer = UIView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let topBar = UIView()
    private let backButton = UIButton(type: .system)
    private let moreButton = UIButton(type: .system)
    private let capsuleLabel = LivePaddedLabel(insets: UIEdgeInsets(top: 8, left: 16, bottom: 8, right: 16))
    private let leftStack = UIStackView()
    private let lockButton = UIButton(type: .system)
    private let playlistButton = UIButton(type: .system)
    private let bottomDock = UIView()
    private let screenshotButton = UIButton(type: .system)
    private let recordButton = UIButton(type: .system)
    private let playPauseButton = UIButton(type: .system)
    private let pipButton = UIButton(type: .system)
    private let fullscreenButton = UIButton(type: .system)
    private let lockOnlyButton = UIButton(type: .system)
    private let errorDim = UIView()
    private let errorStack = UIStackView()
    private let errorLabel = UILabel()
    private let errorButtonRow = UIStackView()
    private let reconnectButton = UIButton(type: .system)
    private let errorBackButton = UIButton(type: .system)
    private let menuScrim = UIControl()
    private let menuPanel = UIView()
    private let menuScroll = UIScrollView()
    private let menuContentView = UIView()
    private var menuContentHeight: CGFloat = 0
    private let debugPanel = UIView()
    private let debugLabel = UILabel()
    private let debugCopyButton = UIButton(type: .system)
    private let debugCloseButton = UIButton(type: .system)
    private let hintLabel = LivePaddedLabel(insets: UIEdgeInsets(top: 11, left: 18, bottom: 11, right: 18))
    private let toastLabel = LivePaddedLabel(insets: UIEdgeInsets(top: 10, left: 16, bottom: 10, right: 16))
    private var chromeViews: [UIView] = []
    private var dockButtons: [UIButton] = []

    private var displayView: UIView {
        externalDisplay ?? player.displayView
    }

    // MARK: - 生命周期

    init(item: StreamItem, store: StreamStore = .shared, adopting player: LivePlayer? = nil,
         externalDisplay: SBDisplayView? = nil,
         onItemChanged: ((StreamItem) -> Void)? = nil,
         onDetach: (() -> Void)? = nil,
         onSwitchToAV: ((StreamItem) -> Void)? = nil) {
        self.store = store
        self.current = item
        let resolvedPlayer = player ?? LivePlayer()
        self.player = resolvedPlayer
        self.ownsPlayer = player == nil
        self.externalDisplay = externalDisplay
        self.onItemChanged = onItemChanged
        self.onDetachFromAdoptedPlayer = onDetach
        self.onExternalAVSwitch = onSwitchToAV
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalPresentationCapturesStatusBarAppearance = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        uiTimer?.invalidate()
        hideControlsTask?.cancel()
        hideLockOnlyTask?.cancel()
        hintClearTask?.cancel()
        toastClearTask?.cancel()
        feedbackCancellable?.cancel()
        if ownsPlayer {
            if !didFinish {
                player.stop()
                player.disableNowPlaying()
                DispatchQueue.main.async {
                    PlayerChrome.restoreOrientationAfterFullscreen()
                }
            }
        } else if !didFinish {
            onDetachFromAdoptedPlayer?()
        }
    }

    override var prefersStatusBarHidden: Bool { true }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        AppDelegate.allowRotation ? .allButUpsideDown : AppDelegate.manualOrientation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.clipsToBounds = true
        configureDisplay()
        configureChrome()
        bindPlayerCallbacks()
        subscribeFeedback()
        refreshStateUI()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStartPlayback else {
            // 从 PiP 恢复时是同一个 VC 重新被 KSPlayer present：不重复 start，只恢复控件可见性。
            if ownsPlayer {
                setControlsVisible(true, animated: false)
                scheduleControlsHide()
            }
            return
        }
        didStartPlayback = true
        configureCoverCaptureRule()
        startUITimer()
        if !ownsPlayer {
            isPlaying = !player.paused
            recording = player.isRecordingNow
            if recording { recordStartedAt = Date() }
            updatePlayPauseButton()
            updateRecordButton()
        }
        player.enableNowPlaying(title: current.displayName)
        AppLog.shared.log("直播开播 \(current.url.stableHash)")
        setControlsVisible(true, animated: false)
        player.setFillMode(fillMode)
        scheduleControlsHide()
        if ownsPlayer {
            // 只有真实 UIViewController 模态页才启用 KSPlayer 的 UIKit 导航型 PiP。
            player.pipPopsPlayerPage = true
            if let url = URL(string: current.url) {
                player.start(url: url)
            } else {
                detail = "地址不合法：请检查直播地址后返回"
                stateName = "failed"
                refreshStateUI()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // 不在 viewWillDisappear/viewDidDisappear 里 stop：KSPlayer 启动 PiP 时会主动 dismiss 本页，
        // 恢复时是同一个 VC 被重新 present；真正的关闭/释放由 closeNormally()/deinit 处理。
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // 正常关闭/切 AV 已在 cleanupPlayerIfNeeded 中恢复；这里覆盖 PiP 启动导致的暂时退场，避免库页被锁在横屏。
        if !didFinish {
            PlayerChrome.restoreOrientationAfterFullscreen()
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutChrome()
    }

    private func configureDisplay() {
        if !ownsPlayer, let externalDisplay {
            player.bindDisplayView(externalDisplay)
        }
        let display = displayView
        display.removeFromSuperview()
        display.frame = view.bounds
        display.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(display)
        gestureLayer.backgroundColor = .clear
        gestureLayer.frame = view.bounds
        gestureLayer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(gestureLayer)
    }

    // MARK: - 键盘/播放回调

    private func bindPlayerCallbacks() {
        player.onState = { [weak self] state, detail in
            DispatchQueue.main.async { self?.handlePlayerState(state, detail: detail) }
        }
        player.onStats = { [weak self] fps, bytes in
            DispatchQueue.main.async {
                guard let self else { return }
                self.fps = fps
                self.bytes = bytes
                if self.showDebug { self.refreshDebugPanel() }
            }
        }
        player.onSpeed = { [weak self] speed in
            DispatchQueue.main.async {
                guard let self else { return }
                self.speed = speed
                self.refreshCapsule()
            }
        }
        player.onPlaying = { [weak self] playing in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isPlaying = playing
                self.updatePlayPauseButton()
            }
        }
        player.onMetrics = { [weak self] metrics in
            DispatchQueue.main.async {
                guard let self else { return }
                self.metrics = metrics
                if self.showDebug { self.refreshDebugPanel() }
            }
        }
        player.onPictureInPictureFailed = { [weak self] message in
            DispatchQueue.main.async { self?.showToast("画中画不可用：\(message)", seconds: 3) }
        }
    }

    private func subscribeFeedback() {
        feedbackCancellable = store.$feedbackMessage
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                guard let message, !message.isEmpty else { return }
                self?.showToast(message, seconds: 3)
            }
    }

    private func configureCoverCaptureRule() {
        let defaults = UserDefaults.standard
        let showCover = defaults.object(forKey: "showCover") == nil ? true : defaults.bool(forKey: "showCover")
        let autoUpdate = defaults.object(forKey: "autoUpdateCover") == nil ? false : defaults.bool(forKey: "autoUpdateCover")
        let hasCustom = current.coverImage?.isEmpty == false
        let hasLocal = current.localCoverURL != nil
        player.allowCoverCapture = showCover && !hasCustom && (autoUpdate || !hasLocal)
    }

    private func handlePlayerState(_ state: LivePlayer.State, detail: String?) {
        stateName = state.rawValue
        self.detail = detail
        refreshStateUI()
    }

    private func refreshStateUI() {
        if stateName == "connecting" {
            spinner.isHidden = false
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
            spinner.isHidden = true
        }
        let showError = stateName == "failed" || stateName == "closed"
        errorDim.isHidden = !showError
        errorStack.isHidden = !showError
        if showError {
            errorLabel.text = detail ?? "播放失败"
            view.setNeedsLayout()
        }
        refreshCapsule()
    }

    private func startUITimer() {
        uiTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.uiTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        uiTimer = timer
    }

    private func uiTick() {
        // 录制结束可能由落盘失败、对端断流等外部事件触发；周期同步按钮与计时。
        if recording {
            if let started = recordStartedAt {
                let elapsed = Date().timeIntervalSince(started)
                let limit = maxRecordSeconds
                if limit > 0, elapsed >= Double(limit) {
                    player.stopRecording()
                    recording = false
                    recordStartedAt = nil
                    updateRecordButton()
                    view.setNeedsLayout()
                    showToast("已达录制时长上限（\(limit / 60) 分钟），正在保存录制…", seconds: 3)
                    return
                }
                if !player.isRecordingNow, elapsed > 0.75 {
                    recording = false
                    recordStartedAt = nil
                    updateRecordButton()
                    view.setNeedsLayout()
                    return
                }
            }
            updateRecordButton()
        } else if player.isRecordingNow, !ownsPlayer {
            recording = true
            recordStartedAt = Date()
            updateRecordButton()
            view.setNeedsLayout()
        }
        refreshCapsule()
    }

    // MARK: - 关闭与清理

    private func cleanupPlayerIfNeeded() {
        guard !didFinish else { return }
        didFinish = true
        uiTimer?.invalidate()
        uiTimer = nil
        hideControlsTask?.cancel()
        hideLockOnlyTask?.cancel()
        hintClearTask?.cancel()
        toastClearTask?.cancel()
        feedbackCancellable?.cancel()
        PlayerChrome.restoreOrientationAfterFullscreen()
        if ownsPlayer {
            player.disableNowPlaying()
            player.stop()
        } else if let onDetachFromAdoptedPlayer {
            onDetachFromAdoptedPlayer()
        }
    }

    private func closeNormally() {
        cleanupPlayerIfNeeded()
        dismiss(animated: true)
    }

    private func handleBackButton() {
        let defaults = UserDefaults.standard
        let exitAuto = defaults.object(forKey: "exitAutoPiP") == nil ? false : defaults.bool(forKey: "exitAutoPiP")
        if exitAuto, player.pipSupported {
            enterPictureInPicture()
        } else {
            closeNormally()
        }
    }

    private func enterPictureInPicture() {
        guard player.pipSupported else {
            showToast("设备不支持画中画：请换用支持画中画的系统版本或设备", seconds: 3)
            return
        }
        player.startPictureInPictureOnExit()
    }

    private func switchToExternalAV(_ item: StreamItem) {
        cleanupPlayerIfNeeded()
        let external = onExternalAVSwitch
        dismiss(animated: true) {
            if let external {
                external(item)
            } else {
                DispatchQueue.main.async {
                    StreamStore.shared.pendingAVPlayback = item
                }
            }
        }
    }
}

/// UILabel 的内边距封装：纯 UIKit 胶囊标签使用。
private final class LivePaddedLabel: UILabel {
    private let insets: UIEdgeInsets

    init(insets: UIEdgeInsets) {
        self.insets = insets
        super.init(frame: .zero)
        clipsToBounds = true
        numberOfLines = 0
        textAlignment = .center
        textColor = .white
        backgroundColor = UIColor.black.withAlphaComponent(0.56)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        let base = super.intrinsicContentSize
        return CGSize(width: base.width + insets.left + insets.right,
                      height: base.height + insets.top + insets.bottom)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let available = CGSize(width: max(0, size.width - insets.left - insets.right),
                               height: max(0, size.height - insets.top - insets.bottom))
        let fitted = super.sizeThatFits(available)
        return CGSize(width: min(size.width, fitted.width + insets.left + insets.right),
                      height: min(size.height, fitted.height + insets.top + insets.bottom))
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }
}

// MARK: - 纯 UIKit 布局

extension LiveUIKitPlayerController {
    func layoutChrome() {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        displayView.frame = bounds
        gestureLayer.frame = bounds
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)

        let safeTop = view.safeAreaInsets.top
        let safeBottom = view.safeAreaInsets.bottom
        topBar.frame = CGRect(x: 16, y: safeTop + 4, width: max(0, bounds.width - 32), height: 44)
        backButton.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        moreButton.frame = CGRect(x: max(0, topBar.bounds.width - 44), y: 0, width: 44, height: 44)
        let capsuleFit = capsuleLabel.sizeThatFits(CGSize(width: 230, height: 40))
        let capsuleWidth = min(230, max(150, ceil(capsuleFit.width)))
        capsuleLabel.frame = CGRect(x: (topBar.bounds.width - capsuleWidth) / 2, y: 4, width: capsuleWidth, height: 36)

        let spacing: CGFloat = 6
        let padding: CGFloat = 8
        let dockHeight: CGFloat = 56
        let preferredWeights: [CGFloat] = [recording ? 104 : 44, 44, 44, 44, 44]
        let weightSum = preferredWeights.reduce(0, +)
        let preferredDockWidth = weightSum + spacing * CGFloat(preferredWeights.count - 1) + padding * 2
        let dockWidth = min(max(0, bounds.width - 24), preferredDockWidth)
        let availableForButtons = max(0, dockWidth - padding * 2 - spacing * CGFloat(preferredWeights.count - 1))
        let scale = weightSum > 0 ? availableForButtons / weightSum : 0
        let dockX = (bounds.width - dockWidth) / 2
        let dockY = bounds.height - safeBottom - 10 - dockHeight
        bottomDock.frame = CGRect(x: dockX, y: dockY, width: dockWidth, height: dockHeight)
        var buttonX = padding
        let buttonY = (dockHeight - 44) / 2
        for (index, button) in dockButtons.enumerated() {
            let buttonWidth = preferredWeights[index] * scale
            button.frame = CGRect(x: buttonX, y: buttonY, width: buttonWidth, height: 44)
            buttonX += buttonWidth + spacing
        }

        let leftSize = leftStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let leftHeight = min(98, ceil(leftSize.height))
        let leftBottom = dockY - 12
        leftStack.frame = CGRect(x: 16, y: max(safeTop + 62, leftBottom - leftHeight), width: 44, height: leftHeight)
        lockOnlyButton.frame = CGRect(x: 16, y: leftBottom - 44, width: 44, height: 44)

        errorDim.frame = bounds
        if !errorStack.isHidden {
            let cardWidth = min(340, max(240, bounds.width - 48))
            let fitting = errorStack.systemLayoutSizeFitting(CGSize(width: cardWidth, height: CGFloat.greatestFiniteMagnitude),
                                                              withHorizontalFittingPriority: .required,
                                                              verticalFittingPriority: .fittingSizeLevel)
            let cardHeight = ceil(fitting.height)
            errorStack.frame = CGRect(x: (bounds.width - cardWidth) / 2,
                                      y: max(safeTop + 48, (bounds.height - cardHeight) / 2),
                                      width: cardWidth, height: cardHeight)
        }

        layoutMoreMenuIfNeeded()

        if showDebug {
            let maxWidth = min(max(240, bounds.width - 28), 390)
            let textWidth = max(80, maxWidth - 24)
            let fitted = debugLabel.sizeThatFits(CGSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude))
            let maxHeight = max(120, bounds.height - safeTop - safeBottom - 74)
            let panelHeight = min(maxHeight, 48 + ceil(fitted.height) + 12)
            debugPanel.frame = CGRect(x: 14, y: safeTop + 56, width: maxWidth, height: panelHeight)
            debugCopyButton.frame = CGRect(x: 12, y: 10, width: 82, height: 28)
            debugCloseButton.frame = CGRect(x: maxWidth - 44, y: 8, width: 32, height: 32)
            debugLabel.frame = CGRect(x: 12, y: 48, width: textWidth, height: max(0, panelHeight - 56))
        }

        if !hintLabel.isHidden {
            let maxWidth = max(80, bounds.width - 40)
            let fitted = hintLabel.sizeThatFits(CGSize(width: maxWidth, height: CGFloat.greatestFiniteMagnitude))
            let width = min(maxWidth, max(90, ceil(fitted.width)))
            let height = max(40, ceil(fitted.height))
            hintLabel.frame = CGRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
            hintLabel.layer.cornerRadius = min(20, height / 2)
        }

        if !toastLabel.isHidden {
            let maxWidth = max(80, bounds.width - 40)
            let fitted = toastLabel.sizeThatFits(CGSize(width: maxWidth, height: CGFloat.greatestFiniteMagnitude))
            let width = min(maxWidth, ceil(fitted.width))
            let height = max(40, ceil(fitted.height))
            let bottom = dockY - 14
            toastLabel.frame = CGRect(x: (bounds.width - width) / 2,
                                      y: max(safeTop + 64, bottom - height),
                                      width: width, height: height)
            toastLabel.layer.cornerRadius = min(20, height / 2)
        }
    }
}

// MARK: - 控件搭建

private extension LiveUIKitPlayerController {
    func configureChrome() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        gestureLayer.addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        gestureLayer.addGestureRecognizer(pan)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.isUserInteractionEnabled = false
        view.addSubview(spinner)

        styleCircleButton(backButton, symbol: "chevron.backward", label: "返回")
        styleCircleButton(moreButton, symbol: "ellipsis", label: "更多")
        backButton.addTarget(self, action: #selector(toggleBack), for: .touchUpInside)
        moreButton.addTarget(self, action: #selector(toggleMoreMenu), for: .touchUpInside)
        capsuleLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        capsuleLabel.layer.cornerRadius = 18
        capsuleLabel.isUserInteractionEnabled = false
        capsuleLabel.accessibilityLabel = "时间和网速"
        topBar.addSubview(backButton)
        topBar.addSubview(moreButton)
        topBar.addSubview(capsuleLabel)
        view.addSubview(topBar)

        styleCircleButton(lockButton, symbol: "lock.open", label: "锁定手势")
        styleCircleButton(playlistButton, symbol: "list.bullet.rectangle", label: "播放列表")
        lockButton.addTarget(self, action: #selector(toggleGesturesLock), for: .touchUpInside)
        playlistButton.addTarget(self, action: #selector(openPlaylist), for: .touchUpInside)
        playlistButton.isHidden = store.items.count <= 1
        leftStack.axis = .vertical
        leftStack.alignment = .center
        leftStack.spacing = 10
        leftStack.addArrangedSubview(lockButton)
        leftStack.addArrangedSubview(playlistButton)
        lockButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        lockButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        playlistButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        playlistButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        view.addSubview(leftStack)

        bottomDock.backgroundColor = UIColor.black.withAlphaComponent(0.44)
        bottomDock.layer.cornerRadius = 28
        bottomDock.clipsToBounds = true
        styleDockButton(screenshotButton, symbol: "camera", label: "截图")
        styleDockButton(recordButton, symbol: "record.circle", label: "录制")
        recordButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        styleDockButton(playPauseButton, symbol: "play.fill", label: "播放")
        styleDockButton(pipButton, symbol: "pip.enter", label: "画中画")
        styleDockButton(fullscreenButton, symbol: "iphone.landscape", label: "全屏")
        screenshotButton.addTarget(self, action: #selector(takeScreenshot), for: .touchUpInside)
        recordButton.addTarget(self, action: #selector(toggleRecord), for: .touchUpInside)
        playPauseButton.addTarget(self, action: #selector(togglePlayPause), for: .touchUpInside)
        pipButton.addTarget(self, action: #selector(tapPictureInPicture), for: .touchUpInside)
        fullscreenButton.addTarget(self, action: #selector(toggleFullscreen), for: .touchUpInside)
        dockButtons = [screenshotButton, recordButton, playPauseButton, pipButton, fullscreenButton]
        for button in dockButtons { bottomDock.addSubview(button) }
        view.addSubview(bottomDock)

        styleCircleButton(lockOnlyButton, symbol: "lock.fill", label: "解锁手势")
        lockOnlyButton.addTarget(self, action: #selector(unlockGestures), for: .touchUpInside)
        lockOnlyButton.alpha = 0
        lockOnlyButton.isHidden = true
        view.addSubview(lockOnlyButton)

        errorDim.backgroundColor = UIColor.black.withAlphaComponent(0.58)
        errorDim.isUserInteractionEnabled = false
        errorDim.isHidden = true
        view.addSubview(errorDim)
        errorStack.axis = .vertical
        errorStack.alignment = .fill
        errorStack.spacing = 12
        errorStack.isLayoutMarginsRelativeArrangement = true
        errorStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 22, leading: 20, bottom: 22, trailing: 20)
        errorStack.backgroundColor = UIColor(white: 0.10, alpha: 0.92)
        errorStack.layer.cornerRadius = 14
        errorStack.clipsToBounds = true
        errorLabel.font = .systemFont(ofSize: 13, weight: .regular)
        errorLabel.textColor = UIColor.white.withAlphaComponent(0.86)
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.text = "播放失败"
        errorButtonRow.axis = .horizontal
        errorButtonRow.alignment = .fill
        errorButtonRow.distribution = .fillEqually
        errorButtonRow.spacing = 12
        styleTextButton(reconnectButton, title: "重连", prominent: true)
        styleTextButton(errorBackButton, title: "返回", prominent: false)
        reconnectButton.addTarget(self, action: #selector(reconnectStream), for: .touchUpInside)
        errorBackButton.addTarget(self, action: #selector(closeFromError), for: .touchUpInside)
        reconnectButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        errorBackButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        errorButtonRow.addArrangedSubview(reconnectButton)
        errorButtonRow.addArrangedSubview(errorBackButton)
        errorStack.addArrangedSubview(errorLabel)
        errorStack.addArrangedSubview(errorButtonRow)
        errorStack.isHidden = true
        view.addSubview(errorStack)

        menuScrim.backgroundColor = UIColor.black.withAlphaComponent(0.02)
        menuScrim.addTarget(self, action: #selector(dismissMoreMenu), for: .touchUpInside)
        menuScrim.isHidden = true
        view.addSubview(menuScrim)
        menuPanel.backgroundColor = UIColor(white: 0.09, alpha: 0.97)
        menuPanel.layer.cornerRadius = 14
        menuPanel.clipsToBounds = true
        menuScroll.showsVerticalScrollIndicator = true
        menuScroll.alwaysBounceVertical = false
        menuPanel.addSubview(menuScroll)
        menuScroll.addSubview(menuContentView)
        menuPanel.isHidden = true
        view.addSubview(menuPanel)

        debugPanel.backgroundColor = UIColor(white: 0.06, alpha: 0.92)
        debugPanel.layer.cornerRadius = 12
        debugPanel.clipsToBounds = true
        debugPanel.isHidden = true
        debugCopyButton.setTitle("复制日志", for: .normal)
        debugCopyButton.setTitleColor(.white, for: .normal)
        debugCopyButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        debugCopyButton.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        debugCopyButton.layer.cornerRadius = 12
        debugCopyButton.addTarget(self, action: #selector(copyDebugLog), for: .touchUpInside)
        debugCloseButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)), for: .normal)
        debugCloseButton.tintColor = .white
        debugCloseButton.accessibilityLabel = "关闭调试面板"
        debugCloseButton.addTarget(self, action: #selector(closeDebugPanel), for: .touchUpInside)
        debugLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        debugLabel.textColor = UIColor.white.withAlphaComponent(0.82)
        debugLabel.numberOfLines = 0
        debugLabel.lineBreakMode = .byWordWrapping
        debugPanel.addSubview(debugCopyButton)
        debugPanel.addSubview(debugCloseButton)
        debugPanel.addSubview(debugLabel)
        view.addSubview(debugPanel)

        hintLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        hintLabel.layer.cornerRadius = 20
        hintLabel.isUserInteractionEnabled = false
        hintLabel.isHidden = true
        hintLabel.alpha = 0
        view.addSubview(hintLabel)
        toastLabel.font = .systemFont(ofSize: 15, weight: .medium)
        toastLabel.layer.cornerRadius = 19
        toastLabel.isUserInteractionEnabled = false
        toastLabel.isHidden = true
        toastLabel.alpha = 0
        toastLabel.numberOfLines = 1
        toastLabel.lineBreakMode = .byTruncatingTail
        view.addSubview(toastLabel)

        chromeViews = [topBar, leftStack, bottomDock]
        updateLockButton()
        updatePlayPauseButton()
        updateRecordButton()
        refreshCapsule()
    }

    func styleCircleButton(_ button: UIButton, symbol: String, label: String) {
        button.tintColor = .white
        button.backgroundColor = UIColor.black.withAlphaComponent(0.46)
        button.layer.cornerRadius = 22
        button.clipsToBounds = true
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        button.accessibilityLabel = label
    }

    func styleDockButton(_ button: UIButton, symbol: String, label: String) {
        button.tintColor = .white
        button.backgroundColor = UIColor.white.withAlphaComponent(0.07)
        button.layer.cornerRadius = 22
        button.clipsToBounds = true
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)), for: .normal)
        button.accessibilityLabel = label
    }

    func styleTextButton(_ button: UIButton, title: String, prominent: Bool) {
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        button.setTitleColor(prominent ? UIColor(red: 0.25, green: 0.88, blue: 0.58, alpha: 1) : .white, for: .normal)
        button.backgroundColor = UIColor.white.withAlphaComponent(prominent ? 0.09 : 0.13)
        button.layer.cornerRadius = 22
        button.clipsToBounds = true
        button.accessibilityLabel = title
    }
}

// MARK: - 状态显示与主操作

extension LiveUIKitPlayerController {
    private var maxRecordSeconds: Int {
        get {
            let d = UserDefaults.standard
            return d.object(forKey: "maxRecordSeconds") == nil ? 0 : d.integer(forKey: "maxRecordSeconds")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "maxRecordSeconds")
        }
    }

    private func recTimeText(_ seconds: Double) -> String {
        let n = max(0, Int(seconds))
        return String(format: "%02d:%02d", n / 60, n % 60)
    }

    private var liveTimeText: String {
        // 真机已证实 currentPlaybackTime 从打开链接起算；胶囊改取同一主时钟未减 start_time 的原始值，
        // 其是否等于 iPlayer 的“开播时间”由同一份日志/调试面板中的 raw、origin、relative 对照确认。
        let raw = player.isKSBackend ? player.rawMediaClockTime : player.elapsedSeconds
        guard raw.isFinite else { return "00:00" }
        let n = max(0, Int(raw))
        return String(format: "%02d:%02d", n / 60, n % 60)
    }

    private func refreshCapsule() {
        capsuleLabel.text = String(format: "%@  ↓ %.0f KB/s", liveTimeText, speed)
    }

    private func updateLockButton() {
        let symbol = gesturesEnabled ? "lock.open" : "lock.fill"
        lockButton.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        lockButton.accessibilityLabel = gesturesEnabled ? "锁定手势" : "解锁手势"
    }

    private func updatePlayPauseButton() {
        let symbol = isPlaying ? "pause.fill" : "play.fill"
        playPauseButton.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)), for: .normal)
        playPauseButton.accessibilityLabel = isPlaying ? "暂停" : "播放"
    }

    private func updateRecordButton() {
        if recording {
            let start = recordStartedAt ?? Date()
            let elapsed = Date().timeIntervalSince(start)
            recordButton.setImage(nil, for: .normal)
            recordButton.setTitle("REC \(recTimeText(elapsed))", for: .normal)
            recordButton.tintColor = UIColor(red: 0.25, green: 0.90, blue: 0.58, alpha: 1)
            if UIAccessibility.isReduceMotionEnabled {
                recordButton.alpha = 1
            } else {
                recordButton.alpha = Int(Date().timeIntervalSince1970 * 2) % 2 == 0 ? 1 : 0.38
            }
            recordButton.accessibilityLabel = "停止录制"
        } else {
            recordButton.alpha = 1
            recordButton.tintColor = .white
            recordButton.setTitle(nil, for: .normal)
            recordButton.setImage(UIImage(systemName: "record.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)), for: .normal)
            recordButton.accessibilityLabel = "录制"
        }
    }

    @objc private func takeScreenshot() {
        let saved = player.captureSnapshot()
        showToast(saved ? "已存入截图册" : "截图失败：画面还没解出可保存的帧，请等画面出现后重试",
                  seconds: saved ? 1.8 : 3)
        if controlsVisible { scheduleControlsHide() }
    }

    @objc private func toggleRecord() {
        if recording {
            player.stopRecording()
            recording = false
            recordStartedAt = nil
            updateRecordButton()
            view.setNeedsLayout()
            showToast("正在保存录制…", seconds: 8)
        } else if player.startRecordingDefault() != nil {
            recording = true
            recordStartedAt = Date()
            updateRecordButton()
            view.setNeedsLayout()
            showToast("开始录制")
        } else {
            showToast("录制启动失败：写入器还没就绪，请等画面出现后重试；若反复失败请重启 App", seconds: 3)
        }
        if controlsVisible { scheduleControlsHide() }
    }

    @objc private func togglePlayPause() {
        player.togglePlay()
        isPlaying = !player.paused
        updatePlayPauseButton()
        if controlsVisible { scheduleControlsHide() }
    }

    @objc private func tapPictureInPicture() {
        enterPictureInPicture()
    }

    @objc private func toggleFullscreen() {
        PlayerChrome.toggleFullscreen()
        if controlsVisible { scheduleControlsHide() }
    }

    @objc private func toggleBack() {
        handleBackButton()
    }

    @objc private func reconnectStream() {
        if player.isRecordingNow { player.stopRecording() }
        recording = false
        recordStartedAt = nil
        updateRecordButton()
        view.setNeedsLayout()
        setControlsVisible(true, animated: false)
        player.switchTo(current.url)
        scheduleControlsHide()
    }

    @objc private func closeFromError() {
        closeNormally()
    }
}

// MARK: - 手势、控件显隐、提示

extension LiveUIKitPlayerController {
    private func setControlsVisible(_ visible: Bool, animated: Bool) {
        controlsVisible = visible
        let apply: () -> Void = {
            for view in self.chromeViews {
                view.alpha = visible ? 1 : 0
                view.isUserInteractionEnabled = visible
            }
        }
        if animated {
            UIView.animate(withDuration: 0.2, animations: apply)
        } else {
            apply()
        }
    }

    private func setLockOnlyVisible(_ visible: Bool, animated: Bool) {
        lockOnlyVisible = visible
        if visible { lockOnlyButton.isHidden = false }
        let apply: () -> Void = {
            self.lockOnlyButton.alpha = visible ? 1 : 0
            self.lockOnlyButton.isUserInteractionEnabled = visible
        }
        let completion: (Bool) -> Void = { _ in
            if !self.lockOnlyVisible { self.lockOnlyButton.isHidden = true }
        }
        if animated {
            UIView.animate(withDuration: 0.2, animations: apply, completion: completion)
        } else {
            apply()
            completion(true)
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        toggleControls()
    }

    private func toggleControls() {
        if !gesturesEnabled {
            setLockOnlyVisible(!lockOnlyVisible, animated: true)
            if lockOnlyVisible { scheduleLockOnlyHide() } else {
                hideLockOnlyTask?.cancel()
                hideLockOnlyTask = nil
            }
            return
        }
        setControlsVisible(!controlsVisible, animated: true)
        if controlsVisible { scheduleControlsHide() } else {
            hideControlsTask?.cancel()
            hideControlsTask = nil
        }
    }

    @objc private func toggleGesturesLock() {
        if gesturesEnabled {
            lockGestures()
        } else {
            unlockGestures()
        }
    }

    private func lockGestures() {
        hideControlsTask?.cancel()
        hideControlsTask = nil
        gesturesEnabled = false
        showMoreMenu = false
        menuScrim.isHidden = true
        menuPanel.isHidden = true
        showDebug = false
        debugPanel.isHidden = true
        updateLockButton()
        setControlsVisible(false, animated: true)
        setLockOnlyVisible(true, animated: true)
        showToast("控制手势已锁定")
        scheduleLockOnlyHide()
    }

    @objc private func unlockGestures() {
        hideLockOnlyTask?.cancel()
        hideLockOnlyTask = nil
        gesturesEnabled = true
        updateLockButton()
        setLockOnlyVisible(false, animated: true)
        setControlsVisible(true, animated: true)
        showToast("控制手势已启用")
        scheduleControlsHide()
    }

    private func revealLockOnlyTemporarily() {
        guard !gesturesEnabled else { return }
        setLockOnlyVisible(true, animated: true)
        scheduleLockOnlyHide()
    }

    private func scheduleControlsHide() {
        hideControlsTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.controlsVisible, self.gesturesEnabled, !self.showMoreMenu,
                  !self.showPlaylist, !self.showDebug else { return }
            self.setControlsVisible(false, animated: true)
        }
        hideControlsTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + PlayerChrome.controlsAutoHideDelay, execute: task)
    }

    private func scheduleLockOnlyHide() {
        hideLockOnlyTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, !self.gesturesEnabled, self.lockOnlyVisible else { return }
            self.setLockOnlyVisible(false, animated: true)
        }
        hideLockOnlyTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + PlayerChrome.controlsAutoHideDelay, execute: task)
    }

    private func showToast(_ text: String, seconds: TimeInterval = 1.8) {
        toastClearTask?.cancel()
        toastToken &+= 1
        let token = toastToken
        toastLabel.text = text
        toastLabel.isHidden = false
        toastLabel.alpha = 1
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.toastToken == token else { return }
            UIView.animate(withDuration: 0.18, animations: {
                self.toastLabel.alpha = 0
            }, completion: { _ in
                if self.toastToken == token { self.toastLabel.isHidden = true }
            })
        }
        toastClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private func showHint(_ text: String) {
        hintClearTask?.cancel()
        hintLabel.text = text
        hintLabel.isHidden = false
        hintLabel.alpha = 1
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            UIView.animate(withDuration: 0.18, animations: {
                self.hintLabel.alpha = 0
            }, completion: { _ in
                if self.hintLabel.alpha == 0 { self.hintLabel.isHidden = true }
            })
        }
        hintClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: task)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: gestureLayer)
        switch gesture.state {
        case .began:
            lockHintShown = false
            panStartX = gesture.location(in: gestureLayer).x
            guard gesturesEnabled else {
                if !lockHintShown {
                    lockHintShown = true
                    showToast("控制手势已锁定，点锁按钮解锁", seconds: 1.6)
                    revealLockOnlyTemporarily()
                }
                return
            }
            guard abs(translation.y) >= abs(translation.x) else { return }
            gestureActive = true
            gestureStartVolume = volume
            gestureStartBrightness = UIScreen.main.brightness
        case .changed:
            guard gesturesEnabled else {
                if !lockHintShown {
                    lockHintShown = true
                    showToast("控制手势已锁定，点锁按钮解锁", seconds: 1.6)
                    revealLockOnlyTemporarily()
                }
                return
            }
            guard gestureActive, abs(translation.y) >= abs(translation.x) else { return }
            applyPan(translation)
        case .ended, .cancelled, .failed:
            defer {
                gestureActive = false
                lockHintShown = false
            }
            guard gesturesEnabled else { return }
            guard gesture.state != .cancelled, gesture.state != .failed else { return }
            if abs(translation.x) > abs(translation.y) {
                if player.isLiveStream {
                    showHint("直播不支持进度调节")
                }
            }
        default:
            break
        }
    }

    private func applyPan(_ translation: CGPoint) {
        let delta = Float(-translation.y / 200.0)
        // 手势起点在右半屏调音量，左半屏调亮度（与原 SwiftUI 逻辑一致）。
        if panStartX > gestureLayer.bounds.width / 2 {
            let next = min(1, max(0, gestureStartVolume + delta))
            volume = next
            player.setVolume(next)
            showHint("音量 \(Int((next * 100).rounded()))%")
        } else {
            let next = min(1, max(0.02, gestureStartBrightness + CGFloat(delta)))
            UIScreen.main.brightness = next
            showHint("亮度 \(Int((next * 100).rounded()))%")
        }
    }

}

// MARK: - 更多菜单、播放列表与调试面板

extension LiveUIKitPlayerController {
    @objc private func toggleMoreMenu() {
        if showMoreMenu {
            hideMoreMenu()
            if controlsVisible { scheduleControlsHide() }
            return
        }
        guard gesturesEnabled else { return }
        hideControlsTask?.cancel()
        hideControlsTask = nil
        rebuildMoreMenu()
        showMoreMenu = true
        menuScrim.isHidden = false
        menuPanel.isHidden = false
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    @objc private func dismissMoreMenu() {
        guard showMoreMenu else { return }
        hideMoreMenu()
        if controlsVisible { scheduleControlsHide() }
    }

    private func hideMoreMenu() {
        showMoreMenu = false
        menuScrim.isHidden = true
        menuPanel.isHidden = true
    }

    private func chooseFill(_ index: Int) {
        fillMode = index
        player.setFillMode(index)
        hideMoreMenu()
        if controlsVisible { scheduleControlsHide() }
    }

    private func chooseMaxRecord(_ seconds: Int) {
        maxRecordSeconds = seconds
        hideMoreMenu()
        if controlsVisible { scheduleControlsHide() }
        let text = seconds == 0 ? "最大录制时长：不限" : "最大录制时长：\(seconds / 60) 分钟"
        showToast(text)
    }

    private func chooseDebugFromMenu() {
        hideMoreMenu()
        showDebug = true
        debugPanel.isHidden = false
        refreshDebugPanel()
        if controlsVisible { scheduleControlsHide() }
    }

    private func rebuildMoreMenu() {
        menuContentView.subviews.forEach { $0.removeFromSuperview() }
        let width: CGFloat = 260
        var y: CGFloat = 6

        func addHeader(_ title: String) {
            let label = UILabel(frame: CGRect(x: 12, y: y, width: width - 24, height: 26))
            label.text = title
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.textColor = UIColor.white.withAlphaComponent(0.52)
            menuContentView.addSubview(label)
            y += 26
        }

        func addRow(_ title: String, selected: Bool, handler: @escaping () -> Void) {
            let button = UIButton(type: .system)
            button.frame = CGRect(x: 8, y: y, width: width - 16, height: 40)
            button.contentHorizontalAlignment = .leading
            button.setTitle((selected ? "✓  " : "    ") + title, for: .normal)
            button.setTitleColor(selected ? UIColor(red: 0.25, green: 0.88, blue: 0.58, alpha: 1) : .white, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 15, weight: selected ? .semibold : .regular)
            button.addAction(UIAction { _ in handler() }, for: .touchUpInside)
            menuContentView.addSubview(button)
            y += 40
        }

        func addSeparator() {
            y += 4
            let line = UIView(frame: CGRect(x: 12, y: y, width: width - 24, height: 1))
            line.backgroundColor = UIColor.white.withAlphaComponent(0.12)
            menuContentView.addSubview(line)
            y += 5
        }

        addHeader("画面填充")
        for (idx, title) in ["适应", "填充", "拉伸"].enumerated() {
            addRow(title, selected: fillMode == idx) { [weak self] in self?.chooseFill(idx) }
        }
        addSeparator()
        addHeader("最大录制时长")
        let limits: [(String, Int)] = [("不限", 0), ("5 分钟", 300), ("10 分钟", 600), ("30 分钟", 1800), ("60 分钟", 3600)]
        for entry in limits {
            addRow(entry.0, selected: maxRecordSeconds == entry.1) { [weak self] in self?.chooseMaxRecord(entry.1) }
        }
        addSeparator()
        addRow("调试信息", selected: showDebug) { [weak self] in self?.chooseDebugFromMenu() }
        y += 6
        menuContentHeight = y
        menuContentView.frame = CGRect(x: 0, y: 0, width: width, height: menuContentHeight)
        menuScroll.contentSize = menuContentView.bounds.size
    }

    private func layoutMoreMenuIfNeeded() {
        guard showMoreMenu else { return }
        let width: CGFloat = 260
        let top = view.safeAreaInsets.top + 56
        let available = max(160, view.bounds.height - top - view.safeAreaInsets.bottom - 12)
        let height = min(menuContentHeight, available)
        menuPanel.frame = CGRect(x: view.bounds.width - 14 - width, y: top, width: width, height: height)
        menuScroll.frame = menuPanel.bounds
    }

    private func refreshDebugPanel() {
        let m = metrics
        let viewport = "\(Int(player.pictureSize.width))×\(Int(player.pictureSize.height))"
        var lines: [String] = []
        lines.append("Viewport / Frames   \(viewport) / \(String(format: "%.1f", fps)) fps")
        lines.append("Network Activity    \(bytes / 1024) KB")
        lines.append("Connection Speed    \(String(format: "%.0f", speed)) KB/s")
        lines.append("Current / Source    \(stateName)")
        lines.append("Route / Elapsed     \(m.route) / \(Int(m.elapsed))s")
        lines.append("Connect / First     \(m.connectMs)ms / \(m.firstFrameMs)ms")
        lines.append("Recv / Present      \(m.framesReceived) / \(m.framesPresented)")
        lines.append(String(format: "FPS / Bitrate       %.1f / %.0f KB/s", m.fps, m.kbps))
        lines.append("Drop / DecErr / AudErr  \(m.droppedFrames) / \(m.decodeErrors) / \(m.audioDecodeFails)")
        lines.append("BadData / WaitKey / Rebuild  \(m.decodeBadData) / \(m.waitingKeyframeSkips) / \(m.sessionRebuilds)")
        lines.append("Retry / Direct      \(m.retries) / \(m.directDisplay ? "on" : "off")")
        if player.isKSBackend {
            lines.append(String(format: "Clock raw / origin / relative  %.3f / %.3f / %.3f",
                                player.rawMediaClockTime, player.playbackTimeOrigin, player.playbackTime))
        }
        if let detail { lines.append("说明：\(detail)") }
        debugLabel.text = lines.joined(separator: "\n")
        if showDebug {
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    @objc private func copyDebugLog() {
        UIPasteboard.general.string = AppLog.shared.trace(120)
        showToast("日志已复制")
    }

    @objc private func closeDebugPanel() {
        showDebug = false
        debugPanel.isHidden = true
        if controlsVisible { scheduleControlsHide() }
    }

    @objc private func openPlaylist() {
        guard !showPlaylist else { return }
        hideControlsTask?.cancel()
        hideControlsTask = nil
        showPlaylist = true
        let picker = LivePlaylistPickerController(items: store.visibleItems, currentID: current.id) { [weak self] picked in
            guard let self else { return }
            self.showPlaylist = false
            if let picked {
                self.switchSource(to: picked)
            } else if self.controlsVisible {
                self.scheduleControlsHide()
            }
        }
        let navigation = UINavigationController(rootViewController: picker)
        navigation.overrideUserInterfaceStyle = .dark
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        navigation.presentationController?.delegate = picker
        present(navigation, animated: true)
    }

    private func switchSource(to item: StreamItem) {
        if recording {
            let alert = UIAlertController(title: "切换播放流将结束并保存当前的录像。是否继续？",
                                          message: nil, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "继续", style: .default) { [weak self] _ in
                guard let self else { return }
                if self.recording {
                    self.player.stopRecording()
                    self.recording = false
                    self.recordStartedAt = nil
                    self.updateRecordButton()
                    self.view.setNeedsLayout()
                }
                self.performSwitch(to: item)
                if self.controlsVisible { self.scheduleControlsHide() }
            })
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
                if self?.controlsVisible == true { self?.scheduleControlsHide() }
            })
            present(alert, animated: true)
            return
        }
        performSwitch(to: item)
    }

    private func performSwitch(to item: StreamItem) {
        current = item
        store.markPlayed(item)
        let route = StreamRouting.route(for: item.url)
        AppLog.shared.log("播放列表切换 \(item.url.stableHash) → \(route.logName)")
        if route.isNativeLive {
            player.switchTo(item.url)
            recording = false
            recordStartedAt = nil
            updateRecordButton()
            view.setNeedsLayout()
            onItemChanged?(item)
            showToast("已切换到 \(item.displayName)")
            return
        }
        switchToExternalAV(item)
    }
}
