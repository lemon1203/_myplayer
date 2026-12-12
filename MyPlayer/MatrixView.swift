import SwiftUI
import MobileVLCKit

/// 矩阵播放：2×2 或 3×3 多路并发，支持整体录制
struct MatrixView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss

    @StateObject private var board = MatrixBoard()

    @State private var grid = 2
    @State private var pickIndex: Int = -1
    @State private var showPicker = false
    @State private var showWarn = false
    @State private var toast: String?

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 4), count: grid)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar

                Text("↓ \(board.totalRate) KB/s")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.4))
                    .padding(.top, 2)
                    .padding(.bottom, 8)

                LazyVGrid(columns: columns, spacing: 4) {
                    ForEach(0..<(grid * grid), id: \.self) { idx in
                        cell(idx)
                    }
                }
                .padding(.horizontal, 6)

                Spacer(minLength: 0)
            }

            if let t = toast { toastView(t) }
        }
        .statusBarHidden(true)
        .onAppear {
            if !UserDefaults.standard.bool(forKey: "matrixWarnDismissed") {
                showWarn = true
            }
        }
        .onDisappear { board.stopAll() }
        .sheet(isPresented: $showPicker) { pickerSheet }
        .alert("性能预警", isPresented: $showWarn) {
            Button("我知道了") { }
            Button("不再提示") {
                UserDefaults.standard.set(true, forKey: "matrixWarnDismissed")
            }
        } message: {
            Text("启用多路并发拉流将大幅拉升底层硬件 CPU/GPU 的负载。您可能会感知到设备发热量显著增加、电量加速消耗，网络带宽不足引起卡顿，这属于高并发解码下的正常物理现象。")
        }
    }

    // MARK: - 顶部

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 40, height: 40)
                    .liquidCircle()
            }
            .accessibilityLabel("返回")

            Spacer(minLength: 0)

            HStack(spacing: 0) {
                segment("2×2", active: grid == 2) { setGrid(2) }
                segment("3×3", active: grid == 3) { setGrid(3) }
            }
            .padding(3)
            .liquidCapsule()

            Spacer(minLength: 0)

            // 录制：整组一起录
            Button { board.toggleRecordAll() } label: {
                Image(systemName: board.isRecording ? "record.circle.fill" : "record.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(board.isRecording ? Theme.accent : Color.white.opacity(0.85))
                    .frame(width: 40, height: 40)
                    .liquidCircle()
            }
            .accessibilityLabel(board.isRecording ? "停止录制" : "开始录制")
            .disabled(board.activeCount == 0)

            Button { board.stopAll(); dismiss() } label: {
                Image(systemName: "power")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 40, height: 40)
                    .liquidCircle()
            }
            .accessibilityLabel("全部停止")
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    private func segment(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(active ? Theme.accent : Color.white.opacity(0.45))
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(active ? Color.white.opacity(0.1) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func setGrid(_ n: Int) {
        withAnimation(.easeInOut(duration: 0.22)) { grid = n }
        board.stopBeyond(n * n)
    }

    // MARK: - 格子

    private func cell(_ idx: Int) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.045))

            if let slot = board.slot(idx), let item = slot.item {
                VLCPlayerSurface(player: slot.holder.player)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .onTapGesture { pickIndex = idx; showPicker = true }

                VStack {
                    HStack(spacing: 4) {
                        if slot.isRecording {
                            Circle().fill(Theme.accent).frame(width: 5, height: 5)
                        }
                        Text(item.displayName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.45), in: Capsule())
                    .padding(5)
                    Spacer()
                }
                .allowsHitTesting(false)
            } else {
                Button {
                    pickIndex = idx
                    showPicker = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: Theme.iconInline, weight: .medium))
                        .foregroundStyle(Theme.accent.opacity(0.75))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .accessibilityLabel("为第 \(idx + 1) 格添加播放流")
            }
        }
        .aspectRatio(16.0 / 10.0, contentMode: .fit)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(slotBorder(idx), lineWidth: 0.5)
        )
        .contextMenu {
            if let slot = board.slot(idx), slot.item != nil {
                Button {
                    slot.toggleRecord()
                    flash(slot.isRecording ? "开始录制" : "已停止录制")
                    CaptureStore.shared.reload()
                } label: {
                    Label(slot.isRecording ? "停止录制这一格" : "录制这一格", systemImage: "record.circle")
                }
                Button {
                    board.detach(idx)
                } label: { Label("关闭这一格", systemImage: "xmark") }
            }
        }
    }

    private func slotBorder(_ idx: Int) -> Color {
        _ = board.tick
        if let s = board.slot(idx), s.isRecording { return Theme.accent.opacity(0.5) }
        return Color.white.opacity(0.06)
    }

    // MARK: - 选流

    private var pickerSheet: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                Text("选择播放流")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.top, 20)
                    .padding(.bottom, 12)

                if store.items.isEmpty {
                    Text("媒体库为空，请先添加播放流")
                        .font(.footnote)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(40)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(store.items) { item in
                                Button {
                                    board.attach(item, at: pickIndex)
                                    showPicker = false
                                } label: {
                                    HStack(spacing: 12) {
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(Color.white.opacity(0.07))
                                            .frame(width: 60, height: 38)
                                            .overlay(
                                                Image(systemName: "play.rectangle")
                                                    .font(.system(size: Theme.iconTiny))
                                                    .foregroundStyle(.white.opacity(0.3))
                                            )
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.displayName)
                                                .font(.subheadline)
                                                .foregroundStyle(Theme.textPrimary)
                                                .lineLimit(1)
                                            Text(item.url)
                                                .font(.caption2)
                                                .foregroundStyle(Theme.textTertiary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.bottom, 30)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }

    // MARK: - 提示

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .liquidCapsule()
                .padding(.bottom, 40)
        }
        .allowsHitTesting(false)
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation { toast = nil }
        }
    }
}

