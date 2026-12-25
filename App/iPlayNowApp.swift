import SwiftUI
import os

let logSubsystem = Bundle.main.bundleIdentifier ?? "iplaynow"
let log = AppLog(subsystem: logSubsystem, category: "app")

extension Notification.Name {
	/// Posted when the stream should refresh controller motion from the window scene orientation.
	static let sceneInterfaceOrientationDidChange = Notification.Name("iplaynow.sceneInterfaceOrientationDidChange")
	/// Posted when hinge fold state or window geometry relevant to streaming changes.
	static let deviceFoldStateDidChange = Notification.Name("iplaynow.deviceFoldStateDidChange")
	/// Posted when `DeviceLayout.isHingePartiallyOpen` changes. Half-fold layout listens.
	/// This does not request landscape.
	static let deviceHingeStatusDidChange = Notification.Name("iplaynow.deviceHingeStatusDidChange")
	/// Posted when an automatic landscape request fails (or its UI state must refresh).
	static let streamLandscapeRequestDidChange = Notification.Name("iplaynow.streamLandscapeRequestDidChange")
	/// Stream UI requested dismissal (UIKit modal presenter).
	static let streamSessionEndRequested = Notification.Name("iplaynow.streamSessionEndRequested")
}

@main
struct iPlayNowApp: App {
	@UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
	@State private var accounts = GFNAccountStore()
	@State private var settings = SettingsStore()
	@State private var gameSettings = GameSettingsStore()
	@State private var bitrateMemory = BitrateMemory()

	var body: some Scene {
		WindowGroup {
			RootView()
				.environment(accounts)
				.environment(settings)
				.environment(gameSettings)
				.environment(bitrateMemory)
				.preferredColorScheme(.dark)
				.background {
					GeometryReader { geo in
						Color.clear
							.onAppear { AppDelegate.windowSizeChanged(geo.size) }
							.onChange(of: geo.size) { _, size in AppDelegate.windowSizeChanged(size) }
					}
					.ignoresSafeArea()
				}
				.modifier(RootHingeTrackingModifier())
		}
	}
}

/// Tracks hinge context for fold detection on iOS 27.1+.
private struct RootHingeTrackingModifier: ViewModifier {
	func body(content: Content) -> some View {
		if #available(iOS 27.1, *) {
			content.onHingeChange { _, context in
				DeviceLayout.updateHingeContext(context, from: .appRoot)
			}
		} else {
			content
		}
	}
}

/// Sign-in until there's an account, then the library
private struct RootView: View {
	@Environment(GFNAccountStore.self) private var accounts

	var body: some View {
		if accounts.account == nil {
			SignInView()
		} else {
			LibraryView()
		}
	}
}

/// Orientation is left to iOS: Info.plist allows portrait and both landscapes on
/// every screen, which is what lets unfolding the Duo land the right way round.
///
/// The one addition: while a stream is landscape it's locked there with
/// `prefersInterfaceOrientationLocked` (iOS 26+), so tilting the phone can't flip
/// it to portrait. The lock lets go while the phone is turned to the other
/// landscape, so iOS can flip the stream over, then locks again.
final class AppDelegate: NSObject, UIApplicationDelegate {
	private static var streaming = false
	/// Read by `OrientationLockHostingController` while streaming.
	static var lockOrientation = false
	/// Presented stream container that forwards `childForInterfaceOrientationLock`.
	weak static var streamOrientationLockHost: StreamOrientationLockContainerController?

	static func registerStreamOrientationLockHost(_ host: StreamOrientationLockContainerController?) {
		streamOrientationLockHost = host
	}

	/// The stream modal's window scene when the host is up; otherwise the foreground scene.
	@MainActor
	static func orientationWindowScene() -> UIWindowScene? {
		if let scene = streamOrientationLockHost?.lockHost.viewIfLoaded?.window?.windowScene {
			return scene
		}
		return DeviceLayout.currentScene()
	}

