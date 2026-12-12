import Foundation
import Combine

/// 数据持久化：列表存成 Documents/streams.json。
/// 不用 CoreData，文件简单、好调试。
final class StreamStore: ObservableObject {
    static let shared = StreamStore()

    @Published var items: [StreamItem] = []

    /// 最近一次导入的结果文案。前台由界面内 toast 显示（HIG：反馈放在界面里，不要用弹窗）
    @Published var importMessage: String?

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
        dec.dateEncodingStrategy = .iso8601
        dec.dateDecodingStrategy = .iso8601
        if let list = try? dec.decode([StreamItem].self, from: data) {
            items = list
        }
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        enc.dateDecodingStrategy = .iso8601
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

    func clearAll() {
        items.removeAll()
        save()
    }
}
