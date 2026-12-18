import UIKit

/// 纯 UIKit 直播页的播放列表：系统 sheet + UITableView。
/// 数据仍来自 StreamStore.visibleItems；选中后由直播页统一处理录制中确认与切源。
final class LivePlaylistPickerController: UIViewController, UITableViewDataSource, UITableViewDelegate, UIAdaptivePresentationControllerDelegate {
    private let items: [StreamItem]
    private let currentID: UUID
    private let onFinished: (StreamItem?) -> Void
    private let tableView = UITableView(frame: .zero, style: .plain)
    private var finished = false

    init(items: [StreamItem], currentID: UUID, onFinished: @escaping (StreamItem?) -> Void) {
        self.items = items
        self.currentID = currentID
        self.onFinished = onFinished
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = UIColor(white: 0.09, alpha: 1)
        title = "播放列表"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "关闭", style: .done, target: self, action: #selector(closeTapped))

        tableView.frame = view.bounds
        tableView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.rowHeight = 64
        tableView.dataSource = self
        tableView.delegate = self
        view.addSubview(tableView)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 呈现完成后 presentationController 一定存在；确保下拉关闭也会通知直播页恢复自动隐藏计时。
        presentationController?.delegate = self
    }

    @objc private func closeTapped() {
        finish(nil)
    }

    private func finish(_ item: StreamItem?) {
        guard !finished else { return }
        finished = true
        let callback = onFinished
        dismiss(animated: true) {
            callback(item)
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard !finished else { return }
        finished = true
        onFinished(nil)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        items.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let reuse = "LivePlaylistCell"
        let cell = tableView.dequeueReusableCell(withIdentifier: reuse) ?? UITableViewCell(style: .subtitle, reuseIdentifier: reuse)
        let item = items[indexPath.row]
        cell.backgroundColor = UIColor(white: 0.14, alpha: 1)
        cell.textLabel?.text = item.displayName
        cell.textLabel?.textColor = .white
        cell.textLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        cell.textLabel?.lineBreakMode = .byTruncatingTail
        cell.detailTextLabel?.text = item.platform?.isEmpty == false ? item.platform : item.cardTopLine
        cell.detailTextLabel?.textColor = UIColor.white.withAlphaComponent(0.65)
        cell.detailTextLabel?.font = .systemFont(ofSize: 12)
        cell.detailTextLabel?.lineBreakMode = .byTruncatingTail
        cell.accessoryType = item.id == currentID ? .checkmark : .none
        cell.tintColor = UIColor(red: 0.25, green: 0.88, blue: 0.58, alpha: 1)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        finish(items[indexPath.row])
    }
}
