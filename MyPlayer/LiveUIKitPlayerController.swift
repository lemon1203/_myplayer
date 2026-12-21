import AVFoundation
import AVKit
import Combine
import Darwin
import UIKit

/// UIKit 播放控件页，第三层起由 SwiftUI NavigationStack 通过 UIViewControllerRepresentable 承载。
///
/// 播放内核沿用 LivePlayer → KSMEPlayerAdapter → vendored KSPlayer。
/// KSME 系统 PiP 归 App 的 UnifiedPictureInPictureController：
///   · PiP 启动：系统真正 didStart 后交手会话持有，再通知 SwiftUI binding 把当前 route 置 nil；
///   · PiP 恢复：父视图把同一 route 重新入栈，新 host 取回同一控制器，viewDidAppear 后才回 completion；
///   · 从 PiP 关闭：会话释放页面，页面原有 deinit 清理（自有 player 停播；领养 player 只 onDetach 重绑）。
/// SwiftUI pop 真正移除 destination 时由 dismantle 走原 cleanup；不再由 KSPlayer 或 UIKit 模态 dismiss 管理页面。
final class LiveUIKitPlayerController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private let store: StreamStore
    private var current: StreamItem
    private let libraryScope: LibraryScope
    private let player: LivePlayer
    private let ownsPlayer: Bool
    private let externalDisplay: SBDisplayView?
    private let onItemChanged: ((StreamItem) -> Void)?
    private let onDetachFromAdoptedPlayer: (() -> Void)?
    private let onExternalAVSwitch: ((StreamItem) -> Void)?

    private var didStartPlayback = false
    private var didFinish = false
    private var normalDismissalInProgress = false
    // 第三层：SwiftUI NavigationStack 宿主回调与 PiP 所有权交接。
    private var swiftUIHostRouteID: UUID?
    private var swiftUIHostToken: UUID?
    private var swiftUIRequestDismiss: (() -> Void)?
    private var swiftUIRequestRestore: (() -> Void)?
    private var swiftUIRequestExternalAV: ((StreamItem) -> Void)?
    private var swiftUIHostDismantled: (() -> Void)?
    private var swiftUIPictureInPictureBegan: (() -> Void)?
    private var swiftUIPictureInPictureResumed: (() -> Void)?
    private var swiftUIPictureInPictureTerminated: (() -> Void)?
    private var pictureInPictureRestoreWasPresented = false
    private var handedOffToPictureInPicture = false
    private var awaitingSwiftUIRestoreCompletion = false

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
    private enum PanZone {
        case none, brightness, volume, topReturn
    }
    private var panZone: PanZone = .none
    private var lockHintShown = false
    private var volume: Float = 1
    private var fillMode = 0
    private var recording = false
    private var recordStartedAt: Date?
    private var controlsVisible = false
    private var lockOnlyVisible = false
    private enum MoreMenuPage {
        case root
        case fill
        case speed
    }
    private var moreMenuPage: MoreMenuPage = .root
    private var showMoreMenu = false
    private var showPlaylist = false
    private var playlistCoordinator: LivePlaylistSheetCoordinator?
    private var showDebug = false
    private var playbackRate: Float = 1

    private var hideControlsTask: DispatchWorkItem?
    private var hideLockOnlyTask: DispatchWorkItem?
    private var hintClearTask: DispatchWorkItem?
    private var gestureGuideHideTask: DispatchWorkItem?
    private var toastClearTask: DispatchWorkItem?
    private var toastToken: UInt64 = 0
    private var menuAnimationGeneration = 0
    private var uiTimer: Timer?
    private var feedbackCancellable: AnyCancellable?
    private var posterGeneration = 0
    private var waitingForFirstFrame = false
    /// 退出自动 PiP 等待：PiP 起不来（如缓冲/断流）时兜底直接关页，避免返回卡死。
    private var exitPiPTimeout: DispatchWorkItem?
    private var exitPiPPending = false

    private static let debugDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
    private static let moreMenuWidth: CGFloat = 254
    private static let moreMenuRowHeight: CGFloat = 46

    // MARK: 视图
    private let posterImageView = UIImageView()
    private let gestureLayer = UIView()
    private let gestureGuideView = LiveGestureGuideView()
    private var gestureTopZoneRect: CGRect = .zero
    private var gestureLowerZoneRect: CGRect = .zero
    private let spinner = UIActivityIndicatorView(style: .large)
    private let topBar = UIView()
    private let backButton = UIButton(type: .system)
    private let moreButton = UIButton(type: .system)
    private let timeCapsule = UIView()
    private let capsuleGlass = LiveGlassSurfaceView(radiusRule: .capsule)
    private let capsuleLabel = LivePaddedLabel(insets: UIEdgeInsets(top: 8, left: 16, bottom: 8, right: 16))
    private let leftStack = UIStackView()
    private let lockButton = UIButton(type: .system)
    private let playlistButton = UIButton(type: .system)
    private let bottomDock = UIView()
    private let dockGlass = LiveGlassSurfaceView(radiusRule: .capsule)
    private let screenshotButton = UIButton(type: .system)
    private let recordButton = UIButton(type: .system)
    private let recordActiveBackground = UIView()
    private let recordIconView = UIImageView()
    private let recordTimeLabel = UILabel()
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
    private let menuParentDim = UIView()
    private let menuPanel = UIView()
    private let menuGlass = LiveGlassSurfaceView(radiusRule: .fixed(28))
    private let menuScroll = UIScrollView()
    private let menuContentView = UIView()
    private var menuContentHeight: CGFloat = 0
    private let menuChildPanel = UIView()
    private let menuChildGlass = LiveGlassSurfaceView(radiusRule: .fixed(28))
    private let menuChildScroll = UIScrollView()
    private let menuChildContentView = UIView()
    private var menuChildContentHeight: CGFloat = 0
    private let debugPanel = UIView()
    private let debugGlass = LiveGlassSurfaceView(radiusRule: .fixed(24))
    private let debugTitleIcon = UIImageView()
    private let debugTitleLabel = UILabel()
    private let debugLabel = UILabel()
    private let debugCopyButton = UIButton(type: .system)
    private let debugCloseButton = UIButton(type: .system)
    private let hintContainer = UIView()
    private let hintGlass = LiveGlassSurfaceView(radiusRule: .capsule)
    private let hintIcon = UIImageView()
    private let hintLabel = UILabel()
    private let hintProgressTrack = UIView()
    private let hintProgressFill = UIView()
    private let toastContainer = UIView()
    private let toastGlass = LiveGlassSurfaceView(radiusRule: .capsule)
    private let toastIcon = UIImageView()
    private let toastLabel = UILabel()
    private var chromeViews: [UIView] = []
    private var dockButtons: [UIButton] = []

    private var displayView: UIView {
        externalDisplay ?? player.displayView
    }

    // MARK: - 生命周期

    init(item: StreamItem, store: StreamStore = .shared, adopting player: LivePlayer? = nil,
         libraryScope: LibraryScope = .normal,
         externalDisplay: SBDisplayView? = nil,
         onItemChanged: ((StreamItem) -> Void)? = nil,
         onDetach: (() -> Void)? = nil,
         onSwitchToAV: ((StreamItem) -> Void)? = nil) {
        self.store = store
        self.current = item
        self.libraryScope = libraryScope
        AppLog.shared.log("单播控制器：scope=\(libraryScope == .hidden ? "hidden" : "normal")，当前 isHidden=\(item.isHidden)")
        let resolvedPlayer = player ?? LivePlayer()
        // 第三层：正常 UIKit 页都由 SwiftUI 宿主承载，PiP 退页／保活语义与之前 UIKit 模态页一致。
        resolvedPlayer.pipPopsPlayerPage = true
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
        gestureGuideHideTask?.cancel()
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

    override var prefersStatusBarHidden: Bool { !controlsVisible }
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
            // 从 PiP 恢复时由同一 route 重新入栈并取回本控制器：不重复 start，只恢复控件可见性。
            view.transform = .identity
            if ownsPlayer {
                setControlsVisible(true, animated: true)
                scheduleControlsHide()
            }
            if awaitingSwiftUIRestoreCompletion {
                awaitingSwiftUIRestoreCompletion = false
                pictureInPictureRestoreWasPresented = true
                player.resumePlaybackAfterPictureInPicture()
                swiftUIPictureInPictureResumed?()
                AppLog.shared.log("直播 PiP 恢复界面完成 resumed=true")
                player.completePictureInPictureRestore(true)
            }
            return
        }
        didStartPlayback = true
        configureCoverCaptureRule()
        startUITimer()
        let defaults = UserDefaults.standard
        let savedRate = defaults.object(forKey: "livePlaybackRate") == nil
            ? Float(1) : defaults.float(forKey: "livePlaybackRate")
        playbackRate = min(2.0, max(0.5, savedRate))
        rebuildNativeMoreMenu()
        let savedVolume = defaults.object(forKey: "globalPlayerVolume") == nil
            ? Float(1) : defaults.float(forKey: "globalPlayerVolume")
        volume = min(1, max(0, savedVolume))
        if !ownsPlayer {
            isPlaying = !player.paused
            recording = player.isRecordingNow
            if recording { recordStartedAt = Date() }
            updatePlayPauseButton()
            updateRecordButton()
        }
        // 隐藏来源的标题/来源不能在锁屏、控制中心或灵动岛泄露。
        player.enableNowPlaying(title: current.isHidden ? "正在播放媒体" : current.displayName)
        AppLog.shared.log("直播开播 \(current.url.stableHash)")
        // 首次进入只显示画面/封面占位与缓冲：不主动弹出任何按钮、菜单或状态栏；首次点屏幕才滑入 chrome。
        controlsVisible = false
        for chrome in chromeViews {
            chrome.layer.removeAllAnimations()
            chrome.transform = hiddenChromeTransform(for: chrome)
            chrome.isHidden = true
            chrome.isUserInteractionEnabled = false
        }
        setNeedsStatusBarAppearanceUpdate()
        player.setFillMode(fillMode)
        player.setRate(playbackRate)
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
        // 音量是全局设置：所有直播链接/冷启动都沿用同一个值；放在 start 的下一轮主队列，确保 KSME 控制器已创建。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.player.setVolume(self.volume)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // 不在 viewWillDisappear/viewDidDisappear 里 stop：KSPlayer 启动 PiP 时会主动 dismiss 本页，
        // 恢复时是同一个 VC 由 App 重新 present；真正的关闭/释放由 closeNormally()/deinit 处理。
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // 正常关闭/切 AV 已在 cleanupPlayerIfNeeded 中恢复；这里覆盖 PiP 启动导致的暂时退场，避免库页被锁在横屏。
        if !didFinish, !normalDismissalInProgress {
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
        posterImageView.backgroundColor = .black
        posterImageView.contentMode = .scaleAspectFit
        posterImageView.clipsToBounds = true
        posterImageView.isUserInteractionEnabled = false
        posterImageView.isHidden = true
        posterImageView.frame = view.bounds
        posterImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(posterImageView)
        gestureLayer.backgroundColor = .clear
        gestureLayer.frame = view.bounds
        gestureLayer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(gestureLayer)
        view.addSubview(gestureGuideView)
        if ownsPlayer {
            waitingForFirstFrame = true
            preparePoster(for: current)
        }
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
            DispatchQueue.main.async {
                guard let self else { return }
                if self.exitPiPPending {
                    // 退出型 PiP 起不来：不再卡在 PiP 上，直接关闭页面。
                    AppLog.shared.log("退出自动 PiP 失败，兜底直接关页：\(message)")
                    self.cancelExitPiPTimeout()
                    self.closeNormally()
                } else {
                    self.showToast("画中画不可用：\(message)", seconds: 3)
                }
            }
        }
        player.onPictureInPictureStarted = { [weak self] mode in
            DispatchQueue.main.async {
                guard let self else { return }
                // 第二层：KSME 的系统 PiP 已真正开始。后台自动是页面内联接管，不退页；
                // 手动／退出自动才由 App 把当前 UIKit 页交页面外会话并 dismiss。
                guard self.player.pipManager?.activeStartMode == mode else { return }
                guard mode != .backgroundAutomatic else { return }
                guard self.exitPiPPending else { return }
                self.cancelExitPiPTimeout()
                AppLog.shared.log("直播 PiP 已开始，由 App 退出单播页交页面外会话")
                self.detachPlayerPageToPictureInPicture()
            }
        }
        player.onPictureInPictureStopped = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                let restoredThisStop = self.pictureInPictureRestoreWasPresented
                self.pictureInPictureRestoreWasPresented = false
                // 退页态由页面外会话持有；恢复成功后的 didStop 不是结束，不触发矩阵清格。
                // 其余终止（X，或领养页后台自动 PiP 的 X）通知来源矩阵结束该路。
                if LivePictureInPictureSession.shared.isHolding(self) || !restoredThisStop {
                    self.swiftUIPictureInPictureTerminated?()
                }
                LivePictureInPictureSession.shared.releaseIfHolding(self)
            }
        }
        player.onPictureInPictureRestore = { [weak self] mode in
            let targetPlayer = self?.player
            DispatchQueue.main.async {
                guard let self else {
                    targetPlayer?.completePictureInPictureRestore(false)
                    return
                }
                self.restorePlayerPageFromPictureInPicture(mode: mode)
            }
        }
        player.onFirstFrame = { [weak self] in
            DispatchQueue.main.async { self?.revealVideoAfterFirstFrame() }
        }
        player.onBackgroundStop = { [weak self] in
            DispatchQueue.main.async { self?.handleBackgroundStop() }
        }
    }

    /// 后台播放保活关闭且无 PiP 接管：播放器已停止，关闭播放页并保存录制后留在媒体库。
    private func handleBackgroundStop() {
        guard !didFinish else { return }
        cleanupPlayerIfNeeded()
        if let swiftUIRequestDismiss {
            swiftUIRequestDismiss()
        } else {
            dismiss(animated: false)
        }
    }

    private func preparePoster(for item: StreamItem) {
        posterGeneration &+= 1
        let generation = posterGeneration
        if let local = item.localCoverURL,
           let image = UIImage(contentsOfFile: local.path) {
            posterImageView.image = image
            posterImageView.isHidden = !waitingForFirstFrame
            return
        }
        posterImageView.image = nil
        posterImageView.isHidden = true
        guard let remote = item.coverURL else { return }
        // 本地抓帧还没有时，先用链接已有的封面占位；真实首帧出来后立刻撤下。
        URLSession.shared.dataTask(with: remote) { [weak self] data, _, _ in
            guard let data, let image = UIImage(data: data) else { return }
            DispatchQueue.main.async {
                guard let self, self.posterGeneration == generation,
                      self.waitingForFirstFrame else { return }
                self.posterImageView.image = image
                self.posterImageView.isHidden = false
            }
        }.resume()
    }

    private func revealVideoAfterFirstFrame() {
        waitingForFirstFrame = false
        posterGeneration &+= 1
        posterImageView.isHidden = true
        posterImageView.image = nil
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
        // 对齐 iPlayer：连接中/失败/断开都保持封面/缓冲转圈，不弹自造错误卡片、英文详情或重连/返回按钮。
        // 返回操作仍通过首次点屏幕后的顶栏返回按钮（或 App 返回手势）完成。
        let showSpinner = stateName == "connecting" || stateName == "failed" || stateName == "closed"
        if showSpinner {
            spinner.isHidden = false
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
            spinner.isHidden = true
        }
        errorDim.isHidden = true
        errorStack.isHidden = true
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
        cancelExitPiPTimeout()
        uiTimer?.invalidate()
        uiTimer = nil
        hideControlsTask?.cancel()
        hideLockOnlyTask?.cancel()
        hintClearTask?.cancel()
        gestureGuideHideTask?.cancel()
        gestureGuideHideTask = nil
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

    // MARK: - 第三层：SwiftUI NavigationStack 宿主

    /// 由 UIViewRepresentable 在创建／恢复同一控制器时安装。闭包只改 SwiftUI 路由状态。
    func installSwiftUIHost(
        routeID: UUID,
        hostToken: UUID,
        onRequestDismiss: @escaping () -> Void,
        onRequestRestore: @escaping () -> Void,
        onRequestExternalAV: @escaping (StreamItem) -> Void,
        onHostDismantled: @escaping () -> Void,
        onPictureInPictureBegan: (() -> Void)?,
        onPictureInPictureResumed: (() -> Void)?,
        onPictureInPictureTerminated: (() -> Void)?
    ) {
        swiftUIHostRouteID = routeID
        swiftUIHostToken = hostToken
        swiftUIRequestDismiss = onRequestDismiss
        swiftUIRequestRestore = onRequestRestore
        swiftUIRequestExternalAV = onRequestExternalAV
        swiftUIHostDismantled = onHostDismantled
        swiftUIPictureInPictureBegan = onPictureInPictureBegan
        swiftUIPictureInPictureResumed = onPictureInPictureResumed
        swiftUIPictureInPictureTerminated = onPictureInPictureTerminated
    }

    /// 系统恢复后同一 route 重新入栈并由新 host 取回控制器；尚未真正出现前不发系统 completion。
    func didReattachSwiftUIHostAfterPictureInPicture(routeID: UUID, hostToken: UUID) {
        guard swiftUIHostRouteID == routeID, swiftUIHostToken == hostToken else { return }
        handedOffToPictureInPicture = false
        normalDismissalInProgress = false
    }

    func isAwaitingSwiftUIRestoreAttachment(routeID: UUID) -> Bool {
        awaitingSwiftUIRestoreCompletion && swiftUIHostRouteID == routeID
    }

    /// SwiftUI destination 移除时调用。PiP 已交页面外会话时不清理；其余关闭走既有终态。
    func dismantleSwiftUIHost(routeID: UUID?, hostToken: UUID) {
        guard let expected = swiftUIHostRouteID, let routeID, routeID == expected,
              swiftUIHostToken == hostToken else { return }
        guard !handedOffToPictureInPicture else { return }
        if awaitingSwiftUIRestoreCompletion {
            awaitingSwiftUIRestoreCompletion = false
            AppLog.shared.log("直播 PiP 恢复界面完成 resumed=false：恢复页面未完成出现")
            player.completePictureInPictureRestore(false)
        }
        normalDismissalInProgress = false
        cleanupPlayerIfNeeded()
        swiftUIHostDismantled?()
    }

    /// 系统 interactivePopGestureRecognizer 开始前询问：仅退出自动开启且设备支持 PiP 时接管。
    func shouldInterceptSwiftUISystemEdgePop() -> Bool {
        guard !didFinish, !handedOffToPictureInPicture, !awaitingSwiftUIRestoreCompletion else { return false }
        let defaults = UserDefaults.standard
        let exitAuto = defaults.object(forKey: "exitAutoPiP") == nil ? false : defaults.bool(forKey: "exitAutoPiP")
        return exitAuto && player.pipSupported
    }

    func handleSwiftUISystemEdgeBack() {
        guard shouldInterceptSwiftUISystemEdgePop() else { return }
        AppLog.shared.log("直播页面接到系统左滑：按退出自动 PiP 路径处理")
        handleBackButton()
    }

    // MARK: - 第三层：SwiftUI binding 驱动的 PiP 页面交接

    /// 系统已确认 PiP 开始：交页面外会话持有，再通知 SwiftUI 把当前 route 置 nil。
    private func detachPlayerPageToPictureInPicture() {
        guard !didFinish, !normalDismissalInProgress,
              let routeID = swiftUIHostRouteID,
              let requestDismiss = swiftUIRequestDismiss else {
            AppLog.shared.log("直播 PiP 退页失败：SwiftUI 宿主回调缺失")
            return
        }
        handedOffToPictureInPicture = true
        swiftUIPictureInPictureBegan?()
        LivePictureInPictureSession.shared.adopt(controller: self, routeID: routeID)
        AppLog.shared.log("直播 PiP 由 SwiftUI binding 退出当前 route：\(routeID.uuidString.prefix(8))")
        requestDismiss()
    }

    /// KSME 系统恢复：通知父视图把同一 route 重新入栈，viewDidAppear 后才恢复播放并回调 completion。
    private func restorePlayerPageFromPictureInPicture(
        mode: UnifiedPictureInPictureController.StartMode
    ) {
        guard mode != .backgroundAutomatic else {
            player.completePictureInPictureRestore(true)
            return
        }
        guard let routeID = swiftUIHostRouteID,
              LivePictureInPictureSession.shared.isHolding(self),
              let requestRestore = swiftUIRequestRestore else {
            AppLog.shared.log("直播 PiP 恢复失败：页面外会话或 SwiftUI 入栈回调缺失")
            player.completePictureInPictureRestore(false)
            return
        }
        awaitingSwiftUIRestoreCompletion = true
        AppLog.shared.log("直播 PiP 恢复界面：请求 SwiftUI 重新入栈同一 route \(routeID.uuidString.prefix(8))")
        requestRestore()
    }

    private func closeNormally() {
        guard !didFinish, !normalDismissalInProgress else { return }
        normalDismissalInProgress = true
        if let swiftUIRequestDismiss {
            // SwiftUI pop 的 destination 真正移除时由 dismantle 调 cleanupPlayerIfNeeded()。
            swiftUIRequestDismiss()
            return
        }
        // 非 SwiftUI 宿主的安全回退（正常入口不会到这里）。
        dismiss(animated: true) { [weak self] in
            guard let self else { return }
            self.normalDismissalInProgress = false
            DispatchQueue.main.async {
                self.cleanupPlayerIfNeeded()
            }
        }
    }

    private func handleBackButton() {
        let defaults = UserDefaults.standard
        let exitAuto = defaults.object(forKey: "exitAutoPiP") == nil ? false : defaults.bool(forKey: "exitAutoPiP")
        if exitAuto, player.pipSupported {
            enterPictureInPicture(mode: .exitAutomatic)
        } else {
            closeNormally()
        }
    }

    private func enterPictureInPicture(mode: UnifiedPictureInPictureController.StartMode) {
        guard player.pipSupported else {
            showToast("设备不支持画中画：请换用支持画中画的系统版本或设备", seconds: 3)
            return
        }
        // 退出型 PiP：启动后若超时仍未真正开始（缓冲/断流无画面），兜底直接关页，避免返回卡死。
        cancelExitPiPTimeout()
        exitPiPPending = true
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.exitPiPPending else { return }
            AppLog.shared.log("退出自动 PiP 超时未开始，兜底直接关页")
            self.exitPiPPending = false
            self.closeNormally()
        }
        exitPiPTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        player.startPictureInPictureOnExit(mode: mode)
    }

    private func cancelExitPiPTimeout() {
        exitPiPTimeout?.cancel()
        exitPiPTimeout = nil
        exitPiPPending = false
    }

    private func switchToExternalAV(_ item: StreamItem) {
        cleanupPlayerIfNeeded()
        if let swiftUIRequestExternalAV {
            swiftUIRequestExternalAV(item)
            return
        }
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
        menuScrim.frame = bounds
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)

        let safeInsets = view.safeAreaInsets
        let safeTop = safeInsets.top
        let safeBottom = safeInsets.bottom
        let safeLeft = safeInsets.left
        let safeRight = safeInsets.right
        let safeWidth = max(0, bounds.width - safeLeft - safeRight)
        let safeCenterX = safeLeft + safeWidth / 2
        let topBarHeight: CGFloat = 44
        // 横屏时 safeTop 可为 0；沿用横向 16pt 内容边距，避免顶栏贴住物理屏幕上沿。
        let topBarY = max(safeTop + 4, 16)
        let topBarX = safeLeft + 16
        let topBarWidth = max(0, safeWidth - 32)
        // 顶栏、…、锁/列表与底栏都必须整体避开四边安全区；灵动岛在横屏位于一侧中部。
        setChromeFrame(topBar, CGRect(x: topBarX, y: topBarY, width: topBarWidth, height: topBarHeight))
        backButton.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        moreButton.frame = CGRect(x: max(0, topBar.bounds.width - 44), y: 0, width: 44, height: 44)
        let capsuleMaxWidth = min(300, max(150, topBar.bounds.width - 44 * 2 - 20))
        let capsuleFit = capsuleLabel.sizeThatFits(CGSize(width: capsuleMaxWidth, height: 40))
        let capsuleWidth = min(capsuleMaxWidth, max(150, ceil(capsuleFit.width)))
        // 胶囊与两边 44pt 圆钮同高、顶部齐平。
        timeCapsule.frame = CGRect(x: (topBar.bounds.width - capsuleWidth) / 2, y: 0, width: capsuleWidth, height: 44)
        capsuleGlass.frame = timeCapsule.bounds
        capsuleLabel.frame = timeCapsule.bounds

        // 严格对齐原 SwiftUI bottomBar：左右各 18pt、胶囊内左右各 4pt、上下各 8pt；
        // 五个按钮等宽平分，不随录制状态改变 dock 大小或挤动图标。
        let dockHeight: CGFloat = 60
        let dockWidth = max(0, safeWidth - Theme.hPad * 2)
        let dockX = safeLeft + Theme.hPad
        let anchorCenter = DockLayout.anchorCenterFromBottom(inset: safeBottom)
        let dockY = bounds.height - anchorCenter - dockHeight / 2
        setChromeFrame(bottomDock, CGRect(x: dockX, y: dockY, width: dockWidth, height: dockHeight))
        dockGlass.frame = bottomDock.bounds
        let innerInset: CGFloat = 4
        let buttonWidth = max(0, (dockWidth - innerInset * 2) / CGFloat(dockButtons.count))
        var buttonX = innerInset
        let buttonY: CGFloat = 8
        for (index, button) in dockButtons.enumerated() {
            button.frame = CGRect(x: buttonX, y: buttonY, width: buttonWidth, height: 44)
            buttonX += buttonWidth
        }

        let leftSize = leftStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let leftHeight = min(98, ceil(leftSize.height))
        // 对齐旧 LiveStreamView / 录像回放页：锁定/播列表、解锁钮都固定在左侧垂直中心。
        setChromeFrame(leftStack, CGRect(x: safeLeft + 16, y: (bounds.height - leftHeight) / 2, width: 44, height: leftHeight))
        setChromeFrame(lockOnlyButton, CGRect(x: safeLeft + 16, y: (bounds.height - 44) / 2, width: 44, height: 44))

        let guideTop = topBarY + topBarHeight + 18
        let guideBottom = max(guideTop + 110, dockY - 44)
        let guideTotal = max(100, guideBottom - guideTop)
        let topZoneHeight = max(58, min(138, guideTotal * 0.205))
        let zoneGap = max(8, min(18, guideTotal * 0.026))
        let lowerZoneTop = guideTop + topZoneHeight + zoneGap
        let guideLeft = safeLeft + 20
        let guideWidth = max(0, safeWidth - 40)
        gestureTopZoneRect = CGRect(x: guideLeft, y: guideTop, width: guideWidth, height: topZoneHeight)
        gestureLowerZoneRect = CGRect(x: guideLeft, y: lowerZoneTop, width: guideWidth,
                                      height: max(70, guideBottom - lowerZoneTop))
        gestureGuideView.frame = bounds
        gestureGuideView.topZone = gestureTopZoneRect
        gestureGuideView.lowerZone = gestureLowerZoneRect

        errorDim.frame = bounds
        if !errorStack.isHidden {
            let cardWidth = min(340, max(0, safeWidth - 48))
            let fitting = errorStack.systemLayoutSizeFitting(CGSize(width: cardWidth, height: CGFloat.greatestFiniteMagnitude),
                                                              withHorizontalFittingPriority: .required,
                                                              verticalFittingPriority: .fittingSizeLevel)
            let cardHeight = ceil(fitting.height)
            errorStack.frame = CGRect(x: safeCenterX - cardWidth / 2,
                                      y: max(safeTop + 48, (bounds.height - cardHeight) / 2),
                                      width: cardWidth, height: cardHeight)
        }

        layoutMoreMenuIfNeeded()

        if showDebug {
            let maxPanelWidth = min(440, max(0, safeWidth - 32))
            let text = debugLabel.attributedText
            let natural = text?.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude,
                                                          height: CGFloat.greatestFiniteMagnitude),
                                             options: [.usesLineFragmentOrigin, .usesFontLeading],
                                             context: nil).width ?? 300
            let panelWidth = min(maxPanelWidth, max(260, ceil(natural) + 30))
            let textWidth = max(80, panelWidth - 28)
            let fittedHeight = text?.boundingRect(with: CGSize(width: textWidth,
                                                                height: CGFloat.greatestFiniteMagnitude),
                                                  options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                  context: nil).height ?? 150
            let topRowHeight: CGFloat = 46
            let panelTop = controlsVisible ? topBarY + topBarHeight + 8 : safeTop + 8
            let maxHeight = max(120, bounds.height - panelTop - safeBottom - 12)
            let panelHeight = min(maxHeight, topRowHeight + ceil(fittedHeight) + 14)
            debugPanel.frame = CGRect(x: safeCenterX - panelWidth / 2,
                                      y: panelTop, width: panelWidth, height: panelHeight)
            debugGlass.frame = debugPanel.bounds
            debugTitleIcon.frame = CGRect(x: 14, y: 10, width: 20, height: 26)
            debugTitleLabel.frame = CGRect(x: 38, y: 8, width: 68, height: 30)
            let closeX = panelWidth - 40
            let copyWidth: CGFloat = 92
            let copyX = max(112, (panelWidth - copyWidth) / 2)
            debugCopyButton.frame = CGRect(x: copyX, y: 8, width: copyWidth, height: 32)
            debugCloseButton.frame = CGRect(x: closeX, y: 8, width: 32, height: 32)
            debugLabel.frame = CGRect(x: 14, y: 44, width: textWidth,
                                      height: max(0, panelHeight - topRowHeight - 4))
        }

        if !hintContainer.isHidden {
            let maxWidth = max(100, safeWidth - 40)
            let hPad: CGFloat = 18
            let vPad: CGFloat = 12
            let iconWidth: CGFloat = 18
            let spacing: CGFloat = 8
            let textMax = max(40, maxWidth - hPad * 2 - iconWidth - spacing)
            let fitted = hintLabel.sizeThatFits(CGSize(width: textMax, height: CGFloat.greatestFiniteMagnitude))
            let textWidth = min(textMax, ceil(fitted.width))
            let hasProgress = !hintProgressTrack.isHidden
            let contentWidth = max(iconWidth + spacing + textWidth, hasProgress ? 132 : 0)
            let width = min(maxWidth, contentWidth + hPad * 2)
            let height = vPad * 2 + 18 + (hasProgress ? 12 : 0)
            hintContainer.frame = CGRect(x: safeCenterX - width / 2,
                                         y: (bounds.height - height) / 2,
                                         width: width, height: height)
            hintGlass.frame = hintContainer.bounds
            hintIcon.frame = CGRect(x: hPad, y: vPad, width: iconWidth, height: 18)
            hintLabel.frame = CGRect(x: hPad + iconWidth + spacing, y: vPad,
                                     width: max(0, width - hPad * 2 - iconWidth - spacing), height: 18)
            if hasProgress {
                hintProgressTrack.frame = CGRect(x: (width - 132) / 2, y: vPad + 30, width: 132, height: 4)
                let fraction = min(1, max(0, hintProgressTrack.tag == 0 ? 0 : CGFloat(hintProgressTrack.tag) / 100))
                hintProgressFill.frame = CGRect(x: 0, y: 0, width: 132 * fraction, height: 4)
            }
        }

        if !toastContainer.isHidden {
            let maxWidth = max(80, safeWidth - 40)
            let iconWidth: CGFloat = 18
            let spacing: CGFloat = 8
            let horizontalPadding: CGFloat = 16
            let textMax = max(40, maxWidth - horizontalPadding * 2 - iconWidth - spacing)
            let fitted = toastLabel.sizeThatFits(CGSize(width: textMax, height: CGFloat.greatestFiniteMagnitude))
            let textWidth = min(textMax, ceil(fitted.width))
            let width = min(maxWidth, horizontalPadding * 2 + iconWidth + spacing + textWidth)
            let height: CGFloat = 42
            let bottom = dockY - 14
            toastContainer.frame = CGRect(x: safeCenterX - width / 2,
                                          y: max(safeTop + 64, bottom - height),
                                          width: width, height: height)
            toastGlass.frame = toastContainer.bounds
            toastIcon.frame = CGRect(x: horizontalPadding, y: (height - 18) / 2, width: iconWidth, height: 18)
            toastLabel.frame = CGRect(x: horizontalPadding + iconWidth + spacing, y: 0,
                                      width: max(0, width - horizontalPadding * 2 - iconWidth - spacing),
                                      height: height)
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
        if var config = moreButton.configuration {
            config.indicator = .none
            moreButton.configuration = config
        }
        moreButton.showsMenuAsPrimaryAction = true
        rebuildNativeMoreMenu()
        capsuleLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        capsuleLabel.backgroundColor = .clear
        capsuleLabel.layer.cornerRadius = 0
        capsuleLabel.numberOfLines = 1
        capsuleLabel.lineBreakMode = .byClipping
        capsuleLabel.isUserInteractionEnabled = false
        capsuleLabel.accessibilityLabel = "时间和网速"
        timeCapsule.backgroundColor = .clear
        timeCapsule.isUserInteractionEnabled = false
        timeCapsule.addSubview(capsuleGlass)
        timeCapsule.addSubview(capsuleLabel)
        topBar.addSubview(backButton)
        topBar.addSubview(moreButton)
        topBar.addSubview(timeCapsule)
        view.addSubview(topBar)

        styleCircleButton(lockButton, symbol: "lock.open", label: "锁定手势")
        styleCircleButton(playlistButton, symbol: "list.bullet.rectangle", label: "播放列表")
        lockButton.addTarget(self, action: #selector(toggleGesturesLock), for: .touchUpInside)
        playlistButton.addTarget(self, action: #selector(openPlaylist), for: .touchUpInside)
        playlistButton.isHidden = store.items(in: libraryScope).count <= 1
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

        bottomDock.backgroundColor = .clear
        bottomDock.clipsToBounds = false
        bottomDock.addSubview(dockGlass)
        styleDockButton(screenshotButton, symbol: "camera", label: "截图")
        styleDockButton(recordButton, symbol: "record.circle", label: "录制")
        recordButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        recordActiveBackground.backgroundColor = UIColor.white.withAlphaComponent(0.09)
        recordActiveBackground.layer.cornerRadius = 18
        recordActiveBackground.layer.borderWidth = 0.8
        recordActiveBackground.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        recordActiveBackground.isUserInteractionEnabled = false
        recordActiveBackground.isHidden = true
        recordIconView.image = UIImage(systemName: "record.circle",
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        recordIconView.tintColor = UIColor(red: 48.0 / 255.0, green: 209.0 / 255.0, blue: 88.0 / 255.0, alpha: 1)
        recordIconView.contentMode = .center
        recordTimeLabel.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        recordTimeLabel.textColor = .white
        recordTimeLabel.textAlignment = .center
        recordActiveBackground.isHidden = true
        recordIconView.isHidden = true
        recordTimeLabel.isHidden = true
        recordButton.addSubview(recordActiveBackground)
        recordButton.addSubview(recordIconView)
        recordButton.addSubview(recordTimeLabel)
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
        menuPanel.backgroundColor = .clear
        menuPanel.clipsToBounds = false
        menuPanel.addSubview(menuGlass)
        menuScroll.showsVerticalScrollIndicator = true
        menuScroll.alwaysBounceVertical = false
        menuScroll.clipsToBounds = true
        menuScroll.layer.cornerRadius = 28
        menuScroll.layer.cornerCurve = .continuous
        menuPanel.addSubview(menuScroll)
        menuScroll.addSubview(menuContentView)
        menuPanel.isHidden = true
        view.addSubview(menuPanel)
        menuParentDim.backgroundColor = UIColor.black.withAlphaComponent(0.34)
        menuParentDim.layer.cornerRadius = 28
        menuParentDim.layer.cornerCurve = .continuous
        menuParentDim.clipsToBounds = true
        menuParentDim.isUserInteractionEnabled = false
        menuParentDim.isHidden = true
        view.addSubview(menuParentDim)

        menuChildPanel.backgroundColor = .clear
        menuChildPanel.clipsToBounds = false
        menuChildPanel.addSubview(menuChildGlass)
        menuChildScroll.showsVerticalScrollIndicator = true
        menuChildScroll.alwaysBounceVertical = false
        menuChildScroll.clipsToBounds = true
        menuChildScroll.layer.cornerRadius = 28
        menuChildScroll.layer.cornerCurve = .continuous
        menuChildPanel.addSubview(menuChildScroll)
        menuChildScroll.addSubview(menuChildContentView)
        menuChildPanel.isHidden = true
        view.addSubview(menuChildPanel)

        debugPanel.backgroundColor = .clear
        debugPanel.clipsToBounds = false
        debugPanel.addSubview(debugGlass)
        debugPanel.isHidden = true
        debugTitleIcon.image = UIImage(systemName: "waveform.path.ecg",
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        debugTitleIcon.tintColor = UIColor(red: 1.0, green: 0.30, blue: 0.40, alpha: 1)
        debugTitleIcon.contentMode = .scaleAspectFit
        debugTitleLabel.text = "调试信息"
        debugTitleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        debugTitleLabel.textColor = .white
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
        debugPanel.addSubview(debugTitleIcon)
        debugPanel.addSubview(debugTitleLabel)
        debugPanel.addSubview(debugCopyButton)
        debugPanel.addSubview(debugCloseButton)
        debugPanel.addSubview(debugLabel)
        view.addSubview(debugPanel)

        hintContainer.backgroundColor = .clear
        hintContainer.isUserInteractionEnabled = false
        hintContainer.isHidden = true
        hintContainer.addSubview(hintGlass)
        hintIcon.tintColor = .white
        hintIcon.contentMode = .center
        hintContainer.addSubview(hintIcon)
        hintLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        hintLabel.textColor = .white
        hintLabel.textAlignment = .center
        hintLabel.numberOfLines = 1
        hintContainer.addSubview(hintLabel)
        hintProgressTrack.backgroundColor = UIColor.white.withAlphaComponent(0.22)
        hintProgressTrack.layer.cornerRadius = 2
        hintProgressTrack.clipsToBounds = true
        hintProgressTrack.isHidden = true
        hintProgressFill.backgroundColor = UIColor(Theme.accentAccessible)
        hintProgressFill.layer.cornerRadius = 2
        hintProgressTrack.addSubview(hintProgressFill)
        hintContainer.addSubview(hintProgressTrack)
        view.addSubview(hintContainer)
        toastContainer.backgroundColor = .clear
        toastContainer.isUserInteractionEnabled = false
        toastContainer.isHidden = true
        toastContainer.addSubview(toastGlass)
        toastIcon.tintColor = .white
        toastIcon.contentMode = .center
        toastContainer.addSubview(toastIcon)
        toastLabel.font = .systemFont(ofSize: 13.5, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.backgroundColor = .clear
        toastLabel.numberOfLines = 1
        toastLabel.lineBreakMode = .byTruncatingTail
        toastContainer.addSubview(toastLabel)
        view.addSubview(toastContainer)

        chromeViews = [topBar, leftStack, bottomDock]
        for chrome in chromeViews {
            chrome.alpha = 1
            chrome.isHidden = true
            chrome.isUserInteractionEnabled = false
        }
        updateLockButton()
        updatePlayPauseButton()
        updateRecordButton()
        refreshCapsule()
    }

    func styleCircleButton(_ button: UIButton, symbol: String, label: String) {
        button.overrideUserInterfaceStyle = .dark
        button.tintColor = .white
        var config = UIButton.Configuration.glass()
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        config.baseForegroundColor = .white
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        button.configuration = config
        button.accessibilityLabel = label
    }

    func styleDockButton(_ button: UIButton, symbol: String, label: String) {
        button.tintColor = .white
        button.backgroundColor = .clear
        button.clipsToBounds = false
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)), for: .normal)
        button.accessibilityLabel = label
    }

    func styleTextButton(_ button: UIButton, title: String, prominent: Bool) {
        button.overrideUserInterfaceStyle = .dark
        button.tintColor = .white
        var config = UIButton.Configuration.glass()
        config.title = title
        config.baseForegroundColor = prominent ? UIColor(red: 0.25, green: 0.88, blue: 0.58, alpha: 1) : .white
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
            return outgoing
        }
        button.configuration = config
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
        if n >= 3600 {
            return String(format: "%d:%02d:%02d", n / 3600, (n % 3600) / 60, n % 60)
        }
        return String(format: "%02d:%02d", n / 60, n % 60)
    }

    private func refreshCapsule() {
        let text = String(format: "%@  ↓ %.0f KB/s", liveTimeText, speed)
        guard capsuleLabel.text != text else { return }
        capsuleLabel.text = text
        if view.bounds.width > 0 {
            // 首次进入时文字会从 0 增长到完整时间/实时网速；随内容重排，避免沿用首次短文本的宽度导致截断。
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    private func updateLockButton() {
        let symbol = gesturesEnabled ? "lock.open" : "lock.fill"
        var config = lockButton.configuration
        config?.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        lockButton.configuration = config
        lockButton.accessibilityLabel = gesturesEnabled ? "锁定手势" : "解锁手势"
    }

    private func updatePlayPauseButton() {
        let symbol = isPlaying ? "pause.fill" : "play.fill"
        playPauseButton.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)), for: .normal)
        playPauseButton.accessibilityLabel = isPlaying ? "暂停" : "播放"
    }

    private func updateRecordButton() {
        if recording {
            let start = recordStartedAt ?? Date()
            let elapsed = Date().timeIntervalSince(start)
            recordButton.setImage(nil, for: .normal)
            recordButton.setTitle(nil, for: .normal)
            recordButton.alpha = 1
            recordActiveBackground.isHidden = false
            recordIconView.isHidden = false
            recordTimeLabel.isHidden = false
            let centerX = recordButton.bounds.midX
            let innerWidth: CGFloat = 64
            recordActiveBackground.frame = CGRect(x: centerX - innerWidth / 2, y: 0, width: innerWidth, height: 44)
            recordIconView.frame = CGRect(x: centerX - 8, y: 3, width: 16, height: 16)
            recordTimeLabel.frame = CGRect(x: centerX - innerWidth / 2, y: 18, width: innerWidth, height: 23)
            recordTimeLabel.text = recTimeText(elapsed)
            recordIconView.alpha = UIAccessibility.isReduceMotionEnabled || Int(Date().timeIntervalSince1970 * 2) % 2 == 0 ? 1 : 0.30
            recordButton.accessibilityLabel = "停止录制"
        } else {
            recordButton.alpha = 1
            recordButton.tintColor = .white
            recordButton.setTitle(nil, for: .normal)
            recordButton.setImage(UIImage(systemName: "record.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)), for: .normal)
            recordActiveBackground.isHidden = true
            recordIconView.isHidden = true
            recordIconView.alpha = 1
            recordTimeLabel.isHidden = true
            recordButton.accessibilityLabel = "录制"
        }
    }

    @objc private func takeScreenshot() {
        let saved = player.captureSnapshot(isHiddenSource: current.isHidden)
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
        } else if player.startRecordingDefault(isHiddenSource: current.isHidden) != nil {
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
        enterPictureInPicture(mode: .manual)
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
        setControlsVisible(true, animated: true)
        player.switchTo(current.url)
        scheduleControlsHide()
    }

    @objc private func closeFromError() {
        closeNormally()
    }
}

// MARK: - 手势、控件显隐、提示

extension LiveUIKitPlayerController {
    /// 显隐动画期间状态栏安全区变化会再次进入 layoutChrome；带 transform 的视图不能直接写 frame。
    /// 用 bounds + center 保留模型坐标，避免 UIKit 把 frame 换算成错误 center 造成“先弹出再强隐”。
    private func setChromeFrame(_ chrome: UIView, _ rect: CGRect) {
        chrome.bounds = CGRect(origin: .zero, size: rect.size)
        chrome.center = CGPoint(x: rect.midX, y: rect.midY)
    }

    private func hiddenChromeTransform(for chrome: UIView) -> CGAffineTransform {
        if chrome === topBar {
            return CGAffineTransform(translationX: 0, y: -(chrome.center.y + chrome.bounds.height / 2 + 8))
        }
        if chrome === leftStack {
            return CGAffineTransform(translationX: -(chrome.center.x + chrome.bounds.width / 2 + 8), y: 0)
        }
        if chrome === bottomDock {
            return CGAffineTransform(translationX: 0, y: view.bounds.height - (chrome.center.y - chrome.bounds.height / 2) + 8)
        }
        return .identity
    }

    private func hiddenLockTransform() -> CGAffineTransform {
        CGAffineTransform(translationX: -(lockOnlyButton.center.x + lockOnlyButton.bounds.width / 2 + 8), y: 0)
    }

    private func setControlsVisible(_ visible: Bool, animated: Bool) {
        if !visible {
            // 菜单不是 chromeViews 子视图，隐藏控件时必须先让 UIKit 收起系统菜单。
            dismissNativeMoreMenuIfNeeded()
            if !gestureGuideView.isHidden { hideGestureGuide(animated: false) }
        }
        guard controlsVisible != visible || chromeViews.contains(where: { $0.isHidden == visible }) else { return }
        controlsVisible = visible
        // 对齐 iPlayer 观察：顶栏从上、锁定/列表从左、底栏从下进出；沿用原播放器 0.2s easeInOut。
        // 毛玻璃层只做位移，不做 alpha<1 淡出。
        if showDebug { view.setNeedsLayout() }
        guard animated, view.window != nil else {
            for chrome in chromeViews {
                chrome.layer.removeAllAnimations()
                chrome.alpha = 1
                chrome.transform = visible ? .identity : hiddenChromeTransform(for: chrome)
                chrome.isHidden = !visible
                chrome.isUserInteractionEnabled = visible
            }
            setNeedsStatusBarAppearanceUpdate()
            if showDebug { view.layoutIfNeeded() }
            return
        }

        if visible {
            for chrome in chromeViews {
                if chrome.isHidden {
                    chrome.transform = hiddenChromeTransform(for: chrome)
                    chrome.isHidden = false
                }
                chrome.alpha = 1
                chrome.isUserInteractionEnabled = true
            }
            UIView.animate(withDuration: 0.2, delay: 0,
                           options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                for chrome in self.chromeViews { chrome.transform = .identity }
                self.setNeedsStatusBarAppearanceUpdate()
                if self.showDebug { self.view.layoutIfNeeded() }
            }
        } else {
            for chrome in chromeViews { chrome.isUserInteractionEnabled = false }
            UIView.animate(withDuration: 0.2, delay: 0,
                           options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                for chrome in self.chromeViews {
                    chrome.transform = self.hiddenChromeTransform(for: chrome)
                }
                self.setNeedsStatusBarAppearanceUpdate()
                if self.showDebug { self.view.layoutIfNeeded() }
            } completion: { _ in
                guard !self.controlsVisible else { return }
                for chrome in self.chromeViews {
                    chrome.layer.removeAllAnimations()
                    chrome.isHidden = true
                }
            }
        }
    }

    private func setLockOnlyVisible(_ visible: Bool, animated: Bool) {
        guard lockOnlyVisible != visible || lockOnlyButton.isHidden == visible else { return }
        lockOnlyVisible = visible
        lockOnlyButton.alpha = 1
        if animated, view.window != nil {
            if visible {
                if lockOnlyButton.isHidden {
                    lockOnlyButton.transform = hiddenLockTransform()
                    lockOnlyButton.isHidden = false
                }
                lockOnlyButton.isUserInteractionEnabled = true
                UIView.animate(withDuration: 0.2, delay: 0,
                               options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                    self.lockOnlyButton.transform = .identity
                }
            } else {
                lockOnlyButton.isUserInteractionEnabled = false
                UIView.animate(withDuration: 0.2, delay: 0,
                               options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                    self.lockOnlyButton.transform = self.hiddenLockTransform()
                } completion: { _ in
                    guard !self.lockOnlyVisible else { return }
                    self.lockOnlyButton.layer.removeAllAnimations()
                    self.lockOnlyButton.isHidden = true
                }
            }
        } else {
            lockOnlyButton.layer.removeAllAnimations()
            lockOnlyButton.transform = visible ? .identity : hiddenLockTransform()
            lockOnlyButton.isHidden = !visible
            lockOnlyButton.isUserInteractionEnabled = visible
        }
    }

    /// 原生 UIMenu 由系统 Window 承载，不会随 chrome 的 transform/hidden 一起消失。
    /// Apple 公开 API：UIButton.isHeld 表示菜单可见；contextMenuInteraction.dismissMenu() 主动收起。
    private func dismissNativeMoreMenuIfNeeded() {
        guard moreButton.isHeld else { return }
        AppLog.shared.log("控件隐藏：收起原生更多菜单")
        moreButton.contextMenuInteraction?.dismissMenu()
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
        hideGestureGuide(animated: false)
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
        showToast("控制手势已启用", seconds: 3, symbol: "checkmark.circle.fill")
        showGestureGuide(seconds: 3)
        scheduleControlsHide()
    }

    private func showGestureGuide(seconds: TimeInterval = 3) {
        guard gesturesEnabled else { return }
        gestureGuideHideTask?.cancel()
        gestureGuideHideTask = nil
        gestureGuideView.isHidden = false
        UIView.animate(withDuration: 0.18, animations: {
            self.gestureGuideView.alpha = 1
        })
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            UIView.animate(withDuration: 0.22, animations: {
                self.gestureGuideView.alpha = 0
            }, completion: { _ in
                if self.gestureGuideView.alpha == 0 { self.gestureGuideView.isHidden = true }
            })
        }
        gestureGuideHideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private func hideGestureGuide(animated _: Bool) {
        gestureGuideHideTask?.cancel()
        gestureGuideHideTask = nil
        gestureGuideView.layer.removeAllAnimations()
        gestureGuideView.alpha = 0
        gestureGuideView.isHidden = true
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
                  !self.showPlaylist else { return }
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

    private func showToast(_ text: String, seconds: TimeInterval = 1.8, symbol: String? = nil) {
        toastClearTask?.cancel()
        toastToken &+= 1
        let token = toastToken
        let iconName = symbol ?? FeedbackTone(text).symbol
        toastIcon.image = UIImage(systemName: iconName,
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        toastLabel.text = text
        toastContainer.isHidden = false
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.toastToken == token else { return }
            // 毛玻璃 UIVisualEffectView 不能通过父视图 alpha 淡出；到点直接隐藏。
            self.toastContainer.isHidden = true
        }
        toastClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private func showHint(_ text: String) {
        hintClearTask?.cancel()
        let symbol: String
        if text.hasPrefix("亮度") {
            symbol = "sun.max.fill"
        } else if text.hasPrefix("音量") {
            symbol = "speaker.wave.2.fill"
        } else if text.contains("锁定") {
            symbol = "lock.fill"
        } else {
            symbol = "info.circle"
        }
        hintIcon.image = UIImage(systemName: symbol,
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        hintLabel.text = text
        if text.hasPrefix("亮度") || text.hasPrefix("音量"),
           let percent = text.components(separatedBy: CharacterSet.decimalDigits.inverted)
            .compactMap({ Int($0) }).first {
            hintProgressTrack.tag = min(100, max(0, percent))
            hintProgressTrack.isHidden = false
        } else {
            hintProgressTrack.tag = 0
            hintProgressTrack.isHidden = true
        }
        hintContainer.isHidden = false
        hintContainer.alpha = 1
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // 玻璃胶囊不能做父视图 alpha 淡出；到点直接收起。
            self.hintContainer.isHidden = true
        }
        hintClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: task)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: gestureLayer)
        switch gesture.state {
        case .began:
            lockHintShown = false
            panZone = .none
            gestureActive = false
            let start = gesture.location(in: gestureLayer)
            guard gesturesEnabled else {
                if !lockHintShown {
                    lockHintShown = true
                    showToast("控制手势已锁定，点锁按钮解锁", seconds: 1.6)
                    revealLockOnlyTemporarily()
                }
                return
            }
            // 对齐 iPlayer 截图：上部虚线区下拉返回；下部虚线区以中线分左右上下滑动调亮度/音量。
            if gestureTopZoneRect.contains(start) {
                panZone = .topReturn
                gestureActive = true
            } else if gestureLowerZoneRect.contains(start) {
                panZone = start.x <= gestureLowerZoneRect.midX ? .brightness : .volume
                gestureActive = true
                gestureStartVolume = volume
                gestureStartBrightness = UIScreen.main.brightness
            }
        case .changed:
            guard gesturesEnabled else {
                if !lockHintShown {
                    lockHintShown = true
                    showToast("控制手势已锁定，点锁按钮解锁", seconds: 1.6)
                    revealLockOnlyTemporarily()
                }
                return
            }
            guard gestureActive else { return }
            switch panZone {
            case .brightness, .volume:
                guard abs(translation.y) >= abs(translation.x) else { return }
                applyPan(translation)
            case .topReturn, .none:
                break
            }
        case .ended, .cancelled, .failed:
            let zone = panZone
            let wasActive = gestureActive
            defer {
                gestureActive = false
                panZone = .none
                lockHintShown = false
            }
            guard gesturesEnabled else { return }
            guard gesture.state == .ended, wasActive else { return }
            if zone == .topReturn, translation.y >= 64, abs(translation.y) > abs(translation.x) {
                handleBackButton()
            }
        default:
            break
        }
    }

    private func applyPan(_ translation: CGPoint) {
        let delta = Float(-translation.y / 200.0)
        switch panZone {
        case .volume:
            let next = min(1, max(0, gestureStartVolume + delta))
            volume = next
            player.setVolume(next)
            UserDefaults.standard.set(next, forKey: "globalPlayerVolume")
            showHint("音量 \(Int((next * 100).rounded()))%")
        case .brightness:
            let next = min(1, max(0.02, gestureStartBrightness + CGFloat(delta)))
            UIScreen.main.brightness = next
            showHint("亮度 \(Int((next * 100).rounded()))%")
        case .topReturn, .none:
            break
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
        moreMenuPage = .root
        rebuildMoreMenu()
        menuParentDim.isHidden = true
        menuChildPanel.isHidden = true
        showMoreMenu = true
        menuScrim.isHidden = false
        menuPanel.isHidden = false
        menuPanel.isUserInteractionEnabled = true
        view.setNeedsLayout()
        view.layoutIfNeeded()
        menuAnimationGeneration &+= 1
        menuPanel.transform = CGAffineTransform(scaleX: 0.90, y: 0.90)
        UIView.animate(withDuration: 0.30, delay: 0,
                       usingSpringWithDamping: 0.82, initialSpringVelocity: 0.25,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.menuPanel.transform = .identity
        }
    }

    @objc private func dismissMoreMenu() {
        guard showMoreMenu else { return }
        hideMoreMenu()
        if controlsVisible { scheduleControlsHide() }
    }

    private func hideMoreMenu() {
        guard showMoreMenu || !menuPanel.isHidden else { return }
        showMoreMenu = false
        moreMenuPage = .root
        menuPanel.isUserInteractionEnabled = false
        menuChildPanel.isUserInteractionEnabled = false
        menuAnimationGeneration &+= 1
        let generation = menuAnimationGeneration
        let childVisible = !menuChildPanel.isHidden
        UIView.animate(withDuration: 0.20, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.menuPanel.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
            if childVisible {
                self.menuChildPanel.transform = CGAffineTransform(translationX: 0, y: -18)
                    .scaledBy(x: 0.94, y: 0.82)
            }
            self.menuParentDim.alpha = 0
        } completion: { _ in
            guard generation == self.menuAnimationGeneration else { return }
            self.menuScrim.isHidden = true
            self.menuPanel.isHidden = true
            self.menuPanel.transform = .identity
            self.menuPanel.isUserInteractionEnabled = true
            self.menuParentDim.isHidden = true
            self.menuParentDim.alpha = 1
            self.menuChildPanel.isHidden = true
            self.menuChildPanel.transform = .identity
            self.menuChildPanel.isUserInteractionEnabled = true
        }
    }

    private func chooseFill(_ index: Int) {
        fillMode = index
        player.setFillMode(index)
        rebuildNativeMoreMenu()
        if controlsVisible { scheduleControlsHide() }
    }

    private func chooseRate(_ rate: Float) {
        playbackRate = min(2.0, max(0.5, rate))
        UserDefaults.standard.set(playbackRate, forKey: "livePlaybackRate")
        player.setRate(playbackRate)
        rebuildNativeMoreMenu()
        if controlsVisible { scheduleControlsHide() }
        showToast("播放倍速：\(rateText)")
    }

    private var rateText: String {
        String(format: "%g", Double(playbackRate)) + "x"
    }

    private var fillName: String {
        fillMode == 0 ? "适应" : (fillMode == 1 ? "填充" : "拉伸")
    }

    /// “…”菜单完全使用系统原生 UIMenu/UIAction：展开、二级菜单叠层、勾选、点击外部收起和回弹动画
    /// 都由 UIKit 自己处理，不再手绘面板或填写自定动画曲线。
    private func rebuildNativeMoreMenu() {
        func image(_ name: String, _ size: CGFloat = 18, _ weight: UIImage.SymbolWeight = .regular) -> UIImage? {
            UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))
        }
        func action(_ title: String, icon: String, checked: Bool? = nil,
                    handler: @escaping () -> Void) -> UIAction {
            let state: UIMenuElement.State = checked == true ? .on : .off
            return UIAction(title: title, image: image(icon, 17), state: state) { _ in handler() }
        }

        let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
        let speedActions = rates.map { rate in
            let title = String(format: "%g", Double(rate)) + "x"
            let selected = abs(playbackRate - rate) < 0.001
            return UIAction(title: title,
                            image: image("gauge.with.dots.needle.67percent", 17),
                            state: selected ? .on : .off) { [weak self] _ in
                self?.chooseRate(rate)
            }
        }
        let speedMenu = UIMenu(title: "播放倍速 (\(rateText))",
                               image: image("gauge.with.dots.needle.67percent", 18),
                               children: speedActions)

        let fillOptions: [(String, String)] = [
            ("rectangle.inset.filled", "适应"),
            ("rectangle.fill", "填充"),
            ("arrow.up.left.and.arrow.down.right", "拉伸"),
        ]
        let fillActions = fillOptions.enumerated().map { index, option in
            action(option.1, icon: option.0, checked: fillMode == index) { [weak self] in
                self?.chooseFill(index)
            }
        }
        let fillMenu = UIMenu(title: "画面填充（\(fillName)）",
                              image: image("rectangle.inset.filled", 18),
                              children: fillActions)

        let maxTitle = maxRecordSeconds > 0 ? "最大录像时间 (\(maxRecordSeconds)s)" : "最大录像时间"
        let maxAction = action(maxTitle, icon: "clock.arrow.circlepath") { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                self?.openMaximumRecordDialog()
            }
        }
        let debugAction = action("调试信息", icon: "waveform.path.ecg") { [weak self] in
            self?.chooseDebugFromMenu()
        }
        moreButton.menu = UIMenu(children: [speedMenu, fillMenu, maxAction, debugAction])
    }

    private func switchMoreMenuPage(_ page: MoreMenuPage) {
        if page == .root {
            menuPanel.isUserInteractionEnabled = true
            menuChildPanel.isUserInteractionEnabled = false
            menuAnimationGeneration &+= 1
            let generation = menuAnimationGeneration
            UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                self.menuParentDim.alpha = 0
                self.menuChildPanel.transform = CGAffineTransform(translationX: 0, y: -20)
                    .scaledBy(x: 0.94, y: 0.82)
            } completion: { _ in
                guard generation == self.menuAnimationGeneration else { return }
                self.moreMenuPage = .root
                self.menuParentDim.isHidden = true
                self.menuParentDim.alpha = 1
                self.menuChildPanel.isHidden = true
                self.menuChildPanel.transform = .identity
                self.menuChildPanel.isUserInteractionEnabled = true
            }
            return
        } else {
            moreMenuPage = page
            rebuildChildMenu()
            menuPanel.isUserInteractionEnabled = false
            menuParentDim.isHidden = false
            menuParentDim.alpha = 0
            menuChildPanel.isHidden = false
            menuChildPanel.isUserInteractionEnabled = false
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()
        menuAnimationGeneration &+= 1
        let generation = menuAnimationGeneration
        // 从被点中的一级行位置展开，使用弹簧形变模拟原生菜单过渡；玻璃层不做 alpha 动画。
        menuChildPanel.transform = CGAffineTransform(translationX: 0, y: -26)
            .scaledBy(x: 0.94, y: 0.72)
        UIView.animate(withDuration: 0.34, delay: 0, usingSpringWithDamping: 0.80,
                       initialSpringVelocity: 0.35,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.menuParentDim.alpha = 1
            self.menuChildPanel.transform = .identity
        } completion: { _ in
            guard generation == self.menuAnimationGeneration else { return }
            self.menuChildPanel.isUserInteractionEnabled = true
        }
    }

    private func openMaximumRecordDialog() {
        hideMoreMenu()
        let alert = UIAlertController(title: "设置最大录像时间",
                                      message: "每隔设定秒数开启新的录像段直到停止，这会增加文件数量。\n由于视频流的复杂性，不能保证 100% 精确，并对点播视频无效。",
                                      preferredStyle: .alert)
        alert.addTextField { [weak self] field in
            field.keyboardType = .numberPad
            field.placeholder = "输入秒数（0 表示不限制）"
            field.text = "\(self?.maxRecordSeconds ?? 0)"
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            if self?.controlsVisible == true { self?.scheduleControlsHide() }
        })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let raw = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Int(raw), value >= 0 else {
                self.showToast("请输入有效的秒数（0 表示不限制）", seconds: 3)
                if self.controlsVisible { self.scheduleControlsHide() }
                return
            }
            self.maxRecordSeconds = value
            self.rebuildNativeMoreMenu()
            AppLog.shared.log("最大录像时间设为 \(value) 秒（0=不限制）")
            if value > 0 {
                self.showToast("录像每 \(value) 秒截断并重新开始", seconds: 3, symbol: "checkmark.circle.fill")
            } else {
                self.showToast("已关闭分段录像，持续录制到手动停止", seconds: 3, symbol: "checkmark.circle.fill")
            }
            if self.controlsVisible { self.scheduleControlsHide() }
        })
        present(alert, animated: true)
    }

    private func chooseDebugFromMenu() {
        hideMoreMenu()
        showDebug = true
        debugPanel.isHidden = false
        refreshDebugPanel()
        if controlsVisible { scheduleControlsHide() }
    }

    private func makeMenuRow(width: CGFloat, y: CGFloat, icon: String, title: String,
                             checked: Bool? = nil, chevron: String? = nil,
                             handler: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        let rowHeight = Self.moreMenuRowHeight
        button.frame = CGRect(x: 0, y: y, width: width, height: rowHeight)
        button.backgroundColor = .clear
        button.accessibilityLabel = title
        button.addAction(UIAction { _ in handler() }, for: .touchUpInside)

        var iconX: CGFloat = 18
        var titleX: CGFloat = 56
        if let checked {
            let check = UIImageView(image: checked ? UIImage(systemName: "checkmark",
                                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)) : nil)
            check.tintColor = .white
            check.contentMode = .center
            check.frame = CGRect(x: 10, y: (rowHeight - 28) / 2, width: 24, height: 28)
            button.addSubview(check)
            iconX = 42
            titleX = 80
        }

        let iconView = UIImageView(image: UIImage(systemName: icon,
                                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .medium)))
        iconView.tintColor = UIColor.white.withAlphaComponent(0.96)
        iconView.contentMode = .scaleAspectFit
        iconView.frame = CGRect(x: iconX, y: (rowHeight - 24) / 2, width: 24, height: 24)
        button.addSubview(iconView)

        let trailing: CGFloat = chevron == nil ? 14 : 42
        let label = UILabel(frame: CGRect(x: titleX, y: 0, width: width - titleX - trailing, height: rowHeight))
        label.text = title
        label.font = .systemFont(ofSize: 17, weight: .regular)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        button.addSubview(label)

        if let chevron {
            let arrow = UIImageView(image: UIImage(systemName: chevron,
                                                   withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)))
            arrow.tintColor = UIColor.white.withAlphaComponent(0.88)
            arrow.contentMode = .center
            arrow.frame = CGRect(x: width - 34, y: (rowHeight - 18) / 2, width: 18, height: 18)
            button.addSubview(arrow)
        }
        return button
    }

    private func rebuildMoreMenu() {
        menuContentView.subviews.forEach { $0.removeFromSuperview() }
        let width = Self.moreMenuWidth
        let rowHeight = Self.moreMenuRowHeight
        var y: CGFloat = 8
        func appendRow(_ icon: String, _ title: String, chevron: String? = nil,
                       handler: @escaping () -> Void) {
            let row = makeMenuRow(width: width, y: y, icon: icon, title: title,
                                  checked: nil, chevron: chevron, handler: handler)
            menuContentView.addSubview(row)
            y += rowHeight
        }
        appendRow("gauge.with.dots.needle.67percent", "播放倍速 (\(rateText))", chevron: "chevron.right") { [weak self] in
            self?.switchMoreMenuPage(.speed)
        }
        appendRow("rectangle.inset.filled", "画面填充（\(fillName)）", chevron: "chevron.right") { [weak self] in
            self?.switchMoreMenuPage(.fill)
        }
        let maxTitle = maxRecordSeconds > 0 ? "最大录像时间 (\(maxRecordSeconds)s)" : "最大录像时间"
        appendRow("clock.arrow.circlepath", maxTitle) { [weak self] in
            self?.openMaximumRecordDialog()
        }
        appendRow("waveform.path.ecg", "调试信息") { [weak self] in
            self?.chooseDebugFromMenu()
        }
        y += 8
        menuContentHeight = y
        menuContentView.frame = CGRect(x: 0, y: 0, width: width, height: menuContentHeight)
        menuScroll.contentSize = menuContentView.bounds.size
    }

    private func rebuildChildMenu() {
        guard moreMenuPage != .root else { return }
        menuChildContentView.subviews.forEach { $0.removeFromSuperview() }
        let width = Self.moreMenuWidth
        let rowHeight = Self.moreMenuRowHeight
        var y: CGFloat = 8
        func appendRow(_ icon: String, _ title: String, checked: Bool,
                       chevron: String? = nil, handler: @escaping () -> Void) {
            let row = makeMenuRow(width: width, y: y, icon: icon, title: title,
                                  checked: checked, chevron: chevron, handler: handler)
            menuChildContentView.addSubview(row)
            y += rowHeight
        }
        func appendSeparator() {
            y += 4
            let line = UIView(frame: CGRect(x: 16, y: y, width: width - 32, height: 1))
            line.backgroundColor = UIColor.white.withAlphaComponent(0.16)
            menuChildContentView.addSubview(line)
            y += 5
        }
        switch moreMenuPage {
        case .fill:
            appendRow("rectangle.inset.filled", "画面填充（\(fillName)）", checked: false,
                      chevron: "chevron.down") { [weak self] in self?.switchMoreMenuPage(.root) }
            appendSeparator()
            let options: [(String, String)] = [
                ("rectangle.inset.filled", "适应"),
                ("rectangle.fill", "填充"),
                ("arrow.up.left.and.arrow.down.right", "拉伸"),
            ]
            for (idx, option) in options.enumerated() {
                appendRow(option.0, option.1, checked: fillMode == idx) { [weak self] in self?.chooseFill(idx) }
            }
        case .speed:
            appendRow("gauge.with.dots.needle.67percent", "播放倍速 (\(rateText))", checked: false,
                      chevron: "chevron.down") { [weak self] in self?.switchMoreMenuPage(.root) }
            appendSeparator()
            for rate in [Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0] {
                let title = String(format: "%g", Double(rate)) + "x"
                appendRow("gauge.with.dots.needle.67percent", title,
                          checked: abs(playbackRate - rate) < 0.001) { [weak self] in self?.chooseRate(rate) }
            }
        case .root:
            break
        }
        y += 8
        menuChildContentHeight = y
        menuChildContentView.frame = CGRect(x: 0, y: 0, width: width, height: menuChildContentHeight)
        menuChildScroll.contentSize = menuChildContentView.bounds.size
    }

    private func layoutMoreMenuIfNeeded() {
        guard showMoreMenu else { return }
        let width = Self.moreMenuWidth
        // 一级菜单顶部与时间胶囊/顶栏齐平并覆盖胶囊。
        let rootTop = view.safeAreaInsets.top + 4
        let available = max(160, view.bounds.height - rootTop - view.safeAreaInsets.bottom - 12)
        let height = min(menuContentHeight, available)
        let x = view.bounds.width - 16 - width
        menuPanel.frame = CGRect(x: x, y: rootTop, width: width, height: height)
        menuGlass.frame = menuPanel.bounds
        menuScroll.frame = menuPanel.bounds
        menuParentDim.frame = menuPanel.frame

        guard moreMenuPage != .root, !menuChildPanel.isHidden else { return }
        // 与 iPlayer/系统嵌套菜单一致：子菜单从被点中的一级行位置叠出，父菜单留在后面并被压暗。
        let selectedRow = moreMenuPage == .fill ? 1.0 : 0.0
        let childTop = rootTop + CGFloat(selectedRow) * Self.moreMenuRowHeight
        let childAvailable = max(120, view.bounds.height - childTop - view.safeAreaInsets.bottom - 12)
        let childHeight = min(menuChildContentHeight, childAvailable)
        menuChildPanel.frame = CGRect(x: x, y: childTop, width: width, height: childHeight)
        menuChildGlass.frame = menuChildPanel.bounds
        menuChildScroll.frame = menuChildPanel.bounds
    }

    private func refreshDebugPanel() {
        let m = metrics
        let width = Int(player.pictureSize.width)
        let height = Int(player.pictureSize.height)
        let viewport = width > 0 && height > 0 ? "\(width)x\(height)" : "未知"
        var rows: [(String, String)] = []
        rows.append(("条目 ID", current.id.uuidString.lowercased()))
        rows.append(("视口 / 丢帧", "\(viewport) / \(m.droppedFrames) 丢帧"))
        rows.append(("当前 / 来源", "\(liveTimeText) / \(m.route)"))
        rows.append(("连接速度", String(format: "%.0f KB/s", speed)))
        rows.append(("首帧 / 重连", "\(m.firstFrameMs) ms / \(m.retries) 次"))
        rows.append(("帧率 / 码率", String(format: "%.1f fps / %.0f KB/s", fps, m.kbps)))
        rows.append(("解码 / 音频错误", "\(m.decodeErrors) / \(m.audioDecodeFails)"))
        if player.isKSBackend {
            rows.append(("原始 / 相对时钟", String(format: "%.3f s / %.3f s", player.rawMediaClockTime, player.playbackTime)))
        }
        if let memory = debugMemoryMB() {
            rows.append(("内存占用", "\(memory.used) MB 已用 · \(memory.available) MB 可用"))
        }
        if let detail { rows.append(("状态说明", detail)) }
        rows.append(("日期", Self.debugDateFormatter.string(from: Date())))
        debugLabel.attributedText = debugAttributedText(rows)
        if showDebug {
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    private func debugAttributedText(_ rows: [(String, String)]) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: 92, options: [:])]
        paragraph.defaultTabInterval = 92
        paragraph.lineSpacing = 4
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: UIColor.white.withAlphaComponent(0.88),
            .paragraphStyle: paragraph,
        ]
        let output = NSMutableAttributedString()
        for (index, row) in rows.enumerated() {
            let line = row.0 + "\t" + row.1 + (index == rows.count - 1 ? "" : "\n")
            output.append(NSAttributedString(string: line, attributes: attributes))
        }
        return output
    }

    private func debugMemoryMB() -> (used: Int, available: Int)? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let total = Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
        let used = Int(info.resident_size / 1024 / 1024)
        return (used, max(0, total - used))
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
        let playlistCount = store.items(in: libraryScope).count
        AppLog.shared.log("打开播放列表：scope=\(libraryScope == .hidden ? "hidden" : "normal")，候选 \(playlistCount) 条")
        hideControlsTask?.cancel()
        hideControlsTask = nil
        showPlaylist = true
        let coordinator = LivePlaylistSheetCoordinator(store: store, currentID: current.id,
                                                       scope: libraryScope) { [weak self] picked in
            guard let self else { return }
            self.playlistCoordinator = nil
            self.showPlaylist = false
            if let picked {
                let isCurrent = picked.id == self.current.id || picked.url == self.current.url
                if !isCurrent {
                    self.switchSource(to: picked)
                } else if self.controlsVisible {
                    // 当前正在播放的卡片：只收起列表，绝不重新 start/switch 同一链接。
                    self.scheduleControlsHide()
                }
            } else if self.controlsVisible {
                self.scheduleControlsHide()
            }
        }
        playlistCoordinator = coordinator
        present(coordinator.makeController(), animated: true)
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
            waitingForFirstFrame = true
            preparePoster(for: item)
            player.switchTo(item.url)
            recording = false
            recordStartedAt = nil
            updateRecordButton()
            view.setNeedsLayout()
            onItemChanged?(item)
            showToast("已切换到 \(item.displayName)")
            // 播放列表关闭后控件通常仍可见；切源完成即重新开始 5s 自动隐藏计时，不再要求用户再点一下屏幕。
            if controlsVisible { scheduleControlsHide() }
            return
        }
        switchToExternalAV(item)
    }
}
