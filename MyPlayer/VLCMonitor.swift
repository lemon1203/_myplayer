import Foundation
import MobileVLCKit

/// 捕获 libvlc 内部日志，供诊断与自动切档使用。
///
/// 性能要求：这个回调跑在 libvlc 的日志线程上，每条消息都会进来。
/// 所以这里**不做字符串裁剪、不做数组前移**，只用固定大小的环形缓冲，
/// 并且用一个计数器统计 "picture is too late"，避免周期性扫全表。
/// （上一版用 `lines.removeFirst()` 每条日志搬整个数组，是直播卡顿的元凶。）
final class VLCMonitor: NSObject, VLCLogging {
    static let shared = VLCMonitor()

    private let capacity = 40
    private var buffer = [String](repeating: "", count: 40)
    private var index = 0
    private var filled = 0
    private var lateHitsAccum = 0

    var level: VLCLogLevel = VLCLogLevel(rawValue: 2)!

    private static var installed = false

    static func installOnce() {
        guard !installed else { return }
        installed = true
        VLCLibrary.shared().loggers = [shared]
    }

    func handleMessage(_ message: String,
                       logLevel level: VLCLogLevel,
                       context: VLCLogContext?) {
        // 只做两件 O(1) 的事：写环形缓冲、命中计数
        buffer[index] = message
        index = (index + 1) % capacity
        if filled < capacity { filled += 1 }

        if message.contains("picture is too late") {
            lateHitsAccum += 1
        }
    }

    /// 取走统计到的 "画面晚于时钟" 次数并清零（由播放器每秒调用一次）
    func takeLateHits() -> Int {
        let v = lateHitsAccum
        lateHitsAccum = 0
        return v
    }

    /// 最近若干条日志（从新到旧）
    func recent(_ count: Int = 12) -> String {
        let n = min(count, filled)
        guard n > 0 else { return "" }
        var out: [String] = []
        var i = (index - 1 + capacity) % capacity
        for _ in 0..<n {
            out.append(buffer[i])
            i = (i - 1 + capacity) % capacity
        }
        return out.joined(separator: "\n")
    }

    /// 把当前日志写进 Documents/vlc_<tag>_<时间>.txt
    @discardableResult
    func dumpToFile(tag: String) -> Bool {
        let body = recent(capacity)
        guard !body.isEmpty else { return false }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let name = "vlc_\(tag)_\(Int(Date().timeIntervalSince1970)).txt"
        do {
            try body.write(to: dir.appendingPathComponent(name),
                           atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }
}
