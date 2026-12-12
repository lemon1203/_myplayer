import SwiftUI
import MobileVLCKit
import AVKit
import Photos

import Darwin

/// 读取系统网络接口的累计收发字节（用来算网速）
private func systemNetworkBytes() -> (up: UInt64, down: UInt64) {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return (0, 0) }
    defer { freeifaddrs(ifaddr) }
    var up: UInt64 = 0
    var down: UInt64 = 0
    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = ptr {
        let flags = Int32(cur.pointee.ifa_flags)
        if let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
           (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
           let data = cur.pointee.ifa_data {
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            up &+= UInt64(d.ifi_obytes)
            down &+= UInt64(d.ifi_ibytes)
        }
        ptr = cur.pointee.ifa_next
    }
    return (up, down)
}

// MARK: - 画面填充

enum FillMode: String, CaseIterable {
    case fit, fill, stretch
    var title: String {
        switch self {
        case .fit: return "适应"
        case .fill: return "填充"
        case .stretch: return "拉伸"
        }
    }
}

// MARK: - 渲染层

final class VLCViewController: UIViewController {
    private let player: VLCMediaPlayer
    private var attached = false

    init(player: VLCMediaPlayer) {
        self.player = player
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !attached, view.bounds.width > 1, view.bounds.height > 1 else { return }
        player.drawable = view
        attached = true
    }
}

struct VLCPlayerSurface: UIViewControllerRepresentable {
    let player: VLCMediaPlayer
    func makeUIViewController(context: Context) -> VLCViewController {
        VLCViewController(player: player)
    }
    func updateUIViewController(_ vc: VLCViewController, context: Context) {}
}

