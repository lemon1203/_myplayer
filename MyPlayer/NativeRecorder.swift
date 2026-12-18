import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox
import UIKit
import QuartzCore

/// 原生内核录制器：把解码后的画面重新编码成 H.264 + AAC 的 MP4。
///
/// 为什么重编码而不是直接存原始流：
///   · RTMP 进来的 H.264 是 AVCC 格式，AAC 是裸帧，直接封装成 MP4 需要自己写
///     moov 与 sample table；交给 AVAssetWriter 重编码更稳，还能顺带固定码率。
///   · 重编码用 VideoToolbox 硬件编码器，1080p 30fps 功耗可接受。
///
/// 时间轴：录制器自己从 0 开始计时（不是用的流时间戳），
/// 所以哪怕源时间戳是坏的，录出来的文件也是正常时长、可拖动的。
final class NativeRecorder {

    private(set) var isRecording = false
    private(set) var outputURL: URL?
    private(set) var frameCount = 0

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private let expectedPixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private var targetSize: CGSize = .zero
    private var transferSession: VTPixelTransferSession?
    private var sessionID: UInt64 = 0
    private var isFinishing = false
    private let queue = DispatchQueue(label: "nativerecorder")
    private var sessionStarted = false
    private var baseTime: CMTime = .zero
    /// 显式媒体时间戳（KSPlayer 输出帧的流时基 PTS）用的公共起点；与旧内核的主机时间路径互不影响。
    private var mediaBaseTime: CMTime = .invalid
    private var lastVideoTime: CMTime = .zero
    private var lastAudioTime: CMTime = .zero

    /// 结束时回调：文件路径、秒数、失败原因（成功时为 nil）。
    /// 只有 AVAssetWriter.finishWriting 的真实结果回来后才触发。
    var onFinish: ((URL?, Double, String?) -> Void)?
    var onError: ((String) -> Void)?

    // MARK: 开始

