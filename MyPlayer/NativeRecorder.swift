import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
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
    private let queue = DispatchQueue(label: "nativerecorder")
    private var sessionStarted = false
    private var baseTime: CMTime = .zero
    private var lastVideoTime: CMTime = .zero
    private var lastAudioTime: CMTime = .zero

    /// 结束时回调：文件路径、秒数
    var onFinish: ((URL?, Double) -> Void)?
    var onError: ((String) -> Void)?

    // MARK: 开始

    @discardableResult
    func start(path: URL, size: CGSize, audioFormat: AVAudioFormat?,
               bitrate requestedBitrate: Int? = nil) -> Bool {
        let bitrate = requestedBitrate ?? 4_000_000
        guard !isRecording else { return false }
        guard size.width >= 16, size.height >= 16 else {
            onError?("画面尺寸无效")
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
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            let ad = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: vi, sourcePixelBufferAttributes: attrs)

            guard w.canAdd(vi) else {
                onError?("无法添加视频轨")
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
                onError?("写入器启动失败：\(w.error?.localizedDescription ?? "")")
                return false
            }
            w.startSession(atSourceTime: .zero)

            queue.sync {
                writer = w
                videoInput = vi
                audioInput = ai
                adaptor = ad
                outputURL = path
                frameCount = 0
                sessionStarted = true
                baseTime = CMTime(value: Int64(CACurrentMediaTime() * 1000), timescale: 1000)
                lastVideoTime = .zero
                lastAudioTime = .zero
                isRecording = true
            }
            return true
        } catch {
            onError?("创建写入器失败：\(error.localizedDescription)")
            return false
        }
    }

    // MARK: 写入

    /// 送一帧画面（BGRA 会由 adaptor 负责转换）
    func append(pixelBuffer: CVPixelBuffer) {
        guard isRecording else { return }
        queue.async { [weak self] in
            guard let self = self, let adaptor = self.adaptor,
                  let input = self.videoInput, input.isReadyForMoreMediaData else { return }

            let now = CMTime(value: Int64(CACurrentMediaTime() * 1000), timescale: 1000)
            var t = CMTimeSubtract(now, self.baseTime)
            if t < .zero { t = .zero }
            if t <= self.lastVideoTime { t = CMTimeAdd(self.lastVideoTime, CMTime(value: 1, timescale: 30)) }
            self.lastVideoTime = t

            if adaptor.append(pixelBuffer, withPresentationTime: t) {
                self.frameCount += 1
            }
        }
    }

    /// 送一段 PCM（会被编码成 AAC）
    func append(audio buffer: AVAudioPCMBuffer) {
        guard isRecording else { return }
        queue.async { [weak self] in
            guard let self = self, let input = self.audioInput,
                  input.isReadyForMoreMediaData else { return }
            guard let sb = Self.makeSampleBuffer(from: buffer, at: self.lastAudioTime) else { return }
            if input.append(sb) {
                let dur = CMTime(value: CMTimeValue(buffer.frameLength),
                                 timescale: CMTimeScale(buffer.format.sampleRate))
                self.lastAudioTime = CMTimeAdd(self.lastAudioTime, dur)
            }
        }
    }

    // MARK: 结束

    func stop() {
        guard isRecording else { return }
        isRecording = false
        let url = outputURL
        let frames = frameCount

        queue.async { [weak self] in
            guard let self = self, let w = self.writer else { return }
            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()
            w.endSession(atSourceTime: CMTimeMaximum(self.lastVideoTime, self.lastAudioTime))
            w.finishWriting {
                // AVAssetWriter 没有 currentTime；时长用录制中记录的最后一个时间戳
                let end = CMTimeMaximum(self.lastVideoTime, self.lastAudioTime)
                let seconds = CMTimeGetSeconds(end)
                DispatchQueue.main.async {
                    self.onFinish?(w.status == .completed ? url : nil, seconds)
                }
                _ = frames
                self.writer = nil
                self.videoInput = nil
                self.audioInput = nil
                self.adaptor = nil
            }
        }
    }

    // MARK: PCM → CMSampleBuffer

    private static func makeSampleBuffer(from buffer: AVAudioPCMBuffer,
                                         at pts: CMTime) -> CMSampleBuffer? {
        let fmt = buffer.format
        guard let chData = buffer.floatChannelData else { return nil }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return nil }
        let channels = Int(fmt.channelCount)

        // fmt 是 non-interleaved：每声道一个平面，先交错成 [L,R,L,R...] 再写入 CMSampleBuffer
        var interleaved = [Float](repeating: 0, count: frames * channels)
        for c in 0..<channels {
            for i in 0..<frames {
                interleaved[i * channels + c] = chData[c][i]
            }
        }
        let byteCount = interleaved.count * MemoryLayout<Float>.size

        var asbd = AudioStreamBasicDescription(
            mSampleRate: fmt.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0)

        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc) == noErr, let desc = formatDesc else { return nil }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: 0,
            flags: 0,
            blockBufferOut: &block) == kCMBlockBufferNoErr, let bb = block else { return nil }

        let copied = interleaved.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(fmt.sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sampleSize = byteCount
        var sb: CMSampleBuffer?
        let st = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sb)
        guard st == noErr else { return nil }
        return sb
    }
}
