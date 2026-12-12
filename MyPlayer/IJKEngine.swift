import SwiftUI
import IJKMediaFramework
import AVFoundation

/// FFmpeg 内核播放器（bilibili/ijkplayer）。
///
/// 所有调用都对着 ios/IJKMediaPlayer 的真实头文件写：
///   IJKFFMoviePlayerController.h / IJKMediaPlayback.h / IJKFFOptions.h
///   · initWithContentURL:withOptions:      （无单参版本；返回值是可选，必须解包）
///   · IJKFFOptions.byDefault()              （ObjC 名 optionsByDefault，Swift 已改名）
///   · setPlayerOptionIntValue(_:forKey:)   （在 controller 上，不用类别枚举）
///   · playbackState / loadState / currentPlaybackTime / duration
///   · scalingMode = .aspectFit / playbackVolume
///   · numberOfBytesTransferred            （这一路流自己的字节数）
///
/// 结构上用一个固定容器视图承接 controller.view：
/// 这样 SwiftUI 的 representable 只需要显示容器，
/// 换源时不用替换 UIView，也不会踩 @State 不订阅发布值的坑。
final class IJKEngine: ObservableObject {
    /// SwiftUI 里显示的就是这个容器
    let container = UIView()

    @Published var isPlaying = false
    @Published var buffering = true
    @Published var position: Float = 0
    @Published var duration: Double = 0
    @Published var elapsed: Double = 0
    @Published var isLive = true
    @Published var bitrateText = "--"
    @Published var failed = false
    @Published var isStalled = false

    private var controller: IJKFFMoviePlayerController?
    private var timer: Timer?
    private var lastBytes: Int64 = 0
    private var lastSample = Date()
    private var lastProgress: Double = -1
    private var lastProgressAt = Date()
    private var bufferingTicks = 0
    private var lastLogAt = Date(timeIntervalSince1970: 0)
    private var stopped = true

    init() {
        container.backgroundColor = .black
        container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    // MARK: 生命周期

    @discardableResult
    func start(urlString: String, cacheMs: Int) -> Bool {
        guard let u = URL(string: urlString) else { return false }
        stopCurrent()

        // Swift 里类方法叫 byDefault()（optionsByDefault 自 Swift 3 起弃用）；
        // initWithContentURL:withOptions: 返回可选值，必须解包
        let options = IJKFFOptions.byDefault()
        guard let c = IJKFFMoviePlayerController(contentURL: u, with: options) else {
            return false
        }
        c.scalingMode = .aspectFit
        c.shouldAutoplay = true
        c.view.backgroundColor = .black
        c.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        c.view.frame = container.bounds
        container.addSubview(c.view)
        c.setPlayerOptionIntValue(1, forKey: "framedrop")

        controller = c
        stopped = false
        failed = false
        isStalled = false
        buffering = true
        duration = 0
        elapsed = 0
        position = 0
        isLive = true
        lastBytes = 0
        lastProgress = -1
        lastProgressAt = Date()
        bufferingTicks = 0

        activateAudioSession()
        c.prepareToPlay()
        c.play()
        startPolling()
        return true
    }

    func shutdown() {
        stopped = true
        timer?.invalidate()
        timer = nil
        stopCurrent()
        try? AVAudioSession.sharedInstance().setActive(false,
                                                       options: [.notifyOthersOnDeactivation])
    }

    deinit {
        timer?.invalidate()
        controller?.stop()
        controller?.shutdown()
    }

    private func stopCurrent() {
        guard let c = controller else { return }
        c.stop()
        c.shutdown()
        c.view.removeFromSuperview()
        controller = nil
    }

    // MARK: 控制

    func togglePlay() {
        guard let c = controller else { return }
        if c.playbackState == .playing {
            c.pause()
            isPlaying = false
        } else {
            c.play()
            isPlaying = true
        }
    }

    func seek(toFraction f: Float) {
        guard let c = controller, !isLive, duration > 0 else { return }
        c.currentPlaybackTime = Double(f) * duration
    }

    func seek(by seconds: Double) {
        guard let c = controller else { return }
        let t = c.currentPlaybackTime + seconds
        if t >= 0 { c.currentPlaybackTime = t }
    }

    func setMuted(_ muted: Bool) {
        controller?.playbackVolume = muted ? 0 : 1
    }

    /// 截图：把当前画面渲染成图片（IJK 没有 VLC 那样的 snapshot 接口）
    func snapshot() -> Bool {
        guard container.bounds.width > 1, container.bounds.height > 1 else { return false }
        let renderer = UIGraphicsImageRenderer(bounds: container.bounds)
        let img = renderer.image { ctx in
            container.layer.render(in: ctx.cgContext)
        }
        return CaptureStore.shared.addShot(img) != nil
    }

    func retry() {
        guard let s = currentURL else { return }
        start(urlString: s, cacheMs: currentCache)
    }

    private var currentURL: String?
    private var currentCache: Int = 2000

    func rememberSource(url: String, cacheMs: Int) {
        currentURL = url
        currentCache = cacheMs
    }

    // MARK: 轮询

    private func startPolling() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        guard !stopped, let c = controller else { return }

        isPlaying = (c.playbackState == .playing)
        buffering = !c.loadState.contains(.playable)

        let len = c.duration
        if len > 0, abs(duration - len) > 0.3 {
            duration = len
            isLive = len <= 5
        }

        let cur = c.currentPlaybackTime
        if cur >= 0, abs(elapsed - cur) > 0.3 { elapsed = cur }
        if !isLive, duration > 0 {
            let frac = Float(min(1, max(0, cur / duration)))
            if abs(position - frac) > 0.004 { position = frac }
        }

        // 起播超时：12 秒还没进入播放且一直在缓冲 → 判定失败
        if !isPlaying, buffering {
            bufferingTicks += 1
            if bufferingTicks > 24 { failed = true }
        } else {
            bufferingTicks = 0
        }

        // 进展检测：只标记，不自动重连
        if cur > 0, abs(cur - lastProgress) < 0.01 {
            if Date().timeIntervalSince(lastProgressAt) > 6 { isStalled = true }
        } else {
            lastProgress = cur
            lastProgressAt = Date()
            isStalled = false
        }

        updateRate()
        logState()
    }

