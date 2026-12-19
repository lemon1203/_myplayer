import Foundation
import LocalAuthentication
import SwiftUI
import UIKit

/// 普通列表与隐藏列表的数据范围；所有播放列表/矩阵/媒体库/录制截图共用。
enum LibraryScope: Hashable {
    case normal
    case hidden

    func includes(isHidden: Bool) -> Bool {
        self == .hidden ? isHidden : !isHidden
    }
}

/// 一次系统验证覆盖本次前台会话里的所有隐藏范围；App 非活跃或用户主动退出即上锁。
final class PrivacyAccessController: ObservableObject {
    static let shared = PrivacyAccessController()

    @Published private(set) var isUnlocked = false
    @Published private(set) var isAuthenticating = false
    private var observers: [NSObjectProtocol] = []
    private var coverWindow: UIWindow?

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isUnlocked else { return }
                self.showPrivacyCover()
                self.lock(reason: "App 即将非活跃")
            }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.lock(reason: "App 进入后台") }
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// 面容/触控优先，不可用或失败时由系统的 deviceOwnerAuthentication 提供设备密码回退。
    func requestAccess(reason: String, completion: @escaping (Bool) -> Void) {
        if isUnlocked {
            completion(true)
            return
        }
        guard !isAuthenticating else { return }
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            let message = (policyError as? LAError)?.code == .passcodeNotSet
                ? "请先为设备设置密码，才能保护隐藏内容"
                : "当前设备无法验证身份，请先设置设备密码"
            AppLog.shared.log("隐私验证不可用：\(policyError?.localizedDescription ?? "unknown")")
            Task { @MainActor in HUD.shared.show(message, seconds: 4) }
            completion(false)
            return
        }
        isAuthenticating = true
        AppLog.shared.log("隐私验证开始")
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] success, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isAuthenticating = false
                let appState = UIApplication.shared.applicationState
                // 面容/密码系统界面显示期间 App 可能是 .inactive，仍属于本次前台验证，不能据此丢弃成功结果；
                // 只有已经真正进入 .background 时才拒绝解锁。
                if success, appState != .background {
                    self.isUnlocked = true
                    AppLog.shared.log("隐私验证成功：本次前台会话解锁 appState=\(appState.rawValue)")
                    self.hidePrivacyCover()
                    completion(true)
                } else if success {
                    AppLog.shared.log("隐私验证成功但 App 已在后台，不解锁")
                    self.isUnlocked = false
                    completion(false)
                } else {
                    let code = (error as? LAError)?.code
                    let cancelled = code == .userCancel || code == .appCancel || code == .systemCancel || code == .notInteractive
                    if let error, !cancelled {
                        AppLog.shared.log("隐私验证失败：\(error.localizedDescription)")
                        Task { @MainActor in HUD.shared.show("身份验证未通过", seconds: 3) }
                    } else {
                        AppLog.shared.log("隐私验证取消或未完成")
                    }
                    self.isUnlocked = false
                    completion(false)
                }
            }
        }
    }

    func lock(reason: String) {
        guard isUnlocked else { return }
        isUnlocked = false
        AppLog.shared.log("隐私范围上锁：\(reason)")
    }

    /// 独立高优先级窗口在系统拍切换器快照前遮住整个 App，不受任何模态页面影响。
    private func showPrivacyCover() {
        guard coverWindow == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })
                ?? scenes.first else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 2
        window.backgroundColor = .systemBackground
        window.rootViewController = UIHostingController(rootView: PrivacyCoverView())
        window.isHidden = false
        window.makeKey()
        coverWindow = window
        AppLog.shared.log("隐私遮盖窗口显示")
    }

    private func hidePrivacyCover() {
        guard let cover = coverWindow else { return }
        cover.isHidden = true
        cover.rootViewController = nil
        coverWindow = nil
        cover.windowScene?.windows.first(where: { $0 !== cover && !$0.isHidden })?.makeKey()
        AppLog.shared.log("隐私遮盖窗口收起")
    }
}

private struct PrivacyCoverView: View {
    @StateObject private var privacy = PrivacyAccessController.shared

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 38, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("内容已隐藏")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Button {
                    privacy.requestAccess(reason: "验证身份后返回应用") { _ in }
                } label: {
                    Label("解锁", systemImage: "faceid")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 22)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 10)
            }
        }
    }
}