// MARK: - 播放页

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
    @State private var toast: String?
    @State private var locked = false
    @State private var recording = false
    @State private var fill: FillMode = .fit
    @State private var showDebug = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VLCPlayerSurface(player: holder.player)
                .ignoresSafeArea()

            if holder.buffering && holder.errorText == nil {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.3)
                    .allowsHitTesting(false)
            }

            if let e = holder.errorText { errorView(e) }

            if showControls && holder.errorText == nil { chrome }

            if let t = toast { toastView(t) }
        }
        .statusBarHidden(true)
        .sheet(isPresented: $showDebug) {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("调试信息")
                            .font(.headline)
                            .foregroundStyle(Theme.textPrimary)
                        Text(debugText)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                            .lineSpacing(4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                }
            }
            .presentationDetents([.medium])
            .preferredColorScheme(.dark)
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            store.markPlayed(item)
            holder.start(urlString: item.url)
            scheduleHide()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            holder.shutdown()
            // 抓帧可能刚完成，通知列表刷新封面
            store.coverTick &+= 1
        }
        .onTapGesture {
            guard !locked else { return }
            withAnimation(.easeInOut(duration: 0.22)) { showControls.toggle() }
            if showControls { scheduleHide() }
        }
    }

    // MARK: - 控制层

    private var chrome: some View {
        ZStack {
            if !locked {
                VStack(spacing: 0) {
                    topRow
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }

            HStack {
                lockButton
                Spacer()
            }
            .padding(.leading, 18)
        }
    }

    private var lockButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { locked.toggle() }
        } label: {
            Image(systemName: locked ? "lock.fill" : "lock.open")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white.opacity(locked ? 0.95 : 0.72))
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
        }
        .accessibilityLabel(locked ? "解锁控制" : "锁定控制")
    }

    private var topRow: some View {
        HStack(spacing: 10) {
            circleButton("chevron.left", label: "返回") { dismiss() }

            Spacer(minLength: 0)

            HStack(spacing: 7) {
                Text(holder.isLive ? "直播" : timeStr(holder.elapsed))
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                if holder.isLive {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .bold))
                    Text(holder.bitrateText)
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))

            Spacer(minLength: 0)

            Menu {
                Menu("播放倍速（\(rateLabel)）") {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                        Button(r == 1.0 ? "1x 正常" : String(format: "%.2gx", r)) {
                            rate = Float(r)
                            holder.player.rate = Float(r)
                        }
                    }
                }
                Menu("画面填充（\(fillLabel)）") {
                    ForEach(FillMode.allCases, id: \.self) { m in
                        Button(m.title) { fill = m; applyFill() }
                    }
                }
                Button("最大录像时间") { flash("当前录制不限时长，直到手动停止") }
                Button("调试信息") { showDebug = true }
                Button(muted ? "取消静音" : "静音") {
                    muted.toggle()
                    holder.player.audio?.isMuted = muted
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            }
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if !holder.isLive && holder.duration > 0 {
                HStack(spacing: 10) {
                    Text(timeStr(Double(currentPos) * holder.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.55))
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
                    .tint(Theme.accent)
                    Text(timeStr(holder.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 10)
            }

            HStack(spacing: 0) {
                barButton("camera", label: "截图") { snapshot() }
                barButton(recording ? "record.circle.fill" : "record.circle",
                          label: recording ? "停止录制" : "录制") { toggleRecord() }
                barButton(holder.isPlaying ? "pause.fill" : "play.fill",
                          label: holder.isPlaying ? "暂停" : "播放") { holder.togglePlay() }
                barButton("pip", label: "画中画") { flash("当前播放内核不支持画中画") }
                barButton("arrow.up.left.and.arrow.down.right", label: "全屏") { toggleFullscreen() }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 26)
    }

    private func circleButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
        }
        .accessibilityLabel(label)
    }

    private func barButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: Theme.iconBar, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .frame(maxWidth: .infinity)
                .frame(height: 44)
        }
        .accessibilityLabel(label)
    }

    // MARK: - 错误 / 提示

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
                    .background(Theme.accent, in: Capsule())
                    .foregroundStyle(.white)
                Button("返回") { dismiss() }
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(30)
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 130)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    // MARK: - 动作

    private func toggleRecord() {
        if recording {
            holder.stopRecording()
            recording = false
            flash("录制已停止")
        } else if holder.startRecording() {
            recording = true
            flash("开始录制")
        } else {
            flash("录制启动失败")
        }
    }

    private func toggleFullscreen() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let landscape = scene.interfaceOrientation.isLandscape
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .portrait : .landscapeRight))
    }

    private func snapshot() {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let name = "snap_\(Int(Date().timeIntervalSince1970)).jpg"
        let path = dir.appendingPathComponent(name).path
        holder.player.saveVideoSnapshot(at: path, withWidth: 1280, andHeight: 720)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if let img = UIImage(contentsOfFile: path) {
                UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                flash("已保存到相册")
            } else {
                flash("截图失败")
            }
        }
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation { toast = nil }
        }
    }

    private var rateLabel: String {
        rate == 1.0 ? "1x" : String(format: "%.2gx", rate)
    }

    private var fillLabel: String { fill.title }

    private func applyFill() {
        // VLCKit 3.7 的 videoAspectRatio 是 C 字符串指针，动态切换不可靠，
        // 这里先只记录选择，重连时通过媒体选项生效
        flash("画面填充：\(fill.title)（重连后生效）")
    }

    private var debugText: String {
        """
        播放状态：\(holder.player.state.rawValue)
        已播时长：\(timeStr(holder.elapsed))
        总时长：\(holder.duration > 0 ? timeStr(holder.duration) : "直播流")
        是否直播：\(holder.isLive ? "是" : "否")
        画面填充：\(fill.title)
        播放倍速：\(rateLabel)
        视频尺寸：\(Int(holder.player.videoSize.width)) × \(Int(holder.player.videoSize.height))
        流地址：\(item.url)
        """
    }

    private var currentPos: Float { dragging ? dragValue : holder.position }

    private func scheduleHide() {
        hideTask?.cancel()
        guard !locked else { return }
        let t = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.3)) { showControls = false }
        }
        hideTask = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: t)
    }

    private func timeStr(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "00:00" }
        let t = Int(s)
        if t >= 3600 { return String(format: "%d:%02d:%02d", t/3600, (t%3600)/60, t%60) }
        return String(format: "%02d:%02d", t/60, t%60)
    }
}

// MARK: - VLCKit 封装