    /// 每秒记录一次真实状态，用于判断"没数据"还是"有数据没画面"
    private func logState() {
        guard let c = controller else { return }
        let now = Date()
        guard now.timeIntervalSince(lastLogAt) >= 2 else { return }
        lastLogAt = now
        let st = c.playbackState.rawValue
        let load = c.loadState.rawValue
        let cur = c.currentPlaybackTime
        let bytes = c.numberOfBytesTransferred
        VLCMonitor.shared.log("IJK 状态=\(st) load=\(load) 时间=\(String(format: "%.1f", cur))s"
            + " 字节=\(bytes / 1024)KB 缓冲进度=\(c.bufferingProgress)")
    }

    private func updateRate() {
        guard let c = controller else { return }
        let now = Date()
        let dt = now.timeIntervalSince(lastSample)
        guard dt >= 0.9 else { return }
        lastSample = now

        let cur = c.numberOfBytesTransferred
        if lastBytes > 0, cur >= lastBytes {
            let kbps = Double(cur - lastBytes) / dt / 1024.0
            bitrateText = String(format: "%.0f KB/s", kbps)
        }
        lastBytes = cur
    }

    private func activateAudioSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback,
                           options: [.allowAirPlay, .allowBluetoothHFP])
        try? s.setActive(true)
    }
}

struct IJKSurface: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

// MARK: - 播放页（FFmpeg 内核）

struct IJKPlayerView: View {
    let item: StreamItem

    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var engine = IJKEngine()

    @State private var showControls = true
    @State private var dragging = false
    @State private var dragValue: Float = 0
    @State private var muted = false
    @State private var toast: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            IJKSurface(view: engine.container).ignoresSafeArea()

            if engine.buffering && !engine.failed {
                ProgressView().tint(.white).scaleEffect(1.3).allowsHitTesting(false)
            }

