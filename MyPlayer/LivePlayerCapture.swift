import Foundation
import AVKit
import AVFoundation
import CoreImage
import UIKit
import MediaPlayer

/// 原生内核的截图 / 录制 / 画中画。
/// 这些能力挂在 LivePlayer 上，不需要改播放本体。
extension LivePlayer {

    // MARK: 截图

    /// 从解码当场缓存的快照生成图片（避免 VT 缓冲复用导致错乱）
    func snapshotImage() -> UIImage? {
        if let cached = lastSnapshot { return cached }
        if isKSBackend { return nil }
        guard let pb = lastPixel else { return nil }
        return LiveCaptureSupport.image(from: pb)
    }

    /// 截图并存进截图册；返回是否成功
    @discardableResult
    func captureSnapshot(isHiddenSource: Bool = false) -> Bool {
        guard let img = snapshotImage() else { return false }
        return CaptureStore.shared.addShot(img, tag: itemTag, room: itemRoom,
                                           isHiddenSource: isHiddenSource) != nil
    }

    // MARK: 录制

    var isRecordingNow: Bool { isKSBackend ? ksIsRecordingNow : recorder.isRecording }
    /// 当前主动录制段已请求结束、但 finishWriting 尚未回调；矩阵释放格前据此保活到真实结果。
    var isRecordingFinishing: Bool { isKSBackend && ksIsRecordingFinishing }

    /// 开始录制到指定路径；尺寸取当前画面尺寸
    @discardableResult
    func startRecording(to path: URL, bitrate: Int? = nil) -> Bool {
        if isKSBackend {
            guard !ksIsRecordingNow else { return false }
            recordURL = path
            let ok = ksStartRecording(to: path)
            if ok {
                recordStartedAt = Date()
                let bg = BackgroundPlaybackPolicy.continueRecordingEnabled()
                if bg { Notifier.requestIfNeeded() }
            }
            return ok
        }
        let stored = UserDefaults.standard.object(forKey: "recordBitrate") == nil
            ? 4_000_000 : UserDefaults.standard.integer(forKey: "recordBitrate")
        let bitrate = bitrate ?? stored
        guard !recorder.isRecording else { return false }
        let size = pictureSize
        if size.width < 16 || size.height < 16 {
            let visible = "请等画面出现后再开始录制"
            AppLog.shared.log(visible)
            StreamStore.shared.presentFeedback(visible)
            DispatchQueue.main.async {
                HUD.shared.show(visible, seconds: 3)
            }
            return false
        }
        recordURL = path
        let ok = recorder.start(path: path, size: size,
                                audioFormat: currentAudioFormat, bitrate: bitrate)
        if ok {
            recordStartedAt = Date()
            // 允许后台继续录制时，录像结束需要系统通知。
            let bg = BackgroundPlaybackPolicy.continueRecordingEnabled()
            if bg { Notifier.requestIfNeeded() }
        }
        return ok
    }

    /// 录到默认目录，返回生成的文件地址
    @discardableResult
    func startRecordingDefault(isHiddenSource: Bool = false) -> URL? {
        // 文件名带上条目哈希，长按菜单才能"删除这个条目的录像"
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let rnd = Int.random(in: 1000...9999)
        let tag = itemTag
        let room = itemRoom
        let path = CaptureStore.shared.recordsDir
            .appendingPathComponent("rec_\(tag)_\(room)_\(ms)_\(rnd).mp4")
        guard startRecording(to: path) else { return nil }
        CaptureStore.shared.registerRecording(path, isHiddenSource: isHiddenSource)
        return path
    }

    /// 画面填充方式：适应 / 填充 / 拉伸
    func setFillMode(_ index: Int) {
        let gravity: AVLayerVideoGravity
        switch index {
        case 1: gravity = .resizeAspectFill
        case 2: gravity = .resize
        default: gravity = .resizeAspect
        }
        currentGravity = gravity
        if isKSBackend {
            ksApplyFillMode(gravity)
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let layer = self.displayView.layer as? AVSampleBufferDisplayLayer {
                layer.videoGravity = gravity
            }
            if let layer = self.displayView.superview?.layer as? AVSampleBufferDisplayLayer {
                layer.videoGravity = gravity
            }
        }
    }