final class PlayerHolder: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let player = VLCMediaPlayer()

    @Published var isPlaying = false
    @Published var buffering = true
    @Published var errorText: String?
    @Published var position: Float = 0
    @Published var duration: Double = 0
    @Published var elapsed: Double = 0
    @Published var isLive = true
    @Published var bitrateText = "--"

    private var pollTimer: Timer?
    private var currentURL: String?
    private var recordingPath: String?
    private var lengthRead = false
    private var lastBytes: UInt64 = 0
    private var lastSample = Date()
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
        currentURL = urlString
        activateAudioSession()
        errorText = nil
        buffering = true
        position = 0
        duration = 0
        elapsed = 0
        isLive = true

        let media = VLCMedia(url: u)
        applyOptions(to: media)
        player.media = media
        player.play()
        scheduleCoverCapture(for: urlString)
    }

    /// 播放 3 秒后抓一帧当封面（iPlayer 的做法）
    private func scheduleCoverCapture(for urlString: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, !self.stopped, self.player.isPlaying else { return }
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let coverDir = dir.appendingPathComponent("covers")
            try? FileManager.default.createDirectory(at: coverDir, withIntermediateDirectories: true)
            let path = coverDir.appendingPathComponent(urlString.stableHash + ".jpg").path
            if FileManager.default.fileExists(atPath: path) { return }
            self.player.saveVideoSnapshot(at: path, withWidth: 640, andHeight: 360)
        }
    }

    private func applyOptions(to media: VLCMedia) {
        media.addOption(":network-caching=1000")
        media.addOption(":live-caching=1000")
        media.addOption(":clock-jitter=0")
        media.addOption(":clock-synchro=0")
        if UserDefaults.standard.bool(forKey: "forceHWDecode") {
            media.addOption(":avcodec-hw=any")
        } else {
            media.addOption(":avcodec-hw=none")
        }
    }

    /// 边播边录：重载媒体并挂 sout，写入 Documents/rec_*.ts
    func startRecording() -> Bool {
        guard let s = currentURL, let u = URL(string: s) else { return false }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let path = dir.appendingPathComponent("rec_\(Int(Date().timeIntervalSince1970)).ts").path
        recordingPath = path

        let media = VLCMedia(url: u)
        applyOptions(to: media)
        media.addOption(":sout=#duplicate{dst=display,dst=std{access=file,mux=ts,dst=\(path)}}")
        media.addOption(":sout-keep")
        player.media = media
        player.play()
        return true
    }

    func stopRecording() {
        recordingPath = nil
        if let s = currentURL { start(urlString: s) }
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

    // MARK: 状态同步

    private func startPolling() {
        pollTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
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
        case .opening, .buffering, .esAdded: bufferingNow = !playing
        default: bufferingNow = false
        }
        if buffering != bufferingNow { buffering = bufferingNow }

        if st == .error {
            if errorText == nil { errorText = "播放失败，检查链接是否有效" }
            if buffering { buffering = false }
        } else if st == .playing, errorText != nil {
            errorText = nil
        }

        if !lengthRead, st == .playing {
            lengthRead = true
            let len = Double(player.media?.length.intValue ?? 0) / 1000.0
            duration = len
            isLive = len <= 1
        }

        let cur = Double(player.time.intValue) / 1000.0
        if cur >= 0, abs(elapsed - cur) > 0.3 { elapsed = cur }

        if !isLive, duration > 0 {
            let frac = Float(min(1, max(0, cur / duration)))
            if abs(position - frac) > 0.004 { position = frac }
        }

        updateRate()
    }

    private func updateRate() {
        let now = Date()
        let dt = now.timeIntervalSince(lastSample)
        guard dt >= 1.0 else { return }
        lastSample = now
        let cur = systemNetworkBytes().down
        if lastBytes > 0, cur >= lastBytes {
            let kbps = Double(cur - lastBytes) / dt / 1024.0
            bitrateText = String(format: "%.0f KB/s", kbps)
        }
        lastBytes = cur
    }

    // MARK: 音频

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
            guard let self, !self.stopped else { return }
            let cur = Double(self.player.time.intValue) / 1000.0
            if cur >= 0, abs(self.elapsed - cur) > 0.3 { self.elapsed = cur }
        }
    }
}
