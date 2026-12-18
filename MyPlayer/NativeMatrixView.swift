import SwiftUI
import AVFoundation
import CoreImage
import UIKit

/// 原生内核的矩阵播放与矩阵录制。
///
/// 每格是一个独立的 LivePlayer（各自一条 RTMP 连接）。
/// 音频只放第一格，其余静音——和 iPlayer 的矩阵一致。
/// 录制支持两种：
///   · 单格录制：每格写自己的 mp4
///   · 整屏录制：定时把各格最新画面拼到一张画布上，再编码成一个 mp4
final class NativeMatrixBoard: ObservableObject {
    @Published var players: [Int: LivePlayer] = [:]
    /// 每格独立的显示层：不随 player 在矩阵/单播间转移，返回后不空白
    @Published var cellViews: [Int: SBDisplayView] = [:]
    /// 每格对应的条目（点进去要用它的名字/配置）
    @Published var items: [Int: StreamItem] = [:]
    @Published var recordingCells: Set<Int> = []
    @Published var compositeRecording = false
    @Published var compositePath: String = ""

    @Published var columns: Int
    private let composite = NativeRecorder()
    private var compositeTimer: Timer?
    private let compositeQueue = DispatchQueue(label: "matrix.composite", qos: .userInitiated)
    private var canvas: CGSize = CGSize(width: 720, height: 1280)
    private var compositeFinishTask: UIBackgroundTaskIdentifier = .invalid
    private var compositeFinishFallback: DispatchWorkItem?

    init(columns: Int = 2) {
        self.columns = columns
    }

    func attach(_ item: StreamItem, to index: Int) {
        detach(index)
        mutedCells.remove(index)
        let p = LivePlayer()
        let view = SBDisplayView()
        cellViews[index] = view
        p.bindDisplayView(view)
        p.start(url: URL(string: item.url) ?? URL(string: "rtmp://invalid")!)
        players[index] = p
        items[index] = item
        applyMutePolicy()
    }

    func detach(_ index: Int) {
        if let p = players[index] {
            if p.isRecordingNow { p.stopRecording() }
            p.stop()
            recordingCells.remove(index)
        }
        players[index] = nil
        items[index] = nil
        cellViews[index] = nil
        mutedCells.remove(index)
        applyMutePolicy()
    }

    /// 单格全屏切源后把矩阵里的条目元数据同步到实际播放 URL。
    func updateItem(_ item: StreamItem, for index: Int) {
        guard players[index] != nil else { return }
        items[index] = item
        AppLog.shared.log("矩阵格 \(index) 切换播放源 \(item.url.stableHash)")
    }

    /// 后台保活：返回/后台继续后把 Board 挂在这里，下次进入矩阵复用
    static var keptAlive: NativeMatrixBoard?

    /// 各格静音状态（dock 音量按钮用）
    @Published var mutedCells: Set<Int> = []

    func toggleMute(_ index: Int) {
        guard let p = players[index] else { return }
        if mutedCells.contains(index) {
            mutedCells.remove(index)
            p.setVolume(1)
        } else {
            mutedCells.insert(index)
            p.setVolume(0)
        }
    }

    /// 某个 URL 是否已在后台矩阵里播放（首页点击时用来决定跳矩阵还是单播）
    static func isInMatrix(_ url: String) -> Bool {
        guard let b = keptAlive else { return false }
        return b.players.values.contains { $0.currentURL == url }
    }

    /// 切换 2x2 / 3x3：超出新容量的格子停止并释放，其余保留
    func setColumns(_ n: Int) {
        guard n != columns, n == 2 || n == 3 else { return }
        let cap = n * n
        for (idx, p) in players where idx >= cap {
            p.stop()
            players.removeValue(forKey: idx)
            recordingCells.remove(idx)
            cellViews.removeValue(forKey: idx)
            items.removeValue(forKey: idx)
            mutedCells.remove(idx)
        }
        columns = n
        AppLog.shared.log("矩阵切换为 \(n)x\(n)")
    }

    func stopAll() {
        for (i, p) in players {
            if p.isRecordingNow { p.stopRecording() }
            p.stop()
            recordingCells.remove(i)
        }
        players.removeAll()
        items.removeAll()
        cellViews.removeAll()
        mutedCells.removeAll()
        stopComposite()
    }

