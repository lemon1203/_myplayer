import Foundation
import AVFoundation
import VideoToolbox
import CoreMedia
import UIKit
import AVKit
import QuartzCore
import AudioToolbox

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
    /// 坏数据丢帧累计（-12909 等，只增不清；与会被清零的 decodeErrors 区分）
    var decodeBadData: Int = 0
    var audioDecodeFails: Int = 0
    var retries: Int = 0
    var directDisplay: Bool = false
    /// 解码会话重建次数（含参数集变化 / 会话失效 / 尺寸变化），只增不清
    var sessionRebuilds: Int = 0
    /// 因非关键帧被跳过（尚未等到 IDR）的帧数
    var waitingKeyframeSkips: Int = 0
}

/// 原生内核播放器：
///   RTMP/FLV 拉流 → H.264/AAC 解析 → 压缩帧与 PCM 带流时间戳（PTS = DTS + CTS）直接入队
///   → AVSampleBufferDisplayLayer + AVSampleBufferAudioRenderer，由 AVSampleBufferRenderSynchronizer
///     按同一条流时间线统一驱动（音画同步、节奏都交给系统）。
///   另有 VTDecompressionSession 只负责为封面 / 截图 / 录制提供像素。
final class LivePlayer: NSObject {

    enum State: String {
        case idle, connecting, playing, stalled, failed, closed
    }

    // MARK: 对外状态

    private(set) var state: State = .idle
    var onState: ((State, String?) -> Void)?
    var onStats: ((Double, Int) -> Void)?      // fps、累计字节
    /// 累计收到的字节数（矩阵算总流量用）
    var totalBytesReceived: Int { bytesReceived }
    var onSpeed: ((Double) -> Void)?           // 实时网速 KB/s
    var onPlaying: ((Bool) -> Void)?
    var onMetrics: ((PlaybackMetrics) -> Void)?

    /// 原生内核只做直播
    private(set) var isLive = true
    private(set) var elapsed: Double = 0
    private var startedAt: Date?
    var isLiveStream: Bool { isLive }
    var elapsedSeconds: Double { elapsed }
    private(set) var paused = false

    /// 当前上屏目标。矩阵格与单播页各自持有 displayView，进入/退出单播时切换绑定，
    /// 避免同一个 UIView 在两个视图层级间转移导致 returns 后显示空白/尺寸错乱。
    var displayView = SBDisplayView()
    /// 当前画面填充方式，bindDisplayView 后需要重新应用到新 layer。
    var currentGravity: AVLayerVideoGravity = .resizeAspect

    // MARK: 内部状态

    private var client: RTMPClient?
    private var flvClient: FLVClient?
    private var running = false
    private var bytesReceived = 0
    private var bytesAtLastTick = 0
    private var framesDecoded = 0
    private var lastFpsAt = Date()
    private var connectStartedAt: Date?
    private var connectedAt: Date?
    private var firstFrameAt: Date?
    private var lastMetricsLogAt = Date()
    private var videoFramesReceived = 0
    private var currentRouteName = "-"

    // 视频
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var nalLengthSize = 4
    private var lastVideoAt: Date?
    private var firstDecodeLogged = false
    private var decodeErrors = 0
    /// 自上次成功出图以来，VT 返回的坏数据（-12909 等）帧数；只丢帧不重建，成功出图即清零
    private var decodeBadData = 0
    /// 坏数据丢帧累计（只增不清，进指标，避免 decodeErrors 被清零后误导）
    private var decodeDroppedTotal = 0
    /// 会话连续失效次数（用于重建节流）
    private var sessionFailureStreak = 0
    /// 最近一次重建解码会话的时间，防止风暴
    private var lastSessionRebuildAt = Date.distantPast
    /// 会话重建次数（进指标）
    private var sessionRebuilds = 0
    /// 新建 / 重建 / flush 后必须等到关键帧才喂解码器（等价 avcodec_flush_buffers 后的语义）
    private var waitingForKeyframe = true
    /// 等待关键帧期间跳过的非 IDR 帧数（进指标）
    private var waitingKeyframeSkips = 0
    private var audioDecodeFails = 0
    private var lastPixelSize: CGSize = .zero
    private let videoQueue = DispatchQueue(label: "liveplayer.video")
    private let videoQueueKey = DispatchSpecificKey<Bool>()

    // 音画同步（参考 Apple AVSampleBufferRenderSynchronizer 文档 / KSPlayer AudioRendererPlayer / iPlayer PXFPManager）：
    //   显示层与音频渲染器挂在同一个系统同步器下，样本时间戳直接用流自己的 PTS/DTS（毫秒），
    //   起播与跳积压只做 setRate(_:time:)；不再有任何自己算的偏移、加减或主机时刻换算。
    private let renderSynchronizer = AVSampleBufferRenderSynchronizer()
    private let audioRenderer = AVSampleBufferAudioRenderer()
    /// 当前挂在同步器上的显示层（换绑显示视图时先摘掉旧的）
    private var attachedLayer: AVSampleBufferDisplayLayer?
    /// 渲染器就绪回调与 PCM 队列共用的串行队列
    private let audioPumpQueue = DispatchQueue(label: "liveplayer.audio.pump", qos: .userInteractive)
    /// 保护 anchorPtsMs / audioGateOpen / audioPending / audioPumpScheduled（主线程与 audioPumpQueue 共用）
    private let playoutLock = NSLock()
    /// 当前起播的流时间（毫秒）：PTS 早于它的音视频样本都是旧积压，丢弃
    private var anchorPtsMs: Int64 = Int64.min
    private var audioGateOpen = false
    private var audioPending: [AudioChunk] = []
    private var audioPumpScheduled = false
    private struct AudioChunk {
        let sb: CMSampleBuffer
        let ptsMs: Int64
        let durMs: Double
    }
    private var audioEnqueued = 0
    private var audioDroppedGate = 0
    /// 待入队队列超过上限被淘汰的最老包数（与"未就绪丢弃"分开计数）
    private var audioTrimmed = 0
    private var audioDroppedStale = 0
    private var audioEnqueueFails = 0
    private var audioStatAt: Double = 0
    /// 最近一次建样本的帧数 / 时长(ms) / 采样率 / 声道 / 交错（只进日志，用于核对渲染器消耗速度）
    private var audioLastFrames = 0
    private var audioLastDurMs = 0.0
    private var audioLastRate = 0.0
    private var audioLastCh = 0
    private var audioLastInterleaved = false
    /// 已收到的最新视频 PTS（流时间毫秒）= 实时边缘
    private var liveEdgePtsMs: Int64 = Int64.min
    private var playoutStarted = false
    /// 预填阶段：同步器时间已设到关键帧 PTS 但 rate=0，音频泵把 PCM 先灌进渲染器，够了再起表
    private var prefilling = false
    private var prefillTimer: DispatchWorkItem?
    /// 本次预填已灌进渲染器的包数（渲染器在 rate=0 时收满会变 not ready，据此判断可以起表）
    private var prefillEnqueued = 0
    private var directStarts = 0
    private var directJumps = 0
    /// 关键帧落后实时超过这个值才判定为积压、跳到实时（服务器起播灌入 / 长时间卡顿后的堆积）
    private let directMaxBehindMs: Double = 2000.0

    // 音频（AAC → AVAudioConverter 解成 PCM → CMSampleBuffer → AVSampleBufferAudioRenderer）
    private var converter: AVAudioConverter?
    private var aacInputFormat: AVAudioFormat?
    private var pcmFormat: AVAudioFormat?
    private var pcmFormatDescription: CMFormatDescription?
    private var sampleRate: Double = 44100
    private var channels: UInt32 = 1
    /// 无音轨时的静音保活（独立 AVAudioEngine，不参与同步器）
    private var silentEngine: AVAudioEngine?
    private var silentNode: AVAudioPlayerNode?

    // 录制 / 截图 / 画中画（扩展文件会用到，必须是存储属性）
    var recorder = NativeRecorder()
    private(set) var lastPixel: CVPixelBuffer?
    /// 解码当场生成的快照，避免截图时 VT 缓冲已被复用导致画面错乱
    var lastSnapshot: UIImage?
    private(set) var pictureSize: CGSize = .zero
    var recordURL: URL?
    /// 当前流的短哈希，用于把截图/录像归到条目上
    var itemTag: String { String((currentURL ?? "").stableHash.prefix(8)) }
    /// 当前流的房间号（URL path 末段），固化进录像文件名，删链接后仍能区分
    var itemRoom: String {
        guard let u = currentURL, let last = URL(string: u)?.pathComponents.last,
              !last.isEmpty, last != "/" else { return "x" }
        // 只保留数字/字母，去掉特殊字符避免污染文件名
        let clean = last.filter { $0.isLetter || $0.isNumber }
        return clean.isEmpty ? "x" : String(clean.prefix(16))
    }
    var recordStartedAt: Date?
    var pipController: AVPictureInPictureController?
    var pipDelegate: NSObject?
    var currentAudioFormat: AVAudioFormat? { pcmFormat }
    var audioMixerVolume: ((Float) -> Void)?

