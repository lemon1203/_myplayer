import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// 自研录制：挂在 KSMEPlayer 输出 `renderSource` 上的旁路代理。
///
/// 播放仍由 KSPlayer 的 `MetalPlayView` / `AudioEnginePlayer` 按原逻辑拉帧、同步、上屏；
/// 代理在把帧原样返回给播放器的同时，复制一份给 `NativeRecorder`（AVAssetWriter）：
/// - 视频：`getVideoOutputRender(force:)` → `VideoVTBFrame.corePixelBuffer`（CVPixelBuffer）+ 流时基 PTS；
/// - 音频：`getAudioOutputRender()` → `AudioFrame.toPCMBuffer()`（AVAudioPCMBuffer）+ 流时基 PTS。
///
/// 不修改 `KSPlayerCore` 的播放逻辑，也不调用 KSMEPlayer 的文件级录制 `startRecord/stopRecord`。
final class KSRecordingRenderSourceProxy: OutputRenderSourceDelegate {
    weak var audioUpstream: OutputRenderSourceDelegate?
    weak var videoUpstream: OutputRenderSourceDelegate?

    private let formatLock = NSLock()
    private let recorderLock = NSLock()
    private var storedRecorder: NativeRecorder?
    private var storedAudioFormat: AVAudioFormat?
    private var storedVideoSize: CGSize = .zero

    /// 录制器按分段替换；读写加锁，保证视频/音频回调不会读到正在替换的半个引用。
    var recorder: NativeRecorder? {
        get {
            recorderLock.lock()
            defer { recorderLock.unlock() }
            return storedRecorder
        }
        set {
            recorderLock.lock()
            storedRecorder = newValue
            recorderLock.unlock()
        }
    }

    var latestAudioFormat: AVAudioFormat? {
        formatLock.lock()
        defer { formatLock.unlock() }
        return storedAudioFormat
    }

    var latestVideoSize: CGSize {
        formatLock.lock()
        defer { formatLock.unlock() }
        return storedVideoSize
    }

    func getVideoOutputRender(force: Bool) -> VideoVTBFrame? {
        guard let frame = videoUpstream?.getVideoOutputRender(force: force) else { return nil }
        if let corePixelBuffer = frame.corePixelBuffer,
           let pixelBuffer = corePixelBuffer.cvPixelBuffer {
            let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer),
                              height: CVPixelBufferGetHeight(pixelBuffer))
            formatLock.lock()
            storedVideoSize = size
            formatLock.unlock()
            if let recorder, recorder.isRecording {
                recorder.append(pixelBuffer: pixelBuffer, at: frame.timebase.cmtime(for: frame.timestamp))
            }
        }
        return frame
    }

    func getAudioOutputRender() -> AudioFrame? {
        guard let frame = audioUpstream?.getAudioOutputRender() else { return nil }
        formatLock.lock()
        storedAudioFormat = frame.audioFormat
        formatLock.unlock()
        if let recorder, recorder.isRecording, let buffer = frame.toPCMBuffer() {
            recorder.append(audio: buffer, at: frame.timebase.cmtime(for: frame.timestamp))
        }
        return frame
    }

    func setAudio(time: CMTime, position: Int64) {
        audioUpstream?.setAudio(time: time, position: position)
    }

    func setVideo(time: CMTime, position: Int64) {
        videoUpstream?.setVideo(time: time, position: position)
    }
}
