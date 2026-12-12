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
        switch kind(of: urlString) {
        case .http:
            httpProbe(urlString, timeout: timeout) { ok in
                if ok { completion(true) }
                else { tcpProbe(urlString, timeout: timeout, completion: completion) }
            }
        case .tcp:
            tcpProbe(urlString, timeout: timeout, completion: completion)
        case .unsupported:
            completion(false)
        }
    }

    /// 在线状态检测（列表页用）：三态
    static func onlineStatus(_ urlString: String, timeout: TimeInterval = 3,
                             completion: @escaping (Result) -> Void) {
        switch kind(of: urlString) {
        case .unsupported:
            completion(.unsupported)
        case .http:
            httpProbe(urlString, timeout: timeout) { ok in
                if ok { completion(.online); return }
                tcpProbe(urlString, timeout: timeout) { tcpOK in
                    completion(tcpOK ? .online : .offline)
                }
            }
        case .tcp:
            tcpProbe(urlString, timeout: timeout) { ok in
                completion(ok ? .online : .offline)
            }
        }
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
        let task = session.dataTask(with: req) { _, response, error in
            defer { session.invalidateAndCancel() }
            if let http = response as? HTTPURLResponse {
                // 2xx/3xx 视为可达；401/403 也说明服务在，但内容不可取，按可达处理
                let code = http.statusCode
                completion(code < 500)
            } else {
                completion(error == nil)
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
