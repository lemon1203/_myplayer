import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import SwiftUI
import VideoToolbox
import Libavcodec
import Libavformat
import Libavutil
import Libswscale

/// iplayer2://ffmpeg-spike?url={URL-encoded stream URL}
/// 路线 B 最小验证入口：不进入资料库、不改 StreamRouting / LivePlayer。
struct FFmpegSpikeRequest: Identifiable {
    let id = UUID()
    let url: URL
    /// `iplayer2://ffmpeg-spike?url=...&hw=1` 启用 VideoToolbox 硬解；缺省/0 走 libavcodec 软解。
    let useHardwareDecode: Bool
}

enum FFmpegSpikeRoute {
    static func request(from url: URL) -> FFmpegSpikeRequest? {
        guard url.scheme?.lowercased() == "iplayer2" else { return nil }
        let host = url.host?.lowercased() ?? ""
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let route = host.isEmpty ? path : host
        guard route == "ffmpeg-spike" else { return nil }

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let raw = comps?.queryItems?.first(where: { $0.name == "url" })?.value,
              let streamURL = URL(string: raw),
              let scheme = streamURL.scheme?.lowercased(),
              ["rtmp", "rtmps", "http", "https"].contains(scheme) else { return nil }
        let hw = comps?.queryItems?.first(where: { $0.name == "hw" })?.value == "1"
        return FFmpegSpikeRequest(url: streamURL, useHardwareDecode: hw)
    }
}

/// 路线 B 最小 spike：只用 FFmpegKit 的 libav* 做 解封装 → 软件解码 → BGRA CVPixelBuffer
/// → AVSampleBufferDisplayLayer 上屏。只做视频，不含音频 / 同步 / 录制。
///
/// 参考出处（见 MyPlayer_DEVELOPMENT_LOG.md §6 参考台账）：
/// - 解封装：KSPlayer `MEPlayerItem.swift` openThread/readThread（`avformat_open_input` /
///   `avformat_find_stream_info` / `av_read_frame`）；interrupt callback 写法同 openThread L179-193。
/// - 解码：KSPlayer `FFmpegDecode.swift` L38-63（`avcodec_send_packet` / `avcodec_receive_frame`
///   循环，非 0 即停止收帧）。
/// - 像素转换：KSPlayer `Resample.swift` `VideoSwresample`（`sws_getCachedContext` / `sws_scale`）。
/// - 上屏：Apple `AVSampleBufferDisplayLayer` 文档 + KSPlayer `options.display = .plane`；
///   本项目 legacy `LivePlayer.drainDirectPending` 也用 `layer.enqueue(sb)`。
/// - `hw=1` 时走 `FFmpegVideoToolboxDecoder`：参考 KSPlayer `VideoToolboxDecode.swift` +
///   `FFmpegAssetTrack.swift`（avcC/hvcC → CMVideoFormatDescription，VTDecompressionSession 异步回调
///   出 CVImageBuffer → `makeDisplaySampleBuffer` 上屏）；初始化失败自动回退软解。
final class FFmpegSpikePlayer: NSObject, ObservableObject {
    let displayView = SBDisplayView()

    @Published private(set) var status: String = "初始化"

    private let url: URL
    private let useHardwareDecode: Bool
    private let workQueue = DispatchQueue(label: "myplayer.ffmpeg-spike", qos: .userInitiated)
    private let stateLock = NSLock()
    private var stopRequested = false

