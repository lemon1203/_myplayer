import SwiftUI

/// 存储空间（照 iPlayer 截图：已用空间 + 五段色条 + 占用明细 + 清理缓存）
struct StorageView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tm = ThemeManager.shared
    @ObservedObject private var captures = CaptureStore.shared

    @State private var appBytes: Int64 = 0
    @State private var dataBytes: Int64 = 0
    @State private var cacheBytes: Int64 = 0
    @State private var toast: String?

    private var recordBytes: Int64 { captures.totalSize(.records) }
    private var shotBytes: Int64 { captures.totalSize(.shots) }
    private var total: Int64 { appBytes + dataBytes + recordBytes + shotBytes + cacheBytes }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    totalCard
                    detailCard
                    clearCard
                }
                .padding(.horizontal, Theme.hPad)
                .padding(.top, 6)
                .padding(.bottom, 40)
            }
            .background(Theme.bgGradient.ignoresSafeArea())
            .navigationTitle("存储空间")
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
            .overlay(alignment: .bottom) {
                if let t = toast {
                    Text(t).font(.footnote.weight(.medium)).foregroundStyle(Theme.inverseText)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .inverseCapsule()
                        .padding(.bottom, 40)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .task { measure() }
            .preferredColorScheme(tm.preferredColorScheme)
        }
    }

    // MARK: 总量与色条

    private var totalCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("已用空间").font(.body).foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(sizeText(total)).font(.title3.weight(.semibold)).monospacedDigit()
            }

            GeometryReader { geo in
                let w = geo.size.width
                HStack(spacing: 2) {
                    segment(Self.C.appColor, appBytes, w)
                    segment(Self.C.dataColor, dataBytes, w)
                    segment(Self.C.recordColor, recordBytes, w)
                    segment(Self.C.shotColor, shotBytes, w)
                    segment(Self.C.cacheColor, cacheBytes, w)
                }
                .frame(height: 12)
                .clipShape(Capsule())
            }
            .frame(height: 12)

            HStack(spacing: 14) {
                legend(Self.C.appColor, "应用")
                legend(Self.C.dataColor, "数据")
                legend(Self.C.recordColor, "录像")
                legend(Self.C.shotColor, "截图")
                legend(Self.C.cacheColor, "缓存")
            }
        }
        .padding(16)
        .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                    .strokeBorder(Theme.cardStroke, lineWidth: 0.5))
    }

    private func segment(_ color: Color, _ bytes: Int64, _ width: CGFloat) -> some View {
        let fraction = total > 0 ? CGFloat(bytes) / CGFloat(total) : 0
        return Rectangle().fill(color)
            .frame(width: max(bytes > 0 ? 3 : 0, width * fraction))
    }

    private func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(Theme.accessibleIcon(color)).frame(width: 6, height: 6)
            Text(text).font(.caption2).foregroundStyle(Theme.textTertiary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("存储占用：\(text)")
    }

    // MARK: 明细

    private var detailCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("占用明细").font(.footnote.weight(.semibold)).foregroundStyle(Theme.textSecondary)

            VStack(spacing: 0) {
                detailRow(Self.C.appColor, "square.3.layers.3d.top.filled", "应用", appBytes)
                RowDivider()
                detailRow(Self.C.dataColor, "cylinder.split.1x2.fill", "数据", dataBytes)
                RowDivider()
                detailRow(Self.C.recordColor, "video.fill", "录像", recordBytes)
                RowDivider()
                detailRow(Self.C.shotColor, "photo.fill", "截图", shotBytes)
                RowDivider()
                detailRow(Self.C.cacheColor, "archivebox.fill", "缓存", cacheBytes)
            }
            .padding(.horizontal, 14)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                        .strokeBorder(Theme.cardStroke, lineWidth: 0.5))
        }
    }

    private func detailRow(_ color: Color, _ icon: String, _ title: String, _ bytes: Int64) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: Theme.iconInline,
                              weight: .regular,
                              relativeTo: .footnote))
                .foregroundStyle(Theme.accessibleIcon(color))
                .frame(width: Theme.iconSize, height: Theme.iconSize)
                .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
            Text(title).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
            Spacer()
            Text(sizeText(bytes)).font(.subheadline).monospacedDigit()
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(height: 52)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(sizeText(bytes))
    }

    // MARK: 清理缓存

    private var clearCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                clearCache()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "trash.fill")
                        .font(.system(size: Theme.iconInline,
                                      weight: .medium,
                                      relativeTo: .footnote))
                        .foregroundStyle(Theme.accessibleIcon(Color(hex: 0xFF6B6B)))
                        .frame(width: Theme.iconSize, height: Theme.iconSize)
                        .background(Color(hex: 0xFF6B6B).opacity(0.16),
                                    in: RoundedRectangle(cornerRadius: 8))
                    Text("清理缓存").font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Text(sizeText(cacheBytes)).font(.subheadline).monospacedDigit()
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(.horizontal, 14)
                .frame(height: 56)
                .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
                .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius)
                            .strokeBorder(Theme.cardStroke, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清理缓存")
            .accessibilityValue(sizeText(cacheBytes))
            .accessibilityHint("释放缩略图、网络、日志及临时缓存数据")

            Text("清理缓存仅释放缩略图、网络、日志及临时缓存数据，不会删除任何录像和截图文件。")
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
        }
    }

    // MARK: 计算

    private func measure() {
        captures.reload()
        appBytes = Self.directorySize(Bundle.main.bundleURL)
        dataBytes = Self.dataSize()
        cacheBytes = Self.cacheSize()
    }

    private func clearCache() {
        // 缓存 = 封面 + 日志 + 临时目录；录像与截图不动
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: CoverStore.coversDir,
                                              includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: f)
        }
        let tmp = fm.temporaryDirectory
        for f in (try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: f)
        }
        AppLog.shared.clear()
        measure()
        toast = "缓存已清理"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { toast = nil }
    }

    private func sizeText(_ b: Int64) -> String {
        if b >= 1024 * 1024 * 1024 { return String(format: "%.1f GB", Double(b) / 1073741824) }
        if b >= 1024 * 1024 { return String(format: "%.1f MB", Double(b) / 1048576) }
        if b >= 1024 { return String(format: "%.0f KB", Double(b) / 1024) }
        return "\(b) B"
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        if let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in en {
                total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total
    }

    private static func dataSize() -> Int64 {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var total: Int64 = 0
        for name in ["streams.json", "messages.json"] {
            let u = docs.appendingPathComponent(name)
            total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    private static func cacheSize() -> Int64 {
        directorySize(CoverStore.coversDir) + directorySize(FileManager.default.temporaryDirectory)
    }

    enum C {
        static let appColor = Color(hex: 0xBF5AF2)
        static let dataColor = Color(hex: 0x5E5CE6)
        static let recordColor = Color(hex: 0x3B9DFF)
        static let shotColor = Color(hex: 0x32D0C6)
        static let cacheColor = Color(hex: 0xF5A623)
    }
}
