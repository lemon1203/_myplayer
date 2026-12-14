import SwiftUI
import UserNotifications
import UIKit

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
                        Text(t)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Theme.inverseText)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .inverseCapsule()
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
