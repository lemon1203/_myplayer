import SwiftUI
import UserNotifications
import UIKit

/// 接管屏幕旋转方向。
/// 自动旋转与手动全屏解耦：
///   - autoRotate 开：跟随设备（.allButUpsideDown）
///   - autoRotate 关：锁定在 manualOrientation（由手动全屏按钮设置），默认竖屏
/// 这样即使关了自动旋转，手动点全屏按钮仍能强制横屏。
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var allowRotation = true
    /// 手动全屏按钮设定的方向；关闭自动旋转时锁定到它
    static var manualOrientation: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.allowRotation ? .allButUpsideDown : AppDelegate.manualOrientation
    }
}

@main
struct MyPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = StreamStore.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 首次启动时把「读取剪贴板」置为关闭（UserDefaults 里没有值时）
        if UserDefaults.standard.object(forKey: "readClipboard") == nil {
            UserDefaults.standard.set(false, forKey: "readClipboard")
        }
        // 把设置里的开关同步给 AppDelegate
        AppDelegate.allowRotation = UserDefaults.standard.object(forKey: "autoRotate") == nil
            ? true
            : UserDefaults.standard.bool(forKey: "autoRotate")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .onOpenURL { url in
                    handleIncoming(url)
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        // 每次回到前台，按设置决定是否看剪贴板
                        AppDelegate.allowRotation = UserDefaults.standard.bool(forKey: "autoRotate")
                        ThemeManager.shared.refreshSystemScheme()
                        checkClipboardIfAllowed()
                    }
                }
        }
    }

    // MARK: - URL Scheme 导入

    private func handleIncoming(_ url: URL) {
        // 诊断：记录跳转原始 URL + 解析出的元数据，确认多彩 payload 里有没有房间名/主播名
        AppLog.shared.log("收到跳转 URL：\(url.absoluteString.prefix(200))")
        do {
            let items = try URLImport.parse(url)
            for it in items {
                AppLog.shared.log("解析条目：roomName=\(it.roomName ?? "nil") anchorName=\(it.anchorName ?? "nil") roomId=\(it.roomId ?? "nil") url=\(it.url.prefix(60))")
            }
            guard !items.isEmpty else { return }
            let r = store.addBatch(items)
            UINotificationFeedbackGenerator().notificationOccurred(.success)

            var msg = ""
            if r.added > 0 && r.updated > 0 {
                msg = "新增 \(r.added) 条，更新 \(r.updated) 条"
            } else if r.added > 0 {
                msg = r.added == 1 ? "已添加：\(items.first?.displayName ?? "")" : "已添加 \(r.added) 条"
            } else {
                msg = "已在列表中：\(items.first?.displayName ?? "")"
            }

            // 反馈放在界面里；只有 App 在后台时才发通知
            if UIApplication.shared.applicationState == .active {
                store.importMessage = msg
            } else {
                notify(title: "MyPlayer", body: msg)
            }
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            let guidance = "请复制完整的 iplayer2:// 链接后重试，或用“添加地址”手动录入"
            let message = "导入失败：\(error.localizedDescription)。\(guidance)"
            // 前台也要在界面内看到失败原因和下一步；后台仍发系统通知。
            store.importMessage = message
            if UIApplication.shared.applicationState == .active {
                AppLog.shared.log(message)
            } else {
                notify(title: "导入失败", body: message)
            }
        }
    }

    // MARK: - 剪贴板（默认关闭）

    /// 只有在「读取剪贴板」打开时才碰剪贴板；关着就完全不读，
    /// 连系统那个「允许粘贴」的提示都不会出现。
    private func checkClipboardIfAllowed() {
        guard UserDefaults.standard.bool(forKey: "readClipboard") else { return }

        let pb = UIPasteboard.general
        guard pb.hasStrings, let s = pb.string else { return }

        if s.hasPrefix("iplayer2://") {
            if let u = URL(string: s) {
                handleIncoming(u)
            }
            return
        }
        // 普通流地址：不自动添加，交给界面确认
        guard s.hasPrefix("http://") || s.hasPrefix("https://")
                || s.hasPrefix("rtmp://") || s.hasPrefix("rtsp://") else { return }
        store.pendingURL = s
    }

    // MARK: - 通知

    private func notify(title: String, body: String) {
        // 权限只在真正要发通知时请求，不再在 App init 弹。
        Notifier.requestIfNeeded()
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
