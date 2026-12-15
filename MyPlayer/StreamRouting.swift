import Foundation

/// 播放路线单一事实源。
///
/// 判定只看 URL scheme 与 path：
/// - rtmp / rtmps：原生直播内核
/// - http(s) 且 path 以 .flv 结尾：HTTP-FLV，原生直播内核
/// - 其它：系统 AV 播放路线
///
/// query / fragment 只参与连接，不参与后缀判定；这样 `live.flv?token=...`
/// 与 `path?file=live.flv` 都不会被误判。
enum PlaybackRoute: Equatable {
    case nativeFLV
    case nativeRTMP
    case avPlayer
    case invalid

    var isNativeLive: Bool {
        switch self {
        case .nativeFLV, .nativeRTMP: return true
        case .avPlayer, .invalid: return false
        }
    }

    var logName: String {
        switch self {
        case .nativeFLV: return "native-flv"
        case .nativeRTMP: return "native-rtmp"
        case .avPlayer: return "avplayer"
        case .invalid: return "invalid"
        }
    }
}

enum StreamRouting {
    static func route(for raw: String) -> PlaybackRoute {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased() else { return .invalid }

        switch scheme {
        case "rtmp", "rtmps":
            return .nativeRTMP
        case "http", "https":
            return url.path.lowercased().hasSuffix(".flv") ? .nativeFLV : .avPlayer
        default:
            return .avPlayer
        }
    }

    static func isHTTPFLV(_ raw: String) -> Bool {
        route(for: raw) == .nativeFLV
    }

    static func isNativeRTMP(_ raw: String) -> Bool {
        route(for: raw) == .nativeRTMP
    }

    static func isNativeLive(_ raw: String) -> Bool {
        route(for: raw).isNativeLive
    }
}
