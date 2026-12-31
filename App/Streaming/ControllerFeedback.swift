import CoreHaptics
import GameController
import NVSTKit
import os
import QuartzCore

/// Rumble from the game, played on the controller's motors, or on the phone itself when
/// there's no controller (on-screen controls) or the controller has no motors (e.g. a clamp
/// like the Backbone).
///
/// Call from the main thread unless noted.
final class ControllerFeedback {
	/// The Rumble setting
	var rumbleEnabled = true {
		didSet {
			let enabled = rumbleEnabled
			queue.async { self.motorsEnabled = enabled; if !enabled { self.silence() } }
		}
	}

	/// The Phone haptics setting: how strongly the phone plays rumble, 0...1
	var phoneHapticsScale: Float = 1 {
		didSet {
			let scale = phoneHapticsScale
			queue.async { self.phoneScale = scale; self.flushPhone() }
		}
	}

	/// The Controller vibration setting: how strongly a controller's motors play rumble, 0...1
	var controllerVibrationScale: Float = 1 {
		didSet {
			let scale = controllerVibrationScale
			queue.async { self.controllerScale = scale }
		}
	}

	/// The Rumble updates setting: most updates per second to each controller motor
	/// (100 or more: no limit)
	var controllerRumbleRate: Double = 25 {
		didSet {
			let interval = controllerRumbleRate >= 100 ? 0 : 1 / max(1, controllerRumbleRate)
			queue.async {
				self.controllerInterval = interval
				self.handles.forEach { $0.minInterval = interval }
			}
		}
	}

	private let queue = DispatchQueue(label: "iPlayNow.controller-feedback", qos: .userInteractive)

	// Main thread
	private var controller: GCController?

	// Feedback queue
	private var handles: [Motor] = []
	/// The phone's own haptics, when the controller has none
	private var phone: Motor?
	/// What rumble wants, per side (level, sharpness); the phone plays the strongest
	private var rumbleOut: [(Float, Float)] = [(0, 0.5), (0, 0.5)]
	private var motorsEnabled = true
	/// Set on the feedback queue when a controller is attached. Logging only.
	private var attachedController = false
	private var phoneScale: Float = 1
	private var controllerScale: Float = 1
	private var controllerInterval: CFTimeInterval = 1.0 / 25

	/// When rumble updates went to the controller, for ControllerInput's "went quiet" log
	private static let controllerUpdateTimes = OSAllocatedUnfairLock(initialState: [CFTimeInterval]())

	/// Any thread
	fileprivate static func recordControllerUpdate(at time: CFTimeInterval) {
		controllerUpdateTimes.withLock { times in
			times.append(time)
			// ~10 s at the default rate
			if times.count > 512 { times.removeFirst(times.count - 256) }
		}
	}

	/// Rumble updates sent to the controller between two `CACurrentMediaTime()`s. Any thread.
	static func controllerUpdates(from start: CFTimeInterval, to end: CFTimeInterval) -> Int {
		controllerUpdateTimes.withLock { times in times.reduce(0) { $0 + ($1 >= start && $1 < end ? 1 : 0) } }
	}

	// MARK: - Controller

	func attach(_ controller: GCController?) {
		detach()
		self.controller = controller
		let haptics = controller?.haptics
		let localities = haptics?.supportedLocalities ?? []
		if controller == nil {
			NVSTDiagnosticLog.key("rumble feedback attach controller=none")
		} else if haptics == nil {
			NVSTDiagnosticLog.key("rumble feedback attach haptics=none")
		}
		let summary: String = queue.sync {
			attachedController = controller != nil
			if let haptics {
				if localities.contains(.leftHandle) && localities.contains(.rightHandle) {
					handles = [.leftHandle, .rightHandle].compactMap { Motor(haptics: haptics, locality: $0, queue: queue) }
				}
				if handles.count != 2 {
					handles = [Motor(haptics: haptics, locality: .default, queue: queue)].compactMap { $0 }
				}
			}
			handles.forEach { $0.minInterval = controllerInterval }
			if handles.isEmpty { phone = Motor.phone(queue: queue) }
			return "\(handles.count) rumble motor(s), phone haptics \(phone != nil ? "yes" : "no"), controller haptics [\(localities.map(\.rawValue).sorted().joined(separator: ", "))]"
		}
		log.notice("Feedback: \(summary, privacy: .public)")
		NVSTDiagnosticLog.key("rumble feedback ready \(summary)")
	}

