import SwiftUI

/// Subclass of `UIHostingController` consulted for streaming orientation lock (iOS 26+).
final class OrientationLockHostingController<Content: View>: UIHostingController<Content> {
	@available(iOS 26, *)
	override var prefersInterfaceOrientationLocked: Bool {
		AppDelegate.lockOrientation
	}
}

/// UIKit full-screen modal root. Forwards lock and status-bar / gesture preferences to the hosting child.
final class StreamOrientationLockContainerController: UIViewController {
	/// Ties hinge callbacks and teardown to one stream presentation.
	var streamSessionID: UUID?
	let lockHost: OrientationLockHostingController<AnyView>

	init(rootView: AnyView) {
		lockHost = OrientationLockHostingController(rootView: rootView)
		super.init(nibName: nil, bundle: nil)
		overrideUserInterfaceStyle = .dark
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) {
		fatalError("init(coder:) has not been implemented")
	}

	/// Prefer the container itself (the presented VC). Forwarding only via the
	/// hosting child left `isInterfaceOrientationLocked` false on Duo while streaming.
	@available(iOS 26, *)
	override var prefersInterfaceOrientationLocked: Bool {
		AppDelegate.lockOrientation
	}

	override var childForStatusBarHidden: UIViewController? {
		lockHost
	}

	override var childForHomeIndicatorAutoHidden: UIViewController? {
		lockHost
	}

	override var childForScreenEdgesDeferringSystemGestures: UIViewController? {
		lockHost
	}

	override func viewDidLoad() {
		super.viewDidLoad()
		view.backgroundColor = .black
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

	override func viewDidAppear(_ animated: Bool) {
		super.viewDidAppear(animated)
		setNeedsStatusBarAppearanceUpdate()
		setNeedsUpdateOfHomeIndicatorAutoHidden()
		setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
		if #available(iOS 26, *) {
			AppDelegate.refreshOrientationLockPreference()
		}
		StreamSessionPresenter.streamDidAppear(self)
	}

	override func viewDidDisappear(_ animated: Bool) {
		super.viewDidDisappear(animated)
		guard isBeingDismissed || presentingViewController == nil else { return }
		StreamSessionPresenter.streamDidDisappear(self)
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