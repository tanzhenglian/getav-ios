import AVKit
import SwiftUI

@MainActor
final class OrientationPolicy: NSObject, UIApplicationDelegate {
    static weak var landscapeWindow: UIWindow?

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        if let locked = Self.landscapeWindow, window == nil || window === locked { return .landscape }
        return UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }
}

/// Presents AVKit itself so its close button, scrubber, tracks and accessibility controls remain native.
struct SystemFullscreen: UIViewControllerRepresentable {
    let player: AVPlayer
    var subtitleText: String? = nil
    @Binding var isPresented: Bool

    func makeUIViewController(context: Context) -> Presenter { Presenter() }
    func updateUIViewController(_ host: Presenter, context: Context) {
        host.didClose = { isPresented = false }
        host.updateSubtitle(subtitleText)
        if isPresented { host.show(player) } else { host.close() }
    }
    static func dismantleUIViewController(_ host: Presenter, coordinator: ()) {
        host.didClose = nil
        host.close()
    }

    final class Presenter: UIViewController, AVPlayerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
        var didClose: (() -> Void)?
        private var movie: AVPlayerViewController?
        private weak var window: UIWindow?
        private var previousOrientation: UIInterfaceOrientationMask = .portrait
        private var currentSubtitle: String?
        private weak var subtitleContainer: UIView?
        private weak var subtitleLabel: UILabel?

        func updateSubtitle(_ text: String?) {
            currentSubtitle = text
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasText = !(trimmed?.isEmpty ?? true)
            subtitleLabel?.text = hasText ? trimmed : nil
            subtitleContainer?.isHidden = !hasText
        }

        private func installSubtitleOverlay(on controller: AVPlayerViewController) {
            guard let overlay = controller.contentOverlayView else { return }
            let container = UIView()
            container.translatesAutoresizingMaskIntoConstraints = false
            container.backgroundColor = UIColor.black.withAlphaComponent(0.68)
            container.layer.cornerRadius = 8
            container.clipsToBounds = true
            container.isUserInteractionEnabled = false

            let label = UILabel()
            label.translatesAutoresizingMaskIntoConstraints = false
            label.textColor = .white
            label.font = .systemFont(ofSize: 20, weight: .medium)
            label.textAlignment = .center
            label.numberOfLines = 0
            label.lineBreakMode = .byWordWrapping

            container.addSubview(label)
            overlay.addSubview(container)

            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
                label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
                label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
                label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
                container.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                container.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.safeAreaLayoutGuide.leadingAnchor, constant: 32),
                container.trailingAnchor.constraint(lessThanOrEqualTo: overlay.safeAreaLayoutGuide.trailingAnchor, constant: -32),
                container.bottomAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -28)
            ])

            subtitleContainer = container
            subtitleLabel = label
            updateSubtitle(currentSubtitle)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if let movie, movie.presentingViewController == nil, !movie.isBeingPresented {
                finish(movie)
            }
        }

        func show(_ player: AVPlayer) {
            guard movie == nil, let window = viewIfLoaded?.window, let scene = window.windowScene else { return }
            let presenter = topPresenter(from: window.rootViewController) ?? self.parent ?? self
            self.window = window
            switch scene.effectiveGeometry.interfaceOrientation {
            case .landscapeRight: previousOrientation = .landscapeRight
            case .landscapeLeft: previousOrientation = .landscapeLeft
            case .portraitUpsideDown: previousOrientation = .portraitUpsideDown
            default: previousOrientation = .portrait
            }
            let controller = AVPlayerViewController()
            controller.player = player
            controller.showsPlaybackControls = true
            controller.modalPresentationStyle = .fullScreen
            controller.delegate = self
            installSubtitleOverlay(on: controller)
            movie = controller
            OrientationPolicy.landscapeWindow = window
            controller.setNeedsUpdateOfSupportedInterfaceOrientations()
            presenter.present(controller, animated: true) { [weak self, weak controller] in
                guard let self, let controller, self.movie === controller else { return }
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
            guard let movie, !movie.isBeingDismissed else { return }
            movie.dismiss(animated: true) { [weak self] in self?.finish(movie) }
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            let wasPlaying = playerViewController.player?.timeControlStatus != .paused
            coordinator.animate(alongsideTransition: nil) { [weak self] context in
                guard let self, !context.isCancelled else { return }
                let player = playerViewController.player
                self.finish(playerViewController)
                if wasPlaying { player?.play() }
            }
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            if let movie, movie === presentationController.presentedViewController { finish(movie) }
        }

        private func finish(_ controller: AVPlayerViewController) {
            guard movie === controller else { return }
            movie = nil
            controller.player = nil
            subtitleContainer?.removeFromSuperview()
            subtitleContainer = nil
            subtitleLabel = nil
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
