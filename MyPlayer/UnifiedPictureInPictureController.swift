import AVFoundation
import AVKit
import Foundation

/// 直播非 KS 后端与录屏回放共用的系统 PiP 生命周期管理器（统一方案第一层）。
///
/// 只管理 `AVPictureInPictureController`：内容源、自动启动旗标、启动重试／超时、
/// 回调与页面外保活持有。呈现方式、转场和播放内核仍归各自页面与播放器所有。
///
/// 启动重试沿用项目已有工程值：5s 窗口、每 0.05s 仅在 `isPictureInPicturePossible`
/// 且系统尚未受理（`willStart` 未到）时请求一次。它们是工程选择，不是 Apple 规定。
final class UnifiedPictureInPictureController {

    enum Page: String {
        case recordingPlayback = "录屏回放"
        case liveKSME = "直播KSME"
        case liveNonKS = "直播非KS"
    }

    enum StartMode: String {
        case manual = "手动"
        case exitAutomatic = "退出自动"
        case backgroundAutomatic = "后台自动"
    }

    enum Source {
        case playerLayer(AVPlayerLayer)
        case sampleBufferDisplayLayer(AVSampleBufferDisplayLayer)
    }

    /// 仅 sampleBufferDisplayLayer 内容源使用；录屏回放的 AVPlayerLayer 不消费。
    struct SampleBufferPlayback {
        /// 用户在系统小窗点播放／暂停时同步回播放器。
        let setPlaying: (Bool) -> Void
        /// 系统查询当前是否暂停。
        let isPaused: () -> Bool
        /// 可选：保留 KSME 原生代理的时间范围语义；旧非 KS 不传则沿用原无限区间。
        var timeRange: (() -> CMTimeRange)?
        /// 可选：与 KSME 原生代理一致，不因背景播放禁止音频。
        var shouldProhibitBackgroundAudioPlayback: (() -> Bool)?

        init(setPlaying: @escaping (Bool) -> Void,
             isPaused: @escaping () -> Bool,
             timeRange: (() -> CMTimeRange)? = nil,
             shouldProhibitBackgroundAudioPlayback: (() -> Bool)? = nil) {
            self.setPlaying = setPlaying
            self.isPaused = isPaused
            self.timeRange = timeRange
            self.shouldProhibitBackgroundAudioPlayback = shouldProhibitBackgroundAudioPlayback
        }
    }

    // MARK: 调用方观察点（均在主线程回调）

    var onWillStart: ((StartMode) -> Void)?
    var onDidStart: ((StartMode) -> Void)?
    var onFailed: ((_ message: String, _ mode: StartMode) -> Void)?
    var onDidStop: (() -> Void)?
    var onStartTimedOut: ((StartMode) -> Void)?

    /// 恢复界面：调用方在此重新呈现页面。系统 completion 由管理器在回调后
    /// 立即且仅一次传 `true`（与改造前录屏回放行为一致），避免恢复灰底转圈。
    var onRestore: (() -> Void)?

    /// 第二层：KSME 页面恢复。管理器暂存系统 completion，等页面重新呈现后由调用方
    /// 通过 `completeRestore(_:)` 交回；设置后优先于 `onRestore`。
    var onRestoreNeedsCompletion: ((StartMode) -> Void)?

    // MARK: 状态

    private(set) var controller: AVPictureInPictureController?
    private var delegate: Delegate?
    private var source: Source?
    private let page: Page
    private let logger: (String) -> Void
    private let sampleBufferPlayback: SampleBufferPlayback?
    /// KSME 直接复用原 KSMEPlayer 作为系统 playbackDelegate（与已验证可自动 PiP 的原生路径一致）；
    /// 旧非 KS 仍用本管理器的 Delegate 转发闭包。
    private let externalPlaybackDelegate: AVPictureInPictureSampleBufferPlaybackDelegate?

    private var pendingStartMode: StartMode?
    private var activeMode: StartMode?
    private var startAccepted = false
    private var automaticStartEnabled = false
    private let retriesAfterFailure: Bool
    private let cancelsUnexpectedAutomaticStart: Bool
    private var lastStartError: String?
    private var startDeadline: Date?

