import Foundation
import UIKit

/// 应用日志：环形缓冲，供调试面板与「复制日志」使用。
///
/// 这里不做任何第三方库依赖，只记录我们自己的决策与错误，
/// 出问题时靠它定位（编码失败、连接断开、录制异常…）。
final class AppLog {
    static let shared = AppLog()

    private let capacity = 200
    private var buffer = [String](repeating: "", count: 200)
    private var index = 0
    private var filled = 0
    private let lock = NSLock()

    private lazy var formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func log(_ text: String) {
        lock.lock()
        buffer[index] = "[\(formatter.string(from: Date()))] \(text)"
        index = (index + 1) % capacity
        if filled < capacity { filled += 1 }
        lock.unlock()
    }

    func trace(_ count: Int = 60) -> String {
        lock.lock()
        let n = min(count, filled)
        var out: [String] = []
        var i = (index - 1 + capacity) % capacity
        for _ in 0..<n {
            out.append(buffer[i])
            i = (i - 1 + capacity) % capacity
        }
        lock.unlock()
        return out.joined(separator: "\n")
    }

    /// 广播一条给"消息中心"的记录
    func post(_ text: String) {
        NotificationCenter.default.post(name: .playerMessage, object: text)
    }

    func clear() {
        lock.lock()
        index = 0
        filled = 0
        lock.unlock()
    }
}

/// 封面存储：把播放时的画面存成 jpg，按地址哈希命名。
/// 对应原来 VLCKit 缩略器那条路；现在封面完全来自真实播放画面。
enum CoverStore {

    static var coversDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("covers")
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func fileURL(for urlString: String) -> URL {
        coversDir.appendingPathComponent(urlString.stableHash + ".jpg")
    }

    @discardableResult
    static func save(_ image: UIImage, for urlString: String) -> Bool {
        let q = UserDefaults.standard.object(forKey: "coverQuality") == nil
            ? 0.82 : Double(UserDefaults.standard.integer(forKey: "coverQuality")) / 100.0
        guard let data = image.jpegData(compressionQuality: q) else { return false }
        do {
            try data.write(to: fileURL(for: urlString), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func remove(for urlString: String) {
        try? FileManager.default.removeItem(at: fileURL(for: urlString))
    }

    /// 播放稳定后自动抓一张作为封面（2 秒后、有画面时）
    static func captureSoon(from player: LivePlayer, urlString: String, delay: TimeInterval? = nil) {
        let d = UserDefaults.standard
        let auto = d.object(forKey: "coverAutoCapture") == nil ? true : d.bool(forKey: "coverAutoCapture")
        guard auto else { return }
        // 只用链接自带封面时，不抓本地
        let mode = d.object(forKey: "coverSourceMode") == nil ? 0 : d.integer(forKey: "coverSourceMode")
        guard mode != 2 else { return }

        let wait = delay ?? TimeInterval(d.object(forKey: "coverCaptureDelay") == nil
                                          ? 3 : d.integer(forKey: "coverCaptureDelay"))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            guard let img = player.snapshotImage() else { return }
            if save(img, for: urlString) {
                AppLog.shared.log("已抓取封面 \(urlString.stableHash)")

                // 图标刷新用：让列表重新读取封面缓存
                NotificationCenter.default.post(name: .coverUpdated, object: urlString)
            }
        }
    }
}

extension Notification.Name {
    static let coverUpdated = Notification.Name("MyPlayer.coverUpdated")
    static let playerMessage = Notification.Name("MyPlayer.playerMessage")
}
