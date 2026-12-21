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
    let libraryScope: LibraryScope
    @Published var players: [Int: LivePlayer] = [:]
    /// 每格独立的显示层：不随 player 在矩阵/单播间转移，返回后不空白
    @Published var cellViews: [Int: SBDisplayView] = [:]
    /// 领养单播正在系统 PiP 中播放的来源格：保留槽位但显示“画中画播放中”占位，不能误显示添加按钮。
    @Published private(set) var pictureInPictureSlots: Set<Int> = []
    /// 每格对应的条目（点进去要用它的名字/配置）
    @Published var items: [Int: StreamItem] = [:]
    /// 已收到该格真实视频首帧的槽位；未在集合内时由封面+转圈遮住尚未出帧的渲染层。
    @Published private(set) var cellFirstFrameReady: Set<Int> = []
    @Published var recordingCells: Set<Int> = []
    @Published var compositeRecording = false
    @Published var compositePath: String = ""
    /// 矩阵播放全部因后台关闭策略停播后递增；可见矩阵页据此回媒体库。
    @Published private(set) var backgroundExitToken = 0

    @Published var columns: Int
    private let composite = NativeRecorder()
    private var compositeTimer: Timer?
    private let compositeQueue = DispatchQueue(label: "matrix.composite", qos: .userInitiated)
    private var canvas: CGSize = CGSize(width: 720, height: 1280)
    private var compositeFinishTask: UIBackgroundTaskIdentifier = .invalid
    private var compositeFinishFallback: DispatchWorkItem?
    private var backgroundPolicyArmed = false
    private var lifecycleObservers: [NSObjectProtocol] = []
    /// 已从画面/字典移除、但录像 finishWriting 尚未回调的格；保活到真实结果，避免关闭即丢文件。
    private var retiringPlayers: [LivePlayer] = []

    init(columns: Int = 2, scope: LibraryScope = .normal) {
        self.columns = columns
        self.libraryScope = scope
        AppLog.shared.log("Native矩阵初始化：scope=\(scope == .hidden ? "hidden" : "normal")，columns=\(columns)")
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleDidEnterBackground()
        })
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleDidBecomeActive()
        })
    }

    deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Board 在“隐藏矩阵（应用内继续）”时由静态引用保活，生命周期不能挂在 NativeMatrixView.onReceive 上。
    private func handleDidEnterBackground() {
        let keepPlayback = BackgroundPlaybackPolicy.keepPlaybackEnabled()
        let keepRecording = BackgroundPlaybackPolicy.continueRecordingEnabled()
        backgroundPolicyArmed = !keepPlayback && !players.isEmpty
        if !keepRecording {
            stopRecordingForBackground()
        }
    }

    private func handleDidBecomeActive() {
        guard backgroundPolicyArmed, !players.isEmpty else { return }
        backgroundPolicyArmed = false
        // PiP 接管时单格不会走后台停播，stoppedByBackgroundPolicy 为 false，因此矩阵保持不动。
        let allStopped = players.values.allSatisfy { p in
            p.stoppedByBackgroundPolicy || p.state == .idle || p.state == .failed || p.state == .closed
        }
        guard allStopped else { return }
        if NativeMatrixBoard.retainedBoard(for: libraryScope) === self {
            // “隐藏矩阵（应用内继续）”的矩阵没有 View 接收 token，直接释放静态引用并清理。
            NativeMatrixBoard.release(self)
            stopAll()
        } else {
            // 可见矩阵由 NativeMatrixView onChange 收尾并 dismiss 回媒体库。
            NativeMatrixBoard.release(self)
            backgroundExitToken &+= 1
        }
    }

    func attach(_ item: StreamItem, to index: Int) {
        detach(index)
        AppLog.shared.log("矩阵添加：格 \(index + 1)，scope=\(libraryScope == .hidden ? "hidden" : "normal")，条目 isHidden=\(item.isHidden)")
        mutedCells.remove(index)
        let p = LivePlayer()
        let view = SBDisplayView()
        cellFirstFrameReady.remove(index)
        p.onFirstFrameObserver = { [weak self, weak p] in
            guard let self, let p else { return }
            self.markCellFirstFrame(index: index, player: p)
        }
        cellViews[index] = view
        p.bindDisplayView(view)
        p.start(url: URL(string: item.url) ?? URL(string: "rtmp://invalid")!)
        players[index] = p
        items[index] = item
        pictureInPictureSlots.remove(index)
        applyMutePolicy()
    }

    func detach(_ index: Int) {
        if let p = players[index] {
            keepUntilRecordingFinishes(p)
            p.stop()
            recordingCells.remove(index)
        }
        players[index] = nil
        items[index] = nil
        cellFirstFrameReady.remove(index)
        cellViews[index] = nil
        mutedCells.remove(index)
        pictureInPictureSlots.remove(index)
        applyMutePolicy()
    }

    /// 领养单播的 PiP 已开始并退页：来源格进入保留占位态，不重建/双绑显示层。
    func beginPictureInPicturePlaceholder(index: Int, player: LivePlayer) {
        guard players[index] === player else { return }
        pictureInPictureSlots.insert(index)
        AppLog.shared.log("矩阵格 \(index + 1) 进入画中画播放中占位")
    }

    /// 小窗恢复：清占位，同格继续播放；之后普通返回时 onDetach 会把显示层重绑回该格。
    func endPictureInPicturePlaceholder(index: Int, player: LivePlayer) {
        guard players[index] === player else { return }
        pictureInPictureSlots.remove(index)
        AppLog.shared.log("矩阵格 \(index + 1) 画中画恢复：清除播放中占位")
    }

    /// 小窗 X 是终止：停流、封存可能仍在落盘的录制，并真正清空槽位回到添加态。
    func finishPictureInPictureSource(index: Int, player: LivePlayer) {
        guard players[index] === player else { return }
        pictureInPictureSlots.remove(index)
        AppLog.shared.log("矩阵格 \(index + 1) 画中画小窗结束：停止并清空格")
        detach(index)
    }

    /// 单格全屏切源后把矩阵里的条目元数据同步到实际播放 URL。
    func updateItem(_ item: StreamItem, for index: Int) {
        guard players[index] != nil else { return }
        // 领养单播切到新直播源后，等待新源真实首帧再撤海报。
        cellFirstFrameReady.remove(index)
        items[index] = item
        AppLog.shared.log("矩阵格 \(index) 切换播放源 \(item.url.stableHash)")
    }

    private func markCellFirstFrame(index: Int, player: LivePlayer) {
        guard players[index] === player else { return }
        if !cellFirstFrameReady.contains(index) {
            cellFirstFrameReady.insert(index)
        }
    }

    /// 应用内隐藏保持的矩阵按普通/隐藏范围分开，普通入口不得恢复隐藏矩阵。
    private static var retainedBoards: [LibraryScope: NativeMatrixBoard] = [:]

    static func retainedBoard(for scope: LibraryScope) -> NativeMatrixBoard? {
        retainedBoards[scope]
    }

    static func retain(_ board: NativeMatrixBoard) {
        retainedBoards[board.libraryScope] = board
    }

    static func release(_ board: NativeMatrixBoard) {
        if retainedBoards[board.libraryScope] === board {
            retainedBoards.removeValue(forKey: board.libraryScope)
        }
    }

    static func releaseAll() {
        retainedBoards.removeAll()
    }

    /// 隐藏/恢复条目后，把保留矩阵里已经不属于该范围的格移除，避免范围串台；正在落盘的录制走保活。
    static func pruneRetainedBoardsAgainstStore() {
        let all = StreamStore.shared.items
        for (scope, board) in Array(retainedBoards) {
            let stale = board.items.compactMap { index, item -> Int? in
                let currentHidden = all.first(where: { $0.id == item.id })?.isHidden ?? item.isHidden
                return scope.includes(isHidden: currentHidden) ? nil : index
            }
            for index in stale { board.detach(index) }
        }
    }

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
    static func isInMatrix(_ url: String, scope: LibraryScope = .normal) -> Bool {
        guard let b = retainedBoard(for: scope) else { return false }
        return b.players.values.contains { $0.currentURL == url }
    }

    /// 切换 2x2 / 3x3：超出新容量的格子停止并释放，其余保留
    func setColumns(_ n: Int) {
        guard n != columns, n == 2 || n == 3 else { return }
        let cap = n * n
        for idx in players.keys.filter({ $0 >= cap }) {
            detach(idx)
        }
        columns = n
        AppLog.shared.log("矩阵切换为 \(n)x\(n)")
    }

    func stopAll() {
        for (i, p) in players {
            keepUntilRecordingFinishes(p)
            p.stop()
            recordingCells.remove(i)
        }
        players.removeAll()
        items.removeAll()
        cellFirstFrameReady.removeAll()
        cellViews.removeAll()
        mutedCells.removeAll()
        pictureInPictureSlots.removeAll()
        stopComposite()
    }

    /// 关闭格/缩容/销毁矩阵时，先让本路录制走真实封存，并把玩家保活到 finishWriting 回调释放。
    private func keepUntilRecordingFinishes(_ p: LivePlayer) {
        guard p.isRecordingNow || p.isRecordingFinishing else { return }
        if !retiringPlayers.contains(where: { $0 === p }) {
            retiringPlayers.append(p)
        }
        p.onRecordingResult = { [weak self, weak p] _, _, _ in
            DispatchQueue.main.async {
                guard let self, let p else { return }
                self.retiringPlayers.removeAll { $0 === p }
            }
        }
        // 已封存但尚在落盘的（例如刚手动暂停就关格）只保活，不重复请求 stop。
        if p.isRecordingNow { p.stopRecording() }
    }

    /// 后台策略触发切后台：各格 LivePlayer 自己按后台播放/录制开关处理并申请落盘后台任务；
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
        } else if p.startRecordingDefault(isHiddenSource: libraryScope == .hidden) != nil {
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

/// 矩阵格真实首帧出现前的封面占位：本地缓存封面优先，其次远端封面，无封面用中性深色底，绝不让新渲染层先露黑。
struct MatrixCellPoster: View {
    let item: StreamItem
    let size: CGSize

    var body: some View {
        ZStack {
            neutralPlaceholder
            if let url = item.localCoverURL, let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
            } else if let url = item.coverURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .scaledToFill()
                            .frame(width: size.width, height: size.height)
                            .clipped()
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .accessibilityHidden(true)
    }

    private var neutralPlaceholder: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x22242A), Color(hex: 0x0B0B0D)],
                           startPoint: .top, endPoint: .bottom)
            Image(systemName: "play.rectangle.fill")
                .font(.system(size: max(20, min(32, size.width * 0.22)), weight: .regular))
                .foregroundStyle(.white.opacity(0.14))
        }
    }
}

