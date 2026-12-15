import SwiftUI
import UserNotifications
import UIKit

/// 轻量操作反馈的语义分级。
/// HIG Feedback：反馈强度要匹配信息重要性；成功用短提示，失败要有明确图标和文字。
enum FeedbackTone {
    case success
    case failure
    case progress
    case control
    case info

    init(_ text: String) {
        if text.contains("失败") || text.contains("不支持") || text.contains("未导出")
            || text.contains("暂时连不上") || text.contains("错误") {
            self = .failure
        } else if text.contains("正在") || text.contains("请求") {
            self = .progress
        } else if text.contains("开始") || text.contains("结束")
            || text.contains("锁定") || text.contains("解锁") || text.contains("启用") {
            self = .control
        } else if text.contains("已") || text.contains("完成") || text.contains("成功") {
            self = .success
        } else {
            self = .info
        }
    }

    var symbol: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .failure: return "exclamationmark.triangle.fill"
        case .progress: return "arrow.triangle.2.circlepath"
        case .control: return "lock.fill"
        case .info: return "info.circle.fill"
        }
    }

    var label: String {
        switch self {
        case .success: return "操作成功"
        case .failure: return "操作失败"
        case .progress: return "正在进行"
        case .control: return "控制状态"
        case .info: return "提示"
        }
    }
}

/// 短提示胶囊的场景：普通页面跟随原生自适应玻璃；媒体叠层固定深色媒体 chrome。
enum FeedbackSurface {
    case adaptive
    case media
}

/// 全 App 统一的短提示胶囊：图标 + 文字，VoiceOver 可读。
/// 普通页面用原生自适应玻璃（浅色乳白深字 / 深色烟灰白字）；
/// 播放器、矩阵、回放等覆盖视频的提示显式传 `.media`，固定深色烟灰玻璃 + 白字白图标。
struct FeedbackCapsule: View {
    let text: String
    var tone: FeedbackTone?
    var surface: FeedbackSurface = .adaptive

    @ObservedObject private var tm = ThemeManager.shared

    private var resolvedTone: FeedbackTone { tone ?? FeedbackTone(text) }

    private var capsuleContent: some View {
        HStack(spacing: 8) {
            Image(systemName: resolvedTone.symbol)
                .font(.footnote.weight(.semibold))
            Text(text)
                .font(.footnote.weight(.medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(resolvedTone.label)
        .accessibilityValue(text)
    }

    var body: some View {
        Group {
            if surface == .media {
                capsuleContent
                    .foregroundStyle(Theme.playerChromeForeground)
                    .playerChromeCapsule()
            } else {
                capsuleContent
                    .foregroundStyle(Theme.textPrimary)
                    .liquidCapsule()
            }
        }
        .preferredColorScheme(tm.preferredColorScheme)
    }
}

/// 全局 HUD：加载态、进度、toast。
/// 对应 iPlayer 的 PXHUDManager / PXHUD（_isLoading / _isShowingProgress /
/// _loadingMessage / _progressValue / _toastData）。
@MainActor
final class HUD: ObservableObject {
    static let shared = HUD()

    @Published var loading: String?
    @Published var progress: Double?
    @Published var toast: String?

    private var toastToken = 0

    func showLoading(_ text: String) {
        loading = text
        progress = nil
    }

    func showProgress(_ text: String, value: Double) {
        loading = text
        progress = min(1, max(0, value))
    }

    func hideLoading() {
        loading = nil
        progress = nil
    }

    func show(_ text: String, seconds: Double = 1.8) {
        toast = text
        toastToken += 1
        let token = toastToken
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self = self, self.toastToken == token else { return }
            self.toast = nil
        }
    }
}

/// 全局 HUD 覆盖层
struct HUDOverlay: ViewModifier {
    @ObservedObject private var hud = HUD.shared
    @ObservedObject private var tm = ThemeManager.shared

    func body(content: Content) -> some View {
        content.overlay {
            ZStack {
                if let text = hud.loading {
                    VStack(spacing: 10) {
                        if let p = hud.progress {
                            ProgressView(value: p).progressViewStyle(.linear).frame(width: 160)
                        } else {
                            ProgressView().tint(Theme.accentAccessible)
                        }
                        Text(text).font(.footnote).foregroundStyle(Theme.textPrimary)
                    }
                    .padding(.horizontal, 22).padding(.vertical, 16)
                    // 全局 HUD 只覆盖普通主页面：使用与 toast 一致的原生自适应玻璃。
                    .liquidRoundedRect(Theme.cardRadius)
                }

                if let t = hud.toast {
                    VStack {
                        Spacer()
                        FeedbackCapsule(text: t)
                            .padding(.bottom, 100)
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.18), value: hud.toast)
            .animation(.easeInOut(duration: 0.18), value: hud.loading)
            .preferredColorScheme(tm.preferredColorScheme)
        }
    }
}

extension View {
    func globalHUD() -> some View { modifier(HUDOverlay()) }
}

/// 普通页面本地 toast + 删除撤销的事务控制器。
///
/// 同一 4 秒窗口里的多笔删除都保留各自事务；较新的提示会替换显示，
/// 但点“撤销”会撤销当前仍有效的全部删除事务，避免旧事务没有撤销入口却继续落盘。
@MainActor
final class UndoToastController: ObservableObject {
    @Published private(set) var text: String?
    @Published private(set) var canUndo = false

    private struct Transaction {
        let work: DispatchWorkItem
        let undo: () -> Void
    }

    private var transactions: [Int: Transaction] = [:]
    private var currentToken: Int?
    private var nextToken = 0

    func show(_ message: String, undo: (() -> Void)? = nil,
              seconds: Double? = nil) {
        let token = nextToken
        nextToken &+= 1
        currentToken = token
        text = message
        canUndo = undo != nil

        let delay = seconds ?? (undo == nil ? 1.6 : 4.0)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.transactions.removeValue(forKey: token)
            if self.currentToken == token {
                self.currentToken = nil
                self.text = nil
                self.canUndo = false
            }
        }
        if let undo {
            transactions[token] = Transaction(work: work, undo: undo)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func performUndo() {
        let pending = transactions
        transactions.removeAll()
        for item in pending.values {
            item.work.cancel()
            item.undo()
        }
        currentToken = nil
        text = nil
        canUndo = false
    }

    func clear() {
        for item in transactions.values { item.work.cancel() }
        transactions.removeAll()
        currentToken = nil
        text = nil
        canUndo = false
    }
}

/// 系统通知（对应 PXNotificationDaemon）。
/// 首次启动由 AppDelegate 请求一次授权（系统只在 .notDetermined 时弹窗）；
/// 被拒绝时静默跳过，不影响功能，后续真正发通知前仍会兜底调用。
enum Notifier {
    private static var asked = false

    static func requestIfNeeded() {
        guard !asked else { return }
        asked = true
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString,
                                        content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}
