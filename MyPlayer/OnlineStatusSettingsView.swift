import SwiftUI

/// 在线状态检测（照 iPlayer 设置页的第二张截图逐项还原）
struct OnlineStatusSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: StreamStore
    @ObservedObject private var tm = ThemeManager.shared

    @AppStorage("enableOnlineStatusDetection") private var enabled: Bool = true
    @AppStorage("onlineStatusCheckInterval") private var interval: Int = 60
    @AppStorage("onlineStatusBadgeStyle") private var style: Int = 0   // 0 圆点 1 文字胶囊

    @State private var secondsText: String = ""
    @FocusState private var secondsFocused: Bool

    private let presets = [30, 60, 180, 300]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    enableCard
                    intervalCard
                    styleCard
                    legendCard
                }
                .padding(.horizontal, Theme.hPad)
                .padding(.top, 6)
                .padding(.bottom, 40)
            }
            .background(Theme.bgGradient.ignoresSafeArea())
            .navigationTitle("在线状态检测")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: Theme.iconBar,
                                          weight: .medium,
                                          relativeTo: .body))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("关闭")
                }
            }
            .onAppear { secondsText = String(interval) }
            .onChange(of: enabled) { _ in store.restartTimersWithoutImmediateProbe() }
            .onChange(of: interval) { _ in store.restartTimersWithoutImmediateProbe() }
            .preferredColorScheme(tm.preferredColorScheme)
        }
    }

    // MARK: 开关

    private var enableCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                IconTile(symbol: "antenna.radiowaves.left.and.right",
                         tint: Theme.textSecondary,
                         accessibilityText: "在线状态检测图标")
                Text("开启在线状态检测").font(Theme.rowTitle)
                Spacer()
                Toggle("", isOn: $enabled)
                    .labelsHidden()
                    .tint(Theme.accentAccessible)
                    .accessibilityLabel("开启在线状态检测")
            }
            Text("仅对首页网络流媒体（HTTP/HTTPS、RTMP、RTSP 等）执行轻量探测；跳过脚本项、本地文件与声网（artc://）。")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(14)
        .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                    .strokeBorder(Theme.cardStroke, lineWidth: 0.5))
    }

    // MARK: 间隔

    private var intervalCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                IconTile(symbol: "clock.arrow.circlepath",
                         tint: Theme.textSecondary,
                         accessibilityText: "检测间隔图标")
                Text("检测间隔").font(Theme.rowTitle)
                Spacer()
                TextField("60", text: $secondsText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)
                    .focused($secondsFocused)
                    .accessibilityLabel("检测间隔秒数")
                    .accessibilityValue("\(interval)秒")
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
                                .frame(minWidth: 44)
                                .frame(height: 44)
                                .background(interval == p ? Theme.accent : Theme.cardFill,
                                            in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("检测间隔 \(p) 秒")
                        .accessibilityValue(interval == p ? "已选中" : "未选中")
                        .accessibilityAddTraits(interval == p ? .isSelected : [])
                    }
            }

            Text("有效范围 15 ~ 3600 秒。列表可见时按需懒触发，不在后台轮询。")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(14)
        .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                    .strokeBorder(Theme.cardStroke, lineWidth: 0.5))
    }

    // MARK: 样式

    private var styleCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("标记样式").font(.footnote.weight(.semibold)).foregroundStyle(Theme.textSecondary)

            VStack(spacing: 0) {
                styleRow(title: "极简圆点", badge: AnyView(dotBadge),
                         subtitle: "在封面右上角或标题旁仅显示轻量圆点", tag: 0)
                RowDivider()
                styleRow(title: "文字胶囊", badge: AnyView(capsuleBadge),
                         subtitle: "以纯文字语义胶囊展示状态（在线 / 离线 / 检测中）", tag: 1)
            }
            .padding(.horizontal, 14).padding(.vertical, 4)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .strokeBorder(Theme.cardStroke, lineWidth: 0.5))

            Text("多列布局进入多选编辑模式时，右上角自动隐藏状态标记并让位给多选图标；单列布局紧邻房间标题右侧展示。")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
        }
    }

    private func styleRow(title: String, badge: AnyView, subtitle: String, tag: Int) -> some View {
        Button {
            style = tag
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title).font(.body).foregroundStyle(Theme.textPrimary)
                        badge
                    }
                    Text(subtitle).font(.caption2).foregroundStyle(Theme.textTertiary)
                }
                Spacer()
                if style == tag {
                    Image(systemName: "checkmark").foregroundStyle(Theme.accentAccessible)
                }
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(style == tag ? "已选中" : "未选中")
        .accessibilityAddTraits(style == tag ? .isSelected : [])
    }

    private var dotBadge: some View {
        Circle().fill(Theme.live).frame(width: 8, height: 8)
            .accessibilityLabel("极简圆点示例")
    }

    private var capsuleBadge: some View {
        Text("在线")
            .font(.caption2.weight(.medium))
            .foregroundStyle(Theme.liveText)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Theme.live.opacity(0.15), in: Capsule())
            .accessibilityLabel("文字胶囊示例：在线")
    }

    // MARK: 图例

    private var legendCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("状态图例").font(.footnote.weight(.semibold)).foregroundStyle(Theme.textSecondary)

            VStack(spacing: 0) {
                legendRow(state: .online, title: "在线",
                          detail: "流媒体握手或响应正常，可尝试播放")
                RowDivider()
                legendRow(state: .offline, title: "离线",
                          detail: "当前无法连通、超时或源站返回错误状态")
                RowDivider()
                legendRow(state: .checking, title: "检测中",
                          detail: "正在执行轻量探测，完成后自动刷新状态")
                RowDivider()
                legendRow(state: .hidden, title: "隐藏时",
                          detail: "脚本、本地文件、声网（artc://）及录像/截图页不展示标记（不检测）")
            }
            .padding(.horizontal, 14).padding(.vertical, 4)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .strokeBorder(Theme.cardStroke, lineWidth: 0.5))
        }
    }

    private func legendRow(state: OnlineStatusState, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if state == .hidden {
                Text("无标记").font(.caption2).foregroundStyle(Theme.textTertiary).frame(width: 46)
            } else {
                OnlineStatusBadge(state: state, compact: true)
                    .frame(width: 46, alignment: .leading)
                    .padding(.top, 6)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).foregroundStyle(Theme.textPrimary)
                Text(detail).font(.caption2).foregroundStyle(Theme.textTertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
    }
}
