import SwiftUI
import UIKit

@MainActor
final class OrientationPolicy: NSObject, UIApplicationDelegate {
    static weak var landscapeWindow: UIWindow?

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        if let locked = Self.landscapeWindow, window == nil || window === locked { return .landscape }
        return UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }
}

private final class FullscreenHostingController<Content: View>: UIHostingController<Content> {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
    }
}

private struct FullscreenPlayerContent: View {
    let film: Film
    @ObservedObject var session: Playback
    @Binding var rate: Double
    let onClose: () -> Void
    let onConfirmSite: () -> Void

    @State private var jumpOpen = false

    var body: some View {
        InlinePlayerStage(
            film: film,
            session: session,
            immersive: true,
            isFullscreen: true,
            rate: $rate,
            onBack: onClose,
            onFullscreen: onClose,
            onShowJump: { jumpOpen = true },
            onConfirmSite: {
                onClose()
                onConfirmSite()
            }
        )
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(true)
        .sheet(isPresented: $jumpOpen) {
            JumpToTimeSheet(timeline: session.timeline, seek: { session.seek(to: $0, source: .jump) })
        }
    }
}

/// 精简自定义横屏全屏播放器：复用应用自有控件（返回、AirPlay 投屏、进度条、±10s、2x 长按、倍速、清晰度与默认字幕），
/// 彻底移除系统原生全屏自带的画中画悬浮窗、音频调整与字幕开关。
struct SystemFullscreen: UIViewControllerRepresentable {
    let film: Film
    let session: Playback
    @Binding var rate: Double
    @Binding var isPresented: Bool
    let onConfirmSite: () -> Void

    func makeUIViewController(context: Context) -> Presenter { Presenter() }

    func updateUIViewController(_ host: Presenter, context: Context) {
        host.didClose = { isPresented = false }
        if isPresented {
            let content = FullscreenPlayerContent(
                film: film,
                session: session,
                rate: $rate,
                onClose: { [weak host] in
                    if let host {
                        host.close()
                    } else {
                        isPresented = false
                    }
                },
                onConfirmSite: { [weak host] in
                    host?.close()
                    onConfirmSite()
                }
            )
            host.show(content: content, filmKey: film.libraryKey)
        } else {
            host.close()
        }
    }

    static func dismantleUIViewController(_ host: Presenter, coordinator: ()) {
        host.didClose = nil
        host.close()
    }

    final class Presenter: UIViewController, UIAdaptivePresentationControllerDelegate {
        var didClose: (() -> Void)?
        private var modal: FullscreenHostingController<FullscreenPlayerContent>?
        private var presentedFilmKey: String?
        private weak var window: UIWindow?
        private var previousOrientation: UIInterfaceOrientationMask = .portrait

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if let modal, modal.presentingViewController == nil, !modal.isBeingPresented {
                finish(modal)
            }
        }

        fileprivate func show(content: FullscreenPlayerContent, filmKey: String) {
            if let modal {
                if presentedFilmKey != filmKey {
                    presentedFilmKey = filmKey
                    modal.rootView = content
                }
                return
            }
            guard let window = viewIfLoaded?.window, let scene = window.windowScene else { return }
            let presenter = topPresenter(from: window.rootViewController) ?? self.parent ?? self
            self.window = window
            self.presentedFilmKey = filmKey
            switch scene.effectiveGeometry.interfaceOrientation {
            case .landscapeRight: previousOrientation = .landscapeRight
            case .landscapeLeft: previousOrientation = .landscapeLeft
            case .portraitUpsideDown: previousOrientation = .portraitUpsideDown
            default: previousOrientation = .portrait
            }
            let controller = FullscreenHostingController(rootView: content)
            controller.modalPresentationStyle = .fullScreen
            controller.modalTransitionStyle = .crossDissolve
            modal = controller
            OrientationPolicy.landscapeWindow = window
            controller.setNeedsUpdateOfSupportedInterfaceOrientations()
            presenter.present(controller, animated: true) { [weak self, weak controller] in
                guard let self, let controller, self.modal === controller else { return }
                controller.presentationController?.delegate = self
                controller.setNeedsUpdateOfSupportedInterfaceOrientations()
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
            }
        }

        private func topPresenter(from root: UIViewController?) -> UIViewController? {
            var current = root
            while let presented = current?.presentedViewController, !presented.isBeingDismissed {
                current = presented
            }
            return current
        }

        func close() {
            guard let modal, !modal.isBeingDismissed else { return }
            modal.dismiss(animated: true) { [weak self] in self?.finish(modal) }
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            if let modal, modal === presentationController.presentedViewController {
                finish(modal)
            }
        }

        private func finish(_ controller: FullscreenHostingController<FullscreenPlayerContent>) {
            guard modal === controller else { return }
            modal = nil
            presentedFilmKey = nil
            if let window, OrientationPolicy.landscapeWindow === window {
                OrientationPolicy.landscapeWindow = nil
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                var visible = window.rootViewController
                while let next = visible?.presentedViewController { visible = next }
                visible?.setNeedsUpdateOfSupportedInterfaceOrientations()
                window.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: previousOrientation))
            }
            didClose?()
        }
    }
}
