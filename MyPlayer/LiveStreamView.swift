import SwiftUI
import AVFoundation
import AVKit
import UIKit

/// 原生内核播放页。
/// 布局严格按 iPlayer 参考截图：
///   顶栏：返回圆钮 · 胶囊(时间 ↓ 网速) · ⋯ 圆钮
///   左中：锁圆钮；条目 ≥2 时其下出现「播放列表」圆钮
///   底栏：胶囊条内 5 个图标 —— 截图 · 录制 · 播放/暂停 · 画中画 · 全屏
/// 播放列表：底部抽屉，两列大卡片（封面 + 绿点 + 平台 + 名称）

/// 把 LivePlayer 包成 SwiftUI 可观察对象（重写播放页时被覆盖，这里补回）
final class LivePlayerController: ObservableObject {
    let player: LivePlayer
    /// 矩阵进入单播时传入专用显示层；nil 表示用 player 自带 displayView
    var displayOverride: UIView?

    @Published var stateName: String = "idle"
    @Published var detail: String?
    @Published var fps: Double = 0
    @Published var bytes: Int = 0
    @Published var speed: Double = 0
    @Published var isPlaying: Bool = false

    init(player: LivePlayer = LivePlayer()) {
        self.player = player
        player.onState = { [weak self] s, d in
            DispatchQueue.main.async {
                self?.stateName = s.rawValue
                self?.detail = d
            }
        }
        player.onStats = { [weak self] f, b in
            DispatchQueue.main.async {
                self?.fps = f
                self?.bytes = b
            }
        }
        player.onSpeed = { [weak self] kb in
            DispatchQueue.main.async { self?.speed = kb }
        }
        player.onPlaying = { [weak self] p in
            DispatchQueue.main.async { self?.isPlaying = p }
        }
    }

    var displayView: UIView { displayOverride ?? player.displayView }

    func start(_ url: String) {
        guard let u = URL(string: url) else {
            detail = "地址不合法"
            stateName = "failed"
            return
        }
        player.start(url: u)
        isPlaying = true
    }

    func togglePlay() {
        player.togglePlay()
        isPlaying = !player.paused
    }

    func stop() { player.stop() }
}

struct LiveStreamView: View {
    let item: StreamItem
    @State private var current: StreamItem

    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ctl: LivePlayerController
    private let adopted: Bool

    @State private var gesturesOn = true      // 锁图标控制的是"手势是否生效"
    @State private var showDebug = false
    @State private var showSwitchConfirm = false
    @State private var pendingSwitch: StreamItem?
    @State private var showPlaylist = false
    @State private var showMenu = false
    @State private var toast: String?
    @State private var hint: String?

    @State private var recording = false
    @State private var recordStartedAt: Date?
    @State private var muted = false
    @State private var volume: Float = 1
    @State private var fillMode = 0

    /// 播放中控件自动隐藏：点屏幕切换，无操作 5 秒后淡出（对齐 iPlayer）
    @State private var controlsVisible = true
    private let controlsHideDelay: TimeInterval = 5
    @State private var hideControlsTask: DispatchWorkItem?

