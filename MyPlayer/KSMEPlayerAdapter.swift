import AVFoundation
import AVKit
import Combine
import Foundation
import UIKit

/// @MainActor 协议代理：让 KSPlayerLayerDelegate 的 witness 与主演员隔离一致。
@MainActor
private final class KSAdapterLayerDelegate: NSObject, KSPlayerLayerDelegate {
    weak var adapter: KSMEPlayerAdapter?

    func player(layer: KSPlayerLayer, state: KSPlayerState) {
        adapter?.handle(state: state)
    }

    func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval) {
        adapter?.reportProgress(layer: layer, currentTime: currentTime, totalTime: totalTime)
    }

    func player(layer: KSPlayerLayer, finish error: Error?) {
        guard let error else { return }
        adapter?.handleFinish(error: error)
    }

    func player(layer: KSPlayerLayer, bufferedCount: Int, consumeTime: TimeInterval) {
        adapter?.handleBuffer(count: bufferedCount, consume: consumeTime)
    }
}

/// LivePlayer 的 KSMEPlayer 播放后端。
/// 对外入口保持非隔离；所有 KSPlayer 主线程 API 统一走 @MainActor。
final class KSMEPlayerAdapter: NSObject {
    var onState: ((LivePlayer.State, String?) -> Void)?
    var onStats: ((Double, Int) -> Void)?
    var onSpeed: ((Double) -> Void)?
    var onPlaybackTime: ((TimeInterval) -> Void)?
    /// 只读时钟诊断：raw = 主时钟原始媒体时间，origin = FFmpeg start_time，relative = currentPlaybackTime。
    var onClockDiagnostics: ((TimeInterval, TimeInterval, TimeInterval) -> Void)?
    var onMetrics: ((PlaybackMetrics) -> Void)?
    var onPlaying: ((Bool) -> Void)?
    var onThumbnail: ((UIImage) -> Void)?
    var onFirstFrame: (() -> Void)?
    var onRecordingFinish: ((URL?, Double, String?) -> Void)?
    var onPictureInPictureStarted: (() -> Void)?
    var onPictureInPictureStopped: (() -> Void)?
    var onPictureInPictureFailed: ((String) -> Void)?
    var onPictureInPictureRestore: ((URL?) -> Void)?

    private(set) var paused = false
    private(set) var isRecordingNow = false
    /// 主录制段已请求 stop，但 AVAssetWriter.finishWriting 尚未回调。
    private var activeFinishPending = false
    /// 供 LivePlayer 在切后台时保护正在落盘的文件；只跟踪当前主录制段。
    var hasFinishingActiveRecording: Bool { activeFinishPending }
    private(set) var bytesReceived: Int = 0
    /// 当前是否有原生 PiP 窗口（包括尚未把 layer.isPipActive 置 true 的系统接管状态）。
    var isPictureInPictureActive: Bool {
        if layer?.isPipActive == true { return true }
        return (layer?.player as? KSMEPlayer)?.existingPipController?.isPictureInPictureActive == true
    }

    private var layer: KSPlayerLayer?
    private var layerDelegate: KSAdapterLayerDelegate?
    private var hostedView: UIView?
    private var host: SBDisplayView?
    private var startedAt: Date?
    private var connectedAt: Date?
    private var firstFrameAt: Date?
    private var lastStatsAt = Date()
    private var lastBytes: Int64 = 0
    private var lastRoute = "-"
    private var currentStreamURL: URL?
    private var recordURL: URL?
    private var recordStartedAt: Date?
    /// 当前正在写入的分段录制器；分段切换时替换，旧实例留在 finishingRecorders 直到落盘回调。
    private var recorder: NativeRecorder?
    private var finishingRecorders: [NativeRecorder] = []
    private var activeRecorderID: ObjectIdentifier?
    private var recordingBaseURL: URL?
    private var nextSegmentNumber = 2
    private var segmentStartedAt: Date?
    private var segmentTimer: DispatchSourceTimer?
    private let segmentTimerQueue = DispatchQueue(label: "myplayer.ks.recording.segment")
    private var renderTap: KSRecordingRenderSourceProxy?
    private var lastThumbnailAt = Date.distantPast
    private var pipCancellable: AnyCancellable?
    private var pipWasActive = false
    /// true：播放页由真实 UIKit 导航/模态承载，使用 KSPlayer 原生 isPipPopViewController=true 的 pop/dismiss/present。
    var usesNavigationPiP = false
    /// 直播播放倍速；新建 KSMEPlayer 或切换播放源后由 startOnMain 重新落值。
    var playbackRate: Float = 1
    private var backgroundAutoPiPEnabled = false
    private var lastClockDiagLogAt = Date.distantPast
    private var hasSignalledFirstVideoFrame = false

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func start(url: URL, host: SBDisplayView, route: String) {
        Task { @MainActor [weak self] in self?.startOnMain(url: url, host: host, route: route) }
    }