	/// Stops the motors and lets go of the controller
	func detach() {
		controller = nil
		queue.sync {
			NVSTDiagnosticLog.key("rumble feedback stopped handles=\(handles.count) phone=\(phone != nil ? "yes" : "no")")
			(handles + [phone].compactMap { $0 }).forEach { $0.stop() }
			handles = []
			phone = nil
			rumbleOut = [(0, 0.5), (0, 0.5)]
		}
	}

	/// Silences anything the last session left running
	func reset() {
		queue.async { self.silence() }
	}

	// MARK: - Rumble (any thread)

	/// Xbox-style rumble: low = heavy low-frequency motor (left), high = light high-frequency motor (right), 0...1
	func rumble(low: Float, high: Float) {
		queue.async {
			self.drive(left: low, right: high, sharpness: (0.3, 0.8))
		}
	}

	/// Queue
	private func drive(left: Float, right: Float, sharpness: (Float, Float)) {
		guard motorsEnabled, !handles.isEmpty || phone != nil else {
			let reason: String
			if !motorsEnabled { reason = "rumbleDisabled" }
			else if !attachedController { reason = "noController" }
			else { reason = "noHapticsOrMotor" }
			log.notice("rumble drive skipped reason=\(reason, privacy: .public) motorsEnabled=\(self.motorsEnabled, privacy: .public) handles=\(self.handles.count, privacy: .public) phone=\(self.phone != nil, privacy: .public)")
			NVSTDiagnosticLog.keyOnly("rumble drive skipped reason=\(reason) motorsEnabled=\(motorsEnabled) handles=\(handles.count) phone=\(phone != nil ? "yes" : "no")")
			return
		}
		log.notice("rumble drive applied left=\(left, privacy: .public) right=\(right, privacy: .public) handles=\(self.handles.count, privacy: .public) phone=\(self.phone != nil, privacy: .public)")
		let l = min(1, max(0, left))
		let r = min(1, max(0, right))
		rumbleOut = [(l, sharpness.0), (r, sharpness.1)]
		if phone != nil {
			flushPhone()
		} else if handles.count == 2 {
			let leftIntensity = l * controllerScale
			let rightIntensity = r * controllerScale
			handles[0].set(intensity: leftIntensity, sharpness: sharpness.0)
			handles[1].set(intensity: rightIntensity, sharpness: sharpness.1)
		} else {
			let total = l + r
			let blended = total > 0 ? (sharpness.0 * l + sharpness.1 * r) / total : 0.5
			handles[0].set(intensity: max(l, r) * controllerScale, sharpness: blended)
		}
	}

	/// Queue. One actuator for everything: play whatever is strongest right now.
	private func flushPhone() {
		guard let phone else { return }
		let strongest = rumbleOut.max { $0.0 < $1.0 } ?? (0, 0.5)
		phone.set(intensity: motorsEnabled ? strongest.0 * phoneScale : 0, sharpness: strongest.1)
	}

	/// Queue
	private func silence() {
		rumbleOut = [(0, 0.5), (0, 0.5)]
		(handles + [phone].compactMap { $0 }).forEach { $0.set(intensity: 0, sharpness: 0.5) }
	}
}