/// 领养单播的 PiP 接管显示层期间，来源格保留槽位但明确显示“画中画播放中”。
/// 不重播预览、不双绑 layer、不显示封面或房间名；PiP 恢复／X 结束后由来源状态机移除。
struct MatrixPictureInPicturePlaceholder: View {
    let size: CGSize

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x22242A), Color(hex: 0x0B0B0D)],
                           startPoint: .top, endPoint: .bottom)
            VStack(spacing: max(6, min(10, size.width * 0.045))) {
                Image(systemName: "pip.enter")
                    .font(.system(size: max(20, min(34, size.width * 0.18)), weight: .regular))
                Text("画中画播放中")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(.white.opacity(0.72))
            .padding(.horizontal, 8)
        }
        .frame(width: size.width, height: size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("画中画播放中")
    }
}

/// 矩阵格独占的录制状态灯：与单播同款绿色 record.circle、2Hz 闪烁；非交互，不加玻璃底板，只靠阴影保证亮画面可读。
struct MatrixRecordingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var size: CGFloat = 17

    init(size: CGFloat = 17) {
        self.size = size
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let isBright = reduceMotion || Int(context.date.timeIntervalSince1970 * 2) % 2 == 0
            Image(systemName: "record.circle")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(Theme.recordingIndicatorGreen)
                .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                .opacity(isBright ? 1 : 0.30)
                .frame(width: 32, height: 32)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("正在录制")
        }
    }
}

