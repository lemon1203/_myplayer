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
        if Thread.isMainThread {
            NotificationCenter.default.post(name: .playerMessage, object: text)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .playerMessage, object: text)
            }
        }
    }

    func clear() {
        lock.lock()
        index = 0
        filled = 0
        lock.unlock()
    }
}

/// 录屏回放专用日志通道：与直播/全局日志分开，调试面板「复制日志」只取这里，
/// 避免左滑 PiP 等录屏问题被直播日志淹没。
final class RecordAppLog {
    static let shared = RecordAppLog()

    private let capacity = 200
    private var buffer = [String](repeating: "", count: 200)
    private var index = 0
    private var filled = 0
    private let lock = NSLock()

    private lazy var formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    func log(_ text: String) {
        lock.lock()
        buffer[index] = "[\(formatter.string(from: Date()))] \(text)"
        index = (index + 1) % capacity
        if filled < capacity { filled += 1 }
        lock.unlock()
        AppLog.shared.log("[录屏] \(text)")
    }

    func trace(_ count: Int = 200) -> String {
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
}

/// 封面存储：把播放时的画面存成 jpg，按地址哈希命名。
/// 对应原来 VLCKit 缩略器那条路；现在封面完全来自真实播放画面。
enum CoverStore {

    // MARK: 缓存策略（照 PXThumbnailEngine 的成员：memoryCacheTTL / diskCacheTTL /
    //      diskCacheLimit / diskCacheURL）

    static let memoryCacheTTL: TimeInterval = 300          // 内存缓存 5 分钟
    static let diskCacheTTL: TimeInterval = 30 * 24 * 3600 // 磁盘缓存 30 天
    static let diskCacheLimit: Int64 = 200 * 1024 * 1024   // 磁盘上限 200MB

    private static let memCache = NSCache<NSString, UIImage>()
    private static var memStamp: [String: Date] = [:]
    private static let memLock = NSLock()

    /// 内存缓存取图（带 TTL）
    static func memoryImage(for urlString: String) -> UIImage? {
        memLock.lock()
        defer { memLock.unlock() }
        if let d = memStamp[urlString], Date().timeIntervalSince(d) > memoryCacheTTL {
            memCache.removeObject(forKey: urlString as NSString)
            memStamp[urlString] = nil
            return nil
        }
        return memCache.object(forKey: urlString as NSString)
    }

    static func storeMemory(_ img: UIImage, for urlString: String) {
        memLock.lock()
        memCache.setObject(img, forKey: urlString as NSString)
        memStamp[urlString] = Date()
        memLock.unlock()
    }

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
            storeMemory(image, for: urlString)
            trimDiskCacheIfNeeded()
            return true
        } catch {
            return false
        }
    }

    /// 超过 diskCacheTTL 或 diskCacheLimit 就清理（照 PXThumbnailEngine 的策略）
    static func trimDiskCacheIfNeeded() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: coversDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return }

        var total: Int64 = 0
        var entries: [(URL, Date, Int64)] = []
        for u in items {
            let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let size = Int64(v?.fileSize ?? 0)
            let date = v?.contentModificationDate ?? .distantPast
            total += size
            entries.append((u, date, size))
        }

        let now = Date()
        var removed = 0
        // 1) 过期
        for (u, d, s) in entries where now.timeIntervalSince(d) > diskCacheTTL {
            try? fm.removeItem(at: u)
            total -= s
            removed += 1
        }
        // 2) 超容量：从最旧的删
        if total > diskCacheLimit {
            for (u, _, s) in entries.sorted(by: { $0.1 < $1.1 }) {
                guard total > diskCacheLimit else { break }
                if fm.fileExists(atPath: u.path) {
                    try? fm.removeItem(at: u)
                    total -= s
                    removed += 1
                }
            }
        }
        if removed > 0 { AppLog.shared.log("封面缓存已清理 \(removed) 个") }
    }

    static func remove(for urlString: String) {
        try? FileManager.default.removeItem(at: fileURL(for: urlString))
    }

}

extension Notification.Name {
    static let coverUpdated = Notification.Name("MyPlayer.coverUpdated")
    static let playerMessage = Notification.Name("MyPlayer.playerMessage")
}
