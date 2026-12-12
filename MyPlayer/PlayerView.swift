import SwiftUI
import MobileVLCKit
import AVKit

/// VLCKit 渲染视图。
/// 关键：drawable 只在 makeUIView 里设置一次，updateUIView 什么都不做。
/// 每次 update 都重设 drawable 会让 VLCKit 反复重建渲染层，主线程死锁。
struct VLCPlayerView: UIViewRepresentable {
    let player: VLCMediaPlayer

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .black
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        player.drawable = v
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        // 故意留空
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
    @State private var showMore = false
    @State private var dragValue: Float = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let u = item.coverURL {
                AsyncImage(url: u) { img in
                    img.resizable().aspectRatio(contentMode: .fill)
                } placeholder: { Color.black }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: 46)
                .opacity(0.25)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            VLCPlayerView(player: holder.player)
                .ignoresSafeArea()

            if holder.buffering && holder.errorText == nil {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.5)
                    Text("连接中…")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                }
                .allowsHitTesting(false)
            }

            if let e = holder.errorText {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(e)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("重试") { holder.restart(urlString: item.url) }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 22).padding(.vertical, 10)
                            .background(.white.opacity(0.9), in: Capsule())
                            .foregroundStyle(.black)
                        Button("返回") { dismiss() }
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .padding(30)
            }

            if showControls && holder.errorText == nil { overlay }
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
            holder.stop()
        }
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
            if showControls { scheduleHide() }
        }
    }

    // MARK: - 控制层

    private var overlay: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.3), in: Circle())
                }
                .accessibilityLabel("返回")

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let r = item.roomNumber {
                        Text("房间 \(r)")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                Spacer()
                Button { showMore = true } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.3), in: Circle())
                }
                .accessibilityLabel("更多")
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)

            Spacer()

            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Text(timeStr(Double(currentPos) * holder.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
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
                    Text(holder.duration > 0 ? timeStr(holder.duration) : "--:--")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                }

                HStack(spacing: 40) {
                    Button { holder.seek(by: -10) } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 24, weight: .light))
                    }
                    .accessibilityLabel("后退 10 秒")

                    Button { holder.togglePlay() } label: {
                        Image(systemName: holder.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 34))
                            .frame(width: 64, height: 64)
                            .background(.white.opacity(0.14), in: Circle())
                    }
                    .accessibilityLabel(holder.isPlaying ? "暂停" : "播放")

                    Button { holder.seek(by: 10) } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 24, weight: .light))
                    }
                    .accessibilityLabel("前进 10 秒")
                }
                .foregroundStyle(.white)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 30)
        }
        .background(
            LinearGradient(colors: [.black.opacity(0.55), .clear, .black.opacity(0.7)],
                           startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
            .allowsHitTesting(false)
        )
        .transition(.opacity)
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

    private var currentPos: Float {
        dragging ? dragValue : holder.position
    }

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

/// 状态全部用 @Published 暴露，SwiftUI 自动响应。
/// 另加一个 0.5 秒的轮询做兜底：delegate 万一没回调，状态也不会卡住。
final class PlayerHolder: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let player = VLCMediaPlayer()

    @Published var isPlaying = false
    @Published var buffering = true
    @Published var errorText: String?
    @Published var position: Float = 0
    @Published var duration: Double = 0

    private var pollTimer: Timer?

    override init() {
        super.init()
        player.delegate = self
        activateAudioSession()
        startPolling()
    }

    deinit {
        pollTimer?.invalidate()
        deactivateAudioSession()
    }

    // MARK: 播放

    func start(urlString: String) {
        guard let u = URL(string: urlString) else {
            errorText = "地址不合法"
            buffering = false
            return
        }
        activateAudioSession()
        errorText = nil
        buffering = true
        position = 0
        duration = 0

        let media = VLCMedia(url: u)
        // 直播抗抖；同时降低首次缓冲延迟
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
        syncState()
    }

    func restart(urlString: String) {
        player.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.start(urlString: urlString)
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        player.stop()
        deactivateAudioSession()
    }

    func togglePlay() {
        if player.isPlaying {
            player.pause()
        } else {
            player.play()
        }
        syncState()
    }

    func seek(by seconds: Double) {
        let ms = Double(player.time.intValue)
        player.time = VLCTime(int: Int32(max(0, ms + seconds * 1000)))
    }

    func seek(toFraction f: Float) {
        let len = duration
        guard len > 0 else { return }
        player.time = VLCTime(int: Int32(Double(f) * len * 1000))
    }

    // MARK: 状态同步

    private func startPolling() {
        pollTimer?.invalidate()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.syncState()
        }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    func syncState() {
        let st = player.state
        let playing = player.isPlaying
        let buf = (st == .opening || st == .buffering || st == .esAdded && !playing)

        if isPlaying != playing { isPlaying = playing }
        let shouldBuffer = buf && !playing
        if buffering != shouldBuffer { buffering = shouldBuffer }

        if st == .error {
            if errorText == nil { errorText = "播放失败，检查链接是否有效" }
        } else if st == .playing {
            if errorText != nil { errorText = nil }
        }

        let len = Double(player.media?.length.intValue ?? 0) / 1000.0
        if abs(duration - len) > 0.5 { duration = len }
        if len > 0 {
            let cur = Double(player.time.intValue) / 1000.0
            let frac = Float(min(1, max(0, cur / len)))
            if abs(position - frac) > 0.002 { position = frac }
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

    // MARK: VLCMediaPlayerDelegate

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.syncState() }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.syncState() }
    }
}
