import Foundation
import MobileVLCKit

/// 捕获 libvlc 内部日志。
///
/// 3.7.5 的协议要求（以编译器的提示为准）：
///   func handleMessage(_ message: String, logLevel: VLCLogLevel, context: VLCLogContext?)
///   VLCLibrary.shared()（旧名 sharedLibrary() 已被 Swift 3 弃用）
final class VLCMonitor: NSObject, VLCLogging {
    static let shared = VLCMonitor()

    /// 最近的内核日志，新的在后面
    private(set) var lines: [String] = []
    private let maxLines = 80

    /// 2 = info 级别（0 error / 1 warning / 2 info / 3 debug）
    var level: VLCLogLevel = VLCLogLevel(rawValue: 2)!

    private static var installed = false

    /// 只挂一次：每个播放器 init 都挂一遍会反复替换 loggers 数组
    static func installOnce() {
        guard !installed else { return }
        installed = true
        VLCLibrary.shared().loggers = [shared]
    }

    func handleMessage(_ message: String,
                       logLevel level: VLCLogLevel,
                       context: VLCLogContext?) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // 有模块名就带上，方便定位是哪个模块在报
        if let module = context?.module, !module.isEmpty {
            lines.append("[\(module)] \(trimmed)")
        } else {
            lines.append(trimmed)
        }
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
    }

    /// 给调试信息用：只留最近若干行
    func recent(_ count: Int = 12) -> String {
        lines.suffix(count).joined(separator: "\n")
    }

    /// 把当前日志写进 Documents/vlc_<tag>_<时间>.txt，返回是否成功
    @discardableResult
    func dumpToFile(tag: String) -> Bool {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let name = "vlc_\(tag)_\(Int(Date().timeIntervalSince1970)).txt"
        let body = lines.joined(separator: "\n")
        guard !body.isEmpty else { return false }
        do {
            try body.write(to: dir.appendingPathComponent(name),
                           atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    /// 找有没有解码/时钟/网络相关的错误关键字
    func errorHints() -> [String] {
        let keys = ["error", "failed", "unable", "timeout", "no vout", "cannot",
                    "dropped", "late", "desync", "corrupt", "invalid"]
        return lines.suffix(40).filter { line in
            let low = line.lowercased()
            return keys.contains { low.contains($0) }
        }
    }
}
