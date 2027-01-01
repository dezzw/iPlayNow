import GameController
import NVSTKit
import UIKit

/// A plain-text report people can attach to a GitHub issue: app, phone and screen details,
/// settings, and the app's logs since it was opened. IP and MAC addresses, IDs, tokens, keys and
/// the account's name and email are taken out before sharing.
struct DiagnosticsReport {
	let settings: StreamSettings
	/// Membership and provider, which are useful and not identifying
	var membership: String?
	var provider: String?
	/// The account's name and email, removed wherever they appear
	var privateText: [String] = []

	func writeFile() async throws -> URL {
		let summary = await MainActor.run { Self.summary(settings: settings, membership: membership, provider: provider) }
		let keyLogs = Self.keyLogLines()
		let logs = Self.logLines()
		var text = redact(summary + "\n\n== Key diagnostics ==\n" + keyLogs.joined(separator: "\n") + "\n\n== Log since the app was opened ==\n" + logs.joined(separator: "\n") + "\n")
		// The commit SHA is 40 hex characters, which the redactor would replace. Insert it after redaction.
		// Replace only the header line, not a later log line that happens to contain the same placeholder.
		if let range = text.range(of: "Built commit: pending") {
			text.replaceSubrange(range, with: "Built commit: \(AppInfo.builtCommit)")
		}

		let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("iPlayNow-diagnostics-\(stamp).txt")
		try text.write(to: url, atomically: true, encoding: .utf8)
		return url
	}

	// MARK: - Contents

	@MainActor
	private static func summary(settings: StreamSettings, membership: String?, provider: String?) -> String {
		let scene = DeviceLayout.currentScene()
		let sceneScreen = scene?.screen
		let window = scene?.keyWindow?.bounds.size ?? .zero
		let controllers = GCController.controllers().map { "\($0.vendorName ?? "?") (\($0.productCategory))" }
		let settingsJSON = (try? JSONEncoder().encode(settings)).flatMap { String(data: $0, encoding: .utf8) } ?? "?"
		let horizontalClass = scene?.traitCollection.horizontalSizeClass
		let verticalClass = scene?.traitCollection.verticalSizeClass
		let geometrySummary = Self.effectiveGeometrySummary(scene: scene)
		let hingeLine = DeviceLayout.hingeStatusDescription.map { "Hinge status: \($0)\n" } ?? ""

		return """
		== iPlayNow diagnostics ==
		App: \(AppInfo.version), source \(AppInfo.sourceRef)
		Built commit: pending
		iOS: \(UIDevice.current.systemVersion)
		Model: \(DeviceLayout.modelIdentifier)
		Scene screen: \(size(sceneScreen?.bounds.size))pt, \(size(sceneScreen?.nativeBounds.size))px, scale \(Self.shortScale(sceneScreen?.scale)), native scale \(Self.shortScale(sceneScreen?.nativeScale)), max \(sceneScreen?.maximumFramesPerSecond ?? 0) Hz, EDR headroom \(Self.shortScale(sceneScreen?.potentialEDRHeadroom))
		\(geometrySummary)
		Window: \(size(window))pt
		Trait size classes: horizontal \(sizeClass(horizontalClass)), vertical \(sizeClass(verticalClass)), display scale \(Self.shortScale(DeviceLayout.displayScale(in: scene)))
		\(hingeLine)Foldable: \(DeviceLayout.isFoldable), inner screen: \(DeviceLayout.isInnerScreen(in: scene))
		Controllers: \(controllers.isEmpty ? "none" : controllers.joined(separator: ", "))
		GeForce NOW: \(membership ?? "not signed in")\(provider.map { " via \($0)" } ?? "")
		Thermal state: \(ProcessInfo.processInfo.thermalState.rawValue), Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled)
		Settings: \(settingsJSON)
		"""
	}

	/// From the app's own copy of its log (AppLog) and NVSTKit's diagnostic buffer: the system
	/// log can't be read back in App Store and TestFlight builds
	/// Session, route, rumble and error lines. Kept apart from the input log so they survive a long session.
	private static func keyLogLines() -> [String] {
		NVSTDiagnosticLog.keySnapshot().map { line in
			"\(stamp(line.date)) [key] \(line.text)"
		}
	}

