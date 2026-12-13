import Foundation
import AVFoundation
import VideoToolbox
import CoreMedia
import UIKit
import AVKit
import QuartzCore
import AudioToolbox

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
    var onSpeed: ((Double) -> Void)?           // 实时网速 KB/s
    var onPlaying: ((Bool) -> Void)?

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

    // MARK: 内部状态

    private var client: RTMPClient?
    private var running = false
    private var bytesReceived = 0
    private var bytesAtLastTick = 0
    private var framesDecoded = 0
    private var lastFpsAt = Date()

    // 视频
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var nalLengthSize = 4
    private var pendingSample: CMSampleBuffer?
    private let sampleLock = NSLock()
    private var lastVideoAt: Date?
    private var decodeErrors = 0
    private var audioDecodeFails = 0
    private var audioDiagCount = 0
    private var lastPixelSize: CGSize = .zero
    private let videoQueue = DispatchQueue(label: "liveplayer.video")
    private let videoQueueKey = DispatchSpecificKey<Bool>()

    // 音频
    private var converter: AudioConverterRef?
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var pcmFormat: AVAudioFormat?
    private var audioReady = false
    private var sampleRate: Double = 44100
    private var channels: UInt32 = 1
    private var ascFreqIdx: Int = 3       // 48000
    private var ascChConfig: Int = 2      // stereo

    // 录制 / 截图 / 画中画（扩展文件会用到，必须是存储属性）
    var recorder = NativeRecorder()
    private(set) var lastPixel: CVPixelBuffer?
    /// 解码当场生成的快照，避免截图时 VT 缓冲已被复用导致画面错乱
    var lastSnapshot: UIImage?
    private(set) var pictureSize: CGSize = .zero
    var recordURL: URL?
    /// 当前流的短哈希，用于把截图/录像归到条目上
    var itemTag: String { String((currentURL ?? "").stableHash.prefix(8)) }
    var recordStartedAt: Date?
    var pipController: AVPictureInPictureController?
    var pipDelegate: NSObject?
    var currentAudioFormat: AVAudioFormat? { pcmFormat }
    var audioMixerVolume: ((Float) -> Void)?

    // 看门狗
    private var watchdog: DispatchSourceTimer?
    private var currentURL: String?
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
            AppLog.shared.post("已切后台，录像已自动保存")
        }
    }

    @objc private func appDidBecomeActive() {
        suspended = false
        guard running else { return }
        // iPlayer 用私有引擎后台保活；我们用系统 VT，后台会被挂起、回来 -12903。
        // 恢复策略（不重连，保住后台录屏的连续）：
        //   1) 立刻切到系统解码直投通道 —— 它后台健壮，画面马上恢复
        //   2) 后台重建 VT 会话 —— 只为截图/录制继续拿像素
        self.useDirectDisplay = true
        AppLog.shared.log("后台返回：切系统解码通道 + 重建 VT 会话")
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.decodeErrors = 0
            self.createSession()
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
        watchdog?.cancel()
        watchdog = nil
        client?.onEvent = nil
        client?.stop()
        client = nil
        if let c = converter { AudioConverterDispose(c) }
        converter = nil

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
        DispatchQueue.main.async {
            if let layer = view.layer as? AVSampleBufferDisplayLayer {
                layer.videoGravity = .resizeAspect
                layer.flush()
            }
        }
    }

    // MARK: 生命周期

    // MARK: 同址去重

    private static let registryLock = NSLock()
    private static var registry: [String: WeakPlayer] = [:]

    /// 当前正在播放的 URL（含计数）；CoverFetcher 抓封面时跳过，避免与播放抢同一 token
    private static var activePlayCount: [String: Int] = [:]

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
        running = true
        startedAt = Date()
        elapsed = 0
        currentURL = url.absoluteString
        // 停止对该 URL 的后台抓封面，避免两条 RTMP 连接抢同一 token
        CoverFetcher.shared.cancel(url.absoluteString)
        coverPending = true
        bytesReceived = 0
        bytesAtLastTick = 0
        framesDecoded = 0
        lastFpsAt = Date()
        displayView.reset()
        installRecorderLogging()
        configureAudioSession()
        setState(.connecting, nil)

        startWatchdog()

        // 同一个地址只保留一条连接：先让同址的旧实例退场，
        // 否则两条连接抢同一 token，服务端会关掉其中一条
        LivePlayer.preemptOtherPlayer(urlString: url.absoluteString, keep: self)

        // 标记该 URL 正在播放（供 CoverFetcher 避让）
        LivePlayer.registryLock.lock()
        LivePlayer.activePlayCount[url.absoluteString, default: 0] += 1
        LivePlayer.registryLock.unlock()

        let c = RTMPClient(url: url)
        c.appIncludesQuery = triedQueryApp
        c.onEvent = { [weak self] e in self?.handle(e) }
        client = c
        c.start()
    }

    /// 播放中直接切换播放源（不重建页面）
    func switchTo(_ urlString: String) {
        triedQueryApp = false
        guard let u = URL(string: urlString) else { return }
        client?.onEvent = nil      // 断开回调，避免旧连接报 closed 影响新连接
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
        // 取消该 URL 的播放标记（供 CoverFetcher 避让）
        if let u = currentURL {
            LivePlayer.registryLock.lock()
            if let n = LivePlayer.activePlayCount[u], n > 0 {
                LivePlayer.activePlayCount[u] = n - 1
            }
            LivePlayer.registryLock.unlock()
        }
        watchdog?.cancel()
        watchdog = nil
        client?.onEvent = nil
        client?.stop()
        client = nil
        if recorder.isRecording { recorder.stop() }
        recordStartedAt = nil
        pipController?.stopPictureInPicture()
        pipController = nil
        teardownVideo()
        teardownAudio()
        displayView.reset()
        try? AVAudioSession.sharedInstance().setActive(false,
                                                      options: [.notifyOthersOnDeactivation])
        setState(.idle, nil)
    }

    // MARK: 暂停 / 倍速

    /// 暂停 = 停止入队新帧；继续时清一次图层重新追帧
    func togglePlay() {
        paused.toggle()
        if !paused { displayView.reset() }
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
            setState(.connecting, "已连接，协商中")

        case .status(let s):
            let low = s.lowercased()
            if low.contains("started") || low.contains("play") {
                if playStartedAt == nil { playStartedAt = Date() }
                setState(.playing, nil)
            }

        case .metadata:
            break

        case .video(let bytes, _):
            bytesReceived += bytes.count
            lastVideoAt = Date()
            // onStatus 没来时靠第一帧推进到 playing，避免界面一直转圈
            if state != .playing {
                if playStartedAt == nil { playStartedAt = Date() }
                setState(.playing, nil)
            }
            ingestVideo(bytes)

        case .audio(let bytes, _):
            bytesReceived += bytes.count
            ingestAudio(bytes)

        case .failed(let msg):
            running = false
            setState(.failed, msg)
            AppLog.shared.post("播放失败：\(msg)")

        case .closed:
            guard running else { return }
            setState(.closed, "连接已断开")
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
        }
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
            self.checkRecordSegment()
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
                self.running = false
                self.setState(.closed, "长时间没有画面数据")
            } else if gap > 3, self.state == .playing {
                self.setState(.stalled, "已 \(Int(gap)) 秒没有画面")
            } else if gap < 1.5, self.state == .stalled {
                self.setState(.playing, nil)
            }
        }
        timer.resume()
        watchdog = timer
    }

    /// 分段录制：达到 maxRecordSeconds 就结束当前段并立刻开新段
    /// （iPlayer 原文：每隔 X 秒开启新的录像段直到停止，这会增加文件数量）
    private func checkRecordSegment() {
        guard recorder.isRecording, let t0 = recordStartedAt else { return }
        let limit = UserDefaults.standard.object(forKey: "maxRecordSeconds") == nil
            ? 0 : UserDefaults.standard.integer(forKey: "maxRecordSeconds")
        guard limit > 0, Date().timeIntervalSince(t0) >= Double(limit) else { return }

        let old = recorder
        old.stop()

        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let path = CaptureStore.shared.recordsDir.appendingPathComponent("rec_seg_\(ms).mp4")
        let fresh = NativeRecorder()
        recorder = fresh
        attachRecorderCallbacks()

        var size = pictureSize
        if size.width < 16 || size.height < 16 { size = CGSize(width: 720, height: 1280) }
        if fresh.start(path: path, size: size,
                       audioFormat: currentAudioFormat, bitrate: nil) {
            recordStartedAt = Date()
            AppLog.shared.post("已按 \(limit) 秒分段，开始新录像段")
        } else {
            recordStartedAt = nil
            AppLog.shared.post("分段失败，录像已停止")
        }
    }

    /// 无音轨时用静音循环保活，保证后台不被挂起（后台录屏依赖）
    private func checkSilentKeepAlive() {
        guard !audioReady else { return }
        guard let last = lastVideoAt, Date().timeIntervalSince(last) < 6 else { return }
        startSilentKeepAlive()
    }

    // MARK: 视频

    private func ingestVideo(_ data: Data) {
        guard data.count >= 5 else { return }
        let codec = data[0] & 0x0F
        guard codec == 7 else { return }                 // H.264
        let packetType = data[1]

        if packetType == 0 {                              // avcC
            configureVideo(data.subdata(in: 5..<data.count))
            return
        }
        guard packetType == 1, formatDescription != nil else { return }
        let payload = data.subdata(in: 5..<data.count)     // 跳过 3 字节合成时间

        if useDirectDisplay {
            // 系统解码通道：直投图层，不再等我那条 VT 链
            enqueueDirect(payload)
            // 同时仍跑 VT，只为封面/截图/录制拿到像素
            videoQueue.async { [weak self] in self?.decodeToPicture(payload, presentIt: false) }
        } else {
            videoQueue.async { [weak self] in self?.decodeToPicture(payload, presentIt: true) }
        }
    }

    private func configureVideo(_ avcC: Data) {
        guard avcC.count >= 7 else { return }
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
            setState(.failed, "视频参数集不完整")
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
            setState(.failed, "视频格式描述创建失败 (\(st))")
            return
        }
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.formatDescription = fd
            let dims = CMVideoFormatDescriptionGetDimensions(fd)
            AppLog.shared.log("avcC 已解析 尺寸=\(dims.width)x\(dims.height) nalLength=\(self.nalLengthSize)")
            self.createSession()
        }
    }

    private func createSession() {
        AppLog.shared.log("建解码会话…")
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
            setState(.failed, "解码器创建失败 (\(st))")
            return
        }
        session = created
    }

    private func decodeToPicture(_ avcc: Data, presentIt: Bool = true) {
        guard let s = session, let fd = formatDescription else {
            if decodeErrors < 3 {
                decodeErrors += 1
                AppLog.shared.log("解码会话尚未建立，丢帧（\(avcc.count) 字节）")
            }
            return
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
                self.decodeErrors += 1
                if self.decodeErrors <= 3 {
                    AppLog.shared.log("解码失败 status=\(status) 有图=\(imageBuffer != nil)")
                }
                if self.decodeErrors == 6 {
                    self.videoQueue.async { self.createSession() }
                    self.decodeErrors = 0
                }
                return
            }
            self.decodeErrors = 0
            guard let pb = imageBuffer else { return }
            // 无论是否走直投，解码出的像素都要喂给截图/录制/封面：
            // 直投只负责上屏，VT 这一路专门负责"取像素"，两者解耦。
            self.processPixel(pb)
            if presentIt { self.enqueuePixel(pb) }
        }

        if st2 != noErr {
            // -12903 = kVTVideoDecoderBadDataErr：后台回来/参数集变化后会话失效，
            // 必须重建解码会话，否则每帧都失败、画面永久卡住
            self.decodeErrors += 1
            if self.decodeErrors <= 3 {
                AppLog.shared.log("VT 解码调用失败 st=\(st2) 第\(self.decodeErrors)次")
            }
            if self.decodeErrors >= 6 {
                AppLog.shared.log("连续解码失败，重建解码会话")
                self.decodeErrors = 0
                self.videoQueue.async { self.createSession() }
            }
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
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if layer.status == .failed { layer.flush() }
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
            videoQueue.async { [weak self] in self?.createSession() }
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
                    NotificationCenter.default.post(name: .coverUpdated, object: urlStr)
                    AppLog.shared.log("已抓取封面（首帧）")
                }
            }
        }
        if recorder.isRecording { recorder.append(pixelBuffer: imageBuffer) }
    }

    /// VT 解码这一路把像素送上屏（直投通道不走这里）
    private func enqueuePixel(_ imageBuffer: CVImageBuffer) {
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
        let freqTable: [Int] = [96000, 88200, 64000, 48000, 44100, 32000, 24000,
                                22050, 16000, 12000, 11025, 8000, 7350]
        // ASC: 5 位 objectType | 4 位 samplingFrequencyIndex | 4 位 channelConfig
        let idx = Int(((asc[0] & 0x07) << 1) | ((asc[1] & 0x80) >> 7))
        let rate = idx < freqTable.count ? freqTable[idx] : 44100
        var ch = Int((asc[1] & 0x78) >> 3)
        if ch <= 0 { ch = 1 }
        sampleRate = Double(rate)
        channels = UInt32(ch)
        ascFreqIdx = idx < freqTable.count ? idx : 3
        ascChConfig = ch
        AppLog.shared.log("AAC诊断 ASC字节=\(asc.map { String(format: "%02x", $0) }.joined()) objType=\(Int(asc[0] >> 3)) freqIdx=\(idx) rate=\(rate) ch=\(ch)")

        var inFmt = AudioStreamBasicDescription(
            mSampleRate: Double(rate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(ch),
            mBitsPerChannel: 0,
            mReserved: 0)

        var outFmt = AudioStreamBasicDescription(
            mSampleRate: Double(rate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * UInt32(ch),
            mFramesPerPacket: 1,
            mBytesPerFrame: 4 * UInt32(ch),
            mChannelsPerFrame: UInt32(ch),
            mBitsPerChannel: 32,
            mReserved: 0)

        var conv: AudioConverterRef?
        let newSt = AudioConverterNew(&inFmt, &outFmt, &conv)
        AppLog.shared.log("AAC诊断 converter创建 st=\(newSt)")
        guard newSt == noErr, let c = conv else {
            setState(.failed, "音频转换器创建失败")
            return
        }
        var cookie = asc
        let csize = UInt32(asc.count)
        var cookieSt: OSStatus = -1
        cookie.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                cookieSt = AudioConverterSetProperty(c, kAudioConverterDecompressionMagicCookie, csize, base)
            }
        }
        AppLog.shared.log("AAC诊断 magicCookie设置 st=\(cookieSt) 大小=\(csize)")

        converter = c
        pcmFormat = AVAudioFormat(standardFormatWithSampleRate: Double(rate),
                                  channels: AVAudioChannelCount(ch))
        startEngine()
    }

    private func startEngine() {
        guard !audioReady, let fmt = pcmFormat else { return }
        let e = AVAudioEngine()
        let p = AVAudioPlayerNode()
        e.attach(p)
        e.connect(p, to: e.mainMixerNode, format: fmt)
        AppLog.shared.log("AAC诊断 引擎连接 format=\(fmt) 声道=\(fmt.channelCount) 交错=\(fmt.isInterleaved)")
        do {
            try e.start()
            p.play()
            engine = e
            node = p
            audioReady = true
            audioMixerVolume = { [weak p] v in p?.volume = v }
            AppLog.shared.log("音频引擎已启动 采样率=\(sampleRate) 声道=\(channels)")
        } catch {
            setState(.failed, "音频引擎启动失败")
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

    /// 给 raw AAC 帧加 7 字节 ADTS 头（无 CRC），让 AudioConverter 按 ADTS 自描述解码。
    /// 已是 ADTS（0xFF 0xFx）则原样返回。
    private func addADTS(_ d: Data) -> Data {
        if d.count >= 2, d[0] == 0xFF, (d[1] & 0xF0) == 0xF0 { return d }
        let frameLen = d.count + 7
        guard frameLen < 8192 else { return d }
        let profile = 1                    // AAC LC = objectType 2 → profile 1
        let freqIdx = ascFreqIdx
        let chCfg = ascChConfig
        let b2 = (profile << 6) | (freqIdx << 2) | ((chCfg >> 2) & 0x01)
        let b3Low = (frameLen >> 11) & 0x03
        let b3 = ((chCfg & 0x03) << 6) | b3Low
        let b4 = (frameLen >> 3) & 0xFF
        let b5 = ((frameLen & 0x07) << 5) | 0x1F
        var hdr = [UInt8](repeating: 0, count: 7)
        hdr[0] = 0xFF
        hdr[1] = 0xF1                      // MPEG4, layer 0, protection absent
        hdr[2] = UInt8(b2)
        hdr[3] = UInt8(b3)
        hdr[4] = UInt8(b4)
        hdr[5] = UInt8(b5)
        hdr[6] = 0xFC
        var out = Data(hdr)
        out.append(d)
        return out
    }

    private func decodeAAC(_ input: Data) {
        let payload = input
        guard let c = converter, let p = node, let fmt = pcmFormat else { return }
        guard !paused else { return }

        let maxFrames = 2048
        let ch = Int(channels)
        var pcm = [Float](repeating: 0, count: maxFrames * ch)
        // 关键：AAC-LC 一帧 = 1024 帧 PCM。输出容量必须恰好 1024：
        //   给 2048 时首帧解出 1024 后 converter 会二次回调要数据，
        //   而回调 consumed 后返回 EOF → converter 进入结束态 → 之后永远 0 帧（无声）。
        //   给 1024 时一次填满、不二次回调、不触发 EOF，converter 保持活跃。
        var packets: UInt32 = 1024

        let feed = AACFeed(data: payload, channels: channels)
        let opaque = Unmanaged.passUnretained(feed).toOpaque()

        var producedFrames = 0
        let st: OSStatus = withExtendedLifetime(feed) {
            pcm.withUnsafeMutableBytes { pcmRaw -> OSStatus in
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: channels,
                                          mDataByteSize: UInt32(pcmRaw.count),
                                          mData: pcmRaw.baseAddress))
                let s = AudioConverterFillComplexBuffer(c, aacFeedProc, opaque, &packets, &abl, nil)
                producedFrames = Int(packets)   // API 回填：实际产出的 packet(=帧)数
                self.diagAAC("Fill 后 st=\(s) packets=\(packets) byteSize=\(abl.mBuffers.mDataByteSize) ch=\(ch)")
                return s
            }
        }
        if st != noErr || producedFrames <= 0 {
            audioDecodeFails += 1
            if audioDecodeFails <= 3 {
                AppLog.shared.log("AAC解码失败 st=\(st) 帧=\(producedFrames) 输入=\(payload.count)字节 采样率=\(sampleRate) ch=\(channels)")
            }
            return
        }
        audioDecodeFails = 0
        self.diagAAC("解码成功 帧=\(producedFrames)")

        let frames = min(producedFrames, maxFrames)
        guard let out = AVAudioPCMBuffer(pcmFormat: fmt,
                                         frameCapacity: AVAudioFrameCount(maxFrames)) else { return }
        out.frameLength = AVAudioFrameCount(frames)
        guard let dst = out.floatChannelData else { return }
        // outFmt 与 pcmFormat 都是交错 [L,R,L,R...]：dst[0] 是整块交错数据，直接拷
        let n = frames * ch
        for i in 0..<n { dst[0][i] = pcm[i] }
        p.scheduleBuffer(out, completionHandler: nil)
        if recorder.isRecording { recorder.append(audio: out) }
    }

    /// AAC 诊断日志（限流：前 12 条）
    private func diagAAC(_ s: String) {
        audioDiagCount += 1
        if audioDiagCount <= 12 { AppLog.shared.log("AAC诊断#\(audioDiagCount) \(s)") }
    }

    private func teardownAudio() {
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        audioReady = false
        if let c = converter { AudioConverterDispose(c) }
        converter = nil
    }

    // MARK: 录制回调

    private func attachRecorderCallbacks() {
        let seg = recorder
        seg.onFinish = { url, seconds in
            if let u = url {
                AppLog.shared.log(String(format: "录制完成 %.0f 秒 → %@", seconds, u.lastPathComponent))
                AppLog.shared.post("录制完成：\(Int(seconds)) 秒，已保存 \(u.lastPathComponent)")
                Notifier.post(title: "录像已保存",
                              body: String(format: "%.0f 秒 · %@", seconds, u.lastPathComponent))
                DispatchQueue.main.async { HUD.shared.hideLoading() }
            } else {
                AppLog.shared.log("录制失败：没有写出文件")
                AppLog.shared.post("录制失败：没有写出数据")
                Notifier.post(title: "录像保存失败", body: "没有写出数据")
                DispatchQueue.main.async { HUD.shared.hideLoading() }
            }
        }
        seg.onError = { msg in
            AppLog.shared.log("录制错误：\(msg)")
            AppLog.shared.post("录制错误：\(msg)")
        }
    }

    private func installRecorderLogging() {
        attachRecorderCallbacks()
    }

    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback,
                           options: [.allowAirPlay, .allowBluetoothHFP])
        try? s.setActive(true)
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
final class AACFeed {
    let data: Data
    let channels: UInt32
    var consumed = false
    let pktDesc: UnsafeMutablePointer<AudioStreamPacketDescription>
    let bytes: UnsafeMutablePointer<UInt8>

