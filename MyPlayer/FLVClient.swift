import Foundation

/// HTTP-FLV 拉流客户端：HTTP GET 流式读取 FLV，解析 tag 后喂给 LivePlayer 现有解码链。
/// 对标 FFmpeg libavformat/flvdec.c：9字节FLV头 + 4字节PrevTagSize0 + 循环(11字节tag头 + payload + 4字节PrevTagSize)。
/// FLV tag payload 的格式与 RTMP 音视频 message 完全一致，所以直接复用 RTMPClient.Event 和 ingestVideo/ingestAudio。
final class FLVClient: NSObject, URLSessionDataDelegate {
    var onEvent: ((RTMPClient.Event) -> Void)?

    private let url: URL
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private let queue = DispatchQueue(label: "flv.parse")
    private var buffer = Data()
    private var stopped = false
    private var headerParsed = false

    init(url: URL) {
        self.url = url
        super.init()
    }

    func start() {
        stopped = false
        buffer.removeAll()
        headerParsed = false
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
        AppLog.shared.log("HTTP-FLV 开始拉流：\(url.absoluteString)")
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
            AppLog.shared.log("HTTP-FLV 响应 HTTP \(http.statusCode)")
            if http.statusCode != 200 {
                completionHandler(.cancel)
                onEvent?(.failed("HTTP-FLV 拉流失败：HTTP \(http.statusCode)"))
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
            AppLog.shared.log("HTTP-FLV 结束：\(e.localizedDescription)")
            onEvent?(.failed("HTTP-FLV 断开：\(e.localizedDescription)"))
        } else {
            AppLog.shared.log("HTTP-FLV 结束：连接关闭")
            onEvent?(.closed)
        }
    }

    // MARK: FLV 解析

    private func parse() {
        // 1) FLV header: 'FLV' + version + flags + 4字节 DataOffset
        if !headerParsed {
            guard buffer.count >= 9 else { return }
            guard buffer[0] == 0x46, buffer[1] == 0x4C, buffer[2] == 0x56 else {
                onEvent?(.failed("不是 FLV 流"))
                stop()
                return
            }
            let dataOffset = Int(be32(buffer, 5))
            let skip = max(9, dataOffset) + 4   // 还要跳过 4 字节 PreviousTagSize0
            guard buffer.count >= skip else { return }
            buffer.removeFirst(skip)
            headerParsed = true
            onEvent?(.connected)
            AppLog.shared.log("HTTP-FLV 头已解析，开始读 tag")
        }

        // 2) tag 循环：11字节头 + payload + 4字节 PreviousTagSize
        while true {
            guard buffer.count >= 11 else { return }
            let type = buffer[0] & 0x1F
            let dataSize = Int(be24(buffer, 1))
            let ts = UInt32(be24(buffer, 4)) | (UInt32(buffer[7]) << 24)
            let total = 11 + dataSize + 4
            guard buffer.count >= total else { return }

            let payload = buffer.subdata(in: 11..<(11 + dataSize))
            buffer.removeFirst(total)

            switch type {
            case 18:  // script data (onMetaData) —— 现有解码不依赖 metadata，忽略
                break
            case 9:   // video：payload 就是 FLV video tag body，直接复用
                onEvent?(.video(bytes: payload, timestamp: ts))
            case 8:   // audio：payload 就是 FLV audio tag body，直接复用
                onEvent?(.audio(bytes: payload, timestamp: ts))
            default:
                break
            }
        }
    }

    private func be32(_ d: Data, _ i: Int) -> UInt32 {
        guard i + 3 < d.count else { return 0 }
        return (UInt32(d[i]) << 24) | (UInt32(d[i + 1]) << 16) | (UInt32(d[i + 2]) << 8) | UInt32(d[i + 3])
    }

    private func be24(_ d: Data, _ i: Int) -> UInt32 {
        guard i + 2 < d.count else { return 0 }
        return (UInt32(d[i]) << 16) | (UInt32(d[i + 1]) << 8) | UInt32(d[i + 2])
    }
}