/// One haptic actuator: a continuous event whose intensity (and, on the phone,
/// sharpness) is changed as values arrive, which is cheaper than scheduling
/// new patterns. Used only on the feedback queue.
///
/// Controller engines are driven the way SDL drives them: one endless event,
/// intensity only, played only while there's something to feel. The phone gets
/// a looping pattern with sharpness as well.
private final class Motor {
	private let engine: CHHapticEngine
	private let queue: DispatchQueue
	private let name: String
	/// A game controller's actuator rather than the phone's Taptic Engine
	private let isController: Bool
	private var player: CHHapticPatternPlayer?
	/// The player is running (controllers stop it at zero)
	private var playing = false
	private var intensity: Float = 0
	/// What the controller last got (-1: nothing yet)
	private var sentIntensity: Float = -1
	private var lastSent: CFTimeInterval = 0
	private var sendScheduled = false
	/// Updates that arrived while a rate-limited send was already scheduled. Logging only.
	private var droppedByRateLimit = 0
	private var lastMotorLog = ""
	/// Shortest gap between updates to a controller (the Rumble updates setting).
	/// Each update is a Bluetooth packet to the controller, on the same link as its input,
	/// and games can change rumble every frame; sending them all can starve the controller's
	/// input for seconds. Rumble motors can't follow faster anyway.
	var minInterval: CFTimeInterval = 1.0 / 25
	private var sharpness: Float = 0.5
	private var needsRestart = false
	private var lastRestart: CFTimeInterval = 0
	private var stopped = false
	private var loggedError = false

	convenience init?(haptics: GCDeviceHaptics, locality: GCHapticsLocality, queue: DispatchQueue) {
		guard let engine = haptics.createEngine(withLocality: locality) else {
			log.error("Haptics (\(locality.rawValue, privacy: .public)): the controller has no engine for it")
			NVSTDiagnosticLog.key("rumble engine create failed locality=\(locality.rawValue) error=noEngine")
			return nil
		}
		NVSTDiagnosticLog.key("rumble engine create ok locality=\(locality.rawValue)")
		self.init(engine: engine, name: locality.rawValue, isController: true, queue: queue)
	}

