import SwiftUI
import UIKit

/// 播放列表抽屉：沿用原 LiveStreamView.playlistSheet 的 SwiftUI 结构、变高 sheet、
/// 两列封面卡片、在线状态、平台名与标题；额外给正在播放的封面卡片居中叠加粉红音波标记。
struct LivePlaylistSheetView: View {
    @EnvironmentObject var store: StreamStore
    let currentID: UUID
    let onPick: (StreamItem) -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.rectangle")
                Text("播放列表").font(.headline)
            }
            .foregroundStyle(Theme.textPrimary)
            .padding(.top, 16)

            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                    GridItem(.flexible(), spacing: 14)],
                          spacing: 14) {
                    ForEach(store.visibleItems) { it in
                        playlistCard(it)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func playlistCard(_ it: StreamItem) -> some View {
        Button {
            onPick(it)
        } label: {
            ZStack(alignment: .topTrailing) {
                GeometryReader { proxy in
                    ZStack {
                        RoundedRectangle(cornerRadius: Theme.cardRadius).fill(Theme.cardFill)
                        if let url = it.localCoverURL, let img = UIImage(contentsOfFile: url.path) {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFill()
                                .frame(width: proxy.size.width, height: proxy.size.height)
                                .clipped()
                        } else if let u = it.coverURL {
                            AsyncImage(url: u) { ph in
                                ph.resizable()
                                    .scaledToFill()
                                    .frame(width: proxy.size.width, height: proxy.size.height)
                                    .clipped()
                            } placeholder: {
                                audioPlaceholder
                                    .frame(width: proxy.size.width, height: proxy.size.height)
                            }
                        } else {
                            audioPlaceholder
                                .frame(width: proxy.size.width, height: proxy.size.height)
                        }

                        if it.id == currentID, hasArtwork(it) {
                            // 正在播放：截图中的粉红圆点 + 音波，沿用原 audioPlaceholder 的 SF Symbol。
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

                OnlineStatusBadge(
                    state: OnlineStatusBadge.state(
                        for: it,
                        checking: store.probing.contains(it.url)
                    )
                )

                VStack {
                    Spacer()
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(it.platform ?? "iPlayer")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.85))
                            Text(it.displayName)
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
        .buttonStyle(.plain)
        .accessibilityLabel("切换到 \(it.displayName)")
    }

    private func hasArtwork(_ it: StreamItem) -> Bool {
        if let local = it.localCoverURL, FileManager.default.fileExists(atPath: local.path) {
            return true
        }
        return it.coverURL != nil
    }

    private var audioPlaceholder: some View {
        ZStack {
            Theme.overlay(0.06)
            Image(systemName: "waveform.circle.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color(red: 1.0, green: 0.24, blue: 0.42))
        }
    }
}

/// UIKit 直播页到 SwiftUI 播放列表的薄桥：只负责系统 sheet 呈现/回传选中项，不参与播放或 PiP。
final class LivePlaylistSheetCoordinator: NSObject, UIAdaptivePresentationControllerDelegate {
    private let store: StreamStore
    private let currentID: UUID
    private var onFinished: ((StreamItem?) -> Void)?
    private weak var presentedController: UIViewController?
    private var finished = false

    init(store: StreamStore, currentID: UUID, onFinished: @escaping (StreamItem?) -> Void) {
        self.store = store
        self.currentID = currentID
        self.onFinished = onFinished
        super.init()
    }

    func makeController() -> UIViewController {
        let root = LivePlaylistSheetView(currentID: currentID) { [weak self] item in
            self?.finish(with: item)
        }
        .environmentObject(store)
        let host = UIHostingController(rootView: root)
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
