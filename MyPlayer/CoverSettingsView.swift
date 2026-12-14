import SwiftUI

/// 封面设置（照 iPlayer 截图逐项还原：显示封面 / 自动更新封面 / 更新间隔）
struct CoverSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: StreamStore
    @ObservedObject private var tm = ThemeManager.shared

    @AppStorage("showCover")          private var showCover: Bool = true
    @AppStorage("autoUpdateCover")    private var autoUpdate: Bool = false
    @AppStorage("coverRefresh")       private var interval: Int = 60

    @State private var secondsText: String = ""
    private let presets = [30, 60, 180, 300]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    togglesCard
                    intervalCard
                }
                .padding(.horizontal, Theme.hPad)
                .padding(.top, 6)
                .padding(.bottom, 40)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("封面设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "chevron.backward") }
                }
            }
            .onAppear { secondsText = String(interval) }
            .onChange(of: showCover) { _ in store.restartTimersWithoutImmediateProbe() }
            .onChange(of: autoUpdate) { _ in store.restartTimersWithoutImmediateProbe() }
            .onChange(of: interval) { _ in store.restartTimersWithoutImmediateProbe() }
            .preferredColorScheme(tm.resolvedColorScheme)
        }
    }

    private var togglesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                row(icon: "photo", title: "显示封面", isOn: $showCover)
                RowDivider()
                row(icon: "photo.badge.arrow.down", title: "自动更新封面", isOn: $autoUpdate)
            }
            .padding(.horizontal, 14)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .strokeBorder(Theme.cardStroke, lineWidth: 0.5))

            Text("开启「显示封面」后将在首页卡片展示房间封面。开启「自动更新封面」后，未自定义封面的网络流媒体房间在列表可见且流媒体在线时将自动刷新封面首帧。")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
        }
    }

    private func row(icon: String, title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 30, height: 30)
                .background(Theme.iconBg, in: RoundedRectangle(cornerRadius: 8))
            Text(title).font(.body)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(Theme.accent)
                .accessibilityLabel(title)
        }
        .frame(height: 52)
    }

    private var intervalCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自动更新间隔")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 16))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 30, height: 30)
                        .background(Theme.iconBg, in: RoundedRectangle(cornerRadius: 8))
                    Text("更新间隔").font(.body)
                    Spacer()
                    TextField("60", text: $secondsText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                        .onChange(of: secondsText) { v in
                            if let n = Int(v) { interval = min(3600, max(15, n)) }
                        }
                    Text("秒").font(.subheadline).foregroundStyle(Theme.textSecondary)
                }

                HStack(spacing: 8) {
                    ForEach(presets, id: \.self) { p in
                        Button {
                            interval = p
                            secondsText = String(p)
                        } label: {
                            Text("\(p)s")
                                .font(.footnote.weight(.medium))
                                    .foregroundStyle(interval == p ? Theme.textOnAccent : Theme.textSecondary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 36)
                                .background(interval == p ? Theme.accent : Theme.iconBg,
                                            in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .strokeBorder(Theme.cardStroke, lineWidth: 0.5))

            Text("有效范围 15 ~ 3600 秒。列表可见时按需懒触发，不在后台轮询；若同时开启「在线状态检测」，两者将共享底层探测结果。")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
        }
    }
}
