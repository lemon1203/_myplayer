import SwiftUI
import AVFoundation
import AVKit
import UIKit
import Combine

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
    @Published var metrics = PlaybackMetrics()
    @Published var pipExitRequested = false
    /// 自研 PiP 真正启动后，若本次是“PiP 并退出播放页”，由页面关闭 fullScreenCover 回媒体库。
    var onPiPExitStarted: (() -> Void)?
    /// 首次 onAppear 才真正 start；PiP 恢复重新 appear 时不能重复拉流。
    var didStartPlayback = false

    init(player: LivePlayer = LivePlayer()) {
        self.player = player
        player.onPictureInPictureStarted = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                // Apple PiP 已真正开始（含系统自动 PiP）：标记本次离开是为了把播放器留给 PiP，再关闭全屏页回媒体库。
                self.pipExitRequested = true
                self.onPiPExitStarted?()
            }
        }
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
        player.onMetrics = { [weak self] m in
            DispatchQueue.main.async { self?.metrics = m }
        }
        player.onPictureInPictureFailed = { [weak self] _ in
            DispatchQueue.main.async { self?.pipExitRequested = false }
        }
    }

    var displayView: UIView { displayOverride ?? player.displayView }

    func start(_ url: String) {
        guard let u = URL(string: url) else {
            detail = "地址不合法：请填写完整的 http(s)://、rtmp:// 或 rtsp:// 地址后重试"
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ctl: LivePlayerController
    private let adopted: Bool
    /// 从 PiP 恢复：adopt 同一个 LivePlayer 继续播放，但关闭本页时按普通播放页停止，而不是按矩阵格保留。
    private let isPiPRestore: Bool
    private let onSwitchToAV: ((StreamItem) -> Void)?
    private let onItemChanged: ((StreamItem) -> Void)?
    /// 显式关闭回调：PiP 恢复出来的播放页是 KSPlayer 用 UIKit present 的，
    /// SwiftUI 的 dismiss() 对它无效，必须由上层把 fullScreenCover 的 binding 置 nil。
    private let onRequestClose: (() -> Void)?

    @State private var gesturesOn = true      // 锁图标控制的是"手势是否生效"
    @State private var gestureActive = false
    @State private var gestureStartVolume: Float = 1
    @State private var gestureStartBrightness: CGFloat = 0.5
    @State private var gestureLockedHintShown = false
    @State private var hintClearTask: DispatchWorkItem?
    @State private var showDebug = false
    @State private var showSwitchConfirm = false
    @State private var pendingSwitch: StreamItem?
    @State private var showPlaylist = false
    @State private var showMenu = false
    @State private var toast: String?
    @State private var toastToken = 0
    @State private var toastClearTask: DispatchWorkItem?
    @State private var hint: String?

    @State private var recording = false
    @State private var recordStartedAt: Date?
    @State private var muted = false
    @State private var volume: Float = 1
    @State private var fillMode = 0
    @AppStorage("exitAutoPiP") private var exitAutoPiP: Bool = false
    @AppStorage("backgroundAutoPiP") private var backgroundAutoPiP: Bool = false

    /// 播放中完整控件自动隐藏：无操作统一 5 秒后淡出。
    @State private var controlsVisible = true
    @State private var hideControlsTask: DispatchWorkItem?
    /// 锁手势后只允许临时显示解锁圆钮，不再弹出整套控件。
    @State private var lockOnlyVisible = false
    @State private var lockHideTask: DispatchWorkItem?

    init(item: StreamItem, adopting player: LivePlayer? = nil,
         displayOverride: UIView? = nil,
         pipRestore: Bool = false,
         onSwitchToAV: ((StreamItem) -> Void)? = nil,
         onItemChanged: ((StreamItem) -> Void)? = nil,
         onRequestClose: (() -> Void)? = nil) {
        self.item = item
        self.adopted = (player != nil)
        self.isPiPRestore = pipRestore
        self.onSwitchToAV = onSwitchToAV
        self.onItemChanged = onItemChanged
        self.onRequestClose = onRequestClose
        _current = State(initialValue: item)
        let controller = LivePlayerController(player: player ?? LivePlayer())
        controller.displayOverride = displayOverride
        controller.onPiPExitStarted = { onRequestClose?() }
        _ctl = StateObject(wrappedValue: controller)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            LiveSurface(view: ctl.displayView).ignoresSafeArea()

            if ctl.stateName == "connecting" {
                // 连接 / 缓冲时只显示系统转圈；不再显示「已连接，协商中」、重连倒计时等技术文案。
                ProgressView()
                    .tint(.white)
                    .scaleEffect(reduceMotion ? 1 : 1.2)
                    .allowsHitTesting(false)
            }

            // 播放手势层：只负责空白画面上的单击显隐与滑动调亮度/音量。
            // 放在所有按钮之下；根 ZStack 不再挂手势，避免顶栏返回 / 更多按钮被整屏点击层抢走。
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { toggleControls() }
                .gesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { v in
                            guard gesturesOn else {
                                if !gestureLockedHintShown {
                                    gestureLockedHintShown = true
                                    showToast("控制手势已锁定，点锁按钮解锁", seconds: 1.6)
                                    revealLockOnlyTemporarily()
                                }
                                return
                            }

                            // 横向手势保留给进度调节，竖向手势实时跟手更新亮度/音量。
                            guard abs(v.translation.height) >= abs(v.translation.width) else { return }

                            if !gestureActive {
                                gestureActive = true
                                gestureStartVolume = volume
                                gestureStartBrightness = UIScreen.main.brightness
                            }

                            let delta = Float(-v.translation.height / 200.0)
                            if v.startLocation.x > UIScreen.main.bounds.width / 2 {
                                let next = min(1, max(0, gestureStartVolume + delta))
                                volume = next
                                muted = next <= 0
                                ctl.player.setVolume(muted ? 0 : next)
                                hint = "音量 \(Int(next * 100))%"
                            } else {
                                let next = min(1, max(0.02, gestureStartBrightness + CGFloat(delta)))
                                UIScreen.main.brightness = next
                                hint = "亮度 \(Int(next * 100))%"
                            }
                            flashHint()
                        }
                        .onEnded { v in
                            defer {
                                gestureActive = false
                                gestureLockedHintShown = false
                            }
                            guard gesturesOn else {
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
                                flashHint()
                            }
                        }
                )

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
                                         label: gesturesOn ? "锁定手势" : "解锁手势") {
                            if gesturesOn { lockGestures() } else { unlockGestures() }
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

            // 锁定后只临时显示解锁圆钮：锁定时停留片刻，隐藏后点屏幕再露出，同样自动淡出。
            if !gesturesOn && lockOnlyVisible {
                VStack {
                    Spacer()
                    HStack {
                        Button { unlockGestures() } label: {
                            Image(systemName: "lock.fill")
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(Theme.playerChromeForeground)
                                .frame(width: 44, height: 44)
                                .playerChromeCircle()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("解锁手势")
                        .padding(.leading, 16)
                        Spacer()
                    }
                    Spacer(minLength: 110)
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

            // 错误页只让「重连 / 返回」按钮区域命中，不再整屏独占；
            // 调试面板绘制在其上，面板里的复制 / 关闭按钮仍可点。
            if ctl.stateName == "failed" || ctl.stateName == "closed" {
                errorOverlay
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
            // 通过播放页抓首帧封面的规则：
            // · 有自定义封面：永远不自动覆盖；
            // · 显示封面开启、自动更新开启：保留播放时刷新封面的行为；
            // · 自动更新关闭：只有在本地还没有任何封面时才补抓一次，已有首帧封面不再重复覆盖。
            let d = UserDefaults.standard
            let showCover = d.object(forKey: "showCover") == nil
                ? true : d.bool(forKey: "showCover")
            let auto = d.object(forKey: "autoUpdateCover") == nil
                ? false : d.bool(forKey: "autoUpdateCover")
            let hasCustom = (current.coverImage?.isEmpty == false)
            let hasLocalCover = current.localCoverURL != nil
            ctl.player.allowCoverCapture = showCover && !hasCustom && (auto || !hasLocalCover)

            if !adopted {
                // PiP 恢复时 KSPlayer 会重新 present 同一个 hosting controller，触发二次 onAppear；
                // 播放器实例还在且正在播，不能重复 start 造成双路拉流。
                if !ctl.didStartPlayback {
                    ctl.didStartPlayback = true
                    ctl.start(current.url)
                }
            } else {
                ctl.isPlaying = !ctl.player.paused
                recording = ctl.player.isRecordingNow      // 矩阵格子若已在录，按钮要显示红点
            }
            ctl.player.enableNowPlaying(title: current.displayName)
            AppLog.shared.log("直播开播 \(current.url.stableHash)")
            controlsVisible = true
            ctl.player.setFillMode(fillMode)
            if isPiPRestore {
                // SwiftUI 页面重新出现后，UIKit 宿主/显示层可能稍后才挂回窗口；
                // 在 attach 之后补两次 flush，覆盖 PiP 结束过早 flush 导致占位状态残留的竞态。
                let restoredPlayer = ctl.player
                DispatchQueue.main.async {
                    restoredPlayer.refreshDisplayAfterPiP()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    restoredPlayer.refreshDisplayAfterPiP()
                }
            }
            scheduleControlsHide()
        }
        .onDisappear {
            hideControlsTask?.cancel()
            hideControlsTask = nil
            lockHideTask?.cancel()
            lockHideTask = nil
            hintClearTask?.cancel()
            hintClearTask = nil
            toastClearTask?.cancel()
            toastClearTask = nil
            PlayerChrome.restoreOrientationAfterFullscreen()
            // PiP 退出由 KSPlayer 用 UIKit 管理页面进出，SwiftUI 侧不重复处理。
            // pipExitRequested 表示本次消失是因为启动画中画，播放器要留给 PiP，不能 stop。
            if ctl.pipExitRequested || ctl.player.isSelfPiPActive {
                ctl.pipExitRequested = false
                return
            }
            ctl.player.disableNowPlaying()
            if recording { ctl.player.stopRecording() }
            // 从矩阵"领养"的播放器：返回矩阵时不能停，那格还要继续播
            guard !adopted || isPiPRestore else {
                // displayView 从单播页移回矩阵格，layer 内容会被清空，flush 一次让它重新接收帧
                DispatchQueue.main.async {
                    if let layer = ctl.player.displayView.layer as? AVSampleBufferDisplayLayer {
                        layer.flush()
                    }
                }
                AppLog.shared.log("矩阵格子返回：保留该格播放并重置显示层")
                return
            }
            if exitAutoPiP && ctl.player.pipSupported {
                requestPictureInPictureAndExit()
                return
            }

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
        // @Published 会给新订阅者重放当前值；dropFirst 丢掉入场时的旧值，只接真正新到的事件。
        .onReceive(store.$feedbackMessage.dropFirst()) { msg in
            guard let msg, !msg.isEmpty else { return }
            // 录制落盘等异步结果就在当前可见的直播页显示，不再让位于 RootView 的 HUD 抢走。
            showToast(msg, seconds: 3)
        }
        // 后台自动 PiP 交给 Apple 的 canStartPictureInPictureAutomaticallyFromInline；
        // 不在 willResignActive 里手动 startPictureInPicture（切后台瞬间手动启动会被系统拒绝，且与系统自动 PiP 竞态）。
    }

    /// 统一 PiP 出口：标记退出意图（onDisappear 不 stop 播放器），再启动画中画。
    /// 页面的 dismiss/present 完全交给 KSPlayer 的 UIKit 逻辑处理，SwiftUI 不参与，
    /// 否则两层状态不同步会导致 PiP 恢复后返回按钮失效。
    private func requestPictureInPictureAndExit() {
        guard ctl.player.pipSupported else { return }
        ctl.pipExitRequested = true
        ctl.player.startPictureInPictureOnExit()
    }

    /// 返回：优先用上层回调直接清 fullScreenCover binding；PiP 恢复的 UIKit 页面靠 dismiss() 关不掉。
    private func requestClose() {
        if let onRequestClose {
            onRequestClose()
        } else {
            dismiss()
        }
    }

    // MARK: 顶栏

    private var topBar: some View {
        HStack(spacing: 12) {
            circleButton("chevron.backward", label: "返回") {
                if exitAutoPiP && ctl.player.pipSupported {
                    requestPictureInPictureAndExit()
                } else {
                    requestClose()
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Text(timeText)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                Image(systemName: "arrow.down")
                    .font(.caption2.weight(.bold))
                Text(String(format: "%.0f KB/s", ctl.speed))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(Theme.playerChromeForeground)
            .padding(.horizontal, 18).padding(.vertical, 8)
            .playerChromeCapsule()

            Spacer(minLength: 0)

            circleButton("ellipsis", label: "更多") { showMenu = true }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)

    }

    /// 录制时长 mm:ss
    private func recTimeText(_ s: Double) -> String {
        let n = max(0, Int(s))
        return String(format: "%02d:%02d", n / 60, n % 60)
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
            PlayerIconButton(symbol: "camera", label: "截图") {
                let saved = ctl.player.captureSnapshot()
                showToast(saved
                          ? "已存入截图册"
                          : "截图失败：画面还没解出可保存的帧，请等画面出现后重试",
                          seconds: saved ? 1.8 : 3)
            }
            if recording {
                // 录制中：闪烁绿点 + 时长（照 iPlayer）
                Button { toggleRecord() } label: {
                    TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                        let elapsed = recordStartedAt.map { max(0, ctx.date.timeIntervalSince($0)) } ?? 0
                        // Reduce Motion 下保持静态 REC + 时长；否则保留 iPlayer 的闪烁节奏
                        let on = reduceMotion || Int(ctx.date.timeIntervalSince1970) % 2 == 0
                        VStack(spacing: 1) {
                            // 缩小版的 record.circle（绿色），照 iPlayer
                            Image(systemName: "record.circle")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Theme.recordingIndicatorGreen)
                                .opacity(on ? 1 : 0.3)
                            Text(reduceMotion ? "REC \(recTimeText(elapsed))" : recTimeText(elapsed))
                                .font(.system(size: reduceMotion ? 11 : 16,
                                              weight: .semibold).monospacedDigit())
                                .foregroundStyle(Theme.playerChromeForeground)
                        }
                        .frame(width: 64, height: DockLayout.controlHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(Theme.playerChromeForeground.opacity(0.09))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [
                                            Theme.playerChromeForeground.opacity(0.30),
                                            Theme.playerChromeForeground.opacity(0.06)
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 0.8
                                )
                        )
                        .shadow(color: Theme.playerChromeShadow, radius: 10, y: 4)
                        .frame(maxWidth: .infinity)
                    }
                }
                .accessibilityLabel("停止录制")
                .buttonStyle(.plain)
            } else {
                PlayerIconButton(symbol: "record.circle", label: "录制") {
                    toggleRecord()
                }
            }
            PlayerIconButton(symbol: ctl.isPlaying ? "pause.fill" : "play.fill", label: ctl.isPlaying ? "暂停" : "播放") {
                ctl.togglePlay()
            }
            PlayerIconButton(symbol: "pip.enter", label: "画中画") {
                guard ctl.player.pipSupported else {
                    showToast("设备不支持画中画：请换用支持画中画的系统版本或设备", seconds: 3)
                    return
                }
                requestPictureInPictureAndExit()
            }
            PlayerIconButton(symbol: "iphone.landscape", label: "全屏") {
                PlayerChrome.toggleFullscreen()
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .playerChromeCapsule()
        .padding(.horizontal, Theme.hPad)
        // 底栏按钮行（44pt）距胶囊底 8pt 内边距 + 半行高；用全 App 共享锚点定位，实际布局下移，不靠视觉 offset。
        .padding(.bottom, DockLayout.bottomPaddingForControlCenter(
            centerOffsetFromBottom: 8 + DockLayout.controlHeight / 2))
    }

    // MARK: 更多菜单



    private var fillName: String {
        fillMode == 0 ? "适应" : (fillMode == 1 ? "填充" : "拉伸")
    }


    // MARK: ⋯ 菜单（画面填充 / 最大录像时间 / 调试信息）

    @AppStorage("maxRecordSeconds") private var maxRecordSeconds: Int = 0

    private var moreMenuPanel: some View {
        VStack(spacing: 0) {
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
                Button("5 分钟") { maxRecordSeconds = 300 }
                Button("10 分钟") { maxRecordSeconds = 600 }
                Button("30 分钟") { maxRecordSeconds = 1800 }
                Button("60 分钟") { maxRecordSeconds = 3600 }
            } label: {
                menuRow(maxRecordSeconds == 0 ? "最大录制时长（不限）"
                        : "最大录制时长（\(maxRecordSeconds / 60) 分钟）",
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
        .playerChromeRoundedRect(Theme.cardRadius)
    }

    private func menuRow(_ title: String, _ symbol: String, chevron: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.body)
                .frame(width: 22)
            Text(title).font(.body)
            Spacer(minLength: 0)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .opacity(0.55)
            }
        }
        .foregroundStyle(Theme.playerChromeForeground)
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
        // 外层用 Spacer 把卡片顶到左上：VStack/HStack/Spacer 是纯布局容器，不拦截点击；
        // 只有带背景的卡片自身响应，卡片里的复制 / 关闭按钮可点，卡片外放行底层手势。
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Button {
                            UIPasteboard.general.string = AppLog.shared.trace(120)
                            showToast("日志已复制")
                        } label: {
                            Text("复制日志")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .foregroundStyle(Theme.playerChromeForeground)
                                .background(Theme.playerChromeForeground.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button {
                            withAnimation { showDebug = false }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.playerChromeForeground)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭调试面板")
                    }
                    .padding(.bottom, 2)

                    Text("Viewport / Frames   \(Int(ctl.player.pictureSize.width))×\(Int(ctl.player.pictureSize.height)) / \(String(format: "%.1f", ctl.fps))")
                    Text("Network Activity    \(ctl.bytes / 1024) KB")
                    Text("Connection Speed    \(String(format: "%.0f", ctl.speed)) KB/s")
                    Text("Current / Source    \(ctl.stateName)")
                    let m = ctl.metrics
                    Text("Route / Elapsed     \(m.route) / \(Int(m.elapsed))s")
                    Text("Connect / First     \(m.connectMs)ms / \(m.firstFrameMs)ms")
                    Text("Recv / Present      \(m.framesReceived) / \(m.framesPresented)")
                    Text("FPS / Bitrate       \(String(format: "%.1f", m.fps)) / \(String(format: "%.0f", m.kbps)) KB/s")
                    Text("Drop / DecErr / AudErr  \(m.droppedFrames) / \(m.decodeErrors) / \(m.audioDecodeFails)")
                    Text("BadData / WaitKey / Rebuild  \(m.decodeBadData) / \(m.waitingKeyframeSkips) / \(m.sessionRebuilds)")
                    Text("Retry / Direct      \(m.retries) / \(m.directDisplay ? "on" : "off")")
                    if let d = ctl.detail { Text("说明：\(d)") }
                }
                .font(.caption2.monospaced())
                .foregroundStyle(Theme.playerChromeSecondary)
                .padding(12)
                .playerChromeRoundedRect(Theme.innerRadius)

                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
        }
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

                LinearGradient(colors: [.clear, .black.opacity(0.78)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 150)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))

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
            // 整张封面卡片（含图片、渐变与空白区域）都是同一个命中面，不再只有文字 / 图标附近能点。
            .frame(maxWidth: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("切换到 \(it.displayName)")
    }

    private var audioPlaceholder: some View {
        ZStack {
            Theme.overlay(0.06)
            Image(systemName: "waveform.circle.fill")
                .font(.title3.weight(.semibold))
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
        let route = StreamRouting.route(for: it.url)
        AppLog.shared.log("播放列表切换 \(it.url.stableHash) → \(route.logName)")
        if route.isNativeLive {
            ctl.player.switchTo(it.url)     // switchTo 内部 start() 会按 rtmp/flv 自动选内核
            recording = false
            onItemChanged?(it)
            showToast("已切换到 \(it.displayName)")
            return
        }

        // 系统 AV 路线交回上层切换播放页：普通单播由 ListView 接手，
        // 矩阵领养的播放器走 RootView 的全局入口。
        if let onSwitchToAV {
            onSwitchToAV(it)
        } else {
            store.pendingAVPlayback = it
            dismiss()
        }
    }

    // MARK: 组件

    /// 圆形按钮：44pt 触控区（HIG 最小可点尺寸），样式走 Theme
    private func circleButton(_ symbol: String, label: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.playerChromeForeground)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .playerChromeCircle()
        }
        .buttonStyle(.plain)
        .tint(Theme.playerChromeForeground)
        .accessibilityLabel(label)
    }

    private var errorOverlay: some View {
        ZStack {
            // 只做视觉压暗，不拦截点击：空白处的手势 / 调试面板按钮仍可用。
            Color.black.opacity(0.58).ignoresSafeArea().allowsHitTesting(false)

            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.8))
                Text(ctl.detail ?? "播放失败")
                    .font(.footnote).foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    errorButton("重连", prominent: true) {
                        recording = false
                        recordStartedAt = nil
                        controlsVisible = true
                        ctl.player.switchTo(current.url)
                        scheduleControlsHide()
                    }
                    errorButton("返回") { requestClose() }
                }
            }
            .padding(28)
            // 命中区只在提示卡片本身；卡片外的屏幕不被错误层占用。
            .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        }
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

    private func hintView(_ t: String) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: hintSymbol(t))
                    .font(.subheadline.weight(.semibold))
                Text(t)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
            }
            .foregroundStyle(Theme.playerChromeForeground)

            if let progress = hintProgress(t) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(width: 132, height: 4)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Theme.accentAccessible)
                            .frame(width: 132 * min(max(progress, 0), 1))
                    }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .playerChromeCapsule()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("播放调节")
        .accessibilityValue(t)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func hintSymbol(_ text: String) -> String {
        if text.hasPrefix("亮度") { return "sun.max.fill" }
        if text.hasPrefix("音量") { return "speaker.wave.2.fill" }
        if text.hasPrefix("控制手势已锁定") { return "lock.fill" }
        if text.contains("直播不支持进度调节") { return "info.circle" }
        if text.contains("秒") { return "arrow.left.and.right" }
        return "info.circle"
    }

    private func hintProgress(_ text: String) -> CGFloat? {
        guard let percent = text.components(separatedBy: CharacterSet.decimalDigits.inverted)
            .compactMap({ Int($0) })
            .first else { return nil }
        if text.hasPrefix("亮度") || text.hasPrefix("音量") {
            return CGFloat(percent) / 100
        }
        return nil
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            FeedbackCapsule(text: t, surface: .media)
                .padding(.bottom, 110)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// 当前页统一的轻量提示：新提示立即替换旧提示并取消旧计时；
    /// 每次用递增 token 校验，只有最后一条提示的计时器能把 toast 清空。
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

    private func flashHint() {
        hintClearTask?.cancel()
        let task = DispatchWorkItem {
            hint = nil
        }
        hintClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: task)
    }

    // MARK: 控件自动隐藏

    /// 点屏幕：未锁定切换整套控件；锁定后只显示 / 隐藏解锁圆钮，绝不弹出其它按钮。
    private func toggleControls() {
        if !gesturesOn {
            withAnimation(.easeInOut(duration: 0.2)) { lockOnlyVisible.toggle() }
            if lockOnlyVisible { scheduleLockOnlyHide() }
            else { lockHideTask?.cancel(); lockHideTask = nil }
            return
        }
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        if controlsVisible { scheduleControlsHide() }
        else { hideControlsTask?.cancel(); hideControlsTask = nil }
    }

    private func lockGestures() {
        hideControlsTask?.cancel()
        hideControlsTask = nil
        withAnimation(.easeInOut(duration: 0.2)) {
            gesturesOn = false
            controlsVisible = false
            showMenu = false
            showDebug = false
            lockOnlyVisible = true
        }
        showToast("控制手势已锁定")
        scheduleLockOnlyHide()
    }

    private func unlockGestures() {
        lockHideTask?.cancel()
        lockHideTask = nil
        withAnimation(.easeInOut(duration: 0.2)) {
            gesturesOn = true
            lockOnlyVisible = false
            controlsVisible = true
        }
        showToast("控制手势已启用")
        scheduleControlsHide()
    }

    private func revealLockOnlyTemporarily() {
        guard !gesturesOn else { return }
        withAnimation(.easeInOut(duration: 0.2)) { lockOnlyVisible = true }
        scheduleLockOnlyHide()
    }

    /// 无操作统一 5 秒后自动淡出完整控件；锁定 / 菜单 / 列表 / 调试期间不隐藏或互斥。
    private func scheduleControlsHide() {
        hideControlsTask?.cancel()
        let task = DispatchWorkItem {
            guard self.controlsVisible, self.gesturesOn, !self.showMenu,
                  !self.showPlaylist, !self.showDebug else { return }
            withAnimation(.easeInOut(duration: 0.25)) { self.controlsVisible = false }
        }
        hideControlsTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + PlayerChrome.controlsAutoHideDelay, execute: task)
    }

    /// 锁定后的解锁圆钮也按同一时长自动隐藏；隐藏后只响应点屏幕重新露出。
    private func scheduleLockOnlyHide() {
        lockHideTask?.cancel()
        let task = DispatchWorkItem { [self] in
            guard !gesturesOn, lockOnlyVisible else { return }
            withAnimation(.easeInOut(duration: 0.25)) { lockOnlyVisible = false }
        }
        lockHideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + PlayerChrome.controlsAutoHideDelay, execute: task)
    }

    private func toggleRecord() {
        if recording {
            ctl.player.stopRecording()
            recording = false
            showToast("正在保存录制…", seconds: 8)
            recordStartedAt = nil
        } else if ctl.player.startRecordingDefault() != nil {
            recording = true
            recordStartedAt = Date()
            showToast("开始录制")
        } else {
            showToast("录制启动失败：写入器还没就绪，请等画面出现后重试；若反复失败请重启 App", seconds: 3)
        }
    }

}