            if engine.failed {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.white.opacity(0.8))
                    Text("FFmpeg 内核没有播起来")
                        .font(.footnote).foregroundStyle(.white.opacity(0.8))
                    Button("返回") { dismiss() }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 24).padding(.vertical, 11)
                        .background(Theme.accent, in: Capsule())
                        .foregroundStyle(.white)
                }
                .padding(30)
            }

            if engine.isStalled {
                VStack {
                    Spacer()
                    Button {
                        engine.retry()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold))
                            Text("画面卡住 · 重连").font(.footnote.weight(.semibold))
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .liquidCapsule()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .padding(.bottom, 96)
                }
            }

            if showControls { controls }

            if let t = toast { toastView(t) }
        }
        .statusBarHidden(true)
        .onAppear {
            ThumbnailProvider.shared.suspended = true
            store.stopTimers()
            let cache = UserDefaults.standard.object(forKey: "cachingMs") == nil
                ? 2000 : UserDefaults.standard.integer(forKey: "cachingMs")
            engine.rememberSource(url: item.url, cacheMs: cache)
            if !engine.start(urlString: item.url, cacheMs: cache) {
                toast = "地址不合法"
            }
        }
        .onDisappear {
            engine.shutdown()
            ThumbnailProvider.shared.suspended = false
            store.startTimers()
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .liquidCircle()
                }
                .accessibilityLabel("返回")

                Spacer(minLength: 0)

                HStack(spacing: 7) {
                    Text("FFmpeg")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.accent)
                    Text(engine.isLive ? "直播" : timeStr(engine.elapsed))
                        .font(.subheadline.weight(.medium)).monospacedDigit()
                    Image(systemName: "arrow.down").font(.system(size: 11, weight: .bold))
                    Text(engine.bitrateText).font(.subheadline.weight(.medium)).monospacedDigit()
                }
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 15).padding(.vertical, 9)
                .liquidCapsule()

                Spacer(minLength: 0)

                Button {
                    UIPasteboard.general.string = VLCMonitor.shared.combinedDump()
                    toast = "日志已复制"
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .liquidCircle()
                }
                .accessibilityLabel("复制日志")

                Button {
                    muted.toggle()
                    engine.setMuted(muted)
                } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .liquidCircle()
                }
                .accessibilityLabel(muted ? "取消静音" : "静音")
            }
            .padding(.horizontal, 16).padding(.top, 8)

            Spacer()

            VStack(spacing: 10) {
                if !engine.isLive && engine.duration > 0 {
                    HStack(spacing: 10) {
                        Text(timeStr(Double(dragging ? dragValue : engine.position) * engine.duration))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.55))
                        Slider(value: Binding(
                            get: { dragging ? dragValue : engine.position },
                            set: { v in
                                dragValue = v
                                if !dragging { engine.seek(toFraction: v) }
                            }
                        ), in: 0...1) { editing in
                            dragging = editing
                            if !editing { engine.seek(toFraction: dragValue) }
                        }
                        .tint(Theme.accent)
                        Text(timeStr(engine.duration))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.55))
                    }
                    .padding(.horizontal, 10)
                }

                HStack(spacing: 0) {
                    barButton("camera", label: "截图") {
                        toast = engine.snapshot() ? "已存入截图册" : "截图失败"
                    }
                    barButton("gobackward.10", label: "后退 10 秒") { engine.seek(by: -10) }
                    barButton(engine.isPlaying ? "pause.fill" : "play.fill",
                              label: engine.isPlaying ? "暂停" : "播放") { engine.togglePlay() }
                    barButton(muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                              label: muted ? "取消静音" : "静音") {
                        muted.toggle()
                        engine.setMuted(muted)
                    }
                    barButton("arrow.up.left.and.arrow.down.right", label: "全屏") { toggleFullscreen() }
                }
                .padding(.horizontal, 6).padding(.vertical, 6)
                .liquidCapsule()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, max(0, 38 - UIApplication.shared.bottomSafeInset))
        }
        .transition(.opacity)
    }

    private func barButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: Theme.iconBar, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .frame(maxWidth: .infinity).frame(height: 44)
        }
        .accessibilityLabel(label)
    }

    private func toggleFullscreen() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let landscape = scene.interfaceOrientation.isLandscape
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .portrait : .landscapeRight))
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .liquidCapsule()
                .padding(.bottom, 130)
        }
        .allowsHitTesting(false)
    }

    private func timeStr(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "00:00" }
        let t = Int(s)
        if t >= 3600 { return String(format: "%d:%02d:%02d", t/3600, (t%3600)/60, t%60) }
        return String(format: "%02d:%02d", t/60, t%60)
    }
}
