import AVFoundation
import AVKit
import Foundation
import MediaPlayer
import UIKit

/// 播放质量快照：只用于 AppLog 与调试面板，不参与播放控制。
struct PlaybackMetrics {
    var route: String = "-"
    var elapsed: Double = 0
    var connectMs: Int = 0
    var firstFrameMs: Int = 0
    var framesReceived: Int = 0
    var framesPresented: Int = 0
    var fps: Double = 0
    var kbps: Double = 0
    var bytesKB: Int = 0
    var droppedFrames: Int = 0
    var decodeErrors: Int = 0
    var decodeBadData: Int = 0
    var audioDecodeFails: Int = 0
    var retries: Int = 0
    var directDisplay: Bool = false
    var sessionRebuilds: Int = 0
    var waitingKeyframeSkips: Int = 0
}

/// 直播播放器 facade：原生直播统一由 KSMEPlayerAdapter 承载。
/// 负责路由启停、同址去重、音频会话、后台策略、Now Playing、录制回调与统一 PiP 接线。
final class LivePlayer: NSObject {
    enum State: String {
        case idle, connecting, playing, stalled, failed, closed
    }

    // MARK: 对外状态

    private(set) var state: State = .idle
    /// App 进入后台时因“保持后台播放”关闭且无 PiP 接管而停止。
    private(set) var stoppedByBackgroundPolicy = false
    var onState: ((State, String?) -> Void)?
    var onStats: ((Double, Int) -> Void)?
    var totalBytesReceived: Int { bytesReceived }
    var onSpeed: ((Double) -> Void)?
    var onPlaying: ((Bool) -> Void)?
    var onMetrics: ((PlaybackMetrics) -> Void)?
    var onFirstFrame: (() -> Void)?
    var onFirstFrameObserver: (() -> Void)?
    var onPictureInPictureStarted: ((UnifiedPictureInPictureController.StartMode) -> Void)?
    var onPictureInPictureFailed: ((String) -> Void)?
    var onPictureInPictureStopped: (() -> Void)?
    var onPictureInPictureRestore: ((UnifiedPictureInPictureController.StartMode) -> Void)?
    var onBackgroundStop: (() -> Void)?

    private(set) var elapsed: Double = 0
    private(set) var playbackTime: TimeInterval = 0
    private(set) var rawMediaClockTime: TimeInterval = 0
    private(set) var playbackTimeOrigin: TimeInterval = 0
    private var requestedPlaybackRate: Float = 1
    private var startedAt: Date?
    private(set) var paused = false

    var displayView = SBDisplayView()
    lazy var ksAdapter = KSMEPlayerAdapter()
    var pipManager: UnifiedPictureInPictureController?
    var currentGravity: AVLayerVideoGravity = .resizeAspect
    var currentURL: String?
    var nowPlayingTitle: String?

    /// KSME 录制完成后由适配器借这两个回调转发到页面原有通知逻辑。
    var recorder = NativeRecorder()
    var onRecordingResult: ((URL?, Double, String?) -> Void)?
    var lastSnapshot: UIImage?
    private(set) var pictureSize: CGSize = .zero
    var itemTag: String { String((currentURL ?? "").stableHash.prefix(8)) }
    var itemRoom: String {
        guard let u = currentURL, let last = URL(string: u)?.pathComponents.last,
              !last.isEmpty, last != "/" else { return "x" }
        let clean = last.filter { $0.isLetter || $0.isNumber }
        return clean.isEmpty ? "x" : String(clean.prefix(16))
    }

    // MARK: 内部状态

    private var running = false
    private var bytesReceived = 0
    private var connectStartedAt: Date?
    private var connectedAt: Date?
    private var currentRouteName = "-"
    private var suspended = false
    private var backgroundFinishTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundFinishFallback: DispatchWorkItem?