    private var swsCtx: OpaquePointer?
    private var swsWidth: Int32 = 0
    private var swsHeight: Int32 = 0
    private var swsFormat: AVPixelFormat = AV_PIX_FMT_NONE
    private var firstPts: Int64?
    /// 主线程：等候上屏的示例缓冲队列（Apple AVQueuedSampleBufferRendering 反压：图层 ready 才 enqueue，不直接丢帧）。
    private var pendingSamples: [CMSampleBuffer] = []
    private var layerRequesting = false
    private var enqueuedSamples = 0
    /// VT 异步回调用（多线程读写，stateLock 保护）。
    private var vtSubmittedFrames = 0
    private var vtDecodedFrames = 0
    private var vtErrors = 0
    private var vtReportedFirst = false
    private var vtStartedAt = Date()
    /// 解码帧队列（VT 回调/worker 生产，主线程 CADisplayLink 按 PTS 消费）。
    private struct PacedFrame {
        let sample: CMSampleBuffer
        let time: TimeInterval
    }
    private let frameLock = NSLock()
    private var pacedFrames: [PacedFrame] = []
    private var displayLink: CADisplayLink?
    /// 参考 KSPlayer `MEPlayerItem.setVideo(time:)` + `KSClock.getTime()`：
    /// 主时钟 = 最近显示帧 PTS + 距上次显示的主机经过时间；当前无音频，主时钟就是 videoClock。
    private var videoClockTime: TimeInterval = 0
    private var videoClockLastHost: CFTimeInterval = 0
    private var videoClockValid = false
    /// 参考 `FFmpegAssetTrack.nominalFrameRate`（流 avg_frame_rate）。
    private var videoFPS: Double = 30
    private var displayedFrames = 0
    private var droppedLateFrames = 0

    init(url: URL, useHardwareDecode: Bool = false) {
        self.url = url
        self.useHardwareDecode = useHardwareDecode
        super.init()
    }

    deinit {
        stateLock.lock()
        stopRequested = true
        stateLock.unlock()
    }

    func start() {
        stateLock.lock()
        stopRequested = false
        stateLock.unlock()
        setStatus("连接中 host=\(url.host ?? "-") scheme=\(url.scheme?.lowercased() ?? "-")")
        DispatchQueue.main.async { [weak self] in
            self?.resetPlaybackOnMain()
        }
        workQueue.async { [weak self] in
            guard let self else { return }
            self.run(url: self.url)
        }
    }

