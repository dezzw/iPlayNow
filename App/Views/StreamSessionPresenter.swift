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
		bitrateMemory: BitrateMemory
	) {
		guard presentedContainer == nil else { return }
		guard let presenter = presentationHost() else {
			log.error("Stream present failed: no presentation host")
			return
		}

		let rootView = StreamView(game: game, variant: variant)
			.environment(accounts)
			.environment(settings)
			.environment(gameSettings)
			.environment(bitrateMemory)

		let container = StreamOrientationLockContainerController(rootView: AnyView(rootView))
		container.modalPresentationStyle = .fullScreen
		AppDelegate.registerStreamOrientationLockHost(container)
		presenter.present(container, animated: true)
		presentedContainer = container
	}

	static func dismissIfPresented() {
		guard let container = presentedContainer else { return }
		container.dismiss(animated: true) {
			if AppDelegate.streamOrientationLockHost === container {
				AppDelegate.registerStreamOrientationLockHost(nil)
			}
			presentedContainer = nil
		}
	}

	static func presentationHost() -> UIViewController? {
		guard let root = DeviceLayout.currentScene()?.keyWindow?.rootViewController else { return nil }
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