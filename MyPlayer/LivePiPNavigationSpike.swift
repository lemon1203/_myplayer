import SwiftUI
import UIKit

/// 纯验证页（测试用，不接正常播放流程）：
/// 验证 SwiftUI NavigationStack 推出 UIKit 控制器后，KSPlayer 式的
/// `popViewController` / `pushViewController` 会不会和 SwiftUI 导航状态打架。
///
/// 用法：点「进入 UIKit 页」，再点两个按钮模拟 PiP 启动退页 / 恢复回页，
/// 观察 SwiftUI 绑定状态与导航栈是否同步、页面是否错乱。
struct LivePiPNavigationSpike: View {
    @State private var detail: SpikeItem?
    @State private var eventLog: [String] = []

    private struct SpikeItem: Identifiable, Hashable {
        let id = UUID()
    }

    private func log(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        eventLog.insert("[\(f.string(from: Date()))] \(text)", at: 0)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("PiP 导航栈兼容性验证").font(.title2.weight(.semibold))
                Text("验证 KSPlayer 式 UIKit pop/push 与 SwiftUI NavigationStack 是否同步。")
                    .font(.footnote).foregroundStyle(.secondary)

                HStack {
                    Text("SwiftUI 绑定状态：")
                    Text(detail == nil ? "nil（无详情页）" : "有值（详情页在栈）")
                        .fontWeight(.semibold)
                        .foregroundStyle(detail == nil ? Color.secondary : Color.green)
                }
                .font(.subheadline)

                Button {
                    log("SwiftUI 点击卡片，置位 detail")
                    detail = SpikeItem()
                } label: {
                    Text("进入 UIKit 详情页").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    guard let nav = SpikeDetailVC.retainedNav else {
                        log("PiP 恢复失败：未保存 navigationController")
                        return
                    }
                    let target = SpikeDetailVC.retainedSelf
                    log("模拟 PiP 恢复：用保留的 nav push 同一个 VC，当前栈深=\(nav.viewControllers.count)")
                    if let target { nav.pushViewController(target, animated: true) }
                } label: {
                    Text("模拟 PiP 恢复（pop 后用保留 nav push）").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    log("SwiftUI 对照：detail 置 nil，看导航栈是否跟着清空")
                    detail = nil
                } label: {
                    Text("SwiftUI 对照：detail 置 nil").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Text("事件日志（最新在上）").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(eventLog.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.primary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 160)
                .padding(8)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            .padding()
            .navigationTitle("PiP 验证")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $detail) { _ in
                SpikeDetailHost(onEvent: { log($0) })
                    .navigationTitle("UIKit 详情")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}

/// UIKit 详情页包装：模拟 KSPlayer 单播控制器由导航栈推出。
private struct SpikeDetailHost: UIViewControllerRepresentable {
    let onEvent: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onEvent: onEvent) }

    final class Coordinator {
        var onEvent: (String) -> Void
        init(onEvent: @escaping (String) -> Void) { self.onEvent = onEvent }
    }

    func makeUIViewController(context: Context) -> SpikeDetailVC {
        let vc = SpikeDetailVC()
        vc.onEvent = { [weak coordinator = context.coordinator] text in
            coordinator?.onEvent(text)
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: SpikeDetailVC, context: Context) {
        context.coordinator.onEvent = onEvent
        uiViewController.onEvent = { [weak coordinator = context.coordinator] text in
            coordinator?.onEvent(text)
        }
    }
}

/// 详情页：两个按钮模拟 KSPlayer PiP 的退页 / 恢复。
private final class SpikeDetailVC: UIViewController {
    var onEvent: ((String) -> Void)?
    /// 模拟 KSPlayer 保存的 originalViewController：恢复时要把同一个实例 push 回去。
    fileprivate static var retainedSelf: SpikeDetailVC?
    /// 模拟 KSPlayer 保存的 navigationController：pop 出栈后仍可用它 push 回来。
    fileprivate static var retainedNav: UINavigationController?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(Theme.bg)
        title = "UIKit 详情"
        SpikeDetailVC.retainedSelf = self
        SpikeDetailVC.retainedNav = navigationController
        onEvent?("UIKit 详情页 viewDidLoad，栈深=\(navigationController?.viewControllers.count ?? -1)")

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
        ])

        let hint = UILabel()
        hint.numberOfLines = 0
        hint.text = "模拟 KSPlayer PiP：\n1) 点“PiP 启动”→ UIKit popViewController 关页\n2) 点日志页的“PiP 恢复”无法直接点，改用下方按钮回到本页后点“模拟恢复”\n\n观察 SwiftUI 绑定状态是否与导航栈同步。"
        hint.font = .systemFont(ofSize: 14)
        hint.textColor = UIColor(Theme.textPrimary)
        stack.addArrangedSubview(hint)

        let popButton = UIButton(type: .system)
        popButton.setTitle("① PiP 启动：popViewController", for: .normal)
        popButton.addTarget(self, action: #selector(simulatePiPStart), for: .touchUpInside)
        stack.addArrangedSubview(popButton)

        let pushButton = UIButton(type: .system)
        pushButton.setTitle("② PiP 恢复：pushViewController(self)", for: .normal)
        pushButton.addTarget(self, action: #selector(simulatePiPRestore), for: .touchUpInside)
        stack.addArrangedSubview(pushButton)

        let badPushButton = UIButton(type: .system)
        badPushButton.setTitle("③ SwiftUI 恢复：detail 置位（对照）", for: .normal)
        badPushButton.addTarget(self, action: #selector(simulateSwiftUIRestore), for: .touchUpInside)
        stack.addArrangedSubview(badPushButton)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onEvent?("UIKit 详情页 viewDidDisappear，栈深=\(navigationController?.viewControllers.count ?? -1)")
    }

    @objc private func simulatePiPStart() {
        onEvent?("模拟 PiP 启动：调用 popViewController")
        navigationController?.popViewController(animated: true)
    }

    @objc private func simulatePiPRestore() {
        // KSPlayer 恢复时页面已 pop 出栈，靠的是预先保留的 navigationController 引用。
        guard let nav = SpikeDetailVC.retainedNav else {
            onEvent?("模拟 PiP 恢复失败：未保存 navigationController")
            return
        }
        let target = SpikeDetailVC.retainedSelf ?? self
        onEvent?("模拟 PiP 恢复：用保留的 nav pushViewController(同一个 self)，栈深=\(nav.viewControllers.count)")
        nav.pushViewController(target, animated: true)
    }

    @objc private func simulateSwiftUIRestore() {
        onEvent?("模拟 SwiftUI 恢复：此处仅提示，实际由上层 binding 控制")
    }
}