    // 看门狗
    private var watchdog: DispatchSourceTimer?
    // 自动重连（照 FFmpeg reconnect 语义）
    private var retryCount = 0
    private var retryTask: DispatchWorkItem?
    private static let maxRetries = 6
    // 积压丢帧计数（照 ffplay -framedrop）
    private var droppedFrames = 0
    // 上一次的 avcC，用于参数去重（HaishinKit 的做法：参数没变不重建会话）
    private var lastAvcC: Data?
    var currentURL: String?      // 矩阵用它判断某个链接是否已在播放
    private var coverPending = false
    private var presentedCount = 0
    /// 主显示通道：压缩帧直投 AVSampleBufferDisplayLayer，由系统解码并按同步器时间显示。
    /// 以下直投状态只在主线程读写（enqueueDirect 把帧投递到主线程后再入队）。
    private var useDirectDisplay = true
    private var directPending: [DirectFrame] = []
    /// 图层刚建立 / 重置 / 失败后必须先等到关键帧才能喂
    private var directWaitingKey = true
    private var directDelivered = 0
    private var directSkipped = 0
    private var directRecoveries = 0
    private var directEnqueueFails = 0
    private var directLateFrames = 0
    private var directDrainScheduled = false
    private var directGeneration = 0
    private var directStatAt: Double = 0

    /// 一帧待直投的压缩数据（解码顺序）
    private struct DirectFrame {
        let dtsMs: Int64
        let ptsMs: Int64
        let key: Bool
        let payload: Data
        let format: CMVideoFormatDescription
    }
    private var playStartedAt: Date?
    /// 是否已试过"token 挂 app 上"这种连法
    private var triedQueryApp = false
    /// 是否允许抓封面（由界面按"自动更新封面 / 是否已有自定义封面"设置）
    var allowCoverCapture = true

    // MARK: 初始化

    /// 后台挂起标志：后台期间暂停断流检测，回前台 flush 显示层恢复
    private var suspended = false

