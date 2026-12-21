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
    /// 本次停止是否由 App 进入后台且“保持后台播放”关闭（无 PiP 接管）触发；矩阵据此区分后台停播与普通断流/手动停止。
    private(set) var stoppedByBackgroundPolicy = false
    var onState: ((State, String?) -> Void)?
    var onStats: ((Double, Int) -> Void)?      // fps、累计字节
    /// 累计收到的字节数（矩阵算总流量用）
    var totalBytesReceived: Int { bytesReceived }
    var onSpeed: ((Double) -> Void)?           // 实时网速 KB/s
    var onPlaying: ((Bool) -> Void)?
    var onMetrics: ((PlaybackMetrics) -> Void)?
    var onFirstFrame: (() -> Void)?
    /// 宿主自己的真实首帧观察者（矩阵格封面占位用）；与 onFirstFrame 并行通知，不会被领养单播控制器覆盖。
    var onFirstFrameObserver: (() -> Void)?
    var onPictureInPictureStarted: (() -> Void)?
    var onPictureInPictureFailed: ((String) -> Void)?
    /// 后台播放保活关闭且没有 PiP 接管时，由播放器通知宿主页面立即关闭。
    var onBackgroundStop: (() -> Void)?

    /// 原生内核只做直播
    private(set) var isLive = true
    private(set) var elapsed: Double = 0
    /// KSMEPlayer 的 currentPlaybackTime（相对本次播放起点；真机已证非开播时间）。
    private(set) var playbackTime: TimeInterval = 0
    /// 未减 FFmpeg start_time 的原始主时钟，以及该 start_time 起点（秒）；用于胶囊“开播时间”候选与诊断。
    private(set) var rawMediaClockTime: TimeInterval = 0
    private(set) var playbackTimeOrigin: TimeInterval = 0
    private var requestedPlaybackRate: Float = 1
    private var startedAt: Date?
    var isLiveStream: Bool { isLive }
    var elapsedSeconds: Double { elapsed }
    private(set) var paused = false

    /// 当前上屏目标。矩阵格与单播页各自持有 displayView，进入/退出单播时切换绑定，
    /// 避免同一个 UIView 在两个视图层级间转移导致 returns 后显示空白/尺寸错乱。
    var displayView = SBDisplayView()
    /// 当前播放后端。KSMEPlayer spike 通过后默认切到新内核；旧内核保留为 rollback。
    private enum Backend { case legacy, ksme }
    private var backend: Backend = .legacy
    private lazy var ksAdapter = KSMEPlayerAdapter()
    static var useKSMEPlayerForNativeLive = true
    /// 纯 UIKit 播放页由 KSPlayer 原生 true 路径负责 PiP 的 pop/dismiss 与恢复；
    /// SwiftUI 矩阵领养页保持 false（默认），两条路线不混用。
    var pipPopsPlayerPage = false
    var isKSBackend: Bool { backend == .ksme }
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
    /// 音频排期（主线程）：PCM 按“流时间戳 + directOffsetMs”换算出的主机时刻排给 AVAudioPlayerNode，
    /// 与视频直投共用同一个 directOffsetMs，音画落在同一条时间线上。
    private var audioScheduled = 0
    private var audioDroppedStale = 0
    private var audioResyncs = 0
    private var audioLatePlayed = 0
    private var audioStatAt: Double = 0
    private var audioLeadMsLast: Double = 0
    /// 音频连续排期：下一包应接的主机时刻（毫秒）。连续流用 at:nil 紧接上一包（采样级无缝），
    /// 断点 / 偏移变化后用绝对主机时刻对齐到映射时刻。
    private var audioNextHostMs: Double = 0
    private var audioRunActive = false
    private var audioDroppedOverlap = 0
    /// 一个 AAC 包解出的 PCM 时长（毫秒），作为排期提前量的一部分
    private var audioFrameMs: Double = 0
    private var audioNewestTsMs: Int64 = Int64.min
    /// 到达余量样本：margin = 到达时刻 − 流时间戳（同一时间线，仅相对值有意义）
    private struct MarginSample {
        let arr: Double
        let margin: Double
        let stream: Int64
        let audio: Bool
    }
    private var marginSamples: [MarginSample] = []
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
    /// KSME 当前段真实 finish 结果（矩阵关闭/缩容时用它保活 player 直到落盘回调，不代替现有 HUD 回调）。
    var onRecordingResult: ((URL?, Double, String?) -> Void)?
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
    /// 直播非 KS 后端的统一 PiP 管理器；KS 后端仍由 KSMEPlayerAdapter 走内置 PiP。
    var pipManager: UnifiedPictureInPictureController?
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
    /// 主显示通道：压缩帧直投 AVSampleBufferDisplayLayer，由系统解码并按 PTS 重排显示。
    /// 以下直投状态只在主线程读写（enqueueDirect 把帧投递到主线程后再入队）。
    private var useDirectDisplay = true
    private var directPending: [DirectFrame] = []
    /// 图层刚建立 / 重置 / 失败后必须先等到关键帧才能喂
    private var directWaitingKey = true
    /// 是否已把流时间线锚定到主机时钟（偏移 directOffsetMs）
    private var directAnchored = false
    /// 流时间 → 主机时钟的偏移（毫秒）：主机时刻 = 流时间 + directOffsetMs
    private var directOffsetMs: Int64 = 0
    /// 实测帧间隔（DTS 差的滑动平均，毫秒），用于图层忙时的重试间隔
    private var directFrameMs: Double = 0
    private var directLastDtsMs: Int64?
    private var directDelivered = 0
    private var directSkipped = 0
    private var directFlushes = 0
    private var directRecoveries = 0
    private var directEnqueueFails = 0
    private var directLateFrames = 0
    private var directDrainScheduled = false
    private var directGeneration = 0
    private var directStatAt: Double = 0
    /// 关键帧映射后的显示时刻离“现在”超过这个余量 → 判定为积压（服务器灌入的旧画面 / 卡顿堆积）
    private let directMaxLeadMs: Double = 2000.0
    /// 关键帧映射时刻已过去超过这个值 → 时间线过期，重锚
    private let directMaxLateMs: Double = 500.0
    /// 实测到达余量的取样窗口（毫秒，主机时钟）
    private let directMarginWindowMs: Double = 5000.0
    /// 样本的流时间与已收到的最新流时间相差不超过这个值才算“实时边缘”（排除起播积压的旧包）
    private let directMarginLiveTolMs: Int64 = 1000
    /// O 比实测需要值大出超过这个量才在关键帧回收（避免抖动来回清图层）
    private let directShrinkToleranceMs: Double = 100.0
    /// 已收到的最新视频 PTS（流时间毫秒）
    private var directNewestPtsMs: Int64 = Int64.min

    /// 一帧待直投的压缩数据（解码顺序）
    private struct DirectFrame {
        let dtsMs: Int64
        let ptsMs: Int64
        let key: Bool
        let payload: Data
        let format: CMVideoFormatDescription
        /// 到达时刻（主机时钟毫秒），收到包时记下
        let arrMs: Double
    }
    private var playStartedAt: Date?
    /// 是否已试过"token 挂 app 上"这种连法
    private var triedQueryApp = false
    /// 是否允许抓封面（由界面按"自动更新封面 / 是否已有自定义封面"设置）
    var allowCoverCapture = true
    /// 当前 Now Playing 标题；由播放页设置，KSME 启动/退后台时用它回填被重建的媒体信息。
    var nowPlayingTitle: String?

    // MARK: 初始化

    /// 后台挂起标志：后台期间暂停断流检测，回前台 flush 显示层恢复
    private var suspended = false
    private var backgroundFinishTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundFinishFallback: DispatchWorkItem?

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
        protectFinishingRecordingInBackground()
        let keepPlayback = backgroundPlaybackEnabled()
        let keepRecording = backgroundRecordingEnabled()
        let wasRecording = isRecordingNow
        if !keepRecording {
            // 后台继续录制关闭：正在录的段一定先封存保存；是否继续播放由后台播放开关/PiP 决定。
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
        if backend == .ksme {
            // 后台继续播放/录制时重写系统媒体信息，保证 Now Playing/灵动岛后台音频指示有效。
            refreshNowPlayingInfo()
        }
    }

    /// 来电等中断可能先要求封存当前段、随后 App 才进后台；即使此时已不算“正在录”，也要给 finishWriting 留完成后台时间。
    private func protectFinishingRecordingInBackground() {
        guard backend == .ksme, !isRecordingNow, ksAdapter.hasFinishingActiveRecording else { return }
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
        if backend == .ksme { return ksAdapter.isPictureInPictureActive }
        return pipManager?.isActive == true
    }

    private func shouldExpectAutomaticPiP() -> Bool {
        let d = UserDefaults.standard
        let auto = d.object(forKey: "backgroundAutoPiP") == nil ? false : d.bool(forKey: "backgroundAutoPiP")
        guard auto, pipSupported else { return false }
        if backend == .ksme { return true }
        return pipManager?.hasController == true
    }

    /// 录制在后台落盘所需的短后台任务；完成后由录制 finish 回调结束，超时兜底。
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
        recordStartedAt = nil
        let fallback = DispatchWorkItem { [weak self] in self?.finishBackgroundFinishTask() }
        backgroundFinishFallback?.cancel()
        backgroundFinishFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: fallback)
    }

    /// PiP 开始时若“后台继续录制”关闭：只保留 PiP 播放，录制停止并保存。
    func handlePictureInPictureStartedForBackgroundPolicy() {
        guard !backgroundRecordingEnabled(), isRecordingNow else { return }
        stopRecordingForBackground("后台继续录制关闭（PiP 接管）")
    }

    @objc private func appDidBecomeActive() {
        suspended = false
        if backend == .ksme { return }
        guard running else { return }
        // 主显示通道本来就是系统解码直投，回前台只需复位节奏（清掉积压、重新锚定，首帧立即显示）。
        // VT 会话在后台可能被挂起失效，重建它继续为截图/录制供像素。
        AppLog.shared.log("后台返回：复位直投节奏 + 重建 VT 会话")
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
        if backend == .ksme {
            ksAdapter.stop()
        }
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
        if backend == .ksme {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.ksAdapter.bindDisplayView(view)
                self.ksAdapter.applyFillMode(self.currentGravity)
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let layer = view.layer as? AVSampleBufferDisplayLayer {
                layer.videoGravity = self.currentGravity
                layer.flush()
            }
            self.resetDirectPlayout(reason: "切换显示层")
            // PiP 若已存在，重新绑定新的显示层，否则 PiP 继续喂旧 layer
            if self.pipManager != nil { _ = self.preparePictureInPicture() }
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
        stoppedByBackgroundPolicy = false
        if Self.useKSMEPlayerForNativeLive, StreamRouting.isNativeLive(url.absoluteString) {
            startKSME(url: url)
            return
        }
        resetForNewStream()
        running = true
        startedAt = Date()
        elapsed = 0
        playbackTime = 0
        rawMediaClockTime = 0
        playbackTimeOrigin = 0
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

    /// KSMEPlayer 后端启动：保留现有 URL registry / 音频会话 / 状态回调约定。
    private func startKSME(url: URL) {
        backend = .ksme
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
        coverPending = true
        bytesReceived = 0
        bytesAtLastTick = 0
        displayView.reset()
        installRecorderLogging()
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
        ksAdapter.usesNavigationPiP = pipPopsPlayerPage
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
        ksAdapter.onPictureInPictureStarted = { [weak self] in
            guard let self else { return }
            self.handlePictureInPictureStartedForBackgroundPolicy()
            // 原生 PiP 由 KSPictureInPictureController.start(view:) 负责 dismiss UIKit 宿主；
            // 这里只强持有播放器，页面消失时 LiveStreamView 凭 pipExitRequested 不 stop。
            LivePlayer.pipRetainedPlayer = self
            self.onPictureInPictureStarted?()
        }
        ksAdapter.onPictureInPictureStopped = { [weak self] in
            guard let self else { return }
            // PiP 结束不要 stop 播放器：KSPlayer 恢复播放页时也是 active true→false，
            // 此时 stop 会让刚恢复的页面黑屏且状态错乱。
            // 只释放额外的强引用：若页面已被 KSPlayer 恢复，ctl 持有播放器继续播；
            // 若页面没恢复，失去强引用后播放器 deinit 会自行 stop。
            if LivePlayer.pipRetainedPlayer === self {
                LivePlayer.pipRetainedPlayer = nil
            }
        }
        ksAdapter.onPictureInPictureFailed = { [weak self] message in
            guard let self else { return }
            DispatchQueue.main.async {
                if LivePlayer.pipRetainedPlayer === self {
                    LivePlayer.pipRetainedPlayer = nil
                }
                AppLog.shared.log(message)
                StreamStore.shared.presentFeedback(message)
                HUD.shared.show(message, seconds: 3)
                self.onPictureInPictureFailed?(message)
            }
        }
    }

    // MARK: - KSMEPlayer 后端桥接（供 LivePlayerCapture 调用）

    var ksIsRecordingNow: Bool { ksAdapter.isRecordingNow }
    var ksIsRecordingFinishing: Bool { ksAdapter.hasFinishingActiveRecording }

    @discardableResult
    func ksStartRecording(to url: URL) -> Bool { ksAdapter.startRecording(to: url) }

    func ksStopRecording() { ksAdapter.stopRecording() }

    func ksSetVolume(_ volume: Float) { ksAdapter.setVolume(volume) }

    func ksApplyFillMode(_ gravity: AVLayerVideoGravity) { ksAdapter.applyFillMode(gravity) }

    func ksStartPiP() {
        // 矩阵领养页可能在播放已经开始后才切到纯 UIKit 宿主，这里按当前宿主重新同步 KSPlayer 的 PiP 导航模式。
        ksAdapter.usesNavigationPiP = pipPopsPlayerPage
        ksAdapter.setPictureInPicture(true)
    }

    func ksStopPiP() { ksAdapter.setPictureInPicture(false) }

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
        if backend == .ksme {
            if LivePlayer.pipRetainedPlayer === self { LivePlayer.pipRetainedPlayer = nil }
            ksAdapter.stop()
            running = false
            unregisterActivePlayback()
            releaseAudioSessionForInstance()
            recordURL = nil
            recordStartedAt = nil
            displayView.reset()
            setState(.idle, nil)
            backend = .legacy
            return
        }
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
        if pipManager?.retainsPageExit(owner: self) != true {
            pipManager?.stop()
            pipManager = nil
        }
        teardownVideo()
        teardownAudio()
        displayView.reset()
        setState(.idle, nil)
    }

    // MARK: 暂停 / 倍速

    /// 暂停 = 画面停在最后一帧（帧继续解码但不显示）；继续时时间线对齐到当前时刻，下一帧立即显示
    func togglePlay() {
        if backend == .ksme {
            paused.toggle()
            refreshNowPlayingInfo()
            Task { @MainActor [weak self] in self?.ksAdapter.setPaused(self?.paused ?? false) }
            AppLog.shared.log(paused ? "暂停" : "继续")
            return
        }
        paused.toggle()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.directReanchorOnResume = !self.paused
        }
        AppLog.shared.log(paused ? "暂停" : "继续")
    }

    /// 直播没有可拖动的时间轴；点播走 AVPlayer 那一路
    func seekBy(_ seconds: Double) {
        AppLog.shared.log("直播不支持进度调节（\(seconds) 秒）")
    }

    func setRate(_ r: Float) {
        let clamped = min(2.0, max(0.5, r))
        requestedPlaybackRate = clamped
        guard backend == .ksme else {
            // 起播前先记住，startKSME 配置时交给 KSMEPlayer/音频输出；legacy 内核不支持。
            AppLog.shared.log("已记录直播倍速 \(clamped)x（KSME 后端生效）")
            return
        }
        ksAdapter.setPlaybackRate(clamped)
        AppLog.shared.log("直播倍速 \(clamped)x")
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
        guard !audioReady else { return }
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
        // 主显示路径：压缩帧按解码顺序直投系统显示层，由系统解码并按 PTS 重排显示。
        // 到达时刻在这里（网络线程）记下，后面的排队/锚定都在主线程做。
        let key = containsIDR(payload)
        let frame = DirectFrame(dtsMs: dtsMs, ptsMs: ptsMs, key: key, payload: payload, format: fd,
                                arrMs: CACurrentMediaTime() * 1000.0)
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

    // MARK: 压缩帧直投（主显示路径，主线程）
    //
    // 结构照 Moonlight / AVSampleBufferDisplayLayer 规范：
    //   压缩帧（AVCC）按解码顺序 enqueue 给图层，系统解码、系统按 output PTS 重排显示。
    // 每帧带 PTS = DTS + CTS 与 DTS 两个时间戳（按解码顺序成对给出），再整体加上一个偏移
    // 映射到主机时钟（图层无 controlTimebase 时按 mach_absolute_time 解释时间戳）。
    //
    // directOffsetMs（O）是“流时间线在主机时钟上的映射”：映射后的显示时刻 = 流时间 + O。
    // 音频排期（schedulePCM）用的是同一个 O，所以音画天然在同一条时间线上。
    // O 的取值来自实测到达余量，只在“需要更多余量”或关键帧上更新：
    //   margin = 到达时刻 − 流时间戳。同一流时间下 margin 越大表示到得越晚（余量越小），
    //   映射提前量 lead = O − margin，所以 O 必须不小于“最紧的那个 margin”才不会有帧迟到。
    //   在最近 directMarginWindowMs 内、且流时间接近已收到的最新流时间（directMarginLiveTolMs 内）的
    //   音视频样本里，取最大的 margin 作为基准，再加一帧视频间隔 + 一个音频包时长：
    //   这样刚好覆盖实测到的最晚到达，并给显示与音频起播各留一帧/一包的余量。
    //   比这个基准多出来的余量就是实测的抗抖动缓冲，不做任何写死的猜测。
    //   - 需要更多余量（O 变大）：任意帧都可以加（只增不减），加的量受“已入队、尚未显示的更高 PTS 帧”
    //     限制，这一帧的映射时刻不会越过它们，B 帧重排顺序不被打乱。O 变大等于把这一帧及其后的帧
    //     整体往后推一点（最多推到刚好覆盖实测最晚到达），后续帧因此不再迟到；已排进引擎的 PCM 不追回，
    //     新包按新 O 映射到更晚的主机时刻，自然接在后面。
    //   - 余量过多（O 比实测值大超过 directShrinkToleranceMs）：只在关键帧回收，清图层并从该 IDR 重锚，
    //     音频把尚未开始播放的 PCM 取消、从该流时间点重排。
    //   - 积压（关键帧映射时刻超前超过 directMaxLeadMs）：服务器起播灌入的旧画面 / 卡顿堆积，
    //     清图层并从该 IDR 跳到实测的实时位置；音频同样丢弃过期包并取消未播的旧 PCM。
    // 这样视频显示间隔等于流自己的 PTS 间隔，不再出现“迟到帧被立即显示 → 成簇跳出 → 加速感”。

    private var directLateAdjust = 0
    private var directJitterAddedMs: Double = 0
    private var directGrowCount = 0
    private var directGrowMs: Double = 0
    private var directShrinkCount = 0
    private var directConcealed = 0
    /// 已送进图层、映射时刻还没到的帧（ptsMs, mappedMs）：中途加偏移时不能越过它们
    private var directLayerFrames: [(pts: Int64, mapped: Double)] = []
    /// 暂停后继续：下一帧到达时把时间线对齐到当前时刻
    private var directReanchorOnResume = false
    /// 最近 directMarginWindowMs 内音视频样本的最大到达余量（只算流时间接近最新流时间的）
    private func measuredOffsetMs(anchorPtsMs: Int64, anchorArrMs: Double) -> Int64 {
        var best = anchorArrMs - Double(anchorPtsMs)
        let cutoff = anchorArrMs - directMarginWindowMs
        for s in marginSamples {
            if s.arr < cutoff { continue }
            let newest: Int64
            if s.audio {
                if audioNewestTsMs == Int64.min { continue }
                newest = audioNewestTsMs
            } else {
                if directNewestPtsMs == Int64.min { continue }
                newest = directNewestPtsMs
            }
            guard newest - s.stream <= directMarginLiveTolMs else { continue }
            if s.margin > best { best = s.margin }
        }
        return Int64((best + directFrameMs + audioFrameMs).rounded())
    }

    private func recordMargin(arrMs: Double, streamMs: Int64, audio: Bool) {
        marginSamples.append(MarginSample(arr: arrMs, margin: arrMs - Double(streamMs), stream: streamMs, audio: audio))
        let cutoff = arrMs - directMarginWindowMs
        if let first = marginSamples.first, first.arr < cutoff {
            marginSamples.removeAll { $0.arr < cutoff }
        }
    }

    /// 跳转 / 重锚时用：清空视频图层待显示帧，并把音频节点里尚未播放的 PCM 作废，后续包按新 O 重新排。
    /// 暂停后继续只重排时间线、不清图层（图层里是暂停期间解码的参考链，清了 P 帧就解不出来了）。
    private func resyncPlayout(reason: String, now: Double, flushVideo: Bool = true) {
        if flushVideo {
            if let layer = displayView.layer as? AVSampleBufferDisplayLayer { layer.flush() }
            directPending.removeAll()
            directLayerFrames.removeAll()
            directGeneration &+= 1
            directDrainScheduled = false
        }
        audioResyncs += 1
        audioRunActive = false
        audioNextHostMs = 0
        if let p = node, audioReady {
            p.stop()
            // stop 会清空已排但未播的缓冲；下一包 schedulePCM 时按新 O 的映射时刻重新排并 play
        }
        AppLog.shared.log(String(format: "音画重锚（%@）O=%lldms %@", reason, directOffsetMs,
                                 flushVideo ? "已清视频队列与未播音频" : "已清未播音频、保留视频参考链"))
    }

    /// 网络线程 → 主线程：压缩帧入直投队列（按到达顺序 = 解码顺序）
    private func enqueueDirect(_ frame: DirectFrame) {
        guard running else { return }
        // 帧间隔实测（DTS 差），用于图层忙时的重试间隔
        if let last = directLastDtsMs {
            let d = Double(frame.dtsMs - last)
            if d >= 2, d <= 250 {
                directFrameMs = directFrameMs == 0 ? d : directFrameMs * 0.9 + d * 0.1
            }
        }
        directLastDtsMs = frame.dtsMs

        if directWaitingKey {
            guard frame.key else {
                directSkipped += 1
                return
            }
            directWaitingKey = false
            directAnchored = false
            AppLog.shared.log("直投等到关键帧，开始上屏")
        }

        let now = frame.arrMs
        // 到达余量样本（只用于关键帧决策）
        if directNewestPtsMs == Int64.min || frame.ptsMs > directNewestPtsMs { directNewestPtsMs = frame.ptsMs }
        recordMargin(arrMs: now, streamMs: frame.ptsMs, audio: false)
        // 已解码、还没送进图层的帧也算“已收到”：图层忙时队列里的是解码顺序，取最大 PTS 作为最新流时间
        var newest = directNewestPtsMs
        for f in directPending where f.ptsMs > newest { newest = f.ptsMs }
        directNewestPtsMs = newest

        if !directAnchored {
            // 首个关键帧：按实测余量定初始 O（含一帧间隔与一个音频包时长），随后每帧都不迟到
            directOffsetMs = measuredOffsetMs(anchorPtsMs: frame.ptsMs, anchorArrMs: now)
            directAnchored = true
            AppLog.shared.log(String(format: "直投锚定 O=%lldms 首帧 lead=%.0fms frame=%.1fms audioPkt=%.1fms",
                                     directOffsetMs, Double(frame.ptsMs + directOffsetMs) - now, directFrameMs, audioFrameMs))
        } else if directReanchorOnResume, !paused {
            // 暂停期间帧照常解码（标记不显示），参考链完整；继续时把时间线对齐到当前时刻
            directReanchorOnResume = false
            directOffsetMs = Int64((now - Double(frame.ptsMs)).rounded()) + Int64((directFrameMs + audioFrameMs).rounded())
            resyncPlayout(reason: "继续播放", now: now, flushVideo: false)
        } else if frame.key, !paused {
            let lead = Double(frame.ptsMs + directOffsetMs) - now
            let target = measuredOffsetMs(anchorPtsMs: frame.ptsMs, anchorArrMs: now)
            if lead > directMaxLeadMs || lead < -directMaxLateMs {
                // 积压 / 时间线过期：跳到实测实时位置（实测余量 + 一帧视频 + 一包音频的起播余量）
                directOffsetMs = target
                directFlushes += 1
                AppLog.shared.log(String(format: "直投重锚（关键帧 lead=%.0fms → O=%lldms）flush=%d", lead, directOffsetMs, directFlushes))
                resyncPlayout(reason: "重锚", now: now)
            } else if target > directOffsetMs {
                // 实测需要更多余量：加，但不超过“已入队、还没显示的更高 PTS 帧”留给这一帧的空间
                growOffset(need: target - directOffsetMs, ptsMs: frame.ptsMs, key: true)
                // 音频不在这里打断：已排进引擎的 PCM 继续按原时间线放；后续新包按新 O 映射到
                // 更晚的主机时刻，自然接在已排的采样之后，不会重叠。
            } else if Double(directOffsetMs - target) > directShrinkToleranceMs {
                // 余量过多：回收，清图层从该 IDR 重锚，音频同步重排
                let delta = Double(directOffsetMs - target)
                directOffsetMs = target
                directShrinkCount += 1
                AppLog.shared.log(String(format: "直投回收余量（关键帧 lead=%.0fms → O=%lldms -%.0fms）", lead, directOffsetMs, delta))
                resyncPlayout(reason: "回收余量", now: now)
            }
        } else if !paused, !frame.key, directAnchored {
            // 非关键帧也可以加余量（只增不减）：某一帧到晚了，就把这一帧及其后的帧整体往后推一点，
            // 让后面的帧不至于跟着迟到。加的量受已入队、尚未显示的更高 PTS 帧限制，
            // 保证这一帧的映射时刻不会越过它们（B 帧重排顺序不被打乱）。
            let target = measuredOffsetMs(anchorPtsMs: frame.ptsMs, anchorArrMs: now)
            if target > directOffsetMs {
                growOffset(need: target - directOffsetMs, ptsMs: frame.ptsMs, key: false)
            }
        }

        directPending.append(frame)
        drainDirectPending()
    }

    /// 把偏移 O 增加 delta（受已入队未显示帧的 PTS 间距限制），只增不减
    private func growOffset(need: Int64, ptsMs: Int64, key: Bool) {
        var cap = Int64.max
        for e in directLayerFrames where e.pts > ptsMs {
            cap = min(cap, e.pts - ptsMs)
        }
        let delta = min(need, max(0, cap))
        guard delta > 0 else { return }
        directOffsetMs += delta
        directGrowCount += 1
        directGrowMs += Double(delta)
        directLateAdjust += 1
        directJitterAddedMs += Double(delta)
        if directGrowCount <= 12 || key {
            AppLog.shared.log(String(format: "直投加余量（%@帧 → O=%lldms +%lldms，需%lldms 上限%lldms）",
                                     key ? "关键" : "非关键", directOffsetMs, delta, need, cap == Int64.max ? -1 : cap))
        }
    }

    /// 主线程：把待送帧按顺序喂给图层；图层忙就保留（不丢 P 帧，不破坏参考链），稍后重试
    private func drainDirectPending() {
        guard running, directAnchored, !directWaitingKey else { return }
        guard let layer = displayView.layer as? AVSampleBufferDisplayLayer else { return }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            layer.flush()
            directRecoveries += 1
            AppLog.shared.log("直投图层已重置 status=\(layer.status.rawValue) needFlush=\(layer.requiresFlushToResumeDecoding)")
            // 图层重置后内部状态已清空：丢掉手里的帧，等下一个关键帧重新锚定
            directPending.removeAll()
            directWaitingKey = true
            directAnchored = false
            // 音频同步作废：未播的 PCM 取消，等重新锚定后按新 O 再排
            audioRunActive = false
            audioNextHostMs = 0
            if let p = node, audioReady { p.stop() }
            return
        }
        while !directPending.isEmpty {
            let frame = directPending[0]
            guard layer.isReadyForMoreMediaData else {
                scheduleDirectDrain()
                break
            }
            let now = CACurrentMediaTime() * 1000.0
            let mappedPts = Double(frame.ptsMs + directOffsetMs)
            guard let sb = makeDirectSample(frame) else {
                directPending.removeFirst()
                continue
            }
            // 映射时刻已经过去超过一帧：这帧已错过显示时机，标记为解码但不显示（不破坏参考链），
            // 避免系统把迟到帧立即显示造成“成簇跳出”。
            let missed = mappedPts < now - max(directFrameMs, 1)
            if !paused {
                if missed { directConcealed += 1 } else if mappedPts < now { directLateFrames += 1 }
            }
            if paused || missed {
                // 暂停：帧照常解码保持参考链，但标记不显示，画面停在最后一帧；继续后立即可播
                CMSetAttachment(sb, key: kCMSampleAttachmentKey_DoNotDisplay,
                                value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate)
            }
            layer.enqueue(sb)
            if !missed {
                directLayerFrames.append((pts: frame.ptsMs, mapped: mappedPts))
            }
            directPending.removeFirst()
            directDelivered += 1
            if !missed {
                presentedCount += 1
                framesDecoded += 1
            }
            if directDelivered <= 3 {
                AppLog.shared.log(String(format: "直投上屏 #%d %d 字节 key=%d lead=%.0fms lsize=%dx%d",
                                         directDelivered, frame.payload.count, frame.key ? 1 : 0,
                                         mappedPts - now, Int(displayView.bounds.width), Int(displayView.bounds.height)))
            }
        }
        // 只保留映射时刻还没到的帧（已显示的不可能再被新帧越过）
        let checkNow = CACurrentMediaTime() * 1000.0
        directLayerFrames.removeAll { $0.mapped <= checkNow }
        logDirectStatsIfNeeded()
    }

    /// 图层暂时不收时，隔一个实测帧间隔的一小部分再试（主线程一次性重试，不轮询）
    private func scheduleDirectDrain() {
        guard !directDrainScheduled else { return }
        directDrainScheduled = true
        let gen = directGeneration
        let delay = max(0.001, min(0.004, (directFrameMs > 0 ? directFrameMs : 16) / 1000.0 / 4.0))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            guard self.directGeneration == gen else { return }
            self.directDrainScheduled = false
            self.drainDirectPending()
        }
    }

    /// 用流的 PTS / DTS（加同一偏移映射到主机时钟）建压缩样本
    private func makeDirectSample(_ frame: DirectFrame) -> CMSampleBuffer? {
        guard let bb = makeBlockBuffer(frame.payload) else { return nil }
        var size = frame.payload.count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: frame.ptsMs + directOffsetMs, timescale: 1000),
            decodeTimeStamp: CMTime(value: frame.dtsMs + directOffsetMs, timescale: 1000))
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
        let headLead: Double = directPending.first.map { Double($0.ptsMs + directOffsetMs) - now } ?? 0
        let target = directAnchored ? measuredOffsetMs(anchorPtsMs: directNewestPtsMs, anchorArrMs: now) : directOffsetMs
        let targetLead = Double(directNewestPtsMs + target) - now
        AppLog.shared.log(String(format: "直投 enq=%d skip=%d pending=%d frame=%.1fms lead=%.0fms late=%d conceal=%d adjust=%d(+%.0fms) flush=%d grow=%d(+%.0fms) shrink=%d recover=%d fail=%d | O=%lldms target=%.0fms newestLead=%.0fms marginN=%d",
                                 directDelivered, directSkipped, directPending.count, directFrameMs,
                                 headLead, directLateFrames, directConcealed, directLateAdjust, directJitterAddedMs,
                                 directFlushes, directGrowCount, directGrowMs, directShrinkCount, directRecoveries, directEnqueueFails,
                                 directOffsetMs, Double(target), targetLead, marginSamples.count))
    }

    /// 主线程：复位直投状态（新流 / 回前台 / 切换显示层 / 继续播放）
    private func resetDirectPlayout(reason: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.resetDirectPlayout(reason: reason) }
            return
        }
            directPending.removeAll()
            directLayerFrames.removeAll()
            directWaitingKey = true
        directAnchored = false
        directOffsetMs = 0
        directReanchorOnResume = false
        directLateAdjust = 0
        directJitterAddedMs = 0
        directGrowCount = 0
        directGrowMs = 0
        directShrinkCount = 0
        directConcealed = 0
        directLayerFrames.removeAll()
        directNewestPtsMs = Int64.min
        marginSamples.removeAll()
        directFrameMs = 0
        directLastDtsMs = nil
        directDelivered = 0
        directSkipped = 0
        directFlushes = 0
        directRecoveries = 0
        directEnqueueFails = 0
        directLateFrames = 0
        directDrainScheduled = false
        directGeneration &+= 1
        directStatAt = 0
        audioRunActive = false
        audioNextHostMs = 0
        if running {
            AppLog.shared.log("直投复位（\(reason)）")
        }
    }

    /// 停止直投（stop / deinit）：清空队列，不再接收帧
    private func stopDirectPlayout() {
        directPending.removeAll()
        directLayerFrames.removeAll()
        directWaitingKey = true
        directAnchored = false
        directGeneration &+= 1
        directDrainScheduled = false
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
        audioScheduled = 0
        audioDroppedStale = 0
        audioDroppedOverlap = 0
        audioResyncs = 0
        audioLatePlayed = 0
        audioRunActive = false
        audioNextHostMs = 0
        audioNewestTsMs = Int64.min
        audioFrameMs = inFmt.sampleRate > 0 ? 1024.0 / inFmt.sampleRate * 1000.0 : 0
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

    private func decodeAAC(_ input: Data, timestamp: UInt32) {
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
            // 解码在 RTMP 读线程：PCM 的排期要用主线程上的共享偏移 O 与播放节点，投回主线程
            let frames = outBuf.frameLength
            DispatchQueue.main.async { [weak self] in
                self?.schedulePCM(outBuf, timestamp: timestamp, frames: frames)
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
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        audioReady = false
        converter = nil
        aacInputFormat = nil
        audioScheduled = 0
        audioDroppedStale = 0
        audioDroppedOverlap = 0
        audioResyncs = 0
        audioLatePlayed = 0
        audioRunActive = false
        audioNextHostMs = 0
        audioNewestTsMs = Int64.min
        audioLeadMsLast = 0
        audioStatAt = 0
    }

    /// 主线程：把一包解出的 PCM 按“流时间戳 + directOffsetMs”排到播放节点上。
    /// 流时间戳 + O 就是这包声音该被听到的主机时刻，与视频显示时刻用的是同一个 O、同一条流时间线。
    /// 映射时刻已过（过期包）直接丢弃并计数，不让旧声音在队列里按 1× 慢慢放造成音画错位。
    private func schedulePCM(_ buf: AVAudioPCMBuffer, timestamp: UInt32, frames: AVAudioFrameCount) {
        guard running, !paused, directAnchored, !directWaitingKey,
              let p = node, audioReady, let fmt = pcmFormat, fmt.sampleRate > 0, frames > 0 else {
            audioDroppedStale += 1
            return
        }
        let rate = fmt.sampleRate
        let now = CACurrentMediaTime() * 1000.0
        let mapped = Double(timestamp) + Double(directOffsetMs)
        let durMs = Double(frames) / rate * 1000.0
        audioNewestTsMs = max(audioNewestTsMs, Int64(timestamp))
        recordMargin(arrMs: now, streamMs: Int64(timestamp), audio: true)
        if mapped + durMs < now {
            audioDroppedStale += 1
            return
        }
        // 连续排期：每包应当开始的时刻 = 映射时刻（流时间戳 + O）。与上一包排到的结束时刻比较：
        //   - 紧接（差值不到一包时长的一半）：直接接在上一包后面排（at: nil），采样级无缝；
        //   - 晚于上一包结束：中间留空，用绝对主机时刻（AVAudioTime.hostTime）排到 mapped；
        //   - 早于上一包结束：与已排内容重叠（迟到包 / O 被加大），丢弃并计数，绝不叠加播放。
        let predicted = audioRunActive ? audioNextHostMs : mapped
        let hostMs: Double
        if audioRunActive, abs(mapped - predicted) < durMs * 0.5 {
            hostMs = predicted
        } else {
            hostMs = max(mapped, now + 2.0)
        }
        if audioRunActive, hostMs < predicted - max(durMs * 0.5, 1.0) {
            audioDroppedOverlap += 1
            return
        }
        let lead = hostMs - now
        if lead < 0 { audioLatePlayed += 1 }
        if audioRunActive, abs(hostMs - predicted) < durMs * 0.5 {
            // 紧接上一包：无间隙
            p.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
        } else {
            let ticks = AVAudioTime.hostTime(forSeconds: hostMs / 1000.0)
            p.scheduleBuffer(buf, at: AVAudioTime(hostTime: ticks), options: [], completionHandler: nil)
        }
        audioNextHostMs = hostMs + durMs
        audioRunActive = true
        audioScheduled += 1
        audioLeadMsLast = lead
        if !p.isPlaying { p.play() }
        logAudioStatsIfNeeded(now: now)
    }

    private func logAudioStatsIfNeeded(now: Double) {
        if audioStatAt == 0 { audioStatAt = now; return }
        guard now - audioStatAt >= 5000 else { return }
        audioStatAt = now
        let mappedLead = audioNewestTsMs == Int64.min ? 0 : Double(audioNewestTsMs + directOffsetMs) - now
        AppLog.shared.log(String(format: "音频排期 sch=%d stale=%d overlap=%d resync=%d late=%d lead=%.0fms newestMappedLead=%.0fms O=%lldms",
                                 audioScheduled, audioDroppedStale, audioDroppedOverlap, audioResyncs, audioLatePlayed,
                                 audioLeadMsLast, mappedLead, directOffsetMs))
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
