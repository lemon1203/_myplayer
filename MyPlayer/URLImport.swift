import Foundation

/// 解析 iplayer2:// 的导入载荷
///
/// 规范（原版 app 内公开）：
///   iplayer2://import?payload={Base64_URLEncode}
///   编码管线：JSON 字符串 → Base64 → URLEncode
///   支持单条对象 {...} 或数组 [{...},{...}]
enum URLImport {

    enum ImportError: LocalizedError {
        case notOurScheme
        case notImportRoute
        case missingPayload
        case badPercentEncoding
        case badBase64
        case badJSON(String)

        var errorDescription: String? {
            switch self {
            case .notOurScheme:      return "不是 iplayer2 链接"
            case .notImportRoute:    return "不是 import 路由"
            case .missingPayload:    return "链接里没有 payload"
            case .badPercentEncoding:return "URL 编码不正确"
            case .badBase64:         return "payload 不是有效的 Base64"
            case .badJSON(let s):    return "payload 不是有效 JSON：\(s)"
            }
        }
    }

    /// 从一个 URL 解析出若干条流
    static func parse(_ url: URL) throws -> [StreamItem] {
        guard url.scheme?.lowercased() == "iplayer2" else {
            throw ImportError.notOurScheme
        }
        // 兼容 iplayer2://import?payload= 和 iplayer2:import?payload=
        let host = (url.host ?? "").lowercased()
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let route = host.isEmpty ? path : host
        if !route.isEmpty && route != "import" {
            throw ImportError.notImportRoute
        }

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let raw = comps?.queryItems?.first(where: { $0.name == "payload" })?.value,
              !raw.isEmpty else {
            throw ImportError.missingPayload
        }

        // 1. URLDecode（URLComponents 已经解过一次，这里兜底再解一次）
        var s = raw
        if let once = s.removingPercentEncoding, once != s { s = once }

        // 2. Base64：先按标准表，失败再按 URL-safe 表
        guard let data = base64Decode(s) else {
            throw ImportError.badBase64
        }

        // 3. JSON
        let dec = JSONDecoder()
        if let one = try? dec.decode(StreamItem.self, from: data) {
            return [one]
        }
        if let many = try? dec.decode([StreamItem].self, from: data) {
            return many
        }
        // 报出更具体的原因
        do {
            _ = try JSONSerialization.jsonObject(with: data)
            throw ImportError.badJSON("字段类型不匹配")
        } catch let e as ImportError {
            throw e
        } catch {
            throw ImportError.badJSON(error.localizedDescription)
        }
    }

    /// Base64 解码，自动兼容 URL-safe 与缺失的 padding
    static func base64Decode(_ s: String) -> Data? {
        var t = s
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: " ", with: "+")   // 有些发送方把 + 变成空格
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t, options: .ignoreUnknownCharacters)
    }

    /// 反向：把一条流转成可分享的 iplayer2 链接（给"分享/复制链接"用）
    static func makeLink(for item: StreamItem) -> String? {
        let enc = JSONEncoder()
        guard let data = try? enc.encode(item) else { return nil }
        var b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        if let pct = b64.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            b64 = pct
        }
        return "iplayer2://import?payload=\(b64)"
    }
}
