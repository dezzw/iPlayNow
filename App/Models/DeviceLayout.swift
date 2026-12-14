import UIKit

/// Works out whether we're on a foldable, and which of its screens we're on.
///
/// On iPhone Duo the scene migrates between displays: the outer panel uses
/// `UIScreen.main`, while the inner panel is a separate `UIScreen` instance.
/// Size classes follow the same split (outer compact width, inner regular
/// width). Sizes are read from the window scene's effective geometry or the
/// SwiftUI layout size, not from model identifiers or fixed pixel thresholds.
///
/// iPads are never foldables, even though the bigger ones have screens as wide
/// as the Duo's inner one. Their windows can be any size (Split View, Stage
/// Manager), so a small window mustn't read as "folded".
enum DeviceLayout {
	static let isPad = UIDevice.current.userInterfaceIdiom == .pad
	/// What to call this device in messages: "phone" or "iPad"
	static var deviceNoun: String { isPad ? "iPad" : "phone" }

	private static let seenInnerScreenKey = "seenFoldableInnerScreen"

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

	/// A phone whose scene has ever been on a non-main screen, or has multiple
	/// connected screens (iPhone Duo with the inner panel lit).
	@MainActor
	static var isFoldable: Bool {
		guard !isPad else { return false }
		if UserDefaults.standard.bool(forKey: seenInnerScreenKey) { return true }
		if UIScreen.screens.count > 1 { return true }
		if let scene = currentScene(), scene.screen !== UIScreen.main { return true }
		return false
	}

	@MainActor
	static func displayScale(in scene: UIWindowScene? = nil) -> CGFloat {
		let scene = scene ?? currentScene()
		return scene?.traitCollection.displayScale ?? UITraitCollection.current.displayScale
	}

	/// True when the active scene is showing on the foldable's large inner panel.
	@MainActor
	static func isInnerScreen(in scene: UIWindowScene? = nil) -> Bool {
		guard !isPad, let scene = scene ?? currentScene() else { return false }
		return scene.screen !== UIScreen.main
	}

	/// Legacy entry point: layout `size` is only used for logging; screen identity
	/// comes from the window scene.
	@MainActor
	static func isInnerScreen(_ size: CGSize) -> Bool {
		isInnerScreen(in: currentScene())
	}

	/// True on a foldable that's currently showing on its outer screen.
	@MainActor
	static func isFolded(_ size: CGSize) -> Bool {
		isFoldable && !isInnerScreen(in: currentScene())
	}

	@MainActor
	static func noteWindowSize(_ size: CGSize, scene: UIWindowScene? = nil) {
		let scene = scene ?? currentScene()
		let inner = isInnerScreen(in: scene)
		let onMain = scene.map { $0.screen === UIScreen.main } ?? true
		log.notice(
			"Window \(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)pt, " +
				"scale \(displayScale(in: scene), privacy: .public), main screen \(onMain, privacy: .public), " +
				"foldable \(isFoldable, privacy: .public), inner screen \(inner, privacy: .public)"
		)
		if inner, !isPad {
			UserDefaults.standard.set(true, forKey: seenInnerScreenKey)
		}
	}
}