    /// 后台录播关闭时切后台：各格 LivePlayer 自己停止录制/播放并申请落盘后台任务；
    /// 这里只额外停止矩阵独有的整屏合成录制，避免提前把格录制置为已停导致丢掉后台落盘任务。
    func stopRecordingForBackground() {
        if compositeRecording {
            beginCompositeFinishTask()
            stopComposite()
            let fallback = DispatchWorkItem { [weak self] in self?.finishCompositeFinishTask() }
            compositeFinishFallback?.cancel()
            compositeFinishFallback = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: fallback)
        }
    }

    private func beginCompositeFinishTask() {
        guard compositeFinishTask == .invalid else { return }
        compositeFinishTask = UIApplication.shared.beginBackgroundTask(withName: "MyPlayer-FinishMatrixRecording") { [weak self] in
            DispatchQueue.main.async { self?.finishCompositeFinishTask() }
        }
    }

    private func finishCompositeFinishTask() {
        compositeFinishFallback?.cancel()
        compositeFinishFallback = nil
        let task = compositeFinishTask
        guard task != .invalid else { return }
        compositeFinishTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    /// 只让第一格出声
    private func applyMutePolicy() {
        let keys = players.keys.sorted()
        for (n, k) in keys.enumerated() {
            let shouldMute = mutedCells.contains(k) || n != 0
            players[k]?.setVolume(shouldMute ? 0 : 1)
        }
    }

    // MARK: 单格录制

    func toggleCellRecord(_ index: Int) {
        guard let p = players[index] else { return }
        if p.isRecordingNow {
            p.stopRecording()
            recordingCells.remove(index)
        } else if p.startRecordingDefault() != nil {
            recordingCells.insert(index)
        }
    }

    // MARK: 整屏录制

    func toggleComposite(width: CGFloat, height: CGFloat) {
        if compositeRecording {
            stopComposite()
            return
        }
        canvas = CGSize(width: max(320, width.rounded()), height: max(320, height.rounded()))
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let path = CaptureStore.shared.recordsDir
            .appendingPathComponent("matrix_\(ms).mp4")
        guard composite.start(path: path, size: canvas, audioFormat: nil, bitrate: 6_000_000) else {
            return
        }
        bindCompositeCallbacks()
        compositePath = path.path
        compositeRecording = true

        let t = Timer(timeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
            self?.feedComposite()
        }
        RunLoop.main.add(t, forMode: .common)
        compositeTimer = t
    }

    private func stopComposite() {
        compositeTimer?.invalidate()
        compositeTimer = nil
        if compositeRecording {
            composite.stop()
        }
        compositeRecording = false
    }

    private func bindCompositeCallbacks() {
        composite.onFinish = { [weak self] url, seconds, failure in
            DispatchQueue.main.async {
                self?.finishCompositeFinishTask()
                if let u = url, failure == nil {
                    let visible = "矩阵录像已保存：\(Int(seconds)) 秒"
                    AppLog.shared.log(String(format: "矩阵合成录制完成：%.1f 秒，已保存 %@", seconds, u.lastPathComponent))
                    StreamStore.shared.presentFeedback(visible)
                    HUD.shared.show(visible, seconds: 3)
                } else {
                    let visible = "矩阵录像保存失败：\(failure ?? "写入状态异常")"
                    AppLog.shared.log(visible)
                    StreamStore.shared.presentFeedback(visible)
                    HUD.shared.show(visible, seconds: 4)
                }
            }
        }
        composite.onError = { msg in
            DispatchQueue.main.async {
                AppLog.shared.log("矩阵录像错误：\(msg)")
                StreamStore.shared.presentFeedback("矩阵录像失败：\(msg)")
                HUD.shared.show("矩阵录像失败：\(msg)", seconds: 4)
            }
        }
    }

    /// 把各格画面拼成一张，喂给编码器（在后台队列画，避免拖慢界面）
    private func feedComposite() {
        guard compositeRecording else { return }
        let cells = players.map { (index: $0.key, snapshot: $0.value.snapshotImage()) }
        let cols = columns
        let size = canvas
        compositeQueue.async { [weak self] in
            guard let self = self, self.compositeRecording else { return }
            guard let pb = self.makeCompositeBuffer(cells: cells, columns: cols, canvas: size) else { return }
            self.composite.append(pixelBuffer: pb)
        }
    }

    private func makeCompositeBuffer(
        cells: [(index: Int, snapshot: UIImage?)],
        columns cols: Int,
        canvas: CGSize
    ) -> CVPixelBuffer? {
        let w = Int(canvas.width)
        let h = Int(canvas.height)
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                  kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let pb = buffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: base, width: w, height: h,
                                  bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                  space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }

        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let rows = cols
        let cw = CGFloat(w) / CGFloat(cols)
        let ch = CGFloat(h) / CGFloat(rows)

        for cell in cells {
            guard let cg = cell.snapshot?.cgImage else { continue }
            let i = cell.index
            let col = i % cols
            let row = i / cols
            let rect = CGRect(x: CGFloat(col) * cw,
                              y: CGFloat(h) - CGFloat(row + 1) * ch,
                              width: cw, height: ch)
            ctx.saveGState()
            ctx.clip(to: rect)
            // 等比填充
            let scale = max(rect.width / CGFloat(cg.width), rect.height / CGFloat(cg.height))
            let dw = CGFloat(cg.width) * scale
            let dh = CGFloat(cg.height) * scale
            let dx = rect.minX + (rect.width - dw) / 2
            let dy = rect.minY + (rect.height - dh) / 2
            ctx.draw(cg, in: CGRect(x: dx, y: dy, width: dw, height: dh))
            ctx.restoreGState()
        }
        return pb
    }
}

