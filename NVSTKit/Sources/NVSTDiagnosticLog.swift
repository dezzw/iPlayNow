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

	/// Session, route, rumble and error lines, kept apart from the per-frame input log.
	private static let keyCapacity = 8000
	private static var keyLines: [Line] = []
	private static var keyStart = 0

	private static let hidArrivalCap = NVSTArrivalCap(limit: 20)
	private static let hapticArrivalCap = NVSTArrivalCap(limit: 20)

	private static var mergeCount = 0
	private static var sendCount = 0
	private static var sendPaths: [String: Int] = [:]
	private static var summaryWindowNs: UInt64 = 0

	private static var lastHapticRaw = ""
	private static var hapticRawRepeats = 0
	private static var inboundCounts: [String: Int] = [:]
	private static var inboundWindowNs: UInt64 = 0
	private static let inboundWindowLengthNs: UInt64 = 15_000_000_000

	/// Writes the system log and keeps the line for Share diagnostics. Any thread.
	public static func notice(_ text: String) {
		logger.notice("\(text, privacy: .public)")
		append(text, key: false)
	}

	/// Keeps a line in the key buffer and in the normal diagnostic buffer. Any thread.
	public static func key(_ text: String) {
		logger.notice("\(text, privacy: .public)")
		append(text, key: true)
	}

	/// Key buffer and the system log, not the normal diagnostic ring. Any thread.
	public static func keyOnly(_ text: String) {
		logger.notice("\(text, privacy: .public)")
		rememberKey(text)
	}

	/// Key buffer only. Use when the same line is already in the app log. Any thread.
	public static func rememberKey(_ text: String) {
		let line = Line(date: Date(), text: text)
		lock.lock()
		store(line, lines: &keyLines, start: &keyStart, capacity: keyCapacity)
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
		return ordered(lines, start: start)
	}

	/// Oldest first. Any thread.
	public static func keySnapshot() -> [Line] {
		lock.lock()
		defer { lock.unlock() }
		return ordered(keyLines, start: keyStart)
	}

	public static var keyBufferCapacity: Int { keyCapacity }

	/// Space-separated hex. Each byte is two characters, so the export redactor does not treat the run as base64.
	public static func hexPrefix(_ data: Data, count: Int = 12) -> String {
		hexBytes(data.prefix(count))
	}

	/// Full payload as space-separated hex. The spaces keep the export redactor from treating it as one hex or base64 run.
	public static func hexBytes(_ data: Data) -> String {
		hexBytes(data[...])
	}

	private static func hexBytes(_ data: Data.SubSequence) -> String {
		if data.isEmpty { return "none" }
		return data.map { String(format: "%02x", $0) }.joined(separator: " ")
	}

	/// Records one 0x010b payload before it is parsed. A repeated payload only increments the repeat count.
	public static func noteHapticRaw(kind: String, declared: String, actual: Int, hex: String) {
		let signature = "kind=\(kind) declared=\(declared) actual=\(actual) hex=\(hex)"
		lock.lock()
		if signature == lastHapticRaw {
			hapticRawRepeats += 1
			lock.unlock()
			return
		}
		let previous = lastHapticRaw
		let repeats = hapticRawRepeats
		lastHapticRaw = signature
		hapticRawRepeats = 1
		lock.unlock()
		if !previous.isEmpty, repeats > 1 {
			keyOnly("rumble 0x010b raw \(previous) repeats=\(repeats)")
		}
		keyOnly("rumble 0x010b raw \(signature) repeats=1")
	}

	/// Counts one inbound command. The summary is written on the next inbound message after 15 seconds.
	public static func noteInboundCommand(_ label: String) {
		let now = DispatchTime.now().uptimeNanoseconds
		lock.lock()
		if inboundWindowNs == 0 { inboundWindowNs = now }
		let due = now &- inboundWindowNs >= inboundWindowLengthNs && !inboundCounts.isEmpty
		let summary = due ? inboundSummaryLocked(now: now) : nil
		inboundCounts[label, default: 0] += 1
		lock.unlock()
		if let summary { keyOnly(summary) }
	}

	/// Writes the last partial inbound-count window and any pending 0x010b repeat count.
	public static func flushInboundDiagnostics() {
		lock.lock()
		let previous = lastHapticRaw
		let repeats = hapticRawRepeats
		lastHapticRaw = ""
		hapticRawRepeats = 0
		let summary = inboundCounts.isEmpty ? nil : inboundSummaryLocked(now: DispatchTime.now().uptimeNanoseconds)
		lock.unlock()
		if !previous.isEmpty, repeats > 1 {
			keyOnly("rumble 0x010b raw \(previous) repeats=\(repeats)")
		}
		if let summary { keyOnly(summary) }
	}

	private static func inboundSummaryLocked(now: UInt64) -> String {
		let elapsed = inboundWindowNs == 0 ? 0 : (now &- inboundWindowNs) / 1_000_000_000
		let counts = inboundCounts.keys.sorted().map { "\($0)=\(inboundCounts[$0] ?? 0)" }.joined(separator: " ")
		inboundCounts = [:]
		inboundWindowNs = now
		return "inbound command counts windowSec=\(elapsed) \(counts)"
	}

	/// Logs a HID output arrival, or counts it as suppressed. The suppressed count is written on the next arrival after one second.
	public static func noteHidArrival(_ text: String) {
		noteArrival(text, cap: hidArrivalCap, suppressedPrefix: "hid output arrival")
	}

	/// Logs a 0x010b arrival, or counts it as suppressed. The suppressed count is written on the next arrival after one second.
	public static func noteHapticArrival(_ text: String) {
		noteArrival(text, cap: hapticArrivalCap, suppressedPrefix: "rumble 0x010b arrival")
	}

	public static func noteInputMerge() {
		lock.lock()
		mergeCount += 1
		lock.unlock()
	}

	public static func noteInputSend(path: String) {
		lock.lock()
		sendCount += 1
		sendPaths[path, default: 0] += 1
		lock.unlock()
	}

	/// One summary after at least one second, emitted by the next send. Nil when the second has not elapsed.
	public static func takeInputSummaryIfDue() -> String? {
		let now = DispatchTime.now().uptimeNanoseconds
		lock.lock()
		defer { lock.unlock() }
		if summaryWindowNs == 0 {
			summaryWindowNs = now
			return nil
		}
		guard now &- summaryWindowNs >= 1_000_000_000 else { return nil }
		let paths = sendPaths.keys.sorted().map { "\($0)=\(sendPaths[$0] ?? 0)" }.joined(separator: " ")
		let line = "input summary sends=\(sendCount) merges=\(mergeCount) \(paths.isEmpty ? "paths=none" : paths)"
		sendCount = 0
		mergeCount = 0
		sendPaths = [:]
		summaryWindowNs = now
		return line
	}

	private static func noteArrival(_ text: String, cap: NVSTArrivalCap, suppressedPrefix: String) {
		let decision = cap.admit()
		if decision.suppressed > 0 {
			keyOnly("\(suppressedPrefix) suppressed=\(decision.suppressed) \(monoStamp())")
		}
		guard decision.emit else { return }
		keyOnly("\(text) \(monoStamp())")
	}

	private static func append(_ text: String, key: Bool) {
		let line = Line(date: Date(), text: text)
		lock.lock()
		store(line, lines: &lines, start: &start, capacity: capacity)
		if key {
			store(line, lines: &keyLines, start: &keyStart, capacity: keyCapacity)
		}
		lock.unlock()
	}

	private static func store(_ line: Line, lines: inout [Line], start: inout Int, capacity: Int) {
		if lines.count < capacity {
			lines.append(line)
		} else {
			lines[start] = line
			start = (start + 1) % capacity
		}
	}

	private static func ordered(_ lines: [Line], start: Int) -> [Line] {
		guard start != 0 else { return lines }
		return Array(lines[start...] + lines[..<start])
	}
}

