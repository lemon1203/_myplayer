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
    /// 正在探测的条目（界面显示"检测中"的蓝点）
    @Published var probing: Set<String> = []
    /// 只有首次添加后的探测才扫光条；冷启动 / 周期检测不再闪封面。
    @Published var firstAddProbing: Set<String> = []

    /// 未隐藏的普通项；隐藏范围必须显式取 `items(in: .hidden)`，不能从全局混入。
    var visibleItems: [StreamItem] { items(in: .normal) }

    func items(in scope: LibraryScope) -> [StreamItem] {
        items.filter { scope.includes(isHidden: $0.isHidden) }
    }

    /// 最近一次导入的结果文案。前台由界面内 toast 显示（HIG：反馈放在界面里，不要用弹窗）
    @Published var importMessage: String?

    /// 最近一次界面反馈事件（录制真实落盘结果、PiP 失败等），同时写入消息中心留档。
    /// @Published 会向新订阅者重放当前值：播放页用 dropFirst() 只响应播放期间新到的事件；
    /// 订阅者不要在 onReceive 里把这里改回 nil（willSet 重入会被外层赋值覆盖，旧提示会在重进页面时复活）。
    @Published var feedbackMessage: String?

    /// 剪贴板里发现的流地址（等用户在界面上确认是否添加）
    @Published var pendingURL: String?

    /// 播放列表从原生内核切到 AV 路线时，由 RootView 统一弹出 AV 播放页。
    @Published var pendingAVPlayback: StreamItem?

    /// 每个地址自己的封面刷新序号：只有真正换了封面的那张卡片会重绘。
    /// 不再用一个全局 tick 去重置整张 LazyVGrid 的 identity。
    @Published private(set) var coverVersions: [String: Int] = [:]
    /// 首页重新出现时的读盘代次（全局 +1，只触发重新读缓存，不重建卡片、不改变滚动位置）。
    @Published private(set) var coverRefreshGeneration = 0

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

    /// 记录并在当前页面展示真实操作结果；异步回调可能来自后台队列，统一切回主线程。
    func presentFeedback(_ text: String) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        if Thread.isMainThread {
            addMessage(message)
            feedbackMessage = message
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.addMessage(message)
                self?.feedbackMessage = message
            }
        }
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
            for i in items.indices { items[i].isOnline = nil }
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
            items[idx] = merged
            save()
            return false    // 已存在
        }
        // 新链接追加到列表末尾，已有卡片顺序保持不变。
        items.append(item)
        save()
        // 添加瞬间立即探测在线 + 抓封面（不等 60 秒定时器），对齐 iPlayer
        probeItemImmediately(item)
        return true         // 新增
    }

    /// 单条即时探测：标记检测中 → 探测在线 → 在线则抓一次首帧封面，完成后清标记。
    /// 卡片据此显示 shimmer 光条与"检测中"角标。
    private func probeItemImmediately(_ item: StreamItem) {
        if Thread.isMainThread {
            enqueueImmediateProbe(item)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.enqueueImmediateProbe(item)
            }
        }
    }

    private var immediateProbeQueue: [StreamItem] = []
    private var immediateProbeInFlight: Set<String> = []
    private let immediateProbeMaxConcurrent = 3

    private func enqueueImmediateProbe(_ item: StreamItem) {
        let low = item.url.lowercased()
        if low.hasPrefix("file://") || low.contains("artc://") { return }
        guard StreamProbe.kind(of: item.url) != .unsupported else { return }
        guard !immediateProbeQueue.contains(where: { $0.url == item.url }),
              !immediateProbeInFlight.contains(item.url),
              !probing.contains(item.url) else { return }
        immediateProbeQueue.append(item)
        pumpImmediateProbeQueue()
    }

    /// 批量导入也走统一 3 路限流，避免几十条 RTMP 同时握手抢 token。
    private func pumpImmediateProbeQueue() {
        while immediateProbeInFlight.count < immediateProbeMaxConcurrent,
              !immediateProbeQueue.isEmpty {
            let item = immediateProbeQueue.removeFirst()
            guard isProbeEligible(item) else { continue }

            immediateProbeInFlight.insert(item.url)
            probing.insert(item.url)
            firstAddProbing.insert(item.url)
            StreamProbe.onlineStatus(item.url) { [weak self] result in
                guard let self = self else { return }
                if case .online = result {
                    self.setOnline(item.url, true)
                    self.requestFirstAddCoverIfNeeded(item)
                } else if case .offline = result {
                    self.setOnline(item.url, false)
                }
                self.probing.remove(item.url)
                self.firstAddProbing.remove(item.url)
                self.immediateProbeInFlight.remove(item.url)
                self.pumpImmediateProbeQueue()
            }
        }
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

    /// 覆盖更新一条（修改配置用）
    @discardableResult
    func update(_ item: StreamItem) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return false }
        items[idx] = item
        save()
        return true
    }

    func remove(_ item: StreamItem) {
        items.removeAll { $0.id == item.id }
        save()
    }

    /// 撤销删除：把条目按删除前的索引插回列表并持久化。
    /// 只恢复列表数据；封面缓存与截图/录像文件不在恢复范围内。
    func restore(_ entries: [(index: Int, item: StreamItem)]) {
        guard !entries.isEmpty else { return }
        for e in entries.sorted(by: { $0.index < $1.index }) {
            let idx = min(max(e.index, 0), items.count)
            items.insert(e.item, at: idx)
        }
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

    /// 批量移出/恢复首页：只写一次磁盘，返回实际改变的条目供衍生媒体做对应的隐藏级联。
    @discardableResult
    func setHidden(ids: Set<UUID>, hidden: Bool) -> [StreamItem] {
        guard !ids.isEmpty else { return [] }
        var changed: [StreamItem] = []
        for idx in items.indices where ids.contains(items[idx].id) && items[idx].isHidden != hidden {
            items[idx].isHidden = hidden
            changed.append(items[idx])
        }
        if !changed.isEmpty {
            save()
            AppLog.shared.log("媒体库批量\(hidden ? "移出首页" : "恢复到首页")：\(changed.count) 条")
        }
        return changed
    }

    /// 在线且未自定义封面时，抓一次首帧（对应封面设置里的"自动更新封面"）
    private func requestCoverIfNeeded(_ item: StreamItem) {
        requestCoverIfNeeded(item, force: false)
    }

    /// 首次添加链接的封面首帧：只受「显示封面」与是否已有自定义 / 本地封面约束，
    /// 不受「自动更新封面」开关影响。「自动更新封面」只控制之后定时间隔的再次刷新。
    private func requestFirstAddCoverIfNeeded(_ item: StreamItem) {
        let d = UserDefaults.standard
        let showCover = d.object(forKey: "showCover") == nil ? true : d.bool(forKey: "showCover")
        guard showCover else { return }
        guard item.coverImage?.isEmpty ?? true else { return }     // 有自定义封面就跳过
        guard !FileManager.default.fileExists(atPath: CoverStore.fileURL(for: item.url).path) else { return }
        // force：新链接首次进入就抓，不受普通请求 60 秒去重记录影响。
        CoverFetcher.shared.request(item.url, force: true)
    }

    private func requestCoverIfNeeded(_ item: StreamItem, force: Bool) {
        let d = UserDefaults.standard
        let showCover = d.object(forKey: "showCover") == nil ? true : d.bool(forKey: "showCover")
        // 与封面设置页一致：缺省关闭，只有用户打开才抓。
        let auto = d.object(forKey: "autoUpdateCover") == nil ? false : d.bool(forKey: "autoUpdateCover")
        guard showCover, auto else { return }
        guard item.coverImage?.isEmpty ?? true else { return }     // 有自定义封面就跳过
        if !force, FileManager.default.fileExists(atPath: CoverStore.fileURL(for: item.url).path) {
            // 已有本地封面：超过磁盘 TTL 才重抓
            let attrs = try? FileManager.default.attributesOfItem(atPath: CoverStore.fileURL(for: item.url).path)
            let date = (attrs?[.modificationDate] as? Date) ?? .distantPast
            if Date().timeIntervalSince(date) < CoverStore.diskCacheTTL { return }
        }
        CoverFetcher.shared.request(item.url, force: force)
    }

    func setOnline(_ url: String, _ online: Bool) {
        guard let idx = items.firstIndex(where: { $0.url == url }) else { return }
        if items[idx].isOnline == online { return }
        items[idx].isOnline = online
        save()
    }

    // MARK: - 封面刷新（逐卡、原位更新）

    /// 每一张新封面落盘后调用：只推进该 URL 的版本号，对应卡片原位换图。
    func noteCoverUpdated(_ url: String) {
        if Thread.isMainThread {
            coverVersions[url, default: 0] &+= 1
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.coverVersions[url, default: 0] &+= 1
            }
        }
    }

    /// 进入首页时让所有卡片重新读取一次缓存；视图身份保持不变。
    func refreshCoverDisplay() {
        coverRefreshGeneration &+= 1
    }

    /// 传给 CoverImage 的观察版本：自己的封面更新或整页重新读盘时才会变化。
    func coverRevision(for url: String) -> Int {
        coverRefreshGeneration &+ (coverVersions[url] ?? 0)
    }

    /// 三态探测：http(s) 走 HTTP 插件，rtmp/rtsp 走 TCP 插件，其它 unsupported
    private func probeOnline() {
        let d = UserDefaults.standard
        let enabled = d.object(forKey: "enableOnlineStatusDetection") == nil
            ? true : d.bool(forKey: "enableOnlineStatusDetection")
        guard enabled else { return }
        // 上一轮还没跑完就让定时器空转一次，不重复入队已完成的前排卡片。
        guard !probeRoundActive else { return }

        let snapshot = items.filter { item in
            // 普通与隐藏条目都要检测；隐藏只控制列表可见范围，不停止在线状态维护。
            isProbeEligible(item) && !probing.contains(item.url)
        }
        guard !snapshot.isEmpty else { return }
        probeQueue = snapshot.map(\.url)
        probeRoundActive = true
        pumpProbeQueue()
    }

    private func isProbeEligible(_ item: StreamItem) -> Bool {
        // 跳过：本地文件、声网 artc://、脚本项（无 http/rtmp 协议头的一律不探测）
        let low = item.url.lowercased()
        if low.hasPrefix("file://") || low.contains("artc://") { return false }
        guard StreamProbe.kind(of: item.url) != .unsupported else { return false }
        // 正在播放的流不探测：真实 RTMP 探测会新建连接抢同一 token。
        return !LivePlayer.isPlaying(url: item.url)
    }

    /// 串行补位：最多 `probeMaxConcurrent` 个在飞；完成一个立刻从队列取下一个，直到普通与隐藏项都覆盖。
    private func pumpProbeQueue() {
        while probeInFlight.count < probeMaxConcurrent, !probeQueue.isEmpty {
            let url = probeQueue.removeFirst()
            guard let item = items.first(where: { $0.url == url }) else { continue }
            guard isProbeEligible(item), !probeInFlight.contains(url), !probing.contains(url) else { continue }

            probeInFlight.insert(url)
            probing.insert(url)
            StreamProbe.onlineStatus(url) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.probeInFlight.remove(url)
                    self.probing.remove(url)
                    if let current = self.items.first(where: { $0.url == url }) {
                        switch result {
                        case .online:
                            self.setOnline(url, true)
                            // 只有真实在线的项才进入封面刷新；全库探测后第 13 张起也会正常参与轮转。
                            self.requestCoverIfNeeded(current)
                        case .offline:
                            self.setOnline(url, false)
                        case .unsupported:
                            break        // 未知协议不猜测，保持原状态
                        }
                    }
                    self.pumpProbeQueue()
                }
            }
        }
        if probeQueue.isEmpty && probeInFlight.isEmpty {
            probeRoundActive = false
        }
    }

    // MARK: - 定时任务

    private var coverTimer: Timer?
    private var onlineTimer: Timer?
    private var timersStarted = false
    private var coverCursor = 0
    /// 在线探测的受控队列：覆盖全部可见卡片，但同一时刻最多 3 路并发，避免几十条 RTMP 同时握手。
    private var probeQueue: [String] = []
    private var probeInFlight: Set<String> = []
    private var probeRoundActive = false
    private let probeMaxConcurrent = 3

    /// 冷启动只启动一次；从其它 tab 回到首页只刷新列表，不重新探测。
    func startTimersIfNeeded() {
        guard !timersStarted else { return }
        timersStarted = true
        startTimers(runInitialOnlineProbe: true)
    }

    /// 设置页改了间隔：重建定时器，但不额外触发一次在线探测。
    func restartTimersWithoutImmediateProbe() {
        guard timersStarted else { return }
        startTimers(runInitialOnlineProbe: false)
    }

    /// 按设置启动封面刷新与在线检测
    private func startTimers(runInitialOnlineProbe: Bool) {
        stopTimers()
        let d = UserDefaults.standard

        let coverSec = d.object(forKey: "coverRefresh") == nil ? 60 : d.integer(forKey: "coverRefresh")
        if coverSec > 0 {
            coverTimer = Timer.scheduledTimer(withTimeInterval: Double(coverSec), repeats: true) { [weak self] _ in
                guard let self else { return }
                self.refreshCoversOnTimer()
            }
        }

        let rawInterval = d.object(forKey: "onlineStatusCheckInterval") == nil
            ? 60 : d.integer(forKey: "onlineStatusCheckInterval")
        let onlineSec = max(15, min(3600, rawInterval))
        if onlineSec > 0 {
            onlineTimer = Timer.scheduledTimer(withTimeInterval: Double(onlineSec), repeats: true) { [weak self] _ in
                self?.probeOnline()
            }
            if runInitialOnlineProbe { probeOnline() }
        }
    }

    /// 封面设置里的自动更新是真抓帧，不是只刷新界面。
    /// 每轮最多 4 条，避免同时拉多路流导致发热耗电。
    private func refreshCoversOnTimer() {
        let d = UserDefaults.standard
        let showCover = d.object(forKey: "showCover") == nil ? true : d.bool(forKey: "showCover")
        let auto = d.object(forKey: "autoUpdateCover") == nil ? false : d.bool(forKey: "autoUpdateCover")
        guard showCover, auto else { return }

        let all = items.filter { item in
            // 隐藏主页同样开启自动更新封面：隐藏状态不参与刷新资格过滤。
            item.isOnline == true
                && (item.coverImage?.isEmpty ?? true)
                && !LivePlayer.isPlaying(url: item.url)
        }
        guard !all.isEmpty else { return }

        // 每次从上次位置继续，最多 4 条；轮转保证所有链接都能排上。
        let start = coverCursor % all.count
        var ordered: [StreamItem] = []
        ordered.append(contentsOf: all[start...])
        if start > 0 { ordered.append(contentsOf: all[..<start]) }
        let batch = Array(ordered.prefix(4))
        coverCursor = (start + batch.count) % all.count

        // 只入队，不改列表 identity：CoverFetcher 内部串行，一张抓完并落盘后才轮到下一张。
        for item in batch {
            requestCoverIfNeeded(item, force: true)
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
