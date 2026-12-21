import AVFoundation
import AVKit
import Foundation
import MediaPlayer
import UIKit

/// KSME 直播的截图 / 录制 / 画中画 / Now Playing。
extension LivePlayer {

    // MARK: 截图

    func snapshotImage() -> UIImage? {
        lastSnapshot
    }

    @discardableResult
    func captureSnapshot(isHiddenSource: Bool = false) -> Bool {
        guard let img = snapshotImage() else { return false }
        return CaptureStore.shared.addShot(img, tag: itemTag, room: itemRoom,
                                           isHiddenSource: isHiddenSource) != nil
    }

    // MARK: 录制

    var isRecordingNow: Bool { ksIsRecordingNow }
    var isRecordingFinishing: Bool { ksIsRecordingFinishing }

    @discardableResult
    func startRecording(to path: URL, bitrate _: Int? = nil) -> Bool {
        guard !ksIsRecordingNow else { return false }
        let ok = ksStartRecording(to: path)
        if ok, BackgroundPlaybackPolicy.continueRecordingEnabled() {
            Notifier.requestIfNeeded()
        }
        return ok
    }

    @discardableResult
    func startRecordingDefault(isHiddenSource: Bool = false) -> URL? {
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let rnd = Int.random(in: 1000...9999)
        let path = CaptureStore.shared.recordsDir
            .appendingPathComponent("rec_\(itemTag)_\(itemRoom)_\(ms)_\(rnd).mp4")
        guard startRecording(to: path) else { return nil }
        CaptureStore.shared.registerRecording(path, isHiddenSource: isHiddenSource)
        return path
    }

    /// 画面填充方式：适应 / 填充 / 拉伸。
    func setFillMode(_ index: Int) {
        let gravity: AVLayerVideoGravity
        switch index {
        case 1: gravity = .resizeAspectFill
        case 2: gravity = .resize
        default: gravity = .resizeAspect
        }
        currentGravity = gravity
        ksApplyFillMode(gravity)
    }

    /// 矩阵里非首格要静音。
    func setVolume(_ value: Float) {
        ksSetVolume(value)
    }

    func stopRecording() {
        ksStopRecording()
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

    func pictureInPictureDisplayLayerDidChange() {
        guard pipManager != nil || backgroundAutoPiPPreference() else { return }
        _ = preparePictureInPicture()
    }

    /// 对应 KSMEPlayer 原生 play() 的自动 PiP 同步时机。
    func synchronizePictureInPictureAutomaticStart() {
        let auto = backgroundAutoPiPPreference()
        if pipManager == nil, auto { _ = preparePictureInPicture() }
        guard let manager = pipManager else { return }
        _ = manager.setCanStartAutomatically(auto)
    }

    /// 退后台前再次同步旗标并记录系统可见状态。
    func pictureInPictureWillResignActive() {
        let auto = backgroundAutoPiPPreference()
        if pipManager == nil, auto { _ = preparePictureInPicture() }
        guard let manager = pipManager else {
            if auto { AppLog.shared.log("[统一PiP][直播KSME] 后台检查失败：automatic=true 但控制器未创建") }
            return
        }
        let effective = manager.setCanStartAutomatically(auto)
        AppLog.shared.log("[统一PiP][直播KSME] 后台检查 backgroundAutoPiP=\(auto) effective=\(effective.map { $0 ? "true" : "false" } ?? "nil") possible=\(manager.isPossible) active=\(manager.isActive)")
    }

    private func ensureLivePictureInPictureManager() -> UnifiedPictureInPictureController {
        if let existing = pipManager { return existing }
        let manager = UnifiedPictureInPictureController(
            page: .liveKSME,
            log: { AppLog.shared.log($0) },
            externalPlaybackDelegate: ksAdapter.currentPictureInPicturePlaybackDelegate(),
            retriesAfterFailure: true,
            cancelsUnexpectedAutomaticStart: true
        )
        manager.onDidStart = { [weak self] mode in
            guard let self else { return }
            self.handlePictureInPictureStartedForBackgroundPolicy()
            self.onPictureInPictureStarted?(mode)
        }
        manager.onFailed = { [weak self] message, _ in
            let visible = "画中画启动失败：\(message)。请确认系统画中画权限开启后重试"
            AppLog.shared.log(visible)
            let target = self
            DispatchQueue.main.async {
                target?.onPictureInPictureFailed?(message)
            }
        }
        manager.onStartTimedOut = { [weak self] mode in
            let visible = "画中画启动超时：请确认系统设置已开启画中画后重试"
            AppLog.shared.log(visible)
            let target = self
            DispatchQueue.main.async {
                if mode != .backgroundAutomatic {
                    target?.onPictureInPictureFailed?(visible)
                }
            }
        }
        manager.onDidStop = { [weak self] in
            self?.onPictureInPictureStopped?()
        }
        manager.onRestoreNeedsCompletion = { [weak self, weak manager] mode in
            guard let manager else { return }
            guard let self else {
                manager.completeRestore(false)
                return
            }
            if mode == .backgroundAutomatic {
                self.resumePlaybackAfterPictureInPicture()
                manager.completeRestore(true)
            } else if let restore = self.onPictureInPictureRestore {
                restore(mode)
            } else {
                manager.completeRestore(true)
            }
        }
        pipManager = manager
        return manager
    }

    @discardableResult
    func preparePictureInPicture() -> Bool {
        guard pipSupported else {
            AppLog.shared.log("画中画不可用：系统不支持")
            return false
        }
        guard let layer = ksAdapter.currentPictureInPictureDisplayLayer() else {
            AppLog.shared.log("画中画不可用：KSME 显示层尚未就绪")
            return false
        }
        let manager = ensureLivePictureInPictureManager()
        let ok = manager.prepare(
            source: .sampleBufferDisplayLayer(layer),
            requiresLinearPlayback: false,
            canStartAutomatically: backgroundAutoPiPPreference()
        )
        if ok { ksAdapter.bindExternalPictureInPictureController(manager.controller) }
        if !ok, !manager.hasController { pipManager = nil }
        return ok
    }

    /// 退页型／手动画中画统一入口（模式区分手动与退出自动；后台自动由系统直接回调管理器）。
    func startPictureInPictureOnExit(
        mode: UnifiedPictureInPictureController.StartMode = .exitAutomatic
    ) {
        guard pipSupported else { return }
        if pipManager == nil { _ = preparePictureInPicture() }
        guard let manager = pipManager, !manager.isActive else { return }
        _ = manager.start(mode: mode)
    }

    // MARK: Now Playing

    func enableNowPlaying(title: String) {
        nowPlayingTitle = title
        refreshNowPlayingInfo()
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.removeTarget(nil)
        c.pauseCommand.removeTarget(nil)
        c.togglePlayPauseCommand.removeTarget(nil)
        _ = c.playCommand.addTarget { [weak self] _ in
            guard let self = self, self.paused else { return .success }
            self.togglePlay()
            self.refreshNowPlayingInfo()
            return .success
        }
        _ = c.pauseCommand.addTarget { [weak self] _ in
            guard let self = self, !self.paused else { return .success }
            self.togglePlay()
            self.refreshNowPlayingInfo()
            return .success
        }
        _ = c.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .success }
            self.togglePlay()
            self.refreshNowPlayingInfo()
            return .success
        }
    }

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
    /// 系统媒体面板／灵动岛用的 App 图标封面。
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