    private static let registryLock = NSLock()
    private static var registry: [String: WeakPlayer] = [:]
    private static let audioSessionLock = NSLock()
    private static var audioSessionUsers = 0
    private static var activePlayCount: [String: Int] = [:]
    private var registeredPlaybackURL: String?
    private var audioSessionHeld = false
    private var startSeq = 0
    private var stopSeq = 0

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    // MARK: 应用生命周期

    @objc private func appDidEnterBackground() {
        suspended = true
        protectFinishingRecordingInBackground()
        let keepPlayback = backgroundPlaybackEnabled()
        let keepRecording = backgroundRecordingEnabled()
        let wasRecording = isRecordingNow
        if !keepRecording {
            stopRecordingForBackground("后台继续录制关闭")
        }
        let keepPlaybackForPiP = isPictureInPictureActiveForBackground() || shouldExpectAutomaticPiP()
        if !keepPlayback && !keepPlaybackForPiP {
            AppLog.shared.log("保持后台播放关闭且无 PiP 接管：停止播放；正在录制已保存")
            disableNowPlaying()
            stop()
            stoppedByBackgroundPolicy = true
            onBackgroundStop?()
            return
        }
        if !keepRecording && wasRecording {
            AppLog.shared.log("后台继续录制关闭：录制已停止并保存；播放继续（\(keepPlayback ? "保持后台播放" : "PiP 接管")）")
        }
        refreshNowPlayingInfo()
    }

