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

/// 全 App 统一的短提示胶囊：图标 + 文字，反色底，VoiceOver 可读。
struct FeedbackCapsule: View {
    let text: String
    var tone: FeedbackTone?

    @ObservedObject private var tm = ThemeManager.shared

    private var resolvedTone: FeedbackTone { tone ?? FeedbackTone(text) }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: resolvedTone.symbol)
                .font(.system(size: Theme.iconTiny,
                              weight: .semibold,
                              relativeTo: .footnote))
            Text(text)
                .font(.footnote.weight(.medium))
        }
        .foregroundStyle(Theme.inverseText)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .inverseCapsule()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(resolvedTone.label)
        .accessibilityValue(text)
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
                            ProgressView().tint(Theme.inverseText)
                        }
                        Text(text).font(.footnote).foregroundStyle(Theme.inverseText)
                    }
                    .padding(.horizontal, 22).padding(.vertical, 16)
                    .background(Theme.inverseSurface,
                                in: RoundedRectangle(cornerRadius: Theme.cardRadius))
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

/// 系统通知（对应 PXNotificationDaemon）。
/// 只在需要时请求权限；被拒绝时静默跳过，不影响功能。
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
