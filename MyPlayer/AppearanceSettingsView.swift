import SwiftUI
import UIKit

/// 个性化（照 iPlayer 截图：外观三选一 + 主题色 18 个 + 自定义颜色）
struct AppearanceSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tm = ThemeManager.shared

    @State private var customColor: Color = Color(hex: 0xFF4D6A)
    @State private var showPicker = false

    @AppStorage("customAccentHex") private var customAccentHex = ""
    @AppStorage("useCustomAccent") private var useCustomAccent = false

    /// 18 个主题色：色值从 iPlayer 设置页截图逐点采样得到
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
            .background(Theme.bgGradient.ignoresSafeArea())
            .navigationTitle("个性化")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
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
            .onAppear {
                if useCustomAccent, !customAccentHex.isEmpty,
                   let c = UInt32(customAccentHex, radix: 16) {
                    customColor = Color(hex: c)
                } else if let c = UInt32(tm.accentHex, radix: 16) {
                    customColor = Color(hex: c)
                }
            }
            .preferredColorScheme(tm.preferredColorScheme)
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
                    Image(systemName: "checkmark").foregroundStyle(Theme.accentAccessible)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(tm.appearance == value ? "已选中" : "未选中")
        .accessibilityAddTraits(tm.appearance == value ? .isSelected : [])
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
                        customSwatch
                    }
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("自定义颜色")
                .accessibilityValue(useCustomAccent ? "已启用" : "未启用")
                .sheet(isPresented: $showPicker) {
                    ColorPickerSheet(color: $customColor, isPresented: $showPicker)
                        .onChange(of: customColor) { c in
                            applyCustomColor(c)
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
        let selected = !useCustomAccent && tm.accentHex.uppercased() == hex.uppercased()
        return Button {
            useCustomAccent = false
            tm.accentHex = hex
        } label: {
            ZStack {
                Circle().fill(Color(hex: UInt32(hex, radix: 16) ?? 0xFFFFFF))
                    .frame(width: 44, height: 44)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: Theme.iconTiny,
                                      weight: .bold,
                                      relativeTo: .caption))
                        .foregroundStyle(Theme.text(onHex: hex))
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("主题色 \(hex)")
        .accessibilityValue(selected ? "已选中" : "未选中")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// 没定义过自定义颜色时显示彩色环；定义后显示最后一次自定义颜色。
    @ViewBuilder
    private var customSwatch: some View {
        if useCustomAccent, !customAccentHex.isEmpty,
           let c = UInt32(customAccentHex, radix: 16) {
            ZStack {
                Circle()
                    .fill(Color(hex: c))
                Circle()
                    .strokeBorder(Theme.overlay(0.18), lineWidth: 1)
            }
            .frame(width: 26, height: 26)
        } else {
            ZStack {
                Circle().strokeBorder(
                    AngularGradient(colors: [.purple, .blue, .green, .yellow, .orange, .red, .purple],
                                    center: .center),
                    lineWidth: 3)
                Circle().strokeBorder(Theme.overlay(0.06), lineWidth: 1)
            }
            .frame(width: 26, height: 26)
        }
        .accessibilityHidden(true)
    }

    private func applyCustomColor(_ c: Color) {
        let hex = c.hexString
        guard !hex.isEmpty else { return }
        customAccentHex = hex
        useCustomAccent = true
        tm.accentHex = hex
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

/// 直接呈现 iOS 系统颜色选择器：网格 / 光谱 / 滑块 / 不透明度。
struct ColorPickerSheet: View {
    @Binding var color: Color
    @Binding var isPresented: Bool

    var body: some View {
        SystemColorPicker(color: $color, isPresented: $isPresented)
            .ignoresSafeArea()
    }
}

struct SystemColorPicker: UIViewControllerRepresentable {
    @Binding var color: Color
    @Binding var isPresented: Bool

    func makeUIViewController(context: Context) -> UIColorPickerViewController {
        let vc = UIColorPickerViewController()
        vc.title = "自定义颜色"
        vc.selectedColor = UIColor(color)
        vc.supportsAlpha = true
        vc.delegate = context.coordinator
        vc.overrideUserInterfaceStyle = ThemeManager.shared.isDark ? .dark : .light

        // UIColorPickerViewController 默认只给右侧吸管，补一个和 iPlayer 一致的左侧关闭按钮。
        let close = UIButton(type: .system)
        let pointSize = UIFontMetrics.default.scaledValue(for: 17)
        let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        close.setImage(UIImage(systemName: "xmark", withConfiguration: config), for: .normal)
        close.tintColor = .label
        close.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.85)
        close.layer.cornerRadius = 22
        close.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        close.accessibilityLabel = "关闭颜色选择器"
        let coordinator = context.coordinator
        close.addAction(UIAction { _ in
            coordinator.dismiss()
        }, for: .touchUpInside)
        vc.navigationItem.leftBarButtonItem = UIBarButtonItem(customView: close)

        return vc
    }

    func updateUIViewController(_ uiViewController: UIColorPickerViewController, context: Context) {
        uiViewController.overrideUserInterfaceStyle = ThemeManager.shared.isDark ? .dark : .light
        let target = UIColor(color)
        if !uiViewController.selectedColor.isEqual(target) {
            uiViewController.selectedColor = target
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(color: $color, isPresented: $isPresented)
    }

    final class Coordinator: NSObject, UIColorPickerViewControllerDelegate {
        @Binding var color: Color
        @Binding var isPresented: Bool

        init(color: Binding<Color>, isPresented: Binding<Bool>) {
            _color = color
            _isPresented = isPresented
        }

        func colorPickerViewControllerDidSelectColor(_ viewController: UIColorPickerViewController) {
            color = Color(uiColor: viewController.selectedColor)
        }

        func colorPickerViewControllerDidFinish(_ viewController: UIColorPickerViewController) {
            isPresented = false
        }

        func dismiss() {
            isPresented = false
        }
    }
}

/// 兼容旧调用：本地预览色块 + 十六进制。
struct LegacyColorPickerSheet: View {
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
                        .strokeBorder(Theme.overlay(0.15), lineWidth: 1))

                // 系统色盘：点色块展开，可拖动选色（默认样式，全平台可用）
                ColorPicker("选择颜色", selection: $color, supportsOpacity: false)

                Text("当前：#" + color.hexString)
                    .font(.footnote.monospaced())
                    .foregroundStyle(Theme.textSecondary)

                Spacer()
            }
            .padding(20)
            .background(Theme.bgGradient.ignoresSafeArea())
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