    func stop() {
        stateLock.lock()
        stopRequested = true
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stopDisplayOnMain()
            if self.layerRequesting, let layer = self.displayView.layer as? AVSampleBufferDisplayLayer {
                layer.stopRequestingMediaData()
            }
            self.layerRequesting = false
            self.pendingSamples.removeAll()
            if let layer = self.displayView.layer as? AVSampleBufferDisplayLayer {
                layer.flush()
            }
        }
    }

    // MARK: - 上屏层反压（主线程）

    /// 参考 Apple AVQueuedSampleBufferRendering 文档：`isReadyForMoreMediaData` 为 false 时不能丢帧，
    /// 用 `requestMediaDataWhenReady(on:using:)` 等图层 ready 再 enqueue；队列空时 `stopRequestingMediaData()`。
    /// （旧版直接丢帧，导致 VT 硬解突发时画面抽动。）
    private func resetLayerOnMain() {
        if layerRequesting, let layer = displayView.layer as? AVSampleBufferDisplayLayer {
            layer.stopRequestingMediaData()
        }
        layerRequesting = false
        pendingSamples.removeAll()
        enqueuedSamples = 0
        if let layer = displayView.layer as? AVSampleBufferDisplayLayer {
            layer.flush()
        }
    }

    /// 参考 KSPlayer MetalPlayView：CADisplayLink 驱动拉帧，显示层 controlTimebase 用 host 时钟。
    /// 本 spike 直接用 CADisplayLink 按 PTS 从解码队列取帧，不再“解码一出来立刻上屏”。
    private func resetPlaybackOnMain() {
        resetLayerOnMain()
        frameLock.lock()
        pacedFrames.removeAll()
        frameLock.unlock()
        videoClockValid = false
        videoClockTime = 0
        videoClockLastHost = 0
        displayedFrames = 0
        droppedLateFrames = 0
        if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(displayTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        displayLink?.isPaused = false
    }

    private func stopDisplayOnMain() {
        displayLink?.isPaused = true
        displayLink?.invalidate()
        displayLink = nil
        frameLock.lock()
        pacedFrames.removeAll()
        frameLock.unlock()
    }

    private func isStopRequested() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopRequested
    }

    private func setStatus(_ text: String) {
        AppLog.shared.log("FFmpegSpike \(text)")
        DispatchQueue.main.async { [weak self] in
            self?.status = text
        }
    }

    // MARK: - 解封装 + 解码（只在 workQueue 上执行）

    private func run(url: URL) {
        firstPts = nil
        swsCtx = nil
        swsWidth = 0
        swsHeight = 0
        swsFormat = AV_PIX_FMT_NONE

        var ctxOpt: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        guard let allocated = ctxOpt else {
            setStatus("avformat_alloc_context 失败")
            return
        }
        // 参考 KSPlayer MEPlayerItem.openThread L179-193：中断回调让 stop 能打断阻塞的读。
        var interruptCB = AVIOInterruptCB()
        interruptCB.opaque = Unmanaged.passUnretained(self).toOpaque()
        interruptCB.callback = { opaque -> Int32 in
            guard let opaque else { return 0 }
            let player = Unmanaged<FFmpegSpikePlayer>.fromOpaque(opaque).takeUnretainedValue()
            return player.isStopRequested() ? 1 : 0
        }
        allocated.pointee.interrupt_callback = interruptCB

        var codecCtxOpt: UnsafeMutablePointer<AVCodecContext>?
        var packetOpt: UnsafeMutablePointer<AVPacket>?
        var frameOpt: UnsafeMutablePointer<AVFrame>?
        defer {
            if swsCtx != nil {
                sws_freeContext(swsCtx)
                swsCtx = nil
            }
            av_frame_free(&frameOpt)
            av_packet_free(&packetOpt)
            avcodec_free_context(&codecCtxOpt)
            avformat_close_input(&ctxOpt)
        }

        let startedAt = Date()
        let openRet = avformat_open_input(&ctxOpt, url.absoluteString, nil, nil)
        guard openRet == 0, let ctx = ctxOpt else {
            setStatus("avformat_open_input 失败 code=\(openRet)")
            return
        }
        let infoRet = avformat_find_stream_info(ctx, nil)
        guard infoRet >= 0 else {
            setStatus("avformat_find_stream_info 失败 code=\(infoRet)")
            return
        }
        let videoIndex = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard videoIndex >= 0 else {
            setStatus("未找到视频流 streams=\(ctx.pointee.nb_streams)")
            return
        }
        guard let stream = ctx.pointee.streams[Int(videoIndex)],
              let codecpar = stream.pointee.codecpar else {
            setStatus("视频流 codecpar 为空")
            return
        }
        let codecId = codecpar.pointee.codec_id
        let timeBase = stream.pointee.time_base
        // 参考 KSPlayer FFmpegAssetTrack：nominalFrameRate 取流 avg_frame_rate；用于视频时钟半帧阈值。
        let avg = stream.pointee.avg_frame_rate
        let streamFPS: Double = (avg.num > 0 && avg.den > 0) ? Double(avg.num) / Double(avg.den) : 30.0
        DispatchQueue.main.async { [weak self] in
            self?.videoFPS = max(1.0, min(240.0, streamFPS))
        }
        if useHardwareDecode {
            if let vt = FFmpegVideoToolboxDecoder(codecpar: codecpar) {
                let openMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                setStatus("VT 硬解已创建 \(codecpar.pointee.width)x\(codecpar.pointee.height) codec=\(codecId.rawValue) open=\(openMs)ms")
                runVideoToolbox(ctx: ctx, videoIndex: videoIndex, vt: vt, startedAt: startedAt, timeBase: timeBase)
                return
            } else {
                setStatus("VT 初始化失败（仅 H264/HEVC + extradata），回退软解")
            }
        }
        guard let codec = avcodec_find_decoder(codecId) else {
            setStatus("avcodec_find_decoder 失败 codecId=\(codecId.rawValue)")
            return
        }
        codecCtxOpt = avcodec_alloc_context3(codec)
        guard let codecCtx = codecCtxOpt else {
            setStatus("avcodec_alloc_context3 失败")
            return
        }
        let parRet = avcodec_parameters_to_context(codecCtx, codecpar)
        guard parRet >= 0 else {
            setStatus("avcodec_parameters_to_context 失败 code=\(parRet)")
            return
        }
        let openCodecRet = avcodec_open2(codecCtx, codec, nil)
        guard openCodecRet == 0 else {
            setStatus("avcodec_open2 失败 code=\(openCodecRet)")
            return
        }
        packetOpt = av_packet_alloc()
        frameOpt = av_frame_alloc()
        guard let packet = packetOpt, let frame = frameOpt else {
            setStatus("packet / frame 分配失败")
            return
        }

        let openMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        setStatus("已打开 \(codecpar.pointee.width)x\(codecpar.pointee.height) codec=\(codecId.rawValue) tb=\(timeBase.num)/\(timeBase.den) open=\(openMs)ms")

        var decodedFrames = 0
        var lastLogAt = Date()

        while !isStopRequested() {
            let readRet = av_read_frame(ctx, packet)
            if readRet < 0 {
                if !isStopRequested() {
                    setStatus("读取结束 code=\(readRet) 已解码=\(decodedFrames)")
                }
                break
            }
            if packet.pointee.stream_index != videoIndex {
                av_packet_unref(packet)
                continue
            }
            let sendRet = avcodec_send_packet(codecCtx, packet)
            av_packet_unref(packet)
            if sendRet < 0 {
                setStatus("avcodec_send_packet 失败 code=\(sendRet)")
                continue
            }
            while !isStopRequested() {
                let recvRet = avcodec_receive_frame(codecCtx, frame)
                if recvRet != 0 { break }
                decodedFrames += 1
                if decodedFrames == 1 {
                    let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
                    let text = "首帧 \(frame.pointee.width)x\(frame.pointee.height) fmt=\(frame.pointee.format) 耗时=\(ms)ms"
                    setStatus(text)
                }
                if let made = makeSampleBuffer(from: frame, timeBase: timeBase) {
                    pushDecodedFrame(made.sample, time: made.time)
                }
                av_frame_unref(frame)
                if decodedFrames % 30 == 0 {
                    let now = Date()
                    let fps = 30.0 / max(0.001, now.timeIntervalSince(lastLogAt))
                    lastLogAt = now
                    let frames = decodedFrames
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.status = "解码 \(frames) 帧 \(String(format: "%.1f", fps))fps 待排 \(self.pendingSamples.count)"
                    }
                }
            }
        }
        if !isStopRequested() {
            setStatus("结束 已解码 \(decodedFrames) 帧")
        } else {
            AppLog.shared.log("FFmpegSpike 已停止 已解码=\(decodedFrames)")
        }
    }

    // MARK: - VideoToolbox 硬解分支（参考 KSPlayer VideoToolboxDecode.swift）

    private func runVideoToolbox(ctx: UnsafeMutablePointer<AVFormatContext>,
                                 videoIndex: Int32,
                                 vt: FFmpegVideoToolboxDecoder,
                                 startedAt: Date,
                                 timeBase: AVRational) {
        var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        defer { av_packet_free(&packet) }
        guard let packet else {
            setStatus("VT packet 分配失败")
            return
        }
        stateLock.lock()
        vtStartedAt = startedAt
        vtSubmittedFrames = 0
        vtDecodedFrames = 0
        vtErrors = 0
        vtReportedFirst = false
        stateLock.unlock()

        var submitted = 0
        var firstPts: Int64?
        while !isStopRequested() {
            let readRet = av_read_frame(ctx, packet)
            if readRet < 0 {
                if !isStopRequested() {
                    setStatus("VT 读取结束 code=\(readRet) 已提交=\(submitted)")
                }
                break
            }
            if packet.pointee.stream_index != videoIndex {
                av_packet_unref(packet)
                continue
            }
            let size = Int(packet.pointee.size)
            if let data = packet.pointee.data, size > 0 {
                submitted += 1
                stateLock.lock()
                vtSubmittedFrames += 1
                stateLock.unlock()
                var videoPts = CMTime.zero
                let rawPts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                if rawPts != Int64.min, timeBase.num > 0, timeBase.den > 0 {
                    if firstPts == nil { firstPts = rawPts }
                    var delta = rawPts - (firstPts ?? rawPts)
                    if delta < 0 { delta = 0 }
                    videoPts = CMTime(value: delta * Int64(timeBase.num), timescale: CMTimeScale(timeBase.den))
                }
                let status = vt.decode(data: data, size: size, pts: videoPts) { [weak self] status, infoFlags, imageBuffer, pts in
                    self?.handleVTDecoded(status: status, infoFlags: infoFlags, imageBuffer: imageBuffer, pts: pts)
                }
                if status < 0 {
                    stateLock.lock()
                    vtErrors += 1
                    let errors = vtErrors
                    stateLock.unlock()
                    if errors <= 3 {
                        AppLog.shared.log("FFmpegSpike VT decode 调用失败 code=\(status) size=\(size)")
                    }
                }
            }
            av_packet_unref(packet)
        }
        if isStopRequested() {
            AppLog.shared.log("FFmpegSpike VT 已停止 提交=\(submitted)")
        }
    }

    /// VTDecompressionSessionDecodeFrame 的异步回调；可能在任意队列，计数用 stateLock 保护。
    private func handleVTDecoded(status: OSStatus, infoFlags: VTDecodeInfoFlags,
                                 imageBuffer: CVImageBuffer?, pts: CMTime) {
        if status != noErr || infoFlags.contains(.frameDropped) || imageBuffer == nil {
            stateLock.lock()
            vtErrors += 1
            let errors = vtErrors
            stateLock.unlock()
            if errors <= 3 {
                AppLog.shared.log("FFmpegSpike VT 解码错误 status=\(status) dropped=\(infoFlags.contains(.frameDropped))")
            }
            return
        }
        guard let imageBuffer else { return }
        if let sample = makeDisplaySampleBuffer(imageBuffer: imageBuffer, pts: pts) {
            pushDecodedFrame(sample, time: pts.isValid ? pts.seconds : 0)
        }
        stateLock.lock()
        vtDecodedFrames += 1
        let count = vtDecodedFrames
        let submitted = vtSubmittedFrames
        let errors = vtErrors
        let first = !vtReportedFirst
        if first { vtReportedFirst = true }
        let elapsedMs = Int(Date().timeIntervalSince(vtStartedAt) * 1000)
        stateLock.unlock()

        if first {
            setStatus("VT 首帧 耗时=\(elapsedMs)ms")
        } else if count % 30 == 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.status = "VT 提交 \(submitted) 解码 \(count) 入队 \(self.enqueuedSamples) 待排 \(self.pendingSamples.count) 错 \(errors)"
            }
        }
    }

    // MARK: - AVFrame → BGRA CVPixelBuffer → CMSampleBuffer

    private func makeSampleBuffer(from frame: UnsafeMutablePointer<AVFrame>,
                                  timeBase: AVRational) -> (sample: CMSampleBuffer, time: TimeInterval)? {
        let width = frame.pointee.width
        let height = frame.pointee.height
        guard width > 0, height > 0 else { return nil }
        let srcFormat = AVPixelFormat(rawValue: frame.pointee.format)

        // 参考 KSPlayer Resample.swift VideoSwresample.setup：缓存 sws context，按源格式/尺寸重建。
        if swsCtx == nil || swsWidth != width || swsHeight != height || swsFormat != srcFormat {
            swsCtx = sws_getCachedContext(swsCtx, width, height, srcFormat,
                                          width, height, AV_PIX_FMT_BGRA,
                                          SWS_BILINEAR, nil, nil, nil)
            swsWidth = width
            swsHeight = height
            swsFormat = srcFormat
        }
        guard let swsCtx else { return nil }

        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let createRet = CVPixelBufferCreate(kCFAllocatorDefault, Int(width), Int(height),
                                            kCVPixelFormatType_32BGRA,
                                            attrs as CFDictionary, &pixelBuffer)
        guard createRet == kCVReturnSuccess, let pb = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)

        // KSPlayer Resample.swift 用 `Array(tuple: frame.data)` 取 8 个平面指针；这里直接取元组字段。
        let srcData: [UnsafePointer<UInt8>?] = [
            immutablePointer(frame.pointee.data.0),
            immutablePointer(frame.pointee.data.1),
            immutablePointer(frame.pointee.data.2),
            immutablePointer(frame.pointee.data.3),
            immutablePointer(frame.pointee.data.4),
            immutablePointer(frame.pointee.data.5),
            immutablePointer(frame.pointee.data.6),
            immutablePointer(frame.pointee.data.7),
        ]
        let srcStride: [Int32] = [
            frame.pointee.linesize.0, frame.pointee.linesize.1,
            frame.pointee.linesize.2, frame.pointee.linesize.3,
            frame.pointee.linesize.4, frame.pointee.linesize.5,
            frame.pointee.linesize.6, frame.pointee.linesize.7,
        ]
        let dstData: [UnsafeMutablePointer<UInt8>?] = [base.assumingMemoryBound(to: UInt8.self)]
        let dstStride: [Int32] = [Int32(bytesPerRow)]
        let scaledLines = sws_scale(swsCtx, srcData, srcStride, 0, height, dstData, dstStride)
        if scaledLines <= 0 { return nil }

        // PTS 用 FFmpeg 流时基换算（KSPlayer VideoSwresample/MEPlayerItem 的做法），首帧起 0。
        var pts = CMTime.zero
        let rawPts = frame.pointee.best_effort_timestamp
        if rawPts != Int64.min {
            if firstPts == nil { firstPts = rawPts }
            if let first = firstPts, timeBase.num > 0, timeBase.den > 0 {
                var delta = rawPts - first
                if delta < 0 { delta = 0 }
                pts = CMTime(value: delta * Int64(timeBase.num), timescale: CMTimeScale(timeBase.den))
            }
        }

        guard let sample = makeDisplaySampleBuffer(imageBuffer: pb, pts: pts) else { return nil }
        return (sample, pts.seconds)
    }

    /// 把 CVPixelBuffer（软解 sws 输出，或 VT 硬解输出）包成上屏用 CMSampleBuffer。
    /// 参考 KSPlayer 的 CMSampleBufferCreateReadyWithImageBuffer 路径 + Apple AVSampleBufferDisplayLayer 文档。
    private func makeDisplaySampleBuffer(imageBuffer: CVImageBuffer, pts: CMTime) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        let descRet = CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                                   imageBuffer: imageBuffer,
                                                                   formatDescriptionOut: &formatDescription)
        guard descRet == noErr, let formatDescription else { return nil }

        let presentation = pts.isValid ? pts : .zero
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: presentation,
                                        decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let sbRet = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                             imageBuffer: imageBuffer,
                                                             formatDescription: formatDescription,
                                                             sampleTiming: &timing,
                                                             sampleBufferOut: &sampleBuffer)
        guard sbRet == noErr, let sb = sampleBuffer else { return nil }

        // 直播低延迟：立即显示（Apple AVSampleBufferDisplayLayer 文档 kCMSampleAttachmentKey_DisplayImmediately）。
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let array = attachments as NSArray
            if let dict = array.firstObject as? NSMutableDictionary {
                dict[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
            }
        }
        return sb
    }

    private func immutablePointer(_ pointer: UnsafeMutablePointer<UInt8>?) -> UnsafePointer<UInt8>? {
        guard let pointer else { return nil }
        return UnsafePointer(pointer)
    }

    // MARK: - 解码帧队列 → CADisplayLink 按 PTS 拉帧上屏

    /// 解码线程生产：只入队，不直接上屏（避免硬解回调突发直接把画面冲乱）。
    private func pushDecodedFrame(_ sampleBuffer: CMSampleBuffer, time: TimeInterval) {
        frameLock.lock()
        pacedFrames.append(PacedFrame(sample: sampleBuffer, time: time))
        frameLock.unlock()
    }

    /// 参考 KSPlayer `MetalPlayView` 的 `CADisplayLink` + `MEPlayerItem.setVideo(time:)`
    /// 与 `KSOptions.videoClockSync`：
    /// - 主时钟（当前无音频，isAudioStalled 同 KSPlayer `mainClock()` 取 videoClock）
    ///   = 上一张上屏帧 PTS + 距该帧上屏的主机经过时间；
    /// - 下一帧 PTS 比主时钟晚 >= 半帧 → 等下一次 display link；
    /// - 晚 > 4 帧 → 按 KSPlayer `.dropNextFrame` 多丢一帧追进度；
    /// - 其余按 `.next` 上屏并更新 videoClock。
    @objc private func displayTick(_ link: CADisplayLink) {
        _ = link
        let nowHost = CACurrentMediaTime()
        let fps = max(1.0, videoFPS)
        let frameDuration = 1.0 / fps

        var frameToPresent: PacedFrame?
        var droppedNow = 0
        frameLock.lock()
        guard !pacedFrames.isEmpty else {
            frameLock.unlock()
            return
        }
        if !videoClockValid {
            frameToPresent = pacedFrames.removeFirst()
        } else {
            let desire = videoClockTime + (nowHost - videoClockLastHost)
            let next = pacedFrames[0]
            let diff = next.time - desire
            if diff >= frameDuration / 2 {
                frameLock.unlock()
                return
            }
            frameToPresent = pacedFrames.removeFirst()
            if diff < -4 * frameDuration {
                if !pacedFrames.isEmpty {
                    pacedFrames.removeFirst()
                    droppedNow = 1
                }
            }
        }
        let queueDepth = pacedFrames.count
        frameLock.unlock()

        guard let frame = frameToPresent else { return }
        presentOnMain(frame.sample)
        videoClockTime = frame.time
        videoClockLastHost = nowHost
        videoClockValid = true
        displayedFrames += 1
        droppedLateFrames += droppedNow
        if displayedFrames % 30 == 0 {
            status = "显示 \(displayedFrames) 帧 队列 \(queueDepth) 晚丢 \(droppedLateFrames) 入队 \(enqueuedSamples)"
        }
    }

    /// 主线程：把到点的帧交给图层；图层忙则进 pending 队列，由 AVQueuedSampleBufferRendering 回调再喂。
    private func presentOnMain(_ sampleBuffer: CMSampleBuffer) {
        guard let layer = displayView.layer as? AVSampleBufferDisplayLayer else { return }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            layer.flush()
        }
        if layer.isReadyForMoreMediaData {
            layer.enqueue(sampleBuffer)
            enqueuedSamples += 1
        } else {
            pendingSamples.append(sampleBuffer)
            startLayerRequestingIfNeeded()
        }
    }

    private func startLayerRequestingIfNeeded() {
        guard !layerRequesting,
              let layer = displayView.layer as? AVSampleBufferDisplayLayer else { return }
        layerRequesting = true
        layer.requestMediaDataWhenReady(on: .main) { [weak self] in
            self?.drainPendingSamples()
        }
    }

    private func drainPendingSamples() {
        guard let layer = displayView.layer as? AVSampleBufferDisplayLayer else {
            pendingSamples.removeAll()
            layerRequesting = false
            return
        }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            layer.flush()
        }
        while layer.isReadyForMoreMediaData, !pendingSamples.isEmpty {
            let sample = pendingSamples.removeFirst()
            layer.enqueue(sample)
            enqueuedSamples += 1
        }
        if pendingSamples.isEmpty {
            layerRequesting = false
            layer.stopRequestingMediaData()
        }
    }
}

/// 路线 B 最小 spike 页面（对照 KSPlayerSpikeView 的独立验证页）。
struct FFmpegSpikeView: View {
    let url: URL
    let useHardwareDecode: Bool
    @Environment(\.dismiss) private var dismiss
    @StateObject private var player: FFmpegSpikePlayer

    init(url: URL, useHardwareDecode: Bool = false) {
        self.url = url
        self.useHardwareDecode = useHardwareDecode
        _player = StateObject(wrappedValue: FFmpegSpikePlayer(url: url, useHardwareDecode: useHardwareDecode))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            LiveSurface(view: player.displayView)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("FFmpeg spike")
                        .font(.headline.weight(.semibold))
                    Spacer()
                    Button("关闭") { dismiss() }
                        .buttonStyle(.borderedProminent)
                }
                Text(player.status)
                    .font(.caption.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                Text("scheme=\(url.scheme ?? "-") host=\(url.host ?? "-")")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(12)
            .foregroundStyle(.white)
        }
        .background(Color.black)
        .onAppear { player.start() }
        .onDisappear { player.stop() }
    }
}
