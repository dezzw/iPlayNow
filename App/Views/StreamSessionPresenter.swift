import SwiftUI
import UIKit

/// Presents the stream screen with a UIKit `present(_:animated:)` full-screen modal so
/// `StreamOrientationLockContainerController` is the presented view controller (TN3192).
@MainActor
enum StreamSessionPresenter {
	private static weak var presentedContainer: StreamOrientationLockContainerController?

	static func present(
		game: GFNGame,
		variant: GFNGameVariant,
		accounts: GFNAccountStore,
		settings: SettingsStore,
		gameSettings: GameSettingsStore,
		bitrateMemory: BitrateMemory,
		onFailure: @escaping () -> Void = {}
	) {
		if let existing = presentedContainer, existing.presentingViewController != nil, !existing.isBeingDismissed {
			return
		}
		if presentedContainer != nil {
			log.error("Stream present failed: previous stream still dismissing")
			onFailure()
			return
		}

		resolvePresentationHost { host in
			guard let host else {
				log.error("Stream present failed: no presentation host")
				onFailure()
				return
			}
			if host.isBeingDismissed {
				log.error("Stream present failed: host is dismissing")
				onFailure()
				return
			}
			guard host.presentedViewController == nil else {
				if host.presentedViewController is StreamOrientationLockContainerController {
					return
				}
				log.error("Stream present failed: host already presenting")
				onFailure()
				return
			}

			let rootView = StreamView(game: game, variant: variant)
				.modifier(StreamHingeTrackingModifier())
				.environment(accounts)
				.environment(settings)
				.environment(gameSettings)
				.environment(bitrateMemory)

			let container = StreamOrientationLockContainerController(rootView: AnyView(rootView))
			container.modalPresentationStyle = .fullScreen
			AppDelegate.registerStreamOrientationLockHost(container)
			host.present(container, animated: true)

			guard container.presentingViewController != nil else {
				log.error("Stream present failed: container not in hierarchy")
				AppDelegate.registerStreamOrientationLockHost(nil)
				onFailure()
				return
			}
			presentedContainer = container
		}
	}

	static func dismissIfPresented() {
		guard let container = presentedContainer else { return }
		guard !container.isBeingDismissed else { return }
		container.dismiss(animated: true) {
			if AppDelegate.streamOrientationLockHost === container {
				AppDelegate.registerStreamOrientationLockHost(nil)
			}
			if presentedContainer === container {
				presentedContainer = nil
			}
		}
	}

	/// Skips stream modals; waits for a dismissing sheet/VC via transition completion (no timer).
	private static func resolvePresentationHost(completion: @escaping (UIViewController?) -> Void) {
		guard let root = DeviceLayout.currentScene()?.keyWindow?.rootViewController else {
			completion(nil)
			return
		}

		let top = topPresenter(from: root)

		if top.isBeingDismissed {
			waitForDismissal(of: top, root: root, completion: completion)
			return
		}
		if let sheet = top.presentedViewController, sheet.isBeingDismissed {
			waitForDismissal(of: sheet, root: root, completion: completion)
			return
		}

		completion(top)
	}

	private static func waitForDismissal(
		of controller: UIViewController,
		root: UIViewController,
		completion: @escaping (UIViewController?) -> Void
	) {
		let finish: () -> Void = {
			let host = topPresenter(from: root)
			if host.isBeingDismissed {
				completion(nil)
			} else {
				completion(host)
			}
		}

		if let coordinator = controller.transitionCoordinator {
			coordinator.animate(alongsideTransition: nil) { _ in finish() }
		} else if let parent = controller.presentingViewController,
			let parentCoordinator = parent.transitionCoordinator
		{
			parentCoordinator.animate(alongsideTransition: nil) { _ in finish() }
		} else {
			finish()
		}
	}

	private static func topPresenter(from root: UIViewController) -> UIViewController {
		var top = root
		while let presented = top.presentedViewController {
			if presented is StreamOrientationLockContainerController {
				return presented.presentingViewController ?? top
			}
			top = presented
		}
		return top
	}

	static func streamContainerWasDismissed(_ container: StreamOrientationLockContainerController) {
		if presentedContainer === container {
			presentedContainer = nil
		}
		if AppDelegate.streamOrientationLockHost === container {
			AppDelegate.registerStreamOrientationLockHost(nil)
		}
	}
}

/// Forwards hinge updates while the stream modal is the foreground hierarchy (iOS 27.1+).
struct StreamHingeTrackingModifier: ViewModifier {
	func body(content: Content) -> some View {
		if #available(iOS 27.1, *) {
			content.onHingeChange { _, context in
				DeviceLayout.updateHingeContext(context)
			}
		} else {
			content
		}
	}
}