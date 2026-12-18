import AVFoundation
import AVKit
import CoreMedia
import Foundation

/// 自研 PiP 的系统代理：直接实现 Apple `AVPictureInPictureControllerDelegate` 与
/// `AVPictureInPictureSampleBufferPlaybackDelegate`，把系统事件转给 `KSMEPlayerAdapter`。
/// 依据：Apple AVPictureInPictureController / AVSampleBufferDisplayLayer 文档。
final class KSAdapterPictureInPictureDelegate: NSObject,
    AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate
{
    weak var adapter: KSMEPlayerAdapter?

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    setPlaying playing: Bool) {
        adapter?.pipSetPlaying(playing)
        controller.invalidatePlaybackState()
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController) -> CMTimeRange {
        // 直播：无限时间范围。
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ controller: AVPictureInPictureController) -> Bool {
        adapter?.pipIsPaused ?? false
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        // 直播不可跳过。
        completionHandler()
    }

    // MARK: AVPictureInPictureControllerDelegate

    func pictureInPictureControllerDidStartPictureInPicture(
        _ controller: AVPictureInPictureController) {
        adapter?.pipDidStart()
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController) {
        adapter?.pipDidStop()
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        adapter?.pipFailedToStart(error)
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        adapter?.pipRestoreUserInterface(completionHandler: completionHandler)
    }
}