	private static func logLines() -> [String] {
		let app = AppLogBuffer.shared.snapshot().map { line in
			(line.date, "\(stamp(line.date)) [\(line.category)] \(line.level.rawValue) \(line.text)")
		}
		// key() stores the same line in both buffers. The key section already prints those lines.
		var keyLines = NVSTDiagnosticLog.keySnapshot()
		let nvst = NVSTDiagnosticLog.snapshot().compactMap { line -> (Date, String)? in
			if let index = keyLines.firstIndex(where: { $0.date == line.date && $0.text == line.text }) {
				keyLines.remove(at: index)
				return nil
			}
			return (line.date, "\(stamp(line.date)) [rumble-diag] notice \(line.text)")
		}
		return (app + nvst).sorted { $0.0 < $1.0 }.map(\.1)
	}

	private static func stamp(_ date: Date) -> String {
		date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second().secondFraction(.fractional(3)))
	}

	// MARK: - Redaction

	private static let redactions: [(pattern: String, replacement: String)] = [
		(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "<email>"),
		// Access and ID tokens (JWTs)
		(#"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)?"#, "<token>"),
		// MAC and IPv6 addresses (hex groups split by colons)
		(#"\b[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{0,4}){4,7}\b"#, "<address>"),
		(#"\b\d{1,3}(\.\d{1,3}){3}\b"#, "<ip>"),
		// Session, client and device ids
		(#"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#, "<id>"),
		// Base64 runs before hex, so a mixed token is removed whole. A letter and a digit are
		// both required, which leaves a pure decimal fraction such as 2.4600000381469727 readable.
		(#"(?=[A-Za-z0-9+/]*[A-Za-z])(?=[A-Za-z0-9+/]*\d)[A-Za-z0-9+/]{16,}={0,2}"#, "<base64>"),
		// Keys, device hashes and other long hex. A pure decimal fraction stays readable, but a
		// hex run after a dot is still removed when it contains a hex letter.
		(#"(?:(?<![0-9A-Fa-f.])[0-9A-Fa-f]{12,}|(?<=\.)(?=[0-9A-Fa-f]*[A-Fa-f])[0-9A-Fa-f]{12,})(?![0-9A-Fa-f])"#, "<hex>"),
	]

	private func redact(_ text: String) -> String {
		var text = text
		// Longest first, so a full name goes before a part of it
		for value in privateText.sorted(by: { $0.count > $1.count }) where value.count >= 3 {
			text = text.replacingOccurrences(of: value, with: "<account>", options: .caseInsensitive)
		}
		for (pattern, replacement) in Self.redactions {
			text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
		}
		return text
	}

	// MARK: - Formatting

	private static func size(_ size: CGSize?) -> String {
		guard let size else { return "?" }
		return "\(Int(size.width))x\(Int(size.height))"
	}

	/// Two decimal places, so a scale is not a long digit run the redactor could treat as hex.
	private static func shortScale(_ value: CGFloat?) -> String {
		guard let value else { return "0" }
		return String(format: "%.2f", Double(value))
	}

	private static func orientation(_ orientation: UIInterfaceOrientation?) -> String {
		switch orientation {
		case .portrait: "portrait"
		case .portraitUpsideDown: "portrait upside down"
		case .landscapeLeft: "landscape left"
		case .landscapeRight: "landscape right"
		default: "unknown"
		}
	}

	@MainActor
	private static func effectiveGeometrySummary(scene: UIWindowScene?) -> String {
		guard let scene else { return "Effective geometry: unavailable" }
		if #available(iOS 26.0, *) {
			let geometry = scene.effectiveGeometry
			let locked = geometry.isInterfaceOrientationLocked
			return "Effective geometry: \(size(geometry.coordinateSpace.bounds.size))pt, \(orientation(geometry.interfaceOrientation)), orientation locked \(locked)"
		}
		return "Effective geometry: \(orientation(scene.interfaceOrientation)) (iOS < 26)"
	}

	private static func sizeClass(_ sizeClass: UIUserInterfaceSizeClass?) -> String {
		switch sizeClass {
		case .compact: "compact"
		case .regular: "regular"
		case .unspecified: "unspecified"
		case nil: "?"
		@unknown default: "unknown"
		}
	}
}
