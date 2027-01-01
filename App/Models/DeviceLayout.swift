import SwiftUI
import UIKit

/// Foldable inner vs outer display on iPhone Duo (iOS 27.1+), via public hinge APIs.
/// On earlier OS releases this type does not treat the device as foldable, so streaming
/// is never paused for fold state alone.
enum DeviceLayout {
	enum HingeSource: Hashable {
		case appRoot
		case stream
	}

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
	@MainActor private static var lastReportedWindowSize: CGSize = .zero
	@MainActor private static var lastWindowLogHingeState: String?
	/// Dedupes identical Window diagnostic lines across GeometryReader / geometry callbacks.
	@MainActor private static var lastWindowLogSignature: String?
	/// Per-source hinge payloads (values are `DeviceHingeContext` on iOS 27.1+).
	@MainActor private static var hingeContexts: [HingeSource: Any] = [:]
	/// Active stream presentation; stream hinge updates must match this id.
	@MainActor private static var activeStreamHingeSession: UUID?
	/// Type-erased latest merged `DeviceHingeContext` for diagnostics (stream preferred).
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

	/// Merged hinge update from app root or stream UI (iOS 27.1+).
	@available(iOS 27.1, *)
	@MainActor
	static func updateHingeContext(_ context: DeviceHingeContext, from source: HingeSource, streamSession: UUID? = nil) {
		if source == .stream, streamSession != activeStreamHingeSession { return }
		let wasPartiallyOpen = isHingePartiallyOpen
		hingeContexts[source] = context
		storedHingeContext = hingeContexts[.stream] ?? hingeContexts[.appRoot]

		let previousDerived = hingeFoldState
		hingeFoldState = derivedFoldState()
		let derivedChanged = hingeFoldState != previousDerived
		let hingeLogState = windowLogHingeState()
		let hingeLogChanged = hingeLogState != lastWindowLogHingeState
		if derivedChanged {
			let status = (storedHingeContext as? DeviceHingeContext)?.hinge.map { String(describing: $0.status) } ?? "none"
			log.notice(
				"Hinge fold state \(String(describing: hingeFoldState), privacy: .public) (status \(status, privacy: .public), source \(String(describing: source), privacy: .public))"
			)
			AppDelegate.hingeOrGeometryChanged()
		}
		if derivedChanged || hingeLogChanged {
			emitWindowLogIfPossible()
		}
		// Flat ↔ half-fold stays `.inner`, so it does not post `.deviceFoldStateDidChange`.
		if isHingePartiallyOpen != wasPartiallyOpen {
			NotificationCenter.default.post(name: .deviceHingeStatusDidChange, object: nil)
		}
	}

	@available(iOS 27.1, *)
	@MainActor
	static func beginStreamHingeSession(_ session: UUID) {
		activeStreamHingeSession = session
		hingeContexts.removeValue(forKey: .stream)
		storedHingeContext = hingeContexts[.stream] ?? hingeContexts[.appRoot]
	}

	@available(iOS 27.1, *)
	@MainActor
	static func endStreamHingeSession(_ session: UUID) {
		guard activeStreamHingeSession == session else { return }
		activeStreamHingeSession = nil
		removeHingeSource(.stream)
	}

	@available(iOS 27.1, *)
	@MainActor
	private static func removeHingeSource(_ source: HingeSource) {
		guard hingeContexts[source] != nil else { return }
		let wasPartiallyOpen = isHingePartiallyOpen
		hingeContexts.removeValue(forKey: source)
		storedHingeContext = hingeContexts[.stream] ?? hingeContexts[.appRoot]
		let previousDerived = hingeFoldState
		hingeFoldState = derivedFoldState()
		let derivedChanged = hingeFoldState != previousDerived
		let hingeLogChanged = windowLogHingeState() != lastWindowLogHingeState
		if derivedChanged {
			AppDelegate.hingeOrGeometryChanged()
		}
		if derivedChanged || hingeLogChanged {
			emitWindowLogIfPossible()
		}
		if isHingePartiallyOpen != wasPartiallyOpen {
			NotificationCenter.default.post(name: .deviceHingeStatusDidChange, object: nil)
		}
	}

	@available(iOS 27.1, *)
	@MainActor
	private static func hingeContext(for source: HingeSource) -> DeviceHingeContext? {
		hingeContexts[source] as? DeviceHingeContext
	}

	@available(iOS 27.1, *)
	@MainActor
	private static func derivedFoldState() -> HingeFoldState {
		guard !hingeContexts.isEmpty else { return .unknown }
		guard let hinge = hingeContext(for: .stream)?.hinge ?? hingeContext(for: .appRoot)?.hinge else {
			return .notFoldable
		}
		switch hinge.status {
		case .closed:
			return .closed
		case .fullyOpen, .partiallyOpen:
			return .inner
		default:
			return .inner
		}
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

	/// Maximum refresh rate for the stream window when active, otherwise the foreground scene, then `UIScreen.main`.
	@MainActor
	static func activeScreenMaximumFramesPerSecond() -> Int {
		let streamScreen = AppDelegate.streamOrientationLockHost?.lockHost.viewIfLoaded?.window?.screen
		let sceneScreen = streamScreen ?? currentScene()?.screen
		return sceneScreen?.maximumFramesPerSecond ?? UIScreen.main.maximumFramesPerSecond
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
	static var isHingeClosed: Bool {
		guard !isPad else { return false }
		if #available(iOS 27.1, *) {
			return hingeFoldState == .closed
		}
		return false
	}

	/// True only for a confirmed `.partiallyOpen` hinge (half fold). Closed and fully open are false.
	@MainActor
	static var isHingePartiallyOpen: Bool {
		guard !isPad else { return false }
		if #available(iOS 27.1, *) {
			guard let hinge = (storedHingeContext as? DeviceHingeContext)?.hinge else { return false }
			switch hinge.status {
			case .partiallyOpen: return true
			default: return false
			}
		}
		return false
	}