// MARK: - 矩阵界面

struct NativeMatrixView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var tm = ThemeManager.shared

    @StateObject private var board: NativeMatrixBoard
    @State private var picking: SlotIndex?
    @State private var flowKBps: Double = 0
    @State private var lastTotalBytes = 0
    @State private var flowTimer: Timer?
    @State private var showPerfWarning = false
    @State private var focusedCell: Int?      // 当前显示叠加控件的格子
    @State private var toast: String?
    @State private var confirmClose = false

    @AppStorage("matrixClosePolicy") private var closePolicy: Int = 0   // 0 后台继续 / 1 关闭前确认
    @AppStorage("matrixFillMode")    private var matrixFill: Int = 0   // 默认适应（格子按 9:16 算，适应也铺满）

    init(columns: Int = 2) {
        if let alive = NativeMatrixBoard.keptAlive {
            _board = StateObject(wrappedValue: alive)
            NativeMatrixBoard.keptAlive = nil
        } else {
            _board = StateObject(wrappedValue: NativeMatrixBoard(columns: columns))
        }
    }

    private var count: Int { board.columns * board.columns }

    var body: some View {
        NavigationStack {
        ZStack {
            Theme.matrixBackground.ignoresSafeArea()

            VStack(spacing: 10) {
                speedIndicator
                grid
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, max(0, 20 - UIApplication.shared.bottomSafeInset))
            .alert("性能预警", isPresented: $showPerfWarning) {
                Button("我知道了") {}
                Button("不再提示") {
                    UserDefaults.standard.set(true, forKey: "matrixPerfWarned")
                }
            } message: {
                Text("启用多路并发拉流将大幅拉升底层硬件 CPU/GPU 的负载。您可能会感知到设备发热量显著增加、电量加速消耗，网络带宽不足引起卡顿，这属于高并发解码下的正常物理现象。")
            }

            if let t = toast { toastView(t) }
        }
        .statusBarHidden(false)
        .navigationTitle("矩阵")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Theme.accentAccessible)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { requestClose() } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel("关闭矩阵")
            }
            ToolbarItem(placement: .principal) {
                Picker("矩阵布局", selection: Binding(
                    get: { board.columns },
                    set: { n in board.setColumns(n) }
                )) {
                    Text("2×2").tag(2)
                    Text("3×3").tag(3)
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
                .accessibilityLabel("矩阵布局")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Section("矩阵控制") {
                        Button {
                            NativeMatrixBoard.keptAlive = board
                            dismiss()
                        } label: {
                            Label("后台继续（隐藏画面）", systemImage: "eye.slash")
                        }
                        Button(role: .destructive) {
                            NativeMatrixBoard.keptAlive = nil
                            board.stopAll()
                            dismiss()
                        } label: {
                            Label("销毁矩阵（释放资源）", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "power")
                }
                .accessibilityLabel("矩阵控制")
            }
        }
        .preferredColorScheme(tm.preferredColorScheme)
        .sheet(item: $picking) { idx in
            picker(index: idx.id)
        }
        .alert("关闭矩阵？", isPresented: $confirmClose) {
            Button("继续播放", role: .cancel) {}
            Button("关闭并断开", role: .destructive) { confirmCloseMatrix() }
        } message: {
            Text("所有播放将断开。")
        }
        .onDisappear {
            flowTimer?.invalidate()
            flowTimer = nil
            // 点过「后台继续」就保留播放，否则销毁
            if NativeMatrixBoard.keptAlive !== board {
                board.stopAll()
            }
        }
        .onAppear {
            // 首次进入矩阵：性能预警（iPlayer 同款文案）
            if !UserDefaults.standard.bool(forKey: "matrixPerfWarned") {
                showPerfWarning = true
            }
            lastTotalBytes = board.players.values.reduce(0) { $0 + $1.totalBytesReceived }
            flowTimer?.invalidate()
            let t = Timer(timeInterval: 1, repeats: true) { _ in
                let total = board.players.values.reduce(0) { $0 + $1.totalBytesReceived }
                let delta = total - lastTotalBytes
                lastTotalBytes = total
                flowKBps = Double(max(0, delta)) / 1024
            }
            RunLoop.main.add(t, forMode: .common)
            flowTimer = t
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            let bg = UserDefaults.standard.object(forKey: "bgRecord") == nil
                ? false : UserDefaults.standard.bool(forKey: "bgRecord")
            if !bg {
                board.stopRecordingForBackground()
            }
        }
        }
    }

    private func requestClose() {
        if board.players.isEmpty {
            NativeMatrixBoard.keptAlive = nil
            board.stopAll()
            dismiss()
        } else if closePolicy == 0 {
            NativeMatrixBoard.keptAlive = board
            dismiss()
        } else {
            confirmClose = true
        }
    }

    private func confirmCloseMatrix() {
        NativeMatrixBoard.keptAlive = nil
        board.stopAll()
        dismiss()
    }

    /// 原来第二行的网速不属于导航栏职责：移到内容顶部居中显示，原生 toolbar 只保留返回 / 布局 / 电源。
    private var speedIndicator: some View {
        Text("↓ \(Int(flowKBps)) KB/s")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity)
    }

    private var grid: some View {
        GeometryReader { geo in
            let cols = board.columns
            let gap: CGFloat = 6
            let w = (geo.size.width - gap * CGFloat(cols - 1)) / CGFloat(cols)
            // 格子按竖屏视频比例（9:16）算高度：这样「适应」模式下画面也能铺满，
            // 不会因为格子比视频更瘦长而上下留黑边
            let maxH = (geo.size.height - gap * CGFloat(cols - 1)) / CGFloat(cols)
            let h = min(maxH, w * 16 / 9)
            VStack(spacing: gap) {
                ForEach(0..<cols, id: \.self) { r in
                    HStack(spacing: gap) {
                        ForEach(0..<cols, id: \.self) { c in
                            cell(index: r * cols + c, w: w, h: h)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cell(index: Int, w: CGFloat, h: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(Theme.matrixCellFill)
            RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.cardStroke, lineWidth: 0.5)

            if let p = board.players[index] {
                LiveSurface(view: board.cellViews[index] ?? p.displayView,
                            size: CGSize(width: w, height: h))
                    .id("matrix-surface-\(index)")
                    .frame(width: w, height: h)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                // 点击后出现的叠加控件（照 iPlayer：左上通道、右上关闭、底部 dock）
                if focusedCell == index {
                    overlayControls(index: index, player: p, cardWidth: w)
                        .transition(reduceMotion ? AnyTransition.identity : AnyTransition.opacity)
                } else {
                    // 未聚焦时保留录制状态，但用文字/无障碍标签表达，不只依赖颜色
                    VStack {
                        HStack {
                            if p.isRecordingNow {
                                HStack(spacing: 4) {
                                    Image(systemName: "record.circle")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.recordingIndicator)
                                    Text("录制中")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.playerChromeForeground)
                                }
                                .padding(.horizontal, 6)
                                .frame(height: 24)
                                .playerChromeCapsule()
                                .accessibilityLabel("通道 \(index + 1) 正在录制")
                            }
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(8)
                }
            } else {
                Button {
                    picking = SlotIndex(id: index)
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.caption.weight(.medium))
                        Text("添加").font(.caption2)
                    }
                    .foregroundStyle(Theme.accentAccessible)
                }
            }
        }
        .frame(width: w, height: h)
        .contentShape(Rectangle())
        .onTapGesture {
            if board.players[index] != nil {
                updateFocus((focusedCell == index) ? nil : index)
            } else {
                picking = SlotIndex(id: index)
            }
        }
    }

    private func updateFocus(_ index: Int?) {
        if reduceMotion { focusedCell = index }
        else { withAnimation(.easeInOut(duration: 0.15)) { focusedCell = index } }
    }

    /// 矩阵叠层比例：可见控件按卡片宽度缩放；命中区高度 44pt，宽度见 dockWidth。
    /// 2×2：关闭按钮与三个 dock 按钮均为 44×44pt，符合 HIG 最低触控目标。
    /// 3×3：关闭按钮 44×44pt；dock 受卡片宽度限制，每键约 32×44pt，宽度低于 44pt。
    /// 2×2 卡片约 182–190pt 宽：关闭圆 / 通道标签约 30pt，dock 高 34pt、宽约 132–136pt；
    /// 3×3 卡片约 122pt 宽：关闭圆 / 通道标签 26pt，dock 高 30pt、宽约 98pt。
    private struct MatrixOverlayMetrics {
        let cardWidth: CGFloat

        var isCompact: Bool { cardWidth < 160 }

        var closeDiameter: CGFloat {
            min(32, max(isCompact ? 26 : 28, (cardWidth * 0.16).rounded()))
        }

        /// 44pt 命中框比可见圆多出的边距：让可见圆的右 / 上边距与通道标签对齐。
        var edgeInset: CGFloat { (44 - closeDiameter) / 2 }

        var channelHeight: CGFloat { closeDiameter }
        var channelHPad: CGFloat { isCompact ? 8 : 10 }

        var dockHeight: CGFloat { isCompact ? 30 : 34 }

        var dockWidth: CGFloat {
            if isCompact {
                return min(cardWidth - 16, max(96, cardWidth * 0.80))
            }
            return min(cardWidth - 16, max(132, cardWidth * 0.72))
        }

        var dockBottomPadding: CGFloat {
            max(0, 8 - (44 - dockHeight) / 2)
        }
    }

    /// 格子叠加控件：左上「通道 N」、右上关闭、底部 dock。
    /// 可见高度与卡片成比例，透明命中框保持 44pt；左右/上下内缩一致。
    private func overlayControls(index: Int, player p: LivePlayer,
                                 cardWidth: CGFloat) -> some View {
        let m = MatrixOverlayMetrics(cardWidth: cardWidth)
        return VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                Text("通道 \(index + 1)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.playerChromeForeground)
                    .frame(height: m.channelHeight)
                    .padding(.horizontal, m.channelHPad)
                    .playerChromeCapsule()

                if p.isRecordingNow {
                    HStack(spacing: 4) {
                        Image(systemName: "record.circle")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.recordingIndicator)
                        Text("录制中")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.playerChromeForeground)
                    }
                    .accessibilityLabel("通道 \(index + 1) 正在录制")
                }

                Spacer()

                Button {
                    board.detach(index)
                    updateFocus(nil)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.playerChromeForeground)
                        .frame(width: m.closeDiameter, height: m.closeDiameter)
                        .playerChromeCircle()
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭通道 \(index + 1)")
            }
            .padding(.leading, m.edgeInset)

            Spacer()

            // 底部 dock：音量 / 暂停 / 全屏（录制在单播页里，和 iPlayer 一致）
            HStack(spacing: 0) {
                dockButton(board.mutedCells.contains(index) ? "speaker.slash.fill" : "speaker.wave.2.fill",
                           label: board.mutedCells.contains(index) ? "取消静音" : "静音",
                           width: m.dockWidth / 3,
                           compact: m.isCompact) {
                    board.toggleMute(index)
                }
                dockButton(p.paused ? "play.fill" : "pause.fill",
                           label: p.paused ? "播放" : "暂停",
                           width: m.dockWidth / 3,
                           compact: m.isCompact) {
                    p.togglePlay()
                }
                dockButton("arrow.up.left.and.arrow.down.right", label: "全屏查看",
                           width: m.dockWidth / 3,
                           compact: m.isCompact) {
                    guard let player = board.players[index], let item = board.items[index] else { return }
                    LiveUIKitPresenter.presentAdopting(item: item, player: player, store: store,
                                                       onItemChanged: { newItem in
                                                           board.updateItem(newItem, for: index)
                                                       },
                                                       onDetach: { [weak board] in
                                                           if let cellView = board?.cellViews[index] {
                                                               player.bindDisplayView(cellView)
                                                           }
                                                       })
                }
            }
            .frame(width: m.dockWidth, height: 44)
            .background {
                Color.clear
                    .frame(width: m.dockWidth, height: m.dockHeight)
                    .playerChromeRoundedRect(m.dockHeight / 2)
            }
            .padding(.bottom, m.dockBottomPadding)
        }
    }

    private func dockButton(_ symbol: String, label: String,
                            width: CGFloat, compact: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(compact ? Font.footnote.weight(.semibold) : Font.subheadline.weight(.semibold))
                .foregroundStyle(Theme.playerChromeForeground)
                .frame(width: width)
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func picker(index: Int) -> some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                    GridItem(.flexible(), spacing: 14)],
                          spacing: 14) {
                    ForEach(store.visibleItems) { item in
                        pickerCard(item, index: index)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Theme.bgGradient)
            .navigationTitle("选择第 \(index + 1) 格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { picking = nil }
                        .foregroundStyle(Theme.accentAccessible)
                }
            }
            .preferredColorScheme(tm.preferredColorScheme)
        }
    }

    /// 选择格子的卡片：封面 + 在线点 + 平台 + 名称（与播放页播放列表一致）
    private func pickerCard(_ item: StreamItem, index: Int) -> some View {
        Button {
            board.attach(item, to: index)
            board.players[index]?.setFillMode(matrixFill)
            picking = nil
        } label: {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.cardRadius).fill(Theme.cardFill)
                    if let url = item.localCoverURL, let img = UIImage(contentsOfFile: url.path) {
                        Image(uiImage: img).resizable().scaledToFill()
                    } else if let u = item.coverURL {
                        AsyncImage(url: u) { ph in
                            ph.resizable().scaledToFill()
                        } placeholder: {
                            Theme.overlay(0.06)
                        }
                    } else {
                        Theme.overlay(0.06)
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
                        for: item,
                        checking: store.probing.contains(item.url)
                    )
                )

                VStack {
                    Spacer()
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.platform ?? "iPlayer")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.85))
                            Text(item.displayName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(10)
                }
            }
            // 与单播播放列表一致：封面卡片整块圆角区域可点，改善矩阵选源时需要点几次的问题。
            .frame(maxWidth: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("选择 \(item.displayName)")
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            FeedbackCapsule(text: t, surface: .media)
                .padding(.bottom, 110)
        }
        .allowsHitTesting(false)
    }
}

/// 矩阵格子索引（给 sheet(item:) 用，避免给 Int 加全局 conformance）
struct SlotIndex: Identifiable {
    let id: Int
}

/// 矩阵格子点进去的单播页包装：
/// 进入时把 player 的渲染目标切到本页专用 view，
/// 退出时切回矩阵的格子 view —— 两者互不转移，返回后矩阵格不空白。
struct MatrixDetailView: View {
    let item: StreamItem
    let player: LivePlayer
    let board: NativeMatrixBoard
    let slot: Int
    let onItemChanged: (StreamItem) -> Void

    @State private var detailView = SBDisplayView()

    var body: some View {
        LiveStreamView(item: item, adopting: player, displayOverride: detailView,
                       onItemChanged: onItemChanged)
            .onAppear { player.bindDisplayView(detailView) }
            .onDisappear {
                if let cellView = board.cellViews[slot] {
                    player.bindDisplayView(cellView)
                }
            }
    }
}