// MARK: - 矩阵界面

struct NativeMatrixView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var tm = ThemeManager.shared
    @Namespace private var nativeLiveNamespace

    @StateObject private var board: NativeMatrixBoard
    @State private var picking: SlotIndex?
    @State private var flowKBps: Double = 0
    @State private var lastTotalBytes = 0
    @State private var flowTimer: Timer?
    @State private var showPerfWarning = false
    @State private var focusedCell: Int?      // 当前显示叠加控件的格子
    @State private var hideOverlayTask: DispatchWorkItem?
    @State private var toast: String?
    @State private var confirmClose = false
    @State private var pickerNotice: String?
    @State private var pickerNoticeTask: DispatchWorkItem?
    @State private var playingNativeLive: NativeLiveRoute?
    @State private var pendingAVAfterNativeLive: StreamItem?
    @State private var matrixAV: StreamItem?

    @AppStorage("matrixClosePolicy") private var closePolicy: Int = 0   // 0 后台继续 / 1 关闭前确认
    @AppStorage("matrixFillMode")    private var matrixFill: Int = 0   // 默认适应（格子按 9:16 算，适应也铺满）

    init(columns: Int = 2, scope: LibraryScope = .normal) {
        if let alive = NativeMatrixBoard.retainedBoard(for: scope) {
            _board = StateObject(wrappedValue: alive)
            NativeMatrixBoard.release(alive)
        } else {
            _board = StateObject(wrappedValue: NativeMatrixBoard(columns: columns, scope: scope))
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
                            NativeMatrixBoard.retain(board)
                            dismiss()
                        } label: {
                            Label("保持（隐藏画面）", systemImage: "eye.slash")
                        }
                        Button(role: .destructive) {
                            NativeMatrixBoard.release(board)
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
            hideOverlayTask?.cancel()
            hideOverlayTask = nil
            focusedCell = nil
            pickerNoticeTask?.cancel()
            pickerNoticeTask = nil
            pickerNotice = nil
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
        .onChange(of: board.backgroundExitToken) { _, token in
            guard token > 0 else { return }
            NativeMatrixBoard.release(board)
            board.stopAll()
            dismiss()
        }
        .navigationDestination(item: $playingNativeLive) { route in
            NativeLivePlayerDestination(
                route: route,
                store: store,
                namespace: nativeLiveNamespace,
                onDismissRequested: {
                    if playingNativeLive?.id == route.id { playingNativeLive = nil }
                },
                onRestoreRequested: {
                    playingNativeLive = route
                },
                onExternalAVRequested: { item in
                    guard playingNativeLive?.id == route.id else { return }
                    pendingAVAfterNativeLive = item
                    playingNativeLive = nil
                },
                onHostDismantled: {
                    guard let item = pendingAVAfterNativeLive else { return }
                    pendingAVAfterNativeLive = nil
                    // 矩阵自身是 MediaView 的 fullScreenCover；矩阵内切外部 AV 必须由矩阵层呈现，
                    // 不能再丢给根视图叠第二个 fullScreenCover。
                    DispatchQueue.main.async { matrixAV = item }
                }
            )
        }
        .fullScreenCover(item: $matrixAV) { item in
            AVStreamView(item: item, scope: item.isHidden ? .hidden : .normal).environmentObject(store)
        }
        }
    }

    private func requestClose() {
        if board.players.isEmpty {
            NativeMatrixBoard.release(board)
            board.stopAll()
            dismiss()
        } else if closePolicy == 0 {
            NativeMatrixBoard.retain(board)
            dismiss()
        } else {
            confirmClose = true
        }
    }

    private func confirmCloseMatrix() {
        NativeMatrixBoard.release(board)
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
                let pipPlaceholder = board.pictureInPictureSlots.contains(index)
                LiveSurface(view: board.cellViews[index] ?? p.displayView,
                            size: CGSize(width: w, height: h))
                    .id("matrix-surface-\(index)")
                    .frame(width: w, height: h)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(Rectangle())
                    .allowsHitTesting(!pipPlaceholder)
                    .onTapGesture { handleCellTap(index) }

                if pipPlaceholder {
                    MatrixPictureInPicturePlaceholder(size: CGSize(width: w, height: h))
                } else {
                    if !board.cellFirstFrameReady.contains(index) {
                        if let item = board.items[index] {
                            MatrixCellPoster(item: item, size: CGSize(width: w, height: h))
                                .allowsHitTesting(false)
                        } else {
                            Color.black.frame(width: w, height: h).allowsHitTesting(false)
                        }
                        ProgressView()
                            .progressViewStyle(.circular)
                            .controlSize(.large)
                            .tint(.white)
                            .shadow(color: .black.opacity(0.40), radius: 3, y: 1)
                            .allowsHitTesting(false)
                            .accessibilityLabel("正在缓冲")
                    }

                    // 控件状态沿用单播：仅点画面切换；点击按钮只执行动作并重置自动隐藏计时。
                    if focusedCell == index {
                        // 位移量只取控件自身高度；外格裁切，进退都限制在本格顶部/底部，绝不按整屏边缘移动。
                        VStack(spacing: 0) {
                            overlayTopControls(index: index, player: p, cardWidth: w)
                                .frame(maxWidth: .infinity)
                                .transition(reduceMotion ? AnyTransition.identity : AnyTransition.offset(x: 0, y: -58))
                            Spacer(minLength: 0)
                            overlayBottomControls(index: index, player: p, cardWidth: w)
                                .transition(reduceMotion ? AnyTransition.identity : AnyTransition.offset(x: 0, y: 76))
                        }
                        .frame(width: w, height: h)
                    } else {
                        // 未聚焦/未录制时左上角为空；已录制只留闪烁录制图标，无通道标签、无计时。
                        if p.isRecordingNow {
                            VStack {
                                HStack {
                                    MatrixRecordingIndicator(size: MatrixOverlayMetrics(cardWidth: w).indicatorSize)
                                    Spacer()
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 6)
                            .padding(.top, 12)
                        }
                    }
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
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        // 矩阵格领养单播的系统 zoom 来源；与 destination 的 sourceID 一致。
        .matchedTransitionSource(id: matrixNativeLiveSourceID(index: index, item: board.items[index]),
                                 in: nativeLiveNamespace)
    }

    private func matrixNativeLiveSourceID(index: Int, item: StreamItem?) -> String {
        "matrix-native-live-\(index)-\(item?.id.uuidString ?? "empty")"
    }

    private func updateFocus(_ index: Int?) {
        hideOverlayTask?.cancel()
        hideOverlayTask = nil
        if reduceMotion {
            focusedCell = index
        } else {
            withAnimation(.easeInOut(duration: 0.2)) { focusedCell = index }
        }
        if index != nil { armOverlayAutoHide() }
    }

    /// 矩阵是 2×2/3×3 小画布：沿用同一玻璃语言，但可见按钮按格子密度缩小；交互命中区仍尽量保持 44pt。
    private struct MatrixOverlayMetrics {
        let cardWidth: CGFloat

        var isCompact: Bool { cardWidth < 160 }
        var closeDiameter: CGFloat { isCompact ? 28 : 32 }
        var closeIconSize: CGFloat { isCompact ? 15 : 16 }
        var indicatorSize: CGFloat { isCompact ? 16 : 17 }
        var dockHeight: CGFloat { isCompact ? 38 : 44 }
        var dockIconSize: CGFloat { isCompact ? 15 : 16 }

        var dockWidth: CGFloat {
            if isCompact {
                return min(cardWidth - 16, max(96, cardWidth * 0.80))
            }
            return min(cardWidth - 16, max(132, cardWidth * 0.72))
        }

        /// 可见胶囊在 44pt 命中行内垂直居中，底边距离与顶部图标视觉留白一致。
        var dockBottomPadding: CGFloat {
            max(0, 8 - (44 - dockHeight) / 2)
        }
    }

    private func handleCellTap(_ index: Int) {
        updateFocus(focusedCell == index ? nil : index)
    }

    /// 无操作 5 秒后收起，与单播 `PlayerChrome.controlsAutoHideDelay` 同源；不新增矩阵专属时长。
    private func armOverlayAutoHide() {
        hideOverlayTask?.cancel()
        let task = DispatchWorkItem {
            guard focusedCell != nil else { return }
            hideOverlayTask = nil
            if reduceMotion {
                focusedCell = nil
            } else {
                withAnimation(.easeInOut(duration: 0.2)) { focusedCell = nil }
            }
        }
        hideOverlayTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + PlayerChrome.controlsAutoHideDelay, execute: task)
    }

    private func keepOverlayVisible() {
        guard focusedCell != nil else { return }
        armOverlayAutoHide()
    }

    /// 顶栏沿用单播媒体 chrome；静态通道标签已移除，左上仅在某路正在录制时显示闪烁录制图标。
    private func overlayTopControls(index: Int, player p: LivePlayer, cardWidth: CGFloat) -> some View {
        let m = MatrixOverlayMetrics(cardWidth: cardWidth)
        return HStack(alignment: .center, spacing: 4) {
            if p.isRecordingNow {
                MatrixRecordingIndicator(size: m.indicatorSize)
            }

            Spacer(minLength: 0)

            Button {
                board.detach(index)
                updateFocus(nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: m.closeIconSize, weight: .semibold))
                    .foregroundStyle(Theme.playerChromeForeground)
                    .frame(width: m.closeDiameter, height: m.closeDiameter)
                    .contentShape(Circle())
                    .playerChromeCircle()
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭通道 \(index + 1)")
        }
        .padding(.horizontal, 6)
        .padding(.top, 6)
    }

    /// 底栏沿用单播媒体 chrome 的胶囊/图标语言，但可见高度按格子密度收为 44/38pt；交互后重置自动隐藏。
    private func overlayBottomControls(index: Int, player p: LivePlayer, cardWidth: CGFloat) -> some View {
        let m = MatrixOverlayMetrics(cardWidth: cardWidth)
        let dockWidth = m.dockWidth
        return HStack(spacing: 0) {
            dockButton(board.mutedCells.contains(index) ? "speaker.slash.fill" : "speaker.wave.2.fill",
                       label: board.mutedCells.contains(index) ? "取消静音" : "静音",
                       iconSize: m.dockIconSize) {
                board.toggleMute(index)
                keepOverlayVisible()
            }
            dockButton(p.paused ? "play.fill" : "pause.fill",
                       label: p.paused ? "播放" : "暂停",
                       iconSize: m.dockIconSize) {
                p.togglePlay()
                keepOverlayVisible()
            }
            dockButton("iphone.landscape", label: "全屏查看", iconSize: m.dockIconSize) {
                guard let player = board.players[index], let item = board.items[index] else { return }
                updateFocus(nil)
                playingNativeLive = NativeLiveRoute(
                    item: item,
                    scope: board.libraryScope,
                    sourceID: matrixNativeLiveSourceID(index: index, item: item),
                    adoptedPlayer: player,
                    adoptedSlot: index,
                    onItemChanged: { [weak board] newItem in
                        board?.updateItem(newItem, for: index)
                    },
                    onDetach: { [weak board, weak player] in
                        guard let board, let player, board.players[index] === player,
                              let cellView = board.cellViews[index] else { return }
                        player.bindDisplayView(cellView)
                    },
                    onPictureInPictureBegan: { [weak board, weak player] in
                        guard let board, let player else { return }
                        board.beginPictureInPicturePlaceholder(index: index, player: player)
                    },
                    onPictureInPictureResumed: { [weak board, weak player] in
                        guard let board, let player else { return }
                        board.endPictureInPicturePlaceholder(index: index, player: player)
                    },
                    onPictureInPictureTerminated: { [weak board, weak player] in
                        guard let board, let player else { return }
                        board.finishPictureInPictureSource(index: index, player: player)
                    }
                )
            }
        }
        .frame(width: dockWidth, height: 44)
        .background {
            Color.clear
                .frame(width: dockWidth, height: m.dockHeight)
                .playerChromeCapsule()
        }
        .padding(.bottom, m.dockBottomPadding)
    }

    private func dockButton(_ symbol: String, label: String,
                            iconSize: CGFloat,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(Theme.playerChromeForeground)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func picker(index: Int) -> some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                        GridItem(.flexible(), spacing: 14)],
                              spacing: 14) {
                        ForEach(store.items(in: board.libraryScope)) { item in
                            pickerCard(item, index: index)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
                if let notice = pickerNotice {
                    FeedbackCapsule(text: notice, surface: .media)
                        .padding(.bottom, 24)
                        .allowsHitTesting(false)
                }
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
            .onAppear {
                let candidates = store.items(in: board.libraryScope)
                AppLog.shared.log("矩阵选源：scope=\(board.libraryScope == .hidden ? "hidden" : "normal")，候选 \(candidates.count) 条（隐藏 \(candidates.filter(\.isHidden).count)）")
                pickerNoticeTask?.cancel()
                pickerNoticeTask = nil
                pickerNotice = nil
            }
            .onDisappear {
                pickerNoticeTask?.cancel()
                pickerNoticeTask = nil
            }
        }
    }

    private func occupiedSlots(for item: StreamItem) -> [Int] {
        board.items.compactMap { slot, assigned in
            guard board.players[slot] != nil, assigned.url == item.url else { return nil }
            return slot
        }
        .sorted()
    }

    private func assignedHint(_ slots: [Int]) -> String {
        let positions = slots.map { String($0 + 1) }.joined(separator: "、")
        return "已添加到第 \(positions) 格"
    }

    private func showPickerNotice(_ message: String) {
        pickerNoticeTask?.cancel()
        pickerNotice = message
        let task = DispatchWorkItem {
            pickerNotice = nil
            pickerNoticeTask = nil
        }
        pickerNoticeTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: task)
    }

    /// 复用单播的固定列宽封面卡；矩阵占用提示独立于单播“正在播放”的粉红音波。
    private func pickerCard(_ item: StreamItem, index: Int) -> some View {
        let slots = occupiedSlots(for: item)
        let hint = slots.isEmpty ? nil : assignedHint(slots)
        return Button {
            if let hint {
                showPickerNotice("该直播\(hint)")
                return
            }
            board.attach(item, to: index)
            board.players[index]?.setFillMode(matrixFill)
            picking = nil
        } label: {
            ZStack {
                LivePlaylistCoverCard(
                    item: item,
                    isChecking: store.probing.contains(item.url),
                    showsCurrentWaveform: false
                )
                if let hint {
                    RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .fill(Color.black.opacity(0.50))
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                        Text(hint)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .playerChromeCapsule()
                    .padding(.horizontal, 8)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 150)
            .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
            .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hint.map { "\(item.displayName)，\($0)，不可重复添加" } ?? "选择 \(item.displayName)")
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
