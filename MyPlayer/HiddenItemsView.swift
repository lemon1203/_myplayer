import SwiftUI

/// 隐藏项独立页面：只通过 ⋯ →「查看隐藏项」进入。
/// 主页永远不显示隐藏项，也不提示存在隐藏项（隐藏的目的就是不被看见）。
struct HiddenItemsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = StreamStore.shared
    @State private var pendingDelete: StreamItem?
    @State private var confirmDelete = false

    private var hidden: [StreamItem] {
        store.items.filter { $0.isHidden }.sorted { $0.addedAt > $1.addedAt }
    }

    var body: some View {
        NavigationStack {
            Group {
                if hidden.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 40, weight: .ultraLight))
                            .foregroundStyle(Theme.textTertiary)
                        Text("没有隐藏项")
                            .font(.subheadline)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(hidden) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.displayName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Theme.textPrimary)
                                Text(item.url)
                                    .font(.caption2)
                                    .foregroundStyle(Theme.textTertiary)
                                    .lineLimit(1)
                            }
                            .listRowBackground(Color.clear)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    pendingDelete = item
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        confirmDelete = true
                                    }
                                } label: { Label("删除", systemImage: "trash") }

                                Button {
                                    unhide(item)
                                } label: { Label("取消隐藏", systemImage: "eye") }
                                    .tint(Theme.accent)
                            }
                            .contextMenu {
                                Button {
                                    unhide(item)
                                } label: { Label("取消隐藏", systemImage: "eye") }

                                Button(role: .destructive) {
                                    pendingDelete = item
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        confirmDelete = true
                                    }
                                } label: { Label("删除", systemImage: "trash") }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.bg)
            .navigationTitle("隐藏项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(Theme.accent)
                }
            }
            .alert("删除链接", isPresented: $confirmDelete) {
                Button("取消", role: .cancel) { pendingDelete = nil }
                Button("删除", role: .destructive) {
                    if let it = pendingDelete {
                        CoverStore.remove(for: it.url)
                        store.remove(it)
                    }
                    pendingDelete = nil
                }
            } message: {
                Text("确认要删除该地址吗？\n录像和截图会保留，可在媒体库里查看。")
            }
        }
    }

    private func unhide(_ item: StreamItem) {
        var v = item
        v.isHidden = false
        store.update(v)
    }
}
