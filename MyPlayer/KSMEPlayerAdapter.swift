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

/// LivePlayer 的 KSMEPlayer 播放后端。
/// 对外入口保持非隔离；所有 KSPlayer 主线程 API 统一走 @MainActor。
final class KSMEPlayerAdapter: NSObject {
    var onState: ((LivePlayer.State, String?) -> Void)?
    var onStats: ((Double, Int) -> Void)?
    var onSpeed: ((Double) -> Void)?
    var onMetrics: ((PlaybackMetrics) -> Void)?
    var onPlaying: ((Bool) -> Void)?
    var onThumbnail: ((UIImage) -> Void)?
    var onRecordingFinish: ((URL?, Double, String?) -> Void)?
    var onPictureInPictureStarted: (() -> Void)?
    var onPictureInPictureStopped: (() -> Void)?
    var onPictureInPictureFailed: ((String) -> Void)?
    var onPictureInPictureRestore: ((URL?) -> Void)?

    private(set) var paused = false
    private(set) var isRecordingNow = false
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
    private let recorder = NativeRecorder()
    private var renderTap: KSRecordingRenderSourceProxy?
    private var lastThumbnailAt = Date.distantPast
    private var pipController: AVPictureInPictureController?
    private var pipDelegate: KSAdapterPictureInPictureDelegate?
    private var pipActive = false
    private var pipStarting = false
    /// 系统从 PiP 恢复内联播放时，会先发 setPlaying(false)；这不是用户点暂停，不能把播放器暂停。
    private var pipRestoring = false
    private var pendingPiPRestoreURL: URL?
    private var backgroundPlayOverridden = false
    private var previousCanBackgroundPlay = false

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
        bytesReceived = 0
        paused = false

        KSOptions.firstPlayerType = KSMEPlayer.self
        KSOptions.secondPlayerType = nil
        // KSPlayer 默认 isPipPopViewController=false，会在启动 PiP 时直接 suspend App。
        // 这里改成走 KSPlayer 的 dismiss/pop 行为：点击 PiP 后回 media library 主页。
        KSOptions.isPipPopViewController = true

        let options = KSOptions()
        options.display = .plane
        options.hardwareDecode = true
        options.registerRemoteControll = false
        // 参考 KSPlayer KSOptions.swift L24/L190-195：isSecondOpen 是它内置的直播秒开开关，
        // playable() 首包即可播；用官方开关，不自己改 preferredForwardBufferDuration。
        options.isSecondOpen = true

