import SwiftUI
import UserNotifications

@main
struct MyPlayerApp: App {
    @StateObject private var store = StreamStore.shared

    init() {
        // 首次启动时把"读取剪贴板"置为关闭（UserDefaults 里没有值时）
        if UserDefaults.standard.object(forKey: "readClipboard") == nil {
            UserDefaults.standard.set(false, forKey: "readClipboard")
        }
        requestNotificationPermission()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .onOpenURL { url in
                    handleIncoming(url)
                }
        }
    }

    // MARK: - URL Scheme 导入

    private func handleIncoming(_ url: URL) {
        do {
            let items = try URLImport.parse(url)
            guard !items.isEmpty else { return }
            let r = store.addBatch(items)
            for it in items { CoverProbe.shared.enqueue(it.url) }
            UINotificationFeedbackGenerator().notificationOccurred(.success)

            var msg = ""
            if r.added > 0 && r.updated > 0 {
                msg = "新增 \(r.added) 条，更新 \(r.updated) 条"
            } else if r.added > 0 {
                msg = r.added == 1 ? "已添加：\(items.first?.displayName ?? "")" : "已添加 \(r.added) 条"
            } else {
                msg = "已在列表中：\(items.first?.displayName ?? "")"
            }

            // HIG：反馈放在界面里。前台走 toast，只有 app 在后台时才发通知。
            if UIApplication.shared.applicationState == .active {
                store.importMessage = msg
            } else {
                notify(title: "MyPlayer", body: msg)
            }
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            notify(title: "导入失败", body: error.localizedDescription)
        }
    }

    // MARK: - 通知

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(title: String, body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString,
                                        content: c,
                                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.6,
                                                                                   repeats: false))
        UNUserNotificationCenter.current().add(req)
    }
}