// MARK: - 单格

final class MatrixSlot: ObservableObject, Identifiable {
    let id = UUID()
    @Published var item: StreamItem?
    @Published var isRecording = false
    let holder = PlayerHolder()

    private var recordPath: String?
    private var muted = false

    func start(url: String, muted: Bool) {
        self.muted = muted
        holder.start(urlString: url)
        holder.player.audio?.isMuted = muted
    }

    func toggleRecord() {
        guard let s = item?.url else { return }
        if isRecording {
            isRecording = false
            recordPath = nil
            holder.player.stop()
            holder.start(urlString: s)
            holder.player.audio?.isMuted = muted
        } else {
            let url = CaptureStore.shared.newRecordPath()
            recordPath = url.path
            isRecording = true
            holder.player.stop()
            let media = VLCMedia(url: URL(string: s) ?? URL(string: "about:blank")!)
            media.addOption(":network-caching=1000")
            media.addOption(":live-caching=1000")
            media.addOption(":avcodec-hw=none")
            let escaped = url.path.replacingOccurrences(of: "\"", with: "\\\"")
            let sout = "#duplicate{dst=display,dst=\"#std{mux=ts,dst=\(escaped),access=file}\"}"
            media.addOption(":sout=\(sout)")
            media.addOption(":sout-keep")
            holder.player.media = media
            holder.player.play()
            holder.player.audio?.isMuted = muted
        }
    }

    func stop() {
        holder.shutdown()
        if isRecording {
            isRecording = false
            recordPath = nil
        }
        item = nil
    }
}

// MARK: - 矩阵管理

final class MatrixBoard: ObservableObject {
    @Published private(set) var slots: [Int: MatrixSlot] = [:]
    @Published var totalRate = 0
    @Published var isRecording = false
    /// 定时自增，用来刷新格子的录制角标（MatrixSlot 自身变化不会通知到这里）
    @Published var tick = 0

    private var rateTimer: Timer?

    var activeCount: Int { slots.values.filter { $0.item != nil }.count }

    private var lastBytes: UInt64 = 0
    private var lastSample = Date()

    /// 用系统网络接口收发字节的差值算真实下行速度（不再用编出来的数字）
    private func measureRate() {
        let now = Date()
        let dt = now.timeIntervalSince(lastSample)
        guard dt >= 0.9 else { return }
        lastSample = now
        let cur = systemNetworkBytes()
        if lastBytes > 0, cur >= lastBytes {
            let kbps = Double(cur - lastBytes) / dt / 1024.0
            totalRate = Int(kbps)
        }
        lastBytes = cur
    }

    init() {
        rateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.tick &+= 1
            self.measureRate()
            // 录制状态跟随实际格子
            let rec = self.slots.values.contains { $0.isRecording }
            if self.isRecording != rec { self.isRecording = rec }
        }
    }

    func slot(_ idx: Int) -> MatrixSlot? { slots[idx] }

    func attach(_ item: StreamItem, at idx: Int) {
        if let old = slots[idx] { old.stop() }
        let s = MatrixSlot()
        s.item = item
        // 第一路出声，其余静音，避免音频混流
        let muted = !slots.isEmpty
        s.start(url: item.url, muted: muted)
        slots[idx] = s
    }

    func detach(_ idx: Int) {
        slots[idx]?.stop()
        slots.removeValue(forKey: idx)
    }

    /// 整组开始 / 停止录制
    func toggleRecordAll() {
        if isRecording {
            for (_, s) in slots where s.isRecording { s.toggleRecord() }
            isRecording = false
        } else {
            for (_, s) in slots where s.item != nil && !s.isRecording {
                s.toggleRecord()
            }
            isRecording = slots.values.contains { $0.isRecording }
        }
        CaptureStore.shared.reload()
    }

    func stopBeyond(_ limit: Int) {
        let keys = slots.keys.filter { $0 >= limit }
        for k in keys {
            slots[k]?.stop()
            slots.removeValue(forKey: k)
        }
    }

    func stopAll() {
        rateTimer?.invalidate()
        rateTimer = nil
        for (_, v) in slots { v.stop() }
        slots.removeAll()
        CaptureStore.shared.reload()
    }
}
