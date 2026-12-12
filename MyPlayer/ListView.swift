import SwiftUI
import UniformTypeIdentifiers

/// 平台分组
struct PlatformGroup: Identifiable {
    var id: String { name }
    let name: String
    let items: [StreamItem]
}

/// 排列方式
enum SortMode: String, CaseIterable {
    case recent = "按添加时间"
    case name = "按名称"
    case played = "按最近播放"
    var title: String { rawValue }
}

/// 媒体库：大标题 + 网格卡片
struct MediaView: View {
    @EnvironmentObject var store: StreamStore

    @State private var showAdd = false
    @State private var showFilePicker = false
    @State private var toast: String?
    @State private var gridColumns = 3
    @State private var showNativeMatrix = false
    @State private var playingNative: StreamItem?
    @State private var playingAV: StreamItem?
    @State private var showHidden = false
    @State private var editMode = false
    @State private var groupByPlatform = false
    @AppStorage("sortMode") private var sortModeRaw: String = SortMode.recent.title
    private var sortMode: SortMode {
        get { SortMode(rawValue: sortModeRaw) ?? .recent }
        nonmutating set { sortModeRaw = newValue.rawValue }
    }
    @AppStorage("coverRefresh") private var coverRefresh: Int = 60
    @AppStorage("onlineCheck") private var onlineCheck: Int = 60

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: gridColumns)
    }

    /// 应用隐藏过滤 + 排序
    private var visibleItems: [StreamItem] {
        var list = store.items
        if !showHidden { list = list.filter { !$0.isHidden } }
        switch sortMode {
        case .recent:
            list.sort { $0.addedAt > $1.addedAt }
        case .name:
            list.sort { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }
        case .played:
            list.sort {
                let a = $0.lastPlayedAt ?? .distantPast
                let b = $1.lastPlayedAt ?? .distantPast
                return a > b
            }
        }
        return list
    }

    /// 按平台分组（分组显示开启时用）
    private var groupedItems: [PlatformGroup] {
        var map: [String: [StreamItem]] = [:]
        for it in visibleItems {
            let key = (it.platform?.isEmpty == false) ? it.platform! : "未分组"
            map[key, default: []].append(it)
        }
        return map.keys.sorted().map { PlatformGroup(name: $0, items: map[$0] ?? []) }
    }

    var body: some View {
        ZStack(alignment: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header

                    recentStrip

                    if visibleItems.isEmpty {
                        emptyState
                            .padding(.top, 90)
                    } else if groupByPlatform {
                        ForEach(groupedItems) { g in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(g.name)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                    .padding(.horizontal, 22)
                                LazyVGrid(columns: columns, spacing: 10) {
                                    ForEach(g.items) { item in
                                        cell(item)
                                    }
                                }
                                .padding(.horizontal, 20)
                            }
                        }
                        .id(store.coverTick)
                    } else {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(visibleItems) { item in
                                cell(item)
                            }
                        }
                        .padding(.horizontal, 20)
                        .id(store.coverTick)
                    }
                }
                .padding(.bottom, 110)
            }
            .scrollIndicators(.hidden)

            if let t = toast { toastView(t) }
        }
        .onAppear {
            store.startTimers()
        }
        .onDisappear { store.stopTimers() }
        .onChange(of: coverRefresh) { _ in store.startTimers() }
        .onChange(of: onlineCheck) { _ in store.startTimers() }
        .alert("发现流地址", isPresented: Binding(
            get: { store.pendingURL != nil },
            set: { if !$0 { store.pendingURL = nil } }
        )) {
            Button("添加") {
                if let s = store.pendingURL {
                    var it = StreamItem(url: s)
                    it.remark = "来自剪贴板"
                    let added = store.add(it)
                    flash(added ? "已添加" : "已存在")
                }
                store.pendingURL = nil
            }
            Button("忽略", role: .cancel) { store.pendingURL = nil }
        } message: {
            Text(store.pendingURL ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .playerMessage)) { n in
            if let s = n.object as? String { store.addMessage(s) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .coverUpdated)) { _ in
            withAnimation { store.coverTick += 1 }
        }
        .onReceive(store.$importMessage) { msg in
            // 前台从 URL Scheme 导入时，用界面内提示反馈（后台才发系统通知）
            guard let msg, !msg.isEmpty else { return }
            flash(msg)
            store.importMessage = nil
        }
        .fileImporter(isPresented: $showFilePicker,
                      allowedContentTypes: [.movie, .video, .audio, .mpeg4Movie, .quickTimeMovie],
                      allowsMultipleSelection: true) { result in
            guard case let .success(urls) = result else { return }
            var added = 0
            for u in urls {
                let ok = u.startAccessingSecurityScopedResource()
                defer { if ok { u.stopAccessingSecurityScopedResource() } }
                var item = StreamItem(url: u.absoluteString)
                item.platform = "本地文件"
                item.remark = u.lastPathComponent
                if store.add(item) { added += 1 }
            }
            if added > 0 { flash("已导入 \(added) 个本地文件") }
        }
        .fullScreenCover(isPresented: $showNativeMatrix) {
            NativeMatrixView(columns: {
                let n = UserDefaults.standard.object(forKey: "matrixColumns") == nil
                    ? 2 : UserDefaults.standard.integer(forKey: "matrixColumns")
                return max(2, min(3, n))
            }()).environmentObject(store)
        }
        .fullScreenCover(item: $playingNative) { item in
            LiveStreamView(item: item).environmentObject(store)
        }
        .fullScreenCover(item: $playingAV) { item in
            AVStreamView(item: item).environmentObject(store)
        }
        .sheet(isPresented: $showAdd) {
            AddStreamView { url, name, anchor, cover, platform, remark, key in
                var it = StreamItem(url: url)
                if !name.isEmpty { it.roomName = name }
                if !anchor.isEmpty { it.anchorName = anchor }
                if !cover.isEmpty { it.coverImage = cover }
                if !platform.isEmpty { it.platform = platform }
                if !remark.isEmpty { it.remark = remark }
                if !key.isEmpty { it.aesKey = key }
                let added = store.add(it)
                flash(added ? "已添加" : "已存在，已更新")
            }
        }
    }

    // MARK: - 最近播放

    private var recentItems: [StreamItem] {
        store.items
            .filter { $0.lastPlayedAt != nil }
            .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
            .prefix(8)
            .map { $0 }
    }

    @ViewBuilder
    private var recentStrip: some View {
        if !recentItems.isEmpty && !editMode {
            VStack(alignment: .leading, spacing: 8) {
                Text("最近播放")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 22)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(recentItems) { item in
                            Button {
                                store.markPlayed(item)
                                if item.url.lowercased().hasPrefix("rtmp") {
                                    playingNative = item
                                } else {
                                    playingAV = item
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 10)
                                            .fill(Color.white.opacity(0.06))
                                            .frame(width: 132, height: 74)
                                        CoverImage(item: item)
                                            .frame(width: 132, height: 74)
                                            .clipShape(RoundedRectangle(cornerRadius: 10))
                                    }
                                    Text(item.displayName)
                                        .font(.caption2)
                                        .foregroundStyle(Theme.textSecondary)
                                        .lineLimit(1)
                                        .frame(width: 132, alignment: .leading)
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    store.remove(item)
                                } label: { Label("移除", systemImage: "trash") }
                            }
                        }
                    }
                    .padding(.horizontal, 22)
                }
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .center) {
            Text("媒体库")
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(Theme.textPrimary)

            Spacer()

            HStack(spacing: 0) {
                headerButton("plus", label: "添加") { showAdd = true }
                headerButton("square.grid.2x2", label: "矩阵播放") { showNativeMatrix = true }
                Menu {
                    Button {
                        withAnimation { showHidden.toggle() }
                    } label: {
                        Label(showHidden ? "隐藏已隐藏项" : "查看隐藏项",
                              systemImage: showHidden ? "eye.slash" : "eye")
                    }
                    Button {
                        withAnimation { editMode.toggle() }
                    } label: {
                        Label(editMode ? "完成编辑" : "编辑",
                              systemImage: editMode ? "checkmark.circle.fill" : "checkmark.circle")
                    }
                    Button {
                        showFilePicker = true
                    } label: {
                        Label("从文件导入", systemImage: "folder")
                    }
                    Button {
                        showNativeMatrix = true
                    } label: {
                        Label("原生矩阵播放", systemImage: "square.grid.3x3")
                    }
                    Menu {
                        ForEach(SortMode.allCases, id: \.self) { m in
                            Button {
                                sortMode = m
                            } label: {
                                if sortMode == m {
                                    Label(m.title, systemImage: "checkmark")
                                } else {
                                    Text(m.title)
                                }
                            }
                        }
                    } label: { Label("排列方式（\(sortMode.title)）", systemImage: "arrow.up.arrow.down") }
                    Button {
                        withAnimation { groupByPlatform.toggle() }
                    } label: {
                        Label(groupByPlatform ? "取消分组" : "分组显示",
                              systemImage: groupByPlatform ? "square.grid.3x3" : "square.grid.2x2")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 38, height: 38)
                }
                .accessibilityLabel("更多")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .liquidCapsule()
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }

    private func headerButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 38, height: 38)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    // MARK: - 卡片

    /// 单个格子：叠加编辑模式的删除按钮
    @ViewBuilder
    private func cell(_ item: StreamItem) -> some View {
        card(item)
            .overlay(alignment: .topLeading) {
                if editMode {
                    Button {
                        withAnimation { store.remove(item) }
                        flash("已删除")
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.red, .white)
                    }
                    .padding(4)
                    .accessibilityLabel("删除")
                }
            }
            .opacity(item.isHidden ? 0.45 : 1)
            .onTapGesture {
                if !editMode {
                    playingNative = nil
                    playingAV = nil
                    store.markPlayed(item)
                    let isRTMP = item.url.lowercased().hasPrefix("rtmp")
                    StreamProbe.probe(item.url) { ok in
                        if !ok { flash("地址暂时连不上，仍尝试播放") }
                        if isRTMP {
                            playingNative = item
                        } else {
                            playingAV = item
                        }
                    }
                }
            }
            .contextMenu {
                Button {
                    if let link = URLImport.makeLink(for: item) {
                        UIPasteboard.general.string = link
                        flash("导入链接已复制")
                    }
                } label: { Label("复制导入链接", systemImage: "doc.on.doc") }
                Button {
                    UIPasteboard.general.string = item.url
                    flash("地址已复制")
                } label: { Label("复制播放地址", systemImage: "link") }
                Button {
                    store.toggleHidden(item)
                    flash(item.isHidden ? "已取消隐藏" : "已隐藏")
                } label: {
                    Label(item.isHidden ? "取消隐藏" : "隐藏", systemImage: "eye.slash")
                }
                Button {
                    playing = nil
                    playingNative = item
                } label: {
                    Label("用原生内核播放", systemImage: "bolt.horizontal")
                }
                Button {
                    CoverStore.remove(for: item.url)
                    withAnimation { store.coverTick += 1 }
                } label: {
                    Label("清除封面", systemImage: "photo.badge.minus")
                }
                Button(role: .destructive) {
                    withAnimation { store.remove(item) }
                } label: { Label("删除", systemImage: "trash") }
            }
    }

    private func card(_ item: StreamItem) -> some View {
        // 用 Color.clear + aspectRatio 建立格子尺寸，overlay 填内容再 clip——
        // 这是唯一不会把图片拉变形的写法：
        //   scaledToFill 只裁不拉伸，clipShape 负责裁掉溢出部分。
        Color.white.opacity(0.06)
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                CoverImage(item: item)
            }
            .overlay(alignment: .bottom) {
                ZStack(alignment: .bottomLeading) {
                    LinearGradient(colors: [.clear, .black.opacity(0.78)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 48)
                    VStack(alignment: .leading, spacing: 1) {
                        if let p = item.platform, !p.isEmpty {
                            Text(p)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        Text(item.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.bottom, 6)
                }
                .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .topTrailing) {
                if let online = item.isOnline {
                    Circle()
                        .fill(online ? Theme.live : Color.white.opacity(0.25))
                        .frame(width: 7, height: 7)
                        .padding(7)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
    }



    // MARK: - 空状态

    private var emptyState: some View {
        let allHidden = !store.items.isEmpty
        return VStack(spacing: 16) {
            Image(systemName: allHidden ? "eye.slash" : "play.slash")
                .font(.system(size: Theme.iconHero, weight: .ultraLight))
                .foregroundStyle(Color.white.opacity(0.28))

            VStack(spacing: 7) {
                Text(allHidden ? "全部条目已隐藏" : "媒体库空空如也")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(allHidden
                     ? "点右上角 ⋯ 里的「查看隐藏项」可以看到它们"
                     : "点击下方按钮或右上角 + 添加新的播放流")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }

            Button { showAdd = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: Theme.iconTiny, weight: .semibold))
                    Text("添加数据")
                        .font(.subheadline.weight(.semibold))
                }
                .padding(.horizontal, 24).padding(.vertical, 13)
                .background(Color.white.opacity(0.1), in: Capsule())
                .foregroundStyle(Theme.textPrimary)
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 40)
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
                .padding(.bottom, 96)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation { toast = nil }
        }
    }
}

