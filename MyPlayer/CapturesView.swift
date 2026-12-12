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
        let url = shotsDir.appendingPathComponent("shot_\(Int(Date().timeIntervalSince1970)).jpg")
        guard let data = image.jpegData(compressionQuality: 0.9) else { return nil }
        try? data.write(to: url)
        reload()
        return url
    }

    // MARK: - 录制

    func newRecordPath() -> URL {
        ensureDirs()
        return recordsDir.appendingPathComponent("rec_\(Int(Date().timeIntervalSince1970)).ts")
    }

    // MARK: - 导出 / 删除

    func saveToAlbum(_ url: URL, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            if url.pathExtension.lowercased() == "jpg" || url.pathExtension.lowercased() == "png" {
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

    /// 录像缩略图（取第一帧）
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

// MARK: - 截图册

struct ShotsView: View {
    @ObservedObject private var store = CaptureStore.shared
    @State private var toast: String?
    @State private var preview: URL?

    private let cols = [GridItem(.flexible(), spacing: 6),
                        GridItem(.flexible(), spacing: 6),
                        GridItem(.flexible(), spacing: 6)]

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
                        emptyBlock(icon: "photo.on.rectangle",
                                   title: "暂无截图",
                                   detail: "播放时点底部的相机按钮，截图会存在这里")
                    } else {
                        LazyVGrid(columns: cols, spacing: 6) {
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
    }

    private func shotCell(_ url: URL) -> some View {
        ZStack(alignment: .bottom) {
            if let img = UIImage(contentsOfFile: url.path) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .aspectRatio(9.0 / 16.0, contentMode: .fit)
                    .clipped()
            } else {
                RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06))
                    .aspectRatio(9.0 / 16.0, contentMode: .fit)
            }

            LinearGradient(colors: [.clear, .black.opacity(0.7)],
                           startPoint: .center, endPoint: .bottom)
                .frame(height: 40)
                .overlay(alignment: .bottomLeading) {
                    Text(store.sizeText(url))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 6).padding(.bottom, 4)
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { preview = url }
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

    // MARK: 组件

    private func emptyBlock(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: Theme.iconHero, weight: .ultraLight))
                .foregroundStyle(Color.white.opacity(0.25))
            Text(title)
                .font(.headline).foregroundStyle(Theme.textPrimary)
            Text(detail)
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
                        VStack(spacing: 13) {
                            Image(systemName: "video")
                                .font(.system(size: Theme.iconHero, weight: .ultraLight))
                                .foregroundStyle(Color.white.opacity(0.25))
                            Text("暂无录像")
                                .font(.headline).foregroundStyle(Theme.textPrimary)
                            Text("播放时点底部的录制按钮，录像会存在这里\n需要时再手动导出到相册")
                                .font(.footnote).foregroundStyle(Theme.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 110)
                        .padding(.horizontal, 40)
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
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                if let thumb = store.thumbnail(for: url) {
                    Image(uiImage: thumb)
                        .resizable().scaledToFill()
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                } else {
                    Image(systemName: "video.fill")
                        .font(.system(size: Theme.iconInline))
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .frame(width: 88, height: 52)

            VStack(alignment: .leading, spacing: 3) {
                Text(url.lastPathComponent)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text(store.sizeText(url))
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 4)
            Button {
                store.saveToAlbum(url) { ok in flash(ok ? "已存入相册" : "保存失败") }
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
