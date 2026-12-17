import SwiftUI
import UserNotifications
import UIKit
import Network

/// 接管屏幕旋转方向。
/// 自动旋转与手动全屏解耦：
///   - autoRotate 开：跟随设备（.allButUpsideDown）
///   - autoRotate 关：锁定在 manualOrientation（由手动全屏按钮设置），默认竖屏
/// 这样即使关了自动旋转，手动点全屏按钮仍能强制横屏。
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var allowRotation = true
    /// 手动全屏按钮设定的方向；关闭自动旋转时锁定到它
    static var manualOrientation: UIInterfaceOrientationMask = .portrait

    /// 首次启动的网络权限预热器：保持引用直到系统权限弹窗完成。
    private var networkPrimerSession: URLSession?
    private var localNetworkPrimer: NWBrowser?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 通知授权改为首次启动就请求；系统已决定过（允许 / 拒绝）时不会再弹。
        Notifier.requestIfNeeded()
        primeNetworkPermissionsIfNeeded()
        return true
    }

    /// iOS 没有「请求联网权限」的公开 API，权限弹窗由首次真实网络活动触发。
    /// 首次启动时做两件无业务副作用的事，让联网权限不再拖到添加第一个链接才出现：
    /// 1) 一次极小的公网 HTTPS 请求 → 触发系统的无线数据 / 蜂窝网络许可；
    /// 2) 一次应用自有 Bonjour 类型的本地网络浏览 → 触发本地网络许可（局域网播放会用到）。
    private func primeNetworkPermissionsIfNeeded() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "launchNetworkPrimerDone") else { return }
        d.set(true, forKey: "launchNetworkPrimerDone")
        startInternetPrimer()
        startLocalNetworkPrimer()
    }

    private func startInternetPrimer() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 15
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: cfg)
        networkPrimerSession = session
        guard let url = URL(string: "https://captive.apple.com/hotspot-detect.html") else {
            session.invalidateAndCancel()
            networkPrimerSession = nil
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 12)
        req.httpMethod = "GET"
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        req.setValue("MyPlayer-Permission-Primer/1.0", forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: req) { [weak self] _, _, _ in
            DispatchQueue.main.async {
                self?.networkPrimerSession?.finishTasksAndInvalidate()
                self?.networkPrimerSession = nil
            }
        }
        task.resume()
    }

    private func startLocalNetworkPrimer() {
        let browser = NWBrowser(for: .bonjour(type: "_myplayer._tcp", domain: nil),
                                using: NWParameters.tcp)
        localNetworkPrimer = browser
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            switch state {
            case .ready:
                // 不立刻 cancel：给系统权限弹窗留足展示时间，之后释放浏览器引用。
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                    browser?.cancel()
                    if self?.localNetworkPrimer === browser {
                        self?.localNetworkPrimer = nil
                    }
                }
            case .failed, .cancelled:
                DispatchQueue.main.async {
                    browser?.cancel()
                    if self?.localNetworkPrimer === browser {
                        self?.localNetworkPrimer = nil
                    }
                }
            default:
                break
            }
        }
        browser.browseResultsChangedHandler = { _, _ in }
        browser.start(queue: .main)
    }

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
    @State private var spikeDestination: SpikeDestination?

    /// 独立 spike 验证页统一入口；同一 view 上只保留一个 fullScreenCover，避免多个 cover 冲突。
    private enum SpikeDestination: Identifiable {
        case ks(KSPlayerSpikeRequest)
        case ffmpeg(FFmpegSpikeRequest)

        var id: UUID {
            switch self {
            case .ks(let req): return req.id
            case .ffmpeg(let req): return req.id
            }
        }
    }

    init() {
        // 首次启动时把「读取剪贴板」置为关闭（UserDefaults 里没有值时）
        if UserDefaults.standard.object(forKey: "readClipboard") == nil {
            UserDefaults.standard.set(false, forKey: "readClipboard")
        }
        // 把设置里的开关同步给 AppDelegate
        syncAutoRotateFromDefaults()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .onOpenURL { url in
                    handleIncoming(url)
                }
                .fullScreenCover(item: $spikeDestination) { dest in
                    switch dest {
                    case .ks(let req):
                        KSPlayerSpikeView(url: req.url)
                    case .ffmpeg(let req):
                        FFmpegSpikeView(url: req.url, useHardwareDecode: req.useHardwareDecode)
                    }
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        // 每次回到前台，按设置决定是否看剪贴板
                        syncAutoRotateFromDefaults()
                        ThemeManager.shared.refreshSystemScheme()
                        checkClipboardIfAllowed()
                    }
                }
        }
    }

    // MARK: - URL Scheme 导入

    private func syncAutoRotateFromDefaults() {
        let d = UserDefaults.standard
        AppDelegate.allowRotation = d.object(forKey: "autoRotate") == nil
            ? true
            : d.bool(forKey: "autoRotate")
    }

    private func handleIncoming(_ url: URL) {
        if let req = FFmpegSpikeRoute.request(from: url) {
            AppLog.shared.log("FFmpeg spike route hit")
            spikeDestination = .ffmpeg(req)
            return
        }
        if let req = KSPlayerSpikeRoute.request(from: url) {
            AppLog.shared.log("KSPlayer spike route hit")
            spikeDestination = .ks(req)
            return
        }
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

            // 多彩跳转可能发生在冷启动 / inactive / 任意 tab / 全屏播放期间：
            // 统一交给根视图的全局 HUD 显示，不再依赖媒体库页的本地 toast 是否在监听。
            store.importMessage = msg
            HUD.shared.show(msg, seconds: 3)
            if UIApplication.shared.applicationState == .background {
                notify(title: "MyPlayer", body: msg)
            }
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            let guidance = "请复制完整的 iplayer2:// 链接后重试，或用“添加地址”手动录入"
            let message = "导入失败：\(error.localizedDescription)。\(guidance)"
            // 前台也要在界面内看到失败原因和下一步；后台仍发系统通知。
            store.importMessage = message
            AppLog.shared.log(message)
            HUD.shared.show(message, seconds: 4)
            if UIApplication.shared.applicationState == .background {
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

        // 同一段剪贴板内容只处理一次：反复回前台不再重复导入或重复提示。
        let d = UserDefaults.standard
        let fingerprint = s.stableHash
        if d.string(forKey: "lastHandledClipboard") == fingerprint { return }
        d.set(fingerprint, forKey: "lastHandledClipboard")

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
