import SwiftUI
import MobileVLCKit
import AVKit
import AVFoundation
import Darwin

// MARK: - 画面填充

/// 画面填充。选项与取值照 VLC for iOS 的 AspectRatio.swift +
/// VLCPlaybackService.m 的 applyAspectRatio 实现。
enum FillMode: String, CaseIterable {
    case fit          // 默认：完整显示，留黑边
    case r4x3, r5x4, r16x9, r16x10, r221x100, r235x100, r239x100

    var title: String {
        switch self {
        case .fit: return "默认"
        case .r4x3: return "4:3"
        case .r5x4: return "5:4"
        case .r16x9: return "16:9"
        case .r16x10: return "16:10"
        case .r221x100: return "2.21:1"
        case .r235x100: return "2.35:1"
        case .r239x100: return "2.39:1"
        }
    }

    /// 传给 videoAspectRatio 的字符串（默认/填充屏幕传 nil）
    var aspectValue: String? {
        switch self {
        case .fit: return nil
        case .r4x3: return "4:3"
        case .r5x4: return "5:4"
        case .r16x9: return "16:9"
        case .r16x10: return "16:10"
        case .r221x100: return "221:100"
        case .r235x100: return "235:100"
        case .r239x100: return "239:100"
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
        // 只要 up 且非 loopback，IPv4/IPv6 都统计；ifa_data 为 nil 的跳过
        if (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
           let data = cur.pointee.ifa_data {
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            down &+= UInt64(d.ifi_ibytes)
        }
        ptr = cur.pointee.ifa_next
    }
    return down
}

// MARK: - 渲染层

final class VLCHostViewController: UIViewController {
    var onReady: ((UIView) -> Void)?
    private var ready = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !ready, view.bounds.width > 1, view.bounds.height > 1 else { return }
        ready = true
        onReady?(view)
    }
}

/// MobileVLCKit 3.7.5 没有 VLCDrawable / PiP 协议，
/// 所以渲染目标仍然是普通 UIView（player.drawable = view）。
struct VLCPlayerSurface: UIViewControllerRepresentable {
    let holder: PlayerHolder

    func makeUIViewController(context: Context) -> VLCHostViewController {
        let vc = VLCHostViewController()
        vc.onReady = { [weak holder] view in
            holder?.attachDrawable(to: view)
        }
        return vc
    }

    func updateUIViewController(_ vc: VLCHostViewController, context: Context) {}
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
    @State private var debugVerbose = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VLCPlayerSurface(holder: holder)
                .ignoresSafeArea()

            if holder.buffering && holder.errorText == nil {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.3)
                    .allowsHitTesting(false)
            }

            if let e = holder.errorText { errorView(e) }

            // 全屏点击层：任何状态都响应，负责显示/隐藏控制层。
            // 放在控制层下面，所以按钮优先拿到点击。
            if holder.errorText == nil {
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture { handleTap() }
            }

            if showControls && holder.errorText == nil {
                if locked { lockOnly } else { bars }
            }

