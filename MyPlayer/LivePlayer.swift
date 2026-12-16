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

/// 原生内核播放器（iPlayer 的 PXFPManager 那一路）：
///   RTMP 拉流 → H.264 解析 → VideoToolbox 解码 → AVSampleBufferDisplayLayer
///   每帧呈现时间戳取 CACurrentMediaTime（反编译 FUN_10000ac1c 的结论），
///   duration / DTS 填 invalid —— 这样系统不会把帧判成"迟到"而丢弃。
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
    private var pendingSample: CMSampleBuffer?
    private let sampleLock = NSLock()
    private var lastVideoAt: Date?
    private var decodeErrors = 0
    // MARK: 渲染节奏（解码输出 → 抖动缓冲 → 定时逐帧上屏）
    // 实测 VT 硬件解码的回调成簇到达（每 5 秒约 36 次 >55ms 的空档，最大 140~170ms），
    // 回调一到就入队上屏的话，30fps 的帧会被压成"连发几帧再停一百多毫秒"，高速镜头看着就是一顿一顿。
    // 做法对齐 ffplay 的视频显示循环：解码结果先进抖动缓冲，由独立高优先级定时器按固定帧间隔逐帧入队；
    // 显示层不挂 timebase（入队即显示），节奏完全由这里控制；只使用视频自己的时间线，不依赖音频主时钟。
    private let pacerQueue = DispatchQueue(label: "liveplayer.pacer", qos: .userInteractive)
    private var pacerTimer: DispatchSourceTimer?
    private let pacerLock = NSLock()
    /// 待上屏帧，按流 PTS（毫秒）升序排列：VT 同步解码按解码顺序输出（带 B 帧时与显示顺序不同），
    /// 这里按 PTS 重排后逐帧上屏，等价于 ffplay 把解码帧按 pts 排序显示的帧队列。
    private var pacerBuffer: [(ptsMs: Int64, image: CVImageBuffer)] = []
    private var pacerBasePtsMs: Int64 = 0
    private var pacerAnchored = false
    /// 序号为 pacerBaseSeq 的帧对应的主机显示时刻（CACurrentMediaTime，秒）
    private var pacerHostAnchor: Double = 0
    private var pacerIntervalMs: Double = 1000.0 / 30.0
    /// 最近一次更新帧间隔估计的时间
    private var pacerLastIntervalAt: Double = 0
    /// 上屏提前量（抖动缓冲深度）：吸收回调成簇到达与定时器抖动；实测空档最大 ~175ms，留余量
    private let pacerLead: Double = 0.20
    /// 落后超过该值视为断流 / 卡顿后的旧时间线，重新锚定
    private let pacerLateLimit: Double = 0.30
    /// 缓冲上限（帧）：超过则丢最旧的帧，控制内存与延迟
    private let pacerMaxFrames = 24
    // 诊断计数（只观测，不参与控制）
    private var pacerRebases = 0
    private var pacerLateFrames = 0
    private var pacerDropped = 0
    private var pacerMaxBuffer = 0
    /// 缓冲曾经排空（欠载）：下一帧到达时重新锚定，重建抖动缓冲余量
    private var pacerUnderrun = false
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

    // 音频（AVAudioConverter 模式，参考 HaishinKit 生产实现）
    private var converter: AVAudioConverter?
    private var aacInputFormat: AVAudioFormat?
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var pcmFormat: AVAudioFormat?
    private var audioReady = false
    private var sampleRate: Double = 44100
    private var channels: UInt32 = 1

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
    /// 显示通道：vt = 我自己的 VideoToolbox 解码 → 上屏；
    ///          direct = 直接把样本丢给 AVSampleBufferDisplayLayer 由系统解码
    private var useDirectDisplay = false
    private var directCount = 0
    private var directErrors = 0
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
        resetPacer(reason: "回前台")
        // iPlayer 用私有引擎后台保活；我们用系统 VT，后台会被挂起、回来 -12903。
        // 恢复策略（不重连，保住后台录屏的连续）：
        //   1) 立刻切到系统解码直投通道 —— 它后台健壮，画面马上恢复
        //   2) 后台重建 VT 会话 —— 只为截图/录制继续拿像素
        self.useDirectDisplay = true
        AppLog.shared.log("后台返回：切系统解码通道 + 重建 VT 会话")
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.createSession(reason: "后台返回")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let layer = self.displayView.layer as? AVSampleBufferDisplayLayer,
               layer.status == .failed { layer.flush() }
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
        stopPacer()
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
            if let layer = view.layer as? AVSampleBufferDisplayLayer {
                layer.videoGravity = self.currentGravity
                layer.flush()
            }
            self.resetPacer(reason: "切换显示层")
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
        useDirectDisplay = false
        playStartedAt = nil
        presentedCount = 0
        directCount = 0
        directErrors = 0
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
        pacerLock.lock()
        pacerBuffer.removeAll()
        pacerBasePtsMs = 0
        pacerAnchored = false
        pacerHostAnchor = 0
        pacerIntervalMs = 1000.0 / 30.0
        pacerLastIntervalAt = 0
        pacerRebases = 0
        pacerLateFrames = 0
        pacerDropped = 0
        pacerMaxBuffer = 0
        pacerLock.unlock()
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
        stopPacer()
        teardownVideo()
        teardownAudio()
        displayView.reset()
        setState(.idle, nil)
    }

    // MARK: 暂停 / 倍速

    /// 暂停 = 停止入队新帧；继续时清一次图层重新追帧
    func togglePlay() {
        paused.toggle()
        if paused {
            pacerLock.lock()
            pacerBuffer.removeAll()
            pacerLock.unlock()
        } else {
            displayView.reset()
            resetPacer(reason: "继续播放")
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
            ingestVideo(bytes, dtsMs: Int64(timestamp))

        case .audio(let bytes, _):
            bytesReceived += bytes.count
            ingestAudio(bytes)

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

        flushPending()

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
                pacerLock.lock()
                let rebases = pacerRebases
                let late = pacerLateFrames
                let dropped = pacerDropped
                let maxBuf = pacerMaxBuffer
                let interval = pacerIntervalMs
                let buffered = pacerBuffer.count
                pacerRebases = 0; pacerLateFrames = 0; pacerDropped = 0; pacerMaxBuffer = buffered
                pacerLock.unlock()
                AppLog.shared.log(String(format: "渲染节奏 rebase=%d late=%d drop=%d bufMax=%d bufNow=%d interval=%.1fms", rebases, late, dropped, maxBuf, buffered, interval))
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
            self.flushPending()

            if let t0 = self.startedAt { self.elapsed = Date().timeIntervalSince(t0) }
            // 后台期间不做断流检测（后台没有视频包是正常的，回来靠 flush 恢复）
            guard !self.suspended else { return }
            self.checkRecordLimit()
            self.checkSilentKeepAlive()

            // 有画面数据但 VT 一直没出图 → 切系统解码通道
            if !self.useDirectDisplay, let t0 = self.playStartedAt,
               Date().timeIntervalSince(t0) > 1.5,
               self.presentedCount == 0, self.lastVideoAt != nil {
                self.useDirectDisplay = true
                AppLog.shared.log("VT 未出图，切换为系统解码通道（直投图层）")
            }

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
        guard !audioReady else { return }
        guard let last = lastVideoAt, Date().timeIntervalSince(last) < 6 else { return }
        startSilentKeepAlive()
    }

    // MARK: 视频

    /// - Parameter dtsMs: RTMP / FLV 消息时间戳（毫秒，解码时间 DTS）
    private func ingestVideo(_ data: Data, dtsMs: Int64) {
        guard data.count >= 5 else { return }
        let codec = data[0] & 0x0F
        guard codec == 7 else { return }                 // H.264
        let packetType = data[1]

        if packetType == 0 {                              // avcC
            configureVideo(data.subdata(in: 5..<data.count))
            return
        }
        guard packetType == 1, formatDescription != nil else { return }
        // FLV video tag body：第 3–5 字节是 CompositionTime（有符号 24 位，毫秒）= PTS − DTS。
        // 带 B 帧的流这里非 0（实测 33 / 67 / 100ms 轮换）。显示时间 PTS = DTS + CTS；
        // VT 同步解码按解码顺序输出像素，带 B 帧时与显示顺序不同，因此把 PTS 带到上屏缓冲按 PTS 重排。
        let ctsRaw = (Int32(data[2]) << 16) | (Int32(data[3]) << 8) | Int32(data[4])
        let cts = (ctsRaw & 0x800000) != 0 ? ctsRaw | ~0xFFFFFF : ctsRaw
        let ptsMs = dtsMs + Int64(cts)
        let payload = data.subdata(in: 5..<data.count)

        if useDirectDisplay {
            // 系统解码通道：直投图层，不再等我那条 VT 链
            enqueueDirect(payload)
            // 同时仍跑 VT，只为封面/截图/录制拿到像素
            videoQueue.async { [weak self] in self?.decodeToPicture(payload, dtsMs: dtsMs, ptsMs: ptsMs, presentIt: false) }
        } else {
            videoQueue.async { [weak self] in self?.decodeToPicture(payload, dtsMs: dtsMs, ptsMs: ptsMs, presentIt: true) }
        }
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

    private func decodeToPicture(_ avcc: Data, dtsMs: Int64, ptsMs: Int64, presentIt: Bool = true) {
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

        if decodeErrors == 0, presentedCount == 0 {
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
            // 无论是否走直投，解码出的像素都要喂给截图/录制/封面：
            // 直投只负责上屏，VT 这一路专门负责"取像素"，两者解耦。
            self.processPixel(pb)
            if presentIt { self.enqueuePixel(pb, ptsMs: ptsMs) }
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

    /// 直接把 AVCC 样本丢给 AVSampleBufferDisplayLayer，由系统解码并显示
    private func enqueueDirect(_ payload: Data) {
        guard let fd = formatDescription,
              let layer = displayView.layer as? AVSampleBufferDisplayLayer,
              let bb = makeBlockBuffer(payload) else { return }
        var size = payload.count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(CACurrentMediaTime() * 1000), timescale: 1000),
            decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let st = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: fd,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
        guard st == noErr, let s = sb else {
            directErrors += 1
            if directErrors <= 3 { AppLog.shared.log("直投样本创建失败 st=\(st)") }
            return
        }
        // H264 IDR：AVCC 第一个 NAL 的 header 低 5 位 = 5
        let isKeyframe = payload.count > 4 && (payload[4] & 0x1F) == 5
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if layer.status == .failed { layer.flush() }
            // 积压丢帧（照 ffplay -framedrop）：图层来不及消费时丢非关键帧，
            // 遇到关键帧则清空队列从关键帧重开，保证实时性
            if !layer.isReadyForMoreMediaData {
                if !isKeyframe {
                    self.droppedFrames += 1
                    if self.droppedFrames <= 3 {
                        AppLog.shared.log("积压丢帧 #\(self.droppedFrames)")
                    }
                    return
                }
                layer.flush()
                AppLog.shared.log("积压严重，清空后从关键帧重开")
            }
            layer.enqueue(s)
            self.directCount += 1
            if self.directCount <= 3 {
                AppLog.shared.log("直投上屏 #\(self.directCount) \(payload.count) 字节 lsize=\(Int(self.displayView.bounds.width))x\(Int(self.displayView.bounds.height))")
            }
        }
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

    // MARK: 渲染节奏：抖动缓冲 + 定时逐帧上屏

    /// VT 解码输出回调（videoQueue 上）→ 按流 PTS 进有序抖动缓冲，由 pacer 定时器到点逐帧入队显示层。
    /// - Parameter ptsMs: 该输出帧的流显示时间戳（DTS + CTS，毫秒）
    private func enqueuePixel(_ imageBuffer: CVImageBuffer, ptsMs: Int64) {
        guard !paused else { return }
        pacerLock.lock()
        // 插入排序：按 PTS 升序放入（带 B 帧时输出顺序与显示顺序不同）
        var idx = pacerBuffer.count
        while idx > 0, pacerBuffer[idx - 1].ptsMs > ptsMs { idx -= 1 }
        pacerBuffer.insert((ptsMs: ptsMs, image: imageBuffer), at: idx)
        // 缓冲上限：超过则丢最旧的帧，控制延迟与内存
        while pacerBuffer.count > pacerMaxFrames {
            pacerBuffer.removeFirst()
            pacerDropped += 1
        }
        if pacerBuffer.count > pacerMaxBuffer { pacerMaxBuffer = pacerBuffer.count }
        let needStart = pacerTimer == nil
        pacerLock.unlock()
        if needStart { startPacer() }
    }

    /// 启动上屏定时器：约 240Hz 轮询，到点的帧才入队，节奏由时间线决定而非解码回调到达时刻。
    private func startPacer() {
        pacerLock.lock()
        if pacerTimer != nil { pacerLock.unlock(); return }
        let t = DispatchSource.makeTimerSource(queue: pacerQueue)
        t.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in self?.pacerTick() }
        pacerTimer = t
        // 持锁 resume：保证 stopPacer 不会在 resume 之前 cancel 一个挂起的 timer
        t.resume()
        pacerLock.unlock()
        AppLog.shared.log("上屏节奏器已启动")
    }

    private func stopPacer() {
        pacerLock.lock()
        let t = pacerTimer
        pacerTimer = nil
        pacerBuffer.removeAll()
        pacerAnchored = false
        pacerUnderrun = false
        pacerLock.unlock()
        t?.cancel()
    }

    /// 重新锚定上屏节奏（恢复播放 / 图层重置 / 回前台 / 切换显示层后调用）
    private func resetPacer(reason: String) {
        pacerLock.lock()
        let wasAnchored = pacerAnchored
        pacerAnchored = false
        pacerUnderrun = false
        pacerLock.unlock()
        if wasAnchored { AppLog.shared.log("上屏节奏复位（\(reason)）") }
    }

    /// 定时器回调（pacerQueue）：把到点的帧逐帧交给显示层；落后过多时重新锚定。
    private func pacerTick() {
        let now = CACurrentMediaTime()
        var framesToPresent: [CVImageBuffer] = []
        pacerLock.lock()
        if paused || !running {
            pacerLock.unlock()
            return
        }
        if !pacerAnchored {
            if let head = pacerBuffer.first {
                pacerAnchored = true
                pacerBasePtsMs = head.ptsMs
                pacerHostAnchor = now + pacerLead
            } else {
                pacerLock.unlock()
                return
            }
        }
        if pacerBuffer.isEmpty {
            // 抖动缓冲被抽空（回调成簇空档超过提前量）：标记欠载
            pacerUnderrun = true
            pacerLock.unlock()
            return
        }
        if pacerUnderrun {
            // 欠载后第一帧到达：重新建立缓冲余量，从当前帧起按新锚点排期
            if let head = pacerBuffer.first {
                pacerUnderrun = false
                pacerBasePtsMs = head.ptsMs
                pacerHostAnchor = now + pacerLead
                pacerRebases += 1
            }
            pacerLock.unlock()
            return
        }
        // 帧间隔估计：每累计约 1 秒用 PTS 跨度 / 帧数 更新一次（成簇到达不影响平均值）
        if pacerLastIntervalAt == 0 { pacerLastIntervalAt = now }
        if now - pacerLastIntervalAt >= 1.0, pacerBuffer.count >= 2,
           let first = pacerBuffer.first, let last = pacerBuffer.last,
           last.ptsMs > first.ptsMs {
            let avg = Double(last.ptsMs - first.ptsMs) / Double(pacerBuffer.count - 1)
            if avg >= 8, avg <= 120 { pacerIntervalMs = pacerIntervalMs * 0.5 + avg * 0.5 }
            pacerLastIntervalAt = now
        }
        // 按流 PTS 排期：due = 锚点主机时刻 + (head.pts − 锚点 pts)
        while let head = pacerBuffer.first {
            let due = pacerHostAnchor + Double(head.ptsMs - pacerBasePtsMs) / 1000.0
            if due > now { break }
            if now - due > pacerLateLimit {
                // 落后过多（卡顿 / 断流 / 暂停后恢复）：旧时间线作废，从当前帧立即重新起步
                pacerAnchored = true
                pacerBasePtsMs = head.ptsMs
                pacerHostAnchor = now
                pacerRebases += 1
                pacerLateFrames += 1
                continue
            }
            pacerBuffer.removeFirst()
            framesToPresent.append(head.image)
            // 一次最多补 2 帧，避免定时器被长任务耽误后连发一串
            if framesToPresent.count >= 2 { break }
        }
        pacerLock.unlock()
        for img in framesToPresent { presentPixelToLayer(img) }
    }

    /// 把一帧解码好的像素立即入队显示层（PTS 取当前时刻，图层不挂 timebase，入队即显示）
    private func presentPixelToLayer(_ imageBuffer: CVImageBuffer) {
        let w = CVPixelBufferGetWidth(imageBuffer)
        let h = CVPixelBufferGetHeight(imageBuffer)
        guard !paused else { return }
        guard let layer = displayView.layer as? AVSampleBufferDisplayLayer else {
            if presentedCount < 1 { AppLog.shared.log("displayView.layer 不是 AVSampleBufferDisplayLayer") }
            return
        }

        var fd: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: imageBuffer,
            formatDescriptionOut: &fd)
        guard let desc = fd else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(CACurrentMediaTime() * 1000), timescale: 1000),
            decodeTimeStamp: .invalid)

        var sb: CMSampleBuffer?
        let st = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: imageBuffer,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sb)
        guard st == noErr, let sample = sb else {
            if presentedCount < 1 { AppLog.shared.log("上屏样本创建失败 st=\(st)") }
            return
        }

        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            layer.flush()
            AppLog.shared.log("图层已重置 status=\(layer.status.rawValue) needFlush=\(layer.requiresFlushToResumeDecoding)")
        }
        if presentedCount < 3 {
            AppLog.shared.log("上屏 #\(presentedCount + 1) 尺寸=\(Int(w))x\(Int(h)) ready=\(layer.isReadyForMoreMediaData) lsize=\(Int(displayView.bounds.width))x\(Int(displayView.bounds.height))")
        }
        if layer.isReadyForMoreMediaData {
            layer.enqueue(sample)
            framesDecoded += 1
            presentedCount += 1
        } else {
            sampleLock.lock()
            if pendingSample != nil {
                pacerLock.lock()
                pacerDropped += 1
                pacerLock.unlock()
            }
            pendingSample = sample
            sampleLock.unlock()
        }
    }

    private func flushPending() {
        guard !paused else { return }
        guard let layer = displayView.layer as? AVSampleBufferDisplayLayer,
              layer.isReadyForMoreMediaData else { return }
        sampleLock.lock()
        let sb = pendingSample
        pendingSample = nil
        sampleLock.unlock()
        guard let s = sb else { return }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(s)
        framesDecoded += 1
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
        sampleLock.lock()
        pendingSample = nil
        sampleLock.unlock()
        lastPixelSize = .zero
        decodeErrors = 0
    }

    // MARK: 音频

    private func ingestAudio(_ data: Data) {
        guard data.count >= 2 else { return }
        let format = data[0] >> 4
        guard format == 10 else { return }               // AAC
        let packetType = data[1]
        if packetType == 0 {
            configureAudio(data.subdata(in: 2..<data.count))
            return
        }
        guard converter != nil else { return }
        decodeAAC(data.subdata(in: 2..<data.count))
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
        aacInputFormat = inFmt
        sampleRate = inFmt.sampleRate
        channels = inFmt.channelCount
        // 输出格式：PCM float，采样率/声道跟随输入
        guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: inFmt.sampleRate,
                                         channels: inFmt.channelCount,
                                         interleaved: false) else { return }
        pcmFormat = outFmt
        guard let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            AppLog.shared.log("音频转换器创建失败，跳过音频")
            return
        }
        converter = conv
        AppLog.shared.log("AVAudioConverter 建好 采样率=\(inFmt.sampleRate) ch=\(inFmt.channelCount)")
        startEngine()
    }

    private func startEngine() {
        guard !audioReady, let fmt = pcmFormat else { return }
        let e = AVAudioEngine()
        let p = AVAudioPlayerNode()
        e.attach(p)
        e.connect(p, to: e.mainMixerNode, format: fmt)
        do {
            try e.start()
            p.play()
            engine = e
            node = p
            audioReady = true
            audioMixerVolume = { [weak p] v in p?.volume = v }
            AppLog.shared.log("音频引擎已启动 采样率=\(sampleRate) 声道=\(channels)")
        } catch {
            setState(.failed, "音频引擎启动失败：音频输出设备可能被占用，请重启 App 后重试")
        }
    }

    /// 无音轨时的静音保活（后台录屏依赖）
    private func startSilentKeepAlive() {
        guard !audioReady else { return }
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
            engine = e
            node = p
            audioReady = true
            audioMixerVolume = { [weak p] v in p?.volume = v }
            AppLog.shared.log("已启用静音保活")
        } catch {
            AppLog.shared.log("静音保活启动失败")
        }
    }

    private func decodeAAC(_ input: Data) {
        guard let conv = converter, let p = node, let outFmt = pcmFormat,
              let inFmt = aacInputFormat, !paused else { return }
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
            p.scheduleBuffer(outBuf, completionHandler: nil)
            if recorder.isRecording { recorder.append(audio: outBuf) }
        } else {
            audioDecodeFails += 1
            if audioDecodeFails <= 3 {
                AppLog.shared.log("AVAudioConverter解码 status=\(status.rawValue) err=\(err?.localizedDescription ?? "无") 输入=\(input.count)")
            }
        }
    }

    private func teardownAudio() {
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        audioReady = false
        converter = nil
        aacInputFormat = nil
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