// MARK: - 添加地址

struct AddStreamView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var anchor = ""
    @State private var cover = ""
    @State private var platform = "MyPlayer"
    @State private var url = ""
    @State private var remark = ""
    @State private var key = ""

    let onSave: (String, String, String, String, String, String, String) -> Void

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                // 顶部
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 40, height: 40)
                            .liquidCircle()
                    }
                    .accessibilityLabel("关闭")

                    Spacer()
                    Text("添加地址")
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()

                    Button { save() } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(canSave ? .white : Color.white.opacity(0.3))
                            .frame(width: 40, height: 40)
                            .background(canSave ? Theme.accent : Color.white.opacity(0.08), in: Circle())
                    }
                    .disabled(!canSave)
                    .accessibilityLabel("保存")
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                ScrollView {
                    VStack(spacing: 16) {
                        // 基本信息
                        fieldGroup {
                            formRow("名称", text: $name, placeholder: "输入房间或频道名称")
                            rowDivider
                            formRow("主播", text: $anchor, placeholder: "输入主播名称")
                            rowDivider
                            formRow("封面", text: $cover, placeholder: "输入视频封面链接")
                            rowDivider
                            formRow("平台", text: $platform, placeholder: "平台名称")
                        }

                        // 解析地址
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "link")
                                    .font(.system(size: Theme.iconTiny, weight: .semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                Text("解析地址")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Theme.textPrimary)
                            }
                            .padding(.horizontal, 16)

                            ZStack(alignment: .topLeading) {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color.white.opacity(0.06))
                                if url.isEmpty {
                                    Text("请输入流媒体 URL…\n支持 http(s)、rtmp、rtsp、m3u8")
                                        .font(.system(.footnote, design: .monospaced))
                                        .foregroundStyle(Theme.textDecorative)
                                        .padding(.horizontal, 13)
                                        .padding(.vertical, 13)
                                        .allowsHitTesting(false)
                                }
                                TextEditor(text: $url)
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundStyle(Theme.textPrimary)
                                    .scrollContentBackground(.hidden)
                                    .background(Color.clear)
                                    .frame(minHeight: 96)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 7)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .keyboardType(.URL)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
                            )
                            .padding(.horizontal, 16)
                        }

                        // 备注
                        fieldGroup {
                            formRow("备注", text: $remark, placeholder: "添加自定义备注信息")
                            rowDivider
                            formRow("Key", text: $key, placeholder: "解密密钥（若有）")
                        }
                    }
                    .padding(.top, 18)
                    .padding(.bottom, 40)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var canSave: Bool {
        !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save() {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return }
        onSave(u,
               name.trimmingCharacters(in: .whitespaces),
               anchor.trimmingCharacters(in: .whitespaces),
               cover.trimmingCharacters(in: .whitespaces),
               platform.trimmingCharacters(in: .whitespaces),
               remark.trimmingCharacters(in: .whitespaces),
               key.trimmingCharacters(in: .whitespaces))
        dismiss()
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.06))
            .frame(height: 0.5)
            .padding(.leading, 76)
    }

    private func fieldGroup<C: View>(@ViewBuilder content: () -> C) -> some View {
        VStack(spacing: 0) { content() }
            .background(Color.white.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
            )
            .padding(.horizontal, 16)
    }

    private func formRow(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 52, alignment: .leading)
            TextField(placeholder, text: text)
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .frame(minHeight: 48)
        .padding(.horizontal, 14)
    }
}

