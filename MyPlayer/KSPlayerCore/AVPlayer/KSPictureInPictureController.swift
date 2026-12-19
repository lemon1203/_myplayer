//
//  KSPictureInPictureController.swift
//  KSPlayer
//
//  Created by kintan on 2023/1/28.
//

import AVKit

@available(tvOS 14.0, *)
public class KSPictureInPictureController: AVPictureInPictureController {
    private static var pipController: KSPictureInPictureController?
    private var originalViewController: UIViewController?
    private var view: KSPlayerLayer?
    private weak var viewController: UIViewController?
    private weak var presentingViewController: UIViewController?
    #if canImport(UIKit)
    private weak var navigationController: UINavigationController?
    #endif
    private var restoreCompletion: ((Bool) -> Void)?
    private var shouldLeavePageWhenPiPStarts = false
    private var didLeavePageForPiP = false
    private var isRestoringUserInterface = false

    var isBusy: Bool {
        isRestoringUserInterface || restoreCompletion != nil
            || (shouldLeavePageWhenPiPStarts && view != nil)
    }

    /// Apple: restoreUserInterfaceForPiPStop 必须持有并在界面恢复完成后调用 completionHandler(true)。
    func installRestoreCompletion(_ completion: @escaping (Bool) -> Void) {
        restoreCompletion = completion
    }

    func resetAfterFailedStart() {
        if KSPictureInPictureController.pipController === self {
            KSPictureInPictureController.pipController = nil
        }
        restoreCompletion = nil
        delegate = nil
        originalViewController = nil
        viewController = nil
        presentingViewController = nil
        navigationController = nil
        view = nil
        shouldLeavePageWhenPiPStarts = false
        didLeavePageForPiP = false
        isRestoringUserInterface = false
    }

    func stop(restoreUserInterface: Bool) {
        let completion = restoreCompletion
        restoreCompletion = nil
        AppLog.shared.log("KSPicture stop restore=\(restoreUserInterface) hasCompletion=\(completion != nil) busy=\(isBusy)")
        stopPictureInPicture()
        delegate = nil
        if KSPictureInPictureController.pipController === self {
            KSPictureInPictureController.pipController = nil
        }
        guard KSOptions.isPipPopViewController else {
            completion?(true)
            originalViewController = nil
            view = nil
            shouldLeavePageWhenPiPStarts = false
            didLeavePageForPiP = false
            return
        }
        if restoreUserInterface {
            isRestoringUserInterface = true
            #if canImport(UIKit)
            runOnMainThread { [weak self] in
                guard let self else {
                    completion?(false)
                    return
                }
                guard let originalViewController else {
                    // 系统自动 PiP：页面从未退场，界面已经在原位。
                    self.view?.player.isMuted = false
                    self.view?.play()
                    self.isRestoringUserInterface = false
                    AppLog.shared.log("KSPicture 自动 PiP 恢复完成：页面原位")
                    completion?(true)
                    return
                }
                let resumeView = self.view
                let restoreFinished: (Bool) -> Void = { [weak self] resumed in
                    resumeView?.player.isMuted = false
                    resumeView?.play()
                    self?.isRestoringUserInterface = false
                    AppLog.shared.log("KSPicture 恢复界面完成 resumed=\(resumed)")
                    completion?(resumed)
                }
                if let nav = self.viewController as? UINavigationController,
                   nav.viewControllers.isEmpty || (nav.viewControllers.count == 1 && nav.viewControllers[0] != originalViewController)
                {
                    nav.viewControllers = [originalViewController]
                }
                if let navigationController = self.navigationController {
                    var viewControllers = navigationController.viewControllers
                    if viewControllers.count > 1, let last = viewControllers.last,
                       let viewController = self.viewController,
                       type(of: last) == type(of: viewController)
                    {
                        viewControllers[viewControllers.count - 1] = viewController
                        navigationController.viewControllers = viewControllers
                    }
                    if let viewController = self.viewController,
                       viewControllers.firstIndex(of: viewController) == nil
                    {
                        // 新的 SwiftUI push 之后 view 会变成 emptyView；由原导航栈 push 恢复。
                        navigationController.pushViewController(viewController, animated: true)
                    }
                    restoreFinished(true)
                } else if let presenter = self.presentingViewController ?? originalViewController.presentingViewController {
                    presenter.present(originalViewController, animated: true) {
                        restoreFinished(true)
                    }
                } else {
                    restoreFinished(false)
                }
            }
            #else
            isRestoringUserInterface = false
            completion?(true)
            #endif
        } else {
            isRestoringUserInterface = false
            completion?(true)
        }

        originalViewController = nil
        view = nil
        viewController = nil
        presentingViewController = nil
        navigationController = nil
        shouldLeavePageWhenPiPStarts = false
        didLeavePageForPiP = false
    }

    func start(view: KSPlayerLayer) {
        let shouldPop = KSOptions.isPipPopViewController
        AppLog.shared.log("KSPicture start shouldPop=\(shouldPop) busy=\(isBusy)")
        if shouldPop {
            self.view = view
            shouldLeavePageWhenPiPStarts = true
            didLeavePageForPiP = false
            isRestoringUserInterface = false
            capturePlayerControllersIfNeeded(from: view)
            delegate = view
            if let pre = KSPictureInPictureController.pipController, pre !== self {
                view.player.isMuted = true
                pre.view?.isPipActive = false
            }
            KSPictureInPictureController.pipController = self
            startPictureInPicture()
        } else {
            delegate = view
            startPictureInPicture()
            #if canImport(UIKit)
            // 直接退到后台
            runOnMainThread {
                UIControl().sendAction(#selector(URLSessionTask.suspend), to: UIApplication.shared, for: nil)
            }
            #endif
        }
    }

    private func capturePlayerControllersIfNeeded(from playerView: KSPlayerLayer) {
        #if canImport(UIKit)
        guard originalViewController == nil,
              let found = playerView.player.view?.viewController else { return }
        originalViewController = found
        if let nav = found.navigationController, nav.viewControllers.count == 1 {
            viewController = nav
        } else {
            viewController = found
        }
        navigationController = viewController?.navigationController
        #endif
    }

    /// 只在实际收到 pictureInPictureControllerDidStartPictureInPicture 后退出原播放页；
    /// 避免 startPictureInPicture() 尚未完成时立即 dismiss 造成源页卡在系统 PiP 占位。
    func leavePlayerPageAfterPictureInPictureDidStart() {
        guard shouldLeavePageWhenPiPStarts, !didLeavePageForPiP, let view else { return }
        didLeavePageForPiP = true
        AppLog.shared.log("KSPicture didStart 后退出原播放页")
        runOnMainThread { [weak self, weak view] in
            guard let self, let view else { return }
            self.capturePlayerControllersIfNeeded(from: view)
            guard let originalViewController = self.originalViewController else { return }
            if let navigationController = self.navigationController {
                navigationController.popViewController(animated: true)
                #if os(iOS)
                if navigationController.tabBarController != nil, navigationController.viewControllers.count == 1 {
                    DispatchQueue.main.async { [weak self] in
                        self?.navigationController?.setToolbarHidden(false, animated: true)
                    }
                }
                #endif
            } else {
                self.presentingViewController = originalViewController.presentingViewController
                originalViewController.dismiss(animated: true)
            }
        }
    }

    static func mute() {
        pipController?.view?.player.isMuted = true
    }
}
