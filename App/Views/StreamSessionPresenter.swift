import SwiftUI
import UIKit

/// Presents the stream screen with a UIKit `present(_:animated:)` full-screen modal so
/// `StreamOrientationLockContainerController` is the presented view controller (TN3192).
@MainActor
enum StreamSessionPresenter {
	private struct PendingPresent {
		let generation: UInt
		let game: GFNGame
		let variant: GFNGameVariant
		let accounts: GFNAccountStore
		let settings: SettingsStore
		let gameSettings: GameSettingsStore
		let bitrateMemory: BitrateMemory
		let onFailure: () -> Void
	}

	private static weak var presentedContainer: StreamOrientationLockContainerController?
	private static var pendingPresent: PendingPresent?
	private static var presentGeneration: UInt = 0
	private static var finishedDismissContainerIDs = Set<ObjectIdentifier>()

	static func present(
		game: GFNGame,
		variant: GFNGameVariant,
		accounts: GFNAccountStore,
		settings: SettingsStore,
		gameSettings: GameSettingsStore,
		bitrateMemory: BitrateMemory,
		onFailure: @escaping () -> Void = {}
	) {
		presentGeneration &+= 1
		let request = PendingPresent(
			generation: presentGeneration,
			game: game, variant: variant,
			accounts: accounts, settings: settings, gameSettings: gameSettings,
			bitrateMemory: bitrateMemory, onFailure: onFailure
		)

		// A newer tap replaces any queued present so the library never stays stuck.
		pendingPresent = request

		if let existing = activeStreamContainer() {
			if existing.isBeingDismissed {
				return
			}
			existing.dismiss(animated: true)
			return
		}

		presentedContainer = nil
		presentNow(request)
	}

	private static func presentNow(_ request: PendingPresent) {
		guard pendingPresent != nil else { return }

		resolvePresentationHost(generation: request.generation) { host in
			guard request.generation == presentGeneration, pendingPresent?.generation == request.generation else {
				return
			}
			guard let host else {
				log.error("Stream present failed: no presentation host")
				clearPending(for: request)
				request.onFailure()
				return
			}
			if host.isBeingDismissed {
				log.error("Stream present failed: host still dismissing")
				clearPending(for: request)
				request.onFailure()
				return
			}
			if host.viewIfLoaded?.window == nil {
				log.error("Stream present failed: host not in a window")
				clearPending(for: request)
				request.onFailure()
				return
			}
			if let stream = host.presentedViewController as? StreamOrientationLockContainerController,
			   stream.presentingViewController != nil {
				if stream.isBeingPresented {
					pendingPresent = request
					return
				}
				if stream.isBeingDismissed {
					pendingPresent = request
					return
				}
				pendingPresent = request
				stream.dismiss(animated: true)
				return
			}
			if let blocking = host.presentedViewController, !(blocking is StreamOrientationLockContainerController) {
				log.error("Stream present failed: host already presenting")
				clearPending(for: request)
				request.onFailure()
				return
			}

			let rootView = StreamView(game: request.game, variant: request.variant)
				.modifier(StreamHingeTrackingModifier())
				.environment(request.accounts)
				.environment(request.settings)
				.environment(request.gameSettings)
				.environment(request.bitrateMemory)

			let container = StreamOrientationLockContainerController(rootView: AnyView(rootView))
			container.modalPresentationStyle = .fullScreen
			AppDelegate.registerStreamOrientationLockHost(container)

			host.present(container, animated: true) {
				guard request.generation == presentGeneration else {
					if container.presentingViewController != nil {
						container.dismiss(animated: false)
					}
					AppDelegate.registerStreamOrientationLockHost(nil)
					return
				}
				if container.presentingViewController != nil, !container.isBeingDismissed {
					presentedContainer = container
					if pendingPresent?.generation == request.generation {
						pendingPresent = nil
					}
				} else {
					log.error("Stream present failed: container not in hierarchy after animation")
					AppDelegate.registerStreamOrientationLockHost(nil)
					clearPending(for: request)
					request.onFailure()
				}
			}
		}
	}

	private static func clearPending(for request: PendingPresent) {
		if pendingPresent?.generation == request.generation {
			pendingPresent = nil
		}
	}

	private static func activeStreamContainer() -> StreamOrientationLockContainerController? {
		if let cached = presentedContainer, cached.presentingViewController != nil {
			return cached
		}
		guard let root = DeviceLayout.currentScene()?.keyWindow?.rootViewController else { return nil }
		var top = root
		while let presented = top.presentedViewController {
			if let stream = presented as? StreamOrientationLockContainerController {
				return stream
			}
			top = presented
		}
		return nil
	}

	static func dismissIfPresented() {
		pendingPresent = nil
		presentGeneration &+= 1
		guard let container = activeStreamContainer() else { return }
		guard !container.isBeingDismissed else { return }
		container.dismiss(animated: true)
	}

	private static func finishDismiss(_ container: StreamOrientationLockContainerController) {
		let containerID = ObjectIdentifier(container)
		guard finishedDismissContainerIDs.insert(containerID).inserted else { return }

		if AppDelegate.streamOrientationLockHost === container {
			AppDelegate.registerStreamOrientationLockHost(nil)
		}
		if presentedContainer === container {
			presentedContainer = nil
		}
		if #available(iOS 27.1, *) {
			DeviceLayout.clearHingeSource(.stream)
		}
		runPendingPresentIfNeeded()
	}

	private static func runPendingPresentIfNeeded() {
		guard pendingPresent != nil else { return }
		presentNow(pendingPresent!)
	}

	/// Skips stream modals; waits for a dismissing sheet/VC via transition completion (no timer).
	private static func resolvePresentationHost(
		generation: UInt,
		completion: @escaping (UIViewController?) -> Void
	) {
		guard let root = DeviceLayout.currentScene()?.keyWindow?.rootViewController else {
			completion(nil)
			return
		}

		let top = topPresenter(from: root)

		if top.isBeingDismissed {
			waitForDismissal(of: top, root: root, generation: generation, completion: completion)
			return
		}
		if let sheet = top.presentedViewController, sheet.isBeingDismissed {
			waitForDismissal(of: sheet, root: root, generation: generation, completion: completion)
			return
		}

		let host = top
		if host.viewIfLoaded?.window == nil {
			completion(nil)
			return
		}
		completion(host)
	}

	private static func waitForDismissal(
		of controller: UIViewController,
		root: UIViewController,
		generation: UInt,
		completion: @escaping (UIViewController?) -> Void
	) {
		if controller.isBeingDismissed {
			guard let coordinator = controller.transitionCoordinator else {
				completion(nil)
				return
			}
			coordinator.animate(alongsideTransition: nil) { _ in
				guard generation == presentGeneration else {
					completion(nil)
					return
				}
				let host = topPresenter(from: root)
				if host.isBeingDismissed || host.viewIfLoaded?.window == nil {
					completion(nil)
					return
				}
				completion(host)
			}
			return
		}

		let host = topPresenter(from: root)
		if host.viewIfLoaded?.window == nil {
			completion(nil)
			return
		}
		completion(host)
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
		finishDismiss(container)
	}
}

/// Forwards hinge updates while the stream modal is the foreground hierarchy (iOS 27.1+).
struct StreamHingeTrackingModifier: ViewModifier {
	func body(content: Content) -> some View {
		if #available(iOS 27.1, *) {
			content.onHingeChange { _, context in
				DeviceLayout.updateHingeContext(context, from: .stream)
			}
		} else {
			content
		}
	}
}