        let delegate = KSAdapterLayerDelegate()
        delegate.adapter = self
        layerDelegate = delegate
        // 先不自动播放：等录制 tap、自研 PiP 控制器都安装好后再 play()，
        // 保证 canStartPictureInPictureAutomaticallyFromInline 在播放开始前已设置（Apple PiP 文档）。
        let playerLayer = KSPlayerLayer(url: url, isAutoPlay: false, options: options, delegate: delegate)
        layer = playerLayer
        installRecordingTapOnMain(playerLayer)
        installPictureInPictureOnMain(playerLayer)
        attachOnMain(playerView: playerLayer.player.view, to: host)
        playerLayer.play()
        onState?(.connecting, nil)
        onPlaying?(true)
        AppLog.shared.log("KSMEPlayer 内核开播 \(String(url.absoluteString.stableHash.prefix(16)))")
    }

    func stop() {
        Task { @MainActor [weak self] in self?.stopOnMain() }
    }

    @MainActor
    private func stopOnMain() {
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        pipController?.delegate = nil
        pipController = nil
        pipDelegate?.adapter = nil
        pipDelegate = nil
        pipActive = false
        pipStarting = false
        pipRestoring = false
        pendingPiPRestoreURL = nil
        restoreBackgroundPlayIfNeeded()
        if recorder.isRecording { recorder.stop() }
        isRecordingNow = false
        recordURL = nil
        recordStartedAt = nil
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

    func bindDisplayView(_ view: SBDisplayView) {
        Task { @MainActor [weak self] in self?.bindOnMain(view) }
    }

    @MainActor
    private func bindOnMain(_ view: SBDisplayView) {
        guard host !== view else { return }
        attachOnMain(playerView: hostedView, to: view)
    }

    func togglePlay() { setPaused(!paused) }

    func setPaused(_ value: Bool) {
        Task { @MainActor [weak self] in self?.setPausedOnMain(value) }
    }

    @MainActor
    private func setPausedOnMain(_ value: Bool) {
        guard let layer, paused != value else { return }
        paused = value
        if paused {
            layer.pause()
            onPlaying?(false)
            AppLog.shared.log("KSMEPlayer 暂停")
        } else {
            layer.play()
            onPlaying?(true)
            AppLog.shared.log("KSMEPlayer 继续")
        }
        pipController?.invalidatePlaybackState()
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

    /// 自研 PiP：直接使用 Apple `AVPictureInPictureController` 绑定 KSMEPlayer 的
    /// `AVSampleBufferDisplayLayer`（`videoOutput.displayLayer`），由系统代理回调驱动状态，
    /// 不再使用 KSPlayer 的 `KSPictureInPictureController`（其 UIKit present/push 假定与 SwiftUI 外壳冲突），
    /// 也不再轮询状态。
    @MainActor
    private func installPictureInPictureOnMain(_ playerLayer: KSPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let player = playerLayer.player as? KSMEPlayer,
              let videoOutput = player.videoOutput else {
            AppLog.shared.log("自研 PiP 不可用：系统不支持或视频输出不存在")
            return
        }
        _ = videoOutput
        // 单一 PiP 控制器：使用 KSMEPlayer 已经建立的 player.pipController（AVPictureInPictureController 子类），
        // 保持它原有的 contentSource/playbackDelegate（KSMEPlayer）不变；我们只接管 delegate 生命周期回调，
        // 直接调用 Apple startPictureInPicture()/stopPictureInPicture()，不调用 KSPlayer 的 start(view:)。
        // 这样不会在同一 displayLayer 上出现第二个控制器，系统后台自动 PiP 才能稳定工作。
        guard let controller = player.pipController else {
            AppLog.shared.log("自研 PiP 不可用：player.pipController 为空")
            return
        }
        let delegate = KSAdapterPictureInPictureDelegate()
        delegate.adapter = self
        controller.delegate = delegate
        // 直播是线性内容：不提供 skip 控件。
        controller.requiresLinearPlayback = true
        let d = UserDefaults.standard
        let autoBg = d.object(forKey: "backgroundAutoPiP") == nil
            ? false : d.bool(forKey: "backgroundAutoPiP")
        controller.canStartPictureInPictureAutomaticallyFromInline = autoBg
        pipController = controller
        pipDelegate = delegate
        if autoBg {
            // 后台自动 PiP 由系统接管；KSPlayerLayer.enterBackground 看不到我们的 AVPictureInPictureController，
            // 会误判为未开 PiP 而 pause()；用 KSPlayer 既有开关让它走空的 enterBackground()，PiP 结束后恢复。
            enableBackgroundPlayForPiP()
        }
        AppLog.shared.log("自研 PiP 控制器已绑定 displayLayer")
    }

    @MainActor
    private func setPictureInPictureOnMain(_ active: Bool) {
        guard let controller = pipController else {
            if active {
                let message = "画中画不可用：当前播放器不支持系统画中画"
                AppLog.shared.log("自研 PiP \(message)")
                onPictureInPictureFailed?(message)
            }
            return
        }
        if active {
            if controller.isPictureInPictureActive {
                pipActive = true
                pipStarting = false
                return
            }
            guard !pipStarting else { return }
            guard controller.isPictureInPicturePossible else {
                let message = "画中画启动失败：当前视频画面尚未准备好"
                AppLog.shared.log("自研 PiP \(message)")
                onPictureInPictureFailed?(message)
                return
            }
            pipStarting = true
            controller.startPictureInPicture()
            AppLog.shared.log("自研 PiP 请求启动")
        } else {
            pipStarting = false
            if controller.isPictureInPictureActive {
                controller.stopPictureInPicture()
            }
            pipActive = false
            AppLog.shared.log("自研 PiP 关闭请求")
        }
    }

    func pipSetPlaying(_ playing: Bool) {
        if !playing, pipRestoring {
            // PiP 恢复界面过程中系统可能发暂停，忽略；否则内联恢复后画面会停住/黑屏。
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let paused = !playing
            if self.paused != paused {
                self.setPausedOnMain(paused)
            }
            self.pipController?.invalidatePlaybackState()
        }
    }

    var pipIsPaused: Bool {
        paused
    }

    func pipDidStart() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pipActive = true
            self.pipStarting = false
            self.pipRestoring = false
            self.pendingPiPRestoreURL = nil
            self.enableBackgroundPlayForPiP()
            AppLog.shared.log("自研 PiP 已启动")
            self.onPictureInPictureStarted?()
        }
    }

    func pipDidStop() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let wasActive = self.pipActive || self.pipStarting
            let restoreURL = self.pendingPiPRestoreURL
            self.pipActive = false
            self.pipStarting = false
            self.pipRestoring = false
            self.pendingPiPRestoreURL = nil
            self.restoreBackgroundPlayIfNeeded()
            self.flushDisplayLayerAfterPiP()
            if let restoreURL {
                // 系统可能通过 KSMEPlayer 的 playbackDelegate 在恢复时发过 pause；未由用户暂停则恢复播放。
                if !self.paused {
                    self.layer?.play()
                }
                // 页面要等 PiP 真正结束后才重新打开，避免同一 displayLayer 同时处于 PiP 与内联页面导致占位/冻结。
                self.onPictureInPictureRestore?(restoreURL)
            }
            if wasActive {
                AppLog.shared.log("自研 PiP 已结束")
                self.onPictureInPictureStopped?()
            }
        }
    }

    /// PiP 结束后清理 AVSampleBufferDisplayLayer 的 PiP 占位/停顿状态，并立即拉一帧恢复内联渲染。
    /// （真机现象：带“此视频正以画中画播放。”占位恢复后，时间和网速继续走但画面冻结；flush 后由原 CADisplayLink 重新喂帧。）
    @MainActor
    private func flushDisplayLayerAfterPiP() {
        guard let player = layer?.player as? KSMEPlayer,
              let videoOutput = player.videoOutput else { return }
        videoOutput.displayLayer.flush()
        videoOutput.readNextFrame()
        AppLog.shared.log("自研 PiP 结束：flush 显示层并请求下一帧")
    }

    /// 恢复页重新挂回窗口后再次刷新显示层，避免 pipDidStop 的 flush 早于 SwiftUI 重新 attach。
    func refreshDisplayAfterPiP() {
        Task { @MainActor [weak self] in
            guard let self, self.layer?.player is KSMEPlayer else { return }
            self.flushDisplayLayerAfterPiP()
        }
    }

    func pipFailedToStart(_ error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pipActive = false
            self.pipStarting = false
            self.pipRestoring = false
            self.pendingPiPRestoreURL = nil
            self.restoreBackgroundPlayIfNeeded()
            let message = "画中画启动失败：\(error.localizedDescription)"
            AppLog.shared.log("自研 PiP \(message)")
            self.onPictureInPictureFailed?(message)
        }
    }

    @MainActor
    private func enableBackgroundPlayForPiP() {
        if !backgroundPlayOverridden {
            previousCanBackgroundPlay = KSOptions.canBackgroundPlay
            backgroundPlayOverridden = true
        }
        KSOptions.canBackgroundPlay = true
    }

    @MainActor
    private func restoreBackgroundPlayIfNeeded() {
        guard backgroundPlayOverridden else { return }
        KSOptions.canBackgroundPlay = previousCanBackgroundPlay
        backgroundPlayOverridden = false
    }

    func pipRestoreUserInterface(completionHandler: @escaping (Bool) -> Void) {
        // 同步置位（delegate 回调可能在系统随后调用 setPlaying(false) 之前到达）。
        pipRestoring = true
        pendingPiPRestoreURL = currentStreamURL
        Task { @MainActor [weak self] in
            guard let self else {
                completionHandler(false)
                return
            }
            AppLog.shared.log("自研 PiP 恢复界面请求")
            // 先告诉系统界面将恢复；真正的 SwiftUI 播放页等 pipDidStop 后再打开（避免窗口仍被 PiP 占用时的占位/冻结）。
            completionHandler(true)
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
        recorder.onFinish = { [weak self] url, seconds, failure in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isRecordingNow = false
                self.recordURL = nil
                self.recordStartedAt = nil
                self.onRecordingFinish?(url, seconds, failure)
                AppLog.shared.log("自研录制结束 \(url?.lastPathComponent ?? "-") failure=\(failure ?? "-")")
            }
        }
        recorder.onError = { message in
            AppLog.shared.log("自研录制错误 \(message)")
        }
    }

    func startRecording(to url: URL) -> Bool {
        guard !isRecordingNow, layer?.player is KSMEPlayer else { return false }
        Task { @MainActor [weak self] in self?.startRecordingOnMain(url) }
        return true
    }

    @MainActor
    private func startRecordingOnMain(_ url: URL) {
        guard !recorder.isRecording, let player = layer?.player as? KSMEPlayer else { return }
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
        guard recorder.start(path: url, size: size, audioFormat: audioFormat, bitrate: bitrate) else { return }
        recordURL = url
        recordStartedAt = Date()
        isRecordingNow = true
        AppLog.shared.log("自研录制开始 \(url.lastPathComponent) \(Int(size.width))x\(Int(size.height)) audio=\(audioFormat != nil)")
    }

    func stopRecording() {
        recorder.stop()
        AppLog.shared.log("自研录制停止请求")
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
            onState?(.closed, nil)
            onPlaying?(false)
        case .error:
            onState?(.failed, "KSMEPlayer 播放错误")
            onPlaying?(false)
        }
    }

    @MainActor
    fileprivate func handleFinish(error: Error) {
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
