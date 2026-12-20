import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Darwin
import SwiftUI
import UIKit

/// SwiftUI 里的固定深色播放器玻璃：直接复用直播页的 UIKit 材质实现。
struct PlayerGlassSurface: UIViewRepresentable {
    let radiusRule: LiveGlassSurfaceView.RadiusRule
    var showsRimAndShadow: Bool = true

    func makeUIView(context: Context) -> LiveGlassSurfaceView {
        LiveGlassSurfaceView(radiusRule: radiusRule, showsRimAndShadow: showsRimAndShadow)
    }

    func updateUIView(_ uiView: LiveGlassSurfaceView, context: Context) {}
}

/// 与直播页 `styleCircleButton` 同源的圆形系统玻璃按钮。
struct PlayerGlassCircleButton: UIViewRepresentable {
    let symbol: String
    let label: String
    let action: () -> Void

    final class Coordinator {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        let coordinator = context.coordinator
        button.addAction(UIAction { [weak coordinator] _ in
            coordinator?.action()
        }, for: .touchUpInside)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.action = action
        button.overrideUserInterfaceStyle = .dark
        button.tintColor = .white
        var config = UIButton.Configuration.glass()
        config.image = UIImage(
            systemName: symbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        )
        config.baseForegroundColor = .white
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        button.configuration = config
        button.accessibilityLabel = label
    }
}

/// 录屏回放页“…”：复用直播页的 UIButton + 原生 UIMenu，仅去掉“最大录像时间”。
struct NativePlayerMenuButton: UIViewRepresentable {
    let rate: Float
    let fillMode: Int
    let onRate: (Float) -> Void
    let onFill: (Int) -> Void
    let onDebug: () -> Void

    final class Coordinator {
        var onRate: (Float) -> Void
        var onFill: (Int) -> Void
        var onDebug: () -> Void
        var lastRate: Float?
        var lastFillMode: Int?

        init(owner: NativePlayerMenuButton) {
            onRate = owner.onRate
            onFill = owner.onFill
            onDebug = owner.onDebug
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(owner: self)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.overrideUserInterfaceStyle = .dark
        button.tintColor = .white
        var config = UIButton.Configuration.glass()
        config.image = UIImage(
            systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        )
        config.baseForegroundColor = .white
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        config.indicator = .none
        button.configuration = config
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = "更多操作"
        context.coordinator.lastRate = rate
        context.coordinator.lastFillMode = fillMode
        button.menu = makeMenu(coordinator: context.coordinator)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.onRate = onRate
        context.coordinator.onFill = onFill
        context.coordinator.onDebug = onDebug
        // `current` refreshes every 0.25s and re-renders the parent. Reassigning
        // `menu` on those ticks tears down an open submenu; only rebuild when a
        // checked option actually changes.
        guard context.coordinator.lastRate != rate
                || context.coordinator.lastFillMode != fillMode else { return }
        context.coordinator.lastRate = rate
        context.coordinator.lastFillMode = fillMode
        button.menu = makeMenu(coordinator: context.coordinator)
    }

    private func makeMenu(coordinator: Coordinator) -> UIMenu {
        func image(_ name: String, _ size: CGFloat = 18, _ weight: UIImage.SymbolWeight = .regular) -> UIImage? {
            UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))
        }

        let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
        let speedActions = rates.map { value in
            let title = String(format: "%g", Double(value)) + "x"
            let selected = abs(rate - value) < 0.001
            return UIAction(
                title: title,
                image: image("gauge.with.dots.needle.67percent", 17),
                state: selected ? .on : .off
            ) { [weak coordinator] _ in
                coordinator?.onRate(value)
            }
        }
        let speedTitle = String(format: "%g", Double(rate)) + "x"
        let speedMenu = UIMenu(
            title: "播放倍速 (\(speedTitle))",
            image: image("gauge.with.dots.needle.67percent", 18),
            children: speedActions
        )

