import Foundation

/// 一条播放流。字段名与 iplayer2:// 载荷规范一一对应，
/// 字段名与导入链接的 JSON 一致，可直接解码。
extension StreamItem {
    /// 手写解码：默认值对自动合成的 Decodable 不起作用，
    /// 缺字段会直接抛 keyNotFound。这里缺什么就用默认值补。
    ///  · 多彩 payload 里没有 id / addedAt / isHidden
    ///  · 旧版存档里也没有 isHidden / isOnline
    /// 不手写的话，导入会失败、旧列表会变空。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        url = try c.decode(String.self, forKey: .url)

        platform  = (try? c.decodeIfPresent(String.self, forKey: .platform)) ?? nil
        remark    = (try? c.decodeIfPresent(String.self, forKey: .remark)) ?? nil
        aesKey    = (try? c.decodeIfPresent(String.self, forKey: .aesKey)) ?? nil

        roomName   = (try? c.decodeIfPresent(String.self, forKey: .roomName)) ?? nil
        roomId     = (try? c.decodeIfPresent(String.self, forKey: .roomId)) ?? nil
        anchorName = (try? c.decodeIfPresent(String.self, forKey: .anchorName)) ?? nil
        anchorId   = (try? c.decodeIfPresent(String.self, forKey: .anchorId)) ?? nil

        coverImage = (try? c.decodeIfPresent(String.self, forKey: .coverImage)) ?? nil
        hot        = (try? c.decodeIfPresent(String.self, forKey: .hot)) ?? nil
        type       = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? nil
        typeInfo   = (try? c.decodeIfPresent(String.self, forKey: .typeInfo)) ?? nil
        typeImage  = (try? c.decodeIfPresent(String.self, forKey: .typeImage)) ?? nil
        typeColor  = (try? c.decodeIfPresent(String.self, forKey: .typeColor)) ?? nil
        autoUpdateJS = (try? c.decodeIfPresent(Bool.self, forKey: .autoUpdateJS)) ?? nil

        addedAt      = (try? c.decode(Date.self, forKey: .addedAt)) ?? Date()
        lastPlayedAt = (try? c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)) ?? nil
        isOnline     = (try? c.decodeIfPresent(Bool.self, forKey: .isOnline)) ?? nil
        isHidden     = (try? c.decodeIfPresent(Bool.self, forKey: .isHidden)) ?? false
    }
}

extension String {
    /// 稳定哈希（djb2），用来做封面文件名
    var stableHash: String {
        var h: UInt64 = 5381
        for b in self.utf8 { h = (h &* 33) &+ UInt64(b) }
        return String(h, radix: 16)
    }
}

/// 消息中心条目
struct AppMessage: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var text: String
    var date: Date = Date()
}

struct StreamItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()

    // 核心
    var url: String
    var platform: String?
    var remark: String?
    var aesKey: String?

    // 房间
    var roomName: String?
    var roomId: String?
    var anchorName: String?
    var anchorId: String?

    // UI 层
    var coverImage: String?
    var hot: String?
    var type: String?
    var typeInfo: String?
    var typeImage: String?
    var typeColor: String?
    var autoUpdateJS: Bool?

    // 本地
    var addedAt: Date = Date()
    var lastPlayedAt: Date?
    /// nil = 未检测，true/false = 最近一次探测结果
    var isOnline: Bool?
    /// 隐藏（列表中默认不显示）
    var isHidden: Bool = false

    /// 列表上显示的名字：优先房间名，其次备注，最后退回地址
    var displayName: String {
        if let n = roomName, !n.isEmpty { return n }
        if let n = anchorName, !n.isEmpty { return n }
        if let n = remark, !n.isEmpty { return n }
        if let n = platform, !n.isEmpty { return n }
        return url
    }

    /// 卡片第一行（小字）：主播名，没有就用平台名
    var cardTopLine: String {
        if let a = anchorName, !a.isEmpty { return a }
        if let p = platform, !p.isEmpty { return p }
        return "iPlayer"
    }

    /// 卡片第二行（粗体）：房间名，没有就用平台名
    var cardMainLine: String {
        if let r = roomName, !r.isEmpty { return r }
        if let p = platform, !p.isEmpty { return p }
        return "iPlayer"
    }

    /// 副标题：主播 / 备注 / 平台
    var subtitle: String {
        var parts: [String] = []
        if let a = anchorName, !a.isEmpty, a != roomName { parts.append(a) }
        if let r = remark, !r.isEmpty { parts.append(r) }
        if let p = platform, !p.isEmpty { parts.append(p) }
        if parts.isEmpty { parts.append(url) }
        return parts.joined(separator: " · ")
    }

    /// 房间号：优先显式 roomId，否则从 URL path 末段提取（如 rtmp://host/live/765324174 → 765324174）
    var roomNumber: String? {
        if let r = roomId, !r.isEmpty { return r }
        if let last = URL(string: url)?.pathComponents.last, !last.isEmpty, last != "/" {
            return last
        }
        return nil
    }

    /// 网络封面（payload 里的 coverImage）
    var coverURL: URL? {
        guard let s = coverImage, !s.isEmpty else { return nil }
        return URL(string: s)
    }

    /// 本地抓帧封面：播放时自动截一帧存这里，优先级高于网络封面
    var localCoverURL: URL? {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let p = dir.appendingPathComponent("covers")
            .appendingPathComponent(url.stableHash + ".jpg")
        return FileManager.default.fileExists(atPath: p.path) ? p : nil
    }

    /// 列表实际显示的封面
    var displayCoverURL: URL? { localCoverURL ?? coverURL }

    enum CodingKeys: String, CodingKey {
        case id, url, platform, remark, aesKey
        case roomName, roomId, anchorName, anchorId
        case coverImage, hot, type, typeInfo, typeImage, typeColor, autoUpdateJS
        case addedAt, lastPlayedAt, isOnline, isHidden
    }
}
