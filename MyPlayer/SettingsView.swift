import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss

    @AppStorage("readClipboard") private var readClipboard: Bool = false
    @AppStorage("coverRefresh")  private var coverRefresh: Int = 60
    @AppStorage("onlineCheck")   private var onlineCheck: Int = 60
    @AppStorage("forceHWDecode") private var forceHWDecode: Bool = false
    @AppStorage("autoRotate")    private var autoRotate: Bool = true

    @State private var showClearConfirm = false
    @State private var showAbout = false

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bgGradient.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: Theme.groupGap) {

                        // 通用
                        // 注：HIG 明确要求 app 不做自己的外观开关，跟随系统即可，
                        // 所以这里没有"主题外观"这一项。
                        group("通用") {
                            SettingRow(symbol: "doc.on.clipboard",
                                       title: "读取剪贴板",
                                       subtitle: readClipboard
                                            ? "启动时会检测剪贴板里的链接"
                                            : "已关闭 · 不会读取，也不会弹提示",
                                       highlighted: !readClipboard) {
                                Toggle("", isOn: $readClipboard)
                                    .labelsHidden()
                                    .tint(Theme.accent)
                                    .accessibilityLabel("读取剪贴板")
                            }
                            RowDivider()

                            SettingRow(symbol: "photo", title: "封面刷新") {
                                Menu {
                                    Button("不刷新") { coverRefresh = 0 }
                                    Button("30 秒") { coverRefresh = 30 }
                                    Button("60 秒") { coverRefresh = 60 }
                                    Button("5 分钟") { coverRefresh = 300 }
                                } label: {
                                    valueLabel(intervalLabel(coverRefresh))
                                }
                                .accessibilityLabel("封面刷新间隔，当前 \(intervalLabel(coverRefresh))")
                            }
                            RowDivider()

                            SettingRow(symbol: "antenna.radiowaves.left.and.right", title: "在线状态检测") {
                                Menu {
                                    Button("关闭") { onlineCheck = 0 }
                                    Button("30 秒") { onlineCheck = 30 }
                                    Button("60 秒") { onlineCheck = 60 }
                                    Button("5 分钟") { onlineCheck = 300 }
                                } label: {
                                    valueLabel(intervalLabel(onlineCheck))
                                }
                                .accessibilityLabel("在线状态检测间隔，当前 \(intervalLabel(onlineCheck))")
                            }
                        }

                        // 播放
                        group("播放") {
                            SettingRow(symbol: "cpu",
                                       title: "强制硬件解码",
                                       subtitle: forceHWDecode
                                            ? "占用低，个别源可能不兼容"
                                            : "软件解码，兼容性最好") {
                                Toggle("", isOn: $forceHWDecode)
                                    .labelsHidden()
                                    .tint(Theme.accent)
                                    .accessibilityLabel("强制硬件解码")
                            }
                            RowDivider()

                            SettingRow(symbol: "rotate.right", title: "自动旋转") {
                                Toggle("", isOn: $autoRotate)
                                    .labelsHidden()
                                    .tint(Theme.accent)
                                    .accessibilityLabel("自动旋转")
                            }
                        }

                        // 系统
                        group("系统") {
                            SettingRow(symbol: "internaldrive", title: "存储占用") {
                                Text(storageText)
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(Theme.textDecorative)
                            }
                            RowDivider()

                            Button { showClearConfirm = true } label: {
                                SettingRow(symbol: "trash", title: "清空播放列表") { chevron }
                            }
                            .buttonStyle(.plain)

                            RowDivider()

                            Button { showAbout = true } label: {
                                SettingRow(symbol: "info.circle", title: "关于") { chevron }
                            }
                            .buttonStyle(.plain)
                        }

                        Text(appVersion)
                            .font(.caption2)
                            .foregroundStyle(Theme.textDecorative)
                            .padding(.top, 2)
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 44)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                    }
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("返回")
                }
            }
            .alert("清空播放列表？", isPresented: $showClearConfirm) {
                Button("取消", role: .cancel) { }
                Button("清空", role: .destructive) {
                    withAnimation { store.clearAll() }
                }
            } message: {
                Text("将删除全部 \(store.items.count) 条记录，无法撤销。")
            }
            .sheet(isPresented: $showAbout) { aboutSheet }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 组件

    @ViewBuilder
    private func group<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            GroupHeader(text: title)
            GlassCard(radius: Theme.cardRadius) {
                VStack(spacing: 0) { content() }
            }
            .padding(.horizontal, Theme.hPad)
        }
    }

    private func valueLabel(_ s: String) -> some View {
        HStack(spacing: 5) {
            Text(s)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.textDecorative)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.textDecorative)
    }

    // MARK: - 文案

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
        return "MyPlayer  v\(v) (\(b))"
    }

    private var storageText: String {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("streams.json")
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        let kb = Double(size ?? 0) / 1024.0
        return String(format: "%.1f KB · %d 条", kb, store.items.count)
    }

    // MARK: - 关于

    private var aboutSheet: some View {
        NavigationStack {
            ZStack {
                Theme.bgGradient.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 20) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                                .frame(width: 80, height: 80)
                                .overlay(
                                    Image(systemName: "waveform")
                                        .font(.system(size: 32, weight: .light))
                                        .foregroundStyle(Theme.textSecondary)
                                )
                        }
                        .padding(.top, 22)
                        .accessibilityHidden(true)

                        VStack(spacing: 4) {
                            Text("MyPlayer")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                            Text(appVersion)
                                .font(.caption)
                                .foregroundStyle(Theme.textDecorative)
                        }

                        GlassCard(radius: Theme.cardRadius, padding: 16) {
                            VStack(alignment: .leading, spacing: 12) {
                                line("播放内核", "VLCKit · 内置 ffmpeg")
                                line("支持协议", "RTMP / HTTP-FLV / HLS / RTSP")
                                line("跳转协议", "iplayer2://import?payload=…")
                                line("剪贴板", "默认不读取")
                            }
                        }
                        .padding(.horizontal, Theme.hPad)

                        Spacer(minLength: 24)
                    }
                }
            }
            .navigationTitle("关于")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showAbout = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func line(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) {
            Text(k)
                .font(.footnote)
                .foregroundStyle(Theme.textDecorative)
                .frame(width: 76, alignment: .leading)
            Text(v)
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 0)
        }
    }
}