        let fillOptions: [(String, String)] = [
            ("rectangle.inset.filled", "适应"),
            ("rectangle.fill", "填充"),
            ("arrow.up.left.and.arrow.down.right", "拉伸"),
        ]
        let fillActions = fillOptions.enumerated().map { index, option in
            UIAction(
                title: option.1,
                image: image(option.0, 17),
                state: fillMode == index ? .on : .off
            ) { [weak coordinator] _ in
                coordinator?.onFill(index)
            }
        }
        let fillName = fillMode == 0 ? "适应" : (fillMode == 1 ? "填充" : "拉伸")
        let fillMenu = UIMenu(
            title: "画面填充（\(fillName)）",
            image: image("rectangle.inset.filled", 18),
            children: fillActions
        )

        let debugAction = UIAction(
            title: "调试信息",
            image: image("waveform.path.ecg", 17)
        ) { [weak coordinator] _ in
            coordinator?.onDebug()
        }
        return UIMenu(children: [speedMenu, fillMenu, debugAction])
    }
}

/// 录屏回放调试面板的静态媒体信息；只承载 AVFoundation 可提供的本地文件参数。
struct RecordMediaInfo: Equatable {
    var width: Int = 0
    var height: Int = 0
    var nominalFPS: Double = 0
    var videoCodec: String = "--"
    var audioCodec: String = "--"
    var color: String = "--"

    static func load(from url: URL) -> RecordMediaInfo {
        let asset = AVURLAsset(url: url)
        var info = RecordMediaInfo()
        for track in asset.tracks {
            if track.mediaType == .video {
                let transformed = track.naturalSize.applying(track.preferredTransform)
                info.width = Int(abs(transformed.width).rounded())
                info.height = Int(abs(transformed.height).rounded())
                info.nominalFPS = Double(track.nominalFrameRate)
                for case let format as CMFormatDescription in track.formatDescriptions {
                    if info.videoCodec == "--" {
                        info.videoCodec = codecName(for: format)
                    }
                    if info.color == "--" {
                        info.color = colorName(for: format)
                    }
                }
            } else if track.mediaType == .audio && info.audioCodec == "--" {
                for case let format as CMFormatDescription in track.formatDescriptions {
                    info.audioCodec = codecName(for: format)
                    if info.audioCodec != "--" { break }
                }
            }
        }
        return info
    }

    private static func fourCC(_ value: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func codecName(for format: CMFormatDescription) -> String {
        let raw = fourCC(CMFormatDescriptionGetMediaSubType(format)).lowercased()
        switch raw {
        case "mp4a": return "aac"
        case "": return "--"
        default: return raw
        }
    }

    private static func colorName(for format: CMFormatDescription) -> String {
        guard let extensions = CMFormatDescriptionGetExtensions(format) as NSDictionary? else {
            return "--"
        }
        if let matrix = extensions[kCVImageBufferYCbCrMatrixKey] as? String, !matrix.isEmpty {
            return matrix
        }
        if let primaries = extensions[kCVImageBufferColorPrimariesKey] as? String, !primaries.isEmpty {
            return primaries
        }
        return "--"
    }
}

enum RecordPlaybackDiagnostics {
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    static func rows(url: URL,
                     player: AVPlayer,
                     playerLayer: AVPlayerLayer?,
                     current: Double,
                     duration: Double,
                     info: RecordMediaInfo,
                     now: Date = Date()) -> [(String, String)] {
        let item = player.currentItem
        let viewport = playerLayer?.bounds.size ?? .zero
        let dropped = item?.accessLog()?.events.last?.numberOfDroppedVideoFrames ?? 0

        var bufferedEnd: Double = 0
        for value in item?.loadedTimeRanges ?? [] {
            let range = value.timeRangeValue
            let start = CMTimeGetSeconds(range.start)
            let length = CMTimeGetSeconds(range.duration)
            guard start.isFinite, length.isFinite else { continue }
            bufferedEnd = max(bufferedEnd, start + length)
        }
        let bufferHealth = max(0, bufferedEnd - current)
        let preload = duration > 0 ? min(100, max(0, bufferedEnd / duration * 100)) : 0

        let currentTrackFPS = item?.tracks.first(where: { $0.assetTrack?.mediaType == .video })?.currentVideoFrameRate
        let fps = (currentTrackFPS ?? 0) > 0 ? Double(currentTrackFPS ?? 0) : info.nominalFPS
        let source = info.width > 0 && info.height > 0 ? "\(info.width)x\(info.height)" : "--"
        let currentVideo = info.width > 0 && info.height > 0
            ? "\(info.width)x\(info.height)@\(String(format: "%.1f", fps))"
            : "--"
        let memory = memoryMB()
        let memoryText = memory.map { "\($0.used) MB 已用 · \($0.headroom) MB 可用" } ?? "--"

        return [
            ("条目 ID", url.lastPathComponent),
            ("帧率", String(format: "%.1f fps", fps)),
            ("视口 / 丢帧", "\(Int(viewport.width.rounded()))x\(Int(viewport.height.rounded())) / \(dropped) 丢帧"),
            ("当前 / 来源", "\(currentVideo) / \(source)"),
            ("编码格式", "\(info.videoCodec) / \(info.audioCodec)"),
            ("色彩空间", info.color),
            ("连接速度", "本地 I/O"),
            ("网络活动", "本地文件"),
            ("缓冲时长", String(format: "%.2f 秒", bufferHealth)),
            ("预加载进度", String(format: "%.0f%%", preload)),
            ("内存占用", memoryText),
            ("日期", dateFormatter.string(from: now)),
        ]
    }

