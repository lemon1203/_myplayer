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

    init(columns: Int = 2) {
        self.columns = columns
    }

    func attach(_ item: StreamItem, to index: Int) {
        detach(index)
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
        applyMutePolicy()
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
        stopComposite()
    }

    /// 后台录播关闭时切后台：停掉所有格录制 + 整屏合成录制（文件异步落盘保住）
    func stopRecordingForBackground() {
        for (i, p) in players where p.isRecordingNow {
            p.stopRecording()
            recordingCells.remove(i)
        }
        if compositeRecording { stopComposite() }
    }

    /// 只让第一格出声
    private func applyMutePolicy() {
        let keys = players.keys.sorted()
        for (n, k) in keys.enumerated() {
            players[k]?.setVolume(n == 0 ? 1 : 0)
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

    /// 把各格画面拼成一张，喂给编码器（在后台队列画，避免拖慢界面）
    private func feedComposite() {
        guard compositeRecording else { return }
        compositeQueue.async { [weak self] in
            guard let self = self, self.compositeRecording else { return }
            guard let pb = self.makeCompositeBuffer() else { return }
            self.composite.append(pixelBuffer: pb)
        }
    }

    private func makeCompositeBuffer() -> CVPixelBuffer? {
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

        let cols = columns
        let rows = cols
        let cw = CGFloat(w) / CGFloat(cols)
        let ch = CGFloat(h) / CGFloat(rows)

        for (i, p) in players {
            guard let img = p.snapshotImage(), let cg = img.cgImage else { continue }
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

    @StateObject private var board: NativeMatrixBoard
    @State private var picking: SlotIndex?
    @State private var flowKBps: Double = 0
    @State private var lastTotalBytes = 0
    @State private var flowTimer: Timer?
    @State private var showPerfWarning = false
    @State private var focusedCell: Int?      // 当前显示叠加控件的格子
    @State private var expanded: SlotIndex?
    @State private var toast: String?
    @State private var confirmClose = false

    @AppStorage("matrixClosePolicy") private var closePolicy: Int = 0   // 0 后台继续 / 1 直接销毁 1 先确认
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
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 10) {
                header
                grid
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, max(0, 20 - UIApplication.shared.bottomSafeInset))

            if let t = toast { toastView(t) }
        }
        .statusBarHidden(true)
        .sheet(item: $picking) { idx in
            picker(index: idx.id)
        }
        .fullScreenCover(item: $expanded) { idx in
            if let p = board.players[idx.id], let item = board.items[idx.id] {
                // 进单播：把渲染目标切到单播专用 view，矩阵格保留自己的 cellView 不受影响
                MatrixDetailView(item: item, player: p, board: board, slot: idx.id)
            }
        }
        .alert("性能预警", isPresented: $showPerfWarning) {
            Button("我知道了") {}
            Button("不再提示") {
                UserDefaults.standard.set(true, forKey: "matrixPerfWarned")
            }
        } message: {
            Text("启用多路并发拉流将大幅拉升底层硬件 CPU/GPU 的负载。您可能会感知到设备发热量显著增加、电量加速消耗，网络带宽不足引起卡顿，这属于高并发解码下的正常物理现象。")
        }
        .alert("关闭矩阵将断开所有播放，是否继续？", isPresented: $confirmClose) {
            Button("关闭并断开", role: .destructive) { dismiss() }
            Button("继续播放", role: .cancel) {}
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

    private var header: some View {
        VStack(spacing: 5) {
            HStack(spacing: 12) {
                Button {
                    // 左侧返回：按「矩阵关闭策略」执行
                    if board.players.isEmpty {
                        NativeMatrixBoard.keptAlive = nil
                        board.stopAll()
                    } else if closePolicy == 0 {
                        // 后台继续拉流（隐藏画面）
                        NativeMatrixBoard.keptAlive = board
                    } else {
                        // 直接销毁矩阵（释放资源）
                        NativeMatrixBoard.keptAlive = nil
                        board.stopAll()
                    }
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .liquidCircle()
                }

                Spacer(minLength: 0)

                // 2x2 / 3x3 切换（胶囊分段，照 iPlayer）
                HStack(spacing: 2) {
                    segmentButton("2x2", on: board.columns == 2) { board.setColumns(2) }
                    segmentButton("3x3", on: board.columns == 3) { board.setColumns(3) }
                }
                .padding(3)
                .liquidCapsule()

                Spacer(minLength: 0)

                // 电源菜单：后台继续 / 销毁矩阵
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
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 44, height: 44)
                        .liquidCircle()
                }
                .accessibilityLabel("矩阵控制")
            }

            Text("↓ \(Int(flowKBps)) KB/s")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.55))
        }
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
            RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06))

            if let p = board.players[index] {
                LiveSurface(view: board.cellViews[index] ?? p.displayView,
                            size: CGSize(width: w, height: h))
                    .frame(width: w, height: h)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                // 点击后出现的叠加控件（照 iPlayer：左上通道、右上关闭、底部 dock）
                if focusedCell == index {
                    overlayControls(index: index, player: p)
                        .transition(.opacity)
                } else {
                    // 未聚焦时只留一个录制红点
                    VStack {
                        HStack {
                            if p.isRecordingNow {
                                Circle().fill(Theme.accent).frame(width: 8, height: 8)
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
                            .font(.system(size: 18, weight: .medium))
                        Text("添加").font(.caption2)
                    }
                    .foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .frame(width: w, height: h)
        .contentShape(Rectangle())
        .onTapGesture {
            if board.players[index] != nil {
                withAnimation(.easeInOut(duration: 0.15)) {
                    focusedCell = (focusedCell == index) ? nil : index
                }
            } else {
                picking = SlotIndex(id: index)
            }
        }
    }

    /// 格子叠加控件：左上「通道 N」、右上关闭、底部 dock（全部毛玻璃，和单播页一致）
    private func overlayControls(index: Int, player p: LivePlayer) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                Text("通道 \(index + 1)")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .frame(height: 34)
                    .padding(.horizontal, 12)
                    .liquidCapsule()

                Spacer()

                Button {
                    board.detach(index)
                    focusedCell = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .liquidCircle()
                }
            }
            .padding(8)

            Spacer()

            // 底部 dock：音量 / 暂停 / 全屏（录制在单播页里，和 iPlayer 一致）
            HStack(spacing: 4) {
                dockButton(board.mutedCells.contains(index) ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                    board.toggleMute(index)
                }
                dockButton(p.paused ? "play.fill" : "pause.fill") {
                    p.togglePlay()
                }
                dockButton("arrow.up.left.and.arrow.down.right") {
                    expanded = SlotIndex(id: index)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .liquidRoundedRect(18)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
    }

    private func dockButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
        }
    }

    /// 胶囊分段按钮（选中项用主题色胶囊底）
    private func segmentButton(_ title: String, on: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(on ? Theme.accent : .white.opacity(0.75))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background {
                    if on {
                        Capsule().fill(Color.white.opacity(0.16))
                    }
                }
        }
        .buttonStyle(.plain)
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
            .background(Theme.bg)
            .navigationTitle("选择第 \(index + 1) 格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { picking = nil }
                        .foregroundStyle(Theme.accent)
                }
            }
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
        }
        .buttonStyle(.plain)
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .liquidCapsule()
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

    @State private var detailView = SBDisplayView()

    var body: some View {
        LiveStreamView(item: item, adopting: player, displayOverride: detailView)
            .onAppear { player.bindDisplayView(detailView) }
            .onDisappear {
                if let cellView = board.cellViews[slot] {
                    player.bindDisplayView(cellView)
                }
            }
    }
}