/// 承载显示层的 SwiftUI 包装（矩阵与播放页共用）
struct LiveSurface: UIViewRepresentable {
    let view: UIView
    /// 矩阵格的显式尺寸；直播 / 全屏页传 .zero，表示跟随宿主 bounds。
    var size: CGSize = .zero

    func makeUIView(context: Context) -> UIView {
        let host = LiveSurfaceHostView(frame: .zero)
        host.backgroundColor = .clear
        host.clipsToBounds = true
        context.coordinator.install(view, in: host, size: size)
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let host = uiView as? LiveSurfaceHostView else { return }
        context.coordinator.install(view, in: host, size: size)
        if let layer = context.coordinator.current?.layer as? AVSampleBufferDisplayLayer,
           layer.status == .failed {
            layer.flush()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        private(set) weak var current: UIView?

        func install(_ view: UIView, in host: LiveSurfaceHostView, size: CGSize) {
            // 同一播放器在 2×2 → 3×3 时格子的 UIView 会被 SwiftUI 复用；
            // 这里同时检查宿主是否更换，并直接按 cell 尺寸重排显示层，避免沿用旧尺寸。
            if current !== view || view.superview !== host {
                current = view
                view.translatesAutoresizingMaskIntoConstraints = true
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                host.contentView = view
            }
            host.contentSize = size
            host.setNeedsLayout()
            host.layoutIfNeeded()
        }
    }
}

/// 显示层宿主：显式按目标尺寸设置子 view frame。
/// SwiftUI 在切换矩阵列数时会复用前两格的宿主，直接重排比依赖 autoresizing / Auto Layout 更稳。
final class LiveSurfaceHostView: UIView {
    var contentView: UIView? {
        didSet {
            if let old = oldValue, old !== contentView { old.removeFromSuperview() }
            if let contentView, contentView.superview !== self { addSubview(contentView) }
            setNeedsLayout()
        }
    }

    var contentSize: CGSize = .zero {
        didSet {
            if oldValue != contentSize { setNeedsLayout() }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let contentView else { return }
        let target = contentSize.width > 0 && contentSize.height > 0 ? contentSize : bounds.size
        guard target.width > 0, target.height > 0 else { return }
        let rect = CGRect(origin: .zero, size: target)
        if contentView.frame != rect { contentView.frame = rect }
    }
}
