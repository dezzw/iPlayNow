import UIKit

/// Landscape geometry requests for outer-display streaming when pause-when-folded is off (Duo, hinge `.closed` only).
enum OuterDisplayOrientation {
	@MainActor private static var inFlight = false
	@MainActor private static var attemptedWhileClosed = false
	@MainActor private static var hingeWasClosed = false

	@MainActor
	static func noteHingeOrGeometryChanged() {
		let closed = DeviceLayout.isHingeClosed
		if closed, !hingeWasClosed {
			attemptedWhileClosed = false
			inFlight = false
		}
		if !closed {
			attemptedWhileClosed = false
			inFlight = false
		}
		hingeWasClosed = closed
	}

	@MainActor
	static func noteStreamGeometry(scene: UIWindowScene) {
		logInterfaceOrientation(scene, context: "geometry")
		guard #available(iOS 26.0, *) else { return }
		if scene.effectiveGeometry.interfaceOrientation.isLandscape {
			inFlight = false
			attemptedWhileClosed = false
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

	@MainActor
	static func maybeRequestLandscape(
		scene: UIWindowScene?,
		pauseWhenFolded: Bool,
		portraitBlocksPlay: Bool,
		menuOpen: Bool,
		streaming: Bool
	) {
		guard streaming, !pauseWhenFolded, DeviceLayout.isHingeClosed, !menuOpen, portraitBlocksPlay else {
			return
		}
		guard let scene else { return }
		guard #available(iOS 16.0, *) else { return }

		if #available(iOS 26.0, *) {
			let current = scene.effectiveGeometry.interfaceOrientation
			if current.isLandscape {
				inFlight = false
				attemptedWhileClosed = false
				return
			}
		}
		guard !inFlight, !attemptedWhileClosed else { return }

		inFlight = true
		attemptedWhileClosed = true
		log.notice("requestGeometryUpdate outer landscape attempt")
		scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { error in
			DispatchQueue.main.async {
				inFlight = false
				if let error {
					let ns = error as NSError
					log.notice(
						"requestGeometryUpdate outer landscape error domain \(ns.domain, privacy: .public) code \(ns.code, privacy: .public)"
					)
				}
			}
		}
	}
}