import SwiftUI

/// 设置里的二级入口：整行都是可点击区域，包含标题与右侧箭头之间的空白。
private struct SettingsNavigationRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 16)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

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
    @AppStorage("keepBackgroundPlayback")        private var keepBackgroundPlayback: Bool = false
    @AppStorage("continueRecordingInBackground") private var continueRecordingInBackground: Bool = false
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
    @State private var showPiPSpike = false
    @State private var toast: String?

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                List {
                    Section("通用") {
                        Button { showPiPSpike = true } label: {
                            settingsLabel("PiP 导航栈验证（测试）", symbol: "pip.enter")
                        }
                        .buttonStyle(SettingsNavigationRowStyle())
                        .listRowInsets(EdgeInsets())

                        Button { showAppearance = true } label: {
                            HStack(spacing: 12) {
                                settingsLabel("主题外观", symbol: "paintbrush.fill")
                                Spacer(minLength: 8)
                                Text(tm.appearanceLabel).foregroundStyle(.secondary)
                                Circle().fill(tm.accent).frame(width: 15, height: 15)
                                chevron
                            }
                        }
                        .buttonStyle(SettingsNavigationRowStyle())
                        .listRowInsets(EdgeInsets())

                        Toggle(isOn: $readClipboard) {
                            settingsToggleLabel("读取剪贴板", symbol: "doc.on.clipboard")
                        }
                            .tint(Theme.accentAccessible)

                        Button { showCoverSettings = true } label: {
                            HStack(spacing: 12) {
                                settingsLabel("封面设置", symbol: "photo")
                                Spacer(minLength: 8)
                                Text(intervalLabel(coverRefresh)).foregroundStyle(.secondary)
                                chevron
                            }
                        }
                        .buttonStyle(SettingsNavigationRowStyle())
                        .listRowInsets(EdgeInsets())

                        Button { showOnlineStatus = true } label: {
                            HStack(spacing: 12) {
                                settingsLabel("在线状态检测", symbol: "antenna.radiowaves.left.and.right")
                                Spacer(minLength: 8)
                                Text("\(onlineInterval)秒").foregroundStyle(.secondary)
                                chevron
                            }
                        }
                        .buttonStyle(SettingsNavigationRowStyle())
                        .listRowInsets(EdgeInsets())
                    }

                    Section {
                        Toggle(isOn: $forceHWDecode) {
                            settingsToggleLabel("强制硬件解码", symbol: "cpu",
                                                subtitle: forceHWDecode ? "固定使用硬件解码" : "由系统自动选择")
                        }
                        .tint(Theme.accentAccessible)
                        .accessibilityLabel("强制硬件解码")

                        Toggle(isOn: $autoRotate) {
                            settingsToggleLabel("自动旋转", symbol: "rotate.right",
                                                subtitle: autoRotate ? "随设备旋转" : "已锁定竖屏")
                        }
                        .tint(Theme.accentAccessible)
                        .accessibilityLabel("自动旋转")

                        Toggle(isOn: Binding(
                            get: { keepBackgroundPlayback },
                            set: { enabled in
                                keepBackgroundPlayback = enabled
                                if !enabled { continueRecordingInBackground = false }
                            }
                        )) {
                            settingsToggleLabel("保持后台播放", symbol: "play.circle",
                                                subtitle: keepBackgroundPlayback
                                                ? "返回桌面后继续播放"
                                                : "返回桌面停止播放")
                        }
                        .tint(Theme.accentAccessible)
                        Toggle(isOn: Binding(
                            get: { keepBackgroundPlayback && continueRecordingInBackground },
                            set: { continueRecordingInBackground = $0 }
                        )) {
                            settingsToggleLabel("后台继续录制", symbol: "record.circle",
                                                subtitle: keepBackgroundPlayback
                                                ? (continueRecordingInBackground
                                                   ? "返回桌面后，正在录制的视频不会中断"
                                                   : "返回桌面时，正在录制的视频会先保存并停止")
                                                : "请先开启“保持后台播放”")
                        }
                        .tint(Theme.accentAccessible)
                        .disabled(!keepBackgroundPlayback)
                        .opacity(keepBackgroundPlayback ? 1 : 0.55)
                        Toggle(isOn: $exitAutoPiP) {
                            settingsToggleLabel("退出自动画中画", symbol: "pip.exit")
                        }
                            .tint(Theme.accentAccessible)
                        Toggle(isOn: $backgroundAutoPiP) {
                            settingsToggleLabel("后台自动画中画", symbol: "pip.enter")
                        }
                            .tint(Theme.accentAccessible)

                        Button { showMatrix = true } label: {
                            HStack(spacing: 12) {
                                settingsLabel("矩阵设置", symbol: "square.grid.3x3")
                                Spacer(minLength: 8)
                                chevron
                            }
                        }
                        .buttonStyle(SettingsNavigationRowStyle())
                        .listRowInsets(EdgeInsets())
                    } header: {
                        Text("播放设置")
                    } footer: {
                        Text("自动旋转受限于系统旋转锁定")
                    }

                    Section("URL-SCHEME") {
                        Button { showURLScheme = true } label: {
                            HStack(spacing: 12) {
                                settingsLabel("URL-SCHEME", symbol: "link")
                                Spacer(minLength: 8)
                                chevron
                            }
                        }
                        .buttonStyle(SettingsNavigationRowStyle())
                        .listRowInsets(EdgeInsets())
                    }

                    Section("消息与通知") {
                        Button { showMessages = true } label: {
                            HStack(spacing: 12) {
                                settingsLabel("消息中心", symbol: "bell.fill")
                                Spacer(minLength: 8)
                                chevron
                            }
                        }
                        .buttonStyle(SettingsNavigationRowStyle())
                        .listRowInsets(EdgeInsets())
                    }

                    Section {
                        Button { showStorage = true } label: {
                            HStack(spacing: 12) {
                                settingsLabel("存储空间", symbol: "internaldrive.fill")
                                Spacer(minLength: 8)
                                chevron
                            }
                        }
                        .buttonStyle(SettingsNavigationRowStyle())
                        .listRowInsets(EdgeInsets())

                        Button { showAbout = true } label: {
                            HStack(spacing: 12) {
                                settingsLabel("关于 MyPlayer", symbol: "info.circle.fill")
                                Spacer(minLength: 8)
                                chevron
                            }
                        }
                        .buttonStyle(SettingsNavigationRowStyle())
                        .listRowInsets(EdgeInsets())
                    } header: {
                        Text("系统")
                    } footer: {
                        Text("当前版本：\(appVersion)")
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(Theme.bgGradient.ignoresSafeArea())

                if let t = toast { toastView(t) }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .tint(Theme.accentAccessible)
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
            .sheet(isPresented: $showPiPSpike) { LivePiPNavigationSpike() }
        }
    }

    /// 原生 List 行内 Label：标题走系统 primary，图标用主题强调色，行本身由系统 List 绘制。
    private func settingsLabel(_ title: String, symbol: String) -> some View {
        Label {
            Text(title).foregroundStyle(Theme.textPrimary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(Theme.accentAccessible)
        }
        .labelStyle(.titleAndIcon)
    }

    /// Toggle 的原生 label：图标 + 标题（+ 可选副标题）。Toggles 不能只传字符串，否则会只剩开关和文字、没有图标。
    private func settingsToggleLabel(_ title: String, symbol: String, subtitle: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(Theme.accentAccessible)
                .frame(width: 24, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Theme.textPrimary)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - 外观

    

    // MARK: - URL Scheme 说明

    private var urlSchemeSheet: some View {
        sheetScaffold("URL-SCHEME") {
            VStack(alignment: .leading, spacing: 16) {
                Text("myplayer://import?payload={Base64_URLEncode}")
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
                    fieldLine("核心", "url[必填]、platform、remark")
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
                            .font(.title.weight(.medium))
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
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.bgGradient.ignoresSafeArea())
            .navigationTitle("消息中心")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // 设置二级 sheet 统一用圆形 x 关闭，与真正的导航返回区分。
                ToolbarItem(placement: .cancellationAction) {
                    Button { showMessages = false } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("关闭")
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

    private func sheetScaffold<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        NativeInfoSheet(title: title, content: content())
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
                        title: "隐藏并保持播放",
                        subtitle: "只在应用内隐藏矩阵，画面继续播放；返回桌面后是否继续，由“保持后台播放”决定。",
                        tag: 0, binding: $matrixClosePolicy)
                    matrixOption(
                        title: "直接销毁矩阵（释放资源）",
                        subtitle: "彻底断开所有媒体流并销毁底层播放器实例，释放资源。",
                        tag: 1, binding: $matrixClosePolicy)
                } header: {
                    Text("矩阵关闭策略")
                } footer: {
                    Text("只影响在矩阵页点返回时的行为；返回桌面后是否继续，由“保持后台播放”和“后台继续录制”决定。")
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
            .scrollContentBackground(.hidden)
            .background(Theme.bgGradient.ignoresSafeArea())
            .navigationTitle("矩阵设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { showMatrix = false } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("关闭")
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
                        .font(.caption.weight(.semibold))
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
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.textTertiary)
            .accessibilityHidden(true)
    }

    private func toastView(_ t: String) -> some View {
        VStack {
            Spacer()
            FeedbackCapsule(text: t)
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
        if reduceMotion {
            changes()
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                changes()
            }
        }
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

/// URL-SCHEME / 关于等说明性 sheet：原生 NavigationStack + toolbar，不再自绘标题和关闭入口。
private struct NativeInfoSheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let content: Content

    init(title: String, content: Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    content
                        .padding(.horizontal, 20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 12)
                .padding(.bottom, 30)
            }
            .background(Theme.bgGradient.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("关闭")
                }
            }
        }
    }
}
