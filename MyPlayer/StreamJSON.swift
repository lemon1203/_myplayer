import Foundation

/// 播放列表 JSON 文件导入 / 导出。
///
/// 格式与 iplayer2:// payload、本地存档 streams.json 一致：StreamItem 字段直接编解码，
/// 既能作为文件分享，也能把同一份内容塞进 URL-SCHEME 的 payload。
enum StreamJSONError: LocalizedError {
    case emptyFile
    case badFormat(String)

    var errorDescription: String? {
        switch self {
        case .emptyFile: return "JSON 文件为空"
        case .badFormat(let s): return "JSON 格式不正确：\(s)"
        }
    }
}

enum StreamJSON {
    /// 把选中的流编码成 JSON（完整字段）。
    static func encode(_ items: [StreamItem]) -> Data? {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? enc.encode(items)
    }

    /// 导出到临时 JSON 文件，返回文件 URL 交给系统分享面板；失败返回 nil。
    static func exportFile(_ items: [StreamItem]) -> URL? {
        guard let data = encode(items) else { return nil }
        let name = "MyPlayer-播放列表-\(Int(Date().timeIntervalSince1970)).json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return url
    }

    /// 从 JSON 数据解码：兼容单条对象 {...} 与数组 [{...},{...}]。
    static func decode(_ data: Data) throws -> [StreamItem] {
        guard !data.isEmpty else { throw StreamJSONError.emptyFile }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let one = try? dec.decode(StreamItem.self, from: data) {
            return [one]
        }
        do {
            return try dec.decode([StreamItem].self, from: data)
        } catch {
            throw StreamJSONError.badFormat(error.localizedDescription)
        }
    }
}
