import AVFoundation
import AVKit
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

/// 第二层：接住 KSMEPlayer 显示层替换事件，只通知 App 的统一 PiP 管理器重绑内容源。
/// 不改喂帧路径；替换 KSMEPlayer 内部只用于自建 PiP 控制器的委托，内部控制器本身不创建。
private final class ExternalDisplayLayerObserver: NSObject, DisplayLayerDelegate {
    var onChange: ((AVSampleBufferDisplayLayer) -> Void)?

    func change(displayLayer: AVSampleBufferDisplayLayer) {
        onChange?(displayLayer)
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

    private(set) var paused = false
    private(set) var isRecordingNow = false
    /// 主录制段已请求 stop，但 AVAssetWriter.finishWriting 尚未回调。
    private var activeFinishPending = false
    /// 供 LivePlayer 在切后台时保护正在落盘的文件；只跟踪当前主录制段。
    var hasFinishingActiveRecording: Bool { activeFinishPending }
    private(set) var bytesReceived: Int = 0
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
    /// 第二层起由 App 的统一 PiP 管理器接管：显示层可用／替换时通知 LivePlayer。
    var onPictureInPictureDisplayLayerChanged: (() -> Void)?
    /// 第二层：复刻原生生命周期时机——进入播放态与即将退后台时重新同步自动 PiP 旗标。
    var onPictureInPicturePlaybackReady: (() -> Void)?
    var onApplicationWillResignActive: (() -> Void)?
    private var externalDisplayLayerObserver: ExternalDisplayLayerObserver?
    /// 直播播放倍速；新建 KSMEPlayer 或切换播放源后由 startOnMain 重新落值。
    var playbackRate: Float = 1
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
        // 第二层：不再启用 KSPlayer 的导航型 PiP；全局选项给 false，防止旧路径误用。
        KSOptions.isPipPopViewController = false

        let options = KSOptions()
        options.display = .plane
        options.hardwareDecode = true
        options.registerRemoteControll = false
        // 参考 KSPlayer KSOptions.swift L24/L190-195：isSecondOpen 是它内置的直播秒开开关，
        // playable() 首包即可播；用官方开关，不自己改 preferredForwardBufferDuration。
        options.isSecondOpen = true
        // 第二层：KSPlayer 内置 PiP 全部停用；后台自动旗标只设在 App 的统一管理器上。
        // options 默认由静态值 true 播种，必须显式置 false，避免 readyToPlay/play 路线创建内部控制器。
        options.canStartPictureInPictureAutomaticallyFromInline = false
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
        attachOnMain(playerView: playerLayer.player.view, to: host)
        if let mePlayer = playerLayer.player as? KSMEPlayer {
            mePlayer.playbackRate = playbackRate
            // KSMEPlayer 内部不再需要监听显示层替换；由第一方观察器转发给统一管理器。
            // 内部已有控制器只可能是关闭开关前遗留的空闲对象，清掉引用且不再创建。
            mePlayer.existingPipController?.delegate = nil
            mePlayer.existingPipController?.contentSource = nil
            let observer = ExternalDisplayLayerObserver()
            observer.onChange = { [weak self] _ in
                self?.notifyExternalPictureInPictureDisplayLayer()
            }
            externalDisplayLayerObserver = observer
            mePlayer.videoOutput?.displayLayerDelegate = observer
            // 初始层此时已由 KSMEPlayer 初始化；是否创建统一管理器由 LivePlayer 按开关决定。
            notifyExternalPictureInPictureDisplayLayer()
        } else {
            AppLog.shared.log("统一 PiP：KSMEPlayer 尚未就绪，无法取得显示层")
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
        externalDisplayLayerObserver?.onChange = nil
        externalDisplayLayerObserver = nil
        paused = false
    }

    /// 第二层：当前真正接收 KSME 视频帧的显示层（MetalPlayView 内部，而非外层宿主 SBDisplayView.layer）。
    func currentPictureInPictureDisplayLayer() -> AVSampleBufferDisplayLayer? {
        (layer?.player as? KSMEPlayer)?.videoOutput?.displayLayer
    }

    /// 与原生 KSPicture 路径一致：系统 sampleBuffer playbackDelegate 直接用 KSMEPlayer 本体。
    func currentPictureInPicturePlaybackDelegate() -> AVPictureInPictureSampleBufferPlaybackDelegate? {
        layer?.player as? KSMEPlayer
    }

    /// 由 App 统一 controller 接管 play/pause 后的 PlaybackState 刷新（vendored play/pause 只读此 weak 引用）。
    func bindExternalPictureInPictureController(_ controller: AVPictureInPictureController?) {
        (layer?.player as? KSMEPlayer)?.externalPictureInPictureController = controller
    }

    private func notifyExternalPictureInPictureDisplayLayer() {
        guard layer?.player is KSMEPlayer else { return }
        onPictureInPictureDisplayLayerChanged?()
    }

    // MARK: 统一 PiP 的 sampleBuffer 播放代理转发（与 KSMEPlayer 原代理语义一致）

    func pictureInPictureSetPlaying(_ playing: Bool) {
        guard let player = layer?.player as? KSMEPlayer else { return }
        if playing {
            player.play()
        } else {
            player.pause()
        }
    }

    var isPlayingForPictureInPicture: Bool {
        (layer?.player as? KSMEPlayer)?.isPlaying ?? false
    }

    var pictureInPictureTimeRange: CMTimeRange {
        guard let player = layer?.player as? KSMEPlayer else {
            return CMTimeRange(start: .zero, duration: .positiveInfinity)
        }
        if player.duration == 0 {
            return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
        }
        return CMTimeRange(start: 0, end: player.duration)
    }

    var shouldProhibitBackgroundAudioPlaybackForPictureInPicture: Bool { false }

    @objc private func audioSessionInterrupted(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw),
              type == .began else { return }
        Task { @MainActor [weak self] in
            self?.finishActiveRecordingOnMain(reason: "系统音频中断")
        }
    }

    @objc private func appWillResignActive() {
        // 第二层：内置 PiP 停用，但保留原生“退后台前重新同步”的生命周期时机。
        onApplicationWillResignActive?()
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
        // 第二层：Playback state 由统一 PiP 管理器在页面操作后 invalidate；这里不再触碰内部控制器。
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
            // 对应旧 KSMEPlayer.play() 每次播放时同步自动 PiP 旗标。
            onPictureInPicturePlaybackReady?()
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
            let raw = mePlayer.rawMediaClockTime
            let origin = mePlayer.playbackTimeOrigin
            onClockDiagnostics?(raw, origin, current)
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