    private func protectFinishingRecordingInBackground() {
        guard !isRecordingNow, ksAdapter.hasFinishingActiveRecording else { return }
        beginBackgroundFinishTask()
        AppLog.shared.log("后台保护：录制正在落盘，等待写入器确认")
        let fallback = DispatchWorkItem { [weak self] in self?.finishBackgroundFinishTask() }
        backgroundFinishFallback?.cancel()
        backgroundFinishFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: fallback)
    }

    private func backgroundPlaybackEnabled() -> Bool {
        BackgroundPlaybackPolicy.keepPlaybackEnabled()
    }

    private func backgroundRecordingEnabled() -> Bool {
        BackgroundPlaybackPolicy.continueRecordingEnabled()
    }

    private func isPictureInPictureActiveForBackground() -> Bool {
        pipManager?.isActive == true
    }

    private func shouldExpectAutomaticPiP() -> Bool {
        let d = UserDefaults.standard
        let auto = d.object(forKey: "backgroundAutoPiP") == nil ? false : d.bool(forKey: "backgroundAutoPiP")
        guard auto, pipSupported else { return false }
        return pipManager?.hasController == true
    }

    private func beginBackgroundFinishTask() {
        guard backgroundFinishTask == .invalid else { return }
        backgroundFinishTask = UIApplication.shared.beginBackgroundTask(withName: "MyPlayer-FinishRecording") { [weak self] in
            DispatchQueue.main.async { self?.finishBackgroundFinishTask() }
        }
    }

    private func finishBackgroundFinishTask() {
        backgroundFinishFallback?.cancel()
        backgroundFinishFallback = nil
        let task = backgroundFinishTask
        guard task != .invalid else { return }
        backgroundFinishTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    private func stopRecordingForBackground(_ reason: String) {
        guard isRecordingNow else { return }
        beginBackgroundFinishTask()
        AppLog.shared.log("\(reason)：停止录制并保存")
        stopRecording()
        let fallback = DispatchWorkItem { [weak self] in self?.finishBackgroundFinishTask() }
        backgroundFinishFallback?.cancel()
        backgroundFinishFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: fallback)
    }

    func handlePictureInPictureStartedForBackgroundPolicy() {
        guard !backgroundRecordingEnabled(), isRecordingNow else { return }
        stopRecordingForBackground("后台继续录制关闭（PiP 接管）")
    }

    @objc private func appDidBecomeActive() {
        suspended = false
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        ksAdapter.stop()
        unregisterActivePlayback()
        releaseAudioSessionForInstance()
        finishBackgroundFinishTask()
        AppLog.shared.log("播放器已销毁")
    }

    // MARK: 显示目标切换（矩阵 ↔ 单播）

    func bindDisplayView(_ view: SBDisplayView) {
        guard view !== displayView else { return }
        displayView = view
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.ksAdapter.bindDisplayView(view)
            self.ksAdapter.applyFillMode(self.currentGravity)
            if self.pipManager != nil { _ = self.preparePictureInPicture() }
        }
    }

    // MARK: 同址去重 / 启停

    private final class WeakPlayer {
        weak var value: LivePlayer?
        init(_ v: LivePlayer) { value = v }
    }

    static func isPlaying(url: String) -> Bool {
        registryLock.lock()
        let n = activePlayCount[url] ?? 0
        registryLock.unlock()
        return n > 0
    }

    private static func preemptOtherPlayer(urlString: String, keep: LivePlayer) {
        registryLock.lock()
        let other = registry[urlString]?.value
        if let other = other, other !== keep {
            registryLock.unlock()
            AppLog.shared.log("同址已有连接，先停掉旧实例")
            other.stop()
            registryLock.lock()
        }
        registry[urlString] = WeakPlayer(keep)
        registryLock.unlock()
    }

    func start(url: URL) {
        startSeq += 1
        AppLog.shared.log("start 第\(startSeq)次")
        stop()
        stoppedByBackgroundPolicy = false
        guard StreamRouting.isNativeLive(url.absoluteString) else {
            let message = "直播仅支持 RTMP／RTMPS／HTTP-FLV 原生源"
            AppLog.shared.log(message + "：" + url.absoluteString.stableHash)
            setState(.failed, message)
            return
        }
        startKSME(url: url)
    }

    private func startKSME(url: URL) {
        resetForNewStream()
        running = true
        startedAt = Date()
        elapsed = 0
        playbackTime = 0
        rawMediaClockTime = 0
        playbackTimeOrigin = 0
        currentURL = url.absoluteString
        currentRouteName = StreamRouting.route(for: url.absoluteString).logName
        CoverFetcher.shared.cancel(url.absoluteString)
        bytesReceived = 0
        displayView.reset()
        attachRecorderCallbacks()
        acquireAudioSessionForInstance()
        setState(.connecting, nil)
        LivePlayer.preemptOtherPlayer(urlString: url.absoluteString, keep: self)
        registerActivePlayback(url.absoluteString)
        configureKSAdapter()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.ksAdapter.start(url: url, host: self.displayView, route: self.currentRouteName)
        }
    }

    private func configureKSAdapter() {
        ksAdapter.playbackRate = requestedPlaybackRate
        ksAdapter.onState = { [weak self] s, d in self?.setState(s, d) }
        ksAdapter.onStats = { [weak self] fps, bytes in
            guard let self else { return }
            self.bytesReceived = bytes
            if let started = self.startedAt { self.elapsed = Date().timeIntervalSince(started) }
            self.onStats?(fps, bytes)
        }
        ksAdapter.onSpeed = { [weak self] kbps in self?.onSpeed?(kbps) }
        ksAdapter.onPlaybackTime = { [weak self] t in self?.playbackTime = t }
        ksAdapter.onClockDiagnostics = { [weak self] raw, origin, relative in
            guard let self else { return }
            self.rawMediaClockTime = raw
            self.playbackTimeOrigin = origin
            self.playbackTime = relative
        }
        ksAdapter.onMetrics = { [weak self] metrics in
            DispatchQueue.main.async { self?.onMetrics?(metrics) }
        }
        ksAdapter.onPlaying = { [weak self] playing in self?.onPlaying?(playing) }
        ksAdapter.onThumbnail = { [weak self] image in
            self?.lastSnapshot = image
            if self?.pictureSize == .zero { self?.pictureSize = image.size }
        }
        ksAdapter.onFirstFrame = { [weak self] in
            DispatchQueue.main.async {
                self?.onFirstFrame?()
                self?.onFirstFrameObserver?()
            }
        }
        ksAdapter.onRecordingFinish = { [weak self] url, seconds, failure in
            guard let self else { return }
            self.finishBackgroundFinishTask()
            self.recorder.onFinish?(url, seconds, failure)
            self.onRecordingResult?(url, seconds, failure)
        }
        ksAdapter.onPictureInPictureDisplayLayerChanged = { [weak self] in
            self?.pictureInPictureDisplayLayerDidChange()
        }
        ksAdapter.onPictureInPicturePlaybackReady = { [weak self] in
            self?.synchronizePictureInPictureAutomaticStart()
        }
        ksAdapter.onApplicationWillResignActive = { [weak self] in
            self?.pictureInPictureWillResignActive()
        }
    }

    // MARK: KSME 后端桥接（供 LivePlayerCapture 调用）

    var ksIsRecordingNow: Bool { ksAdapter.isRecordingNow }
    var ksIsRecordingFinishing: Bool { ksAdapter.hasFinishingActiveRecording }

    @discardableResult
    func ksStartRecording(to url: URL) -> Bool { ksAdapter.startRecording(to: url) }
    func ksStopRecording() { ksAdapter.stopRecording() }
    func ksSetVolume(_ volume: Float) { ksAdapter.setVolume(volume) }
    func ksApplyFillMode(_ gravity: AVLayerVideoGravity) { ksAdapter.applyFillMode(gravity) }

    func resumePlaybackAfterPictureInPicture() {
        ksAdapter.pictureInPictureSetPlaying(true)
    }

    func completePictureInPictureRestore(_ resumed: Bool) {
        pipManager?.completeRestore(resumed)
    }

    /// 同一播放器切源 / 重连启动前清掉上一路的状态，避免旧画面、旧计时、旧截图串味。
    private func resetForNewStream() {
        paused = false
        connectStartedAt = Date()
        connectedAt = nil
        lastSnapshot = nil
        pictureSize = .zero
    }

    private func registerActivePlayback(_ urlString: String) {
        LivePlayer.registryLock.lock()
        registeredPlaybackURL = urlString
        LivePlayer.activePlayCount[urlString, default: 0] += 1
        if LivePlayer.registry[urlString]?.value == nil {
            LivePlayer.registry[urlString] = WeakPlayer(self)
        }
        LivePlayer.registryLock.unlock()
    }

    private func unregisterActivePlayback() {
        LivePlayer.registryLock.lock()
        if let urlString = registeredPlaybackURL {
            if let n = LivePlayer.activePlayCount[urlString], n > 1 {
                LivePlayer.activePlayCount[urlString] = n - 1
            } else {
                LivePlayer.activePlayCount.removeValue(forKey: urlString)
                if LivePlayer.registry[urlString]?.value === self {
                    LivePlayer.registry.removeValue(forKey: urlString)
                }
            }
        }
        registeredPlaybackURL = nil
        LivePlayer.registryLock.unlock()
    }

    private func acquireAudioSessionForInstance() {
        LivePlayer.audioSessionLock.lock()
        if !audioSessionHeld {
            if LivePlayer.audioSessionUsers == 0 {
                let s = AVAudioSession.sharedInstance()
                try? s.setCategory(.playback, mode: .moviePlayback,
                                   options: [.allowAirPlay, .allowBluetoothHFP])
                try? s.setActive(true)
            }
            LivePlayer.audioSessionUsers += 1
            audioSessionHeld = true
        }
        LivePlayer.audioSessionLock.unlock()
    }

    private func releaseAudioSessionForInstance() {
        LivePlayer.audioSessionLock.lock()
        if audioSessionHeld {
            audioSessionHeld = false
            LivePlayer.audioSessionUsers -= 1
            if LivePlayer.audioSessionUsers <= 0 {
                LivePlayer.audioSessionUsers = 0
                try? AVAudioSession.sharedInstance().setActive(
                    false, options: [.notifyOthersOnDeactivation])
            }
        }
        LivePlayer.audioSessionLock.unlock()
    }

    /// 播放中直接切换播放源（不重建页面）。
    func switchTo(_ urlString: String) {
        guard let u = URL(string: urlString) else { return }
        start(url: u)
    }

    func stop() {
        stopSeq += 1
        AppLog.shared.log("stop 第\(stopSeq)次")
        if let manager = pipManager {
            manager.stop()
            if !manager.isActive { pipManager = nil }
        }
        ksAdapter.stop()
        running = false
        unregisterActivePlayback()
        releaseAudioSessionForInstance()
        displayView.reset()
        setState(.idle, nil)
    }

    // MARK: 暂停 / 倍速

    func togglePlay() {
        paused.toggle()
        refreshNowPlayingInfo()
        Task { @MainActor [weak self] in self?.ksAdapter.setPaused(self?.paused ?? false) }
        AppLog.shared.log(paused ? "暂停" : "继续")
    }

    func seekBy(_ seconds: Double) {
        AppLog.shared.log("直播不支持进度调节（\(seconds) 秒）")
    }

    func setRate(_ r: Float) {
        let clamped = min(2.0, max(0.5, r))
        requestedPlaybackRate = clamped
        ksAdapter.setPlaybackRate(clamped)
        AppLog.shared.log("直播倍速 \(clamped)x")
    }

    private func setState(_ s: State, _ detail: String?) {
        state = s
        AppLog.shared.log("状态 \(s.rawValue)" + (detail.map { "：\($0)" } ?? ""))
        if s == .playing { onPlaying?(true) }
        if s == .failed || s == .closed { onPlaying?(false) }
        DispatchQueue.main.async { [weak self] in self?.onState?(s, detail) }
    }

    // MARK: 录制页面回调

    private func attachRecorderCallbacks() {
        let seg = recorder
        seg.onFinish = { url, seconds, failure in
            DispatchQueue.main.async {
                HUD.shared.hideLoading()
                if let u = url, failure == nil {
                    let visible = "录制已保存：\(Int(seconds)) 秒"
                    AppLog.shared.log(String(format: "录制完成：%.1f 秒，已保存 %@", seconds, u.lastPathComponent))
                    StreamStore.shared.presentFeedback(visible)
                    HUD.shared.show(visible, seconds: 3)
                    if UIApplication.shared.applicationState != .active {
                        Notifier.requestIfNeeded()
                        if CaptureStore.shared.isHidden(u) {
                            Notifier.post(title: "媒体已保存", body: "内容已保存到隐藏录像")
                        } else {
                            Notifier.post(title: "录像已保存",
                                          body: String(format: "%.0f 秒 · %@", seconds, u.lastPathComponent))
                        }
                    }
                } else {
                    let detail = failure ?? "没有写出数据，请检查存储空间后重试"
                    let visible = "录制失败：\(detail)"
                    AppLog.shared.log(visible)
                    StreamStore.shared.presentFeedback(visible)
                    HUD.shared.show(visible, seconds: 3)
                    if UIApplication.shared.applicationState != .active {
                        Notifier.requestIfNeeded()
                        Notifier.post(title: "录像保存失败", body: detail)
                    }
                }
            }
        }
        seg.onError = { msg in
            let visible = "录制失败：\(msg)"
            DispatchQueue.main.async {
                HUD.shared.hideLoading()
                AppLog.shared.log(visible)
                StreamStore.shared.presentFeedback(visible)
                HUD.shared.show(visible, seconds: 3)
                if UIApplication.shared.applicationState != .active {
                    Notifier.requestIfNeeded()
                    Notifier.post(title: "录像保存失败", body: msg)
                }
            }
        }
    }
}

/// 承载 AVSampleBufferDisplayLayer 的显示视图（KSME 的 MetalPlayView 宿主）。
final class SBDisplayView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        common()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        common()
    }

    private func common() {
        backgroundColor = .black
        (layer as? AVSampleBufferDisplayLayer)?.videoGravity = .resizeAspect
    }

    func reset() {
        (layer as? AVSampleBufferDisplayLayer)?.flush()
    }
}
