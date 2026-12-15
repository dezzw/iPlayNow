import UIKit

/// Requests landscape while streaming on iPhone. Portrait play is not supported;
/// the stream waits quietly and asks the system to rotate instead of prompting the user.
enum OuterDisplayOrientation {
	@MainActor private static var inFlight = false
	@MainActor private static var lastFailureAt: Date?
	@MainActor private static var attemptCount = 0
	@MainActor private static var hingeWasClosed = false
	@MainActor private static var retryTask: Task<Void, Never>?
	@MainActor private static var watchdogTask: Task<Void, Never>?

	private static let maxAttempts = 4
	private static let retryDelay: TimeInterval = 1.0
	private static let inFlightTimeout: TimeInterval = 2.5

	/// Auto-rotate gave up; show a short fallback instead of spinning forever.
	@MainActor private(set) static var didExhaustRetries = false

	/// Cancel timers and clear attempt state (stream stop / disappear).
	@MainActor
	static func reset() {
		inFlight = false
		lastFailureAt = nil
		attemptCount = 0
		didExhaustRetries = false
		cancelScheduledWork()
	}

	/// Only reset backoff when the hinge actually enters or leaves `.closed`.
	@MainActor
	static func noteHingeState() {
		let closed = DeviceLayout.isHingeClosed
		guard closed != hingeWasClosed else { return }
		hingeWasClosed = closed
		lastFailureAt = nil
		attemptCount = 0
		didExhaustRetries = false
	}

	@MainActor
	static func noteStreamGeometry(scene: UIWindowScene) {
		logInterfaceOrientation(scene, context: "geometry")
		if isLandscape(scene) {
			inFlight = false
			lastFailureAt = nil
			attemptCount = 0
			didExhaustRetries = false
			cancelScheduledWork()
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
		if !needsLandscape {
			inFlight = false
			lastFailureAt = nil
			attemptCount = 0
			didExhaustRetries = false
			cancelScheduledWork()
			return
		}
		if menuOpen {
			// Pause the retry machine while the sheet is up; resume on dismiss via update().
			inFlight = false
			cancelScheduledWork()
			return
		}
		guard !didExhaustRetries else { return }
		guard let scene else { return }
		guard #available(iOS 16.0, *) else { return }

		if isLandscape(scene) {
			inFlight = false
			lastFailureAt = nil
			attemptCount = 0
			didExhaustRetries = false
			cancelScheduledWork()
			return
		}
		guard !inFlight else { return }
		if let lastFailureAt, Date().timeIntervalSince(lastFailureAt) < retryDelay {
			scheduleRetry()
			return
		}
		if attemptCount >= maxAttempts {
			didExhaustRetries = true
			cancelScheduledWork()
			log.notice("requestGeometryUpdate landscape exhausted after \(maxAttempts, privacy: .public) attempts")
			NotificationCenter.default.post(name: .deviceFoldStateDidChange, object: nil)
			return
		}

		attemptCount += 1
		inFlight = true
		log.notice(
			"requestGeometryUpdate landscape attempt \(attemptCount, privacy: .public)/\(maxAttempts, privacy: .public)"
		)
		scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { error in
			DispatchQueue.main.async {
				inFlight = false
				let ns = error as NSError
				log.notice(
					"requestGeometryUpdate landscape error domain \(ns.domain, privacy: .public) code \(ns.code, privacy: .public)"
				)
				lastFailureAt = Date()
				if attemptCount >= maxAttempts {
					didExhaustRetries = true
					cancelScheduledWork()
					log.notice("requestGeometryUpdate landscape exhausted after \(maxAttempts, privacy: .public) attempts")
					NotificationCenter.default.post(name: .deviceFoldStateDidChange, object: nil)
				} else {
					scheduleRetry()
				}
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
	private static func cancelScheduledWork() {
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
			if attemptCount >= maxAttempts {
				didExhaustRetries = true
				cancelScheduledWork()
				NotificationCenter.default.post(name: .deviceFoldStateDidChange, object: nil)
			} else {
				scheduleRetry()
			}
		}
	}
}