	func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
		UIDevice.current.beginGeneratingDeviceOrientationNotifications()
		NotificationCenter.default.addObserver(
			forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
		) { _ in
			Self.deviceOrientationChanged()
		}
		NotificationCenter.default.addObserver(
			forName: .deviceHingeStatusDidChange, object: nil, queue: .main
		) { _ in
			Self.updateLock()
		}
		return true
	}

	func application(
		_ application: UIApplication,
		configurationForConnecting connectingSceneSession: UISceneSession,
		options: UIScene.ConnectionOptions
	) -> UISceneConfiguration {
		let configuration = connectingSceneSession.configuration
		configuration.delegateClass = AppSceneDelegate.self
		return configuration
	}

	private static func updateLock() {
		guard #available(iOS 26.0, *),
			let scene = orientationWindowScene()
		else { return }
		let current = scene.effectiveGeometry.interfaceOrientation
		let innerScreen = DeviceLayout.isInnerScreen(in: scene)
		let target = landscapeTarget(for: UIDevice.current.orientation, innerScreen: innerScreen)
		// Unlock only while the body is rotating toward the other landscape; otherwise keep locked.
		// A half-open inner hinge may be held in portrait, where the crease runs across the screen.
		let halfFoldPortrait = innerScreen && DeviceLayout.isHingePartiallyOpen
		let lock = streaming && current.isLandscape && (target == nil || target == current) && !halfFoldPortrait

		let changed = lock != lockOrientation
		lockOrientation = lock
		if changed {
			log.notice(
				"Orientation lock preference \(lock, privacy: .public) (streaming \(streaming, privacy: .public), \(String(describing: current), privacy: .public))"
			)
		}
		notifyOrientationLockHosts()
	}

	/// Re-assert the preference after the stream modal is on screen (system may have queried too early).
	@available(iOS 26, *)
	static func refreshOrientationLockPreference() {
		updateLock()
	}

	@available(iOS 26, *)
	private static func notifyOrientationLockHosts() {
		streamOrientationLockHost?.setNeedsUpdateOfPrefersInterfaceOrientationLocked()
		streamOrientationLockHost?.lockHost.setNeedsUpdateOfPrefersInterfaceOrientationLocked()
		var controller: UIViewController? = streamOrientationLockHost
			?? orientationWindowScene()?.keyWindow?.rootViewController
		while let current = controller {
			current.setNeedsUpdateOfPrefersInterfaceOrientationLocked()
			controller = current.presentedViewController
		}
	}

	/// The landscape orientation for how the phone is held, or nil if it's held
	/// portrait (or flat). UIDevice orientation is relative to the phone's body,
	/// and the Duo's inner screen is mounted sideways in it, so an upright body
	/// there means the inner screen is landscape-left (confirmed on device).
	private static func landscapeTarget(for device: UIDeviceOrientation, innerScreen: Bool) -> UIInterfaceOrientation? {
		if DeviceLayout.isFoldable && innerScreen {
			switch device {
			case .portrait: return .landscapeLeft
			case .portraitUpsideDown: return .landscapeRight
			default: return nil
			}
		}
		switch device {
		case .landscapeLeft: return .landscapeRight
		case .landscapeRight: return .landscapeLeft
		default: return nil
		}
	}

	private static func deviceOrientationChanged() {
		updateLock()
	}

	static func setStreaming(_ value: Bool) {
		streaming = value
		updateLock()
	}

	static func windowSizeChanged(_ size: CGSize) {
		guard size.width > 0, size.height > 0 else { return }
		DeviceLayout.noteWindowSize(size, scene: orientationWindowScene())
		hingeOrGeometryChanged()
	}

	static func hingeOrGeometryChanged() {
		StreamLandscapeRequest.noteHingeState()
		updateLock()
		NotificationCenter.default.post(name: .deviceFoldStateDidChange, object: nil)
	}

	static func effectiveGeometryChanged(_ scene: UIWindowScene) {
		guard #available(iOS 26.0, *) else { return }
		// Orientation can change without a size change (outer cover). Don't require keyWindow.
		let window = scene.keyWindow ?? scene.windows.first
		if let size = window?.bounds.size, size.width > 0, size.height > 0 {
			DeviceLayout.noteWindowSize(size, scene: scene)
		}
		StreamLandscapeRequest.noteStreamGeometry(scene: scene)
		// StreamView already refreshes via deviceFoldStateDidChange. Pre-26 uses
		// StreamSceneOrientationBridge → sceneInterfaceOrientationDidChange.
		hingeOrGeometryChanged()
	}
}

/// Geometry updates once per fold, unfold, and interface-orientation change (iOS 26+).
final class AppSceneDelegate: NSObject, UIWindowSceneDelegate {
	@available(iOS 26, *)
	func windowScene(
		_ windowScene: UIWindowScene,
		didUpdateEffectiveGeometry _: UIWindowScene.Geometry
	) {
		AppDelegate.effectiveGeometryChanged(windowScene)
	}
}