    override init() {
        super.init()
        videoQueue.setSpecific(key: videoQueueKey, value: true)
        // 音频渲染器挂到同步器；起播由 startPlayout 先预填、够了再 setRate（KSPlayer play() 的足够缓存分支）
        renderSynchronizer.addRenderer(audioRenderer)
        if #available(iOS 14.5, *) {
            renderSynchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        }
        audioMixerVolume = { [weak self] v in self?.audioRenderer.volume = v }
        DispatchQueue.main.async { [weak self] in self?.attachDisplayLayer() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func appDidEnterBackground() {
        suspended = true
        // 后台录播开关（bgRecord，默认关）：关闭时切后台立即停止录制并保存，
        // App 有 audio 后台模式，finishWriting 的异步落盘会在后台完成。
        let bg = UserDefaults.standard.object(forKey: "bgRecord") == nil
            ? false : UserDefaults.standard.bool(forKey: "bgRecord")
        if !bg, recorder.isRecording {
            AppLog.shared.log("后台录播关闭：切后台，停止录制并保存")
            recorder.stop()
            recordStartedAt = nil
            AppLog.shared.log("已切后台，等待录像落盘结果")
        }
    }

    @objc private func appDidBecomeActive() {
        suspended = false
        guard running else { return }
        // 回前台：同步器按实时位置重新起播（清掉积压、从下一个关键帧锚定）；VT 会话重建继续供像素。
        AppLog.shared.log("后台返回：复位排期 + 重建 VT 会话")
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.createSession(reason: "后台返回")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.resetDirectPlayout(reason: "回前台")
            // 只有连接真断了才重连（那时流本身没了，没法无缝）
            if self.state == .closed || self.state == .failed,
               let u = URL(string: self.currentURL ?? "") {
                AppLog.shared.log("后台返回：连接已断，重新拉流")
                self.start(url: u)
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        unregisterActivePlayback()
        releaseAudioSessionForInstance()
        watchdog?.cancel()
        watchdog = nil
        stopDirectPlayout()
        client?.onEvent = nil
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        flvClient?.onEvent = nil
        flvClient?.stop()
        flvClient = nil
        client?.stop()
        client = nil
        converter = nil
        aacInputFormat = nil

        let existing = session
        let work: () -> Void = {
            if let s = existing { VTDecompressionSessionInvalidate(s) }
        }
        if DispatchQueue.getSpecific(key: videoQueueKey) != nil {
            work()
        } else {
            videoQueue.sync(execute: work)
        }
        AppLog.shared.log("播放器已销毁，连接已释放")
    }

    // MARK: 显示目标切换（矩阵 ↔ 单播）

    /// 把解码结果的上屏目标切到指定视图；切换后 flush 一次让新层立即接收帧
    func bindDisplayView(_ view: SBDisplayView) {
        guard view !== displayView else { return }
        displayView = view
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.resetDirectPlayout(reason: "切换显示层")
            // PiP 若已存在，重新绑定新的显示层，否则 PiP 继续喂旧 layer
            if self.pipController != nil { _ = self.preparePictureInPicture() }
        }
    }

    // MARK: 生命周期

    // MARK: 同址去重

    private static let registryLock = NSLock()
    private static var registry: [String: WeakPlayer] = [:]

    private static let audioSessionLock = NSLock()
    private static var audioSessionUsers = 0
    /// 退页自动画中画期间强持有播放器，避免 SwiftUI 页面释放后 PiP 一起消失。
    static var pipRetainedPlayer: LivePlayer?

    /// 当前正在播放的 URL（含计数）；CoverFetcher 抓封面时跳过，避免与播放抢同一 token
    private static var activePlayCount: [String: Int] = [:]
    private var registeredPlaybackURL: String?
    private var audioSessionHeld = false

    static func isPlaying(url: String) -> Bool {
        registryLock.lock()
        let n = activePlayCount[url] ?? 0
        registryLock.unlock()
        return n > 0
    }

    private final class WeakPlayer {
        weak var value: LivePlayer?
        init(_ v: LivePlayer) { value = v }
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

    private static var startSeq = 0
    private static var stopSeq = 0

    func start(url: URL) {
        LivePlayer.startSeq += 1
        AppLog.shared.log("start 第\(LivePlayer.startSeq)次")
        stop()
        resetForNewStream()
        running = true
        startedAt = Date()
        elapsed = 0
        currentURL = url.absoluteString
        currentRouteName = StreamRouting.route(for: url.absoluteString).logName
        // 停止对该 URL 的后台抓封面，避免两条 RTMP 连接抢同一 token
        CoverFetcher.shared.cancel(url.absoluteString)
        coverPending = true
        bytesReceived = 0
        bytesAtLastTick = 0
        framesDecoded = 0
        lastFpsAt = Date()
        displayView.reset()
        installRecorderLogging()
        acquireAudioSessionForInstance()
        setState(.connecting, nil)

        startWatchdog()

        // 同一个地址只保留一条连接：先让同址的旧实例退场，
        // 否则两条连接抢同一 token，服务端会关掉其中一条
        LivePlayer.preemptOtherPlayer(urlString: url.absoluteString, keep: self)

        registerActivePlayback(url.absoluteString)

        connectOnly(url)
    }

    /// 同一播放器切源 / 重连启动前清掉上一路流的状态，避免旧画面、旧计时、旧音频格式串味。
    private func resetForNewStream() {
        paused = false
        connectStartedAt = Date()
        connectedAt = nil
        firstFrameAt = nil
        lastMetricsLogAt = Date()
        videoFramesReceived = 0
        playStartedAt = nil
        presentedCount = 0
        useDirectDisplay = true
        resetDirectPlayout(reason: "新流")
        droppedFrames = 0
        audioDecodeFails = 0
        decodeErrors = 0
        decodeBadData = 0
        decodeDroppedTotal = 0
        sessionFailureStreak = 0
        lastSessionRebuildAt = Date.distantPast
        sessionRebuilds = 0
        waitingForKeyframe = true
        waitingKeyframeSkips = 0
        lastVideoAt = nil
        lastSnapshot = nil
        lastPixel = nil
        pictureSize = .zero
        triedQueryApp = false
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

    /// 只建立连接（不重置播放状态），首次开播和自动重连共用
    private func connectOnly(_ url: URL) {
        if StreamRouting.isHTTPFLV(url.absoluteString) {
            // HTTP-FLV：流式拉流 + FLV tag 解封装，复用同一套 ingest/解码链
            let f = FLVClient(url: url)
            f.onEvent = { [weak self] e in self?.handle(e) }
            flvClient = f
            f.start()
        } else {
            let c = RTMPClient(url: url)
            c.appIncludesQuery = triedQueryApp
            c.onEvent = { [weak self] e in self?.handle(e) }
            client = c
            c.start()
        }
    }

    // MARK: 自动重连（指数退避 1→2→4→8→16→30 秒）

    /// 断流后按指数退避重连；重连期间保留最后一帧，不黑屏
    private func startReconnect() {
        guard running, retryTask == nil else { return }
        retryCount += 1
        guard retryCount <= LivePlayer.maxRetries else {
            running = false
            stopRecordingAndSave("重连失败")
            unregisterActivePlayback()
            releaseAudioSessionForInstance()
            setState(.closed, "重连 \(LivePlayer.maxRetries) 次均失败：请检查网络或地址是否有效，然后点“重连”重试")
            return
        }
        let delay = min(pow(2.0, Double(retryCount - 1)), 30)
        AppLog.shared.log("第 \(retryCount) 次重连，\(Int(delay)) 秒后")
        setState(.connecting, "\(Int(delay)) 秒后重连（第 \(retryCount) 次）")

        // 先清掉旧连接，避免两条连接抢 token
        client?.onEvent = nil
        client?.stop()
        client = nil
        flvClient?.onEvent = nil
        flvClient?.stop()
        flvClient = nil

        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.running,
                  let s = self.currentURL, let u = URL(string: s) else { return }
            self.retryTask = nil
            // 给本次重连 12 秒窗口：收到视频会刷新，收不到就由 watchdog 触发下一次
            self.lastVideoAt = Date()
            self.connectOnly(u)
        }
        retryTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    /// 收到数据后清零重试计数
    private func resetRetry() {
        if retryCount != 0 { AppLog.shared.log("连接恢复，重试计数归零") }
        retryCount = 0
        retryTask?.cancel()
        retryTask = nil
    }

    /// 播放中直接切换播放源（不重建页面）
    func switchTo(_ urlString: String) {
        triedQueryApp = false
        guard let u = URL(string: urlString) else { return }
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        client?.onEvent = nil      // 断开回调，避免旧连接报 closed 影响新连接
        flvClient?.onEvent = nil
        flvClient?.stop()
        flvClient = nil
        client?.stop()
        client = nil
        running = false
        if recorder.isRecording { recorder.stop() }
        recordStartedAt = nil
        teardownVideo()
        teardownAudio()
        displayView.reset()
        start(url: u)
    }

    func stop() {
        LivePlayer.stopSeq += 1
        AppLog.shared.log("stop 第\(LivePlayer.stopSeq)次")
        running = false
        unregisterActivePlayback()
        releaseAudioSessionForInstance()
        watchdog?.cancel()
        watchdog = nil
        stopDirectPlayout()
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        client?.onEvent = nil
        flvClient?.onEvent = nil
        flvClient?.stop()
        flvClient = nil
        client?.stop()
        client = nil
        if recorder.isRecording { recorder.stop() }
        recordStartedAt = nil
        if LivePlayer.pipRetainedPlayer !== self {
            pipController?.stopPictureInPicture()
            pipController = nil
        }
        teardownVideo()
        teardownAudio()
        displayView.reset()
        setState(.idle, nil)
    }

    // MARK: 暂停 / 倍速

    /// 暂停 = 同步器速率置 0（画面停在最后一帧、音频停止）；继续 = 从实时位置的下一个关键帧重新起播
    func togglePlay() {
        paused.toggle()
        let nowPaused = paused
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if nowPaused {
                self.prefillTimer?.cancel()
                self.prefillTimer = nil
                self.renderSynchronizer.setRate(0, time: .invalid)
                self.playoutLock.lock()
                self.audioGateOpen = false
                self.audioPumpScheduled = false
                self.playoutLock.unlock()
                self.audioRenderer.stopRequestingMediaData()
            } else if self.playoutStarted || self.prefilling {
                // 继续：暂停期间帧被丢弃、参考链断了，从下一个关键帧重新预填、起表
                self.prefillTimer?.cancel()
                self.prefillTimer = nil
                self.directWaitingKey = true
                self.playoutStarted = false
                self.audioRenderer.stopRequestingMediaData()
                self.audioRenderer.flush()
                self.renderSynchronizer.setRate(0, time: .zero)
                self.playoutLock.lock()
                self.audioGateOpen = false
                self.anchorPtsMs = Int64.min
                self.audioPending.removeAll()
                self.audioPumpScheduled = false
                self.prefilling = false
                self.playoutLock.unlock()
            }
        }
        AppLog.shared.log(paused ? "暂停" : "继续")
    }

    /// 直播没有可拖动的时间轴；点播走 AVPlayer 那一路
    func seekBy(_ seconds: Double) {
        AppLog.shared.log("直播不支持进度调节（\(seconds) 秒）")
    }

    /// 倍速对直播无意义（按到达渲染），这里只记录，界面会把它置灰
    func setRate(_ r: Float) {
        AppLog.shared.log("直播流不支持倍速（\(r)x）")
    }

    // MARK: 事件

    private func handle(_ e: RTMPClient.Event) {
        switch e {
        case .connected:
            // 连接 / 协商阶段只保留界面转圈，不再向用户显示「已连接，协商中」这类技术文案。
            if connectedAt == nil {
                connectedAt = Date()
                let ms = connectStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
                AppLog.shared.log("连接阶段耗时 \(ms) ms route=\(currentRouteName)")
            }
            setState(.connecting, nil)

        case .status(let s):
            let low = s.lowercased()
            if low.contains("started") || low.contains("play") {
                if playStartedAt == nil { playStartedAt = Date() }
                setState(.playing, nil)
            }

        case .metadata:
            break

        case .video(let bytes, let timestamp):
            bytesReceived += bytes.count
            videoFramesReceived += 1
            lastVideoAt = Date()
            resetRetry()
            if firstFrameAt == nil {
                firstFrameAt = Date()
                let ms = connectStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
                AppLog.shared.log("首帧耗时 \(ms) ms route=\(currentRouteName)")
            }
            // onStatus 没来时靠第一帧推进到 playing，避免界面一直转圈
            if state != .playing {
                if playStartedAt == nil { playStartedAt = Date() }
                setState(.playing, nil)
            }
            ingestVideo(bytes, timestamp: timestamp)

        case .audio(let bytes, let timestamp):
            bytesReceived += bytes.count
            ingestAudio(bytes, timestamp: timestamp)

        case .failed(let msg):
            running = false
            stopRecordingAndSave("播放失败")
            unregisterActivePlayback()
            releaseAudioSessionForInstance()
            setState(.failed, msg)
            AppLog.shared.post("播放失败：\(msg)")

        case .closed:
            guard running else { return }
            // 服务端关闭连接 / 链接失效：先把录像落盘，再报断开
            stopRecordingAndSave("连接已断开")
            setState(.closed, "连接已断开，请检查地址后点重连重试")
        }

        let now = Date()
        if now.timeIntervalSince(lastFpsAt) >= 1 {
            let span = now.timeIntervalSince(lastFpsAt)
            let fps = Double(framesDecoded) / span
            let delta = bytesReceived - bytesAtLastTick
            let kbps = Double(delta) / 1024.0 / max(0.2, span)
            bytesAtLastTick = bytesReceived
            framesDecoded = 0
            lastFpsAt = now
            onStats?(fps, bytesReceived)
            onSpeed?(kbps)

            let metrics = metricsSnapshot(fps: fps, kbps: kbps)
            DispatchQueue.main.async { [weak self] in
                self?.onMetrics?(metrics)
            }
            if now.timeIntervalSince(lastMetricsLogAt) >= 5 {
                lastMetricsLogAt = now
                AppLog.shared.log("播放指标 " + Self.metricsLine(metrics))
            }
        }
    }

    private func metricsSnapshot(fps: Double, kbps: Double) -> PlaybackMetrics {
        PlaybackMetrics(
            route: currentRouteName,
            elapsed: startedAt.map { Date().timeIntervalSince($0) } ?? 0,
            connectMs: {
                guard let a = connectStartedAt, let b = connectedAt else { return 0 }
                return Int(b.timeIntervalSince(a) * 1000)
            }(),
            firstFrameMs: {
                guard let a = connectStartedAt, let b = firstFrameAt else { return 0 }
                return Int(b.timeIntervalSince(a) * 1000)
            }(),
            framesReceived: videoFramesReceived,
            framesPresented: presentedCount,
            fps: fps,
            kbps: kbps,
            bytesKB: bytesReceived / 1024,
            droppedFrames: droppedFrames,
            decodeErrors: decodeErrors,
            decodeBadData: decodeDroppedTotal,
            audioDecodeFails: audioDecodeFails,
            retries: retryCount,
            directDisplay: useDirectDisplay,
            sessionRebuilds: sessionRebuilds,
            waitingKeyframeSkips: waitingKeyframeSkips
        )
    }

    private static func metricsLine(_ m: PlaybackMetrics) -> String {
        String(format: "route=%@ connect=%dms first=%dms recv=%d present=%d fps=%.1f kbps=%.0f bytes=%dKB drop=%d decodeErr=%d badData=%d waitKey=%d rebuild=%d audioErr=%d retry=%d direct=%d",
               m.route, m.connectMs, m.firstFrameMs, m.framesReceived, m.framesPresented,
               m.fps, m.kbps, m.bytesKB, m.droppedFrames, m.decodeErrors, m.decodeBadData,
               m.waitingKeyframeSkips, m.sessionRebuilds, m.audioDecodeFails,
               m.retries, m.directDisplay ? 1 : 0)
    }

    private func setState(_ s: State, _ detail: String?) {
        state = s
        AppLog.shared.log("状态 \(s.rawValue)" + (detail.map { "：\($0)" } ?? ""))
        if s == .playing { onPlaying?(true) }
        if s == .failed || s == .closed { onPlaying?(false) }
        DispatchQueue.main.async { [weak self] in self?.onState?(s, detail) }
    }

    // MARK: 看门狗（断流 / 卡顿 / 分段录制 / 静音保活）

    private func startWatchdog() {
        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.running else { return }

            if let t0 = self.startedAt { self.elapsed = Date().timeIntervalSince(t0) }
            // 后台期间不做断流检测（后台没有视频包是正常的，回来靠 flush 恢复）
            guard !self.suspended else { return }
            self.checkRecordLimit()
            self.checkSilentKeepAlive()

            guard let last = self.lastVideoAt else { return }
            let gap = Date().timeIntervalSince(last)
            if gap > 12 {
                // 断流：走指数退避重连，不直接判死
                self.startReconnect()
            } else if gap > 3, self.state == .playing {
                self.setState(.stalled, "已 \(Int(gap)) 秒没有画面")
            } else if gap < 1.5, self.state == .stalled {
                self.setState(.playing, nil)
            }
        }
        timer.resume()
        watchdog = timer
    }

    /// 录制时长上限（对齐 iPlayer 的 maxRecordDuration）：到点停止并提示，
    /// 不再分段续录（iPlayer 没有分段功能，字符串证据只有 maxRecordDuration + recordLimitAlert）
    private func checkRecordLimit() {
        guard recorder.isRecording, let t0 = recordStartedAt else { return }
        let limit = UserDefaults.standard.object(forKey: "maxRecordSeconds") == nil
            ? 0 : UserDefaults.standard.integer(forKey: "maxRecordSeconds")
        guard limit > 0, Date().timeIntervalSince(t0) >= Double(limit) else { return }
        stopRecordingAndSave("已达录制时长上限（\(limit / 60) 分钟）")
    }

    /// 统一停止录制并保存（时长上限 / 断流 / 下播 / 播放失败都会走这里）
    private func stopRecordingAndSave(_ reason: String) {
        guard recorder.isRecording else { return }
        recorder.stop()
        recordStartedAt = nil
        AppLog.shared.log("\(reason)：停止录制，等待写入器确认")
    }

    /// 无音轨时用静音循环保活，保证后台不被挂起（后台录屏依赖）
    private func checkSilentKeepAlive() {
        guard converter == nil, silentEngine == nil else { return }
        guard let last = lastVideoAt, Date().timeIntervalSince(last) < 6 else { return }
        startSilentKeepAlive()
    }

    // MARK: 视频

    private func ingestVideo(_ data: Data, timestamp: UInt32) {
        guard data.count >= 5 else { return }
        let codec = data[0] & 0x0F
        guard codec == 7 else { return }                 // H.264
        let packetType = data[1]

        if packetType == 0 {                              // avcC
            configureVideo(data.subdata(in: 5..<data.count))
            return
        }
        guard packetType == 1, formatDescription != nil else { return }
        guard let fd = formatDescription else { return }
        let payload = data.subdata(in: 5..<data.count)
        // FLV 规范：tag 第 3–5 字节是 CompositionTime（有符号 24 位，毫秒）。
        // 显示时间 PTS = 解码时间 DTS + CTS；无 B 帧时 CTS 恒为 0，公式同样成立。
        let ctsRaw = (Int32(data[2]) << 16) | (Int32(data[3]) << 8) | Int32(data[4])
        let cts = (ctsRaw & 0x800000) != 0 ? ctsRaw | ~0xFFFFFF : ctsRaw
        let dtsMs = Int64(timestamp)
        let ptsMs = dtsMs + Int64(cts)
        // 主显示路径：压缩帧按解码顺序直投系统显示层，由系统解码并按同步器时间显示。
        // 时间戳只用流自己的 DTS / PTS，不掺到达时刻。
        let key = containsIDR(payload)
        let frame = DirectFrame(dtsMs: dtsMs, ptsMs: ptsMs, key: key, payload: payload, format: fd)
        DispatchQueue.main.async { [weak self] in
            self?.enqueueDirect(frame)
        }
        // VT 仍在 videoQueue 上跑，只为封面 / 截图 / 录制提供像素，不再参与上屏
        videoQueue.async { [weak self] in self?.decodeToPicture(payload) }
    }

    private func configureVideo(_ avcC: Data) {
        guard avcC.count >= 7 else { return }
        // 参数集没变就不重建解码会话（部分服务端会周期性重发 avcC）
        if lastAvcC == avcC, formatDescription != nil { return }
        lastAvcC = avcC
        nalLengthSize = Int(avcC[4] & 0x03) + 1

        var sets: [Data] = []
        var i = 5
        let numSPS = Int(avcC[i] & 0x1F); i += 1
        for _ in 0..<numSPS {
            guard i + 2 <= avcC.count else { break }
            let len = Int(avcC[i]) << 8 | Int(avcC[i + 1]); i += 2
            guard len > 0, i + len <= avcC.count else { break }
            sets.append(avcC.subdata(in: i..<(i + len))); i += len
        }
        if i < avcC.count {
            let numPPS = Int(avcC[i]); i += 1
            for _ in 0..<numPPS {
                guard i + 2 <= avcC.count else { break }
                let len = Int(avcC[i]) << 8 | Int(avcC[i + 1]); i += 2
                guard len > 0, i + len <= avcC.count else { break }
                sets.append(avcC.subdata(in: i..<(i + len))); i += len
            }
        }
        guard sets.count >= 2 else {
            setState(.failed, "视频参数集不完整：流数据异常，请确认地址有效后重连重试")
            return
        }

        var holders: [UnsafeMutablePointer<UInt8>] = []
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        for d in sets {
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            holders.append(p)
            pointers.append(UnsafePointer(p))
            sizes.append(d.count)
        }

        var desc: CMVideoFormatDescription?
        let st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: pointers.count,
            parameterSetPointers: pointers,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: Int32(nalLengthSize),
            formatDescriptionOut: &desc)

        holders.forEach { $0.deallocate() }

        guard st == noErr, let fd = desc else {
            setState(.failed, "视频格式无法识别（状态 \(st)）：该流编码不受支持，请换一条流重试")
            return
        }
        // 关键：formatDescription 必须在当前线程（rtmp.io）同步生效，
        // 否则紧跟 avcC 到达的第一个 IDR 会在 ingestVideo 的 guard 处被丢掉，
        // 之后的 P 帧全部因缺参考帧返回 -12909。会话创建仍排到 videoQueue，
        // 与后续帧的 decodeToPicture 保持 FIFO 顺序（avcC → 建会话 → 首帧）。
        formatDescription = fd
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        AppLog.shared.log("avcC 已解析 尺寸=\(dims.width)x\(dims.height) nalLength=\(nalLengthSize)")
        videoQueue.async { [weak self] in
            self?.createSession(reason: "avcC")
        }
    }

