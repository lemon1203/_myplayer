import SwiftUI
import AVFoundation
import AVKit
import Combine
import Photos
import UIKit

private func higAnimate(_ reduceMotion: Bool,
                        _ animation: Animation = .default,
                        _ changes: () -> Void) {
    if reduceMotion {
        changes()
    } else {
        withAnimation(animation) {
            changes()
        }
    }
}

/// 媒体库存储：截图与录像
final class CaptureStore: ObservableObject {
    static let shared = CaptureStore()

    enum Kind { case shots, records }

    @Published var shots: [URL] = []
    @Published var records: [URL] = []
    /// 隐藏媒体的元数据索引（键为 `shots/文件名` 或 `rec/文件名`），独立于源条目继续存在。
    @Published private(set) var hiddenKeys: Set<String> = []
    /// 已移出列表但仍在撤销窗口内的 URL；reload 时仍排除，离页再回来不会“复活”。
    private var pendingUndoDelete: Set<URL> = []

    private let fm = FileManager.default
    private var docs: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    var shotsDir: URL { docs.appendingPathComponent("shots") }
    var recordsDir: URL { docs.appendingPathComponent("rec") }
    private var visibilityFile: URL { docs.appendingPathComponent("capture_visibility.json") }

    private init() {
        ensureDirs()
        loadVisibility()
        reload()
        // 一次性迁移：升级前已存在的隐藏条目，其历史录制/截图也归入隐藏；之后尊重用户显式恢复，不反复改回。
        let migrationKey = "captureHiddenInheritanceMigratedV1"
        if !UserDefaults.standard.bool(forKey: migrationKey) {
            let tags = Set(StreamStore.shared.items.filter { $0.isHidden }
                .map { String($0.url.stableHash.prefix(8)) })
            hideArtifacts(fromSourceTags: tags)
            UserDefaults.standard.set(true, forKey: migrationKey)
        }
    }

    private func visibilityKey(_ url: URL) -> String {
        url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
    }

    private func loadVisibility() {
        guard let data = try? Data(contentsOf: visibilityFile),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return }
        hiddenKeys = Set(list)
    }

    private func saveVisibility() {
        guard let data = try? JSONEncoder().encode(hiddenKeys.sorted()) else { return }
        try? data.write(to: visibilityFile, options: .atomic)
    }

    func isHidden(_ url: URL) -> Bool {
        hiddenKeys.contains(visibilityKey(url))
    }

    func items(_ kind: Kind, scope: LibraryScope) -> [URL] {
        let source = kind == .shots ? shots : records
        return source.filter { scope.includes(isHidden: isHidden($0)) }
    }

    private func markHiddenIfNeeded(_ url: URL, isHiddenSource: Bool) {
        guard isHiddenSource else { return }
        var next = hiddenKeys
        next.insert(visibilityKey(url))
        if next != hiddenKeys {
            hiddenKeys = next
            saveVisibility()
        }
    }

    private func forgetVisibility(_ urls: [URL]) {
        var next = hiddenKeys
        for url in urls { next.remove(visibilityKey(url)) }
        if next != hiddenKeys {
            hiddenKeys = next
            saveVisibility()
        }
    }

    private func ensureDirs() {
        for d in [shotsDir, recordsDir] {
            if !fm.fileExists(atPath: d.path) {
                try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            }
        }
    }

    func reload() {
        shots = list(shotsDir)
        records = list(recordsDir)
    }

    private func list(_ dir: URL) -> [URL] {
        let items = (try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles])) ?? []
        return items.filter { !pendingUndoDelete.contains($0) }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return da > db
        }
    }

    // MARK: 写入

    @discardableResult
    func addShot(_ image: UIImage, tag: String = "", room: String = "",
                 isHiddenSource: Bool = false) -> URL? {
        ensureDirs()
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let rnd = Int.random(in: 1000...9999)
        let prefix = tag.isEmpty ? "shot" : "shot_\(tag)_\(room.isEmpty ? "x" : room)"
        let url = shotsDir.appendingPathComponent("\(prefix)_\(ms)_\(rnd).jpg")
        guard let data = image.jpegData(compressionQuality: 0.92) else { return nil }
        do {
            try data.write(to: url, options: .atomic)
            markHiddenIfNeeded(url, isHiddenSource: isHiddenSource)
            reload()
            return url
        } catch {
            return nil
        }
    }

    func newRecordPath(tag: String = "") -> URL {
        ensureDirs()
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let rnd = Int.random(in: 1000...9999)
        let prefix = tag.isEmpty ? "rec" : "rec_\(tag)"
        return recordsDir.appendingPathComponent("\(prefix)_\(ms)_\(rnd).ts")
    }

    func registerRecording(_ url: URL, isHiddenSource: Bool) {
        markHiddenIfNeeded(url, isHiddenSource: isHiddenSource)
    }

    /// 源条目移出首页时，将它已经产生的截图/录像一并归入隐藏；恢复源条目不自动公开历史媒体。
    func hideArtifacts(fromSourceTags tags: Set<String>) {
        guard !tags.isEmpty else { return }
        let matches = (shots + records).filter { tags.contains(tag(of: $0)) }
        var next = hiddenKeys
        for url in matches { next.insert(visibilityKey(url)) }
        if next != hiddenKeys {
            hiddenKeys = next
            saveVisibility()
            AppLog.shared.log("衍生媒体继承隐藏：\(matches.count) 个")
        }
    }

    /// 按条目哈希删除它的录像或截图（对应长按菜单的"删除录像 / 删除截图"）
    func deleteMedia(tag: String, kind: Kind) {
        guard !tag.isEmpty else { return }
        let dir = kind == .shots ? shotsDir : recordsDir
        for u in list(dir) where u.lastPathComponent.contains("_\(tag)_") {
            try? fm.removeItem(at: u)
            forgetVisibility([u])
        }
        reload()
    }

    /// 两种一起删（彻底删除时用）
    func deleteAllMedia(tag: String) {
        deleteMedia(tag: tag, kind: .records)
        deleteMedia(tag: tag, kind: .shots)
    }

    // MARK: 删除

    func delete(_ url: URL) {
        try? fm.removeItem(at: url)
        forgetVisibility([url])
        reload()
    }

    func delete(_ urls: [URL]) {
        for u in urls { try? fm.removeItem(at: u) }
        forgetVisibility(urls)
        pendingUndoDelete.subtract(urls)
        reload()
    }

    func beginUndoDelete(_ urls: [URL]) {
        pendingUndoDelete.formUnion(urls)
    }

    func cancelUndoDelete(_ urls: [URL]) {
        pendingUndoDelete.subtract(urls)
    }

    func deleteAll(_ kind: Kind, scope: LibraryScope = .normal) {
        let dir = kind == .shots ? shotsDir : recordsDir
        let target = Set(items(kind, scope: scope))
        let targets = list(dir).filter { target.contains($0) }
        for u in targets { try? fm.removeItem(at: u) }
        forgetVisibility(targets)
        reload()
    }

    // MARK: 信息

    func sizeBytes(_ url: URL) -> Int64 {
        let v = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(v?.fileSize ?? 0)
    }

    func sizeText(_ url: URL) -> String {
        let b = Double(sizeBytes(url))
        if b >= 1024 * 1024 * 1024 { return String(format: "%.2f GB", b / 1024 / 1024 / 1024) }
        if b >= 1024 * 1024 { return String(format: "%.1f MB", b / 1024 / 1024) }
        return String(format: "%.0f KB", max(1, b / 1024))
    }

    func totalSize(_ kind: Kind, scope: LibraryScope? = nil) -> Int64 {
        let source = kind == .shots ? shots : records
        let target = scope.map { s in source.filter { s.includes(isHidden: isHidden($0)) } } ?? source
        return target.reduce(0) { $0 + sizeBytes($1) }
    }

    func totalText(_ kind: Kind, scope: LibraryScope = .normal) -> String {
        let b = Double(totalSize(kind, scope: scope))
        if b >= 1024 * 1024 * 1024 { return String(format: "%.2f GB", b / 1024 / 1024 / 1024) }
        if b >= 1024 * 1024 { return String(format: "%.1f MB", b / 1024 / 1024) }
        return String(format: "%.0f KB", b / 1024)
    }

    // MARK: 按房间(标签)分组

    /// 从文件名取 tag（录像新/旧格式 + 截图）
    func tag(of url: URL) -> String {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_")
        // rec_seg_<tag>_... → tag 在 index 2；rec_<tag>_... / shot_<tag>_... → index 1
        if parts.count >= 4 {
            if parts.count >= 5, parts[0] == "rec", parts[1] == "seg" { return String(parts[2]) }
            return String(parts[1])
        }
        return ""
    }

    /// 从录像/截图文件名取固化的房间号（新格式才有；旧格式返回空）
    func room(of url: URL) -> String {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_")
        if parts[0] == "rec", parts.count >= 5 { return String(parts[2]) }
        if parts[0] == "rec", parts[1] == "seg", parts.count >= 6 { return String(parts[3]) }
        if parts[0] == "shot", parts.count >= 5 { return String(parts[2]) }
        return ""
    }

    /// 分组结果：tag + 该组文件 + 显示名
    struct Group: Identifiable {
        let tag: String
        let urls: [URL]
        let name: String
        var id: String { tag }
        var latest: Date {
            urls.compactMap { try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate }.max() ?? .distantPast
        }
    }

    /// 按 tag 分组，并从列表按 url 反查房间/主播名
    func groups(_ kind: Kind, scope: LibraryScope = .normal) -> [Group] {
        let files = items(kind, scope: scope)
        var byTag: [String: [URL]] = [:]
        for u in files { byTag[tag(of: u), default: []].append(u) }
        let items = StreamStore.shared.items
        return byTag.map { t, urls -> Group in
            let name: String
            if t.isEmpty {
                name = "其他"
            } else {
                // 房间号从录像文件名固化读取（删链接后仍保留）；截图无 room 则查 item
                let savedRoom = urls.compactMap { self.room(of: $0) }.first(where: { !$0.isEmpty })
                let displayFromItem = items.first(where: { $0.url.stableHash.prefix(8) == t })?.displayName
                if let room = savedRoom, room != "x" {
                    // 房间号 + 最早录像日期，固化且可区分
                    let firstDate = urls.compactMap { try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate }.min() ?? Date()
                    let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"
                    name = "\(room) · \(df.string(from: firstDate))"
                } else if let display = displayFromItem {
                    name = display
                } else {
                    name = t
                }
            }
            return Group(tag: t, urls: urls, name: name)
        }.sorted { $0.latest > $1.latest }
    }

    func dateText(_ url: URL) -> String {
        let d = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }

    func duration(of url: URL) -> Double {
        let asset = AVURLAsset(url: url)
        let s = asset.duration.seconds
        return s.isFinite ? s : 0
    }

    /// 异步生成缩略图（对应 PXThumbnailEngine 里的 generateCGImagesAsynchronously）
    func thumbnailAsync(for url: URL, maxSize: CGSize = CGSize(width: 480, height: 300),
                        completion: @escaping (UIImage?) -> Void) {
        let key = (url.path + "|" + String((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)) as NSString
        if let hit = VideoThumbCache.shared.object(forKey: key) {
            completion(hit)
            return
        }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = maxSize
        let time = CMTime(seconds: 1, preferredTimescale: 600)
        gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, cg, _, _, _ in
            DispatchQueue.main.async {
                guard let cg = cg else { completion(nil); return }
                let img = UIImage(cgImage: cg)
                VideoThumbCache.shared.setObject(img, forKey: key)
                completion(img)
            }
        }
    }

    /// 同步版本（仍保留给需要立即结果的场合）
    func thumbnail(for url: URL, maxSize: CGSize = CGSize(width: 480, height: 480)) -> UIImage? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = maxSize
        let t = CMTime(seconds: 1, preferredTimescale: 600)
        if let cg = try? gen.copyCGImage(at: t, actualTime: nil) {
            return UIImage(cgImage: cg)
        }
        if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
            return UIImage(cgImage: cg)
        }
        return nil
    }

    // MARK: 导出 / 相册

    /// 录像本身就是可直接播放的 MP4，这里做转封装存相册用。
    /// 输入已是目标 .mp4 时不能再导出到同一路径（那会删掉源文件）。
    func exportRecord(_ url: URL, completion: @escaping (URL?) -> Void) {
        let asset = AVURLAsset(url: url)
        guard asset.tracks(withMediaType: .video).count > 0 else {
            // 文件本身已是有效 mp4，直接用它
            completion(url.pathExtension.lowercased() == "mp4" ? url : nil)
            return
        }
        // 已是 mp4：无需转封装，直接返回原文件
        if url.pathExtension.lowercased() == "mp4" {
            completion(url)
            return
        }
        let out = url.deletingPathExtension().appendingPathExtension("mp4")
        guard out != url else { completion(url); return }
        try? fm.removeItem(at: out)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            completion(nil)
            return
        }
        session.outputURL = out
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        session.exportAsynchronously {
            DispatchQueue.main.async {
                completion(session.status == .completed ? out : nil)
            }
        }
    }

    func saveImageToAlbum(_ image: UIImage, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }) { ok, _ in
                DispatchQueue.main.async { completion(ok) }
            }
        }
    }

    func saveVideoToAlbum(_ url: URL, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, _ in
                DispatchQueue.main.async { completion(ok) }
            }
        }
    }

    /// 批量导出到相册：串行执行（并发太多 PHPhotoLibrary 会失败），返回成功导出的源 URL。
    func exportAllToAlbum(_ urls: [URL], kind: Kind, completion: @escaping ([URL]) -> Void) {
        guard !urls.isEmpty else { completion([]); return }
        var exported: [URL] = []
        func next(_ i: Int) {
            guard i < urls.count else {
                completion(exported)
                return
            }
            let u = urls[i]
            let done: (Bool) -> Void = { success in
                if success { exported.append(u) }
                next(i + 1)
            }
            if kind == .records {
                saveVideoToAlbum(u, completion: done)
            } else if let img = UIImage(contentsOfFile: u.path) {
                saveImageToAlbum(img, completion: done)
            } else {
                done(false)
            }
        }
        next(0)
    }
}

