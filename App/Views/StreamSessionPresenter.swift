import SwiftUI
import UIKit

private struct StreamHingeSessionIDKey: EnvironmentKey {
	static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
	var streamHingeSessionID: UUID? {
		get { self[StreamHingeSessionIDKey.self] }
		set { self[StreamHingeSessionIDKey.self] = newValue }
	}
}

/// Presents the stream screen via UIKit `.fullScreen` so orientation lock applies (TN3192).
@MainActor
enum StreamSessionPresenter {
	private struct Request {
		let game: GFNGame
		let variant: GFNGameVariant
		let accounts: GFNAccountStore
		let settings: SettingsStore
		let gameSettings: GameSettingsStore
		let bitrateMemory: BitrateMemory
		let onFailure: () -> Void
	}

	/// `idle` → `presenting` → `presented` → `dismissing` → `idle`. At most one `queued` request.
	private enum State: Equatable {
		case idle
		case presenting(session: UUID)
		case presented(session: UUID)
		case dismissing(session: UUID)
	}

	private static var state: State = .idle
	private static weak var container: StreamOrientationLockContainerController?
	private static var queued: Request?

	static func present(
		game: GFNGame,
		variant: GFNGameVariant,
		accounts: GFNAccountStore,
		settings: SettingsStore,
		gameSettings: GameSettingsStore,
		bitrateMemory: BitrateMemory,
		onFailure: @escaping () -> Void = {}
	) {
		queued = Request(
			game: game, variant: variant,
			accounts: accounts, settings: settings, gameSettings: gameSettings,
			bitrateMemory: bitrateMemory, onFailure: onFailure
		)
		pump()
	}

	static func dismissIfPresented() {
		queued = nil
		switch state {
		case .idle:
			return
		case .presenting(let session), .presented(let session):
			guard let container, container.streamSessionID == session, !container.isBeingDismissed else { return }
			startDismiss(session: session, container: container)
		case .dismissing:
			return
		}
	}

	static func streamDidAppear(_ container: StreamOrientationLockContainerController) {
		guard case .presenting(let session) = state, container.streamSessionID == session else { return }
		state = .presented(session: session)
		queued = nil
	}

	static func streamDidDisappear(_ container: StreamOrientationLockContainerController) {
		guard case .dismissing(let session) = state, container.streamSessionID == session else { return }
		completeDismiss(session: session)
	}

	// MARK: - State machine

	private static func pump() {
		switch state {
		case .idle:
			guard queued != nil else { return }
			tryPresent()
		case .presented(let session):
			guard queued != nil, let container, container.streamSessionID == session else { return }
			startDismiss(session: session, container: container)
		case .presenting, .dismissing:
			break
		}
	}

	private static func tryPresent() {
		withLibraryHost { host in
			guard case .idle = state, let request = queued else { return }

			guard let host, canPresent(on: host) else {
				log.error("Stream present failed: no presentable host")
				queued = nil
				request.onFailure()
				return
			}

			let session = UUID()
			let box = makeContainer(request, session: session)
			box.streamSessionID = session
			if #available(iOS 27.1, *) {
				DeviceLayout.beginStreamHingeSession(session)
			}

			state = .presenting(session: session)
			container = box
			AppDelegate.registerStreamOrientationLockHost(box)
			host.present(box, animated: true)
		}
	}

	private static func startDismiss(session: UUID, container: StreamOrientationLockContainerController) {
		state = .dismissing(session: session)
		container.dismiss(animated: true)
	}

	private static func completeDismiss(session: UUID) {
		guard case .dismissing(let active) = state, active == session else { return }
		state = .idle
		if AppDelegate.streamOrientationLockHost === container {
			AppDelegate.registerStreamOrientationLockHost(nil)
		}
		if #available(iOS 27.1, *) {
			DeviceLayout.endStreamHingeSession(session)
		}
		container = nil
		pump()
	}

	private static func makeContainer(_ request: Request, session: UUID) -> StreamOrientationLockContainerController {
		let rootView = StreamView(game: request.game, variant: request.variant)
			.modifier(StreamHingeTrackingModifier())
			.environment(\.streamHingeSessionID, session)
			.environment(request.accounts)
			.environment(request.settings)
			.environment(request.gameSettings)
			.environment(request.bitrateMemory)

		let box = StreamOrientationLockContainerController(rootView: AnyView(rootView))
		box.modalPresentationStyle = .fullScreen
		return box
	}

	// MARK: - Host resolution (no timers)

	private static func canPresent(on host: UIViewController) -> Bool {
		guard host.viewIfLoaded?.window != nil, !host.isBeingDismissed else { return false }
		guard let presented = host.presentedViewController else { return true }
		if presented is StreamOrientationLockContainerController {
			return presented.isBeingDismissed
		}
		return false
	}

	private static func withLibraryHost(_ body: @escaping (UIViewController?) -> Void) {
		guard let root = DeviceLayout.currentScene()?.keyWindow?.rootViewController else {
			body(nil)
			return
		}
		let host = libraryHost(from: root)

		if host.isBeingDismissed {
			waitForTransition(on: host, root: root, body: body)
			return
		}
		if let sheet = host.presentedViewController, sheet.isBeingDismissed {
			waitForTransition(on: sheet, root: root, body: body)
			return
		}

		let settled = libraryHost(from: root)
		body(canPresent(on: settled) ? settled : nil)
	}

	private static func waitForTransition(
		on controller: UIViewController,
		root: UIViewController,
		body: @escaping (UIViewController?) -> Void
	) {
		if let coordinator = controller.transitionCoordinator {
			coordinator.animate(alongsideTransition: nil) { _ in
				let host = libraryHost(from: root)
				body(canPresent(on: host) ? host : nil)
			}
			return
		}
		let host = libraryHost(from: root)
		body(canPresent(on: host) ? host : nil)
	}

	private static func libraryHost(from root: UIViewController) -> UIViewController {
		var top = root
		while let presented = top.presentedViewController {
			if presented is StreamOrientationLockContainerController {
				return presented.presentingViewController ?? top
			}
			top = presented
		}
		return top
	}
}

/// Forwards hinge updates while the stream modal is active (iOS 27.1+).
struct StreamHingeTrackingModifier: ViewModifier {
	@Environment(\.streamHingeSessionID) private var streamSessionID

	func body(content: Content) -> some View {
		if #available(iOS 27.1, *), let streamSessionID {
			content.onHingeChange { _, context in
				DeviceLayout.updateHingeContext(context, from: .stream, streamSession: streamSessionID)
			}
		} else {
			content
		}
	}
}