/// 封面图缓存：本地抓帧是几十 KB 的 jpg，直接同步读 + 内存缓存，
/// 不走 AsyncImage（AsyncImage 会把图片按自身尺寸撑开，导致卡片变形）。
final class CoverCache {
    static let shared = CoverCache()
    private let cache = NSCache<NSString, UIImage>()

    func image(at url: URL?) -> UIImage? {
        guard let url = url, url.isFileURL else { return nil }
        // 缓存键带上文件修改时间：封面重新抓取后 mtime 变了，
        // 旧图自然失效，否则界面永远显示第一次抓到的那张。
        let mtime = (try? FileManager.default
            .attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
        let key = (url.path + "|" + String(mtime?.timeIntervalSince1970 ?? 0)) as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let img = UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }

    func store(_ image: UIImage, for url: URL) {
        cache.setObject(image, forKey: url.path as NSString)
    }
}

/// 封面视图：本地文件优先，其次远程 coverImage（下载后转成 UIImage）。
/// 统一 scaledToFill + 外层 clipped，只裁不拉伸。
struct CoverImage: View {
    let item: StreamItem
    @State private var remote: UIImage?

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x24242A), Color(hex: 0x16161A)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if let local = CoverCache.shared.image(at: item.localCoverURL) {
                Image(uiImage: local).resizable().scaledToFill()
            } else if let img = remote {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Image(systemName: "play.rectangle")
                    .font(.system(size: Theme.iconInline, weight: .light))
                    .foregroundStyle(Color.white.opacity(0.22))
            }
        }
        .clipped()
        .task(id: item.coverImage) { await loadRemote() }
    }

    private func loadRemote() async {
        guard CoverCache.shared.image(at: item.localCoverURL) == nil,
              let u = item.coverURL, !u.isFileURL else { return }
        guard let (data, _) = try? await URLSession.shared.data(from: u),
              let img = UIImage(data: data) else { return }
        await MainActor.run { remote = img }
    }
}

// MARK: - 媒体库主体