/// iPlayer 文件夹详情页顶部：初始右上进入选择；选择模式左边全选、右边 ⋯ / 退出。
struct CaptureFolderHeader: View {
    let selecting: Bool
    let selectedCount: Int
    let total: Int
    let onBack: () -> Void
    let onEnterSelection: () -> Void
    let onToggleSelectAll: () -> Void
    let onExitSelection: () -> Void
    let onShare: () -> Void
    let onExport: () -> Void
    let onDelete: () -> Void
    let onExportDelete: () -> Void

    @ObservedObject private var tm = ThemeManager.shared

    var body: some View {
        HStack(spacing: 8) {
            PlayerCircleButton(symbol: "chevron.left", label: "返回", tint: Theme.textPrimary, action: onBack)

            if selecting {
                // 只要已有卡片被选中就显示实心主题色 + 白勾；一个都没选时显示主题色圆环勾。
                SelectionToggleButton(label: allSelected ? "取消全选" : "全选",
                                      isOn: selectedCount > 0,
                                      action: onToggleSelectAll,
                                      enabled: total > 0)
            }

            Spacer(minLength: 0)

            Text("详情")
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)

            Spacer(minLength: 0)

            if selecting {
                GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Menu {
                        Button { onShare() } label: {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        Button { onExport() } label: {
                            Label("导出到相册", systemImage: "square.and.arrow.down")
                        }
                        Button(role: .destructive) {
                            onDelete()
                        } label: {
                            Label("永久删除", systemImage: "trash")
                        }
                        Button(role: .destructive) {
                            onExportDelete()
                        } label: {
                            Label("导出到相册并删除", systemImage: "photo")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(selectedCount > 0
                                             ? Theme.accentAccessible
                                             : Theme.textTertiary)
                    }
                    .buttonStyle(.glass)
                    .disabled(selectedCount == 0)
                    .tint(selectedCount > 0 ? Theme.accentAccessible : Theme.textTertiary)
                    .accessibilityLabel("更多操作")

                    Button(action: onExitSelection) {
                        Image(systemName: PlayerChrome.returnSymbol)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Theme.accentAccessible)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("退出选择")
                }
                }
            } else {
                PlayerCircleButton(symbol: "arrow.up.folder", label: "选择内容",
                                   tint: Theme.accentAccessible, action: onEnterSelection)
            }
        }
        .padding(.horizontal, 16).padding(.top, 10)
        .preferredColorScheme(tm.preferredColorScheme)
    }

    private var allSelected: Bool { total > 0 && selectedCount == total }
}

/// 录像缩略图缓存（内存）
final class VideoThumbCache {
    static let shared = NSCache<NSString, UIImage>()
}

/// 异步缩略图视图：先占位，生成好再显示
struct RecordThumb: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let img = image {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Theme.overlay(0.06)
                ProgressView().tint(.white.opacity(0.5))
            }
            Image(systemName: "play.circle.fill")
                .font(.title3)
                .foregroundStyle(.white.opacity(0.85))
                .accessibilityHidden(true)
        }
        .frame(width: 96, height: 64)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            CaptureStore.shared.thumbnailAsync(for: url) { image = $0 }
        }
    }
}

/// 录像文件夹封面：取该组第一段录像的第一帧
struct FolderRecordThumb: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let img = image {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Theme.overlay(0.06)
                Image(systemName: "video.fill")
                    .font(.title.weight(.medium))
                    .foregroundStyle(Theme.accent.opacity(0.6))
                    .accessibilityHidden(true)
            }
        }
        .clipped()
        .task(id: url) {
            CaptureStore.shared.thumbnailAsync(for: url) { image = $0 }
        }
    }
}

// MARK: - 截图册

struct PreviewItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct ShotsView: View {
    @ObservedObject private var store = CaptureStore.shared
    @StateObject private var privacy = PrivacyAccessController.shared
    @State private var showHiddenScope = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var toastCtl = UndoToastController()
    @State private var preview: PreviewItem?
    @State private var selecting = false
    @State private var picked: Set<URL> = []
    @State private var confirmClear = false
    @State private var selectedGroup: CaptureStore.Group?
    @State private var folderDragOffset: CGFloat = 0
    @State private var pendingFolderDelete: CaptureStore.Group?
    @State private var confirmFolderDelete = false
    @State private var sharePayload: SharePayload?
    @State private var pendingDeleteURLs: [URL] = []
    @State private var confirmDeleteURLs = false

    // 系统相册风格：3 列、窄间距
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
    private var scope: LibraryScope { showHiddenScope ? .hidden : .normal }
    private var scopedShots: [URL] { store.items(.shots, scope: scope) }
    private var libraryTitle: String { showHiddenScope ? "隐藏截图" : "截图册" }

    var body: some View {
        NavigationStack {
        ZStack(alignment: .top) {
            homeScroll
                .allowsHitTesting(selectedGroup == nil)
                .accessibilityHidden(selectedGroup != nil)

            if let group = selectedGroup {
                folderDetail(group)
                    .background(Theme.bgGradient.ignoresSafeArea())
                    .shadow(color: .black.opacity(folderDragOffset > 0 ? 0.18 : 0),
                            radius: 12, x: -4)
                    .offset(x: folderDragOffset)
                    .transition(.move(edge: .trailing))
                    .simultaneousGesture(folderBackGesture)
                    .zIndex(1)
            }

            if let t = toastCtl.text {
                Group {
                    if toastCtl.canUndo { undoToastView(t) } else { toastView(t) }
                }
                .zIndex(2)
            }
        }
        .fullScreenCover(item: $preview) { p in
            ShotPreview(url: p.url, all: selectedGroup?.urls ?? scopedShots, onToast: { flash($0) })
        }
        .alert(showHiddenScope ? "清空隐藏截图？" : "清空全部截图？", isPresented: $confirmClear) {
            Button("清空", role: .destructive) {
                store.deleteAll(.shots, scope: scope)
                flash("已清空")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将永久删除当前列表全部 \(scopedShots.count) 张截图，此操作不可撤销。")
        }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(items: payload.items)
        }
        .alert("删除文件夹", isPresented: $confirmFolderDelete) {
            Button("取消", role: .cancel) { pendingFolderDelete = nil }
            Button("删除", role: .destructive) {
                if let g = pendingFolderDelete {
                    stageDelete(g.urls, message: "已删除 \(g.urls.count) 张")
                    selectedGroup = nil
                }
                pendingFolderDelete = nil
            }
        } message: {
            Text("确认要删除「\(pendingFolderDelete?.name ?? "")」里的全部 \(pendingFolderDelete?.urls.count ?? 0) 张截图吗？")
        }
        .alert("删除截图", isPresented: $confirmDeleteURLs) {
            Button("取消", role: .cancel) { pendingDeleteURLs = [] }
            Button("删除", role: .destructive) { performDeleteShots() }
        } message: {
            Text(pendingDeleteURLs.count == 1
                 ? "确认要删除这张截图吗？"
                 : "确认要删除选中的 \(pendingDeleteURLs.count) 张截图吗？")
        }
        .navigationTitle(selectedGroup == nil ? libraryTitle : "详情")
        .navigationBarTitleDisplayMode(selectedGroup == nil ? .large : .inline)
        .background(Theme.bgGradient.ignoresSafeArea())
        .tint(Theme.accentAccessible)
        .toolbar { shotsToolbar }
        .onChange(of: privacy.isUnlocked) { unlocked in
            if !unlocked { resetHiddenScopeForLock() }
        }
        }
    }

    /// 文件夹首页：始终保留在底层，详情页自定义右滑返回时可以实时露出真实首页内容。
    private var homeScroll: some View {
        ZStack {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(store.totalText(.shots, scope: scope))
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                if !scopedShots.isEmpty {
                    // 首页：按房间分组的列表行（照 iPlayer）
                    LazyVStack(spacing: 10) {
                        ForEach(store.groups(.shots, scope: scope)) { g in
                            FolderRow(group: g, kind: "截图", isShot: true) {
                                openFolder(g)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            .padding(.bottom, 110)
        }
        .scrollIndicators(.hidden)
            if scopedShots.isEmpty {
                // 原生系统空状态：在导航栏与 tab bar 之间自动居中。
                emptyBlock
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { store.reload() }
    }

    /// 房间内：固定页眉 + 截图网格。独立一层，便于做跟手右滑转场。
    private func folderDetail(_ group: CaptureStore.Group) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(columns: cols, spacing: 2) {
                    ForEach(group.urls, id: \.self) { url in
                        cell(url)
                    }
                }
            }
            .padding(.top, 6)
            .padding(.bottom, 110)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
    }

    /// 详情页右滑返回：水平意图明确时跟手移动；超过阈值或甩动速度足够即滑出返回首页。
    private var folderBackGesture: some Gesture {
        DragGesture(minimumDistance: 18, coordinateSpace: .global)
            .onChanged { value in
                guard selectedGroup != nil else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                if folderDragOffset == 0 {
                    guard dx > 0, dx > abs(dy) * 1.25 else { return }
                }
                folderDragOffset = max(0, dx)
            }
            .onEnded { value in
                guard selectedGroup != nil else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                let horizontal = dx > 0 && dx > abs(dy) * 1.25
                if horizontal, dx > 96 || value.predictedEndTranslation.width > 180 {
                    closeFolder(keepingDragOffset: true)
                } else {
                    resetFolderDrag()
                }
            }
    }

    private func openFolder(_ g: CaptureStore.Group) {
        preview = nil
        picked.removeAll()
        selecting = false
        folderDragOffset = 0
        if reduceMotion {
            selectedGroup = g
        } else {
            withAnimation(.easeInOut(duration: 0.28)) { selectedGroup = g }
        }
    }

    private func closeFolder(keepingDragOffset: Bool = false) {
        preview = nil
        picked.removeAll()
        selecting = false
        if reduceMotion {
            folderDragOffset = 0
            selectedGroup = nil
        } else {
            withAnimation(.easeInOut(duration: 0.26)) {
                selectedGroup = nil
                if !keepingDragOffset { folderDragOffset = 0 }
            }
            if keepingDragOffset {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if selectedGroup == nil { folderDragOffset = 0 }
                }
            }
        }
    }

    private func resetFolderDrag() {
        guard folderDragOffset != 0 else { return }
        if reduceMotion {
            folderDragOffset = 0
        } else {
            withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.86)) {
                folderDragOffset = 0
            }
        }
    }

