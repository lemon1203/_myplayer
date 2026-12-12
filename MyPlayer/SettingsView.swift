import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: StreamStore
    @ObservedObject private var tm = ThemeManager.shared

    @AppStorage("readClipboard")  private var readClipboard: Bool = false
    @AppStorage("coverRefresh")   private var coverRefresh: Int = 60
    @AppStorage("onlineCheck")    private var onlineCheck: Int = 60
    @AppStorage("iCloudSync")     private var iCloudSync: Bool = false
    @AppStorage("forceHWDecode")  private var forceHWDecode: Bool = false
    @AppStorage("autoRotate")     private var autoRotate: Bool = true
    @AppStorage("bgRecord")       private var bgRecord: Bool = false
    @AppStorage("autoPipExit")    private var autoPipExit: Bool = false
    @AppStorage("autoPipBg")      private var autoPipBg: Bool = false

    @State private var showAppearance = false
    @State private var showMatrix = false
    @State private var showURLScheme = false
    @State private var showMessages = false
    @State private var showStorage = false
    @State private var showPro = false
    @State private var showClearConfirm = false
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

                    // Pro 卡片
                    Button { showPro = true } label: {
                        HStack(spacing: 13) {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color(hex: 0xF5C542))
                                .frame(width: 32, height: 32)
                                .overlay(
                                    Image(systemName: "crown.fill")
                                        .font(.system(size: 15))
                                        .foregroundStyle(.white)
                                )
                            Text("获得更多功能")
                                .font(.body)
                                .foregroundStyle(Theme.textPrimary)
                            Spacer()
                            ProBadge()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .frame(minHeight: 52)
                        .padding(.horizontal, 15)
                        .background(Color.white.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
                        )
                        .padding(.horizontal, 20)
                    }
                    .buttonStyle(.plain)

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

                        Button { cycleCover() } label: {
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

                        SettingRow(symbol: "icloud.fill", title: "iCloud 同步") {
                            Toggle("", isOn: $iCloudSync)
                                .labelsHidden()
                                .tint(tm.accent)
                                .accessibilityLabel("iCloud 同步")
                        }
                    }

                    // 播放设置
                    group("播放设置") {
                        SettingRow(symbol: "cpu", title: "强制硬件解码") {
                            Toggle("", isOn: $forceHWDecode)
                                .labelsHidden()
                                .tint(tm.accent)
                                .accessibilityLabel("强制硬件解码")
                        }
                        RowDivider()

                        SettingRow(symbol: "rotate.right", title: "自动旋转") {
                            Toggle("", isOn: $autoRotate)
                                .labelsHidden()
                                .tint(tm.accent)
                                .accessibilityLabel("自动旋转")
                        }
                        RowDivider()

                        SettingRow(symbol: "record.circle", title: "后台录播", pro: true) {
                            Toggle("", isOn: $bgRecord)
                                .labelsHidden()
                                .tint(tm.accent)
                                .accessibilityLabel("后台录播")
                        }
                        RowDivider()

                        SettingRow(symbol: "pip.exit", title: "退出自动画中画", pro: true) {
                            Toggle("", isOn: $autoPipExit)
                                .labelsHidden()
                                .tint(tm.accent)
                                .accessibilityLabel("退出自动画中画")
                        }
                        RowDivider()

                        SettingRow(symbol: "pip", title: "后台自动画中画", pro: true) {
                            Toggle("", isOn: $autoPipBg)
                                .labelsHidden()
                                .tint(tm.accent)
                                .accessibilityLabel("后台自动画中画")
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
        .alert("清空媒体库？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) { }
            Button("清空", role: .destructive) { withAnimation { store.clearAll() } }
        } message: {
            Text("将删除全部 \(store.items.count) 条记录，无法撤销。")
        }
        .sheet(isPresented: $showAppearance) { appearanceSheet }
        .sheet(isPresented: $showMatrix) { infoSheet("矩阵设置", "最多 3×3 共 9 路并发播放。\n当前版本暂未实现矩阵播放。") }
        .sheet(isPresented: $showURLScheme) { urlSchemeSheet }
        .sheet(isPresented: $showMessages) { infoSheet("消息中心", "暂无消息。") }
        .sheet(isPresented: $showStorage) { storageSheet }
        .sheet(isPresented: $showPro) { infoSheet("获得更多功能", "后台录播、画中画、矩阵播放等高级功能\n当前版本尚未实现。") }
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
                                                    .font(.system(size: 14, weight: .semibold))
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
                                                    .font(.system(size: 14, weight: .bold))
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
                        line("播放列表", storageText)
                        line("截图", snapshotCountText)
                        line("录制", "0 个")
                    }
                }
                Button(role: .destructive) {
                    showStorage = false
                    showClearConfirm = true
                } label: {
                    Text("清空媒体库")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Color.white.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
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

    private func bullet(_ s: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(tm.accent).frame(width: 4, height: 4).padding(.top, 6)
            Text(s).font(.footnote).foregroundStyle(Theme.textSecondary)
        }
    }

    private func line(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.footnote).foregroundStyle(Theme.textTertiary)
            Spacer()
            Text(v).font(.footnote.monospacedDigit()).foregroundStyle(Theme.textSecondary)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.textTertiary)
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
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

    private func cycleCover() {
        let opts = [0, 30, 60, 300]
        let i = opts.firstIndex(of: coverRefresh) ?? 2
        coverRefresh = opts[(i + 1) % opts.count]
        flash("封面刷新：\(intervalLabel(coverRefresh))")
    }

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

    private var storageText: String {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("streams.json")
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        let kb = Double(size) / 1024.0
        return String(format: "%.1f KB · %d 条", kb, store.items.count)
    }

    private var snapshotCountText: String {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let n = files.filter { $0.hasPrefix("snap_") }.count
        return "\(n) 张"
    }
}
