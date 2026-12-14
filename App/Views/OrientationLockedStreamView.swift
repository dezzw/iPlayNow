import SwiftUI

/// Hosts `StreamView` in a `UIHostingController` that overrides
/// `prefersInterfaceOrientationLocked`, which SwiftUI's default hosting
/// controller does not expose.
final class OrientationLockHostingController<Content: View>: UIHostingController<Content> {
	override var prefersInterfaceOrientationLocked: Bool {
		AppDelegate.lockOrientation
	}
}

struct OrientationLockedStreamView: UIViewControllerRepresentable {
	let game: GFNGame
	let variant: GFNGameVariant

	@Environment(GFNAccountStore.self) private var accounts
	@Environment(SettingsStore.self) private var settings
	@Environment(GameSettingsStore.self) private var gameSettings
	@Environment(BitrateMemory.self) private var bitrateMemory

	func makeUIViewController(context: Context) -> OrientationLockHostingController<AnyView> {
		OrientationLockHostingController(rootView: AnyView(streamContent))
	}

	func updateUIViewController(_ uiViewController: OrientationLockHostingController<AnyView>, context: Context) {
		uiViewController.rootView = AnyView(streamContent)
	}

	private var streamContent: some View {
		StreamView(game: game, variant: variant)
			.environment(accounts)
			.environment(settings)
			.environment(gameSettings)
			.environment(bitrateMemory)
	}
}