import Foundation

/// 一条播放流。字段名与 iplayer2:// 载荷规范一一对应，
/// 字段名与导入链接的 JSON 一致，可直接解码。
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

    /// 列表上显示的名字：优先房间名，其次备注，最后退回地址
    var displayName: String {
        if let n = roomName, !n.isEmpty { return n }
        if let n = anchorName, !n.isEmpty { return n }
        if let n = remark, !n.isEmpty { return n }
        if let n = platform, !n.isEmpty { return n }
        return url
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

    /// 房间号（部分来源只提供编号）
    var roomNumber: String? {
        if let r = roomId, !r.isEmpty { return r }
        return nil
    }

    var coverURL: URL? {
        guard let s = coverImage, !s.isEmpty else { return nil }
        return URL(string: s)
    }

    enum CodingKeys: String, CodingKey {
        case id, url, platform, remark, aesKey
        case roomName, roomId, anchorName, anchorId
        case coverImage, hot, type, typeInfo, typeImage, typeColor, autoUpdateJS
        case addedAt, lastPlayedAt
    }
}