            if holder.isStalled && holder.errorText == nil {
                VStack {
                    Spacer()
                    HStack(spacing: 14) {
                        Button {
                            holder.retryWithNextProfile()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("画面卡住 · 换档重试")
                                    .font(.footnote.weight(.semibold))
                            }
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .liquidCapsule()
                        }
                        .buttonStyle(.plain)

                        Button {
                            holder.retryWithDefaultProfile()
                        } label: {
                            Text("用默认档")
                                .font(.footnote.weight(.medium))
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .liquidCapsule()
                        }
                        .buttonStyle(.plain)
                    }
                    .foregroundStyle(.white)
                    .padding(.bottom, 96)
                }
            }

            if let t = toast { toastView(t) }
        }
        .statusBarHidden(true)
        .sheet(isPresented: $showDebug) { debugSheet }
        .onChange(of: holder.stallHint) { hint in
            if !hint.isEmpty { flash(hint) }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            // 播放期间不抓封面、不跑到线检测：避免抢同一条流的连接
            ThumbnailProvider.shared.suspended = true
            store.stopTimers()
            store.markPlayed(item)
            holder.start(urlString: item.url)
            holder.applyFill(fill)      // 按上次选的画面填充
            scheduleHide()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            ThumbnailProvider.shared.suspended = false
            store.startTimers()
            holder.detachDrawable()
            holder.shutdown()
            store.coverTick &+= 1
        }
    }

    // MARK: - 控制层

    private func handleTap() {
        withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
        if showControls { scheduleHide() }
    }

    private func toggleLock() {
        withAnimation(.easeInOut(duration: 0.2)) {
            locked.toggle()
            // 锁上立刻清屏，只留画面；解锁才把控制层叫回来
            showControls = !locked
        }
        if showControls { scheduleHide() }
    }

    /// 锁定时只露出左侧一个锁按钮
    private var lockOnly: some View {
        HStack {
            lockButton
            Spacer()
        }
        .padding(.leading, 18)
        .transition(.opacity)
    }

    private var bars: some View {
        ZStack(alignment: .leading) {
            VStack(spacing: 0) {
                topRow
                Spacer()
                bottomBar
            }
            // 锁按钮固定在左侧中间
            lockButton.padding(.leading, 18)
        }
        .transition(.opacity)
    }

    private var lockButton: some View {
        Button { toggleLock() } label: {
            Image(systemName: locked ? "lock.fill" : "lock.open")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(.black.opacity(0.45), in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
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
                if holder.profileLevel > 0 {
                    Text("档\(holder.profileLevel)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.accent)
                }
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
                        Button(m.title) {
                            fill = m
                            holder.applyFill(m)
                        }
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
                barButton("pip", label: "画中画") {
                    flash("当前内核版本不支持画中画")
                }
                barButton("arrow.up.left.and.arrow.down.right", label: "全屏") { toggleFullscreen() }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .liquidCapsule()
        }
        .padding(.horizontal, 16)
        // 参考 App 实测底栏距屏幕底 ≈ 38pt；这里按实际安全区反算，
        // 保证任何机型都落在同一位置（有 Home 条 34pt → 4pt 内边距）
        .padding(.bottom, max(0, 38 - UIApplication.shared.bottomSafeInset))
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
        录制方式：\(holder.recordMethod)
        录制结果：\(holder.recordResult.isEmpty ? "-" : holder.recordResult)
        录制文件：\(holder.recordingName)
        视频输出：\(holder.player.hasVideoOut ? "有" : "无")
        ffmpeg 库：\(String(cString: av_version_info()))
        播放档位：\(holder.profileLevel)（0默认 / 1关时钟同步 / 2不跳帧 / 3抗抖动 / 4关硬解 / 5保守）
        当前缓冲：\(UserDefaults.standard.object(forKey: "cachingMs") == nil ? 2000 : UserDefaults.standard.integer(forKey: "cachingMs")) ms
        后台录播：\(UserDefaults.standard.bool(forKey: "bgRecord") ? "开" : "关")
        画面填充：\(fill.title)
        播放倍速：\(rateLabel)
        流地址：\(item.url)

        —— 应用日志 ——
        \(VLCMonitor.shared.appTrace(24))

        —— 内核日志（最近 24 条）——
        \(VLCMonitor.shared.recentKernel(24))
        """
    }

    private var debugSheet: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("调试信息")
                            .font(.headline)
                            .foregroundStyle(Theme.textPrimary)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = VLCMonitor.shared.combinedDump()
                            flash("日志已复制到剪贴板")
                        } label: {
                            Toggle("详细", isOn: $debugVerbose)
                            .font(.footnote)
                            .tint(Theme.accent)
                            .labelsHidden()
                            .onChange(of: debugVerbose) { v in
                                VLCMonitor.shared.level = VLCLogLevel(rawValue: v ? 3 : 2)!
                            }
                        Text("复制日志")
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(Theme.accent, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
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
            flash("正在收尾…")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                flash(holder.recordResult.isEmpty ? "已停止录制" : holder.recordResult)
            }
        } else if holder.startRecording() {
            flash("开始录制…")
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
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let path = CaptureStore.shared.shotsDir
            .appendingPathComponent("shot_\(ms)_\(Int.random(in: 1000...9999)).jpg").path

        // 首帧刚出来时 vout 可能还没稳定，失败就再试一次
        // 宽高传 0 表示用视频原始尺寸，否则竖屏流会被压成 16:9
        if holder.player.hasVideoOut, VLCSaveSnapshotSafe(holder.player, path, 0, 0) {
            afterSnapshot(path)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                if VLCSaveSnapshotSafe(holder.player, path, 0, 0) {
                    afterSnapshot(path)
                } else {
                    flash("这个流不支持截图")
                }
            }
        }
    }

    private func afterSnapshot(_ path: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if FileManager.default.fileExists(atPath: path) {
                CaptureStore.shared.reload()
                flash("已存入截图册")
            } else {
                flash("这个流不支持截图")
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
        // 锁定时露出的只有锁按钮，2.5 秒就收回去；正常控制层留 5 秒
        let delay: Double = locked ? 2.5 : 5.0
        let t = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.3)) { showControls = false }
        }
        hideTask = t
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: t)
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
    @Published var recordMethod = "-"
    /// 停止录制后的结果说明（文件大小 / 失败原因），给界面提示用
    @Published var recordResult = ""

    private var pollTimer: Timer?
    private var backgroundPlayer: VLCMediaPlayer?
    private var drawableReady = false
    private var currentURL: String?
    private var recordURL: URL?
    private var lengthRead = false
    private var lengthTries = 0
    // 卡住检测：画面停住但内核还在跑时自动重连一次
    private var stableSince: Date?
    /// 最近一次收到 libvlc 时间回调的时刻。用它判断"画面还在动"，
    /// 比 isPlaying 可靠：卡住时 VLC 常常变成 buffering，isPlaying 是 false。
    private var lastTimeEvent: Date?
    private var pausedByUser = false
    private var stallRetries = 0
    @Published var stallHint = ""
    @Published var isStalled = false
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
        VLCMonitor.installOnce()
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

    /// 设画面比例。MobileVLCKit 3.7.5 只有 videoAspectRatio（char *），
    /// 没有 videoFitMode，所以「拉伸铺满」这类做不到，只提供比例选择。
    func applyFill(_ mode: FillMode) {
        VLCSetAspectRatio(player, mode.aspectValue)
    }

    /// 渲染目标就绪。
    /// 注意：不要在这里调 play()——这个回调来自 viewDidLayoutSubviews，
    /// 在布局过程中启动播放会让 vout 初始化和布局互相干扰。上一版就是这么卡住的。
    func attachDrawable(to container: UIView) {
        player.drawable = container
        drawableReady = true
    }

    func start(urlString: String) {
        // 直接开播。drawable 由 attachDrawable 负责，
        // 若比 play 晚到，attachDrawable 里会补挂一次。
        guard let u = URL(string: urlString) else {
            errorText = "地址不合法"
            buffering = false
            return
        }
        stopped = false
        lengthRead = false
        lengthTries = 0
        stableSince = Date()
        lastTimeEvent = Date()
        pausedByUser = false
        isStalled = false
        stallRetries = 0
        stallHint = ""
        // 注意：重连也用 start()，这里如果每次都 loadProfile，
        // 会把刚升上去的档位读回 0，导致"升档→重连→复位→再升档"的死循环。
        let isNewStream = (currentURL != urlString)
        currentURL = urlString
        if isNewStream {
            loadProfile(urlString)
            autoEscalations = 0
            lastAutoAt = nil
        }
        VLCMonitor.shared.log("开播 host=\(VLCMonitor.shared.masked(urlString)) 档位=\(profileLevel)")
        activateAudioSession()
        errorText = nil
        buffering = true
        position = 0
        duration = 0
        elapsed = 0
        isLive = true

        player.media = makeMedia(url: u)
        player.play()
    }

    /// 播放档位（卡住时自动逐档重试，对每个链接记住能用的那一档）：
    ///   0 默认
    ///   1 关时钟同步 + 不丢晚到帧（实测：picture is too late 的流）
    ///   2 上面 + 不跳帧 + 缓冲 +3s
    ///   3 上面 + 时钟抖动容忍 10s
    ///   4 上面 + 关硬件解码
    ///   5 最保守：软解 + 单线程 + 大缓冲
    /// 卡住时自动升档重试，并把对每个链接有效的档位记下来。
    @Published var profileLevel = 0
    private var stableLevel = 0

    // 前缀改成 pp2_：上一版按 URL 记下的档位一律作废，避免劣化配置被记住
    private func profileKey(_ s: String) -> String { "pp3_" + s.stableHash }

    private func loadProfile(_ s: String) {
        profileLevel = UserDefaults.standard.integer(forKey: profileKey(s))
    }

    private func saveProfile(_ s: String, level: Int) {
        UserDefaults.standard.set(level, forKey: profileKey(s))
    }

    private func makeMedia(url: URL) -> VLCMedia {
        let media = VLCMedia(url: url)

        let base = UserDefaults.standard.object(forKey: "cachingMs") == nil
            ? 2000 : UserDefaults.standard.integer(forKey: "cachingMs")

        // 档位依据实测日志排定：
        //  · 卡住的流持续输出 "picture is too late to be displayed (missing N ms)"，
        //    N 单调增长 → 视频时间戳始终落后主时钟，libvlc 丢帧 → 画面冻住。
        //  · 另一条原本能播的流，在我把默认解码从"软件"改成"自动(走 VideoToolbox)"
        //    之后开始只卡不回 → 默认必须回到软解，硬解单列为档位 4。
        switch profileLevel {
        case 0:
            // 实测两个"卡住"的流都在刷 "picture is too late"，
            // 所以默认就关时钟同步、不丢晚到帧，不用用户手动切档。
            media.addOption(":network-caching=\(base)")
            media.addOption(":live-caching=\(base)")
            media.addOption(":clock-synchro=0")
            media.addOption(":drop-late-frames=0")

        case 1:
            media.addOption(":network-caching=\(base)")
            media.addOption(":live-caching=\(base)")
            media.addOption(":clock-synchro=0")
            media.addOption(":drop-late-frames=0")

        case 2:
            media.addOption(":network-caching=\(base + 3000)")
            media.addOption(":live-caching=\(base + 3000)")
            media.addOption(":clock-synchro=0")
            media.addOption(":drop-late-frames=0")
            media.addOption(":skip-frames=0")

        case 3:
            media.addOption(":network-caching=\(base + 3000)")
            media.addOption(":live-caching=\(base + 3000)")
            media.addOption(":clock-synchro=0")
            media.addOption(":drop-late-frames=0")
            media.addOption(":skip-frames=0")
            media.addOption(":clock-jitter=10000")

        case 4:
            // 反过来试硬件解码（VT）
            media.addOption(":network-caching=\(base + 3000)")
            media.addOption(":live-caching=\(base + 3000)")
            media.addOption(":clock-synchro=0")
            media.addOption(":drop-late-frames=0")
            media.addOption(":avcodec-hw=any")

        default:
            // 最保守：软解 + 单线程 + 大缓冲
            media.addOption(":network-caching=\(base + 6000)")
            media.addOption(":live-caching=\(base + 6000)")
            media.addOption(":clock-synchro=0")
            media.addOption(":drop-late-frames=0")
            media.addOption(":avcodec-threads=1")
        }

        // 解码方式：默认软解（这是"一个正常一个卡"那版的配置）；
        // 档位 4 或用户显式打开「强制硬件解码」时才用 VT。
        let wantHW = UserDefaults.standard.bool(forKey: "forceHWDecode") || profileLevel == 4
        if wantHW {
            media.addOption(":avcodec-hw=any")
        } else {
            media.addOption(":avcodec-hw=none")
        }

        // 记录实际生效的参数，事后比对用
        VLCMonitor.shared.log("档位=\(profileLevel) 解码=\(wantHW ? "硬解" : "软解") 缓存=\(base)ms"
            + (profileLevel >= 1 ? " +关时钟同步 +不丢晚到帧" : "")
            + (profileLevel >= 2 ? " +不跳帧" : "")
            + (profileLevel >= 3 ? " +抗抖动" : ""))

        return media
    }

    private var restartPending = false
    private var autoEscalations = 0
    private var lastAutoAt: Date?

    func restart(urlString: String) {
        if restartPending { return }      // 防止连点叠加多次重连
        restartPending = true
        VLCMonitor.shared.log("重连（档位 \(profileLevel)）当前状态=\(player.state.rawValue)")
        // 重连前先把录制正常收尾，让 libvlc 把文件写完
        if isRecording {
            isRecording = false
            player.stopRecording()
        }
        player.stop()
        // 服务端对"刚断就重连"常常直接拒绝（Input/output error），
        // 给 1.5 秒让连接真正释放
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.restartPending = false
            guard !self.stopped else { return }
            self.start(urlString: urlString)
        }
    }

    func detachDrawable() {
        drawableReady = false
    }

    func shutdown() {
        restartPending = false
        // 顺序要紧：先让 libvlc 收尾录制，再停播放器
        if isRecording {
            isRecording = false
            player.stopRecording()
        }
        recordURL = nil
        recordingName = "-"
        stopped = true
        pollTimer?.invalidate()
        pollTimer = nil
        stopBackgroundKeepAlive()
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
            pausedByUser = true
        } else {
            player.play()
            isPlaying = true
            pausedByUser = false
            lastTimeEvent = Date()
        }
    }

    func seek(by seconds: Double) {
        guard !isLive else { return }
        // 3.7.5 没有 jumpWithOffset:，只能按绝对时间设置
        let ms = Double(player.time.intValue)
        player.time = VLCTime(int: Int32(max(0, ms + seconds * 1000)))
    }

    func seek(toFraction f: Float) {
        guard !isLive, duration > 0 else { return }
        player.time = VLCTime(int: Int32(Double(f) * duration * 1000))
    }

    // MARK: - 录制

    func startRecording() -> Bool {
        guard let s = currentURL, !isRecording, let u = URL(string: s) else { return false }
        let url = CaptureStore.shared.newRecordPath()
        recordURL = url
        recordingName = url.lastPathComponent
        recordResult = ""

        // 3.7.5 的 startRecordingAtPath 返回 BOOL（libvlc_media_player_record 的结果）
        if player.startRecording(atPath: url.path) {
            isRecording = true
            recordMethod = "内核录制"
            return true
        }

        // 内核不认（有些流 libvlc 的 record 变量不生效），回退到 sout 重载媒体
        let media = makeMedia(url: u)
        let escaped = url.path.replacingOccurrences(of: "\"", with: "\\\"")
        media.addOption(":sout=#duplicate{dst=display,dst=\"#std{mux=ts,dst=\(escaped),access=file}\"}")
        media.addOption(":sout-keep")
        player.media = media
        player.play()
        isRecording = true
        recordMethod = "sout 回退"
        return true
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        let finished = recordURL
        let method = recordMethod

        if method == "sout 回退" {
            // sout 是靠媒体选项挂上的，得重载媒体才能摘掉
            if let s = currentURL, let u = URL(string: s) {
                player.media = makeMedia(url: u)
                player.play()
            }
        } else {
            _ = player.stopRecording()   // libvlc_media_player_record(player, NO, nil)
        }

        recordURL = nil
        recordingName = "-"

        // 1.5 秒后看文件到底有没有内容，直接给结论，不靠猜
        if let f = finished {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                let bytes = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
                self?.recordResult = bytes > 1024
                    ? String(format: "已保存 %.1f MB", Double(bytes) / 1048576.0)
                    : "录制失败：\(method) 没有写出数据"
                CaptureStore.shared.reload()
            }
        }
    }

    // MARK: - 前后台

    @objc private func onBackground() {
        inBackground = true

        // VLC 官方 iOS 客户端用一路「静音假播放器」把进程钉在后台：
        //   VLCMediaPlayer(options: ["--demux=rawaud"]) + /dev/zero
        // 后台录播靠的就是这个，仅靠 AVAudioSession 不够。
        let keep = UserDefaults.standard.bool(forKey: "bgRecord") && isRecording
        if keep {
            activateAudioSession()
            startBackgroundKeepAlive()
        }

    }

    @objc private func onForeground() {
        inBackground = false
        activateAudioSession()
        stopBackgroundKeepAlive()
    }

    private func startBackgroundKeepAlive() {
        if backgroundPlayer == nil {
            let p = VLCMediaPlayer(options: ["--demux=rawaud"])
            p.media = VLCMedia(path: "/dev/zero")
            backgroundPlayer = p
        }
        backgroundPlayer?.play()
    }

    private func stopBackgroundKeepAlive() {
        backgroundPlayer?.stop()
        backgroundPlayer = nil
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

    private var lastLoggedState: VLCMediaPlayerState?

    private func sync() {
        guard !stopped else { return }
        let st = player.state
        if lastLoggedState != st {
            lastLoggedState = st
            VLCMonitor.shared.log("状态 → \(st.rawValue)（playing=\(player.isPlaying)）")
        }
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
        if cur >= 0, abs(elapsed - cur) > 0.3 {
            elapsed = cur
            // 只要时间在走就刷新"还活着"的时间戳，
            // 不依赖 mediaPlayerTimeChanged 回调是否送达，避免误判卡住
            lastTimeEvent = Date()
        }

        if !isLive, duration > 0 {
            let frac = Float(min(1, max(0, cur / duration)))
            if abs(position - frac) > 0.004 { position = frac }
        }

        watchForStall()
        autoEscalateOnLateFrames()
        markStableIfNeeded()
        updateRate()
    }

    /// 卡顿检测与自愈。
    ///
    /// 判断依据换成「libvlc 的时间回调有没有再来」：
    /// 画面卡住时 VLC 往往进入 buffering，isPlaying 会变成 false，
    /// 用 isPlaying 判断就永远不会触发（上一版就是这么失效的）。
    /// 注意：*不* 自动记住档位——上一版按 URL 记档位，把原本正常的流
    /// 记到了劣化配置上，结果反而永远卡。
    /// 卡住检测：只提示，**不自动重连**。
    /// 之前版本一检测到卡就自动升档重连，误判时会不停重连，
    /// 把本来能播的流也打断——所以改成用户点一下才切换。
    private func watchForStall() {
        guard let last = lastTimeEvent, !pausedByUser, !stopped else { return }
        let gap = Date().timeIntervalSince(last)
        let limit: Double = stableSince == nil ? 10 : 6
        if gap > limit {
            if !isStalled {
                isStalled = true
                VLCMonitor.shared.dumpToFile(tag: "stall")
                // 播放状态已经不在播（多半是连接断了），文案要区分开
                if player.state == .error || player.state == .stopped {
                    stallHint = "连接可能已断开"
                } else {
                    stallHint = "画面停住"
                }
            }
        } else if isStalled {
            isStalled = false
        }
    }

    /// 用户点「切换档位重试」时调用
    func retryWithNextProfile() {
        guard let s = currentURL else { return }
        if profileLevel < 5 { profileLevel += 1 }
        isStalled = false
        lastTimeEvent = Date()
        stableSince = nil
        restart(urlString: s)
    }

    /// 回到档位 0 重试（用户觉得当前档位更差时用）
    func retryWithDefaultProfile() {
        guard let s = currentURL else { return }
        profileLevel = 0
        isStalled = false
        lastTimeEvent = Date()
        stableSince = nil
        restart(urlString: s)
    }

    /// 只在日志明确出现 "picture is too late" 时才自动切档。
    /// 依据是实测日志：卡住的流会持续刷这条，且 missing 值不断增长。
    private func autoEscalateOnLateFrames() {
        let hits = VLCMonitor.shared.takeLateHits()
        if hits > 0 { VLCMonitor.shared.log("迟到帧日志 \(hits) 条") }
        guard profileLevel == 0, !pausedByUser, let s = currentURL else { return }
        guard hits >= 3 else { return }
        // 每次开播最多自动切一次；两次自动动作至少间隔 10 秒，避免连刷
        guard autoEscalations < 1 else { return }
        if let last = lastAutoAt, Date().timeIntervalSince(last) < 10 { return }
        autoEscalations += 1
        lastAutoAt = Date()

        profileLevel = 1        // 关时钟同步 + 不丢晚到帧
        isStalled = false
        lastTimeEvent = Date()
        stableSince = nil
        VLCMonitor.shared.log("自动切档：迟到帧 \(hits) 条 → 档位 1")
        stallHint = "检测到画面帧持续晚于时钟，已切到档位 1 重连"
        restart(urlString: s)
    }

    /// 稳过 15 秒 → 认为当前档位可用，下次这条流优先用它
    private func markStableIfNeeded() {
        guard let t0 = stableSince else { return }
        guard Date().timeIntervalSince(t0) > 15 else { return }
        guard let s = currentURL else { return }
        guard stableLevel != profileLevel else { return }
        stableLevel = profileLevel
        saveProfile(s, level: profileLevel)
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

    // 用显式 ObjC selector，避免 Swift 自动改名导致回调收不到
    /// VLCKit 在快照真正写好后会回调这里（VLCMediaPlayer.h 的 mediaPlayerSnapshot:）
    func mediaPlayerSnapshot(_ aNotification: Notification) {
        DispatchQueue.main.async {
            CaptureStore.shared.reload()
        }
    }

    func mediaPlayerStartedRecording(_ player: VLCMediaPlayer) {
        DispatchQueue.main.async {
            self.isRecording = true
        }
    }

    /// 3.7.5 的回调名是 recordingStoppedAtPath:（VLCMediaPlayer.h:180）
    func mediaPlayer(_ player: VLCMediaPlayer, recordingStoppedAtPath path: String) {
        DispatchQueue.main.async {
            self.isRecording = false
            CaptureStore.shared.reload()
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            let bytes = size
            self.recordResult = bytes > 1024
                ? String(format: "已保存 %.1f MB", Double(bytes) / 1048576.0)
                : "录制失败：没有写入数据"
        }
    }

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.sync() }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.lastTimeEvent = Date()
            let cur = Double(self.player.time.intValue) / 1000.0
            if cur >= 0, abs(self.elapsed - cur) > 0.3 { self.elapsed = cur }
        }
    }
}
