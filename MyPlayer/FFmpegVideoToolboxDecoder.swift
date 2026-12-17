import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Libavcodec
import Libavutil
import VideoToolbox

/// H.264 / HEVC 的 VideoToolbox 硬件解码器（最小 spike 用）。
///
/// 参考 KSPlayer（revision 08d3150）：
/// - `VideoToolboxDecode.swift`：`VTDecompressionSessionCreate` /
///   `VTDecompressionSessionDecodeFrame`（`._EnableAsynchronousDecompression` + 回调拿 imageBuffer）
///   / `CMFormatDescription.getSampleBuffer`（CMSampleBuffer 包装一个压缩包）。
/// - `FFmpegAssetTrack.swift`：从 `AVCodecParameters` 的 avcC/hvcC extradata 建
///   `CMVideoFormatDescription`；`extradata[4] == 0xFE` 时改 0xFF 并标记 `isConvertNALSize`
///   （3 字节 NAL 长度转 4 字节）。atoms 里用 avcC / hvcC。
///
/// 和 KSPlayer 的差异（都按 Apple CoreMedia API 做，不引入 KSPlayer 内部类型）：
/// - 输入压缩包先复制进自有 CMBlockBuffer（`memoryBlock: nil` + `blockAllocator: kCFAllocatorDefault`），
///   避免异步解码期间 AVPacket 已被 unref 造成 use-after-free；
/// - 只做硬件解码，不支持时 init 返回 nil，由调用方回退 libavcodec 软解。
final class FFmpegVideoToolboxDecoder {
    let formatDescription: CMVideoFormatDescription
    let session: VTDecompressionSession
    let isConvertNALSize: Bool

    init?(codecpar: UnsafeMutablePointer<AVCodecParameters>) {
        let codecId = codecpar.pointee.codec_id
        let codecType: CMVideoCodecType
        let atomsKey: String
        if codecId == AV_CODEC_ID_H264 {
            codecType = kCMVideoCodecType_H264
            atomsKey = "avcC"
        } else if codecId == AV_CODEC_ID_HEVC {
            codecType = kCMVideoCodecType_HEVC
            atomsKey = "hvcC"
        } else {
            return nil
        }

        let width = codecpar.pointee.width
        let height = codecpar.pointee.height
        guard width > 0, height > 0,
              let extradata = codecpar.pointee.extradata,
              codecpar.pointee.extradata_size > 0 else { return nil }
        let extradataSize = Int(codecpar.pointee.extradata_size)
        var convertNALSize = false
        if extradataSize >= 5, extradata[4] == 0xFE {
            // 同 KSPlayer FFmpegAssetTrack：把 avcC 的 NAL 长度前缀 3 字节改为 4 字节。
            extradata[4] = 0xFF
            convertNALSize = true
        }
        isConvertNALSize = convertNALSize

        let atomsData = Data(bytes: extradata, count: extradataSize)
        let fullRange = codecpar.pointee.color_range == AVCOL_RANGE_JPEG
        let extensions: [String: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: [atomsKey: atomsData],
            kCMFormatDescriptionExtension_FullRangeVideo as String: fullRange,
        ]
        var description: CMVideoFormatDescription?
        let descStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &description
        )
        guard descStatus == noErr, let description else { return nil }
        formatDescription = description

        let pixelFormat = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                    : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: Int(width),
            kCVPixelBufferHeightKey as String: Int(height),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var created: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: description,
            decoderSpecification: CMFormatDescriptionGetExtensions(description),
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        guard createStatus == noErr, let created else { return nil }
        session = created
    }

    deinit {
        VTDecompressionSessionInvalidate(session)
    }

    /// 提交一个 H.264/HEVC 压缩包；通过 handler 异步回调解码后的 CVImageBuffer。
    /// 返回 `VTDecompressionSessionDecodeFrame` 的调用状态（<0 表示失败）。
    @discardableResult
    func decode(data: UnsafeMutablePointer<UInt8>, size: Int, pts: CMTime,
                handler: @escaping (OSStatus, VTDecodeInfoFlags, CVImageBuffer?, CMTime) -> Void) -> OSStatus {
        guard let sampleBuffer = makeInputSampleBuffer(data: data, size: size, pts: pts) else {
            return -1
        }
        var infoFlagsOut = VTDecodeInfoFlags.frameDropped
        let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
        return VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer,
                                                 flags: flags, infoFlagsOut: &infoFlagsOut) {
            status, infoFlags, imageBuffer, presentationTimeStamp, _ in
            handler(status, infoFlags, imageBuffer, presentationTimeStamp.isValid ? presentationTimeStamp : pts)
        }
    }

    private func makeInputSampleBuffer(data: UnsafeMutablePointer<UInt8>, size: Int, pts: CMTime) -> CMSampleBuffer? {
        if isConvertNALSize {
            // 同 KSPlayer VideoToolboxDecode.getSampleBuffer：3 字节 NAL 长度 → 4 字节大端。
            var converted = Data()
            converted.reserveCapacity(size)
            var offset = 0
            while offset + 3 <= size {
                let nalSize = (Int(data[offset]) << 16) | (Int(data[offset + 1]) << 8) | Int(data[offset + 2])
                offset += 3
                guard nalSize > 0, offset + nalSize <= size else { break }
                converted.append(UInt8((nalSize >> 24) & 0xFF))
                converted.append(UInt8((nalSize >> 16) & 0xFF))
                converted.append(UInt8((nalSize >> 8) & 0xFF))
                converted.append(UInt8(nalSize & 0xFF))
                converted.append(contentsOf: UnsafeBufferPointer(start: UnsafePointer(data.advanced(by: offset)),
                                                                 count: nalSize))
                offset += nalSize
            }
            guard !converted.isEmpty else { return nil }
            return converted.withUnsafeBytes { raw -> CMSampleBuffer? in
                guard let base = raw.baseAddress else { return nil }
                return makeBlockSampleBuffer(bytes: base, size: converted.count, pts: pts)
            }
        }
        return makeBlockSampleBuffer(bytes: UnsafeRawPointer(data), size: size, pts: pts)
    }

    private func makeBlockSampleBuffer(bytes: UnsafeRawPointer, size: Int, pts: CMTime) -> CMSampleBuffer? {
        guard size > 0 else { return nil }
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: size,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: size,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let blockBuffer else { return nil }
        status = CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: blockBuffer,
                                               offsetIntoDestination: 0, dataLength: size)
        guard status == noErr else { return nil }
        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: pts,
                                        decodeTimeStamp: .invalid)
        status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        return status == noErr ? sampleBuffer : nil
    }
}
