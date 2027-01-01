import CoreMedia
import CoreVideo
import Foundation
import os

// The public surface of NVSTKit. Everything under Sources/NVST is the vendored OpenNOW receiver;
// this file is iPlayNow's adapter around it, forked from OpenNOW iOS `NativeStreamNVST.swift`
// (MIT) with the app, WebRTC and diagnostics coupling removed.

public enum NVSTCodec: String, Sendable {
	case h264 = "H264", hevc = "HEVC"
}

public struct NVSTStreamConfig: Sendable {
	public var sessionID: String
	public var rtspsEndpoints: [String]
	public var width: Int
	public var height: Int
	public var fps: Int
	public var maxBitrateKbps: Int
	public var codec: NVSTCodec
	/// 10-bit HDR10 (HEVC only)
	public var hdr: Bool
	/// Ask the rig for a mic channel. The app captures and feeds it with `sendMicrophone`.
	public var microphone: Bool

	public init(sessionID: String, rtspsEndpoints: [String], width: Int, height: Int, fps: Int,
				maxBitrateKbps: Int, codec: NVSTCodec, hdr: Bool = false, microphone: Bool = false) {
		self.microphone = microphone
		self.sessionID = sessionID
		self.rtspsEndpoints = rtspsEndpoints
		self.width = width
		self.height = height
		self.fps = fps
		self.maxBitrateKbps = maxBitrateKbps
		self.codec = codec
		self.hdr = hdr && codec == .hevc
	}
}

/// Xbox-style pad. Sticks -32768...32767, Y up is positive (GameController convention). Triggers 0...255.
public struct NVSTGamepad: Equatable, Sendable {
	public var buttons: UInt16 = 0
	public var leftTrigger: UInt8 = 0
	public var rightTrigger: UInt8 = 0
	public var leftX: Int16 = 0
	public var leftY: Int16 = 0
	public var rightX: Int16 = 0
	public var rightY: Int16 = 0
	/// PlayStation touchpad click. XInput has no field for it; HID reports carry it.
	public var touchpadPressed = false

	public init() {}

	public static let dpadUp: UInt16 = 0x0001
	public static let dpadDown: UInt16 = 0x0002
	public static let dpadLeft: UInt16 = 0x0004
	public static let dpadRight: UInt16 = 0x0008
	public static let start: UInt16 = 0x0010
	public static let back: UInt16 = 0x0020
	public static let leftThumb: UInt16 = 0x0040
	public static let rightThumb: UInt16 = 0x0080
	public static let leftShoulder: UInt16 = 0x0100
	public static let rightShoulder: UInt16 = 0x0200
	public static let guide: UInt16 = 0x0400
	public static let a: UInt16 = 0x1000
	public static let b: UInt16 = 0x2000
	public static let x: UInt16 = 0x4000
	public static let y: UInt16 = 0x8000

	/// Diagnostic text for the pad fields the stream can send. Reading this does not change the pad.
	public func diagnosticSummary() -> String {
		"buttons=0x\(String(format: "%04x", buttons)) pressed=\(diagnosticPressedButtons()) dpad=\(diagnosticDpad()) leftX=\(leftX) leftY=\(leftY) rightX=\(rightX) rightY=\(rightY) leftTrigger=\(leftTrigger) rightTrigger=\(rightTrigger) touchpad=\(touchpadPressed ? "yes" : "no")"
	}

	private func diagnosticDpad() -> String {
		var parts: [String] = []
		if buttons & Self.dpadUp != 0 { parts.append("up") }
		if buttons & Self.dpadDown != 0 { parts.append("down") }
		if buttons & Self.dpadLeft != 0 { parts.append("left") }
		if buttons & Self.dpadRight != 0 { parts.append("right") }
		return parts.isEmpty ? "none" : parts.joined(separator: "+")
	}

	private func diagnosticPressedButtons() -> String {
		let named: [(UInt16, String)] = [
			(Self.dpadUp, "dpadUp"), (Self.dpadDown, "dpadDown"), (Self.dpadLeft, "dpadLeft"), (Self.dpadRight, "dpadRight"),
			(Self.start, "start"), (Self.back, "back"), (Self.leftThumb, "leftThumb"), (Self.rightThumb, "rightThumb"),
			(Self.leftShoulder, "leftShoulder"), (Self.rightShoulder, "rightShoulder"), (Self.guide, "guide"),
			(Self.a, "a"), (Self.b, "b"), (Self.x, "x"), (Self.y, "y"),
		]
		let pressed = named.compactMap { buttons & $0.0 != 0 ? $0.1 : nil }
		return pressed.isEmpty ? "none" : pressed.joined(separator: "+")
	}
}

public enum NVSTEnd: Sendable, Equatable {
	case gameExited, idle, timeLimit, paused
	case host(code: UInt32)
	case failed(String)

	/// Short player-facing text, nil for a normal game exit.
	public var message: String? {
		switch self {
		case .gameExited: return nil
		case .idle: return "The session ended because it was idle for too long."
		case .timeLimit: return "You reached the session time limit for your membership."
		case .paused: return "GeForce NOW paused the session."
		case .host(let code):
			let hex = String(format: "0x%08X", code)
			return "GeForce NOW ended the session (\(hex))."
		case .failed(let reason): return reason
		}
	}

	init(termination: NvstSeatTermination) {
		switch termination.result {
		case 0x8003_0014: self = .gameExited
		case 0x8003_0007: self = .idle
		case 0x8003_000c: self = .timeLimit
		case NvstSeatTermination.sessionPauseResult: self = .paused
		default: self = .host(code: termination.result)
		}
	}
}

/// Cumulative counters, sampled about once a second.
public struct NVSTStats: Sendable {
	public var framesDecoded: Int
	public var bytesReceived: Int
	public var packetsLost: Int
	/// Video packets that arrived, for a loss rate alongside `packetsLost`
	public var packetsReceived: Int
	/// Frames that never reached the screen: abandoned half-assembled, or failed to decode
	public var framesLost: Int
	public var width: Int
	public var height: Int
	public var decodeMs: Double
	public var pingMs: Double
}

public enum NVSTStreamError: LocalizedError, Sendable {
	case noEndpoints, cancelled, failed(String)

	public var errorDescription: String? {
		switch self {
		case .noEndpoints: return "GeForce NOW didn't provide a streaming address for this session."
		case .cancelled: return "The connection was cancelled."
		case .failed(let reason): return reason
		}
	}
}

/// One GeForce NOW stream over NVIDIA's native NVST protocol. Set the callbacks before `start()`.
public final class NVSTStream: @unchecked Sendable {
	/// Decoder thread; '420f' full-range NV12 for SDR.
	public var onFrame: (@Sendable (CVPixelBuffer) -> Void)?
	/// 0...1 motor strengths for pad 0, any thread.
	public var onRumble: (@Sendable (_ low: Float, _ high: Float) -> Void)?
	public var onStats: (@Sendable (NVSTStats) -> Void)?
	/// At most once, any thread; not called for `stop()`.
	public var onEnded: (@Sendable (NVSTEnd) -> Void)?

	public let config: NVSTStreamConfig

	private struct State {
		var runner: NVSTRunner?
		var stopped = false
		var ended = false
		var audioBundle: NvstNativeBundle?
		var rumbleGeneration: UInt64 = 0
		/// Mic audio reaches the rig only while this is on. Survives a bundle change.
		var microphoneLive = false
		var requestedRoute = NVSTInputRoute.xinput
		var hidCapability: NvstHidPassthrough.SeatCapability?
		var lastPlayedRumble = "none"
		var lastRumbleSourceLog = ""
		var lastRumbleParsedLog = ""
	}
	private let state = OSAllocatedUnfairLock(initialState: State())
	private let audio = NVSTAudioRing(capacityFrames: 48_000 * 150 / 1000)
	private let input = NVSTInputGate()
	private let audioQueue = DispatchQueue(label: "dev.reefbarman.iplaynow.nvst.audio", qos: .userInteractive)
	private let rumbleQueue = DispatchQueue(label: "dev.reefbarman.iplaynow.nvst.rumble")
	private var audioTimer: DispatchSourceTimer?

	public init(config: NVSTStreamConfig) {
		self.config = config
	}

