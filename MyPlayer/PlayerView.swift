import SwiftUI
import MobileVLCKit
import AVKit

/// VLCKit 的渲染视图
struct VLCPlayerView: UIViewRepresentable {
    let player: VLCMediaPlayer
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .black
        player.drawable = v
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        if player.drawable as? UIView !== uiView { player.drawable = uiView }
    }
}

struct PlayerView: View {
    let item: StreamItem

    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var holder = PlayerHolder()

    @State private var showControls = true
    @State private var hideTask: DispatchWorkItem?
    @State private var buffering = true
    @State private var errorText: String?
    @State private var muted = false
    @State private var rate: Float = 1.0
    @State private var duration: String = "--:--"
    @State private var position: Float = 0
    @State private var dragging = false
    @State private var showMore = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 封面模糊当背景，营造沉浸感
            if let u = item.coverURL {
                AsyncImage(url: u) { img in
                    img.resizable().aspectRatio(contentMode: .fill)
                } placeholder: { Color.black }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: 46)
                .opacity(0.28)
                .ignoresSafeArea()
            }

            VLCPlayerView(player: holder.player).ignoresSafeArea()

            if buffering && errorText == nil {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.5)
                    Text("连接中…")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }

            if let e = errorText {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(Theme.accent)
                    Text(e)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("重试") { start() }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 22).padding(.vertical, 10)
                            .background(Theme.accent, in: Capsule())
                            .foregroundStyle(.white)
                        Button("返回") { dismiss() }
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .padding(30)
            }

            if showControls && errorText == nil { overlay }
        }
        .statusBarHidden(true)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            store.markPlayed(item)
            start()
            scheduleHide()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            holder.player.stop()
            holder.deactivateAudioSession()
        }
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
            if showControls { scheduleHide() }
        }
    }

    // MARK: - 控制层（极简）

    private var overlay: some View {
        VStack(spacing: 0) {
            // 顶部：返回 + 标题
            HStack(alignment: .center, spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.28), in: Circle())
                        .accessibilityLabel("返回")
                }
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
                        .background(.black.opacity(0.28), in: Circle())
                        .accessibilityLabel("更多")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)

            Spacer()

            // 底部：进度 + 播放
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Text(posText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                    Slider(value: $position, in: 0...1) { editing in
                        dragging = editing
                        if !editing { holder.seek(toFraction: position) }
                    }
                    .tint(Theme.accent)
                    Text(duration)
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
                            .background(.white.opacity(0.12), in: Circle())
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
            Button(rate >= 2.0 ? "恢复正常速度" : "加速 \(String(format: "%.2g", min(2.0, rate + 0.5)))x") {
                rate = rate >= 2.0 ? 1.0 : min(2.0, rate + 0.5)
                holder.setRate(rate)
            }
            Button("重新连接") { holder.stop(); start() }
            Button("复制地址") {
                UIPasteboard.general.string = item.url
            }
            Button("取消", role: .cancel) { }
        }
    }

    private var posText: String {
        let len = holder.lengthSeconds
        guard len > 0 else { return "--:--" }
        return timeStr(Double(position) * len)
    }

    // MARK: - 播放

    private func start() {
        errorText = nil
        buffering = true
        position = 0
        holder.onStateChange = { playing, buf, err in
            buffering = buf
            if let e = err { errorText = e }
        }
        holder.onTime = { frac, len in
            duration = len > 0 ? timeStr(len) : "--:--"
            if !dragging { position = Float(frac) }
        }
        holder.play(urlString: item.url)
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        let t = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.3)) { showControls = false }
        }
        hideTask = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: t)
    }

    private func timeStr(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "--:--" }
        let t = Int(s)
        if t >= 3600 {
            return String(format: "%d:%02d:%02d", t/3600, (t%3600)/60, t%60)
        }
        return String(format: "%02d:%02d", t/60, t%60)
    }
}

// MARK: - VLCKit 封装

final class PlayerHolder: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let player = VLCMediaPlayer()

    var isPlaying: Bool { player.isPlaying }
    var lengthSeconds: Double {
        let ms = Double(player.media?.length.intValue ?? 0)
        return ms > 0 ? ms / 1000.0 : 0
    }

    var onStateChange: ((Bool, Bool, String?) -> Void)?
    var onTime: ((Double, Double) -> Void)?

    override init() {
        super.init()
        player.delegate = self
        activateAudioSession()
    }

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

    func play(urlString: String) {
        guard let u = URL(string: urlString) else {
            onStateChange?(false, false, "地址不合法")
            return
        }
        activateAudioSession()
        player.media = VLCMedia(url: u)
        // 直播抗抖
        player.media?.addOption(":network-caching=1500")
        player.media?.addOption(":live-caching=1500")
        player.media?.addOption(":clock-jitter=0")
        player.media?.addOption(":clock-synchro=0")
        if UserDefaults.standard.bool(forKey: "forceHWDecode") {
            player.media?.addOption(":avcodec-hw=any")
        } else {
            player.media?.addOption(":avcodec-hw=none")
        }
        player.play()
    }

    func togglePlay() {
        if player.isPlaying { player.pause() } else { player.play() }
        onStateChange?(player.isPlaying, false, nil)
    }

    func stop() { player.stop() }

    func seek(by seconds: Double) {
        let ms = Double(player.time.intValue)
        player.time = VLCTime(int: Int32(max(0, ms + seconds * 1000)))
    }

    func seek(toFraction f: Float) {
        let len = lengthSeconds
        guard len > 0 else { return }
        player.time = VLCTime(int: Int32(Double(f) * len * 1000))
    }

    func setRate(_ r: Float) { player.rate = r }

    // MARK: delegate

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let buf = self.player.state == .buffering || self.player.state == .opening
            var err: String?
            if self.player.state == .error { err = "播放失败\n检查链接是否有效或网络是否可达" }
            self.onStateChange?(self.player.isPlaying, buf, err)
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let len = self.lengthSeconds
            let cur = Double(self.player.time.intValue) / 1000.0
            let frac = len > 0 ? min(1, max(0, cur / len)) : 0
            self.onTime?(frac, len)
        }
    }
}
