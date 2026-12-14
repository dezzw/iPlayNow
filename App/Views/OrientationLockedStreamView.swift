import SwiftUI

/// Subclass of `UIHostingController` consulted for streaming orientation lock (iOS 26+).
final class OrientationLockHostingController<Content: View>: UIHostingController<Content> {
	override var prefersInterfaceOrientationLocked: Bool {
		AppDelegate.lockOrientation
	}
}

/// Container presented by `fullScreenCover`. Forwards
/// `childForInterfaceOrientationLock` to the hosting controller so UIKit consults
/// its lock preference (TN3192 / `prefersInterfaceOrientationLocked`).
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
}

struct OrientationLockedStreamView: UIViewControllerRepresentable {
	let game: GFNGame
	let variant: GFNGameVariant

	@Environment(GFNAccountStore.self) private var accounts
	@Environment(SettingsStore.self) private var settings
	@Environment(GameSettingsStore.self) private var gameSettings
	@Environment(BitrateMemory.self) private var bitrateMemory

	func makeUIViewController(context: Context) -> StreamOrientationLockContainerController {
		let controller = StreamOrientationLockContainerController(rootView: AnyView(streamContent))
		AppDelegate.registerStreamOrientationLockHost(controller)
		return controller
	}

	func updateUIViewController(_ uiViewController: StreamOrientationLockContainerController, context: Context) {
		uiViewController.lockHost.rootView = AnyView(streamContent)
	}

	static func dismantleUIViewController(_ uiViewController: StreamOrientationLockContainerController, coordinator: ()) {
		AppDelegate.registerStreamOrientationLockHost(nil)
	}

	private var streamContent: some View {
		StreamView(game: game, variant: variant)
			.environment(accounts)
			.environment(settings)
			.environment(gameSettings)
			.environment(bitrateMemory)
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
		super.viewWillTransition(to: size, with coordinator)
		coordinator.animate(alongsideTransition: nil) { _ in
			NotificationCenter.default.post(name: .sceneInterfaceOrientationDidChange, object: nil)
		}
	}
}