    init(item: StreamItem, adopting player: LivePlayer? = nil, displayOverride: UIView? = nil) {
        self.item = item
        self.adopted = (player != nil)
        _current = State(initialValue: item)
        let controller = LivePlayerController(player: player ?? LivePlayer())
        controller.displayOverride = displayOverride
        _ctl = StateObject(wrappedValue: controller)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            LiveSurface(view: ctl.displayView).ignoresSafeArea()

            if ctl.stateName == "connecting" {
                ProgressView().tint(.white).scaleEffect(1.2).allowsHitTesting(false)
            }

            if ctl.stateName == "failed" || ctl.stateName == "closed" {
                errorOverlay
            }

            // 点屏幕切换控件显隐（放在控件之下，不拦它们的点击）
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { toggleControls() }

            // 顶栏
            if controlsVisible {
                VStack {
                    topBar
                    Spacer()
                }
                .transition(.opacity)
            }

            // 左侧锁 / 播放列表
            if controlsVisible {
                VStack(spacing: 10) {
                    Spacer()
                    HStack(spacing: 10) {
                        VStack(spacing: 10) {
                            circleButton(gesturesOn ? "lock.open" : "lock.fill",
                                         label: gesturesOn ? "禁用手势" : "启用手势") {
                                gesturesOn.toggle()
                                toast = gesturesOn ? "控制手势已启用" : "控制手势已禁用"
                            }
                            if store.items.count > 1 {
                                circleButton("list.bullet.rectangle", label: "播放列表") {
                                    showPlaylist = true
                                }
                            }
                        }
                        Spacer()
                    }
                    .padding(.leading, 16)
                    Spacer()
                }
                .allowsHitTesting(true)
                .transition(.opacity)
            }

            // 底部控制条
            if controlsVisible {
                VStack {
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }

            if showMenu {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { showMenu = false }

                VStack {
                    HStack {
                        Spacer()
                        moreMenuPanel
                    }
                    Spacer()
                }
                .padding(.top, 56)
                .padding(.trailing, 14)
            }

            if showDebug { debugPanel }

            if let h = hint { hintView(h) }
            if let t = toast { toastView(t) }
        }
        .statusBarHidden(true)
        .sheet(isPresented: $showPlaylist) { playlistSheet }
        .alert("切换播放流将结束并保存当前的录像。是否继续？",
               isPresented: $showSwitchConfirm) {
            Button("继续") {
                if let it = pendingSwitch {
                    if recording {
                        ctl.player.stopRecording()
                        recording = false
                        recordStartedAt = nil
                    }
                    performSwitch(to: it)
                }
                pendingSwitch = nil
            }
            Button("取消", role: .cancel) {
                pendingSwitch = nil
            }
        }

        .onAppear {
            // 「自动更新封面」开启、且这条流没有自定义封面时，才允许抓首帧
            let d = UserDefaults.standard
            let auto = d.object(forKey: "autoUpdateCover") == nil
                ? true : d.bool(forKey: "autoUpdateCover")
            let hasCustom = (current.coverImage?.isEmpty == false)
            ctl.player.allowCoverCapture = auto && !hasCustom

            if !adopted { ctl.start(current.url) }
            else {
                ctl.isPlaying = !ctl.player.paused
                recording = ctl.player.isRecordingNow      // 矩阵格子若已在录，按钮要显示红点
            }
            ctl.player.enableNowPlaying(title: current.displayName)
            AppLog.shared.log("原生内核开播 \(current.url.stableHash)")
            controlsVisible = true
            scheduleControlsHide()
        }
        .onDisappear {
            hideControlsTask?.cancel()
            hideControlsTask = nil
            ctl.player.disableNowPlaying()
            if recording { ctl.player.stopRecording() }
            // 从矩阵"领养"的播放器：返回矩阵时不能停，那格还要继续播
            guard !adopted else {
                // displayView 从单播页移回矩阵格，layer 内容会被清空，flush 一次让它重新接收帧
                DispatchQueue.main.async {
                    if let layer = ctl.player.displayView.layer as? AVSampleBufferDisplayLayer {
                        layer.flush()
                    }
                }
                AppLog.shared.log("矩阵格子返回：保留该格播放并重置显示层")
                return
            }
            let exitPiP = UserDefaults.standard.object(forKey: "exitAutoPiP") == nil
                ? false : UserDefaults.standard.bool(forKey: "exitAutoPiP")
            if exitPiP { ctl.player.startPictureInPicture() }

            ctl.stop()
        }
        .onChange(of: showMenu) { _ in
            if showMenu { hideControlsTask?.cancel() }
            else { scheduleControlsHide() }
        }
        .onChange(of: showDebug) { _ in
            if showDebug { hideControlsTask?.cancel() }
            else { scheduleControlsHide() }
        }
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { v in
                    guard gesturesOn else {
                        hint = "控制手势已禁用"
                        flashHint()
                        return
                    }

                    let horizontal = abs(v.translation.width) > abs(v.translation.height)

                    if horizontal {
                        // 全区左右滑动 · 调节进度（直播流没有进度可调）
                        if ctl.player.isLiveStream {
                            hint = "直播不支持进度调节"
                        } else {
                            let seconds = Double(v.translation.width / 30)
                            ctl.player.seekBy(seconds)
                            hint = String(format: "%+.0f 秒", seconds)
                        }
                    } else {
                        let delta = Float(-v.translation.height / 200.0)
                        if v.startLocation.x > UIScreen.main.bounds.width / 2 {
                            volume = min(1, max(0, volume + delta))
                            muted = volume <= 0
                            ctl.player.setVolume(muted ? 0 : volume)
                            hint = "音量 \(Int(volume * 100))%"
                        } else {
                            let cur = UIScreen.main.brightness
                            UIScreen.main.brightness = min(1, max(0.02, cur + CGFloat(delta)))
                            hint = "亮度 \(Int(UIScreen.main.brightness * 100))%"
                        }
                    }
                    flashHint()
                }
        )
    }

    // MARK: 顶栏

    private var topBar: some View {
        HStack(spacing: 12) {
            circleButton("chevron.backward", label: "返回") { dismiss() }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Text(timeText)
                    .font(.system(size: 15, weight: .medium))
                    .monospacedDigit()
                Image(systemName: "arrow.down")
                    .font(.system(size: 11, weight: .bold))
                Text(String(format: "%.0f KB/s", ctl.speed))
                    .font(.system(size: 15, weight: .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18).padding(.vertical, 8)
            .liquidCapsule()

            Spacer(minLength: 0)

            circleButton("ellipsis", label: "更多") { showMenu = true }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)

    }

    private var timeText: String {
        let s = Int(ctl.player.elapsedSeconds)
        if ctl.player.isLiveStream {
            return String(format: "%02d:%02d", s / 60, s % 60)
        }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    // MARK: 底栏（5 个图标，顺序固定）

    private var bottomBar: some View {
        HStack(spacing: 0) {
            iconButton("camera", label: "截图") {
                toast = ctl.player.captureSnapshot() ? "已存入截图册" : "截图失败"
            }
            iconButton(recording ? "record.circle.fill" : "smallcircle.filled.circle",
                       label: recording ? "停止录制" : "录制",
                       tint: recording ? Color(red: 1.0, green: 0.24, blue: 0.42) : .white) {
                toggleRecord()
            }
            iconButton(ctl.isPlaying ? "pause" : "play.fill", label: ctl.isPlaying ? "暂停" : "播放") {
                ctl.togglePlay()
            }
            iconButton("pip.enter", label: "画中画") {
                ctl.player.startPictureInPicture()
                toast = ctl.player.pipSupported ? "已请求画中画" : "设备不支持画中画"
            }
            iconButton("iphone.landscape", label: "全屏") {
                toggleFullscreen()
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .liquidCapsule()
        .padding(.horizontal, Theme.hPad)
        .padding(.bottom, 6)
    }

    // MARK: 更多菜单



    private var fillName: String {
        fillMode == 0 ? "适应" : (fillMode == 1 ? "填充" : "拉伸")
    }


    // MARK: ⋯ 菜单（照截图：播放倍速 / 画面填充 / 最大录像时间 / 调试信息）

    @AppStorage("maxRecordSeconds") private var maxRecordSeconds: Int = 0
    @State private var rateLabel: String = "1x"

    private var moreMenuPanel: some View {
        VStack(spacing: 0) {
            if ctl.player.isLiveStream {
                menuRow("播放倍速（直播不可用）", "gauge.with.needle", chevron: false)
                    .opacity(0.4)
                    .allowsHitTesting(false)
            } else {
                Menu {
                    Button("1x") { rateLabel = "1x"; ctl.player.setRate(1) }
                    Button("1.25x") { rateLabel = "1.25x"; ctl.player.setRate(1.25) }
                    Button("1.5x") { rateLabel = "1.5x"; ctl.player.setRate(1.5) }
                    Button("2x") { rateLabel = "2x"; ctl.player.setRate(2) }
                } label: {
                    menuRow("播放倍速（\(rateLabel)）", "gauge.with.needle", chevron: true)
                }
            }

            Divider().opacity(0.15)

            Menu {
                Button("适应") { setFill(0) }
                Button("填充") { setFill(1) }
                Button("拉伸") { setFill(2) }
            } label: {
                menuRow("画面填充（\(fillName)）", "rectangle.arrowtriangle.2.inward", chevron: true)
            }

            Divider().opacity(0.15)

            Menu {
                Button("不限") { maxRecordSeconds = 0 }
                Button("每 5 分钟分段") { maxRecordSeconds = 300 }
                Button("每 10 分钟分段") { maxRecordSeconds = 600 }
                Button("每 30 分钟分段") { maxRecordSeconds = 1800 }
                Button("每 60 分钟分段") { maxRecordSeconds = 3600 }
            } label: {
                menuRow(maxRecordSeconds == 0 ? "最大录像时间（不限）"
                        : "最大录像时间（每 \(maxRecordSeconds / 60) 分分段）",
                        "clock.arrow.circlepath", chevron: false)
            }

            Divider().opacity(0.15)

            Button {
                showDebug.toggle()
                showMenu = false
            } label: {
                menuRow("调试信息", "waveform.path.ecg", chevron: false)
            }
        }
        .frame(width: 240)
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Theme.cardStroke, lineWidth: 0.5)
        )
    }

    private func menuRow(_ title: String, _ symbol: String, chevron: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .regular))
                .frame(width: 22)
            Text(title).font(.system(size: 15))
            Spacer(minLength: 0)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .opacity(0.55)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(height: 46)
        .contentShape(Rectangle())
    }

    private func setFill(_ index: Int) {
        fillMode = index
        ctl.player.setFillMode(index)
        showMenu = false
    }

    private var debugPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Viewport / Frames   \(Int(ctl.player.pictureSize.width))×\(Int(ctl.player.pictureSize.height)) / \(String(format: "%.1f", ctl.fps))")
            Text("Network Activity    \(ctl.bytes / 1024) KB")
            Text("Connection Speed    \(String(format: "%.0f", ctl.speed)) KB/s")
            Text("Current / Source    \(ctl.stateName)")
            if let d = ctl.detail { Text("说明：\(d)") }
            Button {
                UIPasteboard.general.string = AppLog.shared.trace(120)
                toast = "日志已复制"
            } label: {
                Text("复制日志").font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .font(.caption2.monospaced())
        .foregroundStyle(.white.opacity(0.85))
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.innerRadius))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, 56)
        .padding(.leading, 14)
    }

    // MARK: 播放列表抽屉

    private var playlistSheet: some View {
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
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func playlistCard(_ it: StreamItem) -> some View {
        Button {
            switchSource(to: it)
            showPlaylist = false
        } label: {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.cardRadius).fill(Theme.cardFill)
                    if let url = it.localCoverURL, let img = UIImage(contentsOfFile: url.path) {
                        Image(uiImage: img).resizable().scaledToFill()
                    } else if let u = it.coverURL {
                        AsyncImage(url: u) { ph in
                            ph.resizable().scaledToFill()
                        } placeholder: {
                            audioPlaceholder
                        }
                    } else {
                        audioPlaceholder
                    }
                }
                .frame(height: 150)
                .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))

                // 右上在线绿点
                Circle()
                    .fill(it.isOnline == false ? Color.gray : Color.green)
                    .frame(width: 9, height: 9)
                    .padding(8)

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
        }
        .buttonStyle(.plain)
    }

    private var audioPlaceholder: some View {
        ZStack {
            Color.white.opacity(0.06)
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(Color(red: 1.0, green: 0.24, blue: 0.42))
        }
    }

    private func switchSource(to it: StreamItem) {
        if recording {
            pendingSwitch = it
            showSwitchConfirm = true
            return
        }
        performSwitch(to: it)
    }

    private func performSwitch(to it: StreamItem) {
        current = it
        store.markPlayed(it)
        let low = it.url.lowercased()
        let isFLV = (low.hasPrefix("http://") || low.hasPrefix("https://")) && low.hasSuffix(".flv")
        if low.hasPrefix("rtmp") || isFLV {
            ctl.player.switchTo(it.url)     // switchTo 内部 start() 会按 rtmp/flv 自动选内核
        } else {
            ctl.stop()
            ctl.start(it.url)
        }
        recording = false
        toast = "已切换到 \(it.displayName)"
    }

    // MARK: 组件

    /// 圆形按钮：44pt 触控区（HIG 最小可点尺寸），样式走 Theme
    private func circleButton(_ symbol: String, label: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .liquidCircle()
        }
        .accessibilityLabel(label)
    }

    private func iconButton(_ symbol: String, label: String, tint: Color = .white,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
        }
        .accessibilityLabel(label)
    }

    private var errorOverlay: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.white.opacity(0.8))
            Text(ctl.detail ?? "播放失败")
                .font(.footnote).foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("重连") { ctl.player.switchTo(current.url) }
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(Theme.accent, in: Capsule())
                    .foregroundStyle(.white)
                Button("返回") { dismiss() }
                    .font(.footnote)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .padding(28)
    }

    private func hintView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 150)
        }
        .allowsHitTesting(false)
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 110)
        }
        .allowsHitTesting(false)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                if toast == t { toast = nil }
            }
        }
    }

    private func flashHint() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            hint = nil
        }
    }

    // MARK: 控件自动隐藏

    /// 点屏幕：显示→隐藏 / 隐藏→显示；显示时重新计时
    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        if controlsVisible { scheduleControlsHide() }
        else { hideControlsTask?.cancel(); hideControlsTask = nil }
    }

    /// 无操作 controlsHideDelay 秒后自动淡出；菜单/列表/调试打开时不隐藏
    private func scheduleControlsHide() {
        hideControlsTask?.cancel()
        let task = DispatchWorkItem {
            guard self.controlsVisible, !self.showMenu,
                  !self.showPlaylist, !self.showDebug else { return }
            withAnimation(.easeInOut(duration: 0.25)) { self.controlsVisible = false }
        }
        hideControlsTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + controlsHideDelay, execute: task)
    }

    private func toggleRecord() {
        if recording {
            HUD.shared.showLoading("正在封口落盘...")
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { HUD.shared.hideLoading() }
            ctl.player.stopRecording()
            recording = false
            if let t0 = recordStartedAt {
                toast = String(format: "录制已保存（%.0f 秒）", Date().timeIntervalSince(t0))
            }
            recordStartedAt = nil
        } else if ctl.player.startRecordingDefault() != nil {
            recording = true
            recordStartedAt = Date()
            toast = "开始录制"
        } else {
            toast = "录制启动失败"
        }
    }

    private func toggleFullscreen() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let landscape = scene.interfaceOrientation.isLandscape
        let target: UIInterfaceOrientationMask = landscape ? .portrait : .landscapeRight

        // 手动全屏与自动旋转解耦：设置锁定方向到目标，并临时关闭自动旋转，
        // 否则 AppDelegate 返回 .allButUpsideDown 时系统不保证切到指定方向。
        AppDelegate.manualOrientation = target
        AppDelegate.allowRotation = false

        topViewController()?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target))
    }

    /// 找到当前界面最顶层的 UIViewController（SwiftUI 的 fullScreenCover 也是 VC present 出来的）
    private func topViewController(from base: UIViewController? = nil) -> UIViewController? {
        let vc: UIViewController?
        if let base = base {
            vc = base
        } else {
            vc = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first(where: { $0.isKeyWindow })?.rootViewController
        }
        guard let v = vc else { return nil }
        if let presented = v.presentedViewController { return topViewController(from: presented) }
        if let nav = v as? UINavigationController { return topViewController(from: nav.visibleViewController) }
        if let tab = v as? UITabBarController { return topViewController(from: tab.selectedViewController) }
        return v
    }
}


/// 承载显示层的 SwiftUI 包装（矩阵与播放页共用）
struct LiveSurface: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView {
        // 同一个 displayView 会在矩阵格与单播页之间转移宿主。
        // 必须让 UIView 跟随 SwiftUI 分配的 frame，否则转移后保留旧尺寸撑大格子。
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 320)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        // 视图尺寸变化时，确保它铺满宿主并恢复显示层
        uiView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if let layer = uiView.layer as? AVSampleBufferDisplayLayer,
           layer.status == .failed {
            layer.flush()
        }
    }
}
