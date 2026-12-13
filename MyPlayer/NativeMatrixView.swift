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

    let columns: Int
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
    @State private var expanded: SlotIndex?
    @State private var toast: String?
    @State private var confirmClose = false

    @AppStorage("matrixClosePolicy") private var closePolicy: Int = 0   // 0 直接销毁 1 先确认
    @AppStorage("matrixFillMode")    private var matrixFill: Int = 0

    init(columns: Int = 2) {
        _board = StateObject(wrappedValue: NativeMatrixBoard(columns: columns))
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
        .alert("关闭矩阵将断开所有播放，是否继续？", isPresented: $confirmClose) {
            Button("关闭并断开", role: .destructive) { dismiss() }
            Button("继续播放", role: .cancel) {}
        }
        .onDisappear { board.stopAll() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            let bg = UserDefaults.standard.object(forKey: "bgRecord") == nil
                ? false : UserDefaults.standard.bool(forKey: "bgRecord")
            if !bg {
                board.stopRecordingForBackground()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button {
                if closePolicy == 1 && !board.players.isEmpty {
                    confirmClose = true
                } else {
                    dismiss()
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .liquidCircle()
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Text("原生矩阵").font(.footnote.weight(.semibold))
                Text("\(board.players.count)/\(count)").font(.caption2).monospacedDigit()
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .liquidCapsule()

            Spacer(minLength: 0)

            Button {
                let willStart = !board.compositeRecording
                board.toggleComposite(width: 720, height: 1280)
                toast = willStart ? "整屏录制中" : "整屏录制已停止"
            } label: {
                Image(systemName: board.compositeRecording ? "stop.circle.fill" : "record.circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(board.compositeRecording ? Theme.accent : .white)
                    .frame(width: 38, height: 38)
                    .liquidCircle()
            }
            .accessibilityLabel(board.compositeRecording ? "停止整屏录制" : "开始整屏录制")
        }
    }

    private var grid: some View {
        GeometryReader { geo in
            let cols = board.columns
            let gap: CGFloat = 6
            let w = (geo.size.width - gap * CGFloat(cols - 1)) / CGFloat(cols)
            let h = (geo.size.height - gap * CGFloat(cols - 1)) / CGFloat(cols)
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
                // 用该格独立的显示层，不与单播页共享 UIView
                LiveSurface(view: board.cellViews[index] ?? p.displayView)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .frame(width: w, height: h)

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
            } else {
                Button {
                    picking = SlotIndex(id: index)
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 18, weight: .medium))
                        Text("添加").font(.caption2)
                    }
                    .foregroundStyle(.white.opacity(0.6))
                }
            }
        }
        .frame(width: w, height: h)
        .contentShape(Rectangle())
        .onTapGesture {
            if board.players[index] != nil {
                expanded = SlotIndex(id: index)      // 点进去 = 单播全屏页
            } else {
                picking = SlotIndex(id: index)       // 空格 = 选择添加
            }
        }
        .contextMenu {
            if let p = board.players[index] {
                Button {
                    board.toggleCellRecord(index)
                    toast = p.isRecordingNow ? "该格录制中" : "该格录制已停止"
                } label: {
                    Label(p.isRecordingNow ? "停止本格录制" : "录制本格",
                          systemImage: "record.circle")
                }
                Button {
                    board.detach(index)
                } label: {
                    Label("移除", systemImage: "xmark")
                }
            } else {
                Button { picking = SlotIndex(id: index) } label: { Label("添加流", systemImage: "plus") }
            }
        }
    }

    private func picker(index: Int) -> some View {
        NavigationStack {
            List(store.visibleItems) { item in
                Button {
                    board.attach(item, to: index)
                    board.players[index]?.setFillMode(matrixFill)
                    picking = nil
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayName).font(.subheadline)
                        Text(item.url).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .navigationTitle("选择第 \(index + 1) 格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { picking = nil }
                }
            }
        }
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
