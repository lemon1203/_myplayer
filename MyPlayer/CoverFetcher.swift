import Foundation
import AVFoundation
import VideoToolbox
import CoreMedia
import UIKit
import QuartzCore
import CoreImage

/// 离线抓封面（对应 iPlayer 封面设置里"流媒体在线时自动刷新封面首帧"）：
/// 探测到在线后，连上去读第一个关键帧，解出一张图就断开，不打开播放页。
///
/// 限制：同一时刻只抓一路，同一个地址 60 秒内不重复抓，整体 12 秒超时。
final class CoverFetcher {

    static let shared = CoverFetcher()

    private let queue = DispatchQueue(label: "cover.fetcher")
    private var busy = false
    private var lastTry: [String: Date] = [:]
    private var sessionGeneration: UInt64 = 0
    /// 定时批量刷新时排队，逐个抓；避免 busy 时把后续链接直接丢掉。
    private var pending: [String] = []
    private var pendingForce: [String: Bool] = [:]

    private var client: RTMPClient?
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var nalLength: Int32 = 4
    private var saved = false
    private var currentURL: String = ""

    private init() {}

    /// 取消对指定 URL 的抓封面（播放开始时调用，避免与播放抢 token）
    func cancel(_ urlString: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.pending.removeAll { $0 == urlString }
            self.pendingForce.removeValue(forKey: urlString)
        if self.currentURL == urlString, !self.saved {
            self.sessionGeneration &+= 1
            self.client?.stop()
                self.client = nil
                if let s = self.session { VTDecompressionSessionInvalidate(s) }
                self.session = nil
                self.formatDesc = nil
                self.busy = false
                self.startNextIfNeeded()
                AppLog.shared.log("取消抓封面（开始播放）")
            }
        }
    }

    func request(_ urlString: String, force: Bool = false) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.enqueue(urlString, force: force)
        }
    }

    private func enqueue(_ urlString: String, force: Bool) {
        // 正在播放的流跳过抓封面：同一 token 只推一路，抓封面会和播放抢流。
        guard !LivePlayer.isPlaying(url: urlString) else { return }
        // 只有"正在抓这一路"时才去重；抓完后的当前 URL 允许 force 再次入队。
        if busy && urlString == currentURL { return }

        if pending.contains(urlString) {
            if force { pendingForce[urlString] = true }
            return
        }

        // 普通请求保留 60 秒去重；定时强制刷新跳过。
        if !force, let t = lastTry[urlString], Date().timeIntervalSince(t) < 60 { return }

        pending.append(urlString)
        pendingForce[urlString] = force
        startNextIfNeeded()
    }

    /// 必须在 queue 内调用。一次只跑一路，完成后自动接下一路。
    private func startNextIfNeeded() {
        guard !busy, !pending.isEmpty else { return }
        let urlString = pending.removeFirst()
        let force = pendingForce.removeValue(forKey: urlString) ?? false

        if !force, let t = lastTry[urlString], Date().timeIntervalSince(t) < 60 {
            startNextIfNeeded()
            return
        }

        lastTry[urlString] = Date()
        busy = true
        run(urlString)
    }

    // MARK: 主体

    private func run(_ urlString: String) {
        sessionGeneration &+= 1
        let generation = sessionGeneration
        currentURL = urlString
        saved = false
        guard let u = URL(string: urlString) else { finish(nil, generation: generation); return }

        let c = RTMPClient(url: u)
        c.onEvent = { [weak self] e in self?.handle(e, generation: generation) }
        client = c
        c.start()

        queue.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self = self, self.sessionGeneration == generation, !self.saved else { return }
            self.finish(nil, generation: generation)
        }
    }

    private func handle(_ e: RTMPClient.Event, generation: UInt64) {
        guard sessionGeneration == generation else { return }
        switch e {
        case .video(let data, _):
            onVideo(data, generation: generation)
        case .failed, .closed:
            if !saved { finish(nil, generation: generation) }
        default:
            break
        }
    }

    private func onVideo(_ data: Data, generation: UInt64) {
        guard data.count >= 5 else { return }
        guard data[0] & 0x0F == 7 else { return }          // 只认 H.264
        let packetType = data[1]

        if packetType == 0 {
            configure(data.subdata(in: 5..<data.count), generation: generation)
            return
        }
        guard packetType == 1, let s = session, let fd = formatDesc else { return }
        let payload = data.subdata(in: 5..<data.count)
        decode(payload, session: s, format: fd, generation: generation)
    }

    private func configure(_ avcC: Data, generation: UInt64) {
        guard avcC.count >= 7 else { return }
        nalLength = Int32(avcC[4] & 0x03) + 1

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
        guard sets.count >= 2 else { return }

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
            nalUnitHeaderLength: nalLength,
            formatDescriptionOut: &desc)
        holders.forEach { $0.deallocate() }
        guard st == noErr, let fd = desc else { return }
        formatDesc = fd

        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var vts: VTDecompressionSession?
        let st2 = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fd,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &vts)
        if st2 == noErr { session = vts }
    }

    private func decode(_ avcc: Data, session: VTDecompressionSession,
                        format: CMVideoFormatDescription, generation: UInt64) {
        var bb: CMBlockBuffer?
        let n = avcc.count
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
        guard st == kCMBlockBufferNoErr, let buffer = bb else { return }
        let st2 = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: buffer,
                                                 offsetIntoDestination: 0, dataLength: n)
        }
        guard st2 == kCMBlockBufferNoErr else { return }

        var size = n
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(CACurrentMediaTime() * 1000), timescale: 1000),
            decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let st3 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: buffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sb)
        guard st3 == noErr, let sample = sb else { return }

        let st4 = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr, let pb = imageBuffer else { return }
            self?.finish(pb, generation: generation)
        }
        if st4 != noErr { finish(nil, generation: generation) }
    }

    // MARK: 收尾

    private func finish(_ pixel: CVImageBuffer?, generation: UInt64) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.sessionGeneration == generation, !self.saved else { return }
            self.saved = true
            let urlString = self.currentURL
            var image: UIImage?
            if let pb = pixel {
                let ci = CIImage(cvPixelBuffer: pb)
                if let cg = CIContext().createCGImage(ci, from: ci.extent) {
                    image = UIImage(cgImage: cg)
                }
            }
            if let img = image, CoverStore.save(img, for: urlString) {
                AppLog.shared.log("已抓取封面（探测首帧）")
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .coverUpdated, object: urlString)
                }
            }

            self.client?.stop()
            self.client = nil
            if let s = self.session { VTDecompressionSessionInvalidate(s) }
            self.session = nil
            self.formatDesc = nil
            self.currentURL = ""
            self.busy = false
            self.startNextIfNeeded()
        }
    }
}
