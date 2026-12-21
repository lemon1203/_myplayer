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

    private func backgroundAutoPiPPreference() -> Bool {
        let d = UserDefaults.standard
        return d.object(forKey: "backgroundAutoPiP") == nil
            ? false : d.bool(forKey: "backgroundAutoPiP")
    }

    /// 第二层：KSMEPlayer 与旧非 KS 各用同一套管理器接口；KSME 的播放代理语义转发给原 KSMEPlayer，
    /// 不重建或改造其音频／解码引擎。
    private func makeLivePictureInPicturePlayback() -> UnifiedPictureInPictureController.SampleBufferPlayback {
        if isKSBackend {
            return UnifiedPictureInPictureController.SampleBufferPlayback(
                setPlaying: { [weak self] playing in
                    self?.ksAdapter.pictureInPictureSetPlaying(playing)
                },
                isPaused: { [weak self] in
                    guard let self else { return false }
                    return !self.ksAdapter.isPlayingForPictureInPicture
                },
                timeRange: { [weak self] in
                    self?.ksAdapter.pictureInPictureTimeRange
                        ?? CMTimeRange(start: .zero, duration: .positiveInfinity)
                },
                shouldProhibitBackgroundAudioPlayback: { [weak self] in
                    self?.ksAdapter.shouldProhibitBackgroundAudioPlaybackForPictureInPicture ?? false
                }
            )
        }
        return UnifiedPictureInPictureController.SampleBufferPlayback(
            setPlaying: { [weak self] playing in
                guard let self else { return }
                if self.paused == playing { self.togglePlay() }
            },
            isPaused: { [weak self] in self?.paused ?? false }
        )
    }

    /// KSMEPlayer.videoOutput 初始就绪或内部显示层被替换时由适配器通知。
    /// 与旧行为一致：关闭后台自动且从未手动建管理器时，不预创建系统 PiP 控制器。
    func pictureInPictureDisplayLayerDidChange() {
        guard isKSBackend else { return }
        guard pipManager != nil || backgroundAutoPiPPreference() else { return }
        _ = preparePictureInPicture()
    }

    /// 对应旧 KSMEPlayer.play()：进入播放态时把当前 App 开关重新写到系统 controller。
    func synchronizePictureInPictureAutomaticStart() {
        guard isKSBackend else { return }
        let auto = backgroundAutoPiPPreference()
        if pipManager == nil, auto { _ = preparePictureInPicture() }
        guard let manager = pipManager else { return }
        _ = manager.setCanStartAutomatically(auto)
    }

    /// 对应旧适配器 appWillResignActive：退后台前再次同步开关并记录系统可见状态。
    /// 真机 14:49 日志已证 controller 初始 automatic=true，但按 Home 无系统回调；
    /// 旧原生在 readyToPlay/play 与 willResignActive 都会重新写旗标，这里恢复相同时机。
    func pictureInPictureWillResignActive() {
        guard isKSBackend else { return }
        let auto = backgroundAutoPiPPreference()
        if pipManager == nil, auto { _ = preparePictureInPicture() }
        guard let manager = pipManager else {
            if auto { AppLog.shared.log("[统一PiP][直播KSME] 后台检查失败：automatic=true 但控制器未创建") }
            return
        }
        let effective = manager.setCanStartAutomatically(auto)
        AppLog.shared.log("[统一PiP][直播KSME] 后台检查 backgroundAutoPiP=\(auto) effective=\(effective.map { $0 ? "true" : "false" } ?? "nil") possible=\(manager.isPossible) active=\(manager.isActive)")
    }

    /// 直播两种后端的统一管理器入口：回调适配 LivePlayer 既有行为，系统生命周期归管理器。
    private func ensureLivePictureInPictureManager() -> UnifiedPictureInPictureController {
        if let existing = pipManager { return existing }

        let ksBackend = isKSBackend
        let samplePlayback = ksBackend ? nil : makeLivePictureInPicturePlayback()
        let externalPlaybackDelegate = ksBackend ? ksAdapter.currentPictureInPicturePlaybackDelegate() : nil
        let manager = UnifiedPictureInPictureController(
            page: ksBackend ? .liveKSME : .liveNonKS,
            log: { AppLog.shared.log($0) },
            sampleBufferPlayback: samplePlayback,
            externalPlaybackDelegate: externalPlaybackDelegate,
            // KSME 原 KSPicture 在 failed 后仍在 5s 内继续重试；录屏与旧非 KS 保持第一层行为不变。
            retriesAfterFailure: ksBackend,
            // KSME 原 KSPlayerLayer 会取消“后台自动关闭且非用户入口”的系统自动 PiP；仅 KS 保留该保护。
            cancelsUnexpectedAutomaticStart: ksBackend
        )
        manager.onDidStart = { [weak self] mode in
            guard let self else { return }
            self.handlePictureInPictureStartedForBackgroundPolicy()
            if ksBackend {
                // 第二层：KSME 改由 App 页面会话处理退页／恢复；旧非 KS 保持第一层回调面不变。
                self.onPictureInPictureStarted?(mode)
            }
        }
        manager.onFailed = { [weak self] message, _ in
            let visible = "画中画启动失败：\(message)。请确认系统画中画权限开启后重试"
            AppLog.shared.log(visible)
            let target = self
            DispatchQueue.main.async {
                target?.finishPictureInPictureIfNeeded()
                if ksBackend {
                    target?.onPictureInPictureFailed?(message)
                    return
                }
                StreamStore.shared.presentFeedback(visible)
                HUD.shared.show(visible, seconds: 3)
            }
        }
        manager.onStartTimedOut = { [weak self] mode in
            let visible = "画中画启动超时：请确认系统设置已开启画中画后重试"
            AppLog.shared.log(visible)
            let target = self
            DispatchQueue.main.async {
                target?.finishPictureInPictureIfNeeded()
                if ksBackend {
                    if mode != .backgroundAutomatic {
                        target?.onPictureInPictureFailed?(visible)
                    }
                    return
                }
                StreamStore.shared.presentFeedback(visible)
                HUD.shared.show(visible, seconds: 3)
            }
        }
        manager.onDidStop = { [weak self] in
            guard let self else { return }
            if ksBackend {
                // 正常 UIKit 页由页面外会话持有；旧 SwiftUI（pipPopsPlayerPage=false）仅由管理器持有 player。
                // 旧 KSPicture 的 onStopped 只清额外强引用、不 stop 仍在屏上的播放器；这里同样只释放持有关系。
                if self.pipManager?.retainsPageExit(owner: self) == true {
                    self.pipManager?.releasePageExitResources()
                }
                self.onPictureInPictureStopped?()
            } else {
                // 旧非 KS 保持第一层：管理器持有退出型 player，didStop 后释放并停流。
                self.finishPictureInPictureIfNeeded()
            }
        }
        if ksBackend {
            manager.onRestoreNeedsCompletion = { [weak self, weak manager] mode in
                guard let manager else { return }
                guard let self else {
                    manager.completeRestore(false)
                    return
                }
                if mode == .backgroundAutomatic {
                    // 与旧 KSPicture 自动恢复路径一致：页面原位，直接恢复 KSME 播放并完成。
                    self.resumePlaybackAfterPictureInPicture()
                    manager.completeRestore(true)
                } else if let restore = self.onPictureInPictureRestore {
                    restore(mode)
                } else {
                    manager.completeRestore(true)
                }
            }
        }
        pipManager = manager
        return manager
    }

    /// 建立画中画控制器（复用显示层，和 iPlayer 的
    /// initWithSampleBufferDisplayLayer:playbackDelegate: 是同一套）
    @discardableResult
    func preparePictureInPicture() -> Bool {
        guard pipSupported else {
            AppLog.shared.log("画中画不可用：系统不支持")
            return false
        }
        // 第二层核实：KSME 的 AVSampleBufferDisplayLayer 在 MetalPlayView 内部（videoOutput.displayLayer）；
        // 外层宿主 displayView.layer 只承载其子视图，不是喂帧目标。旧非 KS 才直接用宿主的层。
        let targetLayer: AVSampleBufferDisplayLayer?
        if isKSBackend {
            targetLayer = ksAdapter.currentPictureInPictureDisplayLayer()
        } else {
            targetLayer = displayView.layer as? AVSampleBufferDisplayLayer
        }
        guard let layer = targetLayer else {
            AppLog.shared.log(isKSBackend
                ? "画中画不可用：KSME 显示层尚未就绪"
                : "画中画不可用：显示层不是 AVSampleBufferDisplayLayer")
            return false
        }

        // 管理器复用期间若实际显示层被替换，prepare 会核验同一性并只重绑当前 layer。
        let manager = ensureLivePictureInPictureManager()
        let ok = manager.prepare(
            source: .sampleBufferDisplayLayer(layer),
            // 旧非 KS 一直为 true。KSME 原生内部 controller 从未设置此属性；第二层先与原生对齐，
            // 验证自动 PiP 后再决定是否恢复线性旗标（不再把未经验证的产品选择当系统前提）。
            requiresLinearPlayback: !isKSBackend,
            canStartAutomatically: backgroundAutoPiPPreference()
        )
        if isKSBackend, ok { ksAdapter.bindExternalPictureInPictureController(manager.controller) }
        if !ok, !manager.hasController { pipManager = nil }
        return ok
    }

    private func startLivePictureInPicture(mode: UnifiedPictureInPictureController.StartMode) {
        if pipManager == nil { _ = preparePictureInPicture() }
        guard let manager = pipManager, !manager.isActive else { return }
        _ = manager.start(mode: mode)
    }

    func startPictureInPicture() {
        startLivePictureInPicture(mode: .manual)
    }

    /// 退页型／手动画中画统一入口（模式区分手动与退出自动；后台自动由系统直接回调管理器）。
    func startPictureInPictureOnExit(
        mode: UnifiedPictureInPictureController.StartMode = .exitAutomatic
    ) {
        guard pipSupported else { return }
        if pipManager == nil { _ = preparePictureInPicture() }
        guard let manager = pipManager else { return }
        // KSME 正常 UIKit 模态页（pipPopsPlayerPage=true）由 App 的页面外会话持有原页面控制器，
        // 页面再持有 player；不再使用 KSPlayer 的静态／实例页面保活。旧非 KS 与旧 SwiftUI 入口仍由管理器持有。
        if !isKSBackend || !pipPopsPlayerPage {
            manager.retainPageExit(owner: self)
        }
        guard !manager.isActive else { return }
        _ = manager.start(mode: mode)
    }

    /// PiP 真正结束后释放强引用并停止播放器；普通页内 PiP 不走这里。
    func finishPictureInPictureIfNeeded() {
        guard let manager = pipManager, manager.retainsPageExit(owner: self) else { return }
        manager.releasePageExitResources()
        stop()
    }

    func stopPictureInPicture() {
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