	deinit { audioTimer?.cancel() }

	/// RTSP negotiation through PLAY. Throws a LocalizedError.
	public func start() async throws {
		guard !config.rtspsEndpoints.isEmpty else { throw NVSTStreamError.noEndpoints }
		let runner = NVSTRunner(config: config, events: makeEvents())
		let proceed = state.withLock { state -> Bool in
			guard !state.stopped, state.runner == nil else { return false }
			state.runner = runner
			return true
		}
		guard proceed else { throw NVSTStreamError.cancelled }
		startAudioPump()
		do {
			try await runner.start()
		} catch {
			stopAudioPump()
			if state.withLock({ $0.stopped }) { throw NVSTStreamError.cancelled }
			if error is LocalizedError { throw error }
			if error is CancellationError { throw NVSTStreamError.cancelled }
			throw NVSTStreamError.failed(error.localizedDescription)
		}
	}

	/// Idempotent: neutral pad, teardown, RTSP TEARDOWN in the background.
	public func stop() {
		let runner = state.withLock { state -> NVSTRunner? in
			guard !state.stopped else { return nil }
			state.stopped = true
			state.audioBundle = nil
			state.rumbleGeneration &+= 1
			return state.runner
		}
		input.deactivate(sendingNeutral: true)
		NVSTDiagnosticLog.flushInboundDiagnostics()
		stopAudioPump()
		audio.reset()
		if let runner { Task.detached { await runner.close() } }
	}

	/// Any thread. Stored until input activates, then sent. Pad 0, bitmap 0x0101.
	public func send(_ pad: NVSTGamepad) {
		input.send(pad, route: .xinput)
	}

	/// Any thread. `route` chooses XInput or a PlayStation HID report for this sample.
	public func send(_ pad: NVSTGamepad, route: NVSTInputRoute) {
		state.withLock { $0.requestedRoute = route }
		input.send(pad, route: route)
	}

	private func routeSummary() -> String {
		let snapshot = state.withLock { ($0.requestedRoute, $0.hidCapability) }
		let fellBack = Self.fellBackToXInput(route: snapshot.0, capability: snapshot.1)
		let resolved = snapshot.0 == .none ? "none" : (NVSTInputRoute.resolvedHidRoute(snapshot.0, capability: snapshot.1).map(String.init(describing:)) ?? "xinput")
		let physical = snapshot.0 == .physicalDualSense ? "dualSense" : (snapshot.0 == .dualShock4 ? "dualShock4" : "none")
		return "requested=\(snapshot.0) resolved=\(resolved) fellBackToXInput=\(fellBack) mask=\(snapshot.1.map { String($0.raw, radix: 16) } ?? "none") physical=\(physical) sentAs=\(resolved)"
	}

	/// The HID or XInput name the current route resolves to. Same decision as the input gate.
	public func sentAsRoute() -> String {
		let snapshot = state.withLock { ($0.requestedRoute, $0.hidCapability) }
		if snapshot.0 == .none { return "none" }
		return NVSTInputRoute.resolvedHidRoute(snapshot.0, capability: snapshot.1).map(String.init(describing:)) ?? "xinput"
	}

	private static func fellBackToXInput(route: NVSTInputRoute, capability: NvstHidPassthrough.SeatCapability?) -> Bool {
		route != .xinput && route != .none && NVSTInputRoute.resolvedHidRoute(route, capability: capability) == nil
	}

	/// Any thread. An absolute pointer position, `x`/`y` within a `width`×`height` space covering
	/// the whole picture. Dropped until input activates.
	public func sendMouseMove(x: Int, y: Int, width: Int, height: Int) {
		let w = max(1, min(Int(UInt16.max), width)), h = max(1, min(Int(UInt16.max), height))
		input.sendRemote(NvstRemoteInput.absoluteMouseMove(
			x: UInt16(max(0, min(w - 1, x))), y: UInt16(max(0, min(h - 1, y))),
			viewportWidth: UInt16(w), viewportHeight: UInt16(h)))
	}

	/// Any thread. Moves the pointer from wherever it is, in stream pixels. Dropped until input activates.
	public func sendMouseMove(dx: Int, dy: Int) {
		guard dx != 0 || dy != 0 else { return }
		input.sendRemote(NvstRemoteInput.mouseMove(deltaX: Int16(clamping: dx), deltaY: Int16(clamping: dy)))
	}

	/// Any thread. Types text as Unicode, so any language and capitals work whatever the rig's
	/// keyboard layout. Dropped until input activates.
	public func sendText(_ text: String) {
		guard !text.isEmpty else { return }
		for packet in NvstRemoteInput.utf8TextPackets(forText: text).packets { input.sendRemote(packet) }
	}

	/// Any thread. Presses and lets go of a key, by Windows virtual-key code (e.g. 0x0D Return,
	/// 0x08 Backspace). Dropped until input activates.
	public func sendKey(virtualKey: UInt16, modifiers: UInt16 = 0) {
		input.sendRemote(NvstRemoteInput.keyboard(virtualKey: virtualKey, modifiers: modifiers, isPressed: true))
		input.sendRemote(NvstRemoteInput.keyboard(virtualKey: virtualKey, modifiers: modifiers, isPressed: false))
	}

	/// Any thread. Dropped until input activates; held buttons are let go on `stop()`.
	public func sendMouseButton(_ button: NVSTMouseButton, pressed: Bool) {
		input.sendMouseButton(button, pressed: pressed)
	}

	/// Any thread. Vertical wheel in Windows `WHEEL_DELTA` units: 120 a notch, positive scrolls up.
	public func sendMouseWheel(_ delta: Int) {
		guard delta != 0 else { return }
		input.sendRemote(NvstRemoteInput.mouseWheel(delta: Int16(clamping: delta)))
	}

	/// The rig accepted a mic channel for this stream (known once `start()` returns)
	public var microphoneAvailable: Bool {
		state.withLock { $0.audioBundle?.microphoneNegotiation.negotiated ?? false }
	}

	/// Any thread. Mute stops packets altogether rather than sending silence.
	public func setMicrophoneLive(_ live: Bool) {
		let bundle = state.withLock { state -> NvstNativeBundle? in
			state.microphoneLive = live
			return state.audioBundle
		}
		bundle?.setMicrophoneCaptureEnabled(live)
	}

	/// Mic capture thread (not a real-time render thread: this allocates). `bufferList` holds one
	/// interleaved 48 kHz Int16 buffer, mono or stereo. Dropped while muted or before the bundle is up.
	public func sendMicrophone(_ bufferList: UnsafePointer<AudioBufferList>, frames: UInt32) {
		guard let bundle = state.withLock({ $0.microphoneLive ? $0.audioBundle : nil }) else { return }
		bundle.sendCapturedMicrophone(pointer: UnsafeRawPointer(bufferList), frames: frames)
	}

	public func requestKeyframe() {
		guard let runner = state.withLock({ $0.runner }) else { return }
		Task { await runner.requestKeyframe() }
	}

	/// 48 kHz stereo frames waiting to be read.
	public func audioBuffered() -> Int { audio.bufferedFrames() }

	/// 48 kHz stereo interleaved Float32. Safe on the audio render thread: no actor hops, no
	/// allocation. Returns frames copied; the caller zero-fills the rest.
	public func readAudio(_ out: UnsafeMutablePointer<Float>, frames: Int) -> Int {
		audio.read(out, frames: frames)
	}

	// MARK: - Runner events

	private func makeEvents() -> NVSTRunnerEvents {
		NVSTRunnerEvents(
			frame: { [weak self] buffer in self?.onFrame?(buffer) },
			haptics: { [weak self] events in self?.handleHaptics(events) },
			hidOutput: { [weak self] report in self?.handleHidOutput(report) },
			stats: { [weak self] stats in self?.onStats?(stats) },
			ended: { [weak self] end in self?.finish(end) },
			bundleChanged: { [weak self] bundle in
				guard let self else { return }
				let live = self.state.withLock { state -> Bool in
					if !state.stopped { state.audioBundle = bundle }
					return state.microphoneLive
				}
				bundle?.setMicrophoneCaptureEnabled(live)
				if bundle == nil { self.input.deactivate(sendingNeutral: false) }
			},
			inputActivated: { [weak self] bundle, clock, _ in
				self?.input.activate(bundle: bundle, clock: clock)
			},
			prepareHid: { [weak self] capability in
				self?.state.withLock { $0.hidCapability = capability }
				NVSTDiagnosticLog.key("hid capability mask=\(capability.map { String($0.raw, radix: 16) } ?? "none") helperSupportsDualShock=\(capability?.supportsDualShock4 ?? false) helperSupportsDualSense=\(capability?.supportsDualSense ?? false) bitsUnverified=yes")
				self?.input.setCapability(capability)
				return self?.input.descriptorBitmap() ?? NvstGamepadPacket.connectedBitmap
			},
			noteDescriptor: { [weak self] bitmap in
				self?.input.noteDescriptor(bitmap)
			})
	}