    /// 矩阵里非首格要静音
    func setVolume(_ v: Float) {
        if isKSBackend { ksSetVolume(v); return }
        // 音频渲染器（AVSampleBufferAudioRenderer）的音量
        audioMixerVolume?(v)
    }

    func stopRecording() {
        if isKSBackend { ksStopRecording(); return }
        recorder.stop()
    }

    // MARK: 画中画

    var pipSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// 直播非 KS 后端的统一管理器入口：回调适配 LivePlayer 既有行为，系统生命周期归管理器。
    private func ensureNonKSPictureInPictureManager() -> UnifiedPictureInPictureController {
        if let existing = pipManager { return existing }

        let samplePlayback = UnifiedPictureInPictureController.SampleBufferPlayback(
            setPlaying: { [weak self] playing in
                guard let self else { return }
                if self.paused == playing { self.togglePlay() }
            },
            isPaused: { [weak self] in self?.paused ?? false }
        )
        let manager = UnifiedPictureInPictureController(
            page: .liveNonKS,
            log: { AppLog.shared.log($0) },
            sampleBufferPlayback: samplePlayback
        )
        manager.onDidStart = { [weak self] _ in
            self?.handlePictureInPictureStartedForBackgroundPolicy()
        }
        manager.onFailed = { [weak self] message, _ in
            let visible = "画中画启动失败：\(message)。请确认系统画中画权限开启后重试"
            AppLog.shared.log(visible)
            let target = self
            DispatchQueue.main.async {
                target?.finishPictureInPictureIfNeeded()
                StreamStore.shared.presentFeedback(visible)
                HUD.shared.show(visible, seconds: 3)
            }
        }
        manager.onStartTimedOut = { [weak self] _ in
            let visible = "画中画启动超时：请确认系统设置已开启画中画后重试"
            AppLog.shared.log(visible)
            let target = self
            DispatchQueue.main.async {
                target?.finishPictureInPictureIfNeeded()
                StreamStore.shared.presentFeedback(visible)
                HUD.shared.show(visible, seconds: 3)
            }
        }
        manager.onDidStop = { [weak self] in
            self?.finishPictureInPictureIfNeeded()
        }
        pipManager = manager
        return manager
    }

    /// 建立画中画控制器（复用显示层，和 iPlayer 的
    /// initWithSampleBufferDisplayLayer:playbackDelegate: 是同一套）
    @discardableResult
    func preparePictureInPicture() -> Bool {
        if isKSBackend { return pipSupported }
        guard pipSupported else {
            AppLog.shared.log("画中画不可用：系统不支持")
            return false
        }
        guard let layer = displayView.layer as? AVSampleBufferDisplayLayer else {
            AppLog.shared.log("画中画不可用：显示层不是 AVSampleBufferDisplayLayer")
            return false
        }

        // 切换显示目标（矩阵↔单播）后 displayView 会变，PiP 必须重新绑定当前 layer，
        // 否则继续喂旧 layer、PiP 画面停住/黑屏
        let d = UserDefaults.standard
        let autoBg = d.object(forKey: "backgroundAutoPiP") == nil
            ? false : d.bool(forKey: "backgroundAutoPiP")
        let manager = ensureNonKSPictureInPictureManager()
        let ok = manager.prepare(
            source: .sampleBufferDisplayLayer(layer),
            requiresLinearPlayback: true,
            canStartAutomatically: autoBg
        )
        if !ok, !manager.hasController { pipManager = nil }
        return ok
    }

    private func startNonKSPictureInPicture(mode: UnifiedPictureInPictureController.StartMode) {
        if pipManager == nil { _ = preparePictureInPicture() }
        guard let manager = pipManager, !manager.isActive else { return }
        _ = manager.start(mode: mode)
    }

    func startPictureInPicture() {
        if isKSBackend { ksStartPiP(); return }
        startNonKSPictureInPicture(mode: .manual)
    }