    private static func memoryMB() -> (used: Int, headroom: Int)? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let total = Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
        let used = Int(info.resident_size / 1024 / 1024)
        return (used, max(0, total - used))
    }
}

/// 录屏回放页调试面板：固定深色玻璃 UI 对齐直播页，参数按本地回放截图。
struct RecordDebugPanel: View {
    let rows: [(String, String)]
    let maxWidth: CGFloat
    let onCopy: () -> Void
    let onClose: () -> Void

    private var panelWidth: CGFloat {
        let rowFont = UIFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: rowFont]
        let labelWidth = rows.map {
            ceil(($0.0 as NSString).size(withAttributes: attributes).width)
        }.max() ?? 0
        // 超长文件名让它换行，不用它的单行宽度撑面板；给 value 一个合理期望宽度。
        let gridWidth = labelWidth + 12 + 200 + 28
        return min(maxWidth, max(280, gridWidth))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.30, blue: 0.40))
                Text("调试信息")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 8)
                Button(action: onCopy) {
                    Text("复制日志")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 8)
                        .frame(height: 30)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制录屏日志")
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭调试面板")
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(row.0)
                            .frame(minWidth: 88, alignment: .trailing)
                        Text(row.1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.system(size: 10.5, weight: .regular, design: .monospaced))
            .foregroundStyle(Color.white.opacity(0.88))
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 14)
        }
        .frame(width: panelWidth)
        .background(PlayerGlassSurface(radiusRule: .fixed(24)))
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

/// 固定深色媒体 Toast，外观与直播页 toastGlass 一致。
struct PlayerMediaToast: View {
    let text: String
    var symbol: String?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol ?? FeedbackTone(text).symbol)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 18, height: 18)
            Text(text)
                .font(.system(size: 13.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 42)
        .background(PlayerGlassSurface(radiusRule: .capsule))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("提示")
        .accessibilityValue(text)
    }
}

struct RecordPlaybackRequest: Identifiable, Hashable {
    let url: URL
    let files: [URL]
    var startTime: Double? = nil
    var id: String { url.path }
}

/// 录屏回放手势区域：复用直播页顶部区域公式，底部进度区与顶部同宽同高，
/// 中间亮度/音量区使用剩余高度，因此比直播页更紧凑。
struct RecordGestureLayout {
    let size: CGSize
    let insets: EdgeInsets
    let bottomPanelFrame: CGRect

    var safeWidth: CGFloat {
        max(0, size.width)
    }

    var topBarY: CGFloat {
        // GeometryReader is already laid out inside the safe area. Convert the
        // live page's screen-space `max(safeTop + 4, 16)` to this local space.
        max(4, 16 - insets.top)
    }

    var verticalCenterCorrection: CGFloat {
        -(insets.top - insets.bottom) / 2
    }