    init(data: Data, channels: UInt32) {
        self.data = data
        self.channels = channels
        self.bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, data.count))
        data.copyBytes(to: self.bytes, count: data.count)
        self.pktDesc = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
        self.pktDesc.initialize(to: AudioStreamPacketDescription())
    }

    deinit {
        pktDesc.deinitialize(count: 1)
        pktDesc.deallocate()
        bytes.deallocate()
    }
}

/// AudioConverter 的输入回调（必须是顶层无捕获函数）
func aacFeedProc(_ conv: AudioConverterRef,
                 _ ioNumberPackets: UnsafeMutablePointer<UInt32>,
                 _ outList: UnsafeMutablePointer<AudioBufferList>,
                 _ outDesc: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
                 _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let userData = userData else {
        AppLog.shared.log("AAC诊断 回调userData=nil")
        ioNumberPackets.pointee = 0
        return noErr
    }
    let feed = Unmanaged<AACFeed>.fromOpaque(userData).takeUnretainedValue()
    if feed.consumed {
        AppLog.shared.log("AAC诊断 回调EOF(consumed)")
        ioNumberPackets.pointee = 0
        return noErr
    }
    feed.consumed = true
    AppLog.shared.log("AAC诊断 回调供给 \(feed.data.count)字节 ch=\(feed.channels) outDesc=\(outDesc != nil)")
    ioNumberPackets.pointee = 1
    outList.pointee.mNumberBuffers = 1
    outList.pointee.mBuffers.mNumberChannels = feed.channels
    outList.pointee.mBuffers.mDataByteSize = UInt32(feed.data.count)
    outList.pointee.mBuffers.mData = UnsafeMutableRawPointer(feed.bytes)
    if let d = outDesc {
        // 输入是 raw AAC 帧（VBR），必须告诉 converter 每个 packet 的字节数，
        // 否则 FillComplexBuffer 认为输入包为 0 字节 → 产出 0 帧 → 无声（录屏也无）
        feed.pktDesc.pointee.mStartOffset = 0
        feed.pktDesc.pointee.mDataByteSize = UInt32(feed.data.count)
        d.pointee = feed.pktDesc
    }
    return noErr
}
