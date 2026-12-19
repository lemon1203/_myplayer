import SwiftUI
import AVKit
import AVFoundation
import UIKit
import Combine

/// 对应 iPlayer 的 PXAVManager / PXAVPlayer：
/// HLS(m3u8)、点播、本地文件走系统 AVPlayer，不引入任何第三方播放库。
///
/// iPlayer 的 PXAVManager 里有这些状态（反编译字段名）：
///   stateMachine / seekTime / pendingSeekTime / isSeeking /
///   optimizedTempURL / hostView / _isPiPActive / telemetryCache
/// 本文件按同样的职责划分：播放项、拖动、画中画、状态回报。
final class AVPlaybackController: ObservableObject {
    let player = AVPlayer()

    @Published var isPlaying = false
    @Published var duration: Double = 0
    @Published var position: Double = 0
    @Published var isLive = true
    @Published var failed = false
    @Published var detail: String?

    private var timeObserver: Any?
    private var generator: AVAssetImageGenerator?
    private var lastPreviewTime: Double = -1
    private var previewToken = 0
    private(set) var pipController: AVPictureInPictureController?
    private var pipDelegateHolder: NSObject?

    init() {
        addObserver()
    }

    deinit {
        if let t = timeObserver { player.removeTimeObserver(t) }
        NotificationCenter.default.removeObserver(self)
    }

    var layerView: UIView { surface }

    private lazy var surface: AVSurfaceView = {
        let v = AVSurfaceView()
        v.attach(player)
        return v
    }()

    func start(url: String) {
        guard let u = URL(string: url) else {
            failed = true
            detail = "地址不合法：请填写完整的 http(s):// 地址后重试"
            return
        }
        NotificationCenter.default.removeObserver(
            self, name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
        generator = nil
        lastPreviewTime = -1
        previewToken &+= 1
        let item = AVPlayerItem(url: u)
        item.preferredForwardBufferDuration = 2
        // 直播低延迟：不等待"最小化卡顿"缓冲（Apple 官方推荐的直播配置）
        player.automaticallyWaitsToMinimizeStalling = false
        player.replaceCurrentItem(with: item)
        player.play()
        isPlaying = true
        failed = false
        detail = nil

        NotificationCenter.default.addObserver(
            self, selector: #selector(itemFailed(_:)),
            name: .AVPlayerItemFailedToPlayToEndTime, object: item)
    }

    @objc private func itemFailed(_ n: Notification) {
        failed = true
        detail = (n.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?
            .localizedDescription ?? "播放失败"
        isPlaying = false
    }

    func stop() {
        NotificationCenter.default.removeObserver(
            self, name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
        generator = nil
        lastPreviewTime = -1
        previewToken &+= 1
        stopPiP()
        pipController = nil
        pipDelegateHolder = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
    }

    func toggle() {
        if isPlaying { player.pause() } else { player.play() }
        isPlaying.toggle()
    }

    /// 拖动预览：按时间点取一帧（节流由调用方控制）
    func prepareScrubbing() {
        guard generator == nil, let asset = player.currentItem?.asset else { return }
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 360, height: 200)
        g.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        g.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator = g
    }

    func preview(at seconds: Double, completion: @escaping (UIImage?) -> Void) {
        prepareScrubbing()
        guard let g = generator, seconds >= 0 else { completion(nil); return }
        previewToken &+= 1
        let token = previewToken
        if abs(seconds - lastPreviewTime) < 0.4 { completion(nil); return }
        lastPreviewTime = seconds
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        DispatchQueue.global(qos: .userInitiated).async {
            if let cg = try? g.copyCGImage(at: time, actualTime: nil) {
                let img = UIImage(cgImage: cg)
                DispatchQueue.main.async {
                    guard token == self.previewToken else { return }
                    completion(img)
                }
            } else {
                DispatchQueue.main.async {
                    guard token == self.previewToken else { return }
                    completion(nil)
                }
            }
        }
    }

    func seek(fraction: Double) {
        guard duration > 0 else { return }
        let t = CMTime(seconds: fraction * duration, preferredTimescale: 600)
        player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func seek(by seconds: Double) {
        let cur = player.currentTime().seconds
        guard cur.isFinite else { return }
        let t = CMTime(seconds: max(0, cur + seconds), preferredTimescale: 600)
        player.seek(to: t)
    }

    func setRate(_ rate: Float) {
        player.rate = rate
        isPlaying = rate > 0
    }

    // MARK: 画中画

    var pipSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    @discardableResult
    func preparePiP() -> Bool {
        guard pipSupported, pipController == nil else { return pipController != nil }
        guard let layer = surface.playerLayer else { return false }
        let c = AVPictureInPictureController(playerLayer: layer)
        let holder = AVPlaybackPiPDelegate()
        c?.delegate = holder
        pipController = c
        pipDelegateHolder = holder
        return c != nil
    }

    func startPiP() {
        if pipController == nil { _ = preparePiP() }
        pipController?.startPictureInPicture()
    }

    func stopPiP() {
        pipController?.stopPictureInPicture()
    }

    // MARK: 定时回报

    private func addObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] t in
            guard let self = self else { return }
            let secs = t.seconds
            if secs.isFinite { self.position = secs }
            let d = self.player.currentItem?.duration.seconds ?? 0
            if d.isFinite, d > 0 {
                if abs(self.duration - d) > 0.2 { self.duration = d }
                self.isLive = d <= 5
            } else {
                self.isLive = true
            }
            self.isPlaying = self.player.timeControlStatus == .playing
        }
    }
}

/// AVPlayerLayer 宿主视图
final class AVSurfaceView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer?.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .black
        playerLayer?.videoGravity = .resizeAspect
    }

    func attach(_ player: AVPlayer) {
        playerLayer?.player = player
    }
}

final class AVPlaybackPiPDelegate: NSObject, AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {}
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {}
    func pictureInPictureController(_ c: AVPictureInPictureController,
                                     failedToStartPictureInPictureWithError error: Error) {
        let visible = "画中画启动失败：\(error.localizedDescription)。请确认系统画中画权限开启后重试"
        AppLog.shared.log(visible)
        StreamStore.shared.presentFeedback(visible)
    }
}

struct AVSurfaceRepresentable: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// 对应 iPlayer 的 PXPlayer 门面里"非直播"那一路
struct AVStreamView: View {
    let item: StreamItem
    let scope: LibraryScope
    @State private var current: StreamItem

    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ctl = AVPlaybackController()
    @State private var dragging = false
    @State private var dragValue: Double = 0
    @State private var rate: Float = 1
    @State private var previewImage: UIImage?
    @State private var previewSeconds: Double = 0
    @State private var toast: String?
    @State private var toastToken = 0
    @State private var toastClearTask: DispatchWorkItem?
    @State private var showPlaylist = false

    init(item: StreamItem, scope: LibraryScope) {
        self.item = item
        self.scope = scope
        _current = State(initialValue: item)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            AVSurfaceRepresentable(view: ctl.layerView).ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Theme.playerChromeForeground)
                            .frame(width: 44, height: 44)
                            .playerChromeCircle()
                    }
                    Spacer(minLength: 0)

                    HStack(spacing: 7) {
                        Text(ctl.isLive ? "直播" : timeStr(ctl.position))
                            .font(.subheadline.weight(.medium)).monospacedDigit()
                    }
                    .foregroundStyle(Theme.playerChromeForeground.opacity(0.9))
                    .padding(.horizontal, 15).padding(.vertical, 9)
                    .playerChromeCapsule()

                    Spacer(minLength: 0)

                    Button {
                        rate = rate == 1 ? 1.5 : (rate == 1.5 ? 2 : 1)
                        ctl.setRate(rate)
                        showToast("倍速 \(rate)x")
                    } label: {
                        Text("\(rate, specifier: "%g")x")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.playerChromeForeground)
                            .frame(width: 44, height: 44)
                            .playerChromeCircle()
                    }
                }
                .padding(.horizontal, 16).padding(.top, 8)

                Spacer()

                VStack(spacing: 10) {
                    if let img = previewImage, dragging {
                        VStack(spacing: 4) {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 180, height: 100)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.innerRadius))
                            Text(timeStr(previewSeconds))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Theme.playerChromeSecondary)
                        }
                        .padding(6)
                        .playerChromeRoundedRect(Theme.innerRadius)
                    }

                    if !ctl.isLive && ctl.duration > 0 {
                        HStack(spacing: 10) {
                            Text(timeStr(Double(dragging ? dragValue : ctl.position) * ctl.duration))
                                .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.55))
                            Slider(value: Binding(
                                get: { dragging ? dragValue : (ctl.duration > 0 ? ctl.position / ctl.duration : 0) },
                                set: { v in
                                    dragValue = v
                                    previewSeconds = v * ctl.duration
                                    ctl.preview(at: previewSeconds) { previewImage = $0 }
                                    if !dragging { ctl.seek(fraction: v) }
                                }
                            ), in: 0...1) { editing in
                                dragging = editing
                                if editing {
                                    ctl.preview(at: dragValue * ctl.duration) { previewImage = $0 }
                                } else {
                                    previewImage = nil
                                    ctl.seek(fraction: dragValue)
                                }
                            }
                            .tint(Theme.accentAccessible)
                            Text(timeStr(ctl.duration))
                                .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.55))
                        }
                        .padding(.horizontal, 10)
                    }

                    HStack(spacing: 0) {
                        barButton("gobackward.10", label: "后退 10 秒") { ctl.seek(by: -10) }
                        barButton(ctl.isPlaying ? "pause.fill" : "play.fill",
                                  label: ctl.isPlaying ? "暂停" : "播放") { ctl.toggle() }
                        barButton("goforward.10", label: "前进 10 秒") { ctl.seek(by: 10) }
                        barButton("arrow.up.left.and.arrow.down.right", label: "全屏") {
                            toggleFullscreen()
                        }
                        if store.items(in: scope).count > 1 {
                            barButton("list.bullet", label: "播放列表") { showPlaylist = true }
                        }
                        barButton("pip", label: "画中画") {
                            guard ctl.pipSupported else {
                                showToast("设备不支持画中画：请换用支持画中画的系统版本或设备", seconds: 3)
                                return
                            }
                            showToast("正在请求画中画…")
                            ctl.startPiP()
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 6)
                    .playerChromeCapsule()
                }
                .padding(.horizontal, 16)
                // AV 底栏按钮行高 44pt，胶囊上下各 6pt；与主页 dock 共用垂直中心锚点。
                .padding(.bottom, DockLayout.bottomPaddingForControlCenter(
                    centerOffsetFromBottom: 6 + DockLayout.controlHeight / 2))
            }

            // 错误页放在全部控件之后，整屏独占点击，避免重试 / 返回被上层透明布局抢走。
            if ctl.failed {
                errorOverlay
            }

            if let t = toast {
                VStack {
                    Spacer()
                    FeedbackCapsule(text: t, surface: .media)
                        .padding(.bottom, 120)
                }
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(true)
        .sheet(isPresented: $showPlaylist) { playlistSheet }
        // 丢弃 @Published 重放入场前的旧反馈，只展示播放期间新到的事件。
        .onReceive(store.$feedbackMessage.dropFirst()) { msg in
            guard let msg, !msg.isEmpty else { return }
            showToast(msg, seconds: 3)
        }
        .onAppear {
            ctl.start(url: current.url)
        }
        .onDisappear {
            toastClearTask?.cancel()
            toastClearTask = nil
            PlayerChrome.restoreOrientationAfterFullscreen()
            ctl.stop()
        }
    }

    private func toggleFullscreen() {
        PlayerChrome.toggleFullscreen()
    }

    private var playlistSheet: some View {
        NavigationStack {
            List {
                ForEach(store.items(in: scope)) { it in
                    Button {
                        current = it
                        store.markPlayed(it)
                        ctl.start(url: it.url)
                        showPlaylist = false
                        showToast("已切换到 \(it.displayName)")
                    } label: {
                        HStack(spacing: 12) {
                            CoverImage(item: it, revision: store.coverRevision(for: it.url))
                                .frame(width: 64, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(it.displayName).font(.subheadline)
                                    .foregroundStyle(Theme.textPrimary)
                                Text(it.platform ?? it.url)
                                    .font(.caption2).foregroundStyle(Theme.textTertiary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if it.id == current.id {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accentAccessible)
                            }
                        }
                    }
                }
            }
            .navigationTitle("切换播放源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showPlaylist = false }
                }
            }
        }
    }

    private var errorOverlay: some View {
        ZStack {
            Color.black.opacity(0.58).ignoresSafeArea()
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.8))
                Text(ctl.detail ?? "播放失败")
                    .font(.footnote).foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    errorButton("重试", prominent: true) {
                        ctl.start(url: current.url)
                    }
                    errorButton("返回") { dismiss() }
                }
            }
            .padding(28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    /// AV 播放页同样用 token 管理本地提示：新提示取消旧计时，到时只清自己那一条。
    private func showToast(_ text: String, seconds: TimeInterval = 1.8) {
        toastClearTask?.cancel()
        toastClearTask = nil
        toastToken &+= 1
        let token = toastToken
        withAnimation(.easeInOut(duration: 0.15)) {
            toast = text
        }
        let task = DispatchWorkItem {
            guard self.toastToken == token else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                self.toast = nil
            }
        }
        toastClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private func barButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(Theme.playerChromeForeground.opacity(0.95))
                .frame(maxWidth: .infinity).frame(height: 44)
        }
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func errorButton(_ title: String, prominent: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(prominent ? .semibold : .regular))
                .foregroundStyle(prominent ? Theme.playerChromeAccent : Theme.playerChromeForeground)
                .frame(minHeight: 44)
                .padding(.horizontal, 18)
                .contentShape(Capsule())
                .playerChromeCapsule()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func timeStr(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "00:00" }
        let t = Int(s)
        if t >= 3600 { return String(format: "%d:%02d:%02d", t/3600, (t%3600)/60, t%60) }
        return String(format: "%02d:%02d", t/60, t%60)
    }
}