    var hiddenTopOffset: CGFloat {
        -(insets.top + topBarY + 44 + 8)
    }

    var hiddenLeadingOffset: CGFloat {
        -(insets.leading + 16 + 44 + 8)
    }

    var hiddenBottomOffset: CGFloat {
        let panelHeight = bottomPanelFrame.height > 0 ? bottomPanelFrame.height : 106
        return insets.bottom + bottomPanelBottomInset + panelHeight + 8
    }

    var capsuleMaxWidth: CGFloat {
        min(300, max(150, safeWidth - 32 - 44 * 2 - 20))
    }

    var bottomPanelBottomInset: CGFloat {
        DockLayout.anchorCenterFromBottom(inset: insets.bottom)
            - (12 + DockLayout.controlHeight / 2)
            - insets.bottom
    }

    private var guideTop: CGFloat {
        topBarY + 44 + 18
    }

    private var guideBottom: CGFloat {
        let measuredTop = bottomPanelFrame.height > 0
            ? bottomPanelFrame.minY - 16
            : size.height - 180
        return max(guideTop + 202, measuredTop)
    }

    private var guideTotal: CGFloat {
        max(100, guideBottom - guideTop)
    }

    private var edgeZoneHeight: CGFloat {
        max(58, min(138, guideTotal * 0.205))
    }

    private var zoneGap: CGFloat {
        max(8, min(18, guideTotal * 0.026))
    }

    var topZone: CGRect {
        CGRect(x: 20, y: guideTop,
               width: max(0, safeWidth - 40), height: edgeZoneHeight)
    }

    var progressZone: CGRect {
        CGRect(x: 20, y: guideBottom - edgeZoneHeight,
               width: max(0, safeWidth - 40), height: edgeZoneHeight)
    }

    var lowerZone: CGRect {
        let top = topZone.maxY + zoneGap
        let bottom = progressZone.minY - zoneGap
        return CGRect(x: 20, y: top,
                      width: max(0, safeWidth - 40), height: max(70, bottom - top))
    }
}

struct RecordBottomPanelFrameKey: PreferenceKey {
    static var defaultValue: CGRect { .zero }

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.height > 0 { value = next }
    }
}

struct RecordPlaylistSheetView: View {
    let files: [URL]
    let currentURL: URL
    let onPick: (URL) -> Void

    var body: some View {
        ZStack {
            PlayerGlassSurface(radiusRule: .fixed(0), showsRimAndShadow: false)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "list.bullet.rectangle")
                    Text("播放列表").font(.headline)
                }
                .foregroundStyle(Theme.playerChromeForeground)
                .padding(.top, 16)

                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                        GridItem(.flexible(), spacing: 14)],
                              spacing: 14) {
                        ForEach(files, id: \.self) { file in
                            Button {
                                onPick(file)
                            } label: {
                                RecordPlaylistCoverCard(url: file, isCurrent: file == currentURL)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("切换到 \(file.lastPathComponent)")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct RecordPlaylistCoverCard: View {
    let url: URL
    let isCurrent: Bool
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            GeometryReader { proxy in
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.cardRadius).fill(Theme.cardFill)
                    artwork(width: proxy.size.width, height: proxy.size.height)

                    if isCurrent {
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 46, weight: .semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.24, blue: 0.42))
                            .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                            .accessibilityLabel("正在播放")
                    }

                    LinearGradient(colors: [.clear, .black.opacity(0.78)],
                                   startPoint: .top, endPoint: .bottom)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
            }
            .frame(height: 150)

            VStack {
                Spacer()
                HStack {
                    Text(url.lastPathComponent)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(10)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 150)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .task(id: url) {
            CaptureStore.shared.thumbnailAsync(for: url) { loaded in
                image = loaded
            }
        }
    }

    @ViewBuilder
    private func artwork(width: CGFloat, height: CGFloat) -> some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height)
                .clipped()
        } else {
            ZStack {
                LinearGradient(colors: [Color(hex: 0x22242A), Color(hex: 0x0B0B0D)],
                               startPoint: .top, endPoint: .bottom)
                if !isCurrent {
                    Image(systemName: "play.rectangle.fill")
                        .font(.system(size: 30, weight: .regular))
                        .foregroundStyle(.white.opacity(0.14))
                }
            }
            .frame(width: width, height: height)
        }
    }
}