    /// 每次请求／取消／超时递增；队列里过期的重试任务据此自行作废。
    private var startToken = 0
    private var startTask: DispatchWorkItem?
    private var pendingRestoreCompletion: ((Bool) -> Void)?

    /// 退出型 PiP 期间由管理器而不是页面强持有；didStop 后由调用方释放。
    private var pageExitOwner: AnyObject?
    private var pageExitResources: [AnyObject] = []

    private static let startWindow: TimeInterval = 5
    private static let startRetryInterval: TimeInterval = 0.05

    init(page: Page,
         log: @escaping (String) -> Void,
         sampleBufferPlayback: SampleBufferPlayback? = nil,
         externalPlaybackDelegate: AVPictureInPictureSampleBufferPlaybackDelegate? = nil,
         retriesAfterFailure: Bool = false,
         cancelsUnexpectedAutomaticStart: Bool = false) {
        self.page = page
        self.logger = log
        self.sampleBufferPlayback = sampleBufferPlayback
        self.externalPlaybackDelegate = externalPlaybackDelegate
        self.retriesAfterFailure = retriesAfterFailure
        self.cancelsUnexpectedAutomaticStart = cancelsUnexpectedAutomaticStart
    }

    // MARK: 只读状态

    var hasController: Bool { controller != nil }
    var isActive: Bool { controller?.isPictureInPictureActive == true }
    var isPossible: Bool { controller?.isPictureInPicturePossible == true }
    /// didStart 已置位且 didStop 尚未清空时非空；页面交接以管理器事件状态为准。
    var activeStartMode: StartMode? { activeMode }

    // MARK: 创建 / 重绑 / 自动启动

    /// 创建或复用控制器。直播显示层切换时，同一个 controller 重新绑定当前
    /// `AVSampleBufferDisplayLayer`，不重建 controller，也不改变喂帧路径。
    @discardableResult
    func prepare(source newSource: Source,
                 requiresLinearPlayback: Bool,
                 canStartAutomatically: Bool) -> Bool {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            log(nil, "不可用：系统不支持画中画")
            return false
        }

        automaticStartEnabled = canStartAutomatically