	/// Interface orientation for the stream / foreground scene (iOS 26+ uses effective geometry).
	@MainActor
	static func interfaceOrientation(in scene: UIWindowScene? = nil) -> UIInterfaceOrientation? {
		guard let scene = scene ?? AppDelegate.orientationWindowScene() ?? currentScene() else { return nil }
		if #available(iOS 26.0, *) {
			return scene.effectiveGeometry.interfaceOrientation
		}
		return scene.interfaceOrientation
	}

	@MainActor
	static func isLandscape(in scene: UIWindowScene? = nil) -> Bool {
		interfaceOrientation(in: scene)?.isLandscape == true
	}

	/// Cover display can report portrait bounds while interface orientation is already landscape.
	@MainActor
	static func layoutSizeMatchingOrientation(_ size: CGSize, landscape: Bool) -> CGSize {
		guard isHingeClosed, landscape, size.width > 0, size.height > size.width else { return size }
		return CGSize(width: size.height, height: size.width)
	}

	/// Horizontal padding for stream controls / overlays.
	/// - Inner: `max(left, right)` so Duo's vertical bar stays clear on both sides.
	/// - Outer: ignore the landscape cutout / status safe area. Streaming already hides
	///   system overlays; virtual controls keep their own ~10pt edge margin, so the
	///   reported ~84pt side inset only pulls clusters inward.
	@MainActor
	static func streamHorizontalSafeInsets(left: CGFloat, right: CGFloat) -> (left: CGFloat, right: CGFloat) {
		if isHingeClosed {
			return (0, 0)
		}
		let side = max(left, right)
		return (side, side)
	}

	/// Textual hinge state for the Window diagnostics line (`closed` / `partiallyOpen` / `fullyOpen` / `unknown`).
	@MainActor
	static func windowLogHingeState() -> String {
		if #available(iOS 27.1, *) {
			guard !hingeContexts.isEmpty else { return "unknown" }
			guard let hinge = (storedHingeContext as? DeviceHingeContext)?.hinge else { return "unknown" }
			switch hinge.status {
			case .closed: return "closed"
			case .fullyOpen: return "fullyOpen"
			case .partiallyOpen: return "partiallyOpen"
			default: return "unknown"
			}
		}
		return "unknown"
	}

	@MainActor
	static func noteWindowSize(_ size: CGSize, scene: UIWindowScene? = nil) {
		guard size.width > 0, size.height > 0 else { return }
		lastReportedWindowSize = size
		emitWindowLog(size: size, scene: scene)
	}

	@MainActor
	private static func emitWindowLogIfPossible(scene: UIWindowScene? = nil) {
		let size = lastReportedWindowSize
		guard size.width > 0, size.height > 0 else { return }
		emitWindowLog(size: size, scene: scene)
	}

	@MainActor
	private static func layoutLoggingScene(_ scene: UIWindowScene?) -> UIWindowScene? {
		scene ?? AppDelegate.orientationWindowScene() ?? currentScene()
	}

	@MainActor
	private static func layoutLoggingWindow(scene: UIWindowScene?) -> UIWindow? {
		if let streamWindow = AppDelegate.streamOrientationLockHost?.lockHost.viewIfLoaded?.window {
			return streamWindow
		}
		return layoutLoggingScene(scene)?.keyWindow
	}

	@MainActor
	private static func emitWindowLog(size: CGSize, scene: UIWindowScene?) {
		let scene = layoutLoggingScene(scene)
		let hinge = windowLogHingeState()
		lastWindowLogHingeState = hinge
		let safeAreaFragment: String
		if let window = layoutLoggingWindow(scene: scene) {
			let insets = window.safeAreaInsets
			safeAreaFragment =
				"safeArea top \(Int(insets.top)) left \(Int(insets.left)) bottom \(Int(insets.bottom)) right \(Int(insets.right))"
		} else {
			safeAreaFragment = "safeArea n/a"
		}
		let scale = displayScale(in: scene)
		let signature =
			"\(Int(size.width))x\(Int(size.height))|\(hinge)|\(scale)|\(isFoldable)|\(isHingeClosed)|\(safeAreaFragment)"
		guard signature != lastWindowLogSignature else { return }
		lastWindowLogSignature = signature
		log.notice(
			"Window \(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)pt, hinge \(hinge, privacy: .public), scale \(scale, privacy: .public), foldable \(isFoldable, privacy: .public), hingeClosed \(isHingeClosed, privacy: .public), \(safeAreaFragment, privacy: .public)"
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
				guard let hinge = (storedHingeContext as? DeviceHingeContext)?.hinge else { return "inner" }
				switch hinge.status {
				case .fullyOpen: return "fullyOpen"
				case .partiallyOpen: return "partiallyOpen"
				default: return "inner"
				}
			}
		}
		return nil
	}
}