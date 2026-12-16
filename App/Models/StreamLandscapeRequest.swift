import UIKit

/// Asks iOS for landscape while streaming on iPhone. Portrait play is not supported.
/// One request per portrait stretch: success is `effectiveGeometry` / landscape clear;
/// any error shows the fallback immediately (no delayed retries or watchdog).
enum StreamLandscapeRequest {
	@MainActor private static var inFlight = false
	@MainActor private static var requestGeneration = 0
	@MainActor private static var hingeWasClosed = false
	@MainActor private static var lastLoggedOrientationRaw: Int?

	/// Auto-rotate failed; UI shows Cancel/Quit instead of waiting.
	@MainActor private(set) static var didFail = false

	@MainActor
	static func reset() {
		lastLoggedOrientationRaw = nil
		clearState(failed: false)
	}

	/// Fresh attempt window when the hinge enters or leaves `.closed`.
	@MainActor
	static func noteHingeState() {
		let closed = DeviceLayout.isHingeClosed
		guard closed != hingeWasClosed else { return }
		hingeWasClosed = closed
		lastLoggedOrientationRaw = nil
		clearState(failed: false)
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
			clearState(failed: false)
		}
	}

	@MainActor
	static func maybeRequestLandscape(
		scene: UIWindowScene?,
		needsLandscape: Bool,
		menuOpen: Bool
	) {
		if !needsLandscape {
			clearState(failed: false)
			return
		}
		if menuOpen {
			invalidateInFlight()
			return
		}
		guard !didFail, !inFlight else { return }
		guard let scene else { return }
		guard #available(iOS 16.0, *) else { return }
		if DeviceLayout.isLandscape(in: scene) {
			clearState(failed: false)
			return
		}

		inFlight = true
		requestGeneration += 1
		let token = requestGeneration
		log.notice("requestGeometryUpdate landscape")
		scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { error in
			Task { @MainActor in
				guard token == requestGeneration else { return }
				inFlight = false
				let ns = error as NSError
				log.notice(
					"requestGeometryUpdate landscape error domain \(ns.domain, privacy: .public) code \(ns.code, privacy: .public)"
				)
				didFail = true
				NotificationCenter.default.post(name: .streamLandscapeRequestDidChange, object: nil)
			}
		}
	}

	@MainActor
	private static func invalidateInFlight() {
		guard inFlight else { return }
		requestGeneration += 1
		inFlight = false
	}

	@MainActor
	private static func clearState(failed: Bool) {
		requestGeneration += 1
		inFlight = false
		didFail = failed
	}
}
