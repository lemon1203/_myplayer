import Foundation
import Combine

/// 数据持久化：列表存成 Documents/streams.json。
/// 不用 CoreData，文件简单、好调试。
final class StreamStore: ObservableObject {
    static let shared = StreamStore()

    @Published var items: [StreamItem] = []

    /// 最近一次导入的结果文案。前台由界面内 toast 显示（HIG：反馈放在界面里，不要用弹窗）
    @Published var importMessage: String?

    /// 封面缓存版本号：播放页抓完帧后 +1，列表据此重绘
    @Published var coverTick = 0

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("streams.json")
    }

    private init() {
        load()
    }

    // MARK: - 读写

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let list = try? dec.decode([StreamItem].self, from: data) {
            items = list
        }
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(items) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    // MARK: - 增删改

    /// 按地址去重：同一个 url 不重复添加，只更新元数据
    @discardableResult
    func add(_ item: StreamItem) -> Bool {
        if let idx = items.firstIndex(where: { $0.url == item.url }) {
            var merged = items[idx]
            if let v = item.roomName, !v.isEmpty { merged.roomName = v }
            if let v = item.roomId, !v.isEmpty { merged.roomId = v }
            if let v = item.anchorName, !v.isEmpty { merged.anchorName = v }
            if let v = item.anchorId, !v.isEmpty { merged.anchorId = v }
            if let v = item.coverImage, !v.isEmpty { merged.coverImage = v }
            if let v = item.platform, !v.isEmpty { merged.platform = v }
            if let v = item.remark, !v.isEmpty { merged.remark = v }
            if let v = item.hot, !v.isEmpty { merged.hot = v }
            if let v = item.type, !v.isEmpty { merged.type = v }
            if let v = item.typeInfo, !v.isEmpty { merged.typeInfo = v }
            if let v = item.typeImage, !v.isEmpty { merged.typeImage = v }
            if let v = item.typeColor, !v.isEmpty { merged.typeColor = v }
            if let v = item.aesKey, !v.isEmpty { merged.aesKey = v }
            items[idx] = merged
            save()
            return false    // 已存在
        }
        items.insert(item, at: 0)
        save()
        return true         // 新增
    }

    func addBatch(_ list: [StreamItem]) -> (added: Int, updated: Int) {
        var a = 0, u = 0
        for it in list {
            if add(it) { a += 1 } else { u += 1 }
        }
        return (a, u)
    }

    func remove(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        save()
    }

    func remove(_ item: StreamItem) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func move(from: IndexSet, to: Int) {
        items.move(fromOffsets: from, toOffset: to)
        save()
    }

    func markPlayed(_ item: StreamItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].lastPlayedAt = Date()
        save()
    }

    func setOnline(_ url: String, _ online: Bool) {
        guard let idx = items.firstIndex(where: { $0.url == url }) else { return }
        if items[idx].isOnline == online { return }
        items[idx].isOnline = online
        save()
    }

    // MARK: - 定时任务

    private var coverTimer: Timer?
    private var onlineTimer: Timer?

    /// 按设置启动封面刷新与在线检测
    func startTimers() {
        stopTimers()
        let d = UserDefaults.standard

        let coverSec = d.object(forKey: "coverRefresh") == nil ? 60 : d.integer(forKey: "coverRefresh")
        if coverSec > 0 {
            coverTimer = Timer.scheduledTimer(withTimeInterval: Double(coverSec), repeats: true) { [weak self] _ in
                guard let self else { return }
                for item in self.items.prefix(12) {
                    CoverProbe.shared.enqueue(item.url, force: true)
                }
            }
        }

        let onlineSec = d.object(forKey: "onlineCheck") == nil ? 60 : d.integer(forKey: "onlineCheck")
        if onlineSec > 0 {
            onlineTimer = Timer.scheduledTimer(withTimeInterval: Double(onlineSec), repeats: true) { [weak self] _ in
                self?.probeOnline()
            }
            probeOnline()
        }
    }

    func stopTimers() {
        coverTimer?.invalidate(); coverTimer = nil
        onlineTimer?.invalidate(); onlineTimer = nil
    }

    /// http(s) 用 HEAD；rtmp/rtsp 用 TCP 端口连通性探测
    private func probeOnline() {
        let snapshot = Array(items.prefix(20))
        for item in snapshot {
            guard let u = URL(string: item.url),
                  let scheme = u.scheme?.lowercased() else { continue }
            switch scheme {
            case "http", "https":
                var req = URLRequest(url: u)
                req.httpMethod = "HEAD"
                req.timeoutInterval = 6
                URLSession.shared.dataTask(with: req) { [weak self] _, resp, _ in
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    let ok = code > 0 && code < 500
                    DispatchQueue.main.async { self?.setOnline(item.url, ok) }
                }.resume()
            case "rtmp", "rtsp", "rtmps":
                let host = u.host ?? ""
                let port = u.port ?? (scheme == "rtsp" ? 554 : 1935)
                guard !host.isEmpty else { continue }
                tcpProbe(host: host, port: UInt16(port)) { [weak self] ok in
                    DispatchQueue.main.async { self?.setOnline(item.url, ok) }
                }
            default:
                continue
            }
        }
    }

    /// TCP 连接测试：能连上就算在线
    private func tcpProbe(host: String, port: UInt16, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            var hints = addrinfo(ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP,
                                 ai_flags: 0, ai_family: AF_UNSPEC,
                                 ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, String(port), &hints, &res) == 0, let info = res else {
                completion(false)
                return
            }
            defer { freeaddrinfo(res) }

            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else { completion(false); return }
            defer { close(fd) }

            // 非阻塞 + 超时
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let ok = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0
            completion(ok)
        }
    }

    func clearAll() {
        items.removeAll()
        save()
    }
}