	private func finish(_ end: NVSTEnd) {
		let report = state.withLock { state -> Bool in
			guard !state.stopped, !state.ended else { return false }
			state.ended = true
			state.audioBundle = nil
			return true
		}
		guard report else { return }
		input.deactivate(sendingNeutral: false)
		stopAudioPump()
		onEnded?(end)
	}

	private func handleHaptics(_ events: [NvstHapticEvent]) {
		guard let event = events.last(where: { $0.gamepadIndex == 0 }) else {
			NVSTDiagnosticLog.keyOnly("rumble drop source=0x010b reason=noSlot0 records=\(events.count)")
			return
		}
		let low = Float(event.leftMotor) / 65_535
		let high = Float(event.rightMotor) / 65_535
		let duration = event.durationMilliseconds.map(String.init) ?? "none"
		logRumbleSource("rumble source=0x010b slot=\(event.gamepadIndex) left=\(event.leftMotor) right=\(event.rightMotor) duration=\(duration)")
		logRumbleParsed(source: "0x010b", low: low, high: high)
		let generation = state.withLock { state -> UInt64? in
			guard !state.stopped, !state.ended else { return nil }
			state.rumbleGeneration &+= 1
			return state.rumbleGeneration
		}
		guard let generation else {
			NVSTDiagnosticLog.keyOnly("rumble drop source=0x010b reason=streamStopped")
			return
		}
		let previousPlayed = state.withLock { state -> String in
			let previous = state.lastPlayedRumble
			state.lastPlayedRumble = "haptic-0x010b"
			return previous
		}
		NVSTDiagnosticLog.key("rumble callback source=haptic-0x010b low=\(low) high=\(high) generation=\(generation) previousLastPlayed=\(previousPlayed) onRumbleCalled=yes note=ControllerFeedback may skip if rumble is disabled or there is no motor \(routeSummary())")
		NVSTDiagnosticLog.keyOnly("onRumble source=0x010b low=\(low) high=\(high)")
		if onRumble == nil { NVSTDiagnosticLog.keyOnly("rumble drop source=0x010b reason=onRumbleUnset") }
		onRumble?(low, high)
		// A pulse holds the motors for its duration; a state record holds until the next record.
		guard event.durationMilliseconds != nil, !event.isSilent else { return }
		let delay = DispatchTimeInterval.milliseconds(Int(event.effectiveDurationMilliseconds))
		rumbleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
			guard let self, self.state.withLock({ $0.rumbleGeneration == generation }) else { return }
			self.state.withLock { $0.lastPlayedRumble = "pulse-stop" }
			NVSTDiagnosticLog.key("rumble callback source=pulse-stop low=0 high=0 generation=\(generation) onRumbleCalled=yes note=ControllerFeedback may skip if rumble is disabled or there is no motor \(self.routeSummary())")
			NVSTDiagnosticLog.keyOnly("onRumble source=pulse-stop low=0 high=0")
			if self.onRumble == nil { NVSTDiagnosticLog.keyOnly("rumble drop source=pulse-stop reason=onRumbleUnset") }
			self.onRumble?(0, 0)
		}
	}

	private func handleHidOutput(_ report: NvstHidPassthrough.Report) {
		let expectedDevice = NvstSonyHidReport.deviceId()
		if report.deviceId != expectedDevice {
			NVSTDiagnosticLog.keyOnly("hid output note reason=deviceIdMismatch deviceId=\(report.deviceId) expected=\(expectedDevice) dispatched=yes")
		}
		if report.reportType != 2 {
			NVSTDiagnosticLog.keyOnly("hid output note reason=reportTypeNotOutput reportType=\(report.reportType) dispatched=yes")
		}
		let bytes = [UInt8](report.data)
		let reportId = bytes.first.map { String($0) } ?? "none"
		let byte3 = bytes.count > 3 ? String(bytes[3]) : "none"
		let byte4 = bytes.count > 4 ? String(bytes[4]) : "none"
		let byte5 = bytes.count > 5 ? String(bytes[5]) : "none"
		let flags = bytes.count > 1 ? String(bytes[1]) : "none"
		let summary = routeSummary()
		logRumbleSource("rumble source=hid reportId=\(reportId) byte3=\(byte3) byte4=\(byte4) byte5=\(byte5) flagBits=\(flags) \(summary)")
		guard let rumble = NvstHidPassthrough.rumble(from: report) else {
			let reason = Self.hidRumbleDropReason(report)
			NVSTDiagnosticLog.keyOnly("hid output drop reason=\(reason) deviceId=\(report.deviceId) kind=\(report.kind) reportType=\(report.reportType) length=\(report.data.count)")
			return
		}
		logRumbleParsed(source: "hid", low: rumble.low, high: rumble.high)
		state.withLock { $0.lastPlayedRumble = "hid-output" }
		NVSTDiagnosticLog.key("rumble callback source=hid-output low=\(rumble.low) high=\(rumble.high) onRumbleCalled=yes note=ControllerFeedback may skip if rumble is disabled or there is no motor \(routeSummary())")
		NVSTDiagnosticLog.keyOnly("onRumble source=hid low=\(rumble.low) high=\(rumble.high)")
		if onRumble == nil { NVSTDiagnosticLog.keyOnly("rumble drop source=hid reason=onRumbleUnset") }
		onRumble?(rumble.low, rumble.high)
	}

	private static func hidRumbleDropReason(_ report: NvstHidPassthrough.Report) -> String {
		let bytes = [UInt8](report.data)
		guard let reportId = bytes.first else { return "emptyReport" }
		if reportId == 0x05, bytes.count < 6 { return "wrongLength" }
		if reportId == 0x02, bytes.count < 5 { return "wrongLength" }
		if reportId != 0x05, reportId != 0x02 { return "unparsedReportId" }
		return "parseFailure"
	}

	private func logRumbleSource(_ line: String) {
		let changed = state.withLock { state -> Bool in
			guard state.lastRumbleSourceLog != line else { return false }
			state.lastRumbleSourceLog = line
			return true
		}
		guard changed else { return }
		NVSTDiagnosticLog.key("\(line) \(NVSTDiagnosticLog.monoStamp())")
	}

	private func logRumbleParsed(source: String, low: Float, high: Float) {
		let line = "rumble parsed source=\(source) low=\(low) high=\(high)"
		let changed = state.withLock { state -> Bool in
			guard state.lastRumbleParsedLog != line else { return false }
			state.lastRumbleParsedLog = line
			return true
		}
		guard changed else { return }
		NVSTDiagnosticLog.key("\(line) \(NVSTDiagnosticLog.monoStamp())")
	}

	// MARK: - Audio pump

	/// The bundle's jitter buffer is pull-clocked: each pull advances it by one 5 ms packet. Pull on
	/// our own clock into a ring the render thread can read without locks that allocate.
	private func startAudioPump() {
		audioQueue.sync {
			guard audioTimer == nil else { return }
			let timer = DispatchSource.makeTimerSource(flags: .strict, queue: audioQueue)
			let started = DispatchTime.now().uptimeNanoseconds
			var ticks: UInt64 = 0
			timer.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
			timer.setEventHandler { [weak self] in
				guard let self else { return }
				let due = (DispatchTime.now().uptimeNanoseconds - started) / 5_000_000
				guard let bundle = self.state.withLock({ $0.audioBundle }) else { ticks = due; return }
				// Catch up after a late wake-up, but never spin through a long stall.
				var pulls = 0
				while ticks < due, pulls < 8 {
					ticks += 1; pulls += 1
					let samples = bundle.pullAudio()
					if !samples.isEmpty { self.audio.write(samples) }
				}
				ticks = due
			}
			audioTimer = timer
			timer.resume()
		}
	}

	private func stopAudioPump() {
		audioQueue.async { [weak self] in
			self?.audioTimer?.cancel()
			self?.audioTimer = nil
		}
	}
}