    /// 退页自动画中画：强持有播放器，页面释放后由 PiP 结束回调负责停流。
    func startPictureInPictureOnExit(
        mode: UnifiedPictureInPictureController.StartMode = .exitAutomatic
    ) {
        guard pipSupported else { return }
        if isKSBackend {
            if pipPopsPlayerPage {
                // 纯 UIKit 页由 KSPlayer 原生 pop/dismiss/present 持有并恢复原 VC，不需要额外强引用；
                // 否则用户从 PiP 关闭时，静态引用会让已退场的播放器一直存活。
                LivePlayer.pipRetainedPlayer = nil
            } else {
                LivePlayer.pipRetainedPlayer = self
            }
            ksStartPiP()
            return
        }
        // 非 KS：强引用改由统一管理器持有，didStop 时释放。
        if pipManager == nil { _ = preparePictureInPicture() }
        pipManager?.retainPageExit(owner: self)
        startNonKSPictureInPicture(mode: mode)
    }

    /// PiP 真正结束后释放强引用并停止播放器；普通页内 PiP 不走这里。
    func finishPictureInPictureIfNeeded() {
        guard let manager = pipManager, manager.retainsPageExit(owner: self) else { return }
        manager.releasePageExitResources()
        stop()
    }

    func stopPictureInPicture() {
        if isKSBackend { ksStopPiP(); return }
        pipManager?.stop()
    }

    // MARK: 锁屏信息与耳机按键

    func enableNowPlaying(title: String) {
        nowPlayingTitle = title
        refreshNowPlayingInfo()
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.removeTarget(nil)
        c.pauseCommand.removeTarget(nil)
        c.togglePlayPauseCommand.removeTarget(nil)
        // 锁屏/耳机按键要真正控制播放/暂停，不是调音量
        _ = c.playCommand.addTarget { [weak self] _ in
            guard let self = self, self.paused else { return .success }
            self.togglePlay()
            self.syncPlaybackRate()
            return .success
        }
        _ = c.pauseCommand.addTarget { [weak self] _ in
            guard let self = self, !self.paused else { return .success }
            self.togglePlay()
            self.syncPlaybackRate()
            return .success
        }
        _ = c.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .success }
            self.togglePlay()
            self.syncPlaybackRate()
            return .success
        }
    }

    /// KSME 重建播放层或切后台后回填系统媒体信息，避免旧层清理导致 Now Playing/灵动岛音频指示消失。
    func refreshNowPlayingInfo() {
        guard let title = nowPlayingTitle, !title.isEmpty else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = title
        info[MPMediaItemPropertyArtist] = "MyPlayer"
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        info[MPNowPlayingInfoPropertyPlaybackRate] = paused ? 0.0 : 1.0
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = playbackTime
        info[MPMediaItemPropertyMediaType] = MPMediaType.anyAudio.rawValue
        if info[MPMediaItemPropertyArtwork] == nil,
           let artwork = LiveCaptureSupport.nowPlayingArtwork() {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// 同步锁屏播放速率显示
    private func syncPlaybackRate() {
        refreshNowPlayingInfo()
    }

    func disableNowPlaying() {
        nowPlayingTitle = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.removeTarget(nil)
        c.pauseCommand.removeTarget(nil)
        c.togglePlayPauseCommand.removeTarget(nil)
    }
}

enum LiveCaptureSupport {
    /// CIContext 创建代价高，全局复用一个
    static let context: CIContext = CIContext(options: [.useSoftwareRenderer: false])

    /// CVPixelBuffer → UIImage，必须在解码回调当场调用（缓冲还没被复用）
    static func image(from pb: CVPixelBuffer) -> UIImage? {
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = context.createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// 系统媒体面板/灵动岛用的 App 图标封面（Info.plist 中 Xcode 编译后的 AppIcon 名称）。
    static func nowPlayingArtwork() -> MPMediaItemArtwork? {
        var image: UIImage?
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            for name in files.reversed() {
                if let found = UIImage(named: name) {
                    image = found
                    break
                }
            }
        }
        if image == nil { image = UIImage(named: "AppIcon") }
        guard let image else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
