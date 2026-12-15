import UIKit

/// Requests landscape while streaming on iPhone. Portrait play is not supported;
/// the stream waits quietly and asks the system to rotate instead of prompting the user.
enum OuterDisplayOrientation {
	@MainActor private static var inFlight = false
	@MainActor private static var lastFailureAt: Date?
	@MainActor private static var retryTask: Task<Void, Never>?
	@MainActor private static var watchdogTask: Task<Void, Never>?
	private static let retryDelay: TimeInterval = 0.75
	private static let inFlightTimeout: TimeInterval = 1.5

	@MainActor
	static func noteHingeOrGeometryChanged() {
		// Allow a fresh attempt after fold / unfold / size changes.
		lastFailureAt = nil
	}

	@MainActor
	static func noteStreamGeometry(scene: UIWindowScene) {
		logInterfaceOrientation(scene, context: "geometry")
		if isLandscape(scene) {
			inFlight = false
			lastFailureAt = nil
			cancelRetry()
		}
	}

	@MainActor
	static func logInterfaceOrientation(_ scene: UIWindowScene, context: String) {
		guard #available(iOS 26.0, *) else { return }
		let orientation = scene.effectiveGeometry.interfaceOrientation
		log.notice(
			"Interface orientation \(context, privacy: .public) \(orientation.rawValue, privacy: .public)"
		)
	}

	/// Ask iOS for landscape when the stream cannot play in the current orientation.
	@MainActor
	static func maybeRequestLandscape(
		scene: UIWindowScene?,
		needsLandscape: Bool,
		menuOpen: Bool
	) {
		guard needsLandscape, !menuOpen else {
			if !needsLandscape {
				inFlight = false
				lastFailureAt = nil
				cancelRetry()
			}
			return
		}
		guard let scene else { return }
		guard #available(iOS 16.0, *) else { return }

		if isLandscape(scene) {
			inFlight = false
			lastFailureAt = nil
			cancelRetry()
			return
		}
		guard !inFlight else { return }
		if let lastFailureAt, Date().timeIntervalSince(lastFailureAt) < retryDelay {
			scheduleRetry()
			return
		}

		inFlight = true
		log.notice("requestGeometryUpdate landscape attempt")
		scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { error in
			DispatchQueue.main.async {
				inFlight = false
				let ns = error as NSError
				log.notice(
					"requestGeometryUpdate landscape error domain \(ns.domain, privacy: .public) code \(ns.code, privacy: .public)"
				)
				lastFailureAt = Date()
				scheduleRetry()
			}
		}
		// Success path has no completion; if orientation never becomes landscape, clear and retry.
		scheduleInFlightWatchdog()
	}

	@MainActor
	private static func isLandscape(_ scene: UIWindowScene) -> Bool {
		if #available(iOS 26.0, *) {
			return scene.effectiveGeometry.interfaceOrientation.isLandscape
		}
		return scene.interfaceOrientation.isLandscape
	}

	@MainActor
	private static func cancelRetry() {
		retryTask?.cancel()
		retryTask = nil
		watchdogTask?.cancel()
		watchdogTask = nil
	}

	/// Re-enter stream `update()` after a failed request so we can try again.
	@MainActor
	private static func scheduleRetry() {
		retryTask?.cancel()
		retryTask = Task { @MainActor in
			let ns = UInt64(retryDelay * 1_000_000_000)
			try? await Task.sleep(nanoseconds: ns)
			guard !Task.isCancelled else { return }
			NotificationCenter.default.post(name: .deviceFoldStateDidChange, object: nil)
		}
	}

	@MainActor
	private static func scheduleInFlightWatchdog() {
		watchdogTask?.cancel()
		watchdogTask = Task { @MainActor in
			let ns = UInt64(inFlightTimeout * 1_000_000_000)
			try? await Task.sleep(nanoseconds: ns)
			guard !Task.isCancelled, inFlight else { return }
			inFlight = false
			lastFailureAt = Date()
			log.notice("requestGeometryUpdate landscape watchdog timeout")
			scheduleRetry()
		}
	}
}
