import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// 平台分组
struct PlatformGroup: Identifiable {
    var id: String { name }
    let name: String
    let items: [StreamItem]
}

/// 全屏矩阵的呈现请求：入口范围与这次 presentation 绑定，避免先改 scope 再改 Bool 时读到旧状态。
private struct MatrixPresentation: Identifiable {
    let id = UUID()
    let scope: LibraryScope
}

/// 排列方式
/// 媒体库：大标题 + 网格卡片
struct MediaView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var nativeLiveNamespace

    @State private var showAdd = false
    @State private var editingItem: StreamItem?
    @State private var showFilePicker = false
    @StateObject private var toastCtl = UndoToastController()
    @State private var gridColumns = 3
    @State private var matrixPresentation: MatrixPresentation?
    @State private var playingAV: StreamItem?
    @State private var playingNativeLive: NativeLiveRoute?
    @State private var pendingAVAfterNativeLive: StreamItem?
    @State private var showHiddenMode = false
    @StateObject private var privacy = PrivacyAccessController.shared
    @State private var editMode = false
    @State private var selected: Set<UUID> = []
    @State private var sharePayload: SharePayload?
    @State private var confirmBatchDelete = false
    @State private var pendingDeleteLink: StreamItem?
    @State private var confirmDeleteLink = false
    @State private var pendingMediaDelete: StreamItem?
    @State private var pendingMediaKind: CaptureStore.Kind = .records
    @State private var confirmDeleteMedia = false
    @State private var groupByPlatform = false
    @AppStorage("coverRefresh") private var coverRefresh: Int = 60
    @AppStorage("onlineStatusCheckInterval") private var onlineInterval: Int = 60

    /// 首页栅格：3 列正方形卡片（实测 118pt / 间距 5pt / 边距 15pt）
    private var columns: [GridItem] {
        let n = max(1, min(3, gridColumns))
        return Array(repeating: GridItem(.flexible(), spacing: n == 1 ? 0 : 5), count: n)
    }

    private func animateUI(_ action: @escaping () -> Void) {
        if reduceMotion { action() } else { withAnimation(.easeInOut(duration: 0.2), action) }
    }

    private var currentScope: LibraryScope { showHiddenMode ? .hidden : .normal }

    private var batchHideSymbol: String { currentScope == .normal ? "eye.slash" : "eye" }
    private var batchHideTitle: String { currentScope == .normal ? "移出首页" : "恢复到首页" }

    /// 正常模式只显示普通项；隐藏模式验证后只显示隐藏项（两者不混排）。
    private var visibleItems: [StreamItem] {
        store.items(in: currentScope)
    }

    /// 当前显示的卡片是否已全部选中（隐藏模式只统计当前显示的隐藏项）。
    private var allVisibleSelected: Bool {
        let ids = visibleItems.map(\.id)
        return !ids.isEmpty && ids.allSatisfy { selected.contains($0) }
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
        NavigationStack {
        ZStack(alignment: .top) {
            GeometryReader { geo in
            ScrollView {
                if visibleItems.isEmpty {
                    // 只保留透明可滚动视口：用于下拉回弹与原生大标题跟手，空状态本体固定在 overlay 不跟着移动。
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: geo.size.height)
                } else {
                VStack(alignment: .leading, spacing: 18) {
                    if groupByPlatform {
                        ForEach(groupedItems) { g in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(g.name)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                    .padding(.horizontal, 22)
                                LazyVGrid(columns: columns, spacing: 5) {
                                    ForEach(g.items) { item in
                                        cell(item)
                                    }
                                }
                                .padding(.horizontal, 20)
                            }
                        }
                    } else {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(visibleItems) { item in
                                cell(item)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 110)
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.always, axes: .vertical)
            }

            if visibleItems.isEmpty {
                // 与录像库 / 截图册一致：提示本体固定居中，只有上方原生大标题响应下拉手势。
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let t = toastCtl.text {
                if toastCtl.canUndo { undoToastView(t) } else { toastView(t) }
            }
        }
        .onAppear {
            // 冷启动首次进入首页启动一次；从其它 tab 切回来只重绘列表。
            store.startTimersIfNeeded()
            store.refreshCoverDisplay()
        }
        .onChange(of: coverRefresh) { _ in store.restartTimersWithoutImmediateProbe() }
        .onChange(of: onlineInterval) { _ in store.restartTimersWithoutImmediateProbe() }
        .onChange(of: privacy.isUnlocked) { unlocked in
            if !unlocked { resetHiddenScopeForLock() }
        }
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
        // 逐卡更新：只推进收到通知的那个 URL 的版本号，不加全局动画、不重置 ForEach / LazyVGrid。
        .onReceive(NotificationCenter.default.publisher(for: .coverUpdated)) { note in
            if let url = note.object as? String {
                store.noteCoverUpdated(url)
            } else {
                store.refreshCoverDisplay()
            }
        }
        .fileImporter(isPresented: $showFilePicker,
                      allowedContentTypes: [.movie, .video, .audio, .mpeg4Movie, .quickTimeMovie],
                      allowsMultipleSelection: true) { result in
            if case let .failure(err) = result {
                flash("本地文件导入失败：\(err.localizedDescription)。请确认文件可访问后重试")
                return
            }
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
            else { flash("所选文件已在媒体库中，未重复添加") }
        }
        .fullScreenCover(item: $matrixPresentation) { presentation in
            NativeMatrixView(columns: {
                let n = UserDefaults.standard.object(forKey: "matrixColumns") == nil
                    ? 2 : UserDefaults.standard.integer(forKey: "matrixColumns")
                return max(2, min(3, n))
            }(), scope: presentation.scope).environmentObject(store)
        }
        .fullScreenCover(item: $playingAV) { item in
            AVStreamView(item: item, scope: item.isHidden ? .hidden : .normal).environmentObject(store)
        }
        .sheet(item: $editingItem) { it in
            AddStreamView(initial: it) { url, name, anchor, cover, platform, remark in
                var v = it
                v.url = url
                v.roomName = name.isEmpty ? nil : name
                v.anchorName = anchor.isEmpty ? nil : anchor
                v.coverImage = cover.isEmpty ? nil : cover
                v.platform = platform.isEmpty ? nil : platform
                v.remark = remark.isEmpty ? nil : remark
                store.update(v)
                flash("已保存")
            }
        }
        .sheet(isPresented: $showAdd) {
            AddStreamView { url, name, anchor, cover, platform, remark in
                var it = StreamItem(url: url)
                if !name.isEmpty { it.roomName = name }
                if !anchor.isEmpty { it.anchorName = anchor }
                if !cover.isEmpty { it.coverImage = cover }
                if !platform.isEmpty { it.platform = platform }
                if !remark.isEmpty { it.remark = remark }
                let added = store.add(it)
                flash(added ? "已添加" : "已存在，已更新")
            }
        }
        .sheet(item: $sharePayload, onDismiss: {
            // 系统分享面板已关闭（完成或取消）即结束选择态，左侧勾选与右侧操作栏一起收起。
            exitEditMode()
        }) { payload in
            ShareSheet(items: payload.items)
        }
        .alert("批量删除", isPresented: $confirmBatchDelete) {
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) { performBatchDelete() }
        } message: {
            Text("确认要删除选中的 \(selected.count) 个地址吗？\n录像和截图会保留，可在媒体库里查看。")
        }
        .alert("删除链接", isPresented: $confirmDeleteLink) {
            Button("取消", role: .cancel) { pendingDeleteLink = nil }
            Button("删除", role: .destructive) {
                if let it = pendingDeleteLink {
                    var removed: [(index: Int, item: StreamItem)] = []
                    if let index = store.items.firstIndex(where: { $0.id == it.id }) {
                        removed.append((index, it))
                    }
                    CoverStore.remove(for: it.url)
                    withAnimation { store.remove(it) }
                    flash("已删除链接（录像和截图已保留）",
                          undo: removed.isEmpty ? nil : { store.restore(removed) })
                }
                pendingDeleteLink = nil
            }
        } message: {
            Text("确认要删除该地址吗？\n录像和截图会保留，可在媒体库里查看。")
        }
        .alert(pendingMediaKind == .records ? "删除录像" : "删除截图",
               isPresented: $confirmDeleteMedia) {
            Button("取消", role: .cancel) { pendingMediaDelete = nil }
            Button("删除", role: .destructive) {
                if let it = pendingMediaDelete {
                    CaptureStore.shared.deleteMedia(
                        tag: String(it.url.stableHash.prefix(8)), kind: pendingMediaKind)
                    flash(pendingMediaKind == .records ? "已删除该条目的录像" : "已删除该条目的截图")
                }
                pendingMediaDelete = nil
            }
        } message: {
            Text(pendingMediaKind == .records
                 ? "确认要删除该条目的全部录像吗？\n链接和截图不受影响。"
                 : "确认要删除该条目的全部截图吗？\n链接和录像不受影响。")
        }
        .navigationTitle("媒体库")
        .navigationBarTitleDisplayMode(.large)
        .background(Theme.bgGradient.ignoresSafeArea())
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
                    DispatchQueue.main.async { playingAV = item }
                }
            )
        }
        .tint(Theme.accentAccessible)
        .toolbar {
            if editMode {
                ToolbarItem(placement: .topBarLeading) {
                    SelectionToggleButton(label: allVisibleSelected ? "取消全选" : "全选",
                                          isOn: !selected.isEmpty,
                                          action: toggleSelectAllVisible,
                                          enabled: !visibleItems.isEmpty)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { batchToggleHidden() } label: {
                        Image(systemName: batchHideSymbol)
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel(batchHideTitle)

                    Button { shareSelected() } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("分享 JSON")

                    Button(role: .destructive) { deleteSelected() } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("删除")

                    Button { exitEditMode() } label: {
                        Image(systemName: PlayerChrome.returnSymbol)
                    }
                    .accessibilityLabel("退出编辑")
                }
            } else {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { showAdd = true } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加")

                    Button {
                        presentMatrix(currentScope)
                    } label: {
                        Image(systemName: "square.grid.2x2")
                    }
                    .accessibilityLabel("矩阵播放")

                    Menu {
                        Button {
                            toggleHiddenModeRequest()
                        } label: {
                            Label(showHiddenMode ? "退出隐藏模式" : "查看隐藏项",
                                  systemImage: showHiddenMode ? "eye.slash" : "eye")
                        }

                        Button { presentJSONImporter() } label: {
                            Label("导入 JSON", systemImage: "doc.badge.plus")
                        }

                        Button { enterEditMode() } label: {
                            Label("编辑", systemImage: "pencil")
                        }

                        Menu {
                            ForEach([1, 2, 3], id: \.self) { n in
                                Button {
                                    gridColumns = n
                                } label: {
                                    HStack(spacing: 8) {
                                        Label(columnTitle(n), systemImage: columnSymbol(n))
                                        Spacer(minLength: 8)
                                        if gridColumns == n {
                                            Image(systemName: "checkmark")
                                                .accessibilityLabel("已选")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Label("排列方式", systemImage: "123.rectangle")
                        }

                        Button {
                            animateUI { groupByPlatform.toggle() }
                        } label: {
                            Label(groupByPlatform ? "取消分组" : "分组显示",
                                  systemImage: groupByPlatform ? "square.grid.3x3" : "square.grid.2x2")
                        }
                    } label: {
                        Image(systemName: showHiddenMode ? "eye.slash" : "ellipsis.circle")
                    }
                    .accessibilityLabel(showHiddenMode ? "退出隐藏模式" : "更多")
                }
            }
        }
        }
    }

    

    @ViewBuilder
    

    // MARK: - 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 编辑模式：左上全选 / 取消全选互动勾 + 右上 分享/删除/退出编辑 胶囊
            if editMode {
                HStack(spacing: 10) {
                    SelectionToggleButton(label: allVisibleSelected ? "取消全选" : "全选",
                                          isOn: !selected.isEmpty,
                                          action: toggleSelectAllVisible,
                                          enabled: !visibleItems.isEmpty)
                    Spacer()
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            editAction("square.and.arrow.up", label: "分享 JSON", enabled: !selected.isEmpty) {
                                shareSelected()
                            }
                            editAction(batchHideSymbol, label: batchHideTitle, enabled: !selected.isEmpty) {
                                batchToggleHidden()
                            }
                            editAction("trash", label: "删除", role: .destructive, enabled: !selected.isEmpty) {
                                deleteSelected()
                            }
                            editAction(PlayerChrome.returnSymbol, label: "退出编辑", enabled: true) {
                                exitEditMode()
                            }
                        }
                    }
                }
            }

            HStack(alignment: .center) {
                Text("媒体库")
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)

                Spacer()

                if !editMode {
                    GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        headerButton("plus", label: "添加") { showAdd = true }
                        headerButton("square.grid.2x2", label: "矩阵播放") {
                            presentMatrix(currentScope)
                        }

                        Menu {
                            Button {
                                toggleHiddenModeRequest()
                            } label: {
                                Label(showHiddenMode ? "退出隐藏模式" : "查看隐藏项",
                                      systemImage: showHiddenMode ? "eye.slash" : "eye")
                            }
                            .accessibilityLabel(showHiddenMode ? "退出隐藏模式" : "查看隐藏项")

                            Button {
                                enterEditMode()
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }

                            // 显式列项 + 勾选状态，避免空标题 Picker 的可访问性歧义
                            Menu {
                                ForEach([1, 2, 3], id: \.self) { n in
                                    Button {
                                        gridColumns = n
                                    } label: {
                                        HStack(spacing: 8) {
                                            Label(columnTitle(n), systemImage: columnSymbol(n))
                                            Spacer(minLength: 8)
                                            if gridColumns == n {
                                                Image(systemName: "checkmark")
                                                    .accessibilityLabel("已选")
                                            }
                                        }
                                    }
                                }
                            } label: {
                                Label("排列方式", systemImage: "123.rectangle")
                            }

                            Button {
                                animateUI { groupByPlatform.toggle() }
                            } label: {
                                Label(groupByPlatform ? "取消分组" : "分组显示",
                                      systemImage: groupByPlatform ? "square.grid.3x3" : "square.grid.2x2")
                            }

                        } label: {
                            Image(systemName: showHiddenMode ? "eye.slash" : "ellipsis.circle")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Theme.accentAccessible)
                        }
                        .buttonStyle(.glass)
                        .accessibilityLabel(showHiddenMode ? "退出隐藏模式" : "更多")
                    }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }

    // MARK: - 编辑模式

    private func enterEditMode() {
        animateUI {
            selected.removeAll()
            editMode = true
        }
    }

    private func exitEditMode() {
        animateUI {
            editMode = false
            selected.removeAll()
        }
    }

    private func toggleHiddenModeRequest() {
        if showHiddenMode {
            privacy.lock(reason: "用户退出隐藏模式")
            animateUI { showHiddenMode = false }
            exitEditMode()
            return
        }
        privacy.requestAccess(reason: "验证身份后查看隐藏内容") { granted in
            guard granted else { return }
            AppLog.shared.log("媒体库进入隐藏范围")
            animateUI { showHiddenMode = true }
        }
    }

    private func resetHiddenScopeForLock() {
        guard showHiddenMode || editMode else { return }
        showHiddenMode = false
        editMode = false
        selected.removeAll()
        AppLog.shared.log("媒体库隐藏范围已随隐私上锁收起")
    }

    /// 单个长按与编辑批量共用：条目范围变化时级联隐藏已有衍生媒体，并清理保留矩阵里不再属于该范围的格。
    private func changeVisibility(items: [StreamItem], hidden: Bool) {
        let ids = Set(items.map(\.id))
        let changed = store.setHidden(ids: ids, hidden: hidden)
        guard !changed.isEmpty else { return }
        if hidden {
            let tags = Set(changed.map { String($0.url.stableHash.prefix(8)) })
            CaptureStore.shared.hideArtifacts(fromSourceTags: tags)
        }
        NativeMatrixBoard.pruneRetainedBoardsAgainstStore()
        flash(hidden ? "已移出首页 \(changed.count) 条" : "已恢复到首页 \(changed.count) 条")
    }

    private func presentMatrix(_ scope: LibraryScope) {
        AppLog.shared.log("矩阵入口：scope=\(scope == .hidden ? "hidden" : "normal")，候选 \(store.items(in: scope).count) 条")
        matrixPresentation = MatrixPresentation(scope: scope)
    }

    private func batchToggleHidden() {
        guard !selected.isEmpty else { return }
        let items = store.items.filter { selected.contains($0.id) }
        let hide = currentScope == .normal
        exitEditMode()
        changeVisibility(items: items, hidden: hide)
    }

    private func toggleSelect(_ item: StreamItem) {
        if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
    }

    /// 顶部勾：一个都没选 → 全选当前显示的卡片；已全选 → 取消全选；部分选中 → 补齐全选。
    private func toggleSelectAllVisible() {
        let ids = Set(visibleItems.map(\.id))
        guard !ids.isEmpty else { return }
        animateUI {
            if ids.isSubset(of: selected) {
                selected.subtract(ids)
            } else {
                selected.formUnion(ids)
            }
        }
    }

    private func shareSelected() {
        let items = store.items.filter { selected.contains($0.id) }
        guard !items.isEmpty else { return }
        // 选择分享始终导出 JSON 文件：单选、多选都是同一种可再导入的格式。
        guard let file = StreamJSON.exportFile(items) else {
            flash("导出失败：无法生成 JSON 文件")
            return
        }
        AppLog.shared.log("分享 JSON：\(items.count) 条 → \(file.lastPathComponent)")
        sharePayload = SharePayload(items: [file])
    }

    private func presentJSONImporter() {
        guard let presenter = PlayerChrome.topViewController() else {
            let message = "JSON 导入失败：找不到当前页面"
            AppLog.shared.log(message)
            HUD.shared.show(message, seconds: 4)
            return
        }
        // 菜单点击先结束当前展示周期，再打开系统文档选择器，避免“present 时菜单仍在退场”的竞态。
        DispatchQueue.main.async {
            JSONDocumentImportCoordinator.shared.present(from: presenter)
        }
    }

    /// 点删除：先弹确认，不直接删
    private func deleteSelected() {
        guard !selected.isEmpty else { return }
        confirmBatchDelete = true
    }

    /// 确认后执行：只移除链接，录像/截图保留
    private func performBatchDelete() {
        let items = store.items.filter { selected.contains($0.id) }
        guard !items.isEmpty else { return }
        var removed: [(index: Int, item: StreamItem)] = []
        for it in items {
            if let index = store.items.firstIndex(where: { $0.id == it.id }) {
                removed.append((index, it))
            }
            CoverStore.remove(for: it.url)   // 封面缓存跟着清
            store.remove(it)
        }
        // 删除已经执行完成：退出编辑选择态，顶部操作栏收起；删除提示里的“撤销”仍独立可用。
        exitEditMode()
        flash("已删除 \(items.count) 个链接（录像和截图已保留）",
              undo: removed.isEmpty ? nil : { store.restore(removed) })
    }

    /// 编辑模式顶栏图标按钮（尺寸与全站一致）
    private func editAction(_ symbol: String, label: String,
                            role: ButtonRole? = nil, enabled: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(enabled ? Theme.accent : Theme.textTertiary)
        }
        .buttonStyle(.glass)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private func headerButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.accentAccessible)
        }
        .buttonStyle(.glass)
        .accessibilityLabel(label)
    }

    private func columnTitle(_ n: Int) -> String {
        switch n {
        case 1: return "单列布局"
        case 2: return "双列布局"
        default: return "三列布局"
        }
    }

    private func columnSymbol(_ n: Int) -> String {
        switch n {
        case 1: return "rectangle.grid.1x2"
        case 2: return "square.grid.2x2"
        default: return "square.grid.3x3"
        }
    }

    // MARK: - 状态标记（照在线状态检测设置页的两种样式）

    @ViewBuilder
    private func statusBadge(_ item: StreamItem) -> some View {
        OnlineStatusBadge(
            state: OnlineStatusBadge.state(
                for: item,
                checking: store.probing.contains(item.url)
            )
        )
    }

    // MARK: - 卡片

    private func nativeLiveSourceID(_ item: StreamItem) -> String {
        "media-native-live-\(item.id.uuidString)"
    }

    /// 单个格子：叠加编辑模式的删除按钮
    @ViewBuilder
    private func cell(_ item: StreamItem) -> some View {
        card(item)
            .overlay(alignment: .topTrailing) {
                if editMode {
                    // 选择圆环：未选空心，选中实心带勾（统一组件）
                    SelectRing(isSelected: selected.contains(item.id))
                        .padding(6)
                } else {
                    statusBadge(item)
                }
            }
            // 系统 zoom 的来源卡片：直播 destination 用同一 id 的 navigationTransition(.zoom)。
            .matchedTransitionSource(id: nativeLiveSourceID(item), in: nativeLiveNamespace)
            .onTapGesture {
                if editMode {
                    if reduceMotion { toggleSelect(item) }
                    else { withAnimation(.easeInOut(duration: 0.12)) { toggleSelect(item) } }
                    return
                }
                if !editMode {
                    // 该链接已在后台矩阵里播放 → 打开矩阵，而不是另起一路单播
                    if NativeMatrixBoard.isInMatrix(item.url, scope: currentScope) {
                        presentMatrix(currentScope)
                        return
                    }
                    playingAV = nil
                    store.markPlayed(item)
                    let playbackScope = currentScope
                    let route = StreamRouting.route(for: item.url)
                    AppLog.shared.log("点击播放 \(item.url.stableHash) → \(route.logName)")
                    StreamProbe.probe(item.url) { ok in
                        if !ok { flash("地址暂时连不上，仍尝试播放") }
                        if route.isNativeLive {
                            // 第三层：正常直播走 SwiftUI NavigationStack 推出，系统 zoom＋binding 驱动退页／恢复。
                            playingNativeLive = NativeLiveRoute(
                                item: item,
                                scope: playbackScope,
                                sourceID: nativeLiveSourceID(item)
                            )
                        } else {
                            playingAV = item
                        }
                    }
                }
            }
            .contextMenu {
                Button {
                    editingItem = item
                } label: {
                    Label("修改配置", systemImage: "pencil")
                }

                if let link = URLImport.makeLink(for: item) {
                    ShareLink(item: link) {
                        Label("分享链接", systemImage: "square.and.arrow.up")
                    }
                }

                Menu {
                    Button {
                        changeVisibility(items: [item], hidden: !item.isHidden)
                    } label: {
                        Label(item.isHidden ? "首页显示" : "首页移除",
                              systemImage: item.isHidden ? "eye" : "eye.slash")
                    }
                    Button {
                        pendingMediaDelete = item
                        pendingMediaKind = .records
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            confirmDeleteMedia = true
                        }
                    } label: {
                        Label("删除录像", systemImage: "video.slash")
                    }
                    Button {
                        pendingMediaDelete = item
                        pendingMediaKind = .shots
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            confirmDeleteMedia = true
                        }
                    } label: {
                        Label("删除截图", systemImage: "photo.on.rectangle")
                    }
                    Button(role: .destructive) {
                        // 先弹确认；只删链接，录像/截图保留
                        pendingDeleteLink = item
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            confirmDeleteLink = true
                        }
                    } label: {
                        Label("删除链接", systemImage: "trash")
                    }
                } label: {
                    Label("数据管理…", systemImage: "folder.badge.gearshape")
                }
            }
    }

    private func card(_ item: StreamItem) -> some View {
        // 用 Color.clear + aspectRatio 建立格子尺寸，overlay 填内容再 clip——
        // 这是唯一不会把图片拉变形的写法：
        //   scaledToFill 只裁不拉伸，clipShape 负责裁掉溢出部分。
        Theme.overlay(0.06)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                CoverImage(item: item, revision: store.coverRevision(for: item.url))
            }
            .overlay {
                // 只有首次添加后的探测扫光条；冷启动 / 定时检测只更新状态点，不闪封面。
                if store.firstAddProbing.contains(item.url) {
                    ShimmerBar()
                        .clipped()
                }
            }
            .overlay(alignment: .bottom) {
                ZStack(alignment: .bottomLeading) {
                    LinearGradient(colors: [.clear, .black.opacity(0.78)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 48)
                    VStack(alignment: .leading, spacing: 1) {
                        // 截图规则：名称/主播为空时显示平台名（默认 iPlayer）
                        Text(item.cardTopLine)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                        Text(item.cardMainLine)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.bottom, 6)
                }
                .frame(maxWidth: .infinity)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
    }

    // MARK: - 空状态

    @ViewBuilder
    private var emptyState: some View {
        if showHiddenMode {
            ContentUnavailableView("暂无隐藏数据",
                                   systemImage: "eye.slash",
                                   description: Text("你隐藏的播放地址将会安全地存放在这里"))
        } else {
            ContentUnavailableView {
                Label("媒体库空空如也", systemImage: "play.slash")
            } description: {
                Text("点击下方按钮或右上角 + 添加新的播放流")
            } actions: {
                Button { showAdd = true } label: {
                    Label("添加数据", systemImage: "plus")
                        .font(.headline)
                }
                // 空状态里的主操作：系统 large 尺寸 + prominent 玻璃，不再用紧凑的小号独立玻璃胶囊。
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .tint(Theme.accent)
            }
        }
    }

    // MARK: - 提示

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            FeedbackCapsule(text: t)
                .padding(.bottom, 96)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// 删除后的短提示：4 秒内可点“撤销”恢复列表项。
    /// 只恢复列表数据；封面缓存已清，不恢复封面文件。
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
            .padding(.bottom, 96)
        }
        .transition(.opacity)
    }

    private func flash(_ s: String, undo: (() -> Void)? = nil) {
        toastCtl.show(s, undo: undo)
    }
}