// MARK: - Audio ring

/// Lock-protected interleaved stereo ring. Writes past capacity drop the oldest audio, which keeps
/// latency bounded when the output clock runs slower than the seat's.
final class NVSTAudioRing: @unchecked Sendable {
	private let capacity: Int  // samples
	private let buffer: UnsafeMutablePointer<Float>
	private let lock = OSAllocatedUnfairLock()
	private var readIndex = 0
	private var count = 0

	init(capacityFrames: Int) {
		capacity = capacityFrames * 2
		buffer = .allocate(capacity: capacity)
		buffer.initialize(repeating: 0, count: capacity)
	}

	deinit { buffer.deallocate() }

	func write(_ samples: [Float]) {
		samples.withUnsafeBufferPointer { source in
			guard var base = source.baseAddress else { return }
			var length = source.count - source.count % 2
			if length > capacity { base += length - capacity; length = capacity }
			lock.lock()
			let overflow = count + length - capacity
			if overflow > 0 {
				readIndex = (readIndex + overflow) % capacity
				count -= overflow
			}
			var writeIndex = (readIndex + count) % capacity
			var remaining = length
			while remaining > 0 {
				let chunk = min(remaining, capacity - writeIndex)
				(buffer + writeIndex).update(from: base, count: chunk)
				base += chunk; remaining -= chunk
				writeIndex = (writeIndex + chunk) % capacity
			}
			count += length
			lock.unlock()
		}
	}

	func read(_ out: UnsafeMutablePointer<Float>, frames: Int) -> Int {
		lock.lock()
		defer { lock.unlock() }
		let samples = min(max(0, frames) * 2, count)
		var copied = 0
		while copied < samples {
			let chunk = min(samples - copied, capacity - readIndex)
			(out + copied).update(from: buffer + readIndex, count: chunk)
			copied += chunk
			readIndex = (readIndex + chunk) % capacity
		}
		count -= samples
		return samples / 2
	}

	func bufferedFrames() -> Int {
		lock.lock()
		defer { lock.unlock() }
		return count / 2
	}

	func reset() {
		lock.lock()
		readIndex = 0; count = 0
		lock.unlock()
	}
}

// MARK: - Input

public enum NVSTMouseButton: Sendable, Hashable {
	case left, middle, right

	var wire: NvstRemoteInput.Button {
		switch self {
		case .left: .left
		case .middle: .middle
		case .right: .right
		}
	}
}

/// Serialises input for the seat. Gamepad: holds the latest pad 0 state until the seat has
/// activated input, then sends it and every change after. Mouse: remote-input packets in a
/// timestamp envelope on the control channel (where the seat takes remote input), dropped
/// while input isn't active.
final class NVSTInputGate: @unchecked Sendable {
	private let queue = DispatchQueue(label: "dev.reefbarman.iplaynow.nvst.input", qos: .userInteractive)
	private var bundle: NvstNativeBundle?
	private var clock: NvstSessionClock?
	private var latest = NVSTGamepad()
	private var route = NVSTInputRoute.xinput
	/// False until the app sends a route. The default `.xinput` is not a decided route.
	private var routeKnown = false
	private var capability: NvstHidPassthrough.SeatCapability?
	private var capabilityApplied = false
	private var capabilityRead = false
	private var teardownNeutralSend = false
	private var lastLoggedRoute: String?
	private var lastLoggedSendDecision: String?
	private var lastLoggedSentInput: String?
	private var sentInputGate = NVSTInputLogGate()
	private var sequence: UInt16 = 0
	private var hidSequence: UInt16 = 0
	private var hidCounter: UInt8 = 0
	private var announcedBitmap: UInt16?
	private var attachedHid: NVSTInputRoute?
	private var lastRequestedRoute: NVSTInputRoute?
	/// A gamepad descriptor or HID device was registered at least once in this gate.
	private var padEverRegistered = false
	private var heldButtons: Set<NVSTMouseButton> = []

	func setCapability(_ capability: NvstHidPassthrough.SeatCapability?) {
		queue.sync {
			self.capability = capability
			self.capabilityApplied = true
			self.capabilityRead = true
		}
	}

	func descriptorBitmap() -> UInt16 {
		queue.sync {
			guard routeKnown, route != .none else { return 0 }
			return resolvedHidRoute() == nil ? NvstGamepadPacket.connectedBitmap : NvstGamepadPacket.xinputBitmap(for: [])
		}
	}

	func noteDescriptor(_ bitmap: UInt16) {
		queue.sync { announcedBitmap = bitmap }
	}

	func sendRemote(_ packet: Data) {
		queue.async { [self] in transmitRemote(packet) }
	}

	func sendMouseButton(_ button: NVSTMouseButton, pressed: Bool) {
		queue.async { [self] in
			if pressed { heldButtons.insert(button) } else if heldButtons.remove(button) == nil { return }
			transmitRemote(NvstRemoteInput.mouseButton(button.wire, isPressed: pressed))
		}
	}

	private func transmitRemote(_ packet: Data) {
		guard let bundle, let clock else { return }
		let framed = NvstRemoteInput.framed(packet, framing: .enveloped, sequence: 0,
			timestampMicroseconds: clock.elapsedMicroseconds())
		_ = bundle.sendControl(NvstControlCommand(code: .remoteInput, payload: framed))
	}

	func send(_ pad: NVSTGamepad, route: NVSTInputRoute) {
		queue.async { [self] in
			latest = pad
			self.route = route
			self.routeKnown = true
			transmit()
		}
	}

	func activate(bundle: NvstNativeBundle, clock: NvstSessionClock) {
		queue.async { [self] in
			self.bundle = bundle
			self.clock = clock
			transmit()
		}
	}

	func deactivate(sendingNeutral: Bool) {
		queue.sync {
			if sendingNeutral, bundle != nil {
				// Skip the neutral packet only when this session never registered a pad.
				let skipNeutral = !padEverRegistered
				NVSTDiagnosticLog.key("teardown neutral \(skipNeutral ? "skipped" : "sent") padEverRegistered=\(padEverRegistered ? "yes" : "no") route=\(route)")
				if !skipNeutral {
					latest = NVSTGamepad()
					route = .xinput
					routeKnown = true
					teardownNeutralSend = true
					transmit()
					teardownNeutralSend = false
					detachHid()
				}
				for button in heldButtons {
					transmitRemote(NvstRemoteInput.mouseButton(button.wire, isPressed: false))
				}
			}
			heldButtons.removeAll()
			announcedBitmap = nil
			attachedHid = nil
			lastLoggedRoute = nil
			lastLoggedSentInput = nil
			sentInputGate = NVSTInputLogGate()
			lastLoggedSendDecision = nil
			capabilityApplied = false
			capabilityRead = false
			lastRequestedRoute = nil
			bundle = nil
			clock = nil
		}
	}