    @MainActor
    private func startOnMain(url: URL, host: SBDisplayView, route: String) {
        stopOnMain()
        lastRoute = route
        currentStreamURL = url
        startedAt = Date()
        connectedAt = nil
        firstFrameAt = nil
        lastStatsAt = Date()
        lastBytes = 0
        lastThumbnailAt = .distantPast
        lastClockDiagLogAt = .distantPast
        hasSignalledFirstVideoFrame = false
        bytesReceived = 0
        paused = false

        KSOptions.firstPlayerType = KSMEPlayer.self
        KSOptions.secondPlayerType = nil
        // 纯 UIKit 播放页采用 KSPlayer 官方 iOS/SwiftUI Demo 使用的 isPipPopViewController=true 路径：
        // 启动 PiP 时由 KSPictureInPictureController 原生 pop/dismiss，恢复时由它 push/present；
        // 旧 SwiftUI 矩阵领养页保持 false，不把 SwiftUI 页面伪装成 UIKit 导航页。
        KSOptions.isPipPopViewController = usesNavigationPiP

        let options = KSOptions()
        options.display = .plane
        options.hardwareDecode = true
        options.registerRemoteControll = false
        // 参考 KSPlayer KSOptions.swift L24/L190-195：isSecondOpen 是它内置的直播秒开开关，
        // playable() 首包即可播；用官方开关，不自己改 preferredForwardBufferDuration。
        options.isSecondOpen = true
        let d = UserDefaults.standard
        let autoBg = d.object(forKey: "backgroundAutoPiP") == nil
            ? false : d.bool(forKey: "backgroundAutoPiP")
        backgroundAutoPiPEnabled = autoBg
        // 完整使用 KSPlayer 既有 PiP 开关（KSPlayerLayer.readyToPlay 会把它转给 player.pipController）。
        options.canStartPictureInPictureAutomaticallyFromInline = autoBg
        // 与 iPlayer 对齐：系统“自动开启画中画”只是全局能力，App 自己的后台自动画中画关闭时
        // 不自动 PiP，但直播应继续后台音频播放（项目 Info.plist 已有 UIBackgroundModes audio）。
        // KSPlayerLayer.enterBackground 默认 canBackgroundPlay=false 会 pause，这里打开其既有后台播放路径。
        KSOptions.canBackgroundPlay = true

        let delegate = KSAdapterLayerDelegate()
        delegate.adapter = self
        layerDelegate = delegate
        // 先不自动播放：等录制 tap、自研 PiP 控制器都安装好后再 play()，
        // 保证 canStartPictureInPictureAutomaticallyFromInline 在播放开始前已设置（Apple PiP 文档）。
        let playerLayer = KSPlayerLayer(url: url, isAutoPlay: false, options: options, delegate: delegate)
        layer = playerLayer
        NotificationCenter.default.removeObserver(self, name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillResignActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(audioSessionInterrupted(_:)),
                                               name: AVAudioSession.interruptionNotification, object: nil)
        installRecordingTapOnMain(playerLayer)
        pipWasActive = playerLayer.isPipActive
        pipCancellable = playerLayer.$isPipActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] active in
                guard let self, active != self.pipWasActive else { return }
                self.pipWasActive = active
                if active {
                    AppLog.shared.log("KSMEPlayer 原生 PiP 启动")
                    if self.usesNavigationPiP {
                        // true 路径下 KSPictureInPictureController 自己强持有原播放页 VC；
                        // 不再用额外的静态引用延长播放器寿命，否则用户从 PiP 点关闭时页面不会释放。
                        LivePlayer.pipRetainedPlayer = nil
                    }
                    self.onPictureInPictureStarted?()
                } else {
                    AppLog.shared.log("KSMEPlayer 原生 PiP 结束")
                    self.onPictureInPictureStopped?()
                }
            }
        attachOnMain(playerView: playerLayer.player.view, to: host)
        // 显式按 App 设置初始化原生 PiP 控制器的“后台自动画中画”开关，避免任何默认值残留；
        // KSMEPlayer 创建/替换控制器时也会从 options 复制该值，防止显示层重建后失效。
        if let mePlayer = playerLayer.player as? KSMEPlayer {
            mePlayer.playbackRate = playbackRate
            if autoBg {
                let pip = mePlayer.pipController
                pip?.canStartPictureInPictureAutomaticallyFromInline = true
                pip?.delegate = playerLayer
                AppLog.shared.log("PiP 自动启动配置 backgroundAutoPiP=true controller=\(pip?.canStartPictureInPictureAutomaticallyFromInline == true ? "true" : "nil")")
            } else {
                // 关闭自动 PiP：不调用 pipController getter，不创建 AVKit 控制器（满窗视图会被 AVKit 强制自动入窗）。
                let existing = mePlayer.existingPipController
                existing?.canStartPictureInPictureAutomaticallyFromInline = false
                existing?.delegate = playerLayer
                AppLog.shared.log("PiP 自动启动配置 backgroundAutoPiP=false controller=\(existing == nil ? "nil" : "false")")
            }
        } else {
            AppLog.shared.log("PiP 自动启动配置失败：player 不是 KSMEPlayer")
        }
        playerLayer.play()
        onState?(.connecting, nil)
        onPlaying?(true)
        AppLog.shared.log("KSMEPlayer 内核开播 \(String(url.absoluteString.stableHash.prefix(16)))")
    }

    func stop() {
        // 矩阵关闭格可能立即丢弃外部引用；至少让清理在主线程真正执行一次，调用方无需用延时赌生命周期。
        Task { @MainActor in self.stopOnMain() }
    }

    @MainActor
    private func stopOnMain() {
        NotificationCenter.default.removeObserver(self, name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        pipCancellable?.cancel()
        pipCancellable = nil
        pipWasActive = false
        stopSegmentTimer()
        finishActiveRecordingOnMain(reason: "播放器停止")
        isRecordingNow = false
        recordURL = nil
        recordStartedAt = nil
        segmentStartedAt = nil
        renderTap = nil

        layer?.delegate = nil
        layer?.stop()
        layer = nil
        layerDelegate?.adapter = nil
        layerDelegate = nil
        hostedView?.removeFromSuperview()
        hostedView = nil
        host = nil
        paused = false
    }

    @objc private func audioSessionInterrupted(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw),
              type == .began else { return }
        Task { @MainActor [weak self] in
            self?.finishActiveRecordingOnMain(reason: "系统音频中断")
        }
    }

    @objc private func appWillResignActive() {
        guard let mePlayer = layer?.player as? KSMEPlayer else { return }
        if let layer {
            mePlayer.existingPipController?.delegate = layer
        }
        if !backgroundAutoPiPEnabled,
           let existing = mePlayer.existingPipController,
           !existing.isPictureInPictureActive {
            // 手动 PiP 已恢复且当前不在 PiP 中：退后台前释放空闲控制器，防止满窗规则再次自动拉起。
            // 不在此前恢复动画中途释放，保证 completionHandler / 下一次手动 PiP 使用同一有效会话。
            mePlayer.releasePictureInPictureControllerIfAutomaticDisabled()
            AppLog.shared.log("PiP 空闲控制器已在退后台前释放")
        }
        let effective = mePlayer.synchronizeAutomaticPictureInPicturePreference()
        AppLog.shared.log("PiP 后台检查 backgroundAutoPiP=\(backgroundAutoPiPEnabled) effective=\(effective.map { $0 ? "true" : "false" } ?? "nil")")
    }

    func bindDisplayView(_ view: SBDisplayView) {
        Task { @MainActor [weak self] in self?.bindOnMain(view) }
    }

    @MainActor
    private func bindOnMain(_ view: SBDisplayView) {
        guard host !== view else { return }
        attachOnMain(playerView: hostedView, to: view)
    }

    func togglePlay() { setPaused(!paused) }

    func setPlaybackRate(_ rate: Float) {
        let clamped = min(2.0, max(0.5, rate))
        playbackRate = clamped
        Task { @MainActor [weak self] in
            guard let self, let player = self.layer?.player as? KSMEPlayer else { return }
            player.playbackRate = clamped
        }
    }

    func setPaused(_ value: Bool) {
        Task { @MainActor [weak self] in self?.setPausedOnMain(value) }
    }

    @MainActor
    private func setPausedOnMain(_ value: Bool) {
        guard let layer, paused != value else { return }
        paused = value
        if paused {
            // 手动暂停等同停止当前采集：先解绑旁路并封存已有帧；恢复播放不自动续录，重新点录制会新建 writer。
            finishActiveRecordingOnMain(reason: "手动暂停播放")
            layer.pause()
            onPlaying?(false)
            AppLog.shared.log("KSMEPlayer 暂停")
        } else {
            layer.play()
            onPlaying?(true)
            AppLog.shared.log("KSMEPlayer 继续")
        }
        (layer.player as? KSMEPlayer)?.existingPipController?.invalidatePlaybackState()
    }

    func setVolume(_ volume: Float) {
        Task { @MainActor [weak self] in self?.setVolumeOnMain(volume) }
    }

    @MainActor
    private func setVolumeOnMain(_ volume: Float) {
        guard let player = layer?.player else { return }
        player.isMuted = volume <= 0.001
        player.playbackVolume = max(0, min(1, volume))
    }

    func applyFillMode(_ gravity: AVLayerVideoGravity) {
        Task { @MainActor [weak self] in self?.applyFillModeOnMain(gravity) }
    }

    @MainActor
    private func applyFillModeOnMain(_ gravity: AVLayerVideoGravity) {
        guard let player = layer?.player else { return }
        switch gravity {
        case .resizeAspectFill: player.contentMode = .scaleAspectFill
        case .resize: player.contentMode = .scaleToFill
        default: player.contentMode = .scaleAspectFit
        }
    }

    func setPictureInPicture(_ active: Bool) {
        Task { @MainActor [weak self] in self?.setPictureInPictureOnMain(active) }
    }

    @MainActor
    private func setPictureInPictureOnMain(_ active: Bool) {
        guard let layer, layer.isPipActive != active else { return }
        if active, let mePlayer = layer.player as? KSMEPlayer,
           mePlayer.existingPipController?.isBusy == true {
            AppLog.shared.log("PiP 正在恢复原播放页，忽略过早的再次启动")
            return
        }
        // 完整使用 KSPlayerLayer 原生 PiP：isPipActive 的 didSet 会调用 KSPictureInPictureController.start(view:) /
        // stop(restoreUserInterface:)，由 KSPlayer 自己处理 delegate 和页面 pop/dismiss/present。
        KSOptions.isPipPopViewController = usesNavigationPiP
        if active, let mePlayer = layer.player as? KSMEPlayer {
            // 只有用户/退页自动 PiP 入口才按需创建控制器。
            mePlayer.pipController?.delegate = layer
        }
        layer.isPipActive = active
        AppLog.shared.log("KSMEPlayer 原生 PiP \(active ? "开启" : "关闭")")
    }

    // MARK: - 自研录制（tap KSPlayer 的播放输出；不改 KSPlayerCore，不调用 startRecord/stopRecord）

    @MainActor
    private func installRecordingTapOnMain(_ playerLayer: KSPlayerLayer) {
        guard let player = playerLayer.player as? KSMEPlayer else { return }
        let tap = KSRecordingRenderSourceProxy()
        tap.audioUpstream = player.audioOutput.renderSource
        tap.videoUpstream = player.videoOutput?.renderSource
        tap.recorder = recorder
        // 播放器后续拉帧仍先经过原 renderSource（playerItem），代理只旁路复制一份给录制器。
        player.audioOutput.renderSource = tap
        player.videoOutput?.renderSource = tap
        renderTap = tap
    }

    @MainActor
    private func configureRecorderCallbacks(_ target: NativeRecorder) {
        target.onFinish = { [weak self, weak target] url, seconds, failure in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.handleRecorderFinish(target, url: url, seconds: seconds, failure: failure)
            }
        }
        target.onError = { message in
            AppLog.shared.log("自研录制错误 \(message)")
        }
    }

    @MainActor
    private func handleRecorderFinish(_ target: NativeRecorder?, url: URL?, seconds: Double, failure: String?) {
        let wasRotatedOut = target.map { target in
            finishingRecorders.contains { $0 === target }
        } ?? false
        if let target {
            finishingRecorders.removeAll { $0 === target }
        }
        let completedID = target.map { ObjectIdentifier($0) }
        let ownsActiveState = completedID != nil && completedID == activeRecorderID
        let name = url?.lastPathComponent ?? "-"
        if ownsActiveState {
            activeFinishPending = false
            stopSegmentTimer()
            isRecordingNow = false
            recordURL = nil
            recordStartedAt = nil
            recordingBaseURL = nil
            segmentStartedAt = nil
            activeRecorderID = nil
            if let target, recorder === target {
                recorder = nil
                renderTap?.recorder = nil
            }
            AppLog.shared.log("自研录制结束 \(name) failure=\(failure ?? "-")")
            onRecordingFinish?(url, seconds, failure)
        } else if wasRotatedOut {
            // 分段切换后的旧写入器异步落盘完成：只清理/记录，不改变“正在录制”的 UI 与状态。
            if let failure {
                AppLog.shared.log("自研录制分段结束 \(name) failure=\(failure)")
                onRecordingFinish?(nil, 0, "分段录像保存失败：\(failure)")
            } else {
                AppLog.shared.log(String(format: "自研录制分段结束 %@ %.1f秒", name, seconds))
            }
        } else {
            // 上一段已停止、新录制已接管 activeRecorderID：旧段仍要独立报告本次保存结果。
            AppLog.shared.log("自研录制结束 \(name) failure=\(failure ?? "-")")
            onRecordingFinish?(url, seconds, failure)
        }
    }

    func startRecording(to url: URL) -> Bool {
        guard !isRecordingNow, layer?.player is KSMEPlayer else { return false }
        Task { @MainActor [weak self] in self?.startRecordingOnMain(url) }
        return true
    }

    @MainActor
    private func startRecordingOnMain(_ url: URL) {
        guard recorder?.isRecording != true, let layer, let player = layer.player as? KSMEPlayer else { return }
        guard player.playbackState == .playing,
              layer.state != .error,
              layer.state != .playedToTheEnd else {
            let message = "当前直播未在播放，恢复播放后再开始录制"
            AppLog.shared.log("自研录制错误 \(message)")
            onRecordingFinish?(nil, 0, message)
            return
        }
        let size = player.videoOutput?.pixelBuffer?.size ?? renderTap?.latestVideoSize ?? .zero
        guard size.width >= 16, size.height >= 16 else {
            let message = "画面尺寸无效：还没收到可录制的视频帧，请等画面出现后重试"
            AppLog.shared.log("自研录制错误 \(message)")
            onRecordingFinish?(nil, 0, message)
            return
        }
        let audioFormat = renderTap?.latestAudioFormat
        let bitrate = UserDefaults.standard.object(forKey: "recordBitrate") == nil
            ? 4_000_000 : UserDefaults.standard.integer(forKey: "recordBitrate")
        let segmentRecorder = NativeRecorder()
        configureRecorderCallbacks(segmentRecorder)
        guard segmentRecorder.start(path: url, size: size, audioFormat: audioFormat, bitrate: bitrate) else {
            onRecordingFinish?(nil, 0, "录制写入器启动失败，请检查存储空间或重启 App 后重试")
            return
        }
        recorder = segmentRecorder
        activeRecorderID = ObjectIdentifier(segmentRecorder)
        activeFinishPending = false
        renderTap?.recorder = segmentRecorder
        recordingBaseURL = url
        nextSegmentNumber = 2
        recordURL = url
        recordStartedAt = Date()
        segmentStartedAt = Date()
        isRecordingNow = true
        startSegmentTimer()
        AppLog.shared.log("自研录制开始 \(url.lastPathComponent) \(Int(size.width))x\(Int(size.height)) audio=\(audioFormat != nil)")
    }

    func stopRecording() {
        Task { @MainActor in self.stopRecordingOnMain() }
    }

    @MainActor
    private func stopRecordingOnMain() {
        finishActiveRecordingOnMain(reason: "自研录制停止请求")
    }

    /// 用户停止、播放源终态和系统音频中断共用：解绑帧源并封存当前段，真实结果等 finishWriting 回调。
    @MainActor
    private func finishActiveRecordingOnMain(reason: String) {
        guard isRecordingNow, let current = recorder else { return }
        isRecordingNow = false
        activeFinishPending = true
        stopSegmentTimer()
        segmentStartedAt = nil
        renderTap?.recorder = nil
        if current.isRecording {
            current.stop()
        }
        AppLog.shared.log("\(reason)：停止录制，等待写入器确认")
    }

    private func startSegmentTimer() {
        stopSegmentTimer()
        let timer = DispatchSource.makeTimerSource(queue: segmentTimerQueue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in self?.checkSegmentLimitOnMain() }
        }
        segmentTimer = timer
        timer.resume()
    }

    private func stopSegmentTimer() {
        segmentTimer?.cancel()
        segmentTimer = nil
    }

    @MainActor
    private func checkSegmentLimitOnMain() {
        guard isRecordingNow, let startedAt = segmentStartedAt,
              let current = recorder, current.isRecording else { return }
        let defaults = UserDefaults.standard
        let limit = defaults.object(forKey: "maxRecordSeconds") == nil ? 0 : defaults.integer(forKey: "maxRecordSeconds")
        guard limit > 0, Date().timeIntervalSince(startedAt) >= Double(limit) else { return }
        rotateRecordingSegmentOnMain()
    }

    private func nextSegmentURL() -> URL? {
        guard let base = recordingBaseURL else { return nil }
        let stem = base.deletingPathExtension().lastPathComponent
        let ext = base.pathExtension.isEmpty ? "mp4" : base.pathExtension
        return base.deletingLastPathComponent().appendingPathComponent("\(stem)_\(nextSegmentNumber).\(ext)")
    }

    @MainActor
    private func rotateRecordingSegmentOnMain() {
        guard isRecordingNow, let old = recorder, old.isRecording,
              let nextURL = nextSegmentURL(), let player = layer?.player as? KSMEPlayer else { return }
        let size = player.videoOutput?.pixelBuffer?.size ?? renderTap?.latestVideoSize ?? .zero
        guard size.width >= 16, size.height >= 16 else {
            segmentStartedAt = Date()
            AppLog.shared.log("自研录制分段失败：画面尺寸暂不可用")
            return
        }
        let audioFormat = renderTap?.latestAudioFormat
        let bitrate = UserDefaults.standard.object(forKey: "recordBitrate") == nil
            ? 4_000_000 : UserDefaults.standard.integer(forKey: "recordBitrate")
        let nextRecorder = NativeRecorder()
        configureRecorderCallbacks(nextRecorder)
        guard nextRecorder.start(path: nextURL, size: size, audioFormat: audioFormat, bitrate: bitrate) else {
            // 旧段继续写；等待一个周期再重试，不打断当前录制。
            segmentStartedAt = Date()
            AppLog.shared.log("自研录制分段切换失败：新写入器未启动")
            return
        }
        finishingRecorders.append(old)
        recorder = nextRecorder
        activeRecorderID = ObjectIdentifier(nextRecorder)
        renderTap?.recorder = nextRecorder
        old.stop()
        recordURL = nextURL
        segmentStartedAt = Date()
        AppLog.shared.log("自研录制分段切换 第\(nextSegmentNumber)段 \(nextURL.lastPathComponent)")
        nextSegmentNumber += 1
    }

    @MainActor
    private func attachOnMain(playerView: UIView?, to host: SBDisplayView) {
        guard let playerView else { return }
        self.host = host
        if hostedView == nil { hostedView = playerView }
        let view = hostedView!
        view.removeFromSuperview()
        host.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: host.topAnchor),
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    @MainActor
    fileprivate func handle(state: KSPlayerState) {
        switch state {
        case .initialized, .preparing:
            onState?(.connecting, nil)
        case .readyToPlay, .bufferFinished:
            if firstFrameAt == nil { firstFrameAt = Date() }
            if connectedAt == nil { connectedAt = Date() }
            onState?(.playing, nil)
            onPlaying?(true)
        case .buffering:
            onState?(.stalled, nil)
        case .paused:
            onPlaying?(false)
        case .playedToTheEnd:
            finishActiveRecordingOnMain(reason: "播放结束")
            onState?(.closed, nil)
            onPlaying?(false)
        case .error:
            finishActiveRecordingOnMain(reason: "播放失败")
            onState?(.failed, "KSMEPlayer 播放错误")
            onPlaying?(false)
        }
    }

    @MainActor
    fileprivate func handleFinish(error: Error) {
        finishActiveRecordingOnMain(reason: "播放失败")
        onState?(.failed, error.localizedDescription)
        onPlaying?(false)
        AppLog.shared.log("KSMEPlayer finish error=\(error.localizedDescription)")
    }

    @MainActor
    fileprivate func handleBuffer(count: Int, consume: TimeInterval) {
        AppLog.shared.log(String(format: "KSMEPlayer 缓冲 %d 次，首次耗时 %.0fms", count, consume * 1000))
    }

    @MainActor
    fileprivate func reportProgress(layer: KSPlayerLayer, currentTime _: TimeInterval, totalTime _: TimeInterval) {
        if !hasSignalledFirstVideoFrame,
           let mePlayer = layer.player as? KSMEPlayer,
           mePlayer.videoOutput?.pixelBuffer != nil {
            hasSignalledFirstVideoFrame = true
            onFirstFrame?()
        }
        reportStats(layer: layer)
    }

    @MainActor
    private func reportStats(layer: KSPlayerLayer) {
        let now = Date()
        guard now.timeIntervalSince(lastStatsAt) >= 1 else { return }
        let span = now.timeIntervalSince(lastStatsAt)
        lastStatsAt = now

        let info = layer.player.dynamicInfo
        let total = Int(info?.bytesRead ?? 0)
        let delta = max(0, total - Int(lastBytes))
        lastBytes = info?.bytesRead ?? 0
        bytesReceived = total
        let fps = info?.displayFPS ?? 0
        let kbps = Double(delta) / 1024.0 / max(0.2, span)
        onStats?(fps, total)
        onSpeed?(kbps)
        // KSPlayer 的 currentPlaybackTime = mainClock.time - startTime。真机已证实它从打开链接起算，
        // 不能直接当开播时间；这里同时上报未减基线的 raw 时钟供诊断/对照。
        let current = layer.player.currentPlaybackTime
        onPlaybackTime?(current)
        if let mePlayer = layer.player as? KSMEPlayer {
            mePlayer.existingPipController?.delegate = layer
            let raw = mePlayer.rawMediaClockTime
            let origin = mePlayer.playbackTimeOrigin
            onClockDiagnostics?(raw, origin, current)
            let autoPiPEffective = mePlayer.synchronizeAutomaticPictureInPicturePreference()
            if autoPiPEffective == true, !backgroundAutoPiPEnabled {
                AppLog.shared.log("PiP 自动启动设置偏离 App 关闭状态，已强制写回 false")
            }
            if raw.isFinite, origin.isFinite, now.timeIntervalSince(lastClockDiagLogAt) >= 5 {
                lastClockDiagLogAt = now
                AppLog.shared.log(String(format: "直播时钟诊断 raw=%.3f origin=%.3f relative=%.3f", raw, origin, current))
            }
        }
        onMetrics?(metricsSnapshot(fps: fps, kbps: kbps))

        if now.timeIntervalSince(lastThumbnailAt) >= 2 {
            lastThumbnailAt = now
            Task { @MainActor [weak self] in
                guard let self, let cg = await layer.player.thumbnailImageAtCurrentTime() else { return }
                self.onThumbnail?(UIImage(cgImage: cg))
            }
        }
    }

    @MainActor
    private func metricsSnapshot(fps: Double, kbps: Double) -> PlaybackMetrics {
        PlaybackMetrics(
            route: lastRoute,
            elapsed: startedAt.map { Date().timeIntervalSince($0) } ?? 0,
            connectMs: {
                guard let a = startedAt, let b = connectedAt else { return 0 }
                return Int(b.timeIntervalSince(a) * 1000)
            }(),
            firstFrameMs: {
                guard let a = startedAt, let b = firstFrameAt else { return 0 }
                return Int(b.timeIntervalSince(a) * 1000)
            }(),
            framesReceived: 0,
            framesPresented: 0,
            fps: fps,
            kbps: kbps,
            bytesKB: bytesReceived / 1024,
            droppedFrames: 0,
            decodeErrors: 0,
            decodeBadData: 0,
            audioDecodeFails: 0,
            retries: 0,
            directDisplay: true,
            sessionRebuilds: 0,
            waitingKeyframeSkips: 0
        )
    }
}