    @discardableResult
    func start(path: URL, size: CGSize, audioFormat: AVAudioFormat?,
               bitrate requestedBitrate: Int? = nil) -> Bool {
        let bitrate = requestedBitrate ?? 4_000_000
        guard !isRecording, !isFinishing else { return false }
        guard size.width >= 16, size.height >= 16 else {
            onError?("画面尺寸无效：还没收到可录制的视频帧，请等画面出现后重试")
            return false
        }

        let fm = FileManager.default
        try? fm.removeItem(at: path)

        do {
            let w = try AVAssetWriter(outputURL: path, fileType: .mp4)

            // 视频：H.264 硬件编码
            let ww = Int(size.width.rounded(.down) / 2) * 2
            let hh = Int(size.height.rounded(.down) / 2) * 2
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: ww,
                AVVideoHeightKey: hh,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoMaxKeyFrameIntervalKey: 30
                ]
            ]
            let vi = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vi.expectsMediaDataInRealTime = true
            // 解码器输出的是 420v（NV12），adaptor 必须声明同一格式，
            // 否则 append 会静默失败、录出空文件
            // 只声明像素格式，不写死宽高：
            // 各条流分辨率可能不同，写死会导致 append 因尺寸不符而失败
            targetSize = CGSize(width: ww, height: hh)
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: expectedPixelFormat,
                kCVPixelBufferWidthKey as String: ww,
                kCVPixelBufferHeightKey as String: hh,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            let ad = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: vi, sourcePixelBufferAttributes: attrs)
            var transfer: VTPixelTransferSession?
            if VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr {
                transferSession = transfer
            }

            guard w.canAdd(vi) else {
                onError?("视频轨创建失败：设备编码资源暂时不足，请重启 App 后重试")
                return false
            }
            w.add(vi)

            // 音频：如果有 AAC 解码出来的 PCM，就一并录
            var ai: AVAssetWriterInput?
            if let fmt = audioFormat, fmt.channelCount > 0 {
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVNumberOfChannelsKey: Int(fmt.channelCount),
                    AVSampleRateKey: fmt.sampleRate,
                    AVEncoderBitRateKey: 128_000
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                input.expectsMediaDataInRealTime = true
                if w.canAdd(input) { w.add(input); ai = input }
            }

            guard w.startWriting() else {
                onError?("录制写入器启动失败（\(w.error?.localizedDescription ?? "状态异常")），请检查剩余存储空间后重试")
                return false
            }
            w.startSession(atSourceTime: .zero)

            queue.sync {
                sessionID &+= 1
                isFinishing = false
                writer = w
                videoInput = vi
                audioInput = ai
                adaptor = ad
                outputURL = path
                frameCount = 0
                sessionStarted = true
                baseTime = CMTime(value: Int64(CACurrentMediaTime() * 1000), timescale: 1000)
                mediaBaseTime = .invalid
                lastVideoTime = .zero
                lastAudioTime = .zero
                isRecording = true
            }
            return true
        } catch {
            onError?("创建录制文件失败：\(error.localizedDescription)，请检查文档目录可写后重试")
            return false
        }
    }

    /// 把任意来源的 pixelBuffer 转成 adaptor 期望的格式/尺寸（BGRA→420v 等）
    private func normalizedPixelBuffer(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = Int(targetSize.width)
        let h = Int(targetSize.height)
        if CVPixelBufferGetPixelFormatType(src) == expectedPixelFormat,
           CVPixelBufferGetWidth(src) == w, CVPixelBufferGetHeight(src) == h {
            return src
        }
        guard let pool = adaptor?.pixelBufferPool, let transfer = transferSession else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) == kCVReturnSuccess,
              let out = dst else { return nil }
        guard VTPixelTransferSessionTransferImage(transfer, from: src, to: out) == noErr else { return nil }
        return out
    }

    // MARK: 写入

    /// 送一帧画面（BGRA 会由 adaptor 负责转换）
    func append(pixelBuffer: CVPixelBuffer) {
        guard isRecording else { return }
        queue.async { [weak self] in
            guard let self = self, self.isRecording, let adaptor = self.adaptor,
                  let input = self.videoInput, input.isReadyForMoreMediaData else { return }

            let now = CMTime(value: Int64(CACurrentMediaTime() * 1000), timescale: 1000)
            var t = CMTimeSubtract(now, self.baseTime)
            if t < .zero { t = .zero }
            if t <= self.lastVideoTime { t = CMTimeAdd(self.lastVideoTime, CMTime(value: 1, timescale: 30)) }
            self.lastVideoTime = t

            guard let pb = self.normalizedPixelBuffer(pixelBuffer) else { return }
            if adaptor.append(pb, withPresentationTime: t) {
                self.frameCount += 1
            }
        }
    }

    /// 送一段 PCM（会被编码成 AAC）
    func append(audio buffer: AVAudioPCMBuffer) {
        guard isRecording else { return }
        queue.async { [weak self] in
            guard let self = self, self.isRecording, let input = self.audioInput,
                  input.isReadyForMoreMediaData else { return }
            let now = CMTime(value: Int64(CACurrentMediaTime() * 1000), timescale: 1000)
            var t = CMTimeSubtract(now, self.baseTime)
            if t < .zero { t = .zero }
            if t <= self.lastAudioTime {
                t = CMTimeAdd(self.lastAudioTime, CMTime(value: 1, timescale: 1000))
            }
            guard let sb = Self.makeSampleBuffer(from: buffer, at: t) else { return }
            if input.append(sb) {
                let dur = CMTime(value: CMTimeValue(buffer.frameLength),
                                  timescale: CMTimeScale(buffer.format.sampleRate))
                self.lastAudioTime = CMTimeAdd(t, dur)
            }
        }
    }

    // MARK: 写入（显式媒体 PTS：供 KSPlayer 输出 tap 使用）

    /// 送一帧画面，按媒体 PTS（音视频同一流时间轴）排期；录制器把首个收到的媒体 PTS 归一化为 0。
    func append(pixelBuffer: CVPixelBuffer, at mediaTime: CMTime) {
        guard isRecording else { return }
        queue.async { [weak self] in
            guard let self = self, self.isRecording, let adaptor = self.adaptor,
                  let input = self.videoInput, input.isReadyForMoreMediaData else { return }

            let t = self.normalizedMediaTime(mediaTime, previous: self.lastVideoTime)
            self.lastVideoTime = t
            guard let pb = self.normalizedPixelBuffer(pixelBuffer) else { return }
            if adaptor.append(pb, withPresentationTime: t) {
                self.frameCount += 1
            }
        }
    }

    /// 送一段 PCM，按媒体 PTS 排期（AudioFrame 的流时间基换算后的时间）。
    func append(audio buffer: AVAudioPCMBuffer, at mediaTime: CMTime) {
        guard isRecording else { return }
        queue.async { [weak self] in
            guard let self = self, self.isRecording, let input = self.audioInput,
                  input.isReadyForMoreMediaData else { return }

            let t = self.normalizedMediaTime(mediaTime, previous: self.lastAudioTime)
            guard let sb = Self.makeSampleBuffer(from: buffer, at: t) else { return }
            if input.append(sb) {
                let dur = CMTime(value: CMTimeValue(buffer.frameLength),
                                 timescale: CMTimeScale(buffer.format.sampleRate))
                self.lastAudioTime = CMTimeAdd(t, dur)
            }
        }
    }

    /// 首帧媒体 PTS 作为 0 点；之后按 PTS 差值排期，并保证同一轨单调递增（重复/回退只补 1ms，不改内容顺序）。
    private func normalizedMediaTime(_ mediaTime: CMTime, previous: CMTime) -> CMTime {
        if !mediaBaseTime.isValid {
            mediaBaseTime = mediaTime.isValid ? mediaTime : .zero
        }
        var t = mediaTime.isValid ? CMTimeSubtract(mediaTime, mediaBaseTime) : previous
        if t < .zero { t = .zero }
        if t <= previous {
            t = CMTimeAdd(previous, CMTime(value: 1, timescale: 1000))
        }
        return t
    }

    // MARK: 结束

    func stop() {
        queue.async { [weak self] in
            guard let self = self, self.isRecording, let w = self.writer else { return }
            self.isRecording = false
            self.isFinishing = true
            let sid = self.sessionID
            let url = self.outputURL
            let end = CMTimeMaximum(self.lastVideoTime, self.lastAudioTime)
            let seconds = CMTimeGetSeconds(end)

            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()
            w.endSession(atSourceTime: end)
            w.finishWriting { [weak self] in
                guard let self = self else { return }
                self.queue.async {
                    guard self.sessionID == sid else { return }
                    let wroteFrames = self.frameCount > 0
                    let ok = w.status == .completed && wroteFrames
                    let failure: String?
                    if wroteFrames {
                        failure = ok ? nil
                            : (w.error?.localizedDescription ?? "写入状态异常（\(w.status.rawValue)），请检查存储空间后重试")
                    } else {
                        failure = "没有可录制的视频帧，文件已丢弃"
                        if let u = url { try? FileManager.default.removeItem(at: u) }
                    }
                    let resultURL = ok ? url : nil
                    let resultSeconds = wroteFrames ? seconds : 0
                    self.writer = nil
                    self.videoInput = nil
                    self.audioInput = nil
                    self.adaptor = nil
                    self.transferSession = nil
                    self.isFinishing = false
                    DispatchQueue.main.async {
                        self.onFinish?(resultURL, resultSeconds, failure)
                    }
                }
            }
        }
    }

    // MARK: PCM → CMSampleBuffer

    private static func makeSampleBuffer(from buffer: AVAudioPCMBuffer,
                                         at pts: CMTime) -> CMSampleBuffer? {
        guard buffer.frameLength > 0 else { return nil }
        // 用 AVAudioPCMBuffer 自带的 formatDescription 与 audioBufferList：
        // sampleCount=frameLength，每个 PCM 帧一个 sample，duration 天然正确，
        // 避免手工构造时把 1024 帧声明成 1 帧时长（音轨错乱）。
        var sb: CMSampleBuffer?
        guard CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: buffer.format.formatDescription,
            sampleCount: CMItemCount(buffer.frameLength),
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sb
        ) == noErr, let sampleBuffer = sb else { return nil }

        guard CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            bufferList: buffer.audioBufferList
        ) == noErr else { return nil }

        return sampleBuffer
    }
}
