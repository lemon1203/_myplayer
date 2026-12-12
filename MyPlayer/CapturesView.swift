import SwiftUI
import AVFoundation
import Photos

/// 截图与录制的本地管理。
/// 文件都留在 App 的 Documents 里，只有用户手动点「保存到相册」才导出。
final class CaptureStore: ObservableObject {
    static let shared = CaptureStore()

    @Published var shots: [URL] = []
    @Published var records: [URL] = []

    private let fm = FileManager.default

    private var docs: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    var shotsDir: URL { docs.appendingPathComponent("shots") }
    var recordsDir: URL { docs.appendingPathComponent("rec") }

    private init() {
        ensureDirs()
        reload()
    }

    private func ensureDirs() {
        for d in [shotsDir, recordsDir] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    func reload() {
        shots = list(shotsDir)
        records = list(recordsDir)
    }

    private func list(_ dir: URL) -> [URL] {
        let files = (try? fm.contentsOfDirectory(at: dir,
                                                 includingPropertiesForKeys: [.creationDateKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        return files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return a > b
        }
    }

    // MARK: - 截图

    func addShot(_ image: UIImage) -> URL? {
        ensureDirs()
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let rnd = Int.random(in: 1000...9999)
        let url = shotsDir.appendingPathComponent("shot_\(ms)_\(rnd).jpg")
        guard let data = image.jpegData(compressionQuality: 0.9) else { return nil }
        try? data.write(to: url)
        reload()
        return url
    }

    // MARK: - 录制

    func newRecordPath() -> URL {
        ensureDirs()
        // 用毫秒 + 4 位随机数，避免多路同时录制时文件名相同互相覆盖
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let rnd = Int.random(in: 1000...9999)
        return recordsDir.appendingPathComponent("rec_\(ms)_\(rnd).ts")
    }

    // MARK: - 导出 / 删除

    /// 录像导出到相册。
    /// 录制用的是 MPEG-TS，系统相册不认这个容器，先转成 mp4 再存。
    func exportRecord(_ url: URL, progress: @escaping (String) -> Void,
                      completion: @escaping (Bool, String) -> Void) {
        let ext = url.pathExtension.lowercased()
        if ext == "mp4" || ext == "mov" {
            saveToAlbum(url) { ok in
                completion(ok, ok ? "已存入相册" : "保存失败")
            }
            return
        }
        progress("正在转换…")
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetPassthrough) else {
            completion(false, "这个录像格式无法转换")
            return
        }
        let out = fm.temporaryDirectory
            .appendingPathComponent("export_\(Int(Date().timeIntervalSince1970 * 1000)).mp4")
        session.outputURL = out
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = false
        session.exportAsynchronously {
            DispatchQueue.main.async {
                guard session.status == .completed else {
                    completion(false, "转换失败（\(session.status.rawValue)）")
                    return
                }
                self.saveToAlbum(out) { ok in
                    try? self.fm.removeItem(at: out)
                    completion(ok, ok ? "已存入相册" : "保存失败")
                }
            }
        }
    }

    func saveToAlbum(_ url: URL, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let ext = url.pathExtension.lowercased()
            if ext == "jpg" || ext == "png" {
                if let img = UIImage(contentsOfFile: url.path) {
                    UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                    DispatchQueue.main.async { completion(true) }
                } else {
                    DispatchQueue.main.async { completion(false) }
                }
            } else {
                PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                } completionHandler: { ok, _ in
                    DispatchQueue.main.async { completion(ok) }
                }
            }
        }
    }

    func delete(_ url: URL) {
        try? fm.removeItem(at: url)
        reload()
    }

    func sizeText(_ url: URL) -> String {
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        let mb = Double(size) / 1048576.0
        return mb >= 1 ? String(format: "%.1f MB", mb) : String(format: "%.0f KB", mb * 1024)
    }

    func dateText(_ url: URL) -> String {
        let d = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }

    func thumbnail(for url: URL) -> UIImage? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320, height: 180)
        if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
            return UIImage(cgImage: cg)
        }
        return nil
    }
}

/// 预览用：URL 不是 Identifiable，包一层
struct PreviewItem: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - 截图册

struct ShotsView: View {
    @ObservedObject private var store = CaptureStore.shared
    @State private var toast: String?
    @State private var preview: PreviewItem?

    private let cols = [GridItem(.flexible(), spacing: 4),
                        GridItem(.flexible(), spacing: 4),
                        GridItem(.flexible(), spacing: 4)]

    var body: some View {
        ZStack(alignment: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("截图册")
                        .font(.largeTitle.weight(.bold))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 20)
                        .padding(.top, 14)

                    if store.shots.isEmpty {
                        emptyBlock
                    } else {
                        LazyVGrid(columns: cols, spacing: 4) {
                            ForEach(store.shots, id: \.self) { url in
                                shotCell(url)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.bottom, 110)
            }
            .scrollIndicators(.hidden)
            .onAppear { store.reload() }

            if let t = toast { toastView(t) }
        }
        .fullScreenCover(item: $preview) { p in
            ShotPreview(url: p.url, all: store.shots, onToast: { flash($0) })
        }
    }