	/// The phone's Taptic Engine, if it has one
	static func phone(queue: DispatchQueue) -> Motor? {
		guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return nil }
		do {
			let engine = try CHHapticEngine()
			// Don't touch the audio session the game audio runs on
			engine.playsHapticsOnly = true
			return Motor(engine: engine, name: "phone", isController: false, queue: queue)
		} catch {
			log.error("Phone haptics: \(error.localizedDescription, privacy: .public)")
			NVSTDiagnosticLog.key("rumble engine create failed locality=phone error=\(error.localizedDescription)")
			return nil
		}
	}

	init?(engine: CHHapticEngine, name: String, isController: Bool, queue: DispatchQueue) {
		self.engine = engine
		self.queue = queue
		self.name = name
		self.isController = isController
		engine.isAutoShutdownEnabled = false
		// Interruptions (backgrounding, a server reset): start again on the next update
		engine.stoppedHandler = { [weak self] _ in queue.async { self?.needsRestart = true } }
		engine.resetHandler = { [weak self] in queue.async { self?.needsRestart = true } }
		do {
			try start()
			NVSTDiagnosticLog.key("rumble player create ok locality=\(name)")
		} catch {
			log.error("Haptics (\(name, privacy: .public)): \(error.localizedDescription, privacy: .public)")
			NVSTDiagnosticLog.key("rumble player create failed locality=\(name) error=\(error.localizedDescription)")
			return nil
		}
	}

	private func start() throws {
		try engine.start()
		playing = false
		if isController {
			sentIntensity = -1
			let event = CHHapticEvent(
				eventType: .hapticContinuous,
				parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: 1)],
				relativeTime: 0, duration: TimeInterval(GCHapticDurationInfinite))
			player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
			try update()
			return
		}
		let event = CHHapticEvent(
			eventType: .hapticContinuous,
			parameters: [
				CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
				CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5),
			], relativeTime: 0, duration: 30)
		let player = try engine.makeAdvancedPlayer(with: CHHapticPattern(events: [event], parameters: []))
		player.loopEnabled = true
		try player.sendParameters(parameters, atTime: CHHapticTimeImmediate)
		try player.start(atTime: CHHapticTimeImmediate)
		self.player = player
		playing = true
	}

	private var parameters: [CHHapticDynamicParameter] {
		[
			CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0),
			// Added to the event's 0.5
			CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: sharpness - 0.5, relativeTime: 0),
		]
	}

	/// Sends the current values to the player
	private func update() throws {
		guard let player else { return }
		guard isController else {
			return try player.sendParameters(parameters, atTime: CHHapticTimeImmediate)
		}
		sentIntensity = intensity
		let wasPlaying = playing
		guard intensity > 0 else {
			if playing {
				playing = false
				try player.stop(atTime: CHHapticTimeImmediate)
			}
			logMotor(intensity: intensity, player: wasPlaying ? "stopped" : "stopped")
			return
		}
		if !playing {
			try player.start(atTime: CHHapticTimeImmediate)
			playing = true
		}
		try player.sendParameters(
			[CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0)],
			atTime: CHHapticTimeImmediate)
		logMotor(intensity: intensity, player: wasPlaying ? "updated" : "started")
	}

	/// Sends the current values; to a controller at most every `minInterval`,
	/// with the latest values going out when the interval is up
	private func send() {
		guard isController else { return apply() }
		guard intensity != sentIntensity else { return }
		let now = CACurrentMediaTime()
		let wait = lastSent + minInterval - now
		guard wait <= 0 else {
			guard !sendScheduled else {
				droppedByRateLimit += 1
				return
			}
			sendScheduled = true
			queue.asyncAfter(deadline: .now() + wait) { [weak self] in
				guard let self else { return }
				self.sendScheduled = false
				guard self.ensureRunning() else { return }
				self.send()
			}
			return
		}
		lastSent = now
		ControllerFeedback.recordControllerUpdate(at: now)
		apply()
	}

	private func apply() {
		do {
			try update()
		} catch {
			NVSTDiagnosticLog.keyOnly("rumble update threw locality=\(name) error=\(error.localizedDescription)")
			logOnce(error)
		}
	}

	/// Only the first failure, so a broken actuator doesn't flood the log
	private func logOnce(_ error: Error) {
		guard !loggedError else { return }
		loggedError = true
		log.error("Haptics (\(self.name, privacy: .public)) update failed: \(error.localizedDescription, privacy: .public)")
	}

	/// Restarts after an interruption, at most once a second
	private func ensureRunning() -> Bool {
		guard !stopped else { return false }
		guard needsRestart else { return true }
		let now = CACurrentMediaTime()
		guard now - lastRestart > 1 else { return false }
		lastRestart = now
		player = nil
		do {
			try start()
			needsRestart = false
			NVSTDiagnosticLog.key("rumble player recreated locality=\(name)")
			return true
		} catch {
			NVSTDiagnosticLog.key("rumble player recreate failed locality=\(name) error=\(error.localizedDescription)")
			return false
		}
	}

	/// Records the intensity passed to `set`, after the controller vibration multiplier. Logging only.
	func logMotor(intensity: Float, player: String) {
		let line = "rumble motor locality=\(name) intensity=\(intensity) player=\(player) dropped=\(droppedByRateLimit)"
		guard line != lastMotorLog else { return }
		lastMotorLog = line
		log.notice("\(line, privacy: .public)")
		NVSTDiagnosticLog.rememberKey(line)
	}

	func set(intensity: Float, sharpness: Float) {
		let intensity = min(1, max(0, intensity))
		let sharpness = min(1, max(0, sharpness))
		// Each change is a packet to the controller: skip ones you couldn't feel,
		// but always stop, or a small leftover level keeps the motor running
		let stopping = intensity == 0 && self.intensity > 0
		guard stopping || abs(intensity - self.intensity) > 0.01 || abs(sharpness - self.sharpness) > 0.03 else { return }
		self.intensity = intensity
		self.sharpness = sharpness
		guard ensureRunning() else { return }
		send()
	}

	func stop() {
		stopped = true
		NVSTDiagnosticLog.key("rumble player stopped locality=\(name)")
		if playing { try? player?.stop(atTime: CHHapticTimeImmediate) }
		playing = false
		player = nil
		engine.stop()
	}
}
