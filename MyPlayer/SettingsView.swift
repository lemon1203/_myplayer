import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: StreamStore
    @ObservedObject private var captures = CaptureStore.shared
    @ObservedObject private var tm = ThemeManager.shared

    @AppStorage("readClipboard")  private var readClipboard: Bool = false
    @AppStorage("coverRefresh")   private var coverRefresh: Int = 60
    @AppStorage("onlineCheck")    private var onlineCheck: Int = 60
    @AppStorage("autoRotate")     private var autoRotate: Bool = true
    @AppStorage("recordBitrate")   private var recordBitrate: Int = 4_000_000
    @AppStorage("maxRecordSeconds") private var maxRecordSeconds: Int = 0
    @AppStorage("matrixColumns")   private var matrixColumns: Int = 2
    @AppStorage("dockOnExit")      private var dockOnExit: Bool = true
    @AppStorage("matrixClosePolicy") private var matrixClosePolicy: Int = 0
    @AppStorage("matrixFillMode")    private var matrixFillMode: Int = 0

    @State private var showAppearance = false
    @State private var showMatrix = false
    @State private var showCoverSettings = false
    @State private var showURLScheme = false
    @State private var showMessages = false
    @State private var showStorage = false
    @State private var showAbout = false
    @State private var toast: String?

    var body: some View {
        ZStack(alignment: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {

                    Text("设置")
                        .font(.largeTitle.weight(.bold))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 20)
                        .padding(.top, 14)

                    Text("欢迎使用 MyPlayer")
                        .font(.footnote)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 24)

                    // 通用
                    group("通用") {
                        Button { showAppearance = true } label: {
                            SettingRow(symbol: "paintbrush.fill", title: "主题外观") {
                                HStack(spacing: 8) {
                                    Text(tm.appearanceLabel)
                                        .font(.subheadline)
                                        .foregroundStyle(Theme.textSecondary)
                                    Circle().fill(tm.accent).frame(width: 15, height: 15)
                                    chevron
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        RowDivider()

                        SettingRow(symbol: "doc.on.clipboard",
                                   title: "读取剪贴板",
                                   highlighted: readClipboard) {
                            Toggle("", isOn: $readClipboard)
                                .labelsHidden()
                                .tint(tm.accent)
                                .accessibilityLabel("读取剪贴板")
                        }
                        RowDivider()

                        Button { showCoverSettings = true } label: {
                            SettingRow(symbol: "photo", title: "封面设置") {
                                HStack(spacing: 5) {
                                    Text(intervalLabel(coverRefresh))
                                        .font(.subheadline)
                                        .foregroundStyle(Theme.textSecondary)
                                    chevron
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        RowDivider()

                        Button { cycleOnline() } label: {
                            SettingRow(symbol: "antenna.radiowaves.left.and.right", title: "在线状态检测") {
                                HStack(spacing: 5) {
                                    Text(intervalLabel(onlineCheck))
                                        .font(.subheadline)
                                        .foregroundStyle(Theme.textSecondary)
                                    chevron
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        RowDivider()

                    }

                    // 播放设置
                    group("播放设置") {

                        SettingRow(symbol: "pip", title: "退出后停靠",
                                   subtitle: dockOnExit ? "播放页退出后保留悬浮小窗" : "退出即停止播放") {
                            Toggle("", isOn: $dockOnExit)
                                .labelsHidden()
                                .tint(tm.accent)
                                .accessibilityLabel("退出后停靠")
                        }
                        RowDivider()

                        SettingRow(symbol: "rotate.right", title: "自动旋转",
                                   subtitle: autoRotate ? "随设备旋转" : "已锁定竖屏") {
                            Toggle("", isOn: $autoRotate)
                                .labelsHidden()
                                .tint(tm.accent)
                                .accessibilityLabel("自动旋转")
                        }
                        RowDivider()

                        SettingRow(symbol: "dial.max", title: "录制码率",
                                   subtitle: bitrateLabel) {
                            Picker("", selection: $recordBitrate) {
                                Text("4 Mbps").tag(4_000_000)
                                Text("6 Mbps").tag(6_000_000)
                                Text("8 Mbps").tag(8_000_000)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .tint(tm.accent)
                        }
                        RowDivider()

                        SettingRow(symbol: "timer", title: "最大录像时间",
                                   subtitle: maxRecordSeconds == 0
                                        ? "不限制单次录像时间"
                                        : "每隔 \(maxRecordSeconds / 60) 分钟开启新的录像段") {
                            Picker("", selection: $maxRecordSeconds) {
                                Text("不限").tag(0)
                                Text("5 分钟").tag(300)
                                Text("10 分钟").tag(600)
                                Text("30 分钟").tag(1800)
                                Text("60 分钟").tag(3600)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .tint(tm.accent)
                        }
                        RowDivider()

                        Button { showMatrix = true } label: {
                            SettingRow(symbol: "square.grid.3x3", title: "矩阵设置") { chevron }
                        }
                        .buttonStyle(.plain)
                    }

                    Text("自动旋转受限于系统旋转锁定")
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 24)

                    // URL-SCHEME
                    group("URL-SCHEME") {
                        Button { showURLScheme = true } label: {
                            SettingRow(symbol: "link", title: "URL-SCHEME") { chevron }
                        }
                        .buttonStyle(.plain)
                    }

                    // 消息与通知
                    group("消息与通知") {
                        Button { showMessages = true } label: {
                            SettingRow(symbol: "bell.fill", title: "消息中心") { chevron }
                        }
                        .buttonStyle(.plain)
                    }

                    // 系统
                    group("系统") {
                        Button { showStorage = true } label: {
                            SettingRow(symbol: "internaldrive.fill", title: "存储空间") { chevron }
                        }
                        .buttonStyle(.plain)
                        RowDivider()

                    }

                    Text("当前版本：\(appVersion)")
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 110)
                }
                .padding(.top, 4)
            }
            .scrollIndicators(.hidden)

            if let t = toast { toastView(t) }
        }
        .onChange(of: autoRotate) { v in
            AppDelegate.allowRotation = v
        }
        .sheet(isPresented: $showAppearance) { appearanceSheet }
        .sheet(isPresented: $showMatrix) { matrixSheet }
        .sheet(isPresented: $showCoverSettings) { CoverSettingsView().environmentObject(store) }
        .sheet(isPresented: $showURLScheme) { urlSchemeSheet }
        .sheet(isPresented: $showMessages) { messagesSheet }
        .sheet(isPresented: $showStorage) { storageSheet }
        .sheet(isPresented: $showAbout) { infoSheet("关于", "MyPlayer\n\(appVersion)") }
    }

    // MARK: - 外观

    private var appearanceSheet: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Capsule()
                        .fill(Color.white.opacity(0.2))
                        .frame(width: 36, height: 5)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 10)

                    Text("主题外观")
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 24)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("显示模式")
                            .font(.footnote)
                            .foregroundStyle(Theme.textTertiary)
                            .padding(.horizontal, 24)
                        GlassCard(radius: Theme.cardRadius) {
                            VStack(spacing: 0) {
                                ForEach(Array(ThemeManager.appearances.enumerated()), id: \.offset) { idx, m in
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            tm.appearance = m.0
                                        }
                                    } label: {
                                        HStack {
                                            Text(m.1)
                                                .font(.body)
                                                .foregroundStyle(Theme.textPrimary)
                                            Spacer()
                                            if tm.appearance == m.0 {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: Theme.iconTiny, weight: .semibold))
                                                    .foregroundStyle(tm.accent)
                                            }
                                        }
                                        .frame(minHeight: 48)
                                        .padding(.horizontal, 15)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    if idx < ThemeManager.appearances.count - 1 { RowDivider(inset: 15) }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("强调色")
                            .font(.footnote)
                            .foregroundStyle(Theme.textTertiary)
                            .padding(.horizontal, 24)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 5),
                                  spacing: 18) {
                            ForEach(ThemeManager.palette, id: \.hex) { c in
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) { tm.accentHex = c.hex }
                                } label: {
                                    VStack(spacing: 5) {
                                        ZStack {
                                            Circle()
                                                .fill(Color(hex: UInt32(c.hex, radix: 16) ?? 0xFFFFFF))
                                                .frame(width: 44, height: 44)
                                            if tm.accentHex == c.hex {
                                                Circle()
                                                    .strokeBorder(Color.white, lineWidth: 2)
                                                    .frame(width: 52, height: 52)
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: Theme.iconTiny, weight: .bold))
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                        .frame(width: 52, height: 52)
                                        Text(c.name)
                                            .font(.caption2)
                                            .foregroundStyle(Theme.textSecondary)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(c.name)
                            }
                        }
                        .padding(.horizontal, 24)
                    }

                    Spacer(minLength: 30)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .preferredColorScheme(.dark)
    }

    // MARK: - URL Scheme 说明

    private var urlSchemeSheet: some View {
        sheetScaffold("URL-SCHEME") {
            VStack(alignment: .leading, spacing: 16) {
                Text("iplayer2://import?payload={Base64_URLEncode}")
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(tm.accent)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Text("编码管线：JSON 字符串 → Base64 → URLEncode。\n支持单条对象 {...} 或数组 [{...},{...}]。")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)

                VStack(alignment: .leading, spacing: 8) {
                    fieldLine("核心", "url[必填]、platform、remark、aesKey")
                    fieldLine("房间", "roomName、roomId、anchorName、anchorId")
                    fieldLine("界面", "coverImage、hot、type、typeInfo、typeImage、typeColor、autoUpdateJS")
                }
            }
        }
    }

    // MARK: - 存储

    private var storageSheet: some View {
        sheetScaffold("存储空间") {
            VStack(alignment: .leading, spacing: 16) {
                GlassCard(radius: Theme.cardRadius, padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        line("播放列表", "\(store.items.count) 条")
                        line("截图", "\(captures.shots.count) 张 · \(captures.totalText(.shots))")
                        line("录像", "\(captures.records.count) 个 · \(captures.totalText(.records))")
                        line("封面", "\(coverCount) 张")
                    }
                }

                VStack(spacing: 10) {
                    clearRow("清空截图", enabled: !captures.shots.isEmpty) {
                        captures.deleteAll(.shots)
                        flash("截图已清空")
                    }
                    clearRow("清空录像", enabled: !captures.records.isEmpty) {
                        captures.deleteAll(.records)
                        flash("录像已清空")
                    }
                    clearRow("清空封面", enabled: coverCount > 0) {
                        for it in store.items { CoverStore.remove(for: it.url) }
                        store.coverTick += 1
                        flash("封面已清空")
                    }
                }
            }
            .onAppear { captures.reload() }
        }
    }

    private var messagesSheet: some View {
        NavigationStack {
            Group {
                if store.messages.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "bell.slash")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(Theme.textTertiary)
                        Text("暂无消息").font(.footnote).foregroundStyle(Theme.textTertiary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(store.messages) { m in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(m.text).font(.subheadline)
                                Text(messageDate(m.date))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("消息中心")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showMessages = false }
                }
                ToolbarItem(placement: .cancellationAction) {
                    if !store.messages.isEmpty {
                        Button("清空", role: .destructive) { store.clearMessages() }
                    }
                }
            }
        }
    }

    private func messageDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: d)
    }

    private var coverCount: Int {
        store.items.reduce(0) { n, it in
            FileManager.default.fileExists(atPath: CoverStore.fileURL(for: it.url).path) ? n + 1 : n
        }
    }

    private func clearRow(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(enabled ? Theme.accent : Theme.textTertiary)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Color.white.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    // MARK: - 通用组件

    @ViewBuilder
    private func sheetScaffold<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Capsule()
                        .fill(Color.white.opacity(0.2))
                        .frame(width: 36, height: 5)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 10)
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 24)
                    content()
                        .padding(.horizontal, 20)
                    Spacer(minLength: 30)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
        .preferredColorScheme(.dark)
    }

    private func infoSheet(_ title: String, _ body: String) -> some View {
        sheetScaffold(title) {
            Text(body)
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
                .lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func group<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(Theme.textTertiary)
                .textCase(.uppercase)
                .kerning(0.4)
                .padding(.horizontal, 24)
            GlassCard(radius: Theme.cardRadius) {
                VStack(spacing: 0) { content() }
            }
            .padding(.horizontal, 20)
        }
    }

    private func fieldLine(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(k)
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 36, alignment: .leading)
            Text(v)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 0)
        }
    }

    private func line(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.footnote).foregroundStyle(Theme.textTertiary)
            Spacer()
            Text(v).font(.footnote.monospacedDigit()).foregroundStyle(Theme.textSecondary)
        }
    }

    private var bitrateLabel: String {
        switch recordBitrate {
        case 6_000_000: return "6 Mbps"
        case 8_000_000: return "8 Mbps"
        default:        return "4 Mbps"
        }
    }

    private var matrixSheet: some View {
        NavigationStack {
            List {
                Section("关闭策略") {
                    Picker("返回时", selection: $matrixClosePolicy) {
                        Text("直接销毁矩阵（释放资源）").tag(0)
                        Text("先确认再关闭").tag(1)
                    }
                    .pickerStyle(.inline)
                }
                Section("画面填充") {
                    Picker("默认填充", selection: $matrixFillMode) {
                        Text("适应（留黑边）").tag(0)
                        Text("填充（裁剪）").tag(1)
                        Text("拉伸").tag(2)
                    }
                    .pickerStyle(.inline)
                    Text("与单流全屏播放器的填充互不影响")
                        .font(.caption2)
                }
                Section("行列数") {
                    Picker("布局", selection: $matrixColumns) {
                        Text("2 × 2（4 路）").tag(2)
                        Text("3 × 3（9 路）").tag(3)
                    }
                    .pickerStyle(.inline)
                }
                Section("说明") {
                    Text("每格是一条独立的 RTMP 连接。只有第一格出声，其余静音。")
                        .font(.footnote)
                    Text("单格可单独录制；右上角按钮可把整屏拼成一个视频文件。")
                        .font(.footnote)
                }
            }
            .navigationTitle("矩阵设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showMatrix = false }
                }
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.textTertiary)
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
        .transition(.opacity)
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { toast = nil }
        }
    }

    // MARK: - 动作

    private func cycleOnline() {
        let opts = [0, 30, 60, 300]
        let i = opts.firstIndex(of: onlineCheck) ?? 2
        onlineCheck = opts[(i + 1) % opts.count]
        flash("在线检测：\(intervalLabel(onlineCheck))")
    }

    private func intervalLabel(_ v: Int) -> String {
        switch v {
        case 0: return "关闭"
        case 30: return "30 秒"
        case 60: return "60 秒"
        default: return "5 分钟"
        }
    }

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(v) (\(b))"
    }

}
