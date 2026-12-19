import Foundation
import UIKit
import UniformTypeIdentifiers

/// 独立的 JSON 文档导入器：直接使用 UIKit 文档选择器，不与媒体文件的 SwiftUI fileImporter 共用呈现状态。
final class JSONDocumentImportCoordinator: NSObject, UIDocumentPickerDelegate {
    static let shared = JSONDocumentImportCoordinator()

    private var isPresenting = false

    private override init() {
        super.init()
    }

    func present(from presenter: UIViewController) {
        guard !isPresenting else { return }
        isPresenting = true
        // asCopy=true：由系统把选中的文档复制到应用可读位置，不依赖原文件持续授权；仍兼容安全作用域读取。
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.json], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = true
        AppLog.shared.log("JSON导入：打开系统文件选择器")
        presenter.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        isPresenting = false
        AppLog.shared.log("JSON导入：系统选择器回调，文件数=\(urls.count)")
        guard !urls.isEmpty else {
            showFailure("没有选择文件")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var decodedItems: [StreamItem] = []
            var failures: [String] = []
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let name = url.lastPathComponent
                do {
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    let items = try StreamJSON.decode(data)
                    AppLog.shared.log("JSON导入：\(name) 读取 \(data.count) 字节，解码 \(items.count) 条，securityScoped=\(scoped)")
                    if items.isEmpty {
                        failures.append("\(name)：文件里没有地址")
                    } else {
                        decodedItems.append(contentsOf: items)
                    }
                } catch {
                    let detail = error.localizedDescription
                    failures.append("\(name)：\(detail)")
                    AppLog.shared.log("JSON导入失败：\(name) \(detail)")
                }
            }
            DispatchQueue.main.async {
                self?.finish(items: decodedItems, failures: failures)
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        isPresenting = false
        AppLog.shared.log("JSON导入：用户取消文件选择")
    }

    private func finish(items: [StreamItem], failures: [String]) {
        guard !items.isEmpty else {
            showFailure(failures.first ?? "文件里没有地址")
            return
        }
        let result = StreamStore.shared.addBatch(items)
        var message: String
        if result.added > 0 && result.updated > 0 {
            message = "新增 \(result.added) 条，更新 \(result.updated) 条"
        } else if result.added > 0 {
            message = "已导入 \(result.added) 条"
        } else {
            message = "已更新 \(result.updated) 条"
        }
        if !failures.isEmpty {
            message += "；另有 \(failures.count) 个文件失败"
        }
        StreamStore.shared.importMessage = message
        AppLog.shared.log("JSON导入完成：新增 \(result.added) 条，更新 \(result.updated) 条，失败文件 \(failures.count) 个")
        HUD.shared.show(message, seconds: failures.isEmpty ? 3 : 4)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func showFailure(_ detail: String) {
        let message = "JSON 导入失败：\(detail)"
        StreamStore.shared.importMessage = message
        AppLog.shared.log(message)
        HUD.shared.show(message, seconds: 4)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}