/// 录屏回放页手势图例：顶部下拉关闭、左亮度、右音量、底部进度。
struct RecordGestureGuide: UIViewRepresentable {
    let topZone: CGRect
    let lowerZone: CGRect
    let progressZone: CGRect

    func makeUIView(context: Context) -> LiveGestureGuideView {
        let view = LiveGestureGuideView()
        view.backgroundColor = .clear
        view.topTitle = "下拉关闭"
        view.isHidden = false
        view.alpha = 1
        return view
    }

    func updateUIView(_ view: LiveGestureGuideView, context: Context) {
        view.topTitle = "下拉关闭"
        view.topZone = topZone
        view.lowerZone = lowerZone
        view.progressZone = progressZone
        view.isHidden = false
        view.alpha = 1
    }
}

/// AVPlayerLayer 的 PiP 回调：只负责把系统受理/失败/结束状态回传给回放页。
final class RecordPlaybackPiPDelegate: NSObject, AVPictureInPictureControllerDelegate {
    var onWillStart: (() -> Void)?
    var onDidStart: (() -> Void)?
    var onFailed: ((String) -> Void)?
    var onDidStop: (() -> Void)?
    var onRestore: (() -> Void)?

    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        onWillStart?()
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        onDidStart?()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        onFailed?(error.localizedDescription)
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        onDidStop?()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        onRestore?()
        completionHandler(true)
    }
}

struct RecordPlaybackRestoreRequest: Identifiable {
    let id = UUID()
    let url: URL
    let files: [URL]
    let startTime: Double?
}

/// 退出型 PiP 的页面外保活：页面 dismiss 后继续持有 AVPlayer、AVPlayerLayer 与
/// AVPictureInPictureController；系统恢复界面时发回同一录像与播放位置。
final class RecordPlaybackPiPSession: ObservableObject {
    static let shared = RecordPlaybackPiPSession()

    @Published var pendingRestore: RecordPlaybackRestoreRequest?
    private var retainedPlayer: AVPlayer?
    private var retainedLayer: AVPlayerLayer?
    private var retainedController: AVPictureInPictureController?
    private var retainedDelegate: RecordPlaybackPiPDelegate?
    private var files: [URL] = []
    private var url: URL?
    private var restoring = false

    private init() {}

    func adopt(player: AVPlayer,
               layer: AVPlayerLayer,
               controller: AVPictureInPictureController,
               files: [URL],
               url: URL) {
        retainedPlayer = player
        retainedLayer = layer
        retainedController = controller
        self.files = files
        self.url = url
        restoring = false

        let delegate = RecordPlaybackPiPDelegate()
        delegate.onRestore = { [weak self] in
            self?.prepareRestore()
        }
        delegate.onDidStop = { [weak self] in
            self?.releaseAfterStop()
        }
        retainedDelegate = delegate
        controller.delegate = delegate
        RecordAppLog.shared.log("录屏回放 PiP 退出保活：\(url.lastPathComponent)")
    }

    private func prepareRestore() {
        guard let player = retainedPlayer, let url else { return }
        restoring = true
        let seconds = player.currentTime().seconds
        let start = seconds.isFinite && seconds > 0 ? seconds : nil
        pendingRestore = RecordPlaybackRestoreRequest(url: url, files: files, startTime: start)
        RecordAppLog.shared.log("录屏回放 PiP 恢复界面：start=\(start.map { String(format: "%.2f", $0) } ?? "0")")
    }

    private func releaseAfterStop() {
        let wasRestoring = restoring
        retainedPlayer?.pause()
        retainedLayer = nil
        retainedController = nil
        retainedDelegate = nil
        retainedPlayer = nil
        files = []
        url = nil
        restoring = false
        if !wasRestoring {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        RecordAppLog.shared.log("录屏回放 PiP 保活结束 restoring=\(wasRestoring)")
    }
}
