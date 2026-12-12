import Foundation
import MobileVLCKit

/// 统一日志出口：libvlc 内核日志 + 我们自己的决策日志。
///
/// 性能约束：libvlc 的 handleMessage 跑在内核日志线程上，每秒几十条，
/// 所以这里**不做字符串裁剪、不搬数组**，只用固定环形缓冲 + O(1) 计数。
final class VLCMonitor: NSObject, VLCLogging {
    static let shared = VLCMonitor()

    private let capacity = 60
    private var kernelBuf = [String](repeating: "", count: 60)
    private var kernelIndex = 0
    private var kernelFilled = 0
    private var lateHitsAccum = 0

    /// 应用层决策日志（低频，用普通数组即可）
    private var appBuf: [String] = []
    private let appCapacity = 80

    /// 0 error / 1 warning / 2 info / 3 debug
    var level: VLCLogLevel = VLCLogLevel(rawValue: 2)! {
        didSet {
            // 重新挂一次，确保 VLCKit 读到新的 level
            VLCLibrary.shared().loggers = [VLCMonitor.shared]
        }
    }

    private static var installed = false

    static func installOnce() {
        guard !installed else { return }
        installed = true
        VLCLibrary.shared().loggers = [shared]
    }

    // MARK: 内核日志

    func handleMessage(_ message: String,
                       logLevel level: VLCLogLevel,
                       context: VLCLogContext?) {
        kernelBuf[kernelIndex] = message
        kernelIndex = (kernelIndex + 1) % capacity
        if kernelFilled < capacity { kernelFilled += 1 }

        if message.contains("picture is too late") { lateHitsAccum += 1 }
    }

    func takeLateHits() -> Int {
        let v = lateHitsAccum
        lateHitsAccum = 0
        return v
    }

    func recentKernel(_ count: Int = 20) -> String {
        let n = min(count, kernelFilled)
        guard n > 0 else { return "" }
        var out: [String] = []
        var i = (kernelIndex - 1 + capacity) % capacity
        for _ in 0..<n {
            out.append(kernelBuf[i])
            i = (i - 1 + capacity) % capacity
        }
        return out.joined(separator: "\n")
    }

    // MARK: 应用日志

    /// 记录一条应用层决策（开播、切档、重连、状态变化…）
    func log(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        appBuf.append("[\(f.string(from: Date()))] \(text)")
        if appBuf.count > appCapacity {
            appBuf.removeFirst(appBuf.count - appCapacity)
        }
    }

    func appTrace(_ count: Int = 40) -> String {
        appBuf.suffix(count).joined(separator: "\n")
    }

    /// 复制到剪贴板用的合并文本
    func combinedDump() -> String {
        """
        ===== 应用日志 =====
        \(appTrace(60))

        ===== 内核日志（最近 40 条）=====
        \(recentKernel(40))
        """
    }

    @discardableResult
    func dumpToFile(tag: String) -> Bool {
        let body = combinedDump()
        guard !body.isEmpty else { return false }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let name = "log_\(tag)_\(Int(Date().timeIntervalSince1970)).txt"
        do {
            try body.write(to: dir.appendingPathComponent(name),
                           atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    /// URL 脱敏：只留 host + path，丢掉 token 之类
    func masked(_ url: String) -> String {
        guard let u = URL(string: url) else { return "<invalid>" }
        return (u.host ?? "") + u.path
    }
}