// MARK: - 添加地址

struct AddStreamView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tm = ThemeManager.shared

    @State private var name = ""
    @State private var anchor = ""
    @State private var cover = ""
    @State private var platform = "MyPlayer"
    @State private var url = ""
    @State private var remark = ""

    private let editing: Bool
    let onSave: (String, String, String, String, String, String) -> Void

    init(initial: StreamItem? = nil,
         onSave: @escaping (String, String, String, String, String, String) -> Void) {
        self.editing = (initial != nil)
        self.onSave = onSave
        _name = State(initialValue: initial?.roomName ?? "")
        _anchor = State(initialValue: initial?.anchorName ?? "")
        _cover = State(initialValue: initial?.coverImage ?? "")
        _platform = State(initialValue: initial?.platform ?? "MyPlayer")
        _url = State(initialValue: initial?.url ?? "")
        _remark = State(initialValue: initial?.remark ?? "")
    }

    var body: some View {
        NavigationStack {
        ZStack {
            Theme.bgGradient.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 16) {
                        // 基本信息
                        fieldGroup {
                            formRow("名称", text: $name, placeholder: "输入房间或频道名称")
                            rowDivider
                            formRow("主播", text: $anchor, placeholder: "输入主播名称")
                            rowDivider
                            formRow("封面", text: $cover, placeholder: "输入视频封面链接", keyboard: .URL)
                            rowDivider
                            formRow("平台", text: $platform, placeholder: "平台名称")
                        }

                        // 解析地址
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "link")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                Text("解析地址")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Theme.textPrimary)
                            }
                            .padding(.horizontal, 16)

                            ZStack(alignment: .topLeading) {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Theme.overlay(0.06))
                                if url.isEmpty {
                                    Text("请输入流媒体 URL…\n支持 http(s)、rtmp、rtsp、m3u8")
                                        .font(.system(.footnote, design: .monospaced))
                                        .foregroundStyle(Theme.textSecondary)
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
                                    .strokeBorder(Theme.cardStroke, lineWidth: 0.5)
                            )
                            .padding(.horizontal, 16)
                        }

                        // 备注
                        fieldGroup {
                            formRow("备注", text: $remark, placeholder: "添加自定义备注信息")
                        }
                    }
                    .padding(.top, 18)
                    .padding(.bottom, 40)
                }
        }
        .navigationTitle(editing ? "修改配置" : "添加地址")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Theme.accentAccessible)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel("关闭")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { save() } label: {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .tint(canSave ? Theme.accent : Theme.textTertiary)
                    .disabled(!canSave)
                    .accessibilityLabel("保存")
            }
        }
        }
        // 跟随用户外观；之前强制 dark 会让浅色模式下系统 placeholder 变白看不见。
        .preferredColorScheme(tm.preferredColorScheme)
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
               remark.trimmingCharacters(in: .whitespaces))
        dismiss()
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Theme.overlay(0.06))
            .frame(height: 0.5)
            .padding(.leading, 76)
    }

    private func fieldGroup<C: View>(@ViewBuilder content: () -> C) -> some View {
        VStack(spacing: 0) { content() }
            .background(Theme.overlay(0.06),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 0.5)
            )
            .padding(.horizontal, 16)
    }

    private func formRow(_ label: String, text: Binding<String>, placeholder: String,
                         secure: Bool = false, keyboard: UIKeyboardType = .default) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 52, alignment: .leading)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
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
    /// 该 URL 的封面版本（见 StreamStore.coverRevision）。版本变化只让这一张卡片重新读图，
    /// 不重建 ForEach / LazyVGrid，所以滚动位置和其他卡片都保持原位。
    var revision: Int = 0
    @State private var remote: UIImage?

    var body: some View {
        let _ = revision
        // 用 GeometryReader 拿到容器的真实尺寸，再按这个尺寸做 scaledToFill + clipped：
        // 只裁不缩放比例，任何宽高比都不会被拉伸。
        GeometryReader { geo in
            ZStack {
                Theme.coverPlaceholder

                if let img = image {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    Image(systemName: "play.rectangle")
                        .font(.caption)
                        .foregroundStyle(Theme.coverPlaceholderIcon)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: item.coverImage) { await loadRemote() }
    }

    private var image: UIImage? {
        if let mem = CoverStore.memoryImage(for: item.url) { return mem }
        if let local = CoverCache.shared.image(at: item.localCoverURL) {
            CoverStore.storeMemory(local, for: item.url)
            return local
        }
        return remote
    }

    private func loadRemote() async {
        guard CoverCache.shared.image(at: item.localCoverURL) == nil,
              let u = item.coverURL, !u.isFileURL else { return }
        guard let (data, _) = try? await URLSession.shared.data(from: u),
              let img = UIImage(data: data) else { return }
        await MainActor.run { remote = img }
    }
}

// MARK: - 检测中光条（自绘：SwiftUI 没有公开 shimmer API）
struct ShimmerBar: View {
    @State private var moving = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let diagonal = max(1, hypot(w, h))
            let bandHeight = max(18, min(w, h) * 0.42)
            let diagonalAngle = Double(atan2(h, w) * 180 / CGFloat.pi)

            ZStack {
                Color.black.opacity(0.08)
                if !reduceMotion {
                    Rectangle()
                        .fill(LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .white.opacity(0.03), location: 0.28),
                                .init(color: .white.opacity(0.20), location: 0.5),
                                .init(color: .white.opacity(0.03), location: 0.72),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom))
                        .frame(width: diagonal * 2.2, height: bandHeight)
                        // 光带本身垂直于左上→右下方向，移动时就是完整斜扫。
                        .rotationEffect(.degrees(diagonalAngle + 90))
                        .offset(
                            x: moving ? w + bandHeight : -bandHeight,
                            y: moving ? h + bandHeight : -bandHeight
                        )
                }
            }
            .frame(width: w, height: h)
            .clipped()
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.25).repeatForever(autoreverses: false)) {
                    moving = true
                }
            }
        .onChange(of: reduceMotion) { newValue in
            if newValue {
                moving = false
            } else {
                withAnimation(.linear(duration: 1.25).repeatForever(autoreverses: false)) {
                    moving = true
                }
            }
        }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 媒体库主体
