import SwiftUI

struct ListView: View {
    @EnvironmentObject var store: StreamStore

    @State private var playing: StreamItem?
    @State private var showAdd = false
    @State private var showSettings = false
    @State private var addURL = ""
    @State private var addName = ""
    @State private var toast: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bgGradient.ignoresSafeArea()

                if store.items.isEmpty {
                    emptyState
                } else {
                    content
                }

                if let t = toast { toastView(t) }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    header
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("设置")
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .sheet(isPresented: $showAdd) { addSheet }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .onReceive(store.$importMessage) { msg in
                guard let msg, !msg.isEmpty else { return }
                flash(msg)
                store.importMessage = nil
            }
            .fullScreenCover(item: $playing) { item in
                PlayerView(item: item).environmentObject(store)
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 顶部

    private var header: some View {
        VStack(spacing: 1) {
            Text("播放列表")
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)
            if !store.items.isEmpty {
                Text("\(store.items.count) 条")
                    .font(.caption2)
                    .foregroundStyle(Theme.textDecorative)
            }
        }
    }

    // MARK: - 列表

    private var content: some View {
        List {
            ForEach(store.items) { item in
                PressableCard(radius: Theme.cardRadius) {
                    playing = item
                } content: {
                    cardBody(item)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: Theme.cardGap / 2,
                                          leading: Theme.hPad,
                                          bottom: Theme.cardGap / 2,
                                          trailing: Theme.hPad))
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            store.remove(item)
                        }
                        flash("已删除")
                    } label: { Label("删除", systemImage: "trash") }
                }
                .swipeActions(edge: .leading) {
                    Button {
                        if let link = URLImport.makeLink(for: item) {
                            UIPasteboard.general.string = link
                            flash("导入链接已复制")
                        }
                    } label: { Label("复制", systemImage: "doc.on.doc") }
                    .tint(Theme.accent)
                }
                .contextMenu {
                    Button {
                        if let link = URLImport.makeLink(for: item) {
                            UIPasteboard.general.string = link
                            flash("导入链接已复制")
                        }
                    } label: { Label("复制导入链接", systemImage: "doc.on.doc") }
                    Button(role: .destructive) {
                        withAnimation { store.remove(item) }
                    } label: { Label("删除", systemImage: "trash") }
                }
            }

            // 底部添加按钮
            Button { showAdd = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                    Text("添加播放流")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 14, leading: Theme.hPad, bottom: 40, trailing: Theme.hPad))
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color.clear)
        .refreshable { store.load(); flash("已刷新") }
    }

    private func cardBody(_ item: StreamItem) -> some View {
        HStack(spacing: 13) {
            cover(item)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName)
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)

                Text(item.subtitle)
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)

                if hasTags(item) {
                    HStack(spacing: 5) { tags(item) }
                        .padding(.top, 1)
                }
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textDecorative)
        }
        .padding(13)
    }

    private func cover(_ item: StreamItem) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.innerRadius, style: .continuous)
                .fill(Color.white.opacity(0.05))
            if let u = item.coverURL {
                AsyncImage(url: u) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable().aspectRatio(contentMode: .fill)
                    case .failure:
                        Image(systemName: "photo")
                            .font(.title3)
                            .foregroundStyle(Theme.textDecorative)
                    default:
                        ProgressView().scaleEffect(0.5).tint(Theme.textDecorative)
                    }
                }
            } else {
                Image(systemName: "waveform")
                    .font(.title3.weight(.light))
                    .foregroundStyle(Theme.textDecorative)
            }
        }
        .frame(width: 88, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: Theme.innerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.innerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func hasTags(_ item: StreamItem) -> Bool {
        item.roomNumber != nil || (item.platform?.isEmpty == false) || (item.hot?.isEmpty == false)
    }

    @ViewBuilder
    private func tags(_ item: StreamItem) -> some View {
        if let r = item.roomNumber { chip("房间 \(r)", Theme.textDecorative) }
        if let p = item.platform, !p.isEmpty { chip(p, Theme.accent) }
        if let h = item.hot, !h.isEmpty { chip("热度 \(h)", Theme.textSecondary) }
    }

    private func chip(_ s: String, _ c: Color) -> some View {
        Text(s)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 2.5)
            .background(c.opacity(0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .foregroundStyle(c)
    }

    // MARK: - 空状态

    private var emptyState: some View {
        VStack(spacing: 18) {
            EmptyGlyph(symbol: "waveform")
            VStack(spacing: 7) {
                Text("还没有播放流")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("支持 URL Scheme 自动导入\n也可以手动粘贴地址")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            }
            Button { showAdd = true } label: {
                Text("添加播放流")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 26).padding(.vertical, 12)
                    .background(Theme.accent, in: Capsule())
                    .foregroundStyle(.white)
            }
            .padding(.top, 4)
        }
        .padding(30)
    }

    // MARK: - 提示

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.accent)
                Text(t)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.cardStroke, lineWidth: 0.5))
            .padding(.bottom, 30)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func flash(_ s: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.7) {
            withAnimation(.easeIn(duration: 0.2)) { toast = nil }
        }
    }

    // MARK: - 添加

    private var addSheet: some View {
        NavigationStack {
            ZStack {
                Theme.bgGradient.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 22) {
                        VStack(alignment: .leading, spacing: 0) {
                            GroupHeader(text: "播放地址")
                            GlassCard(radius: Theme.cardRadius) {
                                TextField("rtmp://  或  http://…flv  或  .m3u8",
                                          text: $addURL, axis: .vertical)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .keyboardType(.URL)
                                    .font(.system(.subheadline, design: .monospaced))
                                    .foregroundStyle(Theme.textPrimary)
                                    .padding(.horizontal, 15)
                                    .padding(.vertical, 15)
                                    .frame(minHeight: 52)
                            }
                        }

                        VStack(alignment: .leading, spacing: 0) {
                            GroupHeader(text: "名称（可选）")
                            GlassCard(radius: Theme.cardRadius) {
                                TextField("房间名 / 备注", text: $addName)
                                    .font(Theme.rowTitle)
                                    .foregroundStyle(Theme.textPrimary)
                                    .padding(.horizontal, 15)
                                    .padding(.vertical, 15)
                                    .frame(minHeight: 52)
                            }
                        }

                        Button {
                            submitAdd()
                        } label: {
                            Text("添加")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .background(
                                    canSubmit ? Theme.accent : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                                )
                                .foregroundStyle(canSubmit ? Color(hex: 0x0A0A0F) : Theme.textDecorative)
                        }
                        .disabled(!canSubmit)
                    }
                    .padding(.horizontal, Theme.hPad)
                    .padding(.top, 10)
                }
            }
            .navigationTitle("添加播放流")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAdd = false }
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var canSubmit: Bool {
        !addURL.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func submitAdd() {
        let u = addURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return }
        var it = StreamItem(url: u)
        let n = addName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { it.roomName = n }
        let added = store.add(it)
        flash(added ? "已添加" : "已存在，已更新")
        addURL = ""; addName = ""
        showAdd = false
    }
}
