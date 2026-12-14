import SwiftUI

/// Subclass of `UIHostingController` consulted for streaming orientation lock (iOS 26+).
final class OrientationLockHostingController<Content: View>: UIHostingController<Content> {
	@available(iOS 26, *)
	override var prefersInterfaceOrientationLocked: Bool {
		AppDelegate.lockOrientation
	}
}

/// UIKit full-screen modal root. Forwards `childForInterfaceOrientationLock` to the hosting
/// child so UIKit reads `prefersInterfaceOrientationLocked` ([TN3192](https://developer.apple.com/documentation/technotes/tn3192-migrating-your-app-from-the-deprecated-uirequiresfullscreen-key)).
final class StreamOrientationLockContainerController: UIViewController {
	let lockHost: OrientationLockHostingController<AnyView>

	init(rootView: AnyView) {
		lockHost = OrientationLockHostingController(rootView: rootView)
		super.init(nibName: nil, bundle: nil)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) {
		fatalError("init(coder:) has not been implemented")
	}

	@available(iOS 26, *)
	override var childForInterfaceOrientationLock: UIViewController? {
		lockHost
	}

	override func viewDidLoad() {
		super.viewDidLoad()
		addChild(lockHost)
		lockHost.view.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(lockHost.view)
		NSLayoutConstraint.activate([
			lockHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
			lockHost.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
			lockHost.view.topAnchor.constraint(equalTo: view.topAnchor),
			lockHost.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
		])
		lockHost.didMove(toParent: self)
	}

	override func viewDidDisappear(_ animated: Bool) {
		super.viewDidDisappear(animated)
		if isBeingDismissed || navigationController?.isBeingDismissed == true {
			StreamSessionPresenter.streamContainerWasDismissed(self)
		}
	}
}

/// On iOS 17–25, `windowScene(_:didUpdateEffectiveGeometry:)` is unavailable. Posts
/// `sceneInterfaceOrientationDidChange` when the hosting transition completes, with no delay.
struct StreamSceneOrientationBridge: UIViewControllerRepresentable {
	func makeUIViewController(context: Context) -> StreamSceneOrientationBridgeController {
		StreamSceneOrientationBridgeController()
	}

	func updateUIViewController(_ uiViewController: StreamSceneOrientationBridgeController, context: Context) {}
}

final class StreamSceneOrientationBridgeController: UIViewController {
	override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
		super.viewWillTransition(to: size, with: coordinator)
		coordinator.animate(alongsideTransition: nil) { _ in
			NotificationCenter.default.post(name: .sceneInterfaceOrientationDidChange, object: nil)
		}
	}
}