	private func transmit() {
		guard let bundle, let clock else {
			let hid = resolvedHidRoute()
			logSentInput(sent: false, path: "inactive", resolved: hid.map(String.init(describing:)) ?? "xinput", fellBack: route != .xinput && hid == nil, xinput: nil, hidReport: nil)
			return
		}
		if !capabilityRead, !teardownNeutralSend {
			logSendDecision(hid: nil, bitmap: nil, xinputSendCalled: false, xinputSendReturned: "notCalled", hidSendCalled: false, hidSendReturned: "notCalled")
			logSentInput(sent: false, path: "capabilityUnknown", resolved: "none", fellBack: false, xinput: nil, hidReport: nil)
			return
		}
		if !routeKnown, !teardownNeutralSend { return }
		if route == .none {
			transmitNoPad()
			return
		}
		let hid = resolvedHidRoute()
		let fellBack = route != .xinput && hid == nil
		let sentAs = hid.map(String.init(describing:)) ?? "xinput"
		let physical = route == .physicalDualSense ? "dualSense" : (route == .dualShock4 ? "dualShock4" : "none")
		let routeLine = "requested=\(route) resolved=\(sentAs) fellBackToXInput=\(fellBack) mask=\(capability.map { String($0.raw, radix: 16) } ?? "none") physical=\(physical) sentAs=\(sentAs)"
		if lastLoggedRoute != routeLine {
			NVSTDiagnosticLog.key("input route \(routeLine)")
			if fellBack { NVSTDiagnosticLog.key("input fallback requested=\(route) sentAs=xinput mask=\(capability.map { String($0.raw, radix: 16) } ?? "none")") }
			lastLoggedRoute = routeLine
		}
		let bitmap = hid == nil ? NvstGamepadPacket.connectedBitmap : NvstGamepadPacket.xinputBitmap(for: [])
		if announcedBitmap != bitmap {
			NVSTDiagnosticLog.key("descriptor bitmap \(announcedBitmap.map { String($0, radix: 16) } ?? "none") -> \(String(bitmap, radix: 16))")
			_ = bundle.sendControl(NvstInputActivation.deviceDescriptor(
				timestampMicroseconds: clock.elapsedMicroseconds(), connectedBitmap: bitmap))
			announcedBitmap = bitmap
			padEverRegistered = true
		}
		let requestedChanged = lastRequestedRoute != nil && lastRequestedRoute != route
		lastRequestedRoute = route
		if requestedChanged || attachedHid != hid {
			NVSTDiagnosticLog.key("hid registration \(attachedHid.map(String.init(describing:)) ?? "none") -> \(hid.map(String.init(describing:)) ?? "none") requestedChanged=\(requestedChanged ? "yes" : "no")")
			detachHid()
			if let hid { attachHid(hid) }
			attachedHid = hid
			if hid != nil { padEverRegistered = true }
			let product = hid.map { $0 == .dualSense ? NvstSonyHidReport.dualSenseProduct : NvstSonyHidReport.dualShock4Product }
			if let hid {
				NVSTDiagnosticLog.key("hid device attached=\(hid) product=\(product.map { String($0, radix: 16) } ?? "none") deviceId=\(NvstSonyHidReport.deviceId()) fellBackToXInput=\(fellBack) physical=\(physical) sentAs=\(sentAs)")
			} else {
				NVSTDiagnosticLog.key("hid device detached product=none deviceId=\(NvstSonyHidReport.deviceId()) fellBackToXInput=\(fellBack) physical=\(physical) sentAs=\(sentAs)")
			}
		}
		var packet: NvstGamepadPacket?
		var xinputSendCalled = false
		var xinputSendReturned = "notCalled"
		if hid == nil {
			sequence &+= 1
			let xinput = NvstGamepadPacket(sequence: sequence, timestampMicroseconds: clock.elapsedMicroseconds(),
				buttons: latest.buttons,
				leftTrigger: latest.leftTrigger,
				rightTrigger: latest.rightTrigger,
				leftStickX: latest.leftX,
				leftStickY: latest.leftY,
				rightStickX: latest.rightX,
				rightStickY: latest.rightY,
				connectedBitmap: bitmap)
			packet = xinput
			if let encoded = try? xinput.command.encoded {
				xinputSendCalled = true
				xinputSendReturned = bundle.sendInput(encoded) ? "true" : "false"
			}
			logSendDecision(hid: nil, bitmap: xinput.connectedBitmap, xinputSendCalled: xinputSendCalled, xinputSendReturned: xinputSendReturned, hidSendCalled: false, hidSendReturned: "notCalled")
			logSentInput(sent: true, path: "xinput", resolved: "xinput", fellBack: fellBack, xinput: xinput, hidReport: nil)
			return
		}
		guard let hid else { return }
		hidSequence &+= 1
		hidCounter &+= 1
		let sample = NvstSonyPadSample(buttons: latest.buttons, leftTrigger: latest.leftTrigger,
			rightTrigger: latest.rightTrigger, leftX: latest.leftX, leftY: latest.leftY,
			rightX: latest.rightX, rightY: latest.rightY, touchpadPressed: latest.touchpadPressed)
		let report = hid == .dualSense
			? NvstSonyHidReport.dualSense(sample, counter: hidCounter)
			: NvstSonyHidReport.dualShock4(sample, counter: hidCounter)
		let hidReport = NvstHidPassthrough.Report(deviceId: NvstSonyHidReport.deviceId(),
			kind: hid == .dualShock4 ? NvstSonyHidReport.dualShock4Interface : 0,
			reportType: 1, data: report)
		let command = hidReport.command(sequence: hidSequence, timestampMicroseconds: clock.elapsedMicroseconds())
		var hidSendCalled = false
		var hidSendReturned = "notCalled"
		if let encoded = try? command.encoded {
			hidSendCalled = true
			hidSendReturned = bundle.sendInput(encoded) ? "true" : "false"
		}
		logSendDecision(hid: hid, bitmap: nil, xinputSendCalled: false, xinputSendReturned: "notCalled", hidSendCalled: hidSendCalled, hidSendReturned: hidSendReturned)
		logSentInput(sent: true, path: "hid", resolved: String(describing: hid), fellBack: fellBack, xinput: packet, hidReport: report)
	}

	/// Records why this send happened and the real `sendInput` results. Logging only.
	private func logSendDecision(hid: NVSTInputRoute?, bitmap: UInt16?, xinputSendCalled: Bool, xinputSendReturned: String, hidSendCalled: Bool, hidSendReturned: String) {
		var reasons: [String] = []
		if teardownNeutralSend { reasons.append("teardownNeutral") }
		if !capabilityRead { reasons.append("capabilityUnknown") }
		if route != .xinput, capabilityRead, resolvedHidRoute() == nil { reasons.append("serverDisallowedHid") }
		if hid != nil { reasons.append("hidCompanionZeroXInput") }
		let reasonText = reasons.isEmpty ? "none" : reasons.joined(separator: "+")
		let bitmapText = bitmap.map { "0x\(String($0, radix: 16))" } ?? "none"
		let line = "input send decision reasons=\(reasonText) requested=\(route) capabilityApplied=\(capabilityApplied ? "yes" : "no") mask=\(capability.map { String($0.raw, radix: 16) } ?? "none") xinputSendCalled=\(xinputSendCalled ? "yes" : "no") xinputSendReturned=\(xinputSendReturned) xinputConnectedBitmap=\(bitmapText) hidSendCalled=\(hidSendCalled ? "yes" : "no") hidSendReturned=\(hidSendReturned) sendInputReturns=Bool"
		guard line != lastLoggedSendDecision else { return }
		lastLoggedSendDecision = line
		NVSTDiagnosticLog.notice("\(line) \(NVSTDiagnosticLog.monoStamp())")
	}

	/// Records the pad the gate received and the XInput sample or HID report that was sent.
	/// Logging only: the packet and report above are unchanged.
	private func logSentInput(sent: Bool, path: String, resolved: String, fellBack: Bool, xinput: NvstGamepadPacket?, hidReport: Data?) {
		var line = "input sent=\(sent ? "yes" : "no") path=\(path) requested=\(route) resolved=\(resolved) fellBackToXInput=\(fellBack ? "yes" : "no") received \(latest.diagnosticSummary())"
		if let xinput {
			line += " xinputButtons=0x\(String(format: "%04x", xinput.buttons)) xinputLeftX=\(xinput.leftStickX) xinputLeftY=\(xinput.leftStickY) xinputRightX=\(xinput.rightStickX) xinputRightY=\(xinput.rightStickY) xinputLeftTrigger=\(xinput.leftTrigger) xinputRightTrigger=\(xinput.rightTrigger)"
		}
		if let hidReport {
			let bytes = [UInt8](hidReport)
			let faceIndex = path == "hid" && resolved == "dualSense" ? 8 : 5
			let triggerIndex = resolved == "dualSense" ? 5 : 8
			if bytes.count > triggerIndex + 1, bytes.count > faceIndex {
				let face = bytes[faceIndex]
				line += " hidLeftX=\(bytes[1]) hidLeftY=\(bytes[2]) hidRightX=\(bytes[3]) hidRightY=\(bytes[4]) hidHat=\(face & 0x0f) hidFace=0x\(String(format: "%02x", face)) hidLeftTrigger=\(bytes[triggerIndex]) hidRightTrigger=\(bytes[triggerIndex + 1])"
			}
		}
		NVSTDiagnosticLog.noteInputSend(path: path)
		if let summary = NVSTDiagnosticLog.takeInputSummaryIfDue() {
			NVSTDiagnosticLog.notice("\(summary) \(NVSTDiagnosticLog.monoStamp())")
		}
		let discrete = "sent=\(sent) path=\(path) requested=\(route) resolved=\(resolved) fellBack=\(fellBack) buttons=\(latest.buttons) touchpad=\(latest.touchpadPressed)"
		guard sentInputGate.shouldLog(discrete: discrete, line: line) else { return }
		lastLoggedSentInput = line
		NVSTDiagnosticLog.notice("\(line) \(NVSTDiagnosticLog.monoStamp())")
	}

	/// No pad: detach a HID device if one was attached, and send no descriptor.
	private func transmitNoPad() {
		if lastRequestedRoute != NVSTInputRoute.none {
			NVSTDiagnosticLog.key("input route requested=none resolved=none sentAs=none")
			lastRequestedRoute = NVSTInputRoute.none
		}
		if attachedHid != nil {
			NVSTDiagnosticLog.key("hid registration \(attachedHid.map(String.init(describing:)) ?? "none") -> none")
			detachHid()
			attachedHid = nil
		}
		if let announcedBitmap, announcedBitmap != 0, let bundle, let clock {
			NVSTDiagnosticLog.key("descriptor bitmap \(String(announcedBitmap, radix: 16)) -> 0")
			_ = bundle.sendControl(NvstInputActivation.deviceDescriptor(
				timestampMicroseconds: clock.elapsedMicroseconds(), connectedBitmap: 0))
		}
		announcedBitmap = nil
		logSentInput(sent: false, path: "none", resolved: "none", fellBack: false, xinput: nil, hidReport: nil)
	}

	/// HID only when the seat advertised that controller type. Otherwise the sample stays on XInput.
	private func resolvedHidRoute() -> NVSTInputRoute? {
		NVSTInputRoute.resolvedHidRoute(route, capability: capability)
	}

	private func attachHid(_ route: NVSTInputRoute) {
		guard let clock else { return }
		let product = route == .dualSense ? NvstSonyHidReport.dualSenseProduct : NvstSonyHidReport.dualShock4Product
		let event = NvstHidPassthrough.ChangeEvent(deviceId: NvstSonyHidReport.deviceId(), change: .added,
			vendorId: NvstSonyHidReport.sonyVendor, productId: product)
		transmitRemote(event.packet)
	}

	private func detachHid() {
		guard let attachedHid, attachedHid != .xinput, clock != nil else { return }
		let product = attachedHid == .dualSense ? NvstSonyHidReport.dualSenseProduct : NvstSonyHidReport.dualShock4Product
		let event = NvstHidPassthrough.ChangeEvent(deviceId: NvstSonyHidReport.deviceId(), change: .removed,
			vendorId: NvstSonyHidReport.sonyVendor, productId: product)
		transmitRemote(event.packet)
	}
}

/// How this sample should reach the seat.
public enum NVSTInputRoute: Equatable, Sendable {
	case xinput
	/// No physical controller and the user chose not to use controls. No descriptor and no HID device.
	case none
	case dualShock4
	/// Virtual PlayStation layout with no physical controller. Resolves like a physical DualSense.
	case dualSense
	/// Physical DualSense. Native DualSense HID when the seat allows DualSense, otherwise DualShock 4 HID when the seat allows DualShock 4.
	case physicalDualSense

	/// Same HID decision the input gate uses. Nil means the sample stays on XInput.
	static func resolvedHidRoute(_ route: NVSTInputRoute, capability: NvstHidPassthrough.SeatCapability?) -> NVSTInputRoute? {
		switch route {
		case .xinput, .none: return nil
		case .dualShock4: return capability?.supportsDualShock4 == true ? .dualShock4 : nil
		case .dualSense, .physicalDualSense:
			if capability?.supportsDualSense == true { return .dualSense }
			if capability?.supportsDualShock4 == true { return .dualShock4 }
			return nil
		}
	}
}

// MARK: - Runner

struct NVSTRunnerEvents: Sendable {
	let frame: @Sendable (CVPixelBuffer) -> Void
	let haptics: @Sendable ([NvstHapticEvent]) -> Void
	let hidOutput: @Sendable (NvstHidPassthrough.Report) -> Void
	let stats: @Sendable (NVSTStats) -> Void
	let ended: @Sendable (NVSTEnd) -> Void
	let bundleChanged: @Sendable (NvstNativeBundle?) -> Void
	let inputActivated: @Sendable (NvstNativeBundle, NvstSessionClock, NvstHidPassthrough.SeatCapability?) -> Void
	let prepareHid: @Sendable (NvstHidPassthrough.SeatCapability?) -> UInt16
	let noteDescriptor: @Sendable (UInt16) -> Void
}

private struct NVSTVideoLiveness {
	enum Action: Equatable { case none, requestKeyframe, failed }
	private var lastProgressAt: UInt64
	private var lastDecoded: UInt64 = 0
	private var lastRequestAt: UInt64?

	init(now: UInt64) { lastProgressAt = now }

	mutating func observe(decoded: UInt64, now: UInt64) -> Action {
		if decoded > lastDecoded {
			lastDecoded = decoded
			lastProgressAt = now
			lastRequestAt = nil
			return .none
		}
		let age = now >= lastProgressAt ? now - lastProgressAt : 0
		if age >= 20_000_000_000 { return .failed }
		guard age >= 1_000_000_000 else { return .none }
		if let lastRequestAt, now >= lastRequestAt, now - lastRequestAt < 1_000_000_000 { return .none }
		lastRequestAt = now
		return .requestKeyframe
	}
}

/// Owns the NVST pieces for one session: RTSP, the Mjolnir video receiver, the decoder and the
/// DTLS/SCTP bundle (control, input, feedback, audio).
actor NVSTRunner {
	private let config: NVSTStreamConfig
	private let events: NVSTRunnerEvents
	private let clock = NvstSessionClock()
	private var reserver: NvstLocalBundleReserver?
	private var rtsp: NvstRtspSession?
	private var receiver: NvstMjolnirReceiver?
	private var bundle: NvstNativeBundle?
	private var decoder: NvstVideoToolboxDecoder?
	private var pipeline: NvstVideoPipeline?
	private let feedback = NvstFeedbackSender()
	private var stopped = false
	private var didFinish = false
	private var bundleGeneration: UInt64 = 0
	private var preparationError: Error?
	private var sampling: Task<Void, Never>?
	private var keepalive: Task<Void, Never>?
	private var qos: Task<Void, Never>?
	private var activatedInput = false
	/// Input activated while `rtsp` was still unset, so the capability read then was not the seat's.
	private var activatedBeforeRtsp = false
	private var qosSequence: UInt32 = 0
	private var lastQosBytes: UInt64 = 0
	private var lastDelay: UInt32 = 0
	private var lastRtpStatsFrame: UInt64 = 0
	private var lastControlStatsAt: Date?
	private var lastKeyframeRequestAt: Date?
	private var videoLiveness = NVSTVideoLiveness(now: DispatchTime.now().uptimeNanoseconds)

	init(config: NVSTStreamConfig, events: NVSTRunnerEvents) {
		self.config = config
		self.events = events
	}

	func start() async throws {
		guard !stopped else { throw CancellationError() }
		clock.start()
		let reserver = NvstLocalBundleReserver(bundleProvider: { [weak self] handoff, micOffered in
			await self?.prepareBundle(handoff: handoff, microphoneOffered: micOffered)
		})
		self.reserver = reserver
		let input = NvstRtspNegotiationInput(sessionID: config.sessionID, rtspsEndpoints: config.rtspsEndpoints,
			resolution: "\(config.width)x\(config.height)", fps: config.fps, codec: config.codec.rawValue,
			bitrateKbps: config.maxBitrateKbps, maximumBitrateKbps: config.maxBitrateKbps,
			colorQuality: config.hdr ? "10bit_420" : "8bit_420", hdrEnabled: config.hdr, audioChannelCount: 2, rtcpOnSctp: true,
			disablesOwdCongestionControl: false, vsyncMode: .adaptive,
			announceOverrides: [("x-nv-vqos[0].dfc.enable", "0")])
		do {
			let negotiated = try await NvstRtspNegotiator(reserver: reserver, onProgress: { _ in }).negotiate(input,
				onVideoReady: { [weak self] handoff in
					guard let self else { throw CancellationError() }
					try await self.startVideo(handoff)
				}, onAnnounceReady: { [weak self] _ in await self?.punchBeforePlay() })
			if stopped || didFinish || Task.isCancelled {
				await negotiated.release("cancelled")
				throw CancellationError()
			}
			rtsp = negotiated
			NVSTDiagnosticLog.notice("hid timing event=rtspAssigned capabilityEmpty=\(negotiated.hidCapability == nil ? "yes" : "no") \(NVSTDiagnosticLog.monoStamp())")
			applyHidCapabilityAfterRtsp()
			if let preparationError { throw preparationError }
			videoLiveness = NVSTVideoLiveness(now: DispatchTime.now().uptimeNanoseconds)
			sampling = Task { [weak self] in
				while !Task.isCancelled {
					await self?.sample()
					do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
				}
			}
		} catch {
			await close()
			throw error
		}
	}

	private func prepareBundle(handoff: NVSTVideoHandoff, microphoneOffered: Bool) async -> NvstBundleReservation? {
		guard !stopped else { return nil }
		do {
			let nativeBundle = NvstNativeBundle(handoff: handoff, identity: try NvstDtlsIdentity(),
				audioChannelCount: 2, startsAudioDevice: false, logger: nil)
			bundle = nativeBundle
			let generation = bundleGeneration
			feedback.configure(channelWriter: { [weak nativeBundle] data in _ = nativeBundle?.sendFeedback(data) },
							   senderSSRC: NvstVideoReceiver.clientSSRC, mediaSSRC: 0)
			nativeBundle.onControlChannelOpen = { [weak self] in Task { await self?.ifCurrent(generation) { $0.controlOpened() } } }
			nativeBundle.onPartiallyReliableControlOpen = { [weak self] in Task { await self?.ifCurrent(generation) { $0.qosOpened() } } }
			nativeBundle.onFeedbackChannelOpen = { [weak self] in Task { await self?.ifCurrent(generation) { $0.feedbackOpened() } } }
			nativeBundle.onInputProtocolNegotiated = { [weak self] _ in Task { await self?.ifCurrent(generation) { $0.activateInput() } } }
			nativeBundle.onSeatTermination = { [weak self] event in
				Task { await self?.ifCurrent(generation) { $0.finish(NVSTEnd(termination: event)) } }
			}
			nativeBundle.onFailure = { [weak self] reason in
				Task { await self?.ifCurrent(generation) { $0.finish(.failed(reason)) } }
			}
			let haptics = events.haptics
			nativeBundle.onHapticEvents = { events in haptics(events) }
			let hidOutput = events.hidOutput
			nativeBundle.onHidOutput = { report in hidOutput(report) }
			// Only when the rig offered mic carriage on the bundle, or ANNOUNCE would claim one it never asked for.
			// Starts muted; setMicrophoneLive opens it.
			let microphone = config.microphone && microphoneOffered
				? NvstNativeBundle.MicrophoneSetup(volume: 1, initiallyEnabled: false) : nil
			let identity = try await nativeBundle.prepare(microphone: microphone, audioChannelCount: 2)
			guard !stopped else { nativeBundle.close(); return nil }
			pipeline?.attach(bundle: nativeBundle)
			events.bundleChanged(nativeBundle)
			return NvstBundleReservation(bundlePort: identity.bundlePort, mjolnirPort: handoff.mjolnirUDPPort ?? handoff.clientUDPPort,
				localAddress: identity.localAddress, iceCredentials: reserver?.localIceCredentials,
				dtlsFingerprint: identity.dtlsFingerprint, microphoneNegotiated: nativeBundle.microphoneNegotiation.negotiated,
				microphoneSenderSsrc: nativeBundle.microphoneNegotiation.senderSsrc)
		} catch { preparationError = error; return nil }
	}

	private func startVideo(_ handoff: NVSTVideoHandoff) throws {
		guard !stopped else { throw CancellationError() }
		if let preparationError { throw preparationError }
		// Video must be armed before ANNOUNCE. The bundle identity is prepared during ANNOUNCE,
		// then attached to this pipeline before PLAY begins.
		bundleGeneration &+= 1
		receiver?.stop(); pipeline?.stop(); decoder?.invalidate()
		if bundle != nil { events.bundleChanged(nil) }
		bundle?.close(); bundle = nil
		keepalive?.cancel(); keepalive = nil; qos?.cancel(); qos = nil
		feedback.stop(); activatedInput = false; activatedBeforeRtsp = false
		preparationError = nil; lastQosBytes = 0; lastDelay = 0; qosSequence = 0
		lastKeyframeRequestAt = nil; lastRtpStatsFrame = 0; lastControlStatsAt = nil

		let decoder = NvstVideoToolboxDecoder(codec: handoff.codec, requiresTenBit444: false)
		self.decoder = decoder
		let frame = events.frame
		decoder.onPixelBuffer = { pixelBuffer, _, _ in frame(pixelBuffer) }
		let pipeline = NvstVideoPipeline(decoder: decoder, clock: clock,
			frameTimeMicroseconds: UInt32(1_000_000 / max(1, config.fps)),
			displayVsyncMicroseconds: UInt32(1_000_000 / max(1, config.fps)),
			logger: nil, mediaSink: nil,
			onKeyframeNeeded: { [weak self] in Task { await self?.requestKeyframe() } },
			onFatalDecodeError: { [weak self] reason in Task { await self?.finish(.failed(reason)) } })
		self.pipeline = pipeline
		pipeline.attach(bundle: bundle)
		let descriptor = reserver?.takeMjolnirDescriptor() ?? -1
		let receiver = try NvstMjolnirReceiver(handoff: handoff, sendsReceiverReports: false, existingDescriptor: descriptor)
		self.receiver = receiver
		receiver.onAccessUnit = { unit in pipeline.submit(unit) }
		receiver.onRecoveryNeeded = { [weak self] _ in Task { await self?.requestKeyframe() } }
		feedback.setReportProvider { [weak receiver] in receiver?.receiverReportBlock() }
		try receiver.start()
	}

	private func punchBeforePlay() async {
		receiver?.beginHolePunch()
		try? await Task.sleep(nanoseconds: 60_000_000)
	}

	private func ifCurrent(_ generation: UInt64, _ action: @Sendable (isolated NVSTRunner) -> Void) {
		guard !stopped, generation == bundleGeneration else { return }
		action(self)
	}

	private func controlOpened() {
		guard !stopped, keepalive == nil else { return }
		_ = bundle?.sendControl(.windowStateChange())
		_ = bundle?.sendControl(.systemStateChange())
		requestKeyframe()
		keepalive = Task { [weak self] in
			while !Task.isCancelled {
				await self?.sendKeepalive()
				do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
			}
		}
	}

	private func sendKeepalive() {
		guard !stopped else { return }
		_ = bundle?.sendControl(.pingBackAck(streamValue: UInt32(truncatingIfNeeded: receiver?.feedbackCounters.framesEmitted ?? 0)))
	}

	private func feedbackOpened() {
		guard !stopped else { return }
		if let ssrc = receiver?.stats.boundSSRC { feedback.updateMediaSSRC(ssrc) }
		feedback.start()
	}

	private func qosOpened() {
		guard !stopped, qos == nil else { return }
		qos = Task { [weak self] in
			while !Task.isCancelled {
				await self?.sendQos()
				do { try await Task.sleep(nanoseconds: UInt64(NvstQosReport.interval * 1_000_000_000)) } catch { return }
			}
		}
	}

	private func sendQos() {
		guard !stopped, let bundle, let receiver else { return }
		let counters = receiver.feedbackCounters
		let stats = receiver.stats
		qosSequence &+= 1
		let delay = UInt32(clamping: Int(Double(stats.lastJitter) * 1_000_000 / 90_000))
		let delta = counters.bytesReceived >= lastQosBytes ? counters.bytesReceived - lastQosBytes : 0
		let report = NvstQosReport(sequence: qosSequence, framesReceived: UInt32(truncatingIfNeeded: counters.framesEmitted),
			bytesReceived: UInt32(truncatingIfNeeded: counters.bytesReceived),
			linkCapabilityKbps: UInt16(clamping: max(Int(NvstQosReport.defaultLinkCapabilityKbps), config.maxBitrateKbps)),
			rtpTimestamp: counters.lastRtpTimestamp, previousBytesReceived: UInt32(truncatingIfNeeded: lastQosBytes),
			delayMicroseconds: delay, delayTrendMicroseconds: delay > lastDelay ? delay - lastDelay : lastDelay - delay,
			intervalBits: UInt32(clamping: delta * 8), isWarmedUp: clock.elapsedMicroseconds() >= 1_900_000)
		_ = bundle.sendPartiallyReliableControl(report.command)
		lastQosBytes = counters.bytesReceived; lastDelay = delay
		if stats.framesEmitted >= lastRtpStatsFrame + NvstRtpStatsReport.frameInterval {
			lastRtpStatsFrame = stats.framesEmitted
			let frame = UInt32(truncatingIfNeeded: stats.framesEmitted)
			let report = NvstRtpStatsReport(frameNumber: frame, totalReceivedPackets: stats.authenticatedPackets,
				outOfOrderPackets: UInt32(clamping: stats.outOfOrderPackets), dropEvents: UInt32(clamping: stats.recoveries),
				latePackets: UInt32(clamping: stats.latePackets), droppedPackets: UInt32(clamping: stats.droppedPackets),
				recoveredPackets: UInt32(clamping: stats.recoveredPackets), maxDropBurstLength: stats.maxLossBurst,
				maxWaitingQueueDepth: stats.maxReorderDepth, duplicatePackets: UInt32(clamping: stats.duplicatePackets),
				micChatSentDataBytes: bundle.microphoneSentBytes)
			_ = bundle.sendPartiallyReliableControl(report.command)
			_ = bundle.sendPartiallyReliableControl(NvstRtpNackStatsReport(frameNumber: frame).command)
		}
		if lastControlStatsAt.map({ Date().timeIntervalSince($0) >= NvstControlChannelStatsReport.transmitInterval }) ?? true {
			let stats = bundle.controlChannelStats
			_ = bundle.sendPartiallyReliableControl(NvstControlChannelStatsReport(timestampMicroseconds: clock.elapsedMicroseconds(),
				totalMessagesSent: stats.totalSent, totalMessagesFailed: stats.totalFailed, totalBytesSent: stats.totalBytes,
				commands: stats.commands).command)
			lastControlStatsAt = Date()
		}
	}

	private func activateInput() {
		guard !stopped, !activatedInput, let bundle, bundle.isInputReady else { return }
		activatedInput = true
		_ = bundle.sendControl(NvstInputActivation.enableInput(counter: 1, isEnabled: false))
		let rtspAssigned = rtsp != nil
		if !rtspAssigned { activatedBeforeRtsp = true }
		let capability = rtsp?.hidCapability
		NVSTDiagnosticLog.notice("hid timing event=activateInput rtspAssigned=\(rtspAssigned ? "yes" : "no") capabilityEmpty=\(capability == nil ? "yes" : "no") readRtspBeforeAssign=\(rtspAssigned ? "no" : "yes") \(NVSTDiagnosticLog.monoStamp())")
		// Capability is unread until the RTSP session is stored. Do not treat that as a finished read.
		// The first gamepad descriptor is sent by the input gate once the capability and the route are both known.
		if rtspAssigned { _ = events.prepareHid(capability) }
		_ = bundle.sendControl(NvstInputActivation.mouseCursorCapture(isEnabled: true))
		_ = bundle.sendControl(NvstInputActivation.mimicRemoteCursor(isEnabled: true))
		_ = bundle.sendControl(.windowStateChange()); _ = bundle.sendControl(.systemStateChange())
		_ = bundle.sendControl(NvstInputActivation.enableInput(counter: UInt32(clamping: (pipeline?.snapshot.frameAcksSent ?? 0) + 1)))
		let haptics = NvstRemoteInput.framed(NvstRemoteInput.hapticsState(enabled: true),
			framing: .enveloped, sequence: 0, timestampMicroseconds: clock.elapsedMicroseconds())
		_ = bundle.sendControl(NvstControlCommand(code: .remoteInput, payload: haptics))
		events.inputActivated(bundle, clock, capability)
	}

	/// Input can activate before `negotiate()` returns and `rtsp` is stored. That activation did not
	/// read the seat capability and did not send a gamepad descriptor. Once the session is stored,
	/// read the capability and let the input gate send the descriptor for the decided route.
	/// A capability that is still absent after the session is stored keeps the existing fallback.
	private func applyHidCapabilityAfterRtsp() {
		guard activatedInput, activatedBeforeRtsp, let bundle, bundle.isInputReady else { return }
		activatedBeforeRtsp = false
		let capability = rtsp?.hidCapability
		_ = events.prepareHid(capability)
		events.inputActivated(bundle, clock, capability)
	}

	func requestKeyframe() {
		guard !stopped, lastKeyframeRequestAt.map({ Date().timeIntervalSince($0) >= 0.25 }) ?? true else { return }
		lastKeyframeRequestAt = Date()
		// A PLI on an unopened feedback channel can be discarded silently, so the explicit IDR
		// command on the reliable control channel goes first, with UDP as the fallback.
		if bundle?.sendControl(.idrRequest()) != true { receiver?.requestKeyframe() }
		if bundle?.isFeedbackChannelOpen == true {
			if let ssrc = receiver?.stats.boundSSRC { feedback.updateMediaSSRC(ssrc) }
			try? feedback.sendKeyframeRequestNow()
			feedback.requestKeyframe()
		}
	}

	private func sample() async {
		guard !stopped, let receiver, let decoder, let pipeline else { return }
		let stats = receiver.stats
		if let ssrc = stats.boundSSRC { feedback.updateMediaSSRC(ssrc) }
		let decoded = decoder.decodedFrameCount
		switch videoLiveness.observe(decoded: decoded, now: DispatchTime.now().uptimeNanoseconds) {
		case .none: break
		case .requestKeyframe: requestKeyframe()
		case .failed:
			finish(.failed(bundle?.isControlChannelOpen == true
				? "The stream stopped sending video."
				: "Couldn't connect to the game's stream."))
			return
		}
		let counters = receiver.feedbackCounters
		var ping = receiver.roundTripMilliseconds
		if ping < 0, let rtsp { ping = await rtsp.controlRoundTripMilliseconds() }
		guard !stopped else { return }
		let size = (decoder.decodedResolution ?? "").split(separator: "x").compactMap { Int($0) }
		events.stats(NVSTStats(framesDecoded: Int(clamping: decoded), bytesReceived: Int(clamping: counters.bytesReceived),
			packetsLost: Int(clamping: stats.finalizedLossPackets),
			packetsReceived: Int(clamping: stats.authenticatedPackets),
			framesLost: Int(clamping: stats.abandonedFrames &+ decoder.failedFrameCount),
			width: size.count == 2 ? size[0] : 0, height: size.count == 2 ? size[1] : 0,
			decodeMs: pipeline.snapshot.decodeP50Milliseconds, pingMs: max(0, ping)))
	}

	private func finish(_ end: NVSTEnd) {
		guard !stopped, !didFinish else { return }
		didFinish = true
		events.ended(end)
		Task { await self.close() }
	}

	func close() async {
		guard !stopped else { return }
		stopped = true
		bundleGeneration &+= 1
		sampling?.cancel(); sampling = nil
		keepalive?.cancel(); keepalive = nil
		qos?.cancel(); qos = nil
		feedback.stop()
		receiver?.stop(); receiver = nil
		pipeline?.stop(); pipeline?.attach(bundle: nil); pipeline = nil
		bundle?.close(); bundle = nil
		// Hardware teardown can wait for output callbacks; keep it off the main actor.
		decoder?.invalidate(); decoder = nil
		reserver?.release(); reserver = nil
		let session = rtsp; rtsp = nil
		await session?.release("client closed")
	}
}