    /// 截图册顶栏完全交给系统 Toolbar：同组按钮由系统合并成 Liquid Glass 胶囊并决定字号 / 间距 / 命中。
    @ToolbarContentBuilder
    private var shotsToolbar: some ToolbarContent {
        if let group = selectedGroup {
            ToolbarItem(placement: .topBarLeading) {
                Button { closeFolder() } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel("返回")
            }
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    SelectionToggleButton(label: picked.count == group.urls.count ? "取消全选" : "全选",
                                          isOn: !picked.isEmpty,
                                          action: { picked = picked.count == group.urls.count ? [] : Set(group.urls) },
                                          enabled: !group.urls.isEmpty)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button { shareSelectedShots() } label: {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        Button { exportSelectedShots() } label: {
                            Label("导出到相册", systemImage: "square.and.arrow.down")
                        }
                        Button(role: .destructive) { requestDeleteShots(Array(picked)) } label: {
                            Label("永久删除", systemImage: "trash")
                        }
                        Button(role: .destructive) { exportAndDeleteSelectedShots() } label: {
                            Label("导出到相册并删除", systemImage: "photo")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .disabled(picked.isEmpty)
                    .accessibilityLabel("更多操作")

                    Button {
                        picked.removeAll()
                        selecting = false
                    } label: {
                        Image(systemName: PlayerChrome.returnSymbol)
                    }
                    .accessibilityLabel("退出选择")
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        picked.removeAll()
                        selecting = true
                    } label: {
                        Image(systemName: "arrow.up.folder")
                    }
                    .accessibilityLabel("选择内容")
                }
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { toggleHiddenScopeRequest() } label: {
                        Label(showHiddenScope ? "退出隐藏截图" : "查看隐藏截图",
                              systemImage: showHiddenScope ? "eye.slash" : "eye")
                    }
                    Button(role: .destructive) { confirmClear = true } label: {
                        Label(showHiddenScope ? "清空隐藏截图" : "清空全部截图", systemImage: "trash")
                    }
                    .disabled(scopedShots.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("截图库更多操作")
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(libraryTitle)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Text(store.totalText(.shots, scope: scope))
                .font(.caption).foregroundStyle(Theme.textTertiary)
            Menu {
                Button { toggleHiddenScopeRequest() } label: {
                    Label(showHiddenScope ? "退出隐藏截图" : "查看隐藏截图",
                          systemImage: showHiddenScope ? "eye.slash" : "eye")
                }
                Button(role: .destructive) { confirmClear = true } label: {
                    Label(showHiddenScope ? "清空隐藏截图" : "清空全部截图", systemImage: "trash")
                }
                .disabled(scopedShots.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("截图库更多操作")
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    private func shareSelectedShots() {
        guard !picked.isEmpty else { return }
        sharePayload = SharePayload(items: Array(picked))
    }

    private func toggleHiddenScopeRequest() {
        if showHiddenScope {
            privacy.lock(reason: "用户退出隐藏截图")
            resetHiddenScopeForLock()
            return
        }
        privacy.requestAccess(reason: "验证身份后查看隐藏截图") { granted in
            guard granted else { return }
            AppLog.shared.log("截图册进入隐藏范围")
            showHiddenScope = true
        }
    }

    private func resetHiddenScopeForLock() {
        guard showHiddenScope || selecting || selectedGroup != nil else { return }
        showHiddenScope = false
        selecting = false
        picked.removeAll()
        selectedGroup = nil
        AppLog.shared.log("截图册隐藏范围已收起")
    }

    private func exportSelectedShots() {
        guard !picked.isEmpty else { return }
        let urls = Array(picked)
        HUD.shared.showLoading("正在导出 \(urls.count) 张...")
        store.exportAllToAlbum(urls, kind: .shots) { exported in
            HUD.shared.hideLoading()
            let n = exported.count
            guard n > 0 else {
                flash("导出失败：系统相册写入被拒绝。请在“设置 > 隐私 > 照片”中允许写入后重试")
                return
            }
            picked.removeAll()
            selecting = false
            if n < urls.count {
                flash("已导出 \(n)/\(urls.count) 张到相册，\(urls.count - n) 张未导出")
            } else {
                flash("已导出 \(n) 张到相册")
            }
        }
    }

    private func exportAndDeleteSelectedShots() {
        guard !picked.isEmpty else { return }
        let urls = Array(picked)
        HUD.shared.showLoading("正在导出 \(urls.count) 张...")
        store.exportAllToAlbum(urls, kind: .shots) { exported in
            HUD.shared.hideLoading()
            let n = exported.count
            guard n > 0 else {
                flash("导出失败：系统相册写入被拒绝，源项已保留。请在“设置 > 隐私 > 照片”中允许写入后重试")
                return
            }
            store.delete(exported)
            picked.removeAll()
            selecting = false
            selectedGroup = refreshedSelectedGroup()
            if n < urls.count {
                flash("已导出 \(n)/\(urls.count) 张到相册，未导出的 \(urls.count - n) 张已保留")
            } else {
                flash("已导出 \(n) 张到相册并删除源项")
            }
        }
    }

    private func refreshedSelectedGroup() -> CaptureStore.Group? {
        guard let tag = selectedGroup?.tag else { return nil }
        return store.groups(.shots, scope: scope).first { $0.tag == tag }
    }

    /// 房间文件夹格子：封面用该组第一张，角标显示张数
    private func folderCell(_ g: CaptureStore.Group) -> some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let first = g.urls.first, let img = UIImage(contentsOfFile: first.path) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Theme.overlay(0.06)
                }
            }
            .frame(height: 120)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 12))

            LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 2) {
                Text(g.name).font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                Text("\(g.urls.count) 张").font(.caption2).foregroundStyle(.white.opacity(0.75))
            }
            .padding(10)
        }
        .onTapGesture {
            openFolder(g)
        }
        .contextMenu {
            Button(role: .destructive) {
                pendingFolderDelete = g
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    confirmFolderDelete = true
                }
            } label: {
                Label("删除整个文件夹", systemImage: "trash")
            }
        }
    }

    private func cell(_ url: URL) -> some View {
        // Color.clear + aspectRatio 建立正方形格子，overlay 填图再 clip。
        // 直接把 aspectRatio 加在 Image 上，在 ScrollView 里高度无约束会撑成竖长条。
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let img = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    Theme.overlay(0.06)
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: Theme.innerRadius,
                                        style: .continuous))
            .overlay(alignment: .topTrailing) {
                if selecting {
                    SelectRing(isSelected: picked.contains(url))
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.dateText(url))
                    Text(store.sizeText(url))
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 1)
                .padding(6)
            }
            .contentShape(RoundedRectangle(cornerRadius: Theme.innerRadius,
                                           style: .continuous))
            .onTapGesture {
                if selecting {
                    if picked.contains(url) { picked.remove(url) } else { picked.insert(url) }
                } else {
                    preview = PreviewItem(url: url)
                }
            }
            .onLongPressGesture(minimumDuration: 0.35) {
                // 长按进入选择模式并选中（照 iPlayer）
                if !selecting {
                    higAnimate(reduceMotion, .easeInOut(duration: 0.15)) {
                        selecting = true
                        picked.insert(url)
                    }
                }
            }
    }

    private var emptyBlock: some View {
        ContentUnavailableView("暂无截图",
                               systemImage: "photo.on.rectangle.angled",
                               description: Text("播放时点截图按钮，画面会存到这里"))
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            FeedbackCapsule(text: t)
                .padding(.bottom, 120)
        }
        .allowsHitTesting(false)
    }

    /// 删除先移出内存列表、延迟落盘；4 秒内点“撤销”即取消删除并恢复列表。
    private func stageDelete(_ urls: [URL], message: String) {
        let indices = urls.compactMap { store.shots.firstIndex(of: $0) }
        let removed = indices.map { store.shots[$0] }
        guard !removed.isEmpty else { return }
        store.beginUndoDelete(removed)
        withAnimation { store.shots.removeAll { urls.contains($0) } }
        let work = DispatchWorkItem { store.delete(removed) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        flash(message, undo: {
            work.cancel()
            store.cancelUndoDelete(removed)
            for (idx, url) in zip(indices, removed) where idx <= store.shots.count {
                store.shots.insert(url, at: idx)
            }
        })
    }

    @ViewBuilder
    private func undoToastView(_ t: String) -> some View {
        VStack {
            Spacer().allowsHitTesting(false)
            HStack(spacing: 8) {
                FeedbackCapsule(text: t)
                Button {
                    toastCtl.performUndo()
                } label: {
                    Text("撤销")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.accentAccessible)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .liquidCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("撤销删除")
            }
            .padding(.bottom, 120)
        }
    }

    private func requestDeleteShots(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingDeleteURLs = urls
        confirmDeleteURLs = true
    }

    private func performDeleteShots() {
        let urls = pendingDeleteURLs
        guard !urls.isEmpty else { return }
        let indices = urls.compactMap { store.shots.firstIndex(of: $0) }
        let removed = indices.map { store.shots[$0] }
        let oldGroup = selectedGroup
        store.beginUndoDelete(removed)
        withAnimation { store.shots.removeAll { urls.contains($0) } }
        pendingDeleteURLs = []
        picked.removeAll()
        selecting = false
        // 删除后刷新文件夹快照；删空则退回文件夹首页。
        if let tag = oldGroup?.tag {
            selectedGroup = store.groups(.shots, scope: scope).first { $0.tag == tag }
        } else {
            selectedGroup = nil
        }
        guard !removed.isEmpty else { return }
        let work = DispatchWorkItem { store.delete(removed) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        flash("已删除 \(removed.count) 张", undo: {
            work.cancel()
            store.cancelUndoDelete(removed)
            for (idx, url) in zip(indices, removed) where idx <= store.shots.count {
                store.shots.insert(url, at: idx)
            }
            selectedGroup = oldGroup
        })
    }

    private func flash(_ s: String, undo: (() -> Void)? = nil) {
        toastCtl.show(s, undo: undo)
    }
}

// MARK: - 单图预览

/// 首页列表行（截图册与录像库共用）：缩略图 + 名称 + 数量/大小 + 时间
struct FolderRow: View {
    let group: CaptureStore.Group
    let kind: String
    let isShot: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                ZStack {
                    if isShot {
                        if let first = group.urls.first, let img = UIImage(contentsOfFile: first.path) {
                            Image(uiImage: img).resizable().scaledToFill()
                        } else {
                            Theme.overlay(0.06)
                        }
                    } else {
                        if let first = group.urls.first {
                            FolderRecordThumb(url: first)
                        } else {
                            Theme.overlay(0.06)
                        }
                    }
                }
                .frame(width: 76, height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(group.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text("\(group.name) | \(kind): \(group.urls.count)（\(sizeText)）")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                    Text(metaText)
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(10)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(group.name)
        .accessibilityValue("\(kind) \(group.urls.count) 项，\(sizeText)")
        .accessibilityHint("进入详情")
    }

    private var sizeText: String {
        let total = group.urls.reduce(Int64(0)) { $0 + CaptureStore.shared.sizeBytes($1) }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }

    private var metaText: String {
        let first = group.urls.compactMap {
            try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate
        }.min() ?? Date()
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let platform = StreamStore.shared.items
            .first { $0.url.stableHash.prefix(8) == group.tag }?
            .platform ?? "MyPlayer"
        return "\(f.string(from: first)) [\(platform)]"
    }
}

/// 截图预览顶部 chrome 的独立状态源。
/// 只有观察它的 `ShotPreviewChrome` 会在显隐切换时重绘；`ShotPreview` 本身不观察，
/// 因此分页 TabView、UIImage 与缩放层不会随单击显隐重算或闪一下。
final class PreviewChromeState: ObservableObject {
    @Published var visible = true
    private var toggleTask: DispatchWorkItem?

    func scheduleToggle() {
        cancelPending()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.visible.toggle()
        }
        toggleTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: task)
    }

    func cancelPending() {
        toggleTask?.cancel()
        toggleTask = nil
    }
}

