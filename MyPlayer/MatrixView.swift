import SwiftUI
import MobileVLCKit

/// 矩阵播放：2×2 或 3×3 多路并发
struct MatrixView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss

    @StateObject private var board = MatrixBoard()

    @State private var grid = 2
    @State private var pickIndex: Int = -1
    @State private var showPicker = false
    @State private var showWarn = false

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
        }
        .statusBarHidden(true)
        .onAppear {
            if !UserDefaults.standard.bool(forKey: "matrixWarnDismissed") {
                showWarn = true
            }
        }
        .onDisappear { board.stopAll() }
        .sheet(isPresented: $showPicker) {
            pickerSheet
        }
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
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .accessibilityLabel("返回")

            Spacer()

            HStack(spacing: 0) {
                segment("2×2", active: grid == 2) { setGrid(2) }
                segment("3×3", active: grid == 3) { setGrid(3) }
            }
            .padding(3)
            .background(Color.white.opacity(0.06), in: Capsule())

            Spacer()

            Button { board.stopAll(); dismiss() } label: {
                Image(systemName: "power")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .accessibilityLabel("全部停止")
        }
        .padding(.horizontal, 16)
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
        // 缩小网格时，停掉超出范围的格子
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
                    HStack {
                        Text(item.displayName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.45), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(5)
                .allowsHitTesting(false)
            } else {
                Button {
                    pickIndex = idx
                    showPicker = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: Theme.iconInline, weight: .medium))
                        .foregroundStyle(Theme.accent.opacity(0.75))
                }
                .accessibilityLabel("为第 \(idx + 1) 格添加播放流")
            }
        }
        .aspectRatio(16.0 / 10.0, contentMode: .fit)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5)
        )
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
}

// MARK: - 格子数据

final class MatrixSlot: ObservableObject, Identifiable {
    let id = UUID()
    @Published var item: StreamItem?
    let holder = PlayerHolder()
    var muted = false

    func start(url: String, muted: Bool) {
        self.muted = muted
        holder.start(urlString: url)
        holder.player.audio?.isMuted = muted
    }

    func stop() {
        holder.shutdown()
        item = nil
    }
}

final class MatrixBoard: ObservableObject {
    @Published private(set) var slots: [Int: MatrixSlot] = [:]
    @Published var totalRate = 0

    private var rateTimer: Timer?

    init() {
        rateTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let n = self.slots.values.filter { $0.holder.isPlaying }.count
            self.totalRate = n * 240     // 粗略估算，仅作展示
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
    }
}
