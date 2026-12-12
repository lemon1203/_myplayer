import UIKit
import MobileVLCKit

/// 封面缩略图，使用 VLCKit 官方的 VLCMediaThumbnailer
/// （Headers/Public/VLCMediaThumbnailer.h，示例 Examples/iOS/VLCThumbnailer）。
///
/// 它自己会打开并解析媒体取一帧，不需要播放器、不需要 drawable。
final class ThumbnailProvider: NSObject, VLCMediaThumbnailerDelegate {
    static let shared = ThumbnailProvider()

    /// 每抓到一张就回调一次，界面据此刷新
    var onFinished: (() -> Void)?

    /// 播放期间置为 true：抓封面会用同一条地址再开一路连接，
    /// 很多直播服务一个 token 只允许一条连接，会把正在播的那条踢掉。
    var suspended = false

    private var queue: [String] = []
    private var current: VLCMediaThumbnailer?
    private var currentURL = ""
    private let maxQueue = 6

    // MARK: - 路径

    func coverURL(for url: String) -> URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("covers")
            .appendingPathComponent(url.stableHash + ".jpg")
    }

    // MARK: - 排队

    func enqueue(_ url: String, force: Bool = false) {
        guard !suspended else { return }
        guard !url.isEmpty else { return }
        if !force, FileManager.default.fileExists(atPath: coverURL(for: url).path) { return }
        if currentURL == url { return }
        if queue.contains(url) { return }
        guard queue.count < maxQueue else { return }

        queue.append(url)
        pump()
    }

    private func pump() {
        guard current == nil, let next = queue.first else { return }
        queue.removeFirst()
        start(next)
    }

    private func start(_ url: String) {
        guard !suspended else { next(); return }
        guard let u = URL(string: url) else { next(); return }
        currentURL = url

        let media = VLCMedia(url: u)
        // 3.7.5 只有一个带 library 参数的构造器
        let thumbnailer = VLCMediaThumbnailer(media: media,
                                              delegate: self,
                                              andVLCLibrary: nil)
        // 不要设 thumbnailWidth/Height：3.7.5 的实现会按视频轨道比例在里面缩放，
        // 但如果轨道信息还没解析出来，它就会退回这个盒子尺寸硬拉伸。
        // 留空则用默认盒子，同样按比例缩放；关键是界面按 16:9 裁切显示。

        current = thumbnailer
        thumbnailer.fetchThumbnail()

        // 兜底：12 秒还没回调就放弃这一条
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.current != nil, self.currentURL == url else { return }
            self.next()
        }
    }

    // MARK: - 完成

    private func next() {
        // 3.7.5 的 VLCMediaThumbnailer 没有 cancel()，直接放掉引用即可
        current = nil
        currentURL = ""
        onFinished?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.pump()
        }
    }

    // MARK: - VLCMediaThumbnailerDelegate
    // 方法名必须和协议要求一致，不能用 @objc 改名，否则会报
    // "conflicts with optional requirement method"

    func mediaThumbnailer(_ mediaThumbnailer: VLCMediaThumbnailer,
                          didFinishThumbnail thumbnail: CGImage) {
        let target = coverURL(for: currentURL)
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let image = UIImage(cgImage: thumbnail)
        if let data = image.jpegData(compressionQuality: 0.85) {
            try? data.write(to: target)
        }
        next()
    }

    func mediaThumbnailerDidTimeOut(_ mediaThumbnailer: VLCMediaThumbnailer) {
        next()
    }
}
