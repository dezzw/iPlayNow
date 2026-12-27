import Dispatch
import Foundation
import os

/// iPlayNow: in-memory copy of NVSTKit diagnostic lines for Settings › Share diagnostics.
/// The app target owns AppLog, so NVSTKit cannot write that buffer. DiagnosticsReport reads this snapshot.
public enum NVSTDiagnosticLog {
	public struct Line: Sendable {
		public let date: Date
		public let text: String
	}

	private static let logger = Logger(subsystem: "iplaynow", category: "rumble-diag")
	private static let lock = NSLock()
	private static let capacity = 5000
	private static var lines: [Line] = []
	private static var start = 0

	/// Writes the system log and keeps the line for Share diagnostics. Any thread.
	public static func notice(_ text: String) {
		logger.notice("\(text, privacy: .public)")
		let line = Line(date: Date(), text: text)
		lock.lock()
		if lines.count < capacity {
			lines.append(line)
		} else {
			lines[start] = line
			start = (start + 1) % capacity
		}
		lock.unlock()
	}

	/// Monotonic stamp that survives Share diagnostics redaction. Seconds and nanoseconds are
	/// separate decimal fields, so the export does not see one 16-character base64-like run.
	public static func monoStamp() -> String {
		let ns = DispatchTime.now().uptimeNanoseconds
		let seconds = ns / 1_000_000_000
		let nanos = ns % 1_000_000_000
		return "monoSec=\(seconds) monoNano=\(String(format: "%09llu", nanos))"
	}

	/// Oldest first. Any thread.
	public static func snapshot() -> [Line] {
		lock.lock()
		defer { lock.unlock() }
		guard start != 0 else { return lines }
		return Array(lines[start...] + lines[..<start])
	}
}
