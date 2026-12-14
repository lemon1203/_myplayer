import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var captures = CaptureStore.shared
    @ObservedObject private var tm = ThemeManager.shared

    @AppStorage("readClipboard")  private var readClipboard: Bool = false
    @AppStorage("coverRefresh")   private var coverRefresh: Int = 60
    @AppStorage("autoRotate")     private var autoRotate: Bool = true
    @AppStorage("recordBitrate")   private var recordBitrate: Int = 4_000_000
    @AppStorage("maxRecordSeconds") private var maxRecordSeconds: Int = 0
    @AppStorage("matrixColumns")   private var matrixColumns: Int = 2
    @AppStorage("matrixClosePolicy") private var matrixClosePolicy: Int = 0   // 0 后台继续 / 1 直接销毁
    @AppStorage("forceHWDecode")     private var forceHWDecode: Bool = true
    @AppStorage("bgRecord")          private var bgRecord: Bool = false
    @AppStorage("exitAutoPiP")       private var exitAutoPiP: Bool = false
    @AppStorage("backgroundAutoPiP") private var backgroundAutoPiP: Bool = false
    @AppStorage("onlineStatusCheckInterval") private var onlineInterval: Int = 60
    @AppStorage("onlineStatusBadgeStyle")    private var badgeStyle: Int = 0
    @State private var showOnlineStatus = false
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
                                .tint(Theme.accentAccessible)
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

                        Button { showOnlineStatus = true } label: {
                            SettingRow(symbol: "antenna.radiowaves.left.and.right", title: "在线状态检测") {
                                HStack(spacing: 5) {
                                    Text("\(onlineInterval)秒")
                                        .font(.subheadline)
                                        .foregroundStyle(Theme.textSecondary)
                                    chevron
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        RowDivider()

                    }

                    // 播放设置（顺序与 iPlayer 截图一致）
                    group("播放设置") {

                        SettingRow(symbol: "cpu", title: "强制硬件解码",
                                   subtitle: forceHWDecode ? "固定使用硬件解码" : "由系统自动选择") {
                            Toggle("", isOn: $forceHWDecode)
                                .labelsHidden()
                                .tint(Theme.accentAccessible)
                                .accessibilityLabel("强制硬件解码")
                        }
                        RowDivider()

                        SettingRow(symbol: "rotate.right", title: "自动旋转",
                                   subtitle: autoRotate ? "随设备旋转" : "已锁定竖屏") {
                            Toggle("", isOn: $autoRotate)
                                .labelsHidden()
                                .tint(Theme.accentAccessible)
                                .accessibilityLabel("自动旋转")
                        }
                        RowDivider()

                        SettingRow(symbol: "record.circle", title: "后台录播") {
                            Toggle("", isOn: $bgRecord)
                                .labelsHidden()
                                .tint(Theme.accentAccessible)
                                .accessibilityLabel("后台录播")
                        }
                        RowDivider()

                        SettingRow(symbol: "pip.exit", title: "退出自动画中画") {
                            Toggle("", isOn: $exitAutoPiP)
                                .labelsHidden()
                                .tint(Theme.accentAccessible)
                                .accessibilityLabel("退出自动画中画")
                        }
                        RowDivider()

                        SettingRow(symbol: "pip.enter", title: "后台自动画中画") {
                            Toggle("", isOn: $backgroundAutoPiP)
                                .labelsHidden()
                                .tint(Theme.accentAccessible)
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
        .onChange(of: autoRotate) { v in
            AppDelegate.allowRotation = v
        }
        .sheet(isPresented: $showAppearance) { AppearanceSettingsView() }
        .sheet(isPresented: $showMatrix) { matrixSheet }
        .sheet(isPresented: $showCoverSettings) { CoverSettingsView().environmentObject(store) }
        .sheet(isPresented: $showOnlineStatus) { OnlineStatusSettingsView().environmentObject(store) }
        .sheet(isPresented: $showURLScheme) { urlSchemeSheet }
        .sheet(isPresented: $showMessages) { messagesSheet }
        .sheet(isPresented: $showStorage) { StorageView() }
        .sheet(isPresented: $showAbout) { infoSheet("关于", "MyPlayer\n\(appVersion)") }
    }

    // MARK: - 外观

    

    // MARK: - URL Scheme 说明

    private var urlSchemeSheet: some View {
        sheetScaffold("URL-SCHEME") {
            VStack(alignment: .leading, spacing: 16) {
                Text("iplayer2://import?payload={Base64_URLEncode}")
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(tm.accent)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.overlay(0.06),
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

    

    private var messagesSheet: some View {
        NavigationStack {
            Group {
                if store.messages.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "bell.slash")
                            .font(.system(size: 30, weight: .medium, relativeTo: .title))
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
                // 左侧返回（和其他页面的导航习惯一致）
                ToolbarItem(placement: .cancellationAction) {
                    Button { showMessages = false } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: Theme.iconBar, weight: .semibold, relativeTo: .headline))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(Theme.accentAccessible)
                    .accessibilityLabel("返回")
                }
                // 右侧清空
                ToolbarItem(placement: .confirmationAction) {
                    if !store.messages.isEmpty {
                        Button("清空", role: .destructive) { store.clearMessages() }
                    }
                }
            }
        }
        .preferredColorScheme(tm.preferredColorScheme)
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

    

    // MARK: - 通用组件

    @ViewBuilder
    private func sheetScaffold<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        ZStack {
            Theme.bgGradient.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Capsule()
                        .fill(Theme.overlay(0.2))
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
        .preferredColorScheme(tm.preferredColorScheme)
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
                Section {
                    matrixOption(
                        title: "后台继续拉流（隐藏画面）",
                        subtitle: "保留所有槽位的解码管线与音频任务；但会持续占用带宽与设备电池电量。",
                        tag: 0, binding: $matrixClosePolicy)
                    matrixOption(
                        title: "直接销毁矩阵（释放资源）",
                        subtitle: "彻底断开所有媒体流并销毁底层播放器实例，释放资源。",
                        tag: 1, binding: $matrixClosePolicy)
                } header: {
                    Text("矩阵关闭策略")
                } footer: {
                    Text("设置在多流矩阵界面触发系统返回手势或点击返回按钮时的默认响应策略。")
                }

                Section {
                    matrixOption(
                        title: "适应",
                        subtitle: "保持原始画面比例完整显示，槽位会有空白区域或黑边填充。",
                        tag: 0, binding: $matrixFillMode)
                    matrixOption(
                        title: "填充",
                        subtitle: "保持原始画面比例铺满整个槽位，超出槽位边界的画面将被裁剪。",
                        tag: 1, binding: $matrixFillMode)
                    matrixOption(
                        title: "拉伸",
                        subtitle: "忽略原始画面宽高比，强制拉伸画面以填满整个矩阵槽位。",
                        tag: 2, binding: $matrixFillMode)
                } header: {
                    Text("画面填充模式")
                } footer: {
                    Text("设置在多流矩阵网格中各槽位播放器的默认画面填充策略，与单流全屏播放器相互独立。")
                }
            }
            .navigationTitle("矩阵设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { showMatrix = false } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: Theme.iconBar, weight: .semibold, relativeTo: .headline))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(Theme.accentAccessible)
                    .accessibilityLabel("返回")
                }
            }
        }
        .preferredColorScheme(tm.preferredColorScheme)
    }

    /// 带说明文字的单选项行（iPlayer 那种：标题 + 灰色说明 + 勾）
    private func matrixOption(title: String, subtitle: String,
                              tag: Int, binding: Binding<Int>) -> some View {
        Button {
            binding.wrappedValue = tag
        } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(Theme.textPrimary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if binding.wrappedValue == tag {
                    Image(systemName: "checkmark")
                        .font(.system(size: Theme.iconTiny, weight: .semibold, relativeTo: .caption))
                        .foregroundStyle(Theme.accentAccessible)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: Theme.iconTiny, weight: .semibold, relativeTo: .caption))
            .foregroundStyle(Theme.textTertiary)
            .accessibilityHidden(true)
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            Text(t)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.inverseText)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .inverseCapsule()
                .padding(.bottom, 96)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func flash(_ s: String) {
        higAnimate { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            higAnimate { toast = nil }
        }
    }

    private func higAnimate(_ changes: () -> Void) {
        if reduceMotion { changes() } else { withAnimation(changes) }
    }

    // MARK: - 动作

    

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
