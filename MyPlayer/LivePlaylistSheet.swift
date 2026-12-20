import SwiftUI
import UIKit

/// 播放列表抽屉：沿用原 LiveStreamView.playlistSheet 的 SwiftUI 结构、变高 sheet、
/// 两列封面卡片、在线状态、平台名与标题；额外给正在播放的封面卡片居中叠加粉红音波标记。
struct LivePlaylistSheetView: View {
    @EnvironmentObject var store: StreamStore
    let currentID: UUID
    let scope: LibraryScope
    let onPick: (StreamItem) -> Void

    var body: some View {
        ZStack {
            // 半屏与展开态都由播放器自己的固定深色玻璃铺底，不依赖系统 sheet 在不同高度切换的默认底色。
            PlaylistGlassBackdrop()
                .ignoresSafeArea()

            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "list.bullet.rectangle")
                    Text("播放列表").font(.headline)
                }
                .foregroundStyle(Theme.playerChromeForeground)
                .padding(.top, 16)

                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                        GridItem(.flexible(), spacing: 14)],
                              spacing: 14) {
                        ForEach(store.items(in: scope)) { it in
                            playlistCard(it)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func playlistCard(_ it: StreamItem) -> some View {
        Button {
            onPick(it)
        } label: {
            LivePlaylistCoverCard(
                item: it,
                isChecking: store.probing.contains(it.url),
                showsCurrentWaveform: it.id == currentID
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("切换到 \(it.displayName)")
    }

}

/// 把播放器的固定深色玻璃铺到系统 sheet 的整个内容区；圆角裁切仍由系统 sheet 负责。
private struct PlaylistGlassBackdrop: UIViewRepresentable {
    func makeUIView(context: Context) -> LiveGlassSurfaceView {
        LiveGlassSurfaceView(radiusRule: .fixed(0), showsRimAndShadow: false)
    }

    func updateUIView(_ uiView: LiveGlassSurfaceView, context: Context) {}
}

/// 单播播放列表与矩阵选源共用的固定列宽封面卡；图片只按给定宽高裁切，禁止 scaledToFill 撑宽整列。
struct LivePlaylistCoverCard: View {
    let item: StreamItem
    let isChecking: Bool
    var showsCurrentWaveform = false
    var showsOnlineStatus = true

    var body: some View {
        ZStack(alignment: .topTrailing) {
            GeometryReader { proxy in
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.cardRadius).fill(Theme.cardFill)
                    artwork(width: proxy.size.width, height: proxy.size.height)

                    if showsCurrentWaveform {
                        // 正在播放（仅单播播放列表使用）：粉红音波，不代表矩阵格占用。
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 46, weight: .semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.24, blue: 0.42))
                            .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                            .accessibilityLabel("正在播放")
                    }

                    LinearGradient(colors: [.clear, .black.opacity(0.78)],
                                   startPoint: .top, endPoint: .bottom)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
            }
            .frame(height: 150)

            if showsOnlineStatus {
                OnlineStatusBadge(
                    state: OnlineStatusBadge.state(for: item, checking: isChecking)
                )
            }

            VStack {
                Spacer()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.platform ?? "MyPlayer")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.85))
                        Text(item.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(10)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 150)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
    }

    @ViewBuilder
    private func artwork(width: CGFloat, height: CGFloat) -> some View {
        if let url = item.localCoverURL, let img = UIImage(contentsOfFile: url.path) {
            Image(uiImage: img)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height)
                .clipped()
        } else if let u = item.coverURL {
            AsyncImage(url: u) { ph in
                ph.resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
            } placeholder: {
                audioPlaceholder
                    .frame(width: width, height: height)
            }
        } else {
            audioPlaceholder
                .frame(width: width, height: height)
        }
    }

    private var audioPlaceholder: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x22242A), Color(hex: 0x0B0B0D)],
                           startPoint: .top, endPoint: .bottom)
            // 中性无封面占位：不能再用红色音波，否则会和独占的“正在播放”标记混淆。
            if !showsCurrentWaveform {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(.white.opacity(0.14))
            }
        }
    }
}

/// UIKit 直播页到 SwiftUI 播放列表的薄桥：只负责系统 sheet 呈现/回传选中项，不参与播放或 PiP。
final class LivePlaylistSheetCoordinator: NSObject, UIAdaptivePresentationControllerDelegate {
    private let store: StreamStore
    private let currentID: UUID
    private let scope: LibraryScope
    private var onFinished: ((StreamItem?) -> Void)?
    private weak var presentedController: UIViewController?
    private var finished = false

    init(store: StreamStore, currentID: UUID, scope: LibraryScope,
         onFinished: @escaping (StreamItem?) -> Void) {
        self.store = store
        self.currentID = currentID
        self.scope = scope
        self.onFinished = onFinished
        super.init()
    }

    func makeController() -> UIViewController {
        let root = LivePlaylistSheetView(currentID: currentID, scope: scope) { [weak self] item in
            self?.finish(with: item)
        }
        .environmentObject(store)
        let host = UIHostingController(rootView: root)
        // 清掉宿主的系统不透明底，让 SwiftUI 内的固定深色玻璃从半屏到全屏都是同一层。
        host.view.backgroundColor = .clear
        host.view.isOpaque = false
        host.overrideUserInterfaceStyle = .dark
        host.modalPresentationStyle = .pageSheet
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        host.presentationController?.delegate = self
        presentedController = host
        return host
    }

    private func finish(with item: StreamItem?) {
        guard !finished else { return }
        finished = true
        let callback = onFinished
        onFinished = nil
        guard let controller = presentedController, controller.presentingViewController != nil else {
            callback?(item)
            return
        }
        controller.dismiss(animated: true) {
            callback?(item)
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard !finished else { return }
        finished = true
        let callback = onFinished
        onFinished = nil
        callback?(nil)
    }
}
