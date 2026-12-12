import SwiftUI

/// 对应 iPlayer 的 PXCoverSettingsView + PXThumbnailEngine：
/// 封面的自动抓取、来源优先级、清理与重新抓取，都集中在这里。
struct CoverSettingsView: View {
    @EnvironmentObject var store: StreamStore
    @Environment(\.dismiss) private var dismiss

    @AppStorage("coverAutoCapture") private var autoCapture: Bool = true
    @AppStorage("coverCaptureDelay") private var captureDelay: Int = 3
    @AppStorage("coverSourceMode") private var sourceMode: Int = 0   // 0 自动 1 仅本地 2 仅网络
    @AppStorage("coverQuality") private var quality: Int = 82

    @State private var toast: String?
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            List {
                Section("自动抓取") {
                    Toggle("播放时自动抓封面", isOn: $autoCapture)
                        .tint(Theme.accent)
                    Picker("抓取时机", selection: $captureDelay) {
                        Text("1 秒后").tag(1)
                        Text("3 秒后").tag(3)
                        Text("5 秒后").tag(5)
                        Text("10 秒后").tag(10)
                    }
                    Picker("封面来源", selection: $sourceMode) {
                        Text("自动（本地优先）").tag(0)
                        Text("只用本地抓取").tag(1)
                        Text("只用链接自带封面").tag(2)
                    }
                    Picker("压缩质量", selection: $quality) {
                        Text("高（约 300KB）").tag(92)
                        Text("中（约 150KB）").tag(82)
                        Text("小（约 80KB）").tag(62)
                    }
                }

                Section("管理") {
                    Button("清除全部封面") { confirmClear = true }
                        .foregroundStyle(.red)
                    Button("重新抓取所有封面") {
                        recaptureAll()
                    }
                }

                Section("说明") {
                    Text("封面来自真实播放画面。直播流在播放稳定后抓取一张，存到本地，列表直接读本地文件，不再依赖第三方缩略器。")
                        .font(.footnote)
                }
            }
            .navigationTitle("封面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("清除全部封面？", isPresented: $confirmClear) {
                Button("清除", role: .destructive) { clearAll() }
                Button("取消", role: .cancel) {}
            }
            .overlay(alignment: .bottom) {
                if let t = toast {
                    Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .liquidCapsule()
                        .padding(.bottom, 30)
                }
            }
        }
    }

    // MARK: 操作

    private func clearAll() {
        for it in store.items {
            CoverStore.remove(for: it.url)
        }
        store.coverTick += 1
        toast = "已清除全部封面"
        flashToast()
    }

    private func recaptureAll() {
        // 没有正在播放的流时，只能把已有封面清掉，等下次播放重新抓
        for it in store.items {
            CoverStore.remove(for: it.url)
        }
        store.coverTick += 1
        toast = "已重置，下次播放会重新抓取"
        flashToast()
    }

    private func flashToast() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if toast != nil { toast = nil }
        }
    }
}
