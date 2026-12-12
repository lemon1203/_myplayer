import SwiftUI

/// 媒体库：大标题 + 网格卡片
struct MediaView: View {
    @EnvironmentObject var store: StreamStore

    @State private var playing: StreamItem?
    @State private var showAdd = false
    @State private var toast: String?
    @State private var gridColumns = 3
    @State private var showMatrix = false
    @AppStorage("coverRefresh") private var coverRefresh: Int = 60
    @AppStorage("onlineCheck") private var onlineCheck: Int = 60

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: gridColumns)
    }

    var body: some View {
        ZStack(alignment: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header

                    if store.items.isEmpty {
                        emptyState
                            .padding(.top, 90)
                    } else {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(store.items) { item in
                                card(item)
                                    .onTapGesture { playing = item }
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
                                        Button(role: .destructive) {
                                            withAnimation { store.remove(item) }
                                        } label: { Label("删除", systemImage: "trash") }
                                    }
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
            CoverProbe.shared.onCaptured = { [weak store] in
                store?.coverTick &+= 1
            }
            store.startTimers()
        }
        .onDisappear { store.stopTimers() }
        .onChange(of: coverRefresh) { _ in store.startTimers() }
        .onChange(of: onlineCheck) { _ in store.startTimers() }
        .fullScreenCover(isPresented: $showMatrix) {
            MatrixView().environmentObject(store)
        }
        .fullScreenCover(item: $playing) { item in
            PlayerView(item: item).environmentObject(store)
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
                CoverProbe.shared.enqueue(url)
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
                headerButton("square.grid.2x2", label: "矩阵播放") { showMatrix = true }
                Menu {
                    Button { } label: { Label("查看隐藏项", systemImage: "eye") }
                    Button { } label: { Label("编辑", systemImage: "checkmark.circle") }
                    Menu {
                        Button("按添加时间") { }
                        Button("按名称") { }
                        Button("按最近播放") { }
                    } label: { Label("排列方式", systemImage: "arrow.up.arrow.down") }
                    Button { } label: { Label("分组显示", systemImage: "square.grid.2x2") }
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

    private func card(_ item: StreamItem) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.06))

            GeometryReader { geo in
                if let u = item.displayCoverURL {
                    AsyncImage(url: u) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable()
                                .scaledToFill()
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        case .failure:
                            placeholderArt(item)
                        default:
                            placeholderArt(item)
                        }
                    }
                } else {
                    placeholderArt(item)
                }
            }

            // 底部渐变 + 名称
            VStack {
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.72)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 46)
                    .overlay(alignment: .bottomLeading) {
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
            }

            // 右上角在线点：绿=在线，灰=离线，无点=未检测
            if let online = item.isOnline {
                Circle()
                    .fill(online ? Theme.live : Color.white.opacity(0.25))
                    .frame(width: 7, height: 7)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .topTrailing)
            }
        }
        .aspectRatio(0.82, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
    }

    private func placeholderArt(_ item: StreamItem) -> some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x24242A), Color(hex: 0x16161A)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "play.rectangle")
                .font(.system(size: Theme.iconInline, weight: .light))
                .foregroundStyle(Color.white.opacity(0.22))
        }
    }

    // MARK: - 空状态

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "play.slash")
                .font(.system(size: Theme.iconHero, weight: .ultraLight))
                .foregroundStyle(Color.white.opacity(0.28))

            VStack(spacing: 7) {
                Text("媒体库空空如也")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("点击下方按钮或右上角 + 添加新的播放流")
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