    /// 正方形格子：Color.clear 定尺寸，overlay 填图，clipShape 裁剪
    private func shotCell(_ url: URL) -> some View {
        Color.black.opacity(0.9)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let img = UIImage(contentsOfFile: url.path) {
                    // 按图片自身比例完整显示，只留黑边，绝不拉伸
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: Theme.iconInline))
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .overlay(alignment: .bottomLeading) {
                Text(store.dateText(url))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 3))
                    .padding(4)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { preview = PreviewItem(url: url) }
            .contextMenu {
                Button {
                    store.saveToAlbum(url) { ok in flash(ok ? "已存入相册" : "保存失败") }
                } label: { Label("保存到相册", systemImage: "square.and.arrow.down") }
                Button(role: .destructive) {
                    store.delete(url)
                    flash("已删除")
                } label: { Label("删除", systemImage: "trash") }
            }
    }

    private var emptyBlock: some View {
        VStack(spacing: 13) {
            Image(systemName: "photo.on.rectangle")
                .font(.system(size: Theme.iconHero, weight: .ultraLight))
                .foregroundStyle(Color.white.opacity(0.25))
            Text("暂无截图")
                .font(.headline).foregroundStyle(Theme.textPrimary)
            Text("播放时点底部的相机按钮，截图会存在这里\n点缩略图可以放大查看")
                .font(.footnote).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 110)
        .padding(.horizontal, 40)
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .liquidCapsule()
                .padding(.bottom, 96)
        }
        .allowsHitTesting(false)
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { toast = nil }
        }
    }
}

// MARK: - 截图预览

struct ShotPreview: View {
    let url: URL
    let all: [URL]
    var onToast: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var index: Int = 0

    private var currentURL: URL {
        all.isEmpty ? url : all[min(max(index, 0), all.count - 1)]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let img = UIImage(contentsOfFile: currentURL.path) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { v in
                                scale = min(6, max(1, lastScale * v))
                            }
                            .onEnded { _ in
                                lastScale = scale
                                if scale <= 1 {
                                    withAnimation {
                                        offset = .zero
                                        lastOffset = .zero
                                    }
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { v in
                                guard scale > 1 else { return }
                                offset = CGSize(width: lastOffset.width + v.translation.width,
                                                height: lastOffset.height + v.translation.height)
                            }
                            .onEnded { _ in lastOffset = offset }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation {
                            if scale > 1 {
                                scale = 1; lastScale = 1
                                offset = .zero; lastOffset = .zero
                            } else {
                                scale = 2.5; lastScale = 2.5
                            }
                        }
                    }
            }

            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .liquidCircle()
                    }
                    .accessibilityLabel("关闭")

                    Spacer()

                    if all.count > 1 {
                        Text("\(index + 1) / \(all.count)")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .liquidCapsule()
                    }

                    Spacer()

                    Button {
                        CaptureStore.shared.saveToAlbum(currentURL) { ok in
                            onToast(ok ? "已存入相册" : "保存失败")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .liquidCircle()
                    }
                    .accessibilityLabel("保存到相册")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                Spacer()
            }
        }
        .onAppear {
            index = all.firstIndex(of: url) ?? 0
        }
        .gesture(
            DragGesture(minimumDistance: 30)
                .onEnded { v in
                    guard scale <= 1, all.count > 1 else { return }
                    if v.translation.width < -60 {
                        withAnimation { index = min(index + 1, all.count - 1) }
                    } else if v.translation.width > 60 {
                        withAnimation { index = max(index - 1, 0) }
                    }
                }
        )
        .statusBarHidden(true)
    }
}

// MARK: - 录像库

struct RecordsView: View {
    @ObservedObject private var store = CaptureStore.shared
    @State private var toast: String?

    var body: some View {
        ZStack(alignment: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("录像库")
                        .font(.largeTitle.weight(.bold))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 20)
                        .padding(.top, 14)

                    if store.records.isEmpty {
                        emptyBlock
                    } else {
                        VStack(spacing: 8) {
                            ForEach(store.records, id: \.self) { url in
                                recordRow(url)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.bottom, 110)
            }
            .scrollIndicators(.hidden)
            .onAppear { store.reload() }

            if let t = toast { toastView(t) }
        }
    }

    private func recordRow(_ url: URL) -> some View {
        HStack(spacing: 12) {
            // 16:9 缩略图，同样用 overlay + clip 的写法
            Color.white.opacity(0.06)
                .frame(width: 88, height: 50)
                .overlay {
                    if let thumb = store.thumbnail(for: url) {
                        Image(uiImage: thumb).resizable().scaledToFill()
                    } else {
                        Image(systemName: "video.fill")
                            .font(.system(size: Theme.iconInline))
                            .foregroundStyle(.white.opacity(0.3))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(store.dateText(url))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                Text("\(store.sizeText(url)) · \(url.pathExtension.uppercased())")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 4)

            Button {
                store.exportRecord(url, progress: { msg in flash(msg) }) { ok, msg in
                    flash(msg)
                }
            } label: {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: Theme.iconTiny))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("保存到相册")

            Button {
                store.delete(url)
                flash("已删除")
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: Theme.iconTiny))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除")
        }
        .padding(10)
        .background(Color.white.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5)
        )
    }

    private var emptyBlock: some View {
        VStack(spacing: 13) {
            Image(systemName: "video")
                .font(.system(size: Theme.iconHero, weight: .ultraLight))
                .foregroundStyle(Color.white.opacity(0.25))
            Text("暂无录像")
                .font(.headline).foregroundStyle(Theme.textPrimary)
            Text("播放时点底部的录制按钮\n录像存在这里，需要时再手动导出到相册")
                .font(.footnote).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 110)
        .padding(.horizontal, 40)
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .liquidCapsule()
                .padding(.bottom, 96)
        }
        .allowsHitTesting(false)
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { toast = nil }
        }
    }
}
