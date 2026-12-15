import UIKit

/// Asks iOS for landscape while streaming on iPhone. Portrait play is not supported.
enum StreamLandscapeRequest {
	private static let maxAttempts = 4
	private static let retryDelay: TimeInterval = 1.0
	private static let inFlightTimeout: TimeInterval = 2.5

	@MainActor private static var inFlight = false
	@MainActor private static var awaitingRetry = false
	@MainActor private static var attemptCount = 0
	@MainActor private static var hingeWasClosed = false
	@MainActor private static var retryTask: Task<Void, Never>?
	@MainActor private static var watchdogTask: Task<Void, Never>?
	@MainActor private static var lastLoggedOrientationRaw: Int?

	/// Auto-rotate gave up; UI shows a short fallback instead of spinning forever.
	@MainActor private(set) static var didExhaustRetries = false

	@MainActor
	static func reset() {
		lastLoggedOrientationRaw = nil
		clearState(exhausted: false)
	}

	/// Fresh attempts only when the hinge enters or leaves `.closed`.
	@MainActor
	static func noteHingeState() {
		let closed = DeviceLayout.isHingeClosed
		guard closed != hingeWasClosed else { return }
		hingeWasClosed = closed
		lastLoggedOrientationRaw = nil
		clearState(exhausted: false)
	}

	@MainActor
	static func noteStreamGeometry(scene: UIWindowScene) {
		if let orientation = DeviceLayout.interfaceOrientation(in: scene),
			lastLoggedOrientationRaw != orientation.rawValue
		{
			lastLoggedOrientationRaw = orientation.rawValue
			log.notice(
				"Interface orientation geometry \(orientation.rawValue, privacy: .public)"
			)
		}
		if DeviceLayout.isLandscape(in: scene) {
			clearState(exhausted: false)
		}
	}

	@MainActor
	static func maybeRequestLandscape(
		scene: UIWindowScene?,
		needsLandscape: Bool,
		menuOpen: Bool
	) {
		if !needsLandscape {
			clearState(exhausted: false)
			return
		}
		if menuOpen {
			inFlight = false
			awaitingRetry = false
			cancelScheduledWork()
			return
		}
		guard !didExhaustRetries, !inFlight, !awaitingRetry else { return }
		guard let scene else { return }
		guard #available(iOS 16.0, *) else { return }
		if DeviceLayout.isLandscape(in: scene) {
			clearState(exhausted: false)
			return
		}

		attemptCount += 1
		guard attemptCount <= maxAttempts else {
			markExhausted()
			return
		}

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
				handleAttemptFailed()
			}
		}
		scheduleWatchdog()
	}

	@MainActor
	private static func handleAttemptFailed() {
		if attemptCount >= maxAttempts {
			markExhausted()
			return
		}
		awaitingRetry = true
		retryTask?.cancel()
		retryTask = Task { @MainActor in
			try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
			guard !Task.isCancelled else { return }
			awaitingRetry = false
			NotificationCenter.default.post(name: .deviceFoldStateDidChange, object: nil)
		}
	}

	@MainActor
	private static func scheduleWatchdog() {
		watchdogTask?.cancel()
		watchdogTask = Task { @MainActor in
			try? await Task.sleep(nanoseconds: UInt64(inFlightTimeout * 1_000_000_000))
			guard !Task.isCancelled, inFlight else { return }
			inFlight = false
			log.notice("requestGeometryUpdate landscape watchdog timeout")
			handleAttemptFailed()
		}
	}

	@MainActor
	private static func markExhausted() {
		didExhaustRetries = true
		inFlight = false
		awaitingRetry = false
		cancelScheduledWork()
		log.notice("requestGeometryUpdate landscape exhausted after \(maxAttempts, privacy: .public) attempts")
		NotificationCenter.default.post(name: .deviceFoldStateDidChange, object: nil)
	}

	@MainActor
	private static func clearState(exhausted: Bool) {
		inFlight = false
		awaitingRetry = false
		attemptCount = 0
		didExhaustRetries = exhausted
		cancelScheduledWork()
	}

	@MainActor
	private static func cancelScheduledWork() {
		retryTask?.cancel()
		retryTask = nil
		watchdogTask?.cancel()
		watchdogTask = nil
	}
}
