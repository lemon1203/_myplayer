import SwiftUI

/// 个性化（照 iPlayer 截图：外观三选一 + 主题色 19 个 + 自定义颜色）
struct AppearanceSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tm = ThemeManager.shared

    @State private var customColor: Color = Color(hex: 0xFF4D6A)
    @State private var showPicker = false

    /// 19 个主题色：色值从 iPlayer 设置页截图逐点采样得到
    private let palette: [String] = [
        "DB576A", "C63360", "D2483D", "E25D32", "EC9134",
        "F4B63F", "F6D957", "C1C950", "5B9E51", "55BDA6",
        "4DA9BE", "4498E0", "4086DE", "3B48A6", "812CA3",
        "9E4DB6", "D04DF3", "757575"
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    appearanceCard
                    paletteCard
                }
                .padding(.horizontal, Theme.hPad)
                .padding(.top, 6)
                .padding(.bottom, 40)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("个性化")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "chevron.backward") }
                }
            }
            .onAppear {
                if let c = UInt32(tm.accentHex, radix: 16) { customColor = Color(hex: c) }
            }
        }
    }

    // MARK: 外观

    private var appearanceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("外观").font(.footnote.weight(.semibold)).foregroundStyle(Theme.textSecondary)

            VStack(spacing: 0) {
                option("浅色", value: "light")
                RowDivider()
                option("深色", value: "dark")
                RowDivider()
                option("系统", value: "system")
            }
            .padding(.horizontal, 14)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .strokeBorder(Theme.cardStroke, lineWidth: 0.5))
        }
    }

    private func option(_ title: String, value: String) -> some View {
        Button {
            tm.appearance = value
        } label: {
            HStack {
                Text(title).font(.body).foregroundStyle(Theme.textPrimary)
                Spacer()
                if tm.appearance == value {
                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                }
            }
            .frame(height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 主题色

    private var paletteCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("主题色").font(.footnote.weight(.semibold)).foregroundStyle(Theme.textSecondary)

            VStack(alignment: .leading, spacing: 14) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 18), count: 5),
                          spacing: 18) {
                    ForEach(palette, id: \.self) { hex in
                        swatch(hex)
                    }
                }

                RowDivider()

                Button {
                    showPicker = true
                } label: {
                    HStack {
                        Text("自定义颜色").font(.body).foregroundStyle(Theme.textPrimary)
                        Spacer()
                        // 彩色环，对应原版的色轮图标
                        ZStack {
                            Circle().strokeBorder(
                                AngularGradient(colors: [.purple, .blue, .green, .yellow, .orange, .red, .purple],
                                                center: .center),
                                lineWidth: 3)
                            Circle().strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
                        }
                        .frame(width: 26, height: 26)
                    }
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $showPicker) {
                    ColorPickerSheet(color: $customColor)
                        .onChange(of: customColor) { c in
                            tm.accentHex = c.hexString
                        }
                }
            }
            .padding(14)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .strokeBorder(Theme.cardStroke, lineWidth: 0.5))
        }
    }

    private func swatch(_ hex: String) -> some View {
        let selected = tm.accentHex.uppercased() == hex.uppercased()
        return Button {
            tm.accentHex = hex
        } label: {
            ZStack {
                Circle().fill(Color(hex: UInt32(hex, radix: 16) ?? 0xFFFFFF))
                    .frame(width: 44, height: 44)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

extension Color {
    /// 转 RRGGBB（不含 #）
    var hexString: String {
        let ui = UIColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "%02X%02X%02X",
                      Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }
}

/// 自定义颜色选择：系统内联色盘（可直接拖动）+ 当前色预览 + 十六进制
struct ColorPickerSheet: View {
    @Binding var color: Color
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                // 当前颜色预览
                RoundedRectangle(cornerRadius: 16)
                    .fill(color)
                    .frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.white.opacity(0.15), lineWidth: 1))

                // 内联色盘：直接拖动选色
                ColorPicker("选择颜色", selection: $color, supportsOpacity: false)
                    .colorPickerStyle(.inline)

                Text("当前：#" + color.hexString)
                    .font(.footnote.monospaced())
                    .foregroundStyle(Theme.textSecondary)

                Spacer()
            }
            .padding(20)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("自定义颜色")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
