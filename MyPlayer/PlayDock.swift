import SwiftUI
import AVFoundation
import UIKit

/// 播放停靠（对应 iPlayer 的 PXPlayDockView）：
/// 退出播放页后保留一个悬浮小窗继续播放，点小窗回到全屏播放页。
///
/// 做法：把 LivePlayer 实例从播放页"交接"到这里，显示层 UIView 直接搬到小窗里，
/// 解码/连接都不重建，所以回来时是接着播、不是重新连。
final class PlayDock: ObservableObject {
    static let shared = PlayDock()

    @Published private(set) var active = false
    @Published private(set) var title: String = ""
    @Published var reopenItem: StreamItem?

    private(set) var player: LivePlayer?
    private(set) var item: StreamItem?

    private init() {}

    func attach(player: LivePlayer, item: StreamItem) {
        self.player = player
        self.item = item
        self.title = item.displayName
        withAnimation(.easeInOut(duration: 0.2)) { active = true }
        AppLog.shared.log("已停靠：\(item.displayName)")
    }

    /// 从小窗回到全屏：把播放器交还播放页
    func takeBack() -> (LivePlayer, StreamItem)? {
        guard let p = player, let i = item else { return nil }
        player = nil
        item = nil
        active = false
        return (p, i)
    }

    func close() {
        player?.stop()
        player = nil
        item = nil
        active = false
        AppLog.shared.log("停靠已关闭")
    }
}

/// 悬浮小窗（挂在根视图上）
struct PlayDockWindow: View {
    @ObservedObject private var dock = PlayDock.shared

    var body: some View {
        if dock.active, let p = dock.player {
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    ZStack(alignment: .topTrailing) {
                        LiveSurface(view: p.displayView)
                            .frame(width: 148, height: 84)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.innerRadius))
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.innerRadius)
                                    .strokeBorder(Theme.cardStroke, lineWidth: 0.5)
                            )
                            .onTapGesture {
                                dock.reopenItem = dock.item
                            }

                        Button {
                            dock.close()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.white.opacity(0.9), .black.opacity(0.5))
                        }
                        .padding(4)
                    }
                    .padding(.trailing, Theme.hPad)
                    .padding(.bottom, 96)
                }
            }
            .transition(.opacity)
        }
    }
}


/// 从小窗回全屏时携带的会话
struct DockSession: Identifiable {
    let id = UUID()
    let item: StreamItem
    let player: LivePlayer
}
