import Foundation
import Combine
import Darwin

/// 数据持久化：列表存成 Documents/streams.json。
/// 不用 CoreData，文件简单、好调试。
final class StreamStore: ObservableObject {
    static let shared = StreamStore()

    @Published var items: [StreamItem] = []

    // 消息中心（导入、录制完成、连接失败等）
    @Published var messages: [AppMessage] = []

    /// 未隐藏的项（列表与矩阵选择器共用）
    var visibleItems: [StreamItem] { items.filter { !$0.isHidden } }

    /// 最近一次导入的结果文案。前台由界面内 toast 显示（HIG：反馈放在界面里，不要用弹窗）
    @Published var importMessage: String?

    /// 剪贴板里发现的流地址（等用户在界面上确认是否添加）
    @Published var pendingURL: String?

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

    // MARK: 消息

    func addMessage(_ text: String) {
        messages.insert(AppMessage(text: text), at: 0)
        if messages.count > 200 { messages.removeLast(messages.count - 200) }
        saveMessages()
    }

    func clearMessages() {
        messages.removeAll()
        saveMessages()
    }

    private var messagesURL: URL { docs.appendingPathComponent("messages.json") }

    private func saveMessages() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(messages) { try? d.write(to: messagesURL) }
    }

    private func loadMessages() {
        guard let d = try? Data(contentsOf: messagesURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        messages = (try? dec.decode([AppMessage].self, from: d)) ?? []
    }

    private var docs: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        loadMessages()
        do {
            items = try dec.decode([StreamItem].self, from: data)
        } catch {
            // 解不出来先备份原文件：否则下一次 save() 会直接把用户数据覆盖掉
            let bak = fileURL.appendingPathExtension("bak")
            try? FileManager.default.removeItem(at: bak)
            try? FileManager.default.copyItem(at: fileURL, to: bak)
            items = []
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

    func toggleHidden(_ item: StreamItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].isHidden.toggle()
        save()
    }

    func setOnline(_ url: String, _ online: Bool) {
        guard let idx = items.firstIndex(where: { $0.url == url }) else { return }
        if items[idx].isOnline == online { return }
        items[idx].isOnline = online
        save()
    }

    /// 三态探测：http(s) 走 HTTP 插件，rtmp/rtsp 走 TCP 插件，其它 unsupported
    private func probeOnline() {
        let snapshot = items
        for item in snapshot {
            StreamProbe.onlineStatus(item.url) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .online:
                    self.setOnline(item.url, true)
                case .offline:
                    self.setOnline(item.url, false)
                case .unsupported:
                    break        // 未知协议不猜测，保持原状态
                }
            }
        }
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
                // 每轮最多刷新 4 条：每条要拉一路流抓帧，太多会发热耗电
                for item in self.items.prefix(4) where !item.isHidden {
                    // 封面改为播放时自动抓取（CoverStore），这里只触发界面刷新
                coverTick += 1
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
    

    /// TCP 连接测试：能连上就算在线
    

    func clearAll() {
        items.removeAll()
        save()
    }
}
