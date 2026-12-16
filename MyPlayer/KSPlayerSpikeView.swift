import Foundation
import AVFoundation
import KSPlayer
import KSPlayerUI
import SwiftUI

/// 仅供路线 A spike 使用的独立请求；不进入资料库，不改播放路由。
struct KSPlayerSpikeRequest: Identifiable {
    let id = UUID()
    let url: URL
}

/// iplayer2://ks-spike?url={URL-encoded stream URL}
enum KSPlayerSpikeRoute {
    static func request(from url: URL) -> KSPlayerSpikeRequest? {
        guard url.scheme?.lowercased() == "iplayer2" else { return nil }
        let host = url.host?.lowercased() ?? ""
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let route = host.isEmpty ? path : host
        guard route == "ks-spike" else { return nil }

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let raw = comps?.queryItems?.first(where: { $0.name == "url" })?.value,
              let streamURL = URL(string: raw),
              let scheme = streamURL.scheme?.lowercased(),
              ["rtmp", "http", "https"].contains(scheme) else { return nil }

        return KSPlayerSpikeRequest(url: streamURL)
    }
}

/// KSMEPlayer 最小 RTMP 播放页；独立存在，现有 LivePlayer / StreamRouting 完全不引用它。
@MainActor
struct KSPlayerSpikeView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var coordinator = KSVideoPlayer.Coordinator()
    @State private var status = "初始化"
    @State private var lastProgressLogSecond = -10
    private let options: KSOptions

    init(url: URL) {
        self.url = url

        // 强制走 KSMEPlayer（FFmpeg 自研内核），避免 AVPlayer 路线掩盖问题。
        KSOptions.firstPlayerType = KSMEPlayer.self
        KSOptions.secondPlayerType = KSMEPlayer.self

        let o = KSOptions()
        o.isAutoPlay = true
        o.display = .plane
        o.hardwareDecode = true
        options = o
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()

            KSVideoPlayer(coordinator: coordinator, url: url, options: options)
                .onStateChanged { _, state in
                    let s = String(describing: state)
                    status = s
                    AppLog.shared.log("KSPlayer spike state=\(s)")
                }
                .onPlay { current, total in
                    let sec = Int(current)
                    if sec >= 0, sec / 10 > lastProgressLogSecond / 10 {
                        lastProgressLogSecond = sec
                        AppLog.shared.log("KSPlayer spike play t=\(sec) total=\(Int(total))")
                    }
                }
                .onBufferChanged { count, consume in
                    if count > 0 {
                        AppLog.shared.log("KSPlayer spike buffer count=\(count) consume=\(Int(consume))")
                    }
                }
                .onFinish { _, error in
                    if let error {
                        status = "结束：\(error.localizedDescription)"
                        AppLog.shared.log("KSPlayer spike finish error=\(error.localizedDescription)")
                    } else {
                        status = "结束"
                        AppLog.shared.log("KSPlayer spike finish")
                    }
                }
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("KSPlayer spike")
                        .font(.headline.weight(.semibold))
                    Spacer()
                    Button("关闭") { dismiss() }
                        .buttonStyle(.borderedProminent)
                }
                Text(status)
                    .font(.caption.monospaced())
                Text("scheme=\(url.scheme ?? "-") host=\(url.host ?? "-")")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(12)
            .foregroundStyle(.white)
        }
        .background(Color.black)
    }
}