    /// 创建 / 重建解码会话（必须在 videoQueue 上调用）。
    /// 参考 FFmpeg / Media3：只有参数集变化、回前台、尺寸变化、会话真正失效时才重建；
    /// 会话失效触发的重建带 1 秒节流并合并，避免失败回调里再次触发重建形成风暴。
    /// 新会话没有任何参考帧，等价于 avcodec_flush_buffers 之后的状态：必须从关键帧重新开始。
    private func createSession(reason: String) {
        if reason == "会话失效" || reason == "尺寸变化" {
            let now = Date()
            if now.timeIntervalSince(lastSessionRebuildAt) < 1.0 {
                AppLog.shared.log("解码会话重建过于频繁（\(reason)），本次合并跳过")
                return
            }
        }
        AppLog.shared.log("建解码会话…（\(reason)）")
        if let s = session {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
        }
        session = nil
        guard let fd = formatDescription else { return }

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]

        let d = UserDefaults.standard
        let forceHW = d.object(forKey: "forceHWDecode") == nil ? true : d.bool(forKey: "forceHWDecode")

        var s: VTDecompressionSession?
        var st: OSStatus = -1
        if forceHW {
            // 部署目标 17.0：这两个常量可直接用
            let spec: [String: Any] = [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true,
                kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: false
            ]
            st = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: fd,
                decoderSpecification: spec as CFDictionary,
                imageBufferAttributes: attrs as CFDictionary,
                outputCallback: nil,
                decompressionSessionOut: &s)
        }
        if s == nil {
            // 未开启强制硬件解码，或硬件路径没建成 → 走默认（系统自选）
            st = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: fd,
                decoderSpecification: nil,
                imageBufferAttributes: attrs as CFDictionary,
                outputCallback: nil,
                decompressionSessionOut: &s)
        }

        AppLog.shared.log("解码会话结果 st=\(st) 有会话=\(s != nil)")
        guard st == noErr, let created = s else {
            AppLog.shared.log("解码器创建失败 status=\(st)")
            setState(.failed, "解码器创建失败（状态 \(st)）：设备资源或编码格式不支持，请重启 App 后重试")
            return
        }
        session = created
        lastSessionRebuildAt = Date()
        sessionRebuilds += 1
        sessionFailureStreak = 0
        decodeBadData = 0
        decodeErrors = 0
        // 新会话没有参考帧：非 IDR 帧直接丢弃，不能喂给硬件解码器
        waitingForKeyframe = true
        AppLog.shared.log("解码会话就绪 rebuild=\(sessionRebuilds) 等待关键帧")
    }

    /// 判断 AVCC 样本里是否含 IDR（NAL 类型 5）。按 nalLengthSize 逐个 NAL 扫描，
    /// 不假设 IDR 一定是第一个 NAL（前面可能带 SEI / AUD）。
    private func containsIDR(_ avcc: Data) -> Bool {
        let lenSize = nalLengthSize
        let n = avcc.count
        var i = 0
        while i + lenSize <= n {
            var len = 0
            for k in 0..<lenSize { len = (len << 8) | Int(avcc[i + k]) }
            let header = i + lenSize
            guard len > 0, header + len <= n else { break }
            if (avcc[header] & 0x1F) == 5 { return true }
            i = header + len
        }
        return false
    }

    /// VT 返回非成功状态时的分类处理（在 videoQueue 上执行）。
    /// 参考 FFmpeg avcodec_send_packet / Media3 MediaCodecVideoRenderer 的错误策略：
    ///   - 坏数据（-12909 kVTVideoDecoderBadDataErr）：只丢当前帧并计数，等下一个关键帧自愈，不重建解码器；
    ///   - 会话失效 / 解码器故障（-12903 kVTInvalidSessionErr、-12911 kVTVideoDecoderMalfunctionErr 等）：
    ///     才重建会话，且重建带节流；不会因为一帧坏数据就重建。
    private func handleDecodeFailure(_ status: OSStatus) {
        decodeErrors += 1
        if status == -12909 {
            decodeBadData += 1
            decodeDroppedTotal += 1
            if decodeBadData <= 3 || decodeBadData % 30 == 0 {
                AppLog.shared.log("解码坏数据 status=\(status) 连续=\(decodeBadData) 累计丢=\(decodeDroppedTotal)，丢帧等待下一个关键帧")
            }
            if decodeBadData >= 3 {
                // 连续坏数据说明参考链已断：不再喂非关键帧，等下一个 IDR 重新起步
                waitingForKeyframe = true
            }
            return
        }
        sessionFailureStreak += 1
        if sessionFailureStreak <= 3 {
            AppLog.shared.log("解码会话异常 status=\(status) 连续=\(sessionFailureStreak)")
        }
        if sessionFailureStreak >= 3 {
            createSession(reason: "会话失效")
        }
    }

    /// VT 解码只为封面 / 截图 / 录制取像素；上屏走压缩帧直投，不经过这里。
    private func decodeToPicture(_ avcc: Data) {
        guard let s = session, let fd = formatDescription else {
            if decodeErrors < 3 {
                decodeErrors += 1
                AppLog.shared.log("解码会话尚未建立，丢帧（\(avcc.count) 字节）")
            }
            return
        }
        // 新建 / 重建会话后先等关键帧：非 IDR 直接跳过，不喂给没有参考帧的解码器
        if waitingForKeyframe {
            guard containsIDR(avcc) else {
                waitingKeyframeSkips += 1
                return
            }
            waitingForKeyframe = false
            AppLog.shared.log("等到关键帧，恢复解码（累计跳过 \(waitingKeyframeSkips) 帧）")
        }
        guard let bb = makeBlockBuffer(avcc) else {
            if decodeErrors < 3 { decodeErrors += 1; AppLog.shared.log("块缓冲创建失败（\(avcc.count) 字节）") }
            return
        }

        var sampleSize = avcc.count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(CACurrentMediaTime() * 1000), timescale: 1000),
            decodeTimeStamp: .invalid)

        var sample: CMSampleBuffer?
        let st = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fd,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample)

        guard st == noErr, let sb = sample else {
            if decodeErrors < 3 { decodeErrors += 1; AppLog.shared.log("样本缓冲创建失败 st=\(st)") }
            return
        }

        if !firstDecodeLogged {
            firstDecodeLogged = true
            AppLog.shared.log("开始解码 第一帧 \(avcc.count) 字节")
        }
        let st2 = VTDecompressionSessionDecodeFrame(
            s, sampleBuffer: sb, flags: [], infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self = self else { return }
            if status != noErr || imageBuffer == nil {
                // 失败分类处理统一回到 videoQueue，避免在 VT 回调线程上碰会话状态
                self.videoQueue.async { self.handleDecodeFailure(status) }
                return
            }
            // 成功状态同样回到 videoQueue 更新，解码状态只由这一条队列读写
            self.videoQueue.async {
                self.decodeErrors = 0
                self.decodeBadData = 0
                self.sessionFailureStreak = 0
            }
            guard let pb = imageBuffer else { return }
            // VT 这一路专门负责给截图/录制/封面供像素，与上屏解耦
            self.processPixel(pb)
        }

        if st2 != noErr {
            // 与回调失败走同一套分类：坏数据只丢帧，会话失效才重建（已带节流）
            handleDecodeFailure(st2)
        }
    }

    private func makeBlockBuffer(_ avcc: Data) -> CMBlockBuffer? {
        var bb: CMBlockBuffer?
        let n = avcc.count
        // dataLength 必须是本帧实际长度；之前传 0，CreateWithMemoryBlock 直接失败，
        // VT 一帧都没收到 —— 这就是一切正常却不出画面的根因
        let st = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: n,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: n,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &bb)
        guard st == kCMBlockBufferNoErr, let buffer = bb else {
            AppLog.shared.log("块缓冲创建失败 st=\(st) 长度=\(n)")
            return nil
        }
        let st2 = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: n)
        }
        guard st2 == kCMBlockBufferNoErr else {
            AppLog.shared.log("块数据写入失败 st=\(st2) 长度=\(n)")
            return nil
        }
        return buffer
    }

    // MARK: 音画同步排期（主线程；系统同步器按流时间戳统一驱动显示层与音频渲染器）
    //
    // 参考：
    //   · Apple《AVSampleBufferRenderSynchronizer》：把遵循 AVQueuedSampleBufferRendering 的渲染器
    //     同步到同一条时间线；addRenderer 后样本时间戳按同步器 timebase 解释，setRate(_:time:) 定起播时间。
    //   · KSPlayer AudioRendererPlayer：音频渲染器挂同步器、setRate(rate, time:)、renderer.flush()。
    //   · iPlayer 反编译 PXFPManager：持有 AVSampleBufferRenderSynchronizer + AVSampleBufferAudioRenderer，
    //     setRate:time:atHostTime: 起播，重锚时 flush 两个渲染器。
    // 这里所有样本的 PTS/DTS 都是流自己的时间戳（毫秒，timescale 1000），不做任何偏移换算。

    /// 把当前显示层挂到同步器上（矩阵 ↔ 单播换绑时先摘旧层）
    private func attachDisplayLayer() {
        guard let layer = displayView.layer as? AVSampleBufferDisplayLayer else { return }
        if attachedLayer === layer {
            layer.videoGravity = currentGravity
            return
        }
        if let old = attachedLayer {
            renderSynchronizer.removeRenderer(old, at: .invalid, completionHandler: nil)
            old.flush()
        }
        layer.videoGravity = currentGravity
        renderSynchronizer.addRenderer(layer)
        attachedLayer = layer
    }

    /// 同步器当前时间换算成流时间毫秒
    private func currentPlayoutPtsMs() -> Double {
        let t = renderSynchronizer.currentTime()
        let s = CMTimeGetSeconds(t)
        return s.isFinite ? s * 1000.0 : 0
    }

    /// 开始一次起播 / 重锚（关键帧锚定、积压跳转、暂停后继续都走这里）。
    /// 参照 KSPlayer AudioRendererPlayer.play()：
    ///   渲染器 hasSufficientMediaDataForReliablePlaybackStart 为真 → 用 synchronizer.currentTime() 起表；
    ///   否则 → 用下一包音频的 PTS。
    /// 对直播流的落地方式：先把同步器时间设到视频关键帧 PTS 并保持 rate=0（暂停），打开音频泵把随后到达的
    /// PCM 按顺序预填进渲染器（rate=0 时渲染器只缓冲不播放），等 hasSufficientMediaDataForReliablePlaybackStart
    /// 为真（或渲染器缓冲已满）后再从 synchronizer.currentTime() 起表。
    /// 这样起表时音频已经在渲染器里，第一包样本的 PTS 就是时间线起点，不会出现「起表时音频还没到、之后每包都迟到」。
    private func startPlayout(atPtsMs pts: Int64, reason: String) {
        prefillTimer?.cancel()
        prefillTimer = nil
        if let layer = attachedLayer { layer.flush() }
        directPending.removeAll()
        directGeneration &+= 1
        directDrainScheduled = false
        playoutLock.lock()
        audioGateOpen = false
        anchorPtsMs = pts
        audioPending.removeAll { $0.ptsMs < pts }
        audioPumpScheduled = false
        prefilling = true
        playoutStarted = false
        prefillEnqueued = 0
        let pendingBefore = audioPending.count
        playoutLock.unlock()
        audioRenderer.stopRequestingMediaData()
        audioRenderer.flush()
        renderSynchronizer.setRate(0, time: CMTime(value: pts, timescale: 1000))
        directStarts += 1
        let hasAudio = converter != nil
        AppLog.shared.log(String(format: "起播准备（%@）视频PTS=%lldms 音频格式就绪=%d 可用音频=%d starts=%d jumps=%d", reason, pts, hasAudio ? 1 : 0, pendingBefore, directStarts, directJumps))
        // 即使音频格式还没就绪也先等：音频配置包通常紧跟连接到达，configureAudio 建好后第一包 PCM 会启动泵；
        // 真正无音轨的流由下面的 0.5 秒兜底定时器按视频时间起表。
        playoutLock.lock()
        audioGateOpen = true
        let needKick = !audioPending.isEmpty && !audioPumpScheduled
        if needKick { audioPumpScheduled = true }
        playoutLock.unlock()
        if needKick {
            audioRenderer.requestMediaDataWhenReady(on: audioPumpQueue) { [weak self] in self?.pumpAudio() }
        }
        // 兜底：无音轨或一直没有音频样本、渲染器在 rate=0 时不接受入队，0.5 秒后按当前缓冲照常起表，避免画面停住
        let gen = directGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard self.directGeneration == gen, self.prefilling, !self.paused else { return }
            self.finishPlayout(reason: "预填等待超时，按当前缓冲起表")
        }
        prefillTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    /// 预填完成：照 KSPlayer play() 的「缓存足够」分支，从同步器当前时间开始播放。
    private func finishPlayout(reason: String) {
        guard !paused else { return }
        playoutLock.lock()
        guard prefilling else {
            playoutLock.unlock()
            return
        }
        prefilling = false
        let pend = audioPending.count
        playoutLock.unlock()
        prefillTimer?.cancel()
        prefillTimer = nil
        let now = renderSynchronizer.currentTime()
        let nowMs = CMTimeGetSeconds(now) * 1000.0
        renderSynchronizer.setRate(1.0, time: now)
        playoutStarted = true
        AppLog.shared.log(String(format: "同步器起播（%@）起播时间=%.0fms 可起播=%d ready=%d 剩余音频=%d enq=%d starts=%d jumps=%d", reason, nowMs, audioRenderer.hasSufficientMediaDataForReliablePlaybackStart ? 1 : 0, audioRenderer.isReadyForMoreMediaData ? 1 : 0, pend, audioEnqueued, directStarts, directJumps))
        drainDirectPending()
    }

    /// 网络线程 → 主线程：压缩帧入直投队列（按到达顺序 = 解码顺序）
    private func enqueueDirect(_ frame: DirectFrame) {
        guard running, !paused else { return }
        if directWaitingKey {
            guard frame.key else {
                directSkipped += 1
                return
            }
            directWaitingKey = false
            AppLog.shared.log("直投等到关键帧，开始上屏")
        }
        if liveEdgePtsMs == Int64.min || frame.ptsMs > liveEdgePtsMs { liveEdgePtsMs = frame.ptsMs }

        if !playoutStarted && !prefilling {
            startPlayout(atPtsMs: frame.ptsMs, reason: "关键帧锚定")
        } else if playoutStarted, frame.key {
            // 落后实时太多（起播时服务器灌入的历史积压、或长时间卡顿后堆积）→ 在这个关键帧跳到实时。
            let behind = Double(liveEdgePtsMs) - currentPlayoutPtsMs()
            if behind > directMaxBehindMs {
                directJumps += 1
                startPlayout(atPtsMs: frame.ptsMs, reason: String(format: "积压：落后实时 %.0fms，跳到关键帧", behind))
            }
        }
        directPending.append(frame)
        if playoutStarted { drainDirectPending() }
    }

    /// 主线程：把待送帧按顺序喂给图层；图层忙就保留（不丢 P 帧，不破坏参考链），稍后重试
    private func drainDirectPending() {
        guard running, playoutStarted, !directWaitingKey else { return }
        guard let layer = attachedLayer else { return }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            layer.flush()
            directRecoveries += 1
            AppLog.shared.log("直投图层已重置 status=\(layer.status.rawValue) needFlush=\(layer.requiresFlushToResumeDecoding)")
            // 图层重置后内部状态已清空：丢掉手里的帧，音频也清掉，等下一个关键帧重新锚定
            directPending.removeAll()
            directWaitingKey = true
            playoutStarted = false
            audioRenderer.stopRequestingMediaData()
            audioRenderer.flush()
            playoutLock.lock()
            audioGateOpen = false
            audioPending.removeAll()
            audioPumpScheduled = false
            prefilling = false
            playoutLock.unlock()
            return
        }
        while !directPending.isEmpty {
            let frame = directPending[0]
            guard layer.isReadyForMoreMediaData else {
                scheduleDirectDrain()
                break
            }
            directPending.removeFirst()
            playoutLock.lock()
            let anchor = anchorPtsMs
            playoutLock.unlock()
            if frame.ptsMs < anchor {
                directSkipped += 1
                continue
            }
            guard let sb = makeDirectSample(frame) else { continue }
            let now = currentPlayoutPtsMs()
            if Double(frame.ptsMs) < now { directLateFrames += 1 }
            layer.enqueue(sb)
            directDelivered += 1
            presentedCount += 1
            framesDecoded += 1
            if directDelivered <= 3 {
                AppLog.shared.log(String(format: "直投上屏 #%d %d 字节 key=%d pts=%lldms 提前=%.0fms lsize=%dx%d",
                                         directDelivered, frame.payload.count, frame.key ? 1 : 0,
                                         frame.ptsMs, Double(frame.ptsMs) - now, Int(displayView.bounds.width), Int(displayView.bounds.height)))
            }
        }
        logDirectStatsIfNeeded()
    }

    /// 图层暂时不收时，隔 2ms 再试（主线程一次性重试，不轮询）
    private func scheduleDirectDrain() {
        guard !directDrainScheduled else { return }
        directDrainScheduled = true
        let gen = directGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.002) { [weak self] in
            guard let self = self else { return }
            guard self.directGeneration == gen else { return }
            self.directDrainScheduled = false
            self.drainDirectPending()
        }
    }

    /// 用流的 PTS / DTS 原样建压缩样本（同步器按自己的 timebase 解释这些流时间戳）
    private func makeDirectSample(_ frame: DirectFrame) -> CMSampleBuffer? {
        guard let bb = makeBlockBuffer(frame.payload) else { return nil }
        var size = frame.payload.count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: frame.ptsMs, timescale: 1000),
            decodeTimeStamp: CMTime(value: frame.dtsMs, timescale: 1000))
        var sb: CMSampleBuffer?
        let st = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: frame.format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
        guard st == noErr, let s = sb else {
            directEnqueueFails += 1
            if directEnqueueFails <= 3 { AppLog.shared.log("直投样本创建失败 st=\(st)") }
            return nil
        }
        return s
    }

    private func logDirectStatsIfNeeded() {
        let now = CACurrentMediaTime() * 1000.0
        if directStatAt == 0 { directStatAt = now; return }
        guard now - directStatAt >= 5000 else { return }
        directStatAt = now
        let syncPts = currentPlayoutPtsMs()
        let edge = liveEdgePtsMs == Int64.min ? 0 : Double(liveEdgePtsMs)
        let behind = edge - syncPts
        playoutLock.lock()
        let aPend = audioPending.count
        let anchor = anchorPtsMs
        let gate = audioGateOpen
        playoutLock.unlock()
        AppLog.shared.log(String(format: "同步排期 视频enq=%d skip=%d pending=%d late=%d recover=%d fail=%d | 流时间=%.0fms 实时边缘=%.0fms 落后=%.0fms 起播=%d 跳转=%d 锚点=%lldms rate=%.1f 预填=%d | 音频enq=%d 未就绪丢弃=%d 队满淘汰=%d 早于锚点=%d pending=%d 门=%d renderer=%d ready=%d 可起播=%d",
                                 directDelivered, directSkipped, directPending.count, directLateFrames, directRecoveries, directEnqueueFails,
                                 syncPts, edge, behind, directStarts, directJumps, anchor,
                                 renderSynchronizer.rate, prefilling ? 1 : 0, audioEnqueued, audioDroppedGate, audioTrimmed, audioDroppedStale, aPend, gate ? 1 : 0,
                                 audioRenderer.status.rawValue, audioRenderer.isReadyForMoreMediaData ? 1 : 0,
                                 audioRenderer.hasSufficientMediaDataForReliablePlaybackStart ? 1 : 0))
    }

    /// 主线程：复位排期状态（新流 / 回前台 / 切换显示层）
    private func resetDirectPlayout(reason: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.resetDirectPlayout(reason: reason) }
            return
        }
        prefillTimer?.cancel()
        prefillTimer = nil
        renderSynchronizer.setRate(0, time: .zero)
        // 先把新显示层挂上（内部会摘掉旧层），再 flush 新层
        attachDisplayLayer()
        if let layer = attachedLayer { layer.flush() }
        playoutLock.lock()
        anchorPtsMs = Int64.min
        audioGateOpen = false
        audioPending.removeAll()
        audioPumpScheduled = false
        prefilling = false
        playoutLock.unlock()
        audioRenderer.stopRequestingMediaData()
        audioRenderer.flush()
        directPending.removeAll()
        directWaitingKey = true
        playoutStarted = false
        liveEdgePtsMs = Int64.min
        directDelivered = 0
        directSkipped = 0
        directStarts = 0
        directJumps = 0
        directRecoveries = 0
        directEnqueueFails = 0
        directLateFrames = 0
        directDrainScheduled = false
        directGeneration &+= 1
        directStatAt = 0
        audioEnqueued = 0
        audioDroppedGate = 0
        audioTrimmed = 0
        audioDroppedStale = 0
        audioEnqueueFails = 0
        audioStatAt = 0
        if running {
            AppLog.shared.log("排期复位（\(reason)）")
        }
    }

    /// 停止直投（stop / deinit）：清空队列，不再接收帧
    private func stopDirectPlayout() {
        directPending.removeAll()
        directWaitingKey = true
        playoutStarted = false
        directGeneration &+= 1
        directDrainScheduled = false
        prefillTimer?.cancel()
        prefillTimer = nil
        playoutLock.lock()
        audioGateOpen = false
        anchorPtsMs = Int64.min
        audioPending.removeAll()
        audioPumpScheduled = false
        prefilling = false
        playoutLock.unlock()
        audioRenderer.stopRequestingMediaData()
        audioRenderer.flush()
        renderSynchronizer.setRate(0, time: .zero)
    }

    /// 解码出的像素：更新缓存/封面/录制（直投与 VT 两条路都要走）
    private func processPixel(_ imageBuffer: CVImageBuffer) {
        let w = CVPixelBufferGetWidth(imageBuffer)
        let h = CVPixelBufferGetHeight(imageBuffer)
        let size = CGSize(width: w, height: h)
        if lastPixelSize != .zero, lastPixelSize != size {
            lastPixelSize = size
            videoQueue.async { [weak self] in self?.createSession(reason: "尺寸变化") }
        } else if lastPixelSize == .zero {
            lastPixelSize = size
        }

        lastPixel = imageBuffer
        pictureSize = size

        // 截图必须在解码回调当场生成 UIImage：VT 的 imageBuffer 之后会被复用，
        // 只存引用、等到点截图时再转，拿到的是被覆盖后的错乱画面
        if let img = LiveCaptureSupport.image(from: imageBuffer) { lastSnapshot = img }

        if coverPending, allowCoverCapture, let urlStr = currentURL {
            coverPending = false
            if let img = snapshotImage() {
                if CoverStore.save(img, for: urlStr) {
                    // 解码回调在 videoQueue：封面通知统一切回主线程，只触发对应卡片原位换图。
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: .coverUpdated, object: urlStr)
                    }
                    AppLog.shared.log("已抓取封面（首帧）")
                }
            }
        }
        if recorder.isRecording { recorder.append(pixelBuffer: imageBuffer) }
    }

    private func teardownVideo() {
        let work = { [weak self] in
            guard let self = self else { return }
            if let s = self.session { VTDecompressionSessionInvalidate(s) }
            self.session = nil
            self.formatDescription = nil
            self.lastAvcC = nil
            self.waitingForKeyframe = true
        }
        if DispatchQueue.getSpecific(key: videoQueueKey) != nil {
            work()
        } else {
            videoQueue.sync(execute: work)
        }
        lastPixelSize = .zero
        decodeErrors = 0
    }

    // MARK: 音频

    /// 网络线程收到音频包：解码成 PCM，再按流时间戳包成 CMSampleBuffer 交给音频渲染器
    private func ingestAudio(_ data: Data, timestamp: UInt32) {
        guard data.count >= 2 else { return }
        let format = data[0] >> 4
        guard format == 10 else { return }               // AAC
        let packetType = data[1]
        if packetType == 0 {
            configureAudio(data.subdata(in: 2..<data.count))
            return
        }
        guard converter != nil else { return }
        decodeAAC(data.subdata(in: 2..<data.count), timestamp: timestamp)
    }

    private func configureAudio(_ asc: Data) {
        guard asc.count >= 2 else { return }
        // 从 ASC(AudioSpecificConfig) 解析真实采样率/声道，填进 ASBD。
        // 写死 sampleRate=0/ch=1 会与 magic cookie 矛盾，导致 CMAudioFormatDescriptionCreate
        // 返回 -12710（kCMInvalidMediaFormatDataErr）—— 无声且误触发 failed 状态。
        let freqTable: [Int] = [96000, 88200, 64000, 48000, 44100, 32000, 24000,
                                22050, 16000, 12000, 11025, 8000, 7350]
        let idx = Int(((asc[0] & 0x07) << 1) | ((asc[1] & 0x80) >> 7))
        let rate = idx < freqTable.count ? freqTable[idx] : 48000
        var ch = Int((asc[1] & 0x78) >> 3)
        if ch <= 0 { ch = 1 }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(rate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(ch),
            mBitsPerChannel: 0,
            mReserved: 0)
        var cookie = asc
        var desc: CMAudioFormatDescription?
        let st = cookie.withUnsafeMutableBytes { raw -> OSStatus in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0, layout: nil,
                magicCookieSize: asc.count,
                magicCookie: raw.baseAddress,
                extensions: nil,
                formatDescriptionOut: &desc)
        }
        guard st == noErr, let d = desc else {
            // 音频失败不该中断视频播放，只记日志，不进 .failed
            AppLog.shared.log("AAC输入格式创建失败 st=\(st)，跳过音频")
            return
        }
        let inFmt = AVAudioFormat(cmAudioFormatDescription: d)
        // 输出格式：PCM float，采样率/声道跟随输入
        guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: inFmt.sampleRate,
                                         channels: inFmt.channelCount,
                                         interleaved: false) else { return }
        guard let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            AppLog.shared.log("音频转换器创建失败，跳过音频")
            return
        }
        // 包成 CMSampleBuffer 需要 LPCM 的格式描述（不是 AAC 的）。
        // 直接取 AVAudioFormat.formatDescription（系统按 outFmt 生成的 LPCM 描述），不再手写 ASBD。
        // 参照 KSPlayer Model.swift toCMSampleBuffer：formatDescription: audioFormat.formatDescription。
        let pcmD = outFmt.formatDescription
        aacInputFormat = inFmt
        sampleRate = inFmt.sampleRate
        channels = inFmt.channelCount
        pcmFormat = outFmt
        pcmFormatDescription = pcmD
        converter = conv
        audioRenderer.stopRequestingMediaData()
        audioRenderer.flush()
        playoutLock.lock()
        audioPending.removeAll()
        audioPumpScheduled = false
        playoutLock.unlock()
        audioEnqueued = 0
        audioDroppedGate = 0
        audioTrimmed = 0
        audioDroppedStale = 0
        audioEnqueueFails = 0
        audioStatAt = 0
        AppLog.shared.log("AVAudioConverter 建好 输入=\(inFmt.sampleRate)Hz/\(inFmt.channelCount)ch 输出=\(outFmt.sampleRate)Hz/\(outFmt.channelCount)ch 格式=\(outFmt.commonFormat.rawValue) 交错=\(outFmt.isInterleaved ? 1 : 0)（输出：AVSampleBufferAudioRenderer + 同步器）")
    }

    /// 无音轨时用静音循环保活，保证后台不被挂起（后台录屏依赖）。
    /// 静音由独立的 AVAudioEngine 播放循环缓冲，不参与同步器，也不影响有声流的渲染器。
    private func startSilentKeepAlive() {
        guard silentEngine == nil, converter == nil else { return }
        guard let f = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1),
              let buf = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 44100) else { return }
        buf.frameLength = 44100
        let e = AVAudioEngine()
        let p = AVAudioPlayerNode()
        e.attach(p)
        e.connect(p, to: e.mainMixerNode, format: f)
        do {
            try e.start()
            p.volume = 0
            p.scheduleBuffer(buf, at: nil, options: .loops, completionHandler: nil)
            p.play()
            silentEngine = e
            silentNode = p
            AppLog.shared.log("已启用静音保活")
        } catch {
            AppLog.shared.log("静音保活启动失败")
        }
    }

    /// 解码一包 AAC 为 PCM（读线程）。PCM 交给主线程包成带流 PTS 的 CMSampleBuffer 入队音频渲染器。
    private func decodeAAC(_ input: Data, timestamp: UInt32) {
        guard let conv = converter, let outFmt = pcmFormat,
              let inFmt = aacInputFormat, let pcmD = pcmFormatDescription, !paused else { return }
        // 一帧 AAC = 1024 帧 PCM
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: 1024) else { return }
        let compressed = AVAudioCompressedBuffer(format: inFmt, packetCapacity: 1, maximumPacketSize: input.count)
        compressed.packetCount = 1
        compressed.byteLength = UInt32(input.count)
        if let pd = compressed.packetDescriptions {
            pd.pointee.mStartOffset = 0
            pd.pointee.mVariableFramesInPacket = 0
            pd.pointee.mDataByteSize = UInt32(input.count)
        }
        input.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                compressed.data.copyMemory(from: base, byteCount: input.count)
            }
        }
        var err: NSError?
        var status: AVAudioConverterOutputStatus = .endOfStream
        status = conv.convert(to: outBuf, error: &err) { _, inStatus in
            inStatus.pointee = .haveData
            return compressed
        }
        if status == .haveData, outBuf.frameLength > 0 {
            audioDecodeFails = 0
            let frames = outBuf.frameLength
            // 读线程解码；PCM 包成 CMSampleBuffer 后入队渲染器（渲染器线程安全），队列里只放样本
            DispatchQueue.main.async { [weak self] in
                self?.enqueuePCM(outBuf, timestamp: timestamp, frames: frames, format: pcmD)
            }
            if recorder.isRecording { recorder.append(audio: outBuf) }
        } else {
            audioDecodeFails += 1
            if audioDecodeFails <= 3 {
                AppLog.shared.log("AVAudioConverter解码 status=\(status.rawValue) err=\(err?.localizedDescription ?? "无") 输入=\(input.count)")
            }
        }
    }

    private func teardownAudio() {
        audioRenderer.stopRequestingMediaData()
        audioRenderer.flush()
        silentNode?.stop()
        silentEngine?.stop()
        silentNode = nil
        silentEngine = nil
        converter = nil
        aacInputFormat = nil
        pcmFormat = nil
        pcmFormatDescription = nil
        playoutLock.lock()
        audioGateOpen = false
        anchorPtsMs = Int64.min
        audioPending.removeAll()
        audioPumpScheduled = false
        prefilling = false
        playoutLock.unlock()
        audioEnqueued = 0
        audioDroppedGate = 0
        audioTrimmed = 0
        audioDroppedStale = 0
        audioEnqueueFails = 0
        audioStatAt = 0
    }

    /// 主线程：把一包解出的 PCM 按流时间戳包成 CMSampleBuffer，放进待入队队列。
    /// 起播前先攒着（不丢）；预填/开播后由渲染器就绪回调泵数据。
    /// 只有「早于本次起播锚点」的历史包在入队前剔除；泵里不做任何时间戳过滤（KSPlayer / iPlayer 都不做）。
    private func enqueuePCM(_ buf: AVAudioPCMBuffer, timestamp: UInt32, frames: AVAudioFrameCount, format: CMFormatDescription) {
        guard running, !paused else {
            audioDroppedGate += 1
            return
        }
        guard let sb = makeAudioSample(buf, timestamp: timestamp, frames: frames, format: format) else { return }
        playoutLock.lock()
        if (playoutStarted || prefilling), Int64(timestamp) < anchorPtsMs {
            playoutLock.unlock()
            audioDroppedStale += 1
            return
        }
        let rate = buf.format.sampleRate > 0 ? buf.format.sampleRate : 48000.0
        let durMs = Double(frames) / rate * 1000.0
        audioPending.append(AudioChunk(sb: sb, ptsMs: Int64(timestamp), durMs: durMs))
        // 内存保护：异常情况下（长时间没有可锚定的关键帧）只保留最近约 21 秒，单独计数
        if audioPending.count > 1000 {
            let n = audioPending.count - 1000
            audioPending.removeFirst(n)
            audioTrimmed += n
        }
        let needKick = (playoutStarted || prefilling) && audioGateOpen && !audioPumpScheduled
        if needKick { audioPumpScheduled = true }
        playoutLock.unlock()
        if needKick {
            audioRenderer.requestMediaDataWhenReady(on: audioPumpQueue) { [weak self] in
                self?.pumpAudio()
            }
        }
        logAudioStatsIfNeeded()
    }

    /// 渲染器就绪回调（audioPumpQueue）。参照 KSPlayer AudioRendererPlayer.request() 与 iPlayer PXAudioRenderer 泵：
    /// 只要 isReadyForMoreMediaData 为真，就按到达/解码顺序把下一包 PCM 交给渲染器；
    /// 不按时间戳丢包、不按主机时刻重排，早到/略晚的样本由系统渲染器按同步器时间线自己处理。
    /// 预填阶段（rate=0）同样入队：渲染器只缓冲不播放，等 finishPlayout 起表。
    private func pumpAudio() {
        while true {
            playoutLock.lock()
            let gate = audioGateOpen
            let empty = audioPending.isEmpty
            let pre = prefilling
            if !running || !gate || empty {
                // 参照 iPlayer PXAudioRenderer 泵：没数据/不该播时，在回调内注销登记并置 isPumpActive=0；
                // 之后由生产端（enqueuePCM / startPlayout）在满足条件时重新登记并启动泵。
                audioPumpScheduled = false
                audioRenderer.stopRequestingMediaData()
                playoutLock.unlock()
                return
            }
            guard audioRenderer.isReadyForMoreMediaData else {
                // 渲染器暂时不收：保持已登记，系统就绪后会再次回调；预填阶段缓冲已满同样说明可以起表
                let enqDuringPrefill = prefillEnqueued
                playoutLock.unlock()
                if pre, enqDuringPrefill > 0 {
                    // 预填期间已经灌进去若干包、渲染器收满了：照 KSPlayer 足够缓存分支起表
                    DispatchQueue.main.async { [weak self] in self?.finishPlayout(reason: "渲染器缓冲已满") }
                }
                return
            }
            if audioRenderer.status == .failed {
                audioRenderer.flush()
                AppLog.shared.log("音频渲染器失败，已 flush 恢复")
            }
            let chunk = audioPending.removeFirst()
            audioRenderer.enqueue(chunk.sb)
            audioEnqueued += 1
            if pre { prefillEnqueued += 1 }
            let n = audioEnqueued
            let sufficient = audioRenderer.hasSufficientMediaDataForReliablePlaybackStart
            let syncMs = currentPlayoutPtsMs()
            let pts = chunk.ptsMs
            let durMs = chunk.durMs
            playoutLock.unlock()
            if n <= 3 || (pre && prefillEnqueued % 10 == 0) {
                AppLog.shared.log(String(format: "音频入队 #%d pts=%lldms 时长=%.1fms 同步器=%.0fms 提前=%.0fms 预填=%d 可起播=%d", n, pts, durMs, syncMs, Double(pts) - syncMs, pre ? 1 : 0, sufficient ? 1 : 0))
            }
            if pre, sufficient {
                // 缓存已足够：让主线程起表；泵继续像 KSPlayer request() 那样灌到渲染器 not ready 为止
                DispatchQueue.main.async { [weak self] in self?.finishPlayout(reason: "音频预填足够") }
            }
        }
    }

    /// 用 PCM 缓冲 + 流时间戳建音频 CMSampleBuffer（LPCM，float32 非交错）。
    /// 布局参照 KSPlayer Model.swift toCMSampleBuffer：每声道一个 CMBlockBuffer，串成 block buffer 列表；
    /// 非交错格式不传 sampleSizeArray。
    /// 时长必须显式给出：Apple CMSampleBuffer.h 的非交错 LPCM 示例是每个样本 duration = 1/sampleRate，
    /// 一包 frameCount 帧的 duration = frameCount/sampleRate。之前照抄 KSPlayer 填 .invalid 是错的——
    /// KSPlayer 的 PTS 是采样率时基，我们 PTS 是毫秒时基；填 .invalid 后渲染器把每包时长算成两倍，
    /// 取数速度只有生产速度一半，队列一路堆积到全部过期（日志：入队 23 包/秒、生产 47 包/秒、队首落后 20 秒）。
    private func makeAudioSample(_ buf: AVAudioPCMBuffer, timestamp: UInt32, frames: AVAudioFrameCount, format: CMFormatDescription) -> CMSampleBuffer? {
        guard let floatData = buf.floatChannelData else { return nil }
        let channels = Int(buf.format.channelCount)
        let frameCount = Int(frames)
        let bytesPerFrame = frameCount * MemoryLayout<Float>.size
        guard channels > 0, bytesPerFrame > 0 else { return nil }
        let sampleRate = buf.format.sampleRate > 0 ? buf.format.sampleRate : 48000.0
        var blockList: CMBlockBuffer?
        guard CMBlockBufferCreateEmpty(allocator: kCFAllocatorDefault, capacity: UInt32(channels), flags: 0, blockBufferOut: &blockList) == kCMBlockBufferNoErr,
              let list = blockList else { return nil }
        for c in 0..<channels {
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                     blockLength: bytesPerFrame, blockAllocator: kCFAllocatorDefault,
                                                     customBlockSource: nil, offsetToData: 0, dataLength: bytesPerFrame,
                                                     flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
                  let b = block else { return nil }
            guard CMBlockBufferReplaceDataBytes(with: UnsafeRawPointer(floatData[c]), blockBuffer: b, offsetIntoDestination: 0, dataLength: bytesPerFrame) == kCMBlockBufferNoErr else { return nil }
            guard CMBlockBufferAppendBufferReference(list, targetBBuf: b, offsetToData: 0, dataLength: bytesPerFrame, flags: 0) == kCMBlockBufferNoErr else { return nil }
        }
        // 一包时长 = frameCount / sampleRate 秒；用采样率作 timescale，避免浮点误差
        let duration = CMTime(value: CMTimeValue(frameCount), timescale: CMTimeScale(sampleRate.rounded()))
        var timing = CMSampleTimingInfo(duration: duration,
                                        presentationTimeStamp: CMTime(value: Int64(timestamp), timescale: 1000),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let st = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: list, formatDescription: format,
                                           sampleCount: frameCount, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                           sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb)
        guard st == noErr, let s = sb else {
            audioEnqueueFails += 1
            if audioEnqueueFails <= 3 { AppLog.shared.log("音频样本创建失败 st=\(st)") }
            return nil
        }
        audioLastFrames = frameCount
        audioLastDurMs = Double(frameCount) / sampleRate * 1000.0
        audioLastRate = sampleRate
        audioLastCh = channels
        audioLastInterleaved = buf.format.isInterleaved
        return s
    }

    private func logAudioStatsIfNeeded() {
        let now = CACurrentMediaTime() * 1000.0
        if audioStatAt == 0 { audioStatAt = now; return }
        guard now - audioStatAt >= 5000 else { return }
        audioStatAt = now
        playoutLock.lock()
        let pend = audioPending.count
        let firstPts: Int64 = audioPending.first?.ptsMs ?? 0
        let gate = audioGateOpen
        playoutLock.unlock()
        let syncPts = currentPlayoutPtsMs()
        var asbdText = "-"
        if let d = pcmFormatDescription, let ptr = CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee {
            asbdText = String(format: "rate=%.0f ch=%d bytesPerFrame=%d framesPerPacket=%d bytesPerPacket=%d flags=0x%x",
                              ptr.mSampleRate, Int(ptr.mChannelsPerFrame), Int(ptr.mBytesPerFrame), Int(ptr.mFramesPerPacket),
                              Int(ptr.mBytesPerPacket), ptr.mFormatFlags)
        }
        AppLog.shared.log(String(format: "音频排期 入队=%d 未就绪丢弃=%d 队满淘汰=%d 丢弃(早于锚点)=%d 创建失败=%d pending=%d 门=%d 同步器=%.0fms 队首PTS=%.0fms 队首提前=%.0fms renderer=%d ready=%d 可起播=%d | 包帧数=%d 包时长=%.2fms 采样率=%.0f 声道=%d 交错=%d ASBD[%@]",
                                 audioEnqueued, audioDroppedGate, audioTrimmed, audioDroppedStale, audioEnqueueFails, pend, gate ? 1 : 0,
                                 syncPts, Double(firstPts), Double(firstPts) - syncPts,
                                 audioRenderer.status.rawValue, audioRenderer.isReadyForMoreMediaData ? 1 : 0,
                                 audioRenderer.hasSufficientMediaDataForReliablePlaybackStart ? 1 : 0,
                                 audioLastFrames, audioLastDurMs, audioLastRate, audioLastCh, audioLastInterleaved ? 1 : 0, asbdText))
    }

    // MARK: 录制回调

    private func attachRecorderCallbacks() {
        let seg = recorder
        seg.onFinish = { url, seconds, failure in
            DispatchQueue.main.async {
                HUD.shared.hideLoading()
                if let u = url, failure == nil {
                    // 日志留完整文件名；界面反馈用短文案，直播页本地 toast 与返回后的全局 HUD 共用。
                    let visible = "录制已保存：\(Int(seconds)) 秒"
                    AppLog.shared.log(String(format: "录制完成：%.1f 秒，已保存 %@", seconds, u.lastPathComponent))
                    StreamStore.shared.presentFeedback(visible)
                    HUD.shared.show(visible, seconds: 3)
                    if UIApplication.shared.applicationState != .active {
                        Notifier.requestIfNeeded()
                        Notifier.post(title: "录像已保存",
                                      body: String(format: "%.0f 秒 · %@", seconds, u.lastPathComponent))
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

    private func installRecorderLogging() {
        attachRecorderCallbacks()
    }

}

/// 承载 AVSampleBufferDisplayLayer 的显示视图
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

/// AAC 单包输入上下文（C 回调不能捕获上下文）
