import Foundation
import AVFoundation
import VideoToolbox
import CoreMedia
import UIKit
import AVKit
import QuartzCore
import AudioToolbox

/// 原生内核播放器（iPlayer 的 PXFPManager 那一路）：
///   RTMP/FLV 拉流 → H.264 解析 → VideoToolbox 解码 → AVSampleBufferDisplayLayer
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

    let displayView = SBDisplayView()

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

    // 录制 / 截图 / 画中画（扩展文件会用到，必须是存储属性）
    var recorder = NativeRecorder()
    private(set) var lastPixel: CVPixelBuffer?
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
    /// FLV 拉流客户端（优先）
    private var flvClient: FLVClient?
    /// FLV 失败后是否已回退到 RTMP
    private var rtmpFallbackUsed = false
    /// 传输优先级：true = 先试 HTTP-FLV（同源同 token，失败自动回退 RTMP）
    ///             false = 直接走 RTMP
    /// 只读 UserDefaults，键名 preferFLV；没有 UI，改一处默认值即可切换
    private var preferFLV: Bool {
        UserDefaults.standard.object(forKey: "preferFLV") == nil
            ? false : UserDefaults.standard.bool(forKey: "preferFLV")
    }
    /// 是否允许抓封面（由界面按"自动更新封面 / 是否已有自定义封面"设置）
    var allowCoverCapture = true

    // MARK: 初始化

    override init() {
        super.init()
        videoQueue.setSpecific(key: videoQueueKey, value: true)
    }

    deinit {
        watchdog?.cancel()
        watchdog = nil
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
    }

    // MARK: 生命周期

    // MARK: 同址去重

    private static let registryLock = NSLock()
    private static var registry: [String: WeakPlayer] = [:]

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

        // 优先走 HTTP-FLV：同一家源站 /live/<id>.flv 可直接拉，
        // 没有握手/分块/确认，稳定性远高于手写 RTMP
        if preferFLV, !rtmpFallbackUsed, let flvURL = Self.flvURL(from: url) {
            let f = FLVClient(url: flvURL)
            f.onEvent = { [weak self] e in self?.handle(e) }
            flvClient = f
            AppLog.shared.log("优先走 HTTP-FLV：\(flvURL.absoluteString)")
            f.start()
            return
        }

        // 同一个地址只保留一条连接：先让同址的旧实例退场，
        // 否则两条连接抢同一 token，服务端会关掉其中一条
        LivePlayer.preemptOtherPlayer(urlString: url.absoluteString, keep: self)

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
        watchdog?.cancel()
        watchdog = nil
        client?.onEvent = nil
        client?.stop()
        client = nil
        flvClient?.onEvent = nil
        flvClient?.stop()
        flvClient = nil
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

    deinit {
        client?.onEvent = nil
        client?.stop()
        flvClient?.onEvent = nil
        flvClient?.stop()
        watchdog?.cancel()
        if let s = session { VTDecompressionSessionInvalidate(s) }
        AppLog.shared.log("播放器已销毁，连接已释放")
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
            ingestVideo(bytes)

        case .audio(let bytes, _):
            bytesReceived += bytes.count
            ingestAudio(bytes)

        case .failed(let msg):
            // FLV 不通就回退 RTMP（只回退一次）
            if flvClient != nil, !rtmpFallbackUsed, let u = URL(string: currentURL ?? "") {
                rtmpFallbackUsed = true
                AppLog.shared.log("FLV 不可用（\(msg)），回退 RTMP")
                start(url: u)
                return
            }
            running = false
            setState(.failed, msg)
            AppLog.shared.post("播放失败：\(msg)")

        case .closed:
            guard running else { return }
            // 一次 A/B：标准化连法被关，换 "app 带查询串" 再试一次
            if !triedQueryApp, framesDecoded == 0, let u = URL(string: currentURL ?? "") {
                triedQueryApp = true
                AppLog.shared.log("连接被关，改用「app 带 token」重连")
                start(url: u)
                return
            }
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

    /// rtmp://host/live/<id>?q  →  http://host/live/<id>.flv?q
    static func flvURL(from u: URL) -> URL? {
        let scheme = (u.scheme ?? "").lowercased()
        if scheme == "http" || scheme == "https" {
            return u.path.lowercased().hasSuffix(".flv") ? u : nil
        }
        guard scheme.hasPrefix("rtmp") else { return nil }
        var comps = URLComponents(url: u, resolvingAgainstBaseURL: false)
        comps?.scheme = "http"
        var path = comps?.path ?? ""
        if !path.lowercased().hasSuffix(".flv") { path += ".flv" }
        comps?.path = path
        return comps?.url
    }

    private func startWatchdog() {
        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.running else { return }
            self.flushPending()

            if let t0 = self.startedAt { self.elapsed = Date().timeIntervalSince(t0) }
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
            if let pb = imageBuffer, presentIt { self.present(pb) }
        }

        if st2 != noErr {
            AppLog.shared.log("VT 解码调用失败 st=\(st2)")
            setState(.stalled, "解码失败 (\(st2))")
        }
    }

    private func makeBlockBuffer(_ avcc: Data) -> CMBlockBuffer? {
        var bb: CMBlockBuffer?
        let n = avcc.count
        let st = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: n,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: 0,
            flags: 0,
            blockBufferOut: &bb)
        guard st == kCMBlockBufferNoErr, let buffer = bb else { return nil }

        // 必须先分配块内存，ReplaceDataBytes 才能写入（顺序反了会一律失败）
        let stA = CMBlockBufferAssureBlockMemory(buffer)
        guard stA == kCMBlockBufferNoErr else {
            if decodeErrors < 3 { decodeErrors += 1; AppLog.shared.log("块内存分配失败 st=\(stA)") }
            return nil
        }

        let st2 = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: n)
        }
        guard st2 == kCMBlockBufferNoErr else {
            if decodeErrors < 3 { decodeErrors += 1; AppLog.shared.log("块数据写入失败 st=\(st2)") }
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

    private func present(_ imageBuffer: CVImageBuffer) {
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
        guard AudioConverterNew(&inFmt, &outFmt, &conv) == noErr, let c = conv else {
            setState(.failed, "音频转换器创建失败")
            return
        }
        var cookie = asc
        let csize = UInt32(asc.count)
        cookie.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                _ = AudioConverterSetProperty(c, kAudioConverterDecompressionMagicCookie, csize, base)
            }
        }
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

    private func stripADTS(_ d: Data) -> Data {
        guard d.count > 7 else { return d }
        let i0 = d.startIndex
        guard d[i0] == 0xFF, (d[i0 + 1] & 0xF0) == 0xF0 else { return d }
        let protectionAbsent = d[i0 + 1] & 0x01
        let headerLen = protectionAbsent == 1 ? 7 : 9
        guard d.count > headerLen else { return d }
        return d.subdata(in: headerLen..<d.count)
    }

    private func decodeAAC(_ input: Data) {
        let payload = stripADTS(input)
        guard let c = converter, let p = node, let fmt = pcmFormat else { return }
        guard !paused else { return }

        let maxFrames = 2048
        let ch = Int(channels)
        var pcm = [Float](repeating: 0, count: maxFrames * ch)
        var packets: UInt32 = 1

        let feed = AACFeed(data: payload, channels: channels)
        let opaque = Unmanaged.passUnretained(feed).toOpaque()

        var producedFrames = 0
        let st: OSStatus = pcm.withUnsafeMutableBytes { pcmRaw -> OSStatus in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: channels,
                                      mDataByteSize: UInt32(pcmRaw.count),
                                      mData: pcmRaw.baseAddress))
            let s = AudioConverterFillComplexBuffer(c, aacFeedProc, opaque, &packets, &abl, nil)
            producedFrames = Int(abl.mBuffers.mDataByteSize) / (MemoryLayout<Float>.size * ch)
            return s
        }
        guard st == noErr, producedFrames > 0 else { return }

        let frames = min(producedFrames, maxFrames)
        guard let out = AVAudioPCMBuffer(pcmFormat: fmt,
                                         frameCapacity: AVAudioFrameCount(maxFrames)) else { return }
        out.frameLength = AVAudioFrameCount(frames)
        guard let dst = out.floatChannelData else { return }
        for c2 in 0..<ch {
            for i in 0..<frames {
                dst[c2][i] = pcm[i * ch + c2]
            }
        }
        p.scheduleBuffer(out, completionHandler: nil)
        if recorder.isRecording { recorder.append(audio: out) }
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

    init(data: Data, channels: UInt32) {
        self.data = data
        self.channels = channels
    }
}

/// AudioConverter 的输入回调（必须是顶层无捕获函数）
func aacFeedProc(_ conv: AudioConverterRef,
                 _ ioNumberPackets: UnsafeMutablePointer<UInt32>,
                 _ outList: UnsafeMutablePointer<AudioBufferList>,
                 _ outDesc: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
                 _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let userData = userData else {
        ioNumberPackets.pointee = 0
        return noErr
    }
    let feed = Unmanaged<AACFeed>.fromOpaque(userData).takeUnretainedValue()
    if feed.consumed {
        ioNumberPackets.pointee = 0
        return noErr
    }
    feed.consumed = true
    ioNumberPackets.pointee = 1
    outList.pointee.mNumberBuffers = 1
    outList.pointee.mBuffers.mNumberChannels = feed.channels
    outList.pointee.mBuffers.mDataByteSize = UInt32(feed.data.count)
    outList.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: (feed.data as NSData).bytes)
    if let d = outDesc { d.pointee = nil }
    return noErr
}
