import AVFoundation
import AVKit
import Foundation
import KSPlayer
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
    private var recordURL: URL?
    private var recordStartedAt: Date?
    private var recordPoll: DispatchSourceTimer?
    private var lastThumbnailAt = Date.distantPast
    private var pipObservers: [NSObjectProtocol] = []
    private var pipActive = false
    private var pipStarting = false

    func start(url: URL, host: SBDisplayView, route: String) {
        Task { @MainActor [weak self] in self?.startOnMain(url: url, host: host, route: route) }
    }

    @MainActor
    private func startOnMain(url: URL, host: SBDisplayView, route: String) {
        stopOnMain()
        lastRoute = route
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

        let delegate = KSAdapterLayerDelegate()
        delegate.adapter = self
        layerDelegate = delegate
        let playerLayer = KSPlayerLayer(url: url, options: options, delegate: delegate)
        layer = playerLayer
        attachOnMain(playerView: playerLayer.player.view, to: host)
        installPictureInPictureObserversOnMain()
        onState?(.connecting, nil)
        onPlaying?(true)
        AppLog.shared.log("KSMEPlayer 内核开播 \(String(url.absoluteString.stableHash.prefix(16)))")
    }

    func stop() {
        Task { @MainActor [weak self] in self?.stopOnMain() }
    }

    @MainActor
    private func stopOnMain() {
        removePictureInPictureObserversOnMain()
        if layer?.isPipActive == true {
            layer?.isPipActive = false
        }
        pipActive = false
        pipStarting = false
        recordPoll?.cancel()
        recordPoll = nil
        if isRecordingNow, let url = recordURL { finishRecordingOnMain(url: url, startedAt: recordStartedAt, failure: "播放停止，录制提前结束") }
        isRecordingNow = false
        recordURL = nil
        recordStartedAt = nil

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
        guard let layer, pipActive != active else { return }
        if active {
            if layer.isPipActive {
                pipActive = true
                pipStarting = false
                return
            }
            guard !pipStarting else { return }
            pipStarting = true
            layer.isPipActive = true
            AppLog.shared.log("KSMEPlayer PiP 请求启动")
        } else {
            pipStarting = false
            layer.isPipActive = false
            pipActive = false
            AppLog.shared.log("KSMEPlayer PiP 关闭")
        }
        AppLog.shared.log("KSMEPlayer PiP \(active ? "开启" : "关闭")")
    }

    @MainActor
    private func installPictureInPictureObserversOnMain() {
        removePictureInPictureObserversOnMain()
        let center = NotificationCenter.default
        pipObservers.append(center.addObserver(
            forName: AVPictureInPictureController.didStartPictureInPictureNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self, Self.isOwnedPictureInPicture(notification, layer: self.layer) else { return }
                self.handlePictureInPictureStartOnMain()
            }
        })
        pipObservers.append(center.addObserver(
            forName: AVPictureInPictureController.didStopPictureInPictureNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self, Self.isOwnedPictureInPicture(notification, layer: self.layer) else { return }
                self.handlePictureInPictureStopOnMain()
            }
        })
        pipObservers.append(center.addObserver(
            forName: AVPictureInPictureController.failedToStartPictureInPictureNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self, Self.isOwnedPictureInPicture(notification, layer: self.layer) else { return }
                self.handlePictureInPictureFailureOnMain()
            }
        })
    }

    @MainActor
    private static func isOwnedPictureInPicture(_ notification: Notification, layer: KSPlayerLayer?) -> Bool {
        guard let controller = notification.object as? AVPictureInPictureController,
              let owned = layer?.player.pipController else { return false }
        return controller === owned
    }

    @MainActor
    private func removePictureInPictureObserversOnMain() {
        for token in pipObservers {
            NotificationCenter.default.removeObserver(token)
        }
        pipObservers.removeAll()
    }

    @MainActor
    private func handlePictureInPictureStartOnMain() {
        guard layer != nil else { return }
        pipActive = true
        pipStarting = false
        AppLog.shared.log("KSMEPlayer PiP 已启动")
        onPictureInPictureStarted?()
    }

    @MainActor
    private func handlePictureInPictureStopOnMain() {
        guard pipActive || pipStarting else { return }
        pipActive = false
        pipStarting = false
        AppLog.shared.log("KSMEPlayer PiP 已结束")
        onPictureInPictureStopped?()
    }

    @MainActor
    private func handlePictureInPictureFailureOnMain() {
        guard pipStarting || pipActive else { return }
        pipActive = false
        pipStarting = false
        let message = "画中画启动失败：请确认系统画中画权限后重试"
        AppLog.shared.log("KSMEPlayer \(message)")
        onPictureInPictureFailed?(message)
    }

    func startRecording(to url: URL) -> Bool {
        guard !isRecordingNow, layer?.player is KSMEPlayer else { return false }
        Task { @MainActor [weak self] in self?.startRecordingOnMain(url) }
        return true
    }

    @MainActor
    private func startRecordingOnMain(_ url: URL) {
        guard let player = layer?.player as? KSMEPlayer else { return }
        player.startRecord(url: url)
        recordURL = url
        recordStartedAt = Date()
        isRecordingNow = true
        AppLog.shared.log("KSMEPlayer 文件级录制开始 \(url.lastPathComponent)")
        startRecordPollingOnMain()
    }

    func stopRecording() {
        Task { @MainActor [weak self] in self?.stopRecordingOnMain() }
    }

    @MainActor
    private func stopRecordingOnMain() {
        guard let player = layer?.player as? KSMEPlayer, isRecordingNow else { return }
        player.stoptRecord()
        recordPoll?.cancel()
        recordPoll = nil
        if let url = recordURL {
            let started = recordStartedAt
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 800_000_000)
                self?.finishRecordingOnMain(url: url, startedAt: started, failure: nil)
            }
        }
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
    private func startRecordPollingOnMain() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRecordingNow, let url = self.recordURL else { return }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            if size > 0 { AppLog.shared.log("KSMEPlayer 录制文件 \(size) bytes") }
        }
        timer.resume()
        recordPoll = timer
    }

    @MainActor
    private func finishRecordingOnMain(url: URL, startedAt: Date?, failure: String?) {
        guard isRecordingNow else { return }
        isRecordingNow = false
        recordPoll?.cancel()
        recordPoll = nil
        let seconds = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        onRecordingFinish?(url, seconds, failure)
        AppLog.shared.log("KSMEPlayer 文件级录制结束 \(url.lastPathComponent) failure=\(failure ?? "-")")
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
