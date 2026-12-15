import Foundation
import Network

/// 在线状态探测（对应 iPlayer 的 PXRoomStatusEngine 三插件：
/// com.playerx.status.plugin.http / plugin.ffmpeg / plugin.unsupported）。
///
/// 实现方式：
///   http/https → 先用 URLSession 发一次轻量请求（Range 取 1 字节），失败再退回 TCP
///   rtmp/rtsp  → TCP 连接（等价于 ffmpeg 那一路的"能不能连上"）
///   其它协议    → unsupported，直接判定未知
enum StreamProbe {

    enum Kind {
        case http, tcp, unsupported
    }

    enum Result {
        case online
        case offline
        case unsupported
    }

    static func kind(of urlString: String) -> Kind {
        guard let scheme = URL(string: urlString)?.scheme?.lowercased() else { return .unsupported }
        switch scheme {
        case "http", "https": return .http
        case "rtmp", "rtmps", "rtsp", "rtp": return .tcp
        default: return .unsupported
        }
    }

    /// 起播前探测：只回答"能不能连"，不阻塞界面
    static func probe(_ urlString: String, timeout: TimeInterval = 2.5,
                      completion: @escaping (Bool) -> Void) {
        let deliver: (Bool) -> Void = { ok in
            onMain { completion(ok) }
        }
        switch kind(of: urlString) {
        case .http:
            httpProbe(urlString, timeout: timeout) { ok in
                if ok { deliver(true) }
                else { tcpProbe(urlString, timeout: timeout, completion: deliver) }
            }
        case .tcp:
            tcpProbe(urlString, timeout: timeout, completion: deliver)
        case .unsupported:
            deliver(false)
        }
    }

    /// 在线状态检测（列表页用）：三态
    static func onlineStatus(_ urlString: String, timeout: TimeInterval = 3,
                             completion: @escaping (Result) -> Void) {
        let deliver: (Result) -> Void = { result in
            onMain { completion(result) }
        }
        switch kind(of: urlString) {
        case .unsupported:
            deliver(.unsupported)
        case .http:
            httpProbe(urlString, timeout: timeout) { ok in
                // 在线状态必须拿到真实字节；端口可达但流已过期一律判离线。
                deliver(ok ? .online : .offline)
            }
        case .tcp:
            let low = urlString.lowercased()
            if low.hasPrefix("rtmp") {
                // RTMP 用真实连接探测：只有收到音视频数据才算在线。
                // token 过期/流关闭可能先回 Play.Start，不能据此点绿灯。
                rtmpProbe(urlString, timeout: timeout, completion: deliver)
            } else {
                // rtsp 等仍用 TCP 连通性（无轻量 RTSP 探测栈）
                tcpProbe(urlString, timeout: timeout) { ok in
                    deliver(ok ? .online : .offline)
                }
            }
        }
    }

    private static func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() }
        else { DispatchQueue.main.async(execute: work) }
    }

    /// 真实 RTMP 探测：只有收到音视频数据才算在线。
    /// Play.Start 只代表握手成功，过期 token 也可能先回 Start，不能再据此点绿灯。
    private static func rtmpProbe(_ urlString: String, timeout: TimeInterval,
                                   completion: @escaping (Result) -> Void) {
        guard let u = URL(string: urlString) else { completion(.offline); return }
        let client = RTMPClient(url: u)
        var finished = false
        let lock = NSLock()
        func finish(_ result: Result) {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            lock.unlock()
            client.onEvent = nil
            client.stop()
            DispatchQueue.main.async { completion(result) }
        }
        client.onEvent = { e in
            switch e {
            case .status(let s):
                let low = s.lowercased()
                if low.contains("fail") || low.contains("error")
                    || low.contains("reject") || low.contains("denied")
                    || low.contains("invalid") || low.contains("expired") {
                    finish(.offline)
                }
            case .video(let bytes, _), .audio(let bytes, _):
                if !bytes.isEmpty { finish(.online) }
            case .failed:
                finish(.offline)
            case .closed:
                finish(.offline)
            default:
                break
            }
        }
        client.start()
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(.offline) }
    }

    // MARK: HTTP

    private static func httpProbe(_ urlString: String, timeout: TimeInterval,
                                  completion: @escaping (Bool) -> Void) {
        guard let u = URL(string: urlString) else { completion(false); return }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                             timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        req.setValue("MyPlayer/1.0", forHTTPHeaderField: "User-Agent")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: cfg)
        let task = session.dataTask(with: req) { data, response, error in
            defer { session.invalidateAndCancel() }
            if let http = response as? HTTPURLResponse {
                let code = http.statusCode
                // 对齐 iPlayer 的 didReceiveData：必须真的收到字节才算在线，
                // 只看状态码会把"服务在但流已过期/无内容"误判成在线
                guard (200..<300).contains(code) else { completion(false); return }
                completion((data?.count ?? 0) > 0)
            } else {
                completion(error == nil && (data?.count ?? 0) > 0)
            }
        }
        task.resume()
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 0.5) {
            task.cancel()
        }
    }

    // MARK: TCP

    private static func tcpProbe(_ urlString: String, timeout: TimeInterval,
                                 completion: @escaping (Bool) -> Void) {
        guard let u = URL(string: urlString), let host = u.host else {
            completion(false)
            return
        }
        let scheme = (u.scheme ?? "").lowercased()
        let port: UInt16
        if let p = u.port { port = UInt16(p) }
        else if scheme == "rtmp" || scheme == "rtmps" { port = 1935 }
        else if scheme == "https" { port = 443 }
        else if scheme == "rtsp" { port = 554 }
        else { port = 80 }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else { completion(false); return }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        var finished = false
        let lock = NSLock()

        func finish(_ ok: Bool) {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            lock.unlock()
            conn.cancel()
            DispatchQueue.main.async { completion(ok) }
        }

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(true)
            case .failed, .cancelled: finish(false)
            default: break
            }
        }
        conn.start(queue: DispatchQueue.global(qos: .utility))
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
    }
}