/// 只负责返回圆钮 + 页数胶囊的叠加层；自己的 opacity 动画不会波及下层图片。
private struct ShotPreviewChrome: View {
    @ObservedObject var chrome: PreviewChromeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let index: Int
    let total: Int
    let onBack: () -> Void

    var body: some View {
        VStack {
            HStack {
                PlayerCircleButton(symbol: "chevron.left", label: "返回", overMedia: true, action: onBack)

                Spacer()

                Text("\(index + 1) / \(total)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.playerChromeForeground)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .playerChromeCapsule()

                Spacer()

                // 占位，让页数保持视觉居中
                Color.clear.frame(width: 44, height: 44)
            }
            .padding(.horizontal, 16).padding(.top, 8)

            Spacer()
        }
        .opacity(chrome.visible ? 1 : 0)
        .allowsHitTesting(chrome.visible)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: chrome.visible)
    }
}

struct ShotPreview: View {
    let url: URL
    let all: [URL]
    var onToast: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var index: Int = 0
    // 故意用 @State 持有引用而不观察：只把它交给子层，父 body 不因显隐变化重算。
    @State private var chrome = PreviewChromeState()
    @State private var scale: CGFloat = 1
    @State private var gestureScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var gestureOffset: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 系统翻页（左右滑动带惯性动画，和系统相册一致）。
            // 1x 时图片上只有捏合 + 双击，不再挂 DragGesture，横向滑动完整交还 TabView 分页。
            TabView(selection: $index) {
                ForEach(Array(all.enumerated()), id: \.offset) { i, u in
                    ZStack {
                        if let img = UIImage(contentsOfFile: u.path) {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .scaleEffect(i == index ? effectiveScale : 1)
                                .offset(x: i == index ? offset.width + gestureOffset.width : 0,
                                        y: i == index ? offset.height + gestureOffset.height : 0)
                                .gesture(
                                    MagnificationGesture()
                                        .onChanged { value in
                                            guard i == index else { return }
                                            gestureScale = value
                                        }
                                        .onEnded { value in
                                            guard i == index else { return }
                                            commitMagnification(value)
                                        }
                                )
                                .onTapGesture(count: 2) {
                                    guard i == index else { return }
                                    cancelChromeToggle()
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        if scale > 1 {
                                            scale = 1
                                            offset = .zero
                                        } else {
                                            scale = 2.5
                                        }
                                        gestureScale = 1
                                        gestureOffset = .zero
                                    }
                                }
                        } else {
                            Color.black
                        }
                    }
                    .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .allowsHitTesting(scale <= 1)
            // 单击显隐只挂在图片分页层上（与下方返回圆钮是兄弟，不是祖先）；
            // 点按钮时由上层控件消费，不会顺带触发隐藏。双击缩放仍由图片 / 放大层处理并取消延迟显隐。
            .simultaneousGesture(
                TapGesture(count: 1).onEnded { scheduleChromeToggle() }
            )
            .onChange(of: index) { _ in
                scale = 1
                offset = .zero
                gestureScale = 1
                gestureOffset = .zero
            }

            // 放大态：独立交互层接管拖动 / 捏合 / 双击还原，并挡住底层分页，避免误翻页。
            if scale > 1 {
                zoomInteractionLayer
            }

            // 控件层自己观察 PreviewChromeState；显隐只重绘这一层，图片分页不参与更新。
            ShotPreviewChrome(chrome: chrome, index: index, total: all.count,
                              onBack: { dismiss() })
            .zIndex(10)
        }
        .statusBarHidden(true)
        .onAppear {
            index = all.firstIndex(of: url) ?? 0
        }
        .onDisappear {
            cancelChromeToggle()
        }
    }

    /// 当前显示倍率：捏合过程中实时跟手，并限制在 1x–5x。
    private var effectiveScale: CGFloat {
        min(max(scale * gestureScale, 1), 5)
    }

    /// 放大后的手势层：不再依赖 TabView 内部滚动视图，双击始终能把 1x–5x 还原回 1x。
    private var zoomInteractionLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .ignoresSafeArea()
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        gestureScale = value
                    }
                    .onEnded { value in
                        commitMagnification(value)
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        guard scale * gestureScale > 1 else { return }
                        gestureOffset = value.translation
                    }
                    .onEnded { value in
                        guard scale * gestureScale > 1 else {
                            gestureOffset = .zero
                            return
                        }
                        let next = CGSize(
                            width: offset.width + value.translation.width,
                            height: offset.height + value.translation.height
                        )
                        withAnimation(.easeOut(duration: 0.16)) {
                            offset = next
                            gestureOffset = .zero
                        }
                    }
            )
            .onTapGesture(count: 2) {
                cancelChromeToggle()
                withAnimation(.easeOut(duration: 0.18)) {
                    scale = 1
                    offset = .zero
                    gestureScale = 1
                    gestureOffset = .zero
                }
            }
            .onTapGesture {
                scheduleChromeToggle()
            }
    }

    private func commitMagnification(_ value: CGFloat) {
        let next = min(max(scale * value, 1), 5)
        withAnimation(.easeOut(duration: 0.16)) {
            scale = next
            gestureScale = 1
            if next <= 1 {
                offset = .zero
                gestureOffset = .zero
            }
        }
    }

    private func scheduleChromeToggle() {
        chrome.scheduleToggle()
    }

    private func cancelChromeToggle() {
        chrome.cancelPending()
    }
}

// MARK: - 录像库

struct RecordsView: View {
    @ObservedObject private var store = CaptureStore.shared
    @ObservedObject private var playbackPiP = RecordPlaybackPiPSession.shared
    @StateObject private var privacy = PrivacyAccessController.shared
    @State private var showHiddenScope = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var toastCtl = UndoToastController()
    @State private var playing: RecordPlaybackRequest?
    @State private var selecting = false
    @State private var picked: Set<URL> = []
    @State private var confirmClear = false
    @State private var selectedGroup: CaptureStore.Group?
    @State private var folderDragOffset: CGFloat = 0
    @State private var pendingFolderDelete: CaptureStore.Group?
    @State private var confirmFolderDelete = false
    @State private var pendingDeleteURLs: [URL] = []
    @State private var confirmDeleteURLs = false
    @State private var sharePayload: SharePayload?
    private var scope: LibraryScope { showHiddenScope ? .hidden : .normal }
    private var scopedRecords: [URL] { store.items(.records, scope: scope) }
    private var libraryTitle: String { showHiddenScope ? "隐藏录像" : "录像库" }

    var body: some View {
        NavigationStack {
        ZStack(alignment: .top) {
            homeScroll
                .allowsHitTesting(selectedGroup == nil)
                .accessibilityHidden(selectedGroup != nil)

            if let group = selectedGroup {
                folderDetail(group)
                    .background(Theme.bgGradient.ignoresSafeArea())
                    .shadow(color: .black.opacity(folderDragOffset > 0 ? 0.18 : 0),
                            radius: 12, x: -4)
                    .offset(x: folderDragOffset)
                    .transition(.move(edge: .trailing))
                    .simultaneousGesture(folderBackGesture)
                    .zIndex(1)
            }

            if let t = toastCtl.text {
                Group {
                    if toastCtl.canUndo { undoToastView(t) } else { toastView(t) }
                }
                .zIndex(2)
            }
        }
        .fullScreenCover(item: $playing) { p in
            RecordPlayerView(url: p.url, files: p.files, startTime: p.startTime, onToast: { flash($0) })
        }
        .onReceive(playbackPiP.$pendingRestore) { request in
            guard let request else { return }
            playing = RecordPlaybackRequest(url: request.url, files: request.files, startTime: request.startTime)
            playbackPiP.pendingRestore = nil
        }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(items: payload.items)
        }
        .alert(showHiddenScope ? "清空隐藏录像？" : "清空全部录像？", isPresented: $confirmClear) {
            Button("清空", role: .destructive) {
                store.deleteAll(.records, scope: scope)
                flash("已清空")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将永久删除当前列表全部 \(scopedRecords.count) 个录像，此操作不可撤销。")
        }
        .alert("删除文件夹", isPresented: $confirmFolderDelete) {
            Button("取消", role: .cancel) { pendingFolderDelete = nil }
            Button("删除", role: .destructive) {
                if let g = pendingFolderDelete {
                    stageDelete(g.urls, message: "已删除 \(g.urls.count) 个")
                    selectedGroup = nil
                }
                pendingFolderDelete = nil
            }
        } message: {
            Text("确认要删除「\(pendingFolderDelete?.name ?? "")」里的全部 \(pendingFolderDelete?.urls.count ?? 0) 个录像吗？")
        }
        .alert("删除录像", isPresented: $confirmDeleteURLs) {
            Button("取消", role: .cancel) { pendingDeleteURLs = [] }
            Button("删除", role: .destructive) { performDeleteRecords() }
        } message: {
            Text(pendingDeleteURLs.count == 1
                 ? "确认要删除这个录像吗？"
                 : "确认要删除选中的 \(pendingDeleteURLs.count) 个录像吗？")
        }
        .navigationTitle(selectedGroup == nil ? libraryTitle : "详情")
        .navigationBarTitleDisplayMode(selectedGroup == nil ? .large : .inline)
        .background(Theme.bgGradient.ignoresSafeArea())
        .tint(Theme.accentAccessible)
        .toolbar { recordsToolbar }
        .onChange(of: privacy.isUnlocked) { unlocked in
            if !unlocked { resetHiddenScopeForLock() }
        }
        }
    }

    /// 录像首页：保留在底层，详情右滑返回时实时露出真实首页。
    private var homeScroll: some View {
        ZStack {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(store.totalText(.records, scope: scope))
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                if !scopedRecords.isEmpty {
                    LazyVStack(spacing: 10) {
                        ForEach(store.groups(.records, scope: scope)) { g in
                            FolderRow(group: g, kind: "录像", isShot: false) {
                                openFolder(g)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            .padding(.bottom, 110)
        }
        .scrollIndicators(.hidden)
            if scopedRecords.isEmpty {
                emptyBlock
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { store.reload() }
    }

    /// 录像文件夹详情：固定页眉 + 录像网格，支持跟手右滑返回。
    private func folderDetail(_ group: CaptureStore.Group) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3),
                          spacing: 3) {
                    ForEach(group.urls, id: \.self) { url in
                        recordCell(url, files: group.urls)
                    }
                }
                .padding(.horizontal, 3)
                .padding(.horizontal, 16)
            }
            .padding(.top, 6)
            .padding(.bottom, 110)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
    }

    private var folderBackGesture: some Gesture {
        DragGesture(minimumDistance: 18, coordinateSpace: .global)
            .onChanged { value in
                guard selectedGroup != nil else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                if folderDragOffset == 0 {
                    guard dx > 0, dx > abs(dy) * 1.25 else { return }
                }
                folderDragOffset = max(0, dx)
            }
            .onEnded { value in
                guard selectedGroup != nil else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                let horizontal = dx > 0 && dx > abs(dy) * 1.25
                if horizontal, dx > 96 || value.predictedEndTranslation.width > 180 {
                    closeFolder(keepingDragOffset: true)
                } else {
                    resetFolderDrag()
                }
            }
    }

    private func openFolder(_ g: CaptureStore.Group) {
        playing = nil
        picked.removeAll()
        selecting = false
        folderDragOffset = 0
        if reduceMotion {
            selectedGroup = g
        } else {
            withAnimation(.easeInOut(duration: 0.28)) { selectedGroup = g }
        }
    }

    private func closeFolder(keepingDragOffset: Bool = false) {
        playing = nil
        picked.removeAll()
        selecting = false
        if reduceMotion {
            folderDragOffset = 0
            selectedGroup = nil
        } else {
            withAnimation(.easeInOut(duration: 0.26)) {
                selectedGroup = nil
                if !keepingDragOffset { folderDragOffset = 0 }
            }
            if keepingDragOffset {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if selectedGroup == nil { folderDragOffset = 0 }
                }
            }
        }
    }