        if let controller {
            if let existing = source, sameSource(existing, newSource) {
                controller.requiresLinearPlayback = requiresLinearPlayback
                controller.canStartPictureInPictureAutomaticallyFromInline = canStartAutomatically
                return true
            }
            guard case .sampleBufferDisplayLayer(let layer) = newSource,
                  let delegate else {
                log(nil, "控制器复用失败：仅 sampleBuffer 内容源支持切换显示层")
                return false
            }
            let content = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: layer,
                playbackDelegate: externalPlaybackDelegate ?? delegate)
            controller.contentSource = content
            controller.requiresLinearPlayback = requiresLinearPlayback
            controller.canStartPictureInPictureAutomaticallyFromInline = canStartAutomatically
            source = newSource
            log(nil, "显示层重新绑定完成")
            return true
        }

        let newDelegate = Delegate()
        newDelegate.manager = self
        newDelegate.sampleBufferPlayback = sampleBufferPlayback

        let created: AVPictureInPictureController?
        switch newSource {
        case .playerLayer(let layer):
            created = AVPictureInPictureController(playerLayer: layer)
        case .sampleBufferDisplayLayer(let layer):
            let content = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: layer,
                playbackDelegate: externalPlaybackDelegate ?? newDelegate)
            created = AVPictureInPictureController(contentSource: content)
        }
        guard let created else {
            log(nil, "控制器创建失败")
            return false
        }

        created.delegate = newDelegate
        created.requiresLinearPlayback = requiresLinearPlayback
        created.canStartPictureInPictureAutomaticallyFromInline = canStartAutomatically
        controller = created
        delegate = newDelegate
        source = newSource
        log(nil, "控制器已创建 linear=\(requiresLinearPlayback) automatic=\(canStartAutomatically)")
        return true
    }

    /// 关闭自动启动时不创建控制器；已有控制器只更新旗标。
    @discardableResult
    func setCanStartAutomatically(_ enabled: Bool) -> Bool? {
        automaticStartEnabled = enabled
        controller?.canStartPictureInPictureAutomaticallyFromInline = enabled
        log(nil, "后台自动 PiP=\(enabled ? "true" : "false") controller=\(controller == nil ? "nil" : (enabled ? "true" : "false"))")
        return controller?.canStartPictureInPictureAutomaticallyFromInline
    }

    // MARK: 启动 / 停止 / 取消

    /// 发起一次由按钮、退出自动或上层触发的启动；系统真正受理以 willStart 为准。
    @discardableResult
    func start(mode: StartMode) -> Bool {
        guard let controller else {
            log(mode, "请求失败：控制器不存在")
            return false
        }
        guard !controller.isPictureInPictureActive else {
            log(mode, "已在 PiP 中，忽略启动")
            return true
        }

        cancelStartRequest()
        pendingStartMode = mode
        let token = startToken
        let deadline = Date().addingTimeInterval(Self.startWindow)
        startDeadline = deadline
        lastStartError = nil
        log(mode, "请求 possible=\(controller.isPictureInPicturePossible)")
        attemptStart(token: token, deadline: deadline)
        return true
    }

    func cancelStartRequest() {
        startToken &+= 1
        startTask?.cancel()
        startTask = nil
        startAccepted = false
        pendingStartMode = nil
        startDeadline = nil
        lastStartError = nil
    }

    func stop() {
        cancelStartRequest()
        guard let controller, controller.isPictureInPictureActive else { return }
        log(activeMode ?? currentImplicitMode(), "请求停止")
        controller.stopPictureInPicture()
    }

    /// 页面内播放／暂停后让系统小窗重新查询外部播放代理的播放状态。
    func invalidatePlaybackState() {
        controller?.invalidatePlaybackState()
    }

    /// 与 `onRestoreNeedsCompletion` 配套：由页面在重新呈现完成后调用，仅第一次生效。
    func completeRestore(_ resumed: Bool) {
        guard let completion = pendingRestoreCompletion else { return }
        pendingRestoreCompletion = nil
        completion(resumed)
    }

    // MARK: 页面外保活

    /// 页面即将 dismiss 时把播放器／显示层交给管理器强持有。
    func retainPageExit(owner: AnyObject, additionalResources: [AnyObject] = []) {
        pageExitOwner = owner
        pageExitResources = additionalResources
        log(activeMode ?? currentImplicitMode(), "页面外保活：由统一管理器强持有")
    }

    func retainsPageExit(owner: AnyObject) -> Bool {
        pageExitOwner === owner
    }

    func releasePageExitResources() {
        pageExitOwner = nil
        pageExitResources.removeAll()
    }

    // MARK: 启动重试

    private func attemptStart(token: Int, deadline: Date) {
        guard token == startToken,
              let controller,
              let mode = pendingStartMode else { return }
        guard !startAccepted, !controller.isPictureInPictureActive else { return }

        guard Date() < deadline else {
            pendingStartMode = nil
            startAccepted = false
            startTask = nil
            startToken &+= 1
            let reason = lastStartError.map { " lastError=\($0)" } ?? ""
            startDeadline = nil
            lastStartError = nil
            log(mode, "启动超时 window=\(Int(Self.startWindow))s\(reason)")
            onStartTimedOut?(mode)
            return
        }

        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
        }
        guard token == startToken, !startAccepted, pendingStartMode != nil else { return }

        let task = DispatchWorkItem { [weak self] in
            self?.attemptStart(token: token, deadline: deadline)
        }
        startTask?.cancel()
        startTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startRetryInterval, execute: task)
    }

    // MARK: Delegate 事件（由 Delegate 切回主线程）

    fileprivate func handleWillStart() {
        if cancelsUnexpectedAutomaticStart, !automaticStartEnabled,
           pendingStartMode == nil, activeMode == nil {
            // 与旧 KSPlayerLayer.willStart 一致：App 关闭后台自动且不是用户入口发起的系统自动 PiP，
            // 在窗口出现前取消；不能误标为 manual 并继续页面恢复。
            startAccepted = false
            log(nil, "取消未授权的系统自动 PiP：后台自动关闭且无手动请求")
            controller?.stopPictureInPicture()
            return
        }
        startAccepted = true
        startTask?.cancel()
        startTask = nil
        let mode = incomingStartMode()
        log(mode, "已受理")
        onWillStart?(mode)
    }

    fileprivate func handleDidStart() {
        if cancelsUnexpectedAutomaticStart, !automaticStartEnabled,
           pendingStartMode == nil, activeMode == nil {
            log(nil, "系统自动 PiP 已开始但后台自动关闭，立即请求停止")
            controller?.stopPictureInPicture()
            return
        }
        let mode = incomingStartMode()
        startAccepted = true
        activeMode = mode
        pendingStartMode = nil
        startDeadline = nil
        lastStartError = nil
        startTask?.cancel()
        startTask = nil
        log(mode, "已开始")
        onDidStart?(mode)
    }

    fileprivate func handleFailed(_ message: String) {
        if cancelsUnexpectedAutomaticStart, !automaticStartEnabled,
           pendingStartMode == nil, activeMode == nil {
            log(nil, "忽略系统自动 PiP 的失败回执：App 未开启且无手动请求")
            return
        }
        let mode = pendingStartMode ?? currentImplicitMode()
        if retriesAfterFailure, pendingStartMode != nil,
           let startDeadline, Date() < startDeadline {
            // 与 KSPlayer 原 KSPicture.noteStartAttemptFailed 一致：系统可先拒绝一次，
            // 在同一个 5s 工程窗口内继续等待 possible 后重试；willStart 才算受理。
            startAccepted = false
            lastStartError = message
            log(mode, "启动失败 error=\(message) 继续重试")
            if startTask == nil {
                let token = startToken
                let task = DispatchWorkItem { [weak self] in
                    self?.attemptStart(token: token, deadline: startDeadline)
                }
                startTask = task
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.startRetryInterval, execute: task)
            }
            return
        }
        startAccepted = false
        pendingStartMode = nil
        startDeadline = nil
        lastStartError = nil
        startTask?.cancel()
        startTask = nil
        log(mode, "启动失败 error=\(message)")
        onFailed?(message, mode)
    }

    fileprivate func handleDidStop() {
        let mode = activeMode ?? currentImplicitMode()
        if let pending = pendingRestoreCompletion {
            // 系统已结束 PiP 却还没等到页面恢复：清掉悬挂回调，防止管理器永久保留系统 completion。
            pendingRestoreCompletion = nil
            pending(false)
        }
        startAccepted = false
        pendingStartMode = nil
        startTask?.cancel()
        startTask = nil
        activeMode = nil
        log(mode, "已结束")
        onDidStop?()
    }

    fileprivate func handleRestore(_ completion: @escaping (Bool) -> Void) {
        let mode = activeMode ?? currentImplicitMode()
        log(mode, "恢复界面请求")
        if let onRestoreNeedsCompletion {
            guard pendingRestoreCompletion == nil else {
                completion(false)
                return
            }
            pendingRestoreCompletion = completion
            onRestoreNeedsCompletion(mode)
            return
        }
        onRestore?()
        completion(true)
    }

    fileprivate func handleSampleBufferSetPlaying(_ playing: Bool) {
        sampleBufferPlayback?.setPlaying(playing)
    }

    fileprivate func handleSampleBufferIsPaused() -> Bool {
        sampleBufferPlayback?.isPaused() ?? false
    }

    // MARK: 工具

    private func incomingStartMode() -> StartMode {
        if let pendingStartMode { return pendingStartMode }
        if let activeMode { return activeMode }
        return automaticStartEnabled ? .backgroundAutomatic : .manual
    }

    private func currentImplicitMode() -> StartMode {
        if let pendingStartMode { return pendingStartMode }
        if let activeMode { return activeMode }
        return automaticStartEnabled ? .backgroundAutomatic : .manual
    }

    private func sameSource(_ lhs: Source, _ rhs: Source) -> Bool {
        switch (lhs, rhs) {
        case (.playerLayer(let a), .playerLayer(let b)):
            return a === b
        case (.sampleBufferDisplayLayer(let a), .sampleBufferDisplayLayer(let b)):
            return a === b
        default:
            return false
        }
    }

    private func log(_ mode: StartMode?, _ event: String) {
        let modePart = mode.map { "[\($0.rawValue)]" } ?? ""
        logger("[统一PiP][\(page.rawValue)]\(modePart) \(event)")
    }

    /// AVKit 回调与播放器状态都在主线程处理；个别非主线程回调统一切回主队列。
    fileprivate static func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread {
            body()
        } else {
            DispatchQueue.main.async(execute: body)
        }
    }

    // MARK: 系统代理

    private final class Delegate: NSObject,
                                  AVPictureInPictureControllerDelegate,
                                  AVPictureInPictureSampleBufferPlaybackDelegate {
        weak var manager: UnifiedPictureInPictureController?
        var sampleBufferPlayback: SampleBufferPlayback?

        // MARK: AVPictureInPictureControllerDelegate

        func pictureInPictureControllerWillStartPictureInPicture(
            _ pictureInPictureController: AVPictureInPictureController
        ) {
            guard let target = manager else { return }
            UnifiedPictureInPictureController.onMain { [weak target] in
                target?.handleWillStart()
            }
        }

        func pictureInPictureControllerDidStartPictureInPicture(
            _ pictureInPictureController: AVPictureInPictureController
        ) {
            guard let target = manager else { return }
            UnifiedPictureInPictureController.onMain { [weak target] in
                target?.handleDidStart()
            }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            failedToStartPictureInPictureWithError error: Error
        ) {
            guard let target = manager else { return }
            let message = error.localizedDescription
            UnifiedPictureInPictureController.onMain { [weak target] in
                target?.handleFailed(message)
            }
        }

        func pictureInPictureControllerDidStopPictureInPicture(
            _ pictureInPictureController: AVPictureInPictureController
        ) {
            guard let target = manager else { return }
            UnifiedPictureInPictureController.onMain { [weak target] in
                target?.handleDidStop()
            }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
        ) {
            guard let target = manager else {
                completionHandler(true)
                return
            }
            UnifiedPictureInPictureController.onMain { [weak target] in
                guard let target else {
                    completionHandler(true)
                    return
                }
                target.handleRestore(completionHandler)
            }
        }

        // MARK: AVPictureInPictureSampleBufferPlaybackDelegate
        // 与改造前直播非 KS 代理保持一致：线性直播、无跳过、无额外时间轴。

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            setPlaying playing: Bool
        ) {
            guard let target = manager else { return }
            UnifiedPictureInPictureController.onMain { [weak target] in
                target?.handleSampleBufferSetPlaying(playing)
                target?.controller?.invalidatePlaybackState()
            }
        }

        func pictureInPictureControllerTimeRangeForPlayback(
            _ pictureInPictureController: AVPictureInPictureController
        ) -> CMTimeRange {
            sampleBufferPlayback?.timeRange?()
                ?? CMTimeRange(start: .zero, duration: .positiveInfinity)
        }

        func pictureInPictureControllerIsPlaybackPaused(
            _ pictureInPictureController: AVPictureInPictureController
        ) -> Bool {
            guard let target = manager else { return false }
            return Thread.isMainThread
                ? target.handleSampleBufferIsPaused()
                : (sampleBufferPlayback?.isPaused() ?? false)
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            didTransitionToRenderSize newRenderSize: CMVideoDimensions
        ) {}

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            skipByInterval skipInterval: CMTime,
            completion completionHandler: @escaping () -> Void
        ) {
            // 直播为线性内容，管理器不提供跳转；与旧非 KS 代理一致立即完成。
            completionHandler()
        }

        func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
            _ pictureInPictureController: AVPictureInPictureController
        ) -> Bool {
            sampleBufferPlayback?.shouldProhibitBackgroundAudioPlayback?() ?? false
        }
    }
}
