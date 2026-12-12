import SwiftUI
import MobileVLCKit

/// 添加播放流后，后台静默拉流抓一帧当封面。
///
/// 做法：建一个临时 VLCMediaPlayer，drawable 指向一个放在屏幕外的
/// 小 UIView（必须真的在 window 层级里，否则不渲染、抓不到帧），
/// 静音拉流 3 秒后截图，然后销毁。同一时间只跑一条，其余排队。
final class CoverProbe: NSObject, VLCMediaPlayerDelegate {
    static let shared = CoverProbe()

    /// 每抓完一张封面回调一次，界面据此刷新
    var onCaptured: (() -> Void)?

    private var queue: [String] = []
    private var running = false
    /// 队列上限：定时刷新一次会灌进来十几条，不设上限会越积越多
    private let maxQueue = 4

    private var player: VLCMediaPlayer?
    private var host: UIView?
    private var currentURL: String = ""
    private var onFinish: (() -> Void)?

    /// 已有封面就跳过
    func coverPath(for url: String) -> String {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("covers")
                  .appendingPathComponent(url.stableHash + ".jpg").path
    }

    func enqueue(_ url: String, force: Bool = false) {
        guard !url.isEmpty else { return }
        if !force, FileManager.default.fileExists(atPath: coverPath(for: url)) { return }
        if queue.contains(url) || currentURL == url { return }
        guard queue.count < maxQueue else { return }
        queue.append(url)
        pump()
    }

    private func pump() {
        guard !running, let next = queue.first else { return }
        queue.removeFirst()
        running = true
        start(next)
    }

    private func start(_ url: String) {
        guard let u = URL(string: url),
              let window = keyWindow() else {
            finish()
            return
        }
        currentURL = url

        // 必须放在屏幕内且 alpha=1：屏幕外或近乎透明的 view 会被跳过渲染，
        // VLCKit 拿不到视频输出，saveVideoSnapshot 会抛 "No video output"。
        // 插到 window 最底层，被上面的内容完全盖住，用户看不见但仍在渲染。
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 160, height: 90))
        host.alpha = 1.0
        host.isUserInteractionEnabled = false
        host.backgroundColor = .black
        window.insertSubview(host, at: 0)
        self.host = host

        let p = VLCMediaPlayer()
        p.delegate = self
        p.drawable = host
        player = p

        let media = VLCMedia(url: u)
        media.addOption(":network-caching=800")
        media.addOption(":live-caching=800")
        media.addOption(":avcodec-hw=none")
        media.addOption(":no-audio")
        media.addOption(":clock-jitter=0")
        media.addOption(":clock-synchro=0")
        p.media = media
        p.play()

        // 3 秒后抓帧（等首帧出来）
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.capture()
        }
        // 兜底：8 秒还没抓到就放弃
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self, self.running, self.currentURL == url else { return }
            self.finish()
        }
    }

    private func capture() {
        guard let p = player, running else { return }
        // 没有视频输出就跳过：saveVideoSnapshot 在 vout 未就绪时会抛 ObjC 异常，
        // Swift 接不住，会直接闪退。
        let vs = p.videoSize
        guard vs.width > 0, vs.height > 0 else {
            finish()
            return
        }
        let path = coverPath(for: currentURL)
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        _ = VLCSaveSnapshotSafe(p, path, 640, 360)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.finish()
        }
    }

    private func finish() {
        // 抓帧成功和 8 秒兜底可能都会调进来，不加这层会重复启动下一条
        guard running else { return }
        running = false
        player?.stop()
        player?.delegate = nil
        player = nil
        host?.removeFromSuperview()
        host = nil
        currentURL = ""
        running = false
        onFinish?()
        onFinish = nil
        onCaptured?()
        // 继续下一条
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.pump()
        }
    }

    private func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    // MARK: delegate

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        // 一进入 playing 就提前抓，不必等满 3 秒
        guard let p = player, p.state == .playing, running else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.player?.videoSize.width ?? 0 > 0 else { return }
            self.capture()
        }
    }
}
