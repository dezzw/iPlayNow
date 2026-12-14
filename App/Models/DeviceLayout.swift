import SwiftUI
import UIKit

/// Foldable inner vs outer display on iPhone Duo (iOS 27.1+), via public hinge APIs.
/// On earlier OS releases this type does not treat the device as foldable, so streaming
/// is never paused for fold state alone.
enum DeviceLayout {
	static let isPad = UIDevice.current.userInterfaceIdiom == .pad
	/// What to call this device in messages: "phone" or "iPad"
	static var deviceNoun: String { isPad ? "iPad" : "phone" }

	@MainActor
	private static var lastHingeContext: DeviceHingeContext?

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

	/// Called from the root view's `onHingeChange` when a hinge is present (iOS 27.1+).
	@MainActor
	static func updateHingeContext(_ context: DeviceHingeContext) {
		lastHingeContext = context
		let status = context.hinge.map { String(describing: $0.status) } ?? "none"
		log.notice("Hinge context updated, status \(status, privacy: .public), foldable \(isFoldable, privacy: .public), inner \(isInnerScreen(in: currentScene()), privacy: .public)")
	}

	/// A phone that currently reports a device hinge (foldable hardware).
	@MainActor
	static var isFoldable: Bool {
		guard !isPad else { return false }
		if #available(iOS 27.1, *) {
			return lastHingeContext?.hinge != nil
		}
		return false
	}

	@MainActor
	static func displayScale(in scene: UIWindowScene? = nil) -> CGFloat {
		let scene = scene ?? currentScene()
		return scene?.traitCollection.displayScale ?? UITraitCollection.current.displayScale
	}

	/// True on a foldable with the inner display fully open (streaming surface).
	@MainActor
	static func isInnerScreen(in scene: UIWindowScene? = nil) -> Bool {
		guard !isPad else { return true }
		if #available(iOS 27.1, *) {
			guard let hinge = lastHingeContext?.hinge else { return true }
			return hinge.status == .fullyOpen
		}
		return true
	}

	@MainActor
	static func isInnerScreen(_ size: CGSize) -> Bool {
		isInnerScreen(in: currentScene())
	}

	/// True on a foldable that is not fully open (outer or partially folded).
	@MainActor
	static func isFolded(_ size: CGSize) -> Bool {
		guard isFoldable else { return false }
		return !isInnerScreen(in: currentScene())
	}

	@MainActor
	static func noteWindowSize(_ size: CGSize, scene: UIWindowScene? = nil) {
		let scene = scene ?? currentScene()
		log.notice(
			"Window \(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)pt, " +
				"scale \(displayScale(in: scene), privacy: .public), " +
				"foldable \(isFoldable, privacy: .public), inner screen \(isInnerScreen(in: scene), privacy: .public)"
		)
	}

	/// Hinge status string for diagnostics, or nil when hinge APIs are unavailable.
	@MainActor
	static var hingeStatusDescription: String? {
		if #available(iOS 27.1, *) {
			guard let hinge = lastHingeContext?.hinge else { return "unavailable" }
			switch hinge.status {
			case .closed: return "closed"
			case .fullyOpen: return "fullyOpen"
			case .partiallyOpen: return "partiallyOpen"
			@unknown default: return "unknown"
			}
		}
		return nil
	}
}