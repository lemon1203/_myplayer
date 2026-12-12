import SwiftUI
import MobileVLCKit
import AVKit

/// VLCKit 渲染视图
///
/// 两个坑：
/// 1. drawable 只能在 view 真正进入层级（有 window、有尺寸）后设置一次，
///    否则 VLCKit 会在 zero-frame 上初始化渲染层，容易死锁。
/// 2. updateUIView 里绝不能重设 drawable。
struct VLCPlayerView: UIViewRepresentable {
    let player: VLCMediaPlayer

    final class Coordinator {
        var attached = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .black
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 双保险：如果 updateUIView 一直没等到 window，这里延迟兜底一次
        let p = player
        let c = context.coordinator
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard !c.attached else { return }
            p.drawable = v
            c.attached = true
        }
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard !context.coordinator.attached, uiView.window != nil,
              uiView.bounds.width > 1, uiView.bounds.height > 1 else { return }
        player.drawable = uiView
        context.coordinator.attached = true
    }
}

struct PlayerView: View {
    let item: StreamItem

    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var holder = PlayerHolder()

    @State private var showControls = true
    @State private var hideTask: DispatchWorkItem?
    @State private var muted = false
    @State private var rate: Float = 1.0
    @State private var dragging = false
    @State private var dragValue: Float = 0
    @State private var showMore = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 背景：封面模糊，营造氛围
            if let u = item.coverURL {
                AsyncImage(url: u) { img in
                    img.resizable().aspectRatio(contentMode: .fill)
                } placeholder: { Color.black }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: 50)
                .opacity(0.22)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            VLCPlayerView(player: holder.player)
                .ignoresSafeArea()

            if holder.buffering && holder.errorText == nil {
                VStack(spacing: 14) {
                    ProgressView().tint(.white).scaleEffect(1.4)
                    Text("连接中")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .allowsHitTesting(false)
            }

            if let e = holder.errorText {
                errorView(e)
            }

            if showControls && holder.errorText == nil {
                controls
            }
        }
        .statusBarHidden(true)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            store.markPlayed(item)
            holder.start(urlString: item.url)
            scheduleHide()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            holder.shutdown()
        }
        .onTapGesture {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                showControls.toggle()
            }
            if showControls { scheduleHide() }
        }
    }

    // MARK: - 控制层

    private var controls: some View {
        VStack(spacing: 0) {
            topBar
            Spacer()
            bottomBar
        }
        .transition(.opacity)
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: 12) {
            circleButton("chevron.left", label: "返回") { dismiss() }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let r = item.roomNumber {
                    Text("房间 \(r)")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.5))
                }
            }

            Spacer(minLength: 8)

            if holder.isLive {
                liveBadge
            }
            circleButton("ellipsis", label: "更多") { showMore = true }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    /// 直播中角标：唯一的彩色元素
    private var liveBadge: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(Color(hex: 0xE8A33D))
                .frame(width: 5, height: 5)
            Text("LIVE")
                .font(.system(size: 10, weight: .bold))
                .kerning(0.5)
                .foregroundStyle(.white.opacity(0.85))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func circleButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel(label)
    }

    private var bottomBar: some View {
        VStack(spacing: 16) {
            // 点播才显示进度；直播没有进度可拖
            if !holder.isLive && holder.duration > 0 {
                HStack(spacing: 10) {
                    Text(timeStr(Double(currentPos) * holder.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                    Slider(value: Binding(
                        get: { dragging ? dragValue : holder.position },
                        set: { v in
                            dragValue = v
                            if !dragging { holder.seek(toFraction: v) }
                        }
                    ), in: 0...1) { editing in
                        dragging = editing
                        if !editing { holder.seek(toFraction: dragValue) }
                    }
                    .tint(.white)
                    Text(timeStr(holder.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                }
            }

            HStack(spacing: 44) {
                Button { holder.seek(by: -10) } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.white.opacity(holder.isLive ? 0.35 : 1))
                }
                .disabled(holder.isLive)
                .accessibilityLabel("后退 10 秒")

                Button { holder.togglePlay() } label: {
                    ZStack {
                        Circle()
                            .fill(.white)
                            .frame(width: 64, height: 64)
                        Image(systemName: holder.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 26, weight: .medium))
                            .foregroundStyle(.black)
                            .offset(x: holder.isPlaying ? 0 : 1.5)
                    }
                }
                .accessibilityLabel(holder.isPlaying ? "暂停" : "播放")

                Button { holder.seek(by: 10) } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.white.opacity(holder.isLive ? 0.35 : 1))
                }
                .disabled(holder.isLive)
                .accessibilityLabel("前进 10 秒")
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 34)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.6)],
                           startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
            .allowsHitTesting(false)
        )
        .confirmationDialog("更多", isPresented: $showMore, titleVisibility: .visible) {
            Button(muted ? "取消静音" : "静音") {
                muted.toggle()
                holder.player.audio?.isMuted = muted
            }
            Button(rate >= 2.0 ? "恢复正常速度" : "加速") {
                rate = rate >= 2.0 ? 1.0 : min(2.0, rate + 0.5)
                holder.player.rate = rate
            }
            Button("重新连接") { holder.restart(urlString: item.url) }
            Button("复制地址") { UIPasteboard.general.string = item.url }
            Button("取消", role: .cancel) { }
        }
    }

    private func errorView(_ e: String) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.white.opacity(0.8))
            Text(e)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("重试") { holder.restart(urlString: item.url) }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 24).padding(.vertical, 11)
                    .background(.white, in: Capsule())
                    .foregroundStyle(.black)
                Button("返回") { dismiss() }
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(30)
    }

    private var currentPos: Float { dragging ? dragValue : holder.position }

    private func scheduleHide() {
        hideTask?.cancel()
        let t = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.3)) { showControls = false }
        }
        hideTask = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: t)
    }

    private func timeStr(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "--:--" }
        let t = Int(s)
        if t >= 3600 {
            return String(format: "%d:%02d:%02d", t/3600, (t%3600)/60, t%60)
        }
        return String(format: "%02d:%02d", t/60, t%60)
    }
}

// MARK: - VLCKit 封装

/// 状态用 @Published 暴露，SwiftUI 自动响应。
///
/// 关键约束：主线程上绝不读 `media.length`（直播流上 libvlc 会阻塞），
/// 只在第一次进入 playing 状态时读一次。
final class PlayerHolder: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let player = VLCMediaPlayer()

    @Published var isPlaying = false
    @Published var buffering = true
    @Published var errorText: String?
    @Published var position: Float = 0
    @Published var duration: Double = 0
    @Published var isLive = true

    private var pollTimer: Timer?
    private var lengthRead = false
    private var stopped = false

    override init() {
        super.init()
        player.delegate = self
        activateAudioSession()
        startPolling()
    }

    // MARK: 播放

    func start(urlString: String) {
        guard let u = URL(string: urlString) else {
            errorText = "地址不合法"
            buffering = false
            return
        }
        stopped = false
        lengthRead = false
        activateAudioSession()
        errorText = nil
        buffering = true
        position = 0
        duration = 0
        isLive = true

        let media = VLCMedia(url: u)
        media.addOption(":network-caching=1000")
        media.addOption(":live-caching=1000")
        media.addOption(":clock-jitter=0")
        media.addOption(":clock-synchro=0")
        if UserDefaults.standard.bool(forKey: "forceHWDecode") {
            media.addOption(":avcodec-hw=any")
        } else {
            media.addOption(":avcodec-hw=none")
        }
        player.media = media
        player.play()
    }

    func restart(urlString: String) {
        player.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !self.stopped else { return }
            self.start(urlString: urlString)
        }
    }

    func shutdown() {
        stopped = true
        pollTimer?.invalidate()
        pollTimer = nil
        player.stop()
        deactivateAudioSession()
    }

    func togglePlay() {
        if player.isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    func seek(by seconds: Double) {
        guard !isLive else { return }
        let ms = Double(player.time.intValue)
        player.time = VLCTime(int: Int32(max(0, ms + seconds * 1000)))
    }

    func seek(toFraction f: Float) {
        guard !isLive, duration > 0 else { return }
        player.time = VLCTime(int: Int32(Double(f) * duration * 1000))
    }

    // MARK: 状态同步（只读安全属性）

    private func startPolling() {
        pollTimer?.invalidate()
        let t = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.sync()
        }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    private func sync() {
        guard !stopped else { return }
        let st = player.state
        let playing = player.isPlaying

        if isPlaying != playing { isPlaying = playing }

        let bufferingNow: Bool
        switch st {
        case .opening, .buffering, .esAdded:
            bufferingNow = !playing
        default:
            bufferingNow = false
        }
        if buffering != bufferingNow { buffering = bufferingNow }

        if st == .error {
            if errorText == nil { errorText = "播放失败，检查链接是否有效" }
            if buffering { buffering = false }
        } else if st == .playing, errorText != nil {
            errorText = nil
        }

        // length 只读一次：直播流上反复读会阻塞主线程
        if !lengthRead, st == .playing {
            lengthRead = true
            let len = Double(player.media?.length.intValue ?? 0) / 1000.0
            duration = len
            isLive = len <= 1
        }
    }

    // MARK: 音频会话

    func activateAudioSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback,
                           options: [.allowAirPlay, .allowBluetooth])
        try? s.setActive(true)
    }

    func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false,
                                                       options: [.notifyOthersOnDeactivation])
    }

    // MARK: delegate

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.sync() }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped, !self.isLive, self.duration > 0 else { return }
            let cur = Double(self.player.time.intValue) / 1000.0
            let frac = Float(min(1, max(0, cur / self.duration)))
            if abs(self.position - frac) > 0.004 { self.position = frac }
        }
    }
}
