import Foundation

/// HTTP-FLV 客户端：用 URLSession 直接拉 .flv 流，解析 11 字节标签头。
///
/// 为什么用它替代自写 RTMP：
///   - 这家的流在 http://host/live/<id>.flv?token=… 可直接拉到 FLV
///   - FLV 没有握手、chunk 分块、窗口确认，标签头格式固定，
///     解析只有几十行，出错面比手写 RTMP 小一个数量级
///   - 产出的音视频载荷格式与 RTMP 的 AVC/AAC 载荷完全一致，
///     解码/录像/画中画的上层代码一行都不用改
final class FLVClient: NSObject, URLSessionDataDelegate {

    var onEvent: ((RTMPClient.Event) -> Void)?

    private let url: URL
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private let queue = DispatchQueue(label: "flv.parse")
    private var buffer = Data()
    private var started = false
    private var stopped = false
    private var loggedHeader = false
    private var tagCount = 0

    init(url: URL) {
        self.url = url
        super.init()
    }

    func start() {
        stopped = false
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X)",
            "Accept": "*/*"
        ]
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = s
        let t = s.dataTask(with: url)
        task = t
        t.resume()
        AppLog.shared.log("FLV 开始拉流：\(url.absoluteString)")
    }

    func stop() {
        stopped = true
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            AppLog.shared.log("FLV 响应 HTTP \(http.statusCode)")
            if http.statusCode != 200 {
                completionHandler(.cancel)
                onEvent?(.failed("FLV 拉流失败：HTTP \(http.statusCode)"))
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        queue.async { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.buffer.append(data)
            self.parse()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if stopped { return }
        if let e = error {
            AppLog.shared.log("FLV 结束：\(e.localizedDescription)")
            onEvent?(.failed("FLV 断开：\(e.localizedDescription)"))
        } else {
            AppLog.shared.log("FLV 结束：连接关闭")
            onEvent?(.closed)
        }
    }

    // MARK: 解析

    private func parse() {
        // FLV 头：'FLV' + version + flags + 4 字节头长
        if !started {
            guard buffer.count >= 9 else { return }
            let magic = buffer.prefix(3)
            guard magic.elementsEqual([0x46, 0x4C, 0x56]) else {
                onEvent?(.failed("不是 FLV 流"))
                stop()
                return
            }
            let headerSize = Int(be32(buffer, 5))
            let skip = max(9, headerSize)
            guard buffer.count > skip else { return }
            buffer.removeFirst(skip)
            started = true
            onEvent?(.connected)
            if !loggedHeader {
                loggedHeader = true
                AppLog.shared.log("FLV 头已解析，开始读标签")
            }
        }

        // 标签循环：PrevTagSize(4) + TagHeader(11) + Data
        while true {
            guard buffer.count >= 4 else { return }
            let prevSize = Int(be32(buffer, 0))
            guard buffer.count >= 4 + 11 else { return }
            let type = buffer[4]
            let dataSize = Int(be24(buffer, 5))
            let total = 4 + 11 + dataSize + 4      // 末尾还有 4 字节 PrevTagSize
            guard buffer.count >= total else { return }

            let payloadStart = 4 + 11
            let payload = buffer.subdata(in: payloadStart..<(payloadStart + dataSize))
            let ts = Int(be24(buffer, 8)) | (Int(buffer[11]) << 24)

            buffer.removeFirst(total)
            _ = prevSize
            _ = ts

            switch type {
            case 9:   // 视频：载荷与 RTMP 的 AVC 载荷一致，直接交给上层
                emitVideo(payload)
            case 8:   // 音频：AAC 载荷同样一致
                emitAudio(payload)
            case 18:  // onMetaData
                if let meta = AMF0.decodeMetadata(payload) {
                    onEvent?(.metadata(meta))
                } else {
                    onEvent?(.metadata([:]))
                }
            default:
                break
            }
        }
    }

    private func emitVideo(_ payload: Data) {
        tagCount += 1
        if tagCount <= 3 {
            let head = payload.prefix(5).map { String(format: "%02x", $0) }.joined(separator: " ")
            AppLog.shared.log("FLV 视频标签 #\(tagCount) \(payload.count) 字节 头=\(head)")
        }
        onEvent?(.video(bytes: payload, timestamp: 0))
    }

    private func emitAudio(_ payload: Data) {
        onEvent?(.audio(bytes: payload, timestamp: 0))
    }

    // MARK: 小工具

    private func be32(_ d: Data, _ i: Int) -> UInt32 {
        guard i + 3 < d.count else { return 0 }
        return (UInt32(d[i]) << 24) | (UInt32(d[i + 1]) << 16) | (UInt32(d[i + 2]) << 8) | UInt32(d[i + 3])
    }

    private func be24(_ d: Data, _ i: Int) -> UInt32 {
        guard i + 2 < d.count else { return 0 }
        return (UInt32(d[i]) << 16) | (UInt32(d[i + 1]) << 8) | UInt32(d[i + 2])
    }
}