    private func resetFolderDrag() {
        guard folderDragOffset != 0 else { return }
        if reduceMotion {
            folderDragOffset = 0
        } else {
            withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.86)) {
                folderDragOffset = 0
            }
        }
    }

    /// 录像库顶栏：原生 Toolbar 自动决定连体玻璃胶囊、大号图标、主操作着色与命中。
    @ToolbarContentBuilder
    private var recordsToolbar: some ToolbarContent {
        if let group = selectedGroup {
            ToolbarItem(placement: .topBarLeading) {
                Button { closeFolder() } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel("返回")
            }
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    SelectionToggleButton(label: picked.count == group.urls.count ? "取消全选" : "全选",
                                          isOn: !picked.isEmpty,
                                          action: { picked = picked.count == group.urls.count ? [] : Set(group.urls) },
                                          enabled: !group.urls.isEmpty)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button { shareSelectedRecords() } label: {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        Button { exportSelectedRecords() } label: {
                            Label("导出到相册", systemImage: "square.and.arrow.down")
                        }
                        Button(role: .destructive) { requestDeleteRecords(Array(picked)) } label: {
                            Label("永久删除", systemImage: "trash")
                        }
                        Button(role: .destructive) { exportAndDeleteSelectedRecords() } label: {
                            Label("导出到相册并删除", systemImage: "photo")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .disabled(picked.isEmpty)
                    .accessibilityLabel("更多操作")

                    Button {
                        picked.removeAll()
                        selecting = false
                    } label: {
                        Image(systemName: PlayerChrome.returnSymbol)
                    }
                    .accessibilityLabel("退出选择")
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        picked.removeAll()
                        selecting = true
                    } label: {
                        Image(systemName: "arrow.up.folder")
                    }
                    .accessibilityLabel("选择内容")
                }
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { toggleHiddenScopeRequest() } label: {
                        Label(showHiddenScope ? "退出隐藏录像" : "查看隐藏录像",
                              systemImage: showHiddenScope ? "eye.slash" : "eye")
                    }
                    Button(role: .destructive) { confirmClear = true } label: {
                        Label(showHiddenScope ? "清空隐藏录像" : "清空全部录像", systemImage: "trash")
                    }
                    .disabled(scopedRecords.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("录像库更多操作")
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(libraryTitle)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Text(store.totalText(.records, scope: scope))
                .font(.caption).foregroundStyle(Theme.textTertiary)
            Menu {
                Button { toggleHiddenScopeRequest() } label: {
                    Label(showHiddenScope ? "退出隐藏录像" : "查看隐藏录像",
                          systemImage: showHiddenScope ? "eye.slash" : "eye")
                }
                Button(role: .destructive) { confirmClear = true } label: {
                    Label(showHiddenScope ? "清空隐藏录像" : "清空全部录像", systemImage: "trash")
                }
                .disabled(scopedRecords.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("录像库更多操作")
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    private func shareSelectedRecords() {
        guard !picked.isEmpty else { return }
        sharePayload = SharePayload(items: Array(picked))
    }

    private func toggleHiddenScopeRequest() {
        if showHiddenScope {
            privacy.lock(reason: "用户退出隐藏录像")
            resetHiddenScopeForLock()
            return
        }
        privacy.requestAccess(reason: "验证身份后查看隐藏录像") { granted in
            guard granted else { return }
            AppLog.shared.log("录像库进入隐藏范围")
            showHiddenScope = true
        }
    }

    private func resetHiddenScopeForLock() {
        guard showHiddenScope || selecting || selectedGroup != nil else { return }
        showHiddenScope = false
        selecting = false
        picked.removeAll()
        selectedGroup = nil
        AppLog.shared.log("录像库隐藏范围已收起")
    }

    private func exportSelectedRecords() {
        guard !picked.isEmpty else { return }
        let urls = Array(picked)
        HUD.shared.showLoading("正在导出 \(urls.count) 个录像...")
        store.exportAllToAlbum(urls, kind: .records) { exported in
            HUD.shared.hideLoading()
            let n = exported.count
            guard n > 0 else {
                flash("导出失败：系统相册写入被拒绝。请在“设置 > 隐私 > 照片”中允许写入后重试")
                return
            }
            picked.removeAll()
            selecting = false
            if n < urls.count {
                flash("已导出 \(n)/\(urls.count) 个到相册，\(urls.count - n) 个未导出")
            } else {
                flash("已导出 \(n) 个到相册")
            }
        }
    }

    private func exportAndDeleteSelectedRecords() {
        guard !picked.isEmpty else { return }
        let urls = Array(picked)
        HUD.shared.showLoading("正在导出 \(urls.count) 个录像...")
        store.exportAllToAlbum(urls, kind: .records) { exported in
            HUD.shared.hideLoading()
            let n = exported.count
            guard n > 0 else {
                flash("导出失败：系统相册写入被拒绝，源项已保留。请在“设置 > 隐私 > 照片”中允许写入后重试")
                return
            }
            store.delete(exported)
            picked.removeAll()
            selecting = false
            selectedGroup = refreshedSelectedGroup()
            if n < urls.count {
                flash("已导出 \(n)/\(urls.count) 个到相册，未导出的 \(urls.count - n) 个已保留")
            } else {
                flash("已导出 \(n) 个到相册并删除源项")
            }
        }
    }

    private func refreshedSelectedGroup() -> CaptureStore.Group? {
        guard let tag = selectedGroup?.tag else { return nil }
        return store.groups(.records, scope: scope).first { $0.tag == tag }
    }

    /// 房间文件夹格子：视频图标 + 名字 + 个数
    private func recordFolderCell(_ g: CaptureStore.Group) -> some View {
        VStack(spacing: 6) {
            ZStack {
                if let first = g.urls.first {
                    FolderRecordThumb(url: first)
                } else {
                    Theme.overlay(0.06)
                }
            }
            .frame(height: 100)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            HStack {
                Text(g.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Spacer()
                Text("\(g.urls.count)").font(.caption2).foregroundStyle(Theme.textOnAccent)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Theme.accent, in: Capsule())
            }
        }
        .padding(10)
        .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            openFolder(g)
        }
        .contextMenu {
            Button(role: .destructive) {
                pendingFolderDelete = g
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    confirmFolderDelete = true
                }
            } label: {
                Label("删除整个文件夹", systemImage: "trash")
            }
        }
    }

    /// 录像方格：缩略图铺满 + 选择圆环 + 左下时间/大小/时长
    private func recordCell(_ url: URL, files: [URL]) -> some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                FolderRecordThumb(url: url)
            }
            .clipped()
            // 与截图方格 / 媒体库卡片统一：缩略图本体裁出圆角，选择圆环与底部文字仍作为上层叠层。
            .clipShape(RoundedRectangle(cornerRadius: Theme.innerRadius, style: .continuous))
            .overlay(alignment: .topTrailing) {
                if selecting {
                    SelectRing(isSelected: picked.contains(url), size: 20)
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.dateText(url))
                    Text(store.sizeText(url))
                    Text(durationText(store.duration(of: url)))
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 1)
                .padding(6)
            }
            .contentShape(RoundedRectangle(cornerRadius: Theme.innerRadius, style: .continuous))
            .onTapGesture {
                if selecting {
                    if picked.contains(url) { picked.remove(url) } else { picked.insert(url) }
                } else {
                    playing = RecordPlaybackRequest(url: url, files: files)
                }
            }
            .onLongPressGesture(minimumDuration: 0.35) {
                // 长按进入选择模式并选中（照 iPlayer）
                if !selecting {
                    higAnimate(reduceMotion, .easeInOut(duration: 0.15)) {
                        selecting = true
                        picked.insert(url)
                    }
                }
            }
    }

    private var emptyBlock: some View {
        ContentUnavailableView("暂无录像",
                               systemImage: "film.stack",
                               description: Text("播放时点录制按钮，文件会存到这里"))
    }

    private func durationText(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "--:--" }
        let t = Int(s)
        return String(format: "%02d:%02d", t / 60, t % 60)
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            FeedbackCapsule(text: t)
                .padding(.bottom, 120)
        }
        .allowsHitTesting(false)
    }

    /// 删除先移出内存列表、延迟落盘；4 秒内点“撤销”即取消删除并恢复列表与文件。
    private func stageDelete(_ urls: [URL], message: String) {
        let indices = urls.compactMap { store.records.firstIndex(of: $0) }
        let removed = indices.map { store.records[$0] }
        guard !removed.isEmpty else { return }
        store.beginUndoDelete(removed)
        withAnimation { store.records.removeAll { urls.contains($0) } }
        let work = DispatchWorkItem { store.delete(removed) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        flash(message, undo: {
            work.cancel()
            store.cancelUndoDelete(removed)
            for (idx, url) in zip(indices, removed) where idx <= store.records.count {
                store.records.insert(url, at: idx)
            }
        })
    }

    @ViewBuilder
    private func undoToastView(_ t: String) -> some View {
        VStack {
            Spacer().allowsHitTesting(false)
            HStack(spacing: 8) {
                FeedbackCapsule(text: t)
                Button {
                    toastCtl.performUndo()
                } label: {
                    Text("撤销")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.accentAccessible)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .liquidCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("撤销删除")
            }
            .padding(.bottom, 120)
        }
    }

    private func requestDeleteRecords(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingDeleteURLs = urls
        confirmDeleteURLs = true
    }

    private func performDeleteRecords() {
        let urls = pendingDeleteURLs
        guard !urls.isEmpty else { return }
        let indices = urls.compactMap { store.records.firstIndex(of: $0) }
        let removed = indices.map { store.records[$0] }
        let oldGroup = selectedGroup
        store.beginUndoDelete(removed)
        withAnimation { store.records.removeAll { urls.contains($0) } }
        pendingDeleteURLs = []
        picked.removeAll()
        selecting = false
        if let tag = oldGroup?.tag {
            selectedGroup = store.groups(.records, scope: scope).first { $0.tag == tag }
        } else {
            selectedGroup = nil
        }
        guard !removed.isEmpty else { return }
        let work = DispatchWorkItem { store.delete(removed) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        flash("已删除 \(removed.count) 个", undo: {
            work.cancel()
            store.cancelUndoDelete(removed)
            for (idx, url) in zip(indices, removed) where idx <= store.records.count {
                store.records.insert(url, at: idx)
            }
            selectedGroup = oldGroup
        })
    }

    private func flash(_ s: String, undo: (() -> Void)? = nil) {
        toastCtl.show(s, undo: undo)
    }
}

// MARK: - 录像回放

struct RecordPlayerView: View {
    let files: [URL]
    var onToast: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("exitAutoPiP") private var exitAutoPiP: Bool = false
    @AppStorage("backgroundAutoPiP") private var backgroundAutoPiP: Bool = false
    @State private var player = AVPlayer()
    @State private var currentURL: URL
    @State private var resumeTime: Double?
    @State private var isPlaying = true
    @State private var current: Double = 0
    @State private var duration: Double = 0
    @State private var localToast: String?
    @State private var localToastSymbol: String?
    @State private var localToastToken = 0
    @State private var timeObserver: Any?
    @State private var controlsVisible = false
    @State private var hideTask: DispatchWorkItem?
    @State private var rate: Float = 1.0
    @State private var pip: AVPictureInPictureController?
    @State private var pipDelegate: RecordPlaybackPiPDelegate?
    @State private var pipStartWorkItem: DispatchWorkItem?
    @State private var pipStartAccepted = false
    @State private var pendingExitToPiP = false
    @State private var detachedToPiP = false
    @State private var seeking = false
    /// 拖动进度条时的「最新目标优先」串行 seek 状态：
    /// 同一时刻只允许一个 seek 在路上，拖动产生的新值覆盖 pending，不会被丢弃或堆积。
    @State private var scrubInFlight = false
    @State private var pendingScrubTime: Double?
    @State private var pendingScrubIsFinal = false
    @State private var scrubEndRequested = false
    @State private var wasPlayingBeforeScrub = false
    @State private var scrubSession = 0
    @State private var playerLayer: AVPlayerLayer?
    @State private var gravity: AVLayerVideoGravity = .resizeAspect
    @State private var gestureAxis: PlaybackGestureAxis?
    @State private var gestureStartVolume: Float = 1
    @State private var gestureStartBrightness: CGFloat = 0.5
    @State private var gestureStartTime: Double = 0
    @State private var gestureHint: String?
    @State private var hintClearTask: DispatchWorkItem?
    @State private var gesturesOn = true
    @State private var gestureLockedHintShown = false
    @State private var lockOnlyVisible = false
    @State private var lockHideTask: DispatchWorkItem?
    @State private var showPlaylist = false
    @State private var showDebug = false
    @State private var debugRows: [(String, String)] = []
    @State private var debugRefreshTask: DispatchWorkItem?
    @State private var mediaInfo = RecordMediaInfo()
    @State private var mediaInfoGeneration = 0
    @State private var itemGeneration = 0
    @State private var guideVisible = false
    @State private var guideHideTask: DispatchWorkItem?
    @State private var bottomPanelFrame: CGRect = .zero
    /// 左边缘交互式返回：跟手位移根视图；位移量用增量累加，松手完成/取消。
    @State private var edgeDismissX: CGFloat = 0
    @State private var edgeDismissProgress: CGFloat = 0
    @State private var edgeDismissActive = false

    private enum PlaybackGestureAxis {
        case dismiss, edgeBack, brightness, volume, progress
    }

    /// 左边缘返回手势带：系统边缘右滑约 20pt，与亮度/音量区（x≥20）不重叠。
    private let edgeBackWidth: CGFloat = 20

    init(url: URL, files: [URL] = [], startTime: Double? = nil, onToast: @escaping (String) -> Void) {
        let ordered: [URL]
        if files.contains(url) {
            ordered = files
        } else {
            ordered = [url] + files.filter { $0 != url }
        }
        self.files = ordered
        self.onToast = onToast
        _currentURL = State(initialValue: url)
        _resumeTime = State(initialValue: startTime)
    }

    private var url: URL { currentURL }

    var body: some View {
        GeometryReader { proxy in
            let layout = RecordGestureLayout(
                size: proxy.size,
                insets: proxy.safeAreaInsets,
                bottomPanelFrame: bottomPanelFrame
            )
            ZStack {
                Color.black.ignoresSafeArea()
                VideoLayerHost(player: player, onLayer: { layer in
                    playerLayer = layer
                    if layer == nil {
                        cancelPictureInPictureStart()
                        pip = nil
                        pipDelegate = nil
                    } else {
                        syncAutomaticPictureInPicture()
                    }
                })
                .ignoresSafeArea()
                // 左滑跟手只位移视频层：chrome/提示/图例留在原位并淡出，避免锁按钮被带出、不触发 preference 回流。
                .offset(x: edgeDismissX)

                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { toggleControls() }
                    .gesture(
                        DragGesture(minimumDistance: 24, coordinateSpace: .named("recordPlayerRoot"))
                            .onChanged { value in handlePlaybackDragChanged(value, layout: layout) }
                            .onEnded { value in handlePlaybackDragEnded(value, layout: layout) }
                    )

                if guideVisible && gesturesOn {
                    RecordGestureGuide(topZone: layout.topZone,
                                       lowerZone: layout.lowerZone,
                                       progressZone: layout.progressZone)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .opacity(edgeDismissActive ? 0 : 1)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                        .zIndex(0.5)
                }

                // 与直播 UIKit chrome 同一套位移：顶栏从上、左侧从左、底栏从下，0.2s easeInOut，玻璃不淡出。
                topChrome(layout: layout)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .offset(y: controlsVisible ? 0 : layout.hiddenTopOffset)
                    .opacity(edgeDismissActive ? 0 : 1)
                    .allowsHitTesting(controlsVisible)
                    .accessibilityHidden(!controlsVisible)
                    .zIndex(1)

                leftChrome(layout: layout)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .offset(y: layout.verticalCenterCorrection)
                    .offset(x: controlsVisible ? 0 : layout.hiddenLeadingOffset)
                    .opacity(edgeDismissActive ? 0 : 1)
                    .allowsHitTesting(controlsVisible)
                    .accessibilityHidden(!controlsVisible)
                    .zIndex(1)

                bottomChrome(layout: layout)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .offset(y: controlsVisible ? 0 : layout.hiddenBottomOffset)
                    .opacity(edgeDismissActive ? 0 : 1)
                    .allowsHitTesting(controlsVisible)
                    .accessibilityHidden(!controlsVisible)
                    .zIndex(1)

                unlockOnlyChrome(layout: layout)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .offset(y: layout.verticalCenterCorrection)
                    .offset(x: (!gesturesOn && lockOnlyVisible) ? 0 : layout.hiddenLeadingOffset)
                    .opacity(edgeDismissActive ? 0 : 1)
                    .allowsHitTesting(!gesturesOn && lockOnlyVisible)
                    .accessibilityHidden(gesturesOn || !lockOnlyVisible)
                    .zIndex(1)

                if showDebug {
                    RecordDebugPanel(rows: debugRows,
                                     maxWidth: min(440, max(0, layout.safeWidth - 32)),
                                     onClose: { closeDebugPanel() })
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, debugPanelTop(layout))
                        .zIndex(2)
                }

                if let t = localToast {
                    VStack {
                        Spacer()
                        PlayerMediaToast(text: t, symbol: localToastSymbol)
                            .frame(maxWidth: max(80, layout.safeWidth - 40))
                            .padding(.bottom, toastBottomPadding(layout))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .zIndex(3)
                }

                if let h = gestureHint {
                    gestureHintView(h)
                        .zIndex(3)
                }
            }
            .coordinateSpace(name: "recordPlayerRoot")
            .onPreferenceChange(RecordBottomPanelFrameKey.self) { frame in
                // 控件隐藏时只是位移到屏外；保留最后一次可见时的面板几何供提示/图例定位。
                if controlsVisible && frame.height > 0 {
                    bottomPanelFrame = frame
                }
            }
            .onAppear { startPlayback() }
            .onDisappear { stopPlayback() }
            .onChange(of: backgroundAutoPiP) { _ in
                syncAutomaticPictureInPicture()
            }
        }
        .statusBarHidden(!controlsVisible)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showPlaylist, onDismiss: {
            if controlsVisible { scheduleHide() }
        }) {
            RecordPlaylistSheetView(files: files, currentURL: currentURL) { picked in
                showPlaylist = false
                switchRecording(to: picked)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(.clear)
        }
    }

    // MARK: 回放页新增操作

    // MARK: 播放生命周期、固定深色控件与调试面板

    private func startPlayback() {
        guard timeObserver == nil else { return }
        activatePlaybackAudioSession()
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { t in
            guard !seeking else { return }
            let seconds = CMTimeGetSeconds(t)
            if seconds.isFinite { current = seconds }
        }
        let resume = resumeTime
        resumeTime = nil
        loadItem(currentURL, autoplay: true, resumeAt: resume)
        syncAutomaticPictureInPicture()
    }

    private func stopPlayback() {
        hideTask?.cancel()
        hideTask = nil
        hintClearTask?.cancel()
        hintClearTask = nil
        lockHideTask?.cancel()
        lockHideTask = nil
        debugRefreshTask?.cancel()
        debugRefreshTask = nil
        cancelPictureInPictureStart()
        if !detachedToPiP {
            if pip?.isPictureInPictureActive == true {
                pip?.stopPictureInPicture()
            }
            player.pause()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        guideHideTask?.cancel()
        guideHideTask = nil
        localToastToken &+= 1
        localToast = nil
        localToastSymbol = nil
        scrubSession &+= 1
        scrubInFlight = false
        pendingScrubTime = nil
        pendingScrubIsFinal = false
        scrubEndRequested = false
        seeking = false
        PlayerChrome.restoreOrientationAfterFullscreen()
        if let o = timeObserver {
            player.removeTimeObserver(o)
            timeObserver = nil
        }
    }

    private func loadItem(_ target: URL, autoplay: Bool, resumeAt: Double? = nil) {
        itemGeneration &+= 1
        let generation = itemGeneration
        scrubSession &+= 1
        seeking = false
        scrubInFlight = false
        pendingScrubTime = nil
        pendingScrubIsFinal = false
        scrubEndRequested = false
        wasPlayingBeforeScrub = false
        current = 0
        duration = 0
        mediaInfo = RecordMediaInfo()
        let item = AVPlayerItem(url: target)
        player.replaceCurrentItem(with: item)
        isPlaying = autoplay
        if let resumeAt, resumeAt > 0 {
            current = resumeAt
        }
        if autoplay {
            player.play()
            player.rate = rate
            if let resumeAt, resumeAt > 0 {
                player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero) { [self] _ in
                    if isPlaying { player.rate = rate }
                }
            }
        } else {
            player.pause()
        }
        item.asset.loadValuesAsynchronously(forKeys: ["duration"]) {
            DispatchQueue.main.async { [self] in
                guard generation == itemGeneration else { return }
                let seconds = item.asset.duration.seconds
                if seconds.isFinite { duration = max(0, seconds) }
                if showDebug { refreshDebugRows() }
            }
        }
        loadMediaInfo(for: target, generation: generation)
        if showDebug { refreshDebugRows() }
    }

    private func loadMediaInfo(for target: URL, generation: Int) {
        mediaInfoGeneration &+= 1
        let infoGeneration = mediaInfoGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            let info = RecordMediaInfo.load(from: target)
            DispatchQueue.main.async { [self] in
                guard generation == itemGeneration, infoGeneration == mediaInfoGeneration else { return }
                mediaInfo = info
                if showDebug { refreshDebugRows() }
            }
        }
    }

    private func switchRecording(to target: URL) {
        guard target != currentURL else { return }
        cancelPictureInPictureStart()
        if pip?.isPictureInPictureActive == true {
            pip?.stopPictureInPicture()
        }
        currentURL = target
        loadItem(target, autoplay: true)
        if controlsVisible { scheduleHide() }
    }

    private func activatePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            AppLog.shared.log("录屏回放音频会话激活失败：\(error.localizedDescription)")
        }
    }

    private func cancelPictureInPictureStart() {
        pipStartWorkItem?.cancel()
        pipStartWorkItem = nil
        pipStartAccepted = false
    }

    private func preparePictureInPictureController() -> AVPictureInPictureController? {
        if let pip { return pip }
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let layer = playerLayer,
              let controller = AVPictureInPictureController(playerLayer: layer) else {
            return nil
        }
        let delegate = RecordPlaybackPiPDelegate()
        delegate.onWillStart = { [self] in
            DispatchQueue.main.async { [self] in
                pipStartAccepted = true
                pipStartWorkItem?.cancel()
                pipStartWorkItem = nil
                AppLog.shared.log("录屏回放 PiP 已受理")
            }
        }
        delegate.onDidStart = { [self] in
            DispatchQueue.main.async { [self] in
                pipStartAccepted = true
                pipStartWorkItem?.cancel()
                pipStartWorkItem = nil
                AppLog.shared.log("录屏回放 PiP 已开始")
                if pendingExitToPiP {
                    detachToPictureInPictureAndDismiss()
                }
            }
        }
        delegate.onFailed = { [self] message in
            DispatchQueue.main.async { [self] in
                pendingExitToPiP = false
                cancelPictureInPictureStart()
                AppLog.shared.log("录屏回放 PiP 启动失败：\(message)")
                scheduleLocalToast("画中画启动失败：\(message)", seconds: 3)
            }
        }
        delegate.onDidStop = { [self] in
            DispatchQueue.main.async { [self] in
                pipStartAccepted = false
            }
        }
        controller.delegate = delegate
        controller.canStartPictureInPictureAutomaticallyFromInline = backgroundAutoPiP
        pipDelegate = delegate
        pip = controller
        return controller
    }

    private func syncAutomaticPictureInPicture() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if backgroundAutoPiP {
            guard let controller = preparePictureInPictureController() else { return }
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            AppLog.shared.log("录屏回放后台自动 PiP=true")
        } else if let controller = pip {
            controller.canStartPictureInPictureAutomaticallyFromInline = false
            AppLog.shared.log("录屏回放后台自动 PiP=false")
        }
    }

    private func togglePictureInPicture() {
        if let controller = pip, controller.isPictureInPictureActive {
            cancelPictureInPictureStart()
            controller.stopPictureInPicture()
            return
        }
        guard let controller = preparePictureInPictureController() else {
            scheduleLocalToast("设备不支持画中画：请换用支持画中画的系统版本或设备", seconds: 1.8)
            return
        }
        guard !controller.isPictureInPictureActive else { return }
        pendingExitToPiP = false
        cancelPictureInPictureStart()
        scheduleLocalToast("正在请求画中画…", seconds: 1.8)
        AppLog.shared.log("录屏回放 PiP 请求 possible=\(controller.isPictureInPicturePossible)")
        attemptPictureInPictureStart(controller, deadline: Date().addingTimeInterval(5))
    }

    private func attemptPictureInPictureStart(
        _ controller: AVPictureInPictureController,
        deadline: Date
    ) {
        guard let current = pip, controller === current else { return }
        guard !pipStartAccepted, !controller.isPictureInPictureActive else { return }
        guard Date() < deadline else {
            pendingExitToPiP = false
            pipStartAccepted = false
            pipStartWorkItem = nil
            AppLog.shared.log("录屏回放 PiP 启动超时")
            scheduleLocalToast("画中画启动超时：请确认系统设置已开启画中画后重试", seconds: 3)
            return
        }
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
        }
        guard !pipStartAccepted else { return }
        let task = DispatchWorkItem { [self] in
            attemptPictureInPictureStart(controller, deadline: deadline)
        }
        pipStartWorkItem = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: task)
    }

    private func requestExit() {
        guard exitAutoPiP else {
            dismiss()
            return
        }
        if let controller = pip, controller.isPictureInPictureActive {
            pendingExitToPiP = true
            detachToPictureInPictureAndDismiss()
            return
        }
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              playerLayer != nil else {
            dismiss()
            return
        }
        pendingExitToPiP = true
        cancelPictureInPictureStart()
        guard let controller = preparePictureInPictureController() else {
            pendingExitToPiP = false
            scheduleLocalToast("画中画启动失败：请确认系统设置已开启画中画后重试", seconds: 3)
            return
        }
        guard !controller.isPictureInPictureActive else {
            detachToPictureInPictureAndDismiss()
            return
        }
        scheduleLocalToast("正在进入画中画…", seconds: 1.8)
        AppLog.shared.log("录屏回放退出自动 PiP 请求 possible=\(controller.isPictureInPicturePossible)")
        attemptPictureInPictureStart(controller, deadline: Date().addingTimeInterval(5))
    }

    private func detachToPictureInPictureAndDismiss() {
        guard pendingExitToPiP,
              let controller = pip,
              let layer = playerLayer else {
            pendingExitToPiP = false
            return
        }
        pendingExitToPiP = false
        detachedToPiP = true
        RecordPlaybackPiPSession.shared.adopt(
            player: player,
            layer: layer,
            controller: controller,
            files: files,
            url: currentURL
        )
        dismiss()
    }

    private func topChrome(layout: RecordGestureLayout) -> some View {
        HStack(spacing: 0) {
            PlayerGlassCircleButton(symbol: "chevron.backward", label: "返回") {
                requestExit()
            }
            .frame(width: 44, height: 44)

            Spacer(minLength: 0)

            NativePlayerMenuButton(
                rate: rate,
                fillMode: fillMode,
                onRate: { chooseRate($0) },
                onFill: { chooseFill($0) },
                onDebug: { openDebugPanel() }
            )
            .frame(width: 44, height: 44)
        }
        .overlay {
            Text(currentURL.lastPathComponent)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.playerChromeForeground)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 16)
                .frame(minWidth: 150, maxWidth: layout.capsuleMaxWidth)
                .frame(height: 44)
                .background(PlayerGlassSurface(radiusRule: .capsule))
                .accessibilityLabel("文件名")
                .accessibilityValue(currentURL.lastPathComponent)
        }
        .padding(.horizontal, 16)
        .padding(.top, layout.topBarY)
    }

    private func leftChrome(layout: RecordGestureLayout) -> some View {
        VStack(spacing: 10) {
            PlayerGlassCircleButton(
                symbol: gesturesOn ? "lock.open" : "lock.fill",
                label: gesturesOn ? "锁定手势" : "解锁手势"
            ) {
                if gesturesOn { lockPlaybackGestures() } else { unlockPlaybackGestures() }
            }
            .frame(width: 44, height: 44)

            if files.count > 1 {
                PlayerGlassCircleButton(symbol: "list.bullet.rectangle", label: "播放列表") {
                    openPlaylist()
                }
                .frame(width: 44, height: 44)
            }
        }
        .padding(.leading, 16)
    }

    private func unlockOnlyChrome(layout: RecordGestureLayout) -> some View {
        PlayerGlassCircleButton(symbol: "lock.fill", label: "解锁手势") {
            unlockPlaybackGestures()
        }
        .frame(width: 44, height: 44)
        .padding(.leading, 16)
    }

    private func bottomChrome(layout: RecordGestureLayout) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(timeText(current))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Theme.playerChromeSecondary)
                Slider(value: Binding(
                    get: { current },
                    set: { value in
                        current = value
                        if seeking {
                            enqueueScrubSeek(to: value, isFinal: scrubEndRequested)
                        }
                    }
                ), in: 0...max(duration, 0.1)) { editing in
                    if editing {
                        beginScrub()
                    } else {
                        endScrub()
                    }
                }
                .tint(Theme.playerChromeForeground)
                Text(timeText(duration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Theme.playerChromeSecondary)
            }
            .padding(.horizontal, 16)

            HStack(spacing: 0) {
                PlayerIconButton(symbol: "camera", label: "截图") {
                    captureFrame()
                }
                PlayerIconButton(symbol: "gobackward.10", label: "后退 10 秒") {
                    seek(by: -10)
                }
                PlayerIconButton(symbol: isPlaying ? "pause.fill" : "play.fill",
                                 label: isPlaying ? "暂停" : "播放") {
                    togglePlay()
                }
                PlayerIconButton(symbol: "goforward.10", label: "前进 10 秒") {
                    seek(by: 10)
                }
                PlayerIconButton(symbol: "pip.enter", label: "画中画") {
                    togglePictureInPicture()
                    if controlsVisible { scheduleHide() }
                }
                PlayerIconButton(symbol: "iphone.landscape", label: "全屏") {
                    PlayerChrome.toggleFullscreen()
                    if controlsVisible { scheduleHide() }
                }
            }
        }
        .padding(.vertical, 12)
        .frame(width: max(0, layout.safeWidth - Theme.hPad * 2))
        .background(PlayerGlassSurface(radiusRule: .fixed(28)))
        .background(
            GeometryReader { panel in
                Color.clear.preference(
                    key: RecordBottomPanelFrameKey.self,
                    value: panel.frame(in: .named("recordPlayerRoot"))
                )
            }
        )
        .padding(.bottom, layout.bottomPanelBottomInset)
    }

    private var fillMode: Int {
        gravity == .resizeAspectFill ? 1 : (gravity == .resize ? 2 : 0)
    }

    private func chooseRate(_ value: Float) {
        rate = value
        if isPlaying { player.rate = value }
        scheduleLocalToast("播放倍速：\(rateLabel(value))", seconds: 1.8)
        if controlsVisible { scheduleHide() }
    }

    private func chooseFill(_ index: Int) {
        let next: AVLayerVideoGravity = index == 1 ? .resizeAspectFill : (index == 2 ? .resize : .resizeAspect)
        setGravity(next)
        if controlsVisible { scheduleHide() }
    }

    private func openPlaylist() {
        guard files.count > 1 else { return }
        hideTask?.cancel()
        hideTask = nil
        showPlaylist = true
    }

    private func debugPanelTop(_ layout: RecordGestureLayout) -> CGFloat {
        controlsVisible ? layout.topBarY + 44 + 8 : 8
    }

    private func toastBottomPadding(_ layout: RecordGestureLayout) -> CGFloat {
        let panelTop = layout.bottomPanelFrame.height > 0
            ? layout.bottomPanelFrame.minY
            : layout.size.height - 150
        return max(0, layout.size.height - (panelTop - 14))
    }

    private func openDebugPanel() {
        showDebug = true
        refreshDebugRows()
        scheduleDebugRefresh()
        if controlsVisible { scheduleHide() }
    }

    private func closeDebugPanel() {
        showDebug = false
        debugRefreshTask?.cancel()
        debugRefreshTask = nil
        if controlsVisible { scheduleHide() }
    }

    private func refreshDebugRows() {
        debugRows = RecordPlaybackDiagnostics.rows(
            url: currentURL,
            player: player,
            playerLayer: playerLayer,
            current: current,
            duration: duration,
            info: mediaInfo
        )
    }

    private func scheduleDebugRefresh() {
        debugRefreshTask?.cancel()
        guard showDebug else { return }
        let task = DispatchWorkItem { [self] in
            guard showDebug else { return }
            refreshDebugRows()
            scheduleDebugRefresh()
        }
        debugRefreshTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: task)
    }

    // MARK: 拖动进度条：暂停 → 跟手预览帧 → 松手精确落点 → 恢复播放

    /// 手指按下滑块：暂停实际播放（保留 isPlaying 作为「松手后是否恢复」的原始意图），
    /// 并让周期时间观察器停止回写 current，避免和用户拖动的位置打架。
    private func beginScrub() {
        guard !seeking else { return }
        scrubSession &+= 1
        seeking = true
        scrubEndRequested = false
        pendingScrubTime = nil
        pendingScrubIsFinal = false
        wasPlayingBeforeScrub = isPlaying
        if isPlaying { player.pause() }
        hideTask?.cancel()
        hideTask = nil
    }

    /// 拖动过程中每个新位置都只记成「最新目标」。若上一个 seek 还在执行，就等它回调后立刻追到最新值，
    /// 不会像直接对每个滑动事件 seek 那样把解码器塞满、越拖越卡。
    private func enqueueScrubSeek(to seconds: Double, isFinal: Bool) {
        let upper = max(0, duration)
        let safe = seconds.isFinite ? seconds : 0
        pendingScrubTime = min(max(0, safe), upper)
        pendingScrubIsFinal = isFinal
        pumpScrubSeeks()
    }

    private func pumpScrubSeeks() {
        guard seeking, !scrubInFlight, let target = pendingScrubTime else { return }
        pendingScrubTime = nil
        let isFinal = pendingScrubIsFinal
        pendingScrubIsFinal = false
        scrubInFlight = true
        let session = scrubSession
        let time = CMTime(seconds: target, preferredTimescale: 600)
        // 拖动中允许 ±50ms 容差，优先尽快解出最近帧保持跟手；松手那一帧用零容差精确落点。
        let tolerance: CMTime = isFinal
            ? .zero
            : CMTime(seconds: 0.05, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { _ in
            DispatchQueue.main.async {
                guard session == scrubSession else { return }
                scrubInFlight = false
                if pendingScrubTime != nil {
                    // 拖动期间又来了更新的目标：立刻追最新位置，不在过时帧上停。
                    pumpScrubSeeks()
                } else if isFinal {
                    finishScrub()
                }
            }
        }
    }

    /// 手指松开：把当前最终位置作为最后一次零容差 seek 排入；
    /// 等它真正完成后才恢复播放，保证看到的是松手位置的帧。
    private func endScrub() {
        guard seeking else { return }
        scrubEndRequested = true
        enqueueScrubSeek(to: current, isFinal: true)
    }

    private func finishScrub() {
        guard seeking else { return }
        seeking = false
        scrubInFlight = false
        scrubEndRequested = false
        pendingScrubTime = nil
        pendingScrubIsFinal = false
        let shouldResume = wasPlayingBeforeScrub && isPlaying
        wasPlayingBeforeScrub = false
        if shouldResume {
            player.rate = rate
            scheduleHide()
        }
    }

    // MARK: 全屏手势：顶部下拉关闭 / 左侧亮度 / 右侧音量 / 底部横向进度

    /// 横向拖动全屏宽度对应的时间跨度：短片覆盖全片，长片按 25% 时长平滑增减，限制在 30–180 秒。
    private var seekGestureSpan: Double {
        let d = max(0, duration)
        guard d > 0 else { return 30 }
        return min(d, min(180, max(30, d * 0.25)))
    }

    private func handlePlaybackDragChanged(_ value: DragGesture.Value, layout: RecordGestureLayout) {
        guard gesturesOn else {
            // 系统式左边缘返回是导航手势，锁定播放控制时仍可用；边缘窄带内直接判定，不弹锁定提示。
            if gestureAxis == nil, value.startLocation.x <= edgeBackWidth {
                gestureAxis = .edgeBack
                return
            }
            if !gestureLockedHintShown {
                gestureLockedHintShown = true
                scheduleLocalToast("控制手势已锁定，点锁按钮解锁", seconds: 1.6)
                revealLockOnlyTemporarily()
            }
            return
        }

        if gestureAxis == nil {
            let start = value.startLocation
            if start.x <= edgeBackWidth {
                gestureAxis = .edgeBack
            } else if layout.topZone.contains(start) {
                gestureAxis = .dismiss
            } else if layout.lowerZone.contains(start) {
                gestureStartBrightness = UIScreen.main.brightness
                gestureStartVolume = player.volume
                gestureAxis = start.x <= layout.lowerZone.midX ? .brightness : .volume
            } else if layout.progressZone.contains(start) {
                gestureAxis = .progress
                gestureStartTime = current
                beginScrub()
            } else {
                return
            }
        }

        switch gestureAxis {
        case .dismiss:
            break
        case .edgeBack:
            let dx = max(0, value.translation.width)
            edgeDismissActive = dx > 4
            edgeDismissX = dx
            edgeDismissProgress = EdgeDismissController.progress(
                translationX: dx, width: max(1, layout.size.width))
        case .brightness:
            guard abs(value.translation.height) >= abs(value.translation.width) else { return }
            let delta = CGFloat(-value.translation.height / 200)
            let next = min(1, max(0.02, gestureStartBrightness + delta))
            UIScreen.main.brightness = next
            showGestureHint("亮度 \(Int((next * 100).rounded()))%")
        case .volume:
            guard abs(value.translation.height) >= abs(value.translation.width) else { return }
            let delta = Float(-value.translation.height / 200)
            let next = min(1, max(0, gestureStartVolume + delta))
            player.volume = next
            showGestureHint("音量 \(Int((next * 100).rounded()))%")
        case .progress:
            guard abs(value.translation.width) > abs(value.translation.height) else { return }
            let layerWidth = playerLayer?.bounds.width ?? 0
            let width = max(layerWidth > 1 ? layerWidth : layout.size.width, 1)
            let delta = Double(value.translation.width) * seekGestureSpan / Double(width)
            let target = min(max(0, gestureStartTime + delta), max(0, duration))
            current = target
            enqueueScrubSeek(to: target, isFinal: false)
            showGestureHint("进度 \(timeText(target)) / \(timeText(duration))")
        case .none:
            break
        }
    }

    private func handlePlaybackDragEnded(_ value: DragGesture.Value, layout: RecordGestureLayout) {
        gestureLockedHintShown = false
        let axis = gestureAxis
        gestureAxis = nil
        if axis == .edgeBack {
            let dx = max(0, value.translation.width)
            let predicted = EdgeDismissController.progress(
                translationX: value.predictedEndTranslation.width, width: max(1, layout.size.width))
            let complete = EdgeDismissController.shouldCompleteSwiftUI(
                progress: edgeDismissProgress, predictedEndX: predicted, translationX: dx)
            if complete {
                AppLog.shared.log("录屏回放左边缘右滑返回完成 progress=\(String(format: "%.2f", edgeDismissProgress))")
                // 先动画推进到屏宽再退出，跟手位移与系统退出动画衔接，不会中途回弹。
                withAnimation(.easeOut(duration: EdgeDismissController.completionDuration)) {
                    edgeDismissX = layout.size.width
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + EdgeDismissController.completionDuration) {
                    requestExit()
                }
            } else {
                withAnimation(.easeOut(duration: EdgeDismissController.completionDuration)) {
                    edgeDismissX = 0
                }
                edgeDismissActive = false
                edgeDismissProgress = 0
            }
            return
        }
        guard gesturesOn else { return }
        if axis == .progress {
            endScrub()
        } else if axis == .dismiss,
                  value.translation.height >= 64,
                  abs(value.translation.height) > abs(value.translation.width) {
            requestExit()
        }
    }

    private func showGestureHint(_ text: String, duration: TimeInterval = 1.2) {
        gestureHint = text
        hintClearTask?.cancel()
        let task = DispatchWorkItem { [self] in
            gestureHint = nil
            hintClearTask = nil
        }
        hintClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: task)
    }

    @ViewBuilder
    private func gestureHintView(_ text: String) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: gestureHintSymbol(text))
                    .font(.subheadline.weight(.semibold))
                Text(text)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
            }
            .foregroundStyle(Theme.playerChromeForeground)

            if let progress = gestureHintProgress(text) {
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
        .background(PlayerGlassSurface(radiusRule: .capsule))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .transition(.opacity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("播放调节")
        .accessibilityValue(text)
    }

    private func gestureHintSymbol(_ text: String) -> String {
        if text.hasPrefix("亮度") { return "sun.max.fill" }
        if text.hasPrefix("音量") { return "speaker.wave.2.fill" }
        if text.hasPrefix("进度") { return "arrow.left.and.right" }
        if text.contains("控制手势已锁定") { return "lock.fill" }
        if text.contains("控制手势已启用") { return "lock.open.fill" }
        return "info.circle"
    }

    private func gestureHintProgress(_ text: String) -> CGFloat? {
        if text.hasPrefix("亮度") || text.hasPrefix("音量") {
            let digits = text.components(separatedBy: CharacterSet.decimalDigits.inverted)
                .compactMap { Int($0) }.first ?? 0
            return CGFloat(digits) / 100
        }
        if text.hasPrefix("进度") {
            return duration > 0 ? CGFloat(min(max(current / duration, 0), 1)) : nil
        }
        return nil
    }

    /// 截取当前帧存进截图册（按原录像的 tag/room 归档）
    private func captureFrame() {
        let targetURL = currentURL
        let asset = AVURLAsset(url: targetURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let time = CMTime(seconds: max(0, current), preferredTimescale: 600)
        gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, cg, _, _, _ in
            guard let cg = cg else { return }
            let img = UIImage(cgImage: cg)
            DispatchQueue.main.async {
                let tag = CaptureStore.shared.tag(of: targetURL)
                let room = CaptureStore.shared.room(of: targetURL)
                if CaptureStore.shared.addShot(img, tag: tag, room: room,
                                                isHiddenSource: CaptureStore.shared.isHidden(targetURL)) != nil {
                    scheduleLocalToast("已存入截图册", seconds: 1.8)
                } else {
                    scheduleLocalToast("截图失败：当前帧无法导出为图片，请换个时间点重试", seconds: 1.8)
                }
            }
        }
        if controlsVisible { scheduleHide() }
    }

    /// 前进/后退若干秒
    private func seek(by delta: Double) {
        let target = min(max(0, current + delta), max(0, duration))
        current = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { _ in
            if isPlaying { player.rate = rate }
        }
        if controlsVisible { scheduleHide() }
    }

    /// 切换画面填充
    private func setGravity(_ g: AVLayerVideoGravity) {
        gravity = g
        playerLayer?.videoGravity = g
    }

    private func rateLabel(_ r: Float) -> String {
        switch r {
        case 0.5:  return "0.5x"
        case 0.75: return "0.75x"
        case 1.25: return "1.25x"
        case 1.5:  return "1.5x"
        case 2.0:  return "2x"
        default:   return "1x"
        }
    }

    private func scheduleLocalToast(_ text: String, seconds: Double, symbol: String? = nil) {
        localToastToken &+= 1
        let token = localToastToken
        localToastSymbol = symbol
        localToast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            guard token == self.localToastToken else { return }
            self.localToast = nil
            self.localToastSymbol = nil
        }
    }

    private func lockPlaybackGestures() {
        hideTask?.cancel()
        hideTask = nil
        hideGestureGuide()
        showDebug = false
        debugRefreshTask?.cancel()
        debugRefreshTask = nil
        animateChrome {
            gesturesOn = false
            controlsVisible = false
            lockOnlyVisible = true
        }
        scheduleLocalToast("控制手势已锁定", seconds: 1.6)
        scheduleLockOnlyHide()
    }

    private func unlockPlaybackGestures() {
        lockHideTask?.cancel()
        lockHideTask = nil
        animateChrome {
            gesturesOn = true
            lockOnlyVisible = false
            controlsVisible = true
        }
        scheduleLocalToast("控制手势已启用", seconds: 3, symbol: "checkmark.circle.fill")
        showGestureGuide(seconds: 3)
        scheduleHide()
    }

    private func showGestureGuide(seconds: TimeInterval = 3) {
        guard gesturesOn else { return }
        guideHideTask?.cancel()
        guideHideTask = nil
        higAnimate(reduceMotion, .easeInOut(duration: 0.18)) { guideVisible = true }
        let task = DispatchWorkItem { [self] in
            hideGestureGuide()
        }
        guideHideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private func hideGestureGuide() {
        guideHideTask?.cancel()
        guideHideTask = nil
        higAnimate(reduceMotion, .easeInOut(duration: 0.22)) { guideVisible = false }
    }

    private func revealLockOnlyTemporarily() {
        guard !gesturesOn else { return }
        animateChrome { lockOnlyVisible = true }
        scheduleLockOnlyHide()
    }

    /// 与直播 UIKit `UIView.animate(0.2, .curveEaseInOut)` 一致；chrome 位移不因 Reduce Motion 退化成硬切。
    private func animateChrome(_ changes: @escaping () -> Void) {
        withAnimation(.easeInOut(duration: 0.2), changes)
    }

    /// 点画面：未锁定切换整套控件；锁定后只显示 / 隐藏解锁圆钮，不弹出其它控件。
    private func toggleControls() {
        if !gesturesOn {
            animateChrome { lockOnlyVisible.toggle() }
            if lockOnlyVisible { scheduleLockOnlyHide() }
            else { lockHideTask?.cancel(); lockHideTask = nil }
            return
        }
        animateChrome { controlsVisible.toggle() }
        if controlsVisible {
            scheduleHide()
        } else {
            hideTask?.cancel(); hideTask = nil
            hideGestureGuide()
        }
    }

    /// 完整控件显示后 5 秒无操作收回；菜单/播放列表打开期间暂停计时，暂停播放不冻结控件。
    private func scheduleHide() {
        hideTask?.cancel()
        let task = DispatchWorkItem { [self] in
            guard controlsVisible, gesturesOn, !showPlaylist else { return }
            hideGestureGuide()
            animateChrome { controlsVisible = false }
        }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + PlayerChrome.controlsAutoHideDelay, execute: task)
    }

    /// 锁定后的解锁圆钮同样 5 秒自动隐藏，之后点屏幕只重新露出它。
    private func scheduleLockOnlyHide() {
        lockHideTask?.cancel()
        let task = DispatchWorkItem { [self] in
            guard !gesturesOn, lockOnlyVisible else { return }
            animateChrome { lockOnlyVisible = false }
        }
        lockHideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + PlayerChrome.controlsAutoHideDelay, execute: task)
    }

    private func togglePlay() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.rate = rate
            isPlaying = true
        }
        if controlsVisible { scheduleHide() }
    }

    private func timeText(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "00:00" }
        let n = Int(s)
        return String(format: "%02d:%02d", n / 60, n % 60)
    }
}

/// AVPlayerLayer 宿主，同时把 layer 交给上层（画中画需要）
struct VideoLayerHost: UIViewRepresentable {
    let player: AVPlayer
    var onLayer: ((AVPlayerLayer?) -> Void)?

    func makeUIView(context: Context) -> UIView {
        let v = PlayerLayerUIView()
        v.attach(player)
        DispatchQueue.main.async { onLayer?(v.layer as? AVPlayerLayer) }
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? PlayerLayerUIView)?.attach(player)
    }
}

final class PlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        (layer as? AVPlayerLayer)?.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .black
    }

    func attach(_ player: AVPlayer) {
        (layer as? AVPlayerLayer)?.player = player
    }
}
