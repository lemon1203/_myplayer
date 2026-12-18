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
    private var pipCancellable: AnyCancellable?
    private var pipWasActive = false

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
        // 按 KSPlayer 默认行为（KSOptions.isPipPopViewController = false）：
        // KSPictureInPictureController.start(view:) 启动 PiP 后直接 suspend 到桌面，
        // 不调用 dismiss/pop，也不需要恢复时 present/push；播放页保留在原来的 SwiftUI 宿主中，
        // 从 PiP 返回时系统直接回到同一页，不存在 UIKit 导航栈不同步/黑屏/返回键失效。
        KSOptions.isPipPopViewController = false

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
        installRecordingTapOnMain(playerLayer)
        pipWasActive = playerLayer.isPipActive
        pipCancellable = playerLayer.$isPipActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] active in
                guard let self, active != self.pipWasActive else { return }
                self.pipWasActive = active
                if active {
                    AppLog.shared.log("KSMEPlayer 原生 PiP 启动")
                    self.onPictureInPictureStarted?()
                } else {
                    AppLog.shared.log("KSMEPlayer 原生 PiP 结束")
                    self.onPictureInPictureStopped?()
                }
            }
        attachOnMain(playerView: playerLayer.player.view, to: host)
        // 显式按 App 设置初始化原生 PiP 控制器的“后台自动画中画”开关，避免任何默认值残留；
        // 后续 KSPlayerLayer.readyToPlay 只在 options 为 true 时再设 true。
        (playerLayer.player as? KSMEPlayer)?.pipController?.canStartPictureInPictureAutomaticallyFromInline = autoBg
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
        pipCancellable?.cancel()
        pipCancellable = nil
        pipWasActive = false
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
        (layer.player as? KSMEPlayer)?.pipController?.invalidatePlaybackState()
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
        // 完整使用 KSPlayerLayer 原生 PiP：isPipActive 的 didSet 会调用 KSPictureInPictureController.start(view:) /
        // stop(restoreUserInterface:)，由 KSPlayer 自己处理 delegate、dismiss/pop、恢复 present；我们不再自造 PiP 生命周期。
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
        // KSPlayer 的 currentPlaybackTime 来自主时钟（audioClock/videoClock）与流时间基，
        // 直播里反映媒体时间轴（开播时间），不是我们进入直播页的墙上时间。
        onPlaybackTime?(layer.player.currentPlaybackTime)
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
