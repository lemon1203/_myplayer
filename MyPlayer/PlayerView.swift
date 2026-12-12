import SwiftUI
import MobileVLCKit
import AVKit
import Darwin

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

/// 读取系统网络接口的累计收发字节
func systemNetworkBytes() -> UInt64 {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return 0 }
    defer { freeifaddrs(ifaddr) }
    var down: UInt64 = 0
    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = ptr {
        let flags = Int32(cur.pointee.ifa_flags)
        if let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
           (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
           let data = cur.pointee.ifa_data {
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            down &+= UInt64(d.ifi_ibytes)
        }
        ptr = cur.pointee.ifa_next
    }
    return down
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
    @State private var toast: String?
    @State private var locked = false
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
        .sheet(isPresented: $showDebug) { debugSheet }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            store.markPlayed(item)
            holder.start(urlString: item.url)
            scheduleHide()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            holder.shutdown()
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
                .liquidCircle()
        }
        .accessibilityLabel(locked ? "解锁控制" : "锁定控制")
    }

    private var topRow: some View {
        HStack(spacing: 10) {
            circleButton("chevron.left", label: "返回") { dismiss() }

            Spacer(minLength: 0)

            HStack(spacing: 7) {
                if holder.isRecording {
                    Circle().fill(Theme.accent).frame(width: 6, height: 6)
                }
                Text(holder.isLive ? "直播" : timeStr(holder.elapsed))
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                Image(systemName: "arrow.down")
                    .font(.system(size: 11, weight: .bold))
                Text(holder.bitrateText)
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .liquidCapsule()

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
                Menu("画面填充（\(fill.title)）") {
                    ForEach(FillMode.allCases, id: \.self) { m in
                        Button(m.title) { fill = m }
                    }
                }
                Button(holder.isRecording ? "停止录制" : "开始录制") {
                    toggleRecord()
                }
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
                    .liquidCircle()
            }
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func circleButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .liquidCircle()
        }
        .accessibilityLabel(label)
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
                barButton(holder.isRecording ? "record.circle.fill" : "record.circle",
                          label: holder.isRecording ? "停止录制" : "录制") { toggleRecord() }
                barButton(holder.isPlaying ? "pause.fill" : "play.fill",
                          label: holder.isPlaying ? "暂停" : "播放") { holder.togglePlay() }
                barButton("pip", label: "画中画") { flash("当前播放内核不支持画中画") }
                barButton("arrow.up.left.and.arrow.down.right", label: "全屏") { toggleFullscreen() }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .liquidCapsule()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 26)
    }

    private func barButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: Theme.iconBar, weight: .medium))
                .foregroundStyle(holder.isRecording && symbol.hasPrefix("record")
                                 ? Theme.accent : .white.opacity(0.95))
                .frame(maxWidth: .infinity)
                .frame(height: 44)
        }
        .accessibilityLabel(label)
    }

    // MARK: - 调试

    private var debugText: String {
        """
        播放状态：\(holder.player.state.rawValue)
        已播时长：\(timeStr(holder.elapsed))
        总时长：\(holder.duration > 0 ? timeStr(holder.duration) : "直播流")
        是否直播：\(holder.isLive ? "是" : "否")
        正在录制：\(holder.isRecording ? "是" : "否")
        后台录播：\(UserDefaults.standard.bool(forKey: "bgRecord") ? "开" : "关")
        画面填充：\(fill.title)
        播放倍速：\(rateLabel)
        视频尺寸：\(Int(holder.player.videoSize.width)) × \(Int(holder.player.videoSize.height))
        录制文件：\(holder.recordingName)
        流地址：\(item.url)
        """
    }

    private var debugSheet: some View {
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
                .liquidCapsule()
                .padding(.bottom, 130)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    // MARK: - 动作

    private func toggleRecord() {
        if holder.isRecording {
            holder.stopRecording()
            flash("已停止录制，文件在「录像库」")
        } else if holder.startRecording() {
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
        let path = CaptureStore.shared.shotsDir
            .appendingPathComponent("shot_\(Int(Date().timeIntervalSince1970)).jpg").path
        // 走 ObjC 包装：saveVideoSnapshot 在没有视频输出时会抛 ObjC 异常，
        // Swift 接不住会直接闪退。
        guard VLCSaveSnapshotSafe(holder.player, path, 1280, 720) else {
            flash("画面未就绪，稍后再试")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if FileManager.default.fileExists(atPath: path) {
                CaptureStore.shared.reload()
                flash("已存入截图册")
            } else {
                flash("截图失败")
            }
        }
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation { toast = nil }
        }
    }

    private var rateLabel: String {
        rate == 1.0 ? "1x" : String(format: "%.2gx", rate)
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
    @Published var isRecording = false
    @Published var recordingName = "-"

    private var pollTimer: Timer?
    private var currentURL: String?
    private var recordURL: URL?
    private var lengthRead = false
    private var lengthTries = 0
    private var lastBytes: UInt64 = 0
    private var lastSample = Date()
    private var stopped = false
    private var inBackground = false
    private var sessionActive = false

    /// 全局活跃播放器数：矩阵里关掉一格时不能在还有别路在播的情况下
    /// 把整个 AVAudioSession 置成不活跃，否则其他几路会一起没声音。
    private static var activeSessions = 0

    override init() {
        super.init()
        player.delegate = self
        activateAudioSession()
        startPolling()

        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(onBackground),
                      name: UIApplication.didEnterBackgroundNotification, object: nil)
        c.addObserver(self, selector: #selector(onForeground),
                      name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 播放

    func start(urlString: String) {
        guard let u = URL(string: urlString) else {
            errorText = "地址不合法"
            buffering = false
            return
        }
        stopped = false
        lengthRead = false
        lengthTries = 0
        currentURL = urlString
        activateAudioSession()
        errorText = nil
        buffering = true
        position = 0
        duration = 0
        elapsed = 0
        isLive = true

        player.media = makeMedia(url: u, recordTo: nil)
        player.play()
        scheduleCoverCapture(for: urlString)
    }

    private func makeMedia(url: URL, recordTo path: String?) -> VLCMedia {
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=1000")
        media.addOption(":live-caching=1000")
        media.addOption(":clock-jitter=0")
        media.addOption(":clock-synchro=0")
        if UserDefaults.standard.bool(forKey: "forceHWDecode") {
            media.addOption(":avcodec-hw=any")
        } else {
            media.addOption(":avcodec-hw=none")
        }
        if let path = path {
            // 格式取自 VLCKit 官方 Sources/sout/VLCStreamOutput.m：
            //   非转码时内层是 #std{...}，且 dst 的值必须加引号，
            //   否则 libvlc 的 sout 解析器会静默失败（录不出文件）。
            let escaped = path.replacingOccurrences(of: "\"", with: "\\\"")
            let sout = "#duplicate{dst=display,dst=\"#std{mux=ts,dst=\(escaped),access=file}\"}"
            media.addOption(":sout=\(sout)")
            media.addOption(":sout-keep")
        }
        return media
    }

    private func scheduleCoverCapture(for urlString: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, !self.stopped, self.player.isPlaying else { return }
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let coverDir = dir.appendingPathComponent("covers")
            try? FileManager.default.createDirectory(at: coverDir, withIntermediateDirectories: true)
            let path = coverDir.appendingPathComponent(urlString.stableHash + ".jpg").path
            if FileManager.default.fileExists(atPath: path) { return }
            // 已经在播了，直接从当前播放器抓，省掉一次重复拉流
            if !VLCSaveSnapshotSafe(self.player, path, 640, 360) {
                CoverProbe.shared.enqueue(urlString)
            }
        }
    }

    func restart(urlString: String) {
        // 重连会丢掉 sout，录制状态也要跟着清掉，不然界面还在显示"录制中"
        if isRecording {
            isRecording = false
            recordURL = nil
            recordingName = "-"
        }
        player.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !self.stopped else { return }
            self.start(urlString: urlString)
        }
    }

    func shutdown() {
        // 顺序要紧：先停录制（不重新开播），再停播放器
        if isRecording {
            isRecording = false
            recordURL = nil
            recordingName = "-"
        }
        stopped = true
        pollTimer?.invalidate()
        pollTimer = nil
        player.stop()
        deactivateAudioSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            CaptureStore.shared.reload()
        }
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

    // MARK: - 录制

    func startRecording() -> Bool {
        guard let s = currentURL, let u = URL(string: s), !isRecording else { return false }
        let url = CaptureStore.shared.newRecordPath()
        recordURL = url
        recordingName = url.lastPathComponent
        isRecording = true

        // 挂 sout 需要重载媒体
        player.media = makeMedia(url: u, recordTo: url.path)
        player.play()
        return true
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        recordURL = nil
        recordingName = "-"
        // 停 sout 也要重载
        if let s = currentURL {
            player.media = makeMedia(url: URL(string: s) ?? URL(string: "about:blank")!, recordTo: nil)
            player.play()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            CaptureStore.shared.reload()
        }
    }

    // MARK: - 前后台

    @objc private func onBackground() {
        inBackground = true
        // 后台只在「后台录播」开启且正在录制时保留会话；
        // 否则让系统正常挂起，省电。
        let keep = UserDefaults.standard.bool(forKey: "bgRecord") && isRecording
        if keep {
            activateAudioSession()
        }
    }

    @objc private func onForeground() {
        inBackground = false
        activateAudioSession()
    }

    // MARK: - 状态同步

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
            let len = Double(player.media?.length.intValue ?? 0) / 1000.0
            if len > 0 {
                lengthRead = true
                duration = len
                isLive = len <= 5
            } else {
                // length 还没算出来就继续等；等 30 秒仍为 0 才认定是直播。
                // 否则点播流会被永久判成直播，进度条永远不出现。
                lengthTries += 1
                if lengthTries > 30 {
                    lengthRead = true
                    isLive = true
                }
            }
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
        guard dt >= 0.9 else { return }
        lastSample = now
        let cur = systemNetworkBytes()
        if lastBytes > 0, cur >= lastBytes {
            let kbps = Double(cur - lastBytes) / dt / 1024.0
            bitrateText = String(format: "%.0f KB/s", kbps)
        }
        lastBytes = cur
    }

    // MARK: - 音频会话

    func activateAudioSession() {
        if !sessionActive {
            sessionActive = true
            PlayerHolder.activeSessions += 1
        }
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback,
                           options: [.allowAirPlay, .allowBluetoothHFP])
        try? s.setActive(true)
    }

    func deactivateAudioSession() {
        if sessionActive {
            sessionActive = false
            PlayerHolder.activeSessions = max(0, PlayerHolder.activeSessions - 1)
        }
        // 还有别的播放器活着就保持会话，别把它们的音频也断了
        guard PlayerHolder.activeSessions == 0 else { return }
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