/// Caps diagnostic arrivals. Suppressed lines are counted and reported on the next arrival after one second.
final class NVSTArrivalCap: @unchecked Sendable {
	private let lock = NSLock()
	private let limit: Int
	private var windowStart: UInt64 = 0
	private var logged = 0
	private var suppressed = 0

	init(limit: Int) { self.limit = limit }

	func admit() -> (emit: Bool, suppressed: Int) {
		let now = DispatchTime.now().uptimeNanoseconds
		lock.lock()
		defer { lock.unlock() }
		var report = 0
		if windowStart == 0 { windowStart = now }
		if now &- windowStart >= 1_000_000_000 {
			report = suppressed
			windowStart = now
			logged = 0
			suppressed = 0
		}
		if logged < limit {
			logged += 1
			return (true, report)
		}
		suppressed += 1
		return (false, report)
	}
}

/// Input detail lines: discrete changes immediately, stick and trigger changes at most once a second.
public struct NVSTInputLogGate: Sendable {
	private var lastDiscrete = ""
	private var lastLine = ""
	private var lastContinuousNs: UInt64 = 0

	public init() {}

	public mutating func shouldLog(discrete: String, line: String) -> Bool {
		let now = DispatchTime.now().uptimeNanoseconds
		if discrete != lastDiscrete {
			lastDiscrete = discrete
			lastLine = line
			lastContinuousNs = now
			return true
		}
		guard line != lastLine else { return false }
		guard lastContinuousNs == 0 || now &- lastContinuousNs >= 1_000_000_000 else { return false }
		lastLine = line
		lastContinuousNs = now
		return true
	}
}
