import SwiftUI
import UIKit

/// Foldable inner vs outer display on iPhone Duo (iOS 27.1+), via public hinge APIs.
/// On earlier OS releases this type does not treat the device as foldable, so streaming
/// is never paused for fold state alone.
enum DeviceLayout {
	static let isPad = UIDevice.current.userInterfaceIdiom == .pad
	/// What to call this device in messages: "phone" or "iPad"
	static var deviceNoun: String { isPad ? "iPad" : "phone" }

	private enum HingeFoldState: Equatable {
		case unknown
		case notFoldable
		case closed
		case inner
	}

	@MainActor private static var hingeFoldState: HingeFoldState = .unknown
	/// True after any callback reported a non-nil hinge (ignore later nil from off-window roots).
	@MainActor private static var hasSeenDeviceHinge = false
	/// Type-erased `DeviceHingeContext` (iOS 27.1+ only).
	@MainActor private static var storedHingeContext: Any?

	static let modelIdentifier: String = {
		var info = utsname()
		uname(&info)
		return withUnsafeBytes(of: &info.machine) { raw in
			String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
		}
	}()

	@MainActor
	static func currentScene() -> UIWindowScene? {
		UIApplication.shared.connectedScenes
			.compactMap { $0 as? UIWindowScene }
			.first { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
			?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
	}

	/// Called from the root view's `onHingeChange` (iOS 27.1+).
	@available(iOS 27.1, *)
	@MainActor
	static func updateHingeContext(_ context: DeviceHingeContext) {
		storedHingeContext = context

		guard let hinge = context.hinge else {
			// Off-window roots after .fullScreen present may report nil; keep last fold state.
			if hasSeenDeviceHinge { return }
			guard hingeFoldState != .notFoldable else { return }
			hingeFoldState = .notFoldable
			log.notice("Hinge context: no device hinge")
			AppDelegate.hingeOrGeometryChanged()
			return
		}

		hasSeenDeviceHinge = true
		let nextState: HingeFoldState
		switch hinge.status {
		case .closed:
			nextState = .closed
		case .fullyOpen, .partiallyOpen:
			nextState = .inner
		default:
			nextState = .inner
		}
		guard nextState != hingeFoldState else { return }
		hingeFoldState = nextState
		let status = String(describing: hinge.status)
		log.notice(
			"Hinge context updated, status \(status, privacy: .public), foldable \(isFoldable, privacy: .public), " +
				"folded \(isFolded(.zero), privacy: .public)"
		)
		AppDelegate.hingeOrGeometryChanged()
	}

	/// A phone with a hinge reported (closed or inner pose).
	@MainActor
	static var isFoldable: Bool {
		guard !isPad else { return false }
		if #available(iOS 27.1, *) {
			switch hingeFoldState {
			case .closed, .inner: return true
			case .unknown, .notFoldable: return false
			}
		}
		return false
	}

	@MainActor
	static func displayScale(in scene: UIWindowScene? = nil) -> CGFloat {
		let scene = scene ?? currentScene()
		return scene?.traitCollection.displayScale ?? UITraitCollection.current.displayScale
	}

	/// True when streaming on the inner display (fully or partially open).
	@MainActor
	static func isInnerScreen(in scene: UIWindowScene? = nil) -> Bool {
		guard !isPad else { return true }
		if #available(iOS 27.1, *) {
			return hingeFoldState == .inner
		}
		return true
	}

	/// True only after a confirmed `.closed` hinge status (outer display).
	@MainActor
	static func isFolded(_ size: CGSize) -> Bool {
		guard !isPad else { return false }
		if #available(iOS 27.1, *) {
			return hingeFoldState == .closed
		}
		return false
	}

	@MainActor
	static func noteWindowSize(_ size: CGSize, scene: UIWindowScene? = nil) {
		let scene = scene ?? currentScene()
		log.notice(
			"Window \(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)pt, " +
				"scale \(displayScale(in: scene), privacy: .public), " +
				"foldable \(isFoldable, privacy: .public), folded \(isFolded(size), privacy: .public)"
		)
	}

	/// Hinge status string for diagnostics, or nil when hinge APIs are unavailable.
	@MainActor
	static var hingeStatusDescription: String? {
		if #available(iOS 27.1, *) {
			switch hingeFoldState {
			case .unknown: return "unknown"
			case .notFoldable: return "unavailable"
			case .closed: return "closed"
			case .inner:
				guard let hinge = storedHingeContext as? DeviceHingeContext, let status = hinge.hinge?.status else {
					return "inner"
				}
				switch status {
				case .fullyOpen: return "fullyOpen"
				case .partiallyOpen: return "partiallyOpen"
				default: return "inner"
				}
			}
		}
		return nil
	}
}