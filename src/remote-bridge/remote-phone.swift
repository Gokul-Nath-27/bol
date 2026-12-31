import Foundation

public struct PhoneStatus: Equatable, Sendable {
	public var isConnected: Bool
	public var tools: [PhoneToolDTO]
	public var isLocked: Bool
	public var hasOverlay: Bool
	public var lastSeenMs: Int64?
	/// Kept while the phone is away.
	public var appVersion: String?
	public var issues: [PhoneIssueDTO] = []
	public var battery: Battery?

	/// As the phone last mentioned it; it is never asked just for this.
	public struct Battery: Equatable, Sendable {
		public var percent: Int
		public var atMs: Int64

		public init(percent: Int, atMs: Int64) {
			self.percent = percent
			self.atMs = atMs
		}
	}

	public static let offline = PhoneStatus(isConnected: false, tools: [], isLocked: false, hasOverlay: false)
}

public struct PhoneOutcome: Equatable, Sendable {
	public var text: String
	public var isError: Bool
	/// A base64 JPEG of the phone's screen, passed on in memory only.
	public var image: String?

	public init(text: String, isError: Bool, image: String? = nil) {
		self.text = text
		self.isError = isError
		self.image = image
	}

	/// For the log: never what a tool read, since that can be messages, contacts or the screen.
	public var logLine: String { isError ? "failed: \(text.prefix(200))" : "done" }
}

public struct PhoneTiming {
	public var acceptMs: Int64 = 5_000
	public var runMs: Int64 = 20_000
	public var fileMs: Int64 = 60_000
	public var confirmMs: Int64 = 45_000
	public var graceMs: Int64 = 20_000
	public var fileLinkMs: Int64 = 600_000

	public init() {}
}

public final class PhoneBroker {
	public static let openFileTool = "phone_open_file"

	private struct Device {
		var hello: PhoneHelloDTO
		var helloAt: Int64
		var isStreaming: Bool
		var droppedAt: Int64?
	}

	private final class Pending {
		let command: PhoneCommandDTO
		var isDelivered = false
		var isAccepted = false
		var deadline: Int64
		let finish: (PhoneOutcome) -> Void

		init(command: PhoneCommandDTO, finish: @escaping (PhoneOutcome) -> Void) {
			self.command = command
			self.deadline = command.deadline
			self.finish = finish
		}
	}

	private let hub: EventHub
	private let timing: PhoneTiming
	private let clock: () -> Int64
	private let log: (String) -> Void
	private let lock = NSLock()
	private let queue = DispatchQueue(label: "bol.remote.phone")
	private var device: Device?
	private var lastSeenMs: Int64?
	private var pending: [String: Pending] = [:]
	private var sequence = 0
	private var lastReported = PhoneStatus.offline
	let files: PhoneFileLinks
	public var onChange: ((PhoneStatus) -> Void)?

	init(
		hub: EventHub, timing: PhoneTiming = PhoneTiming(), clock: @escaping () -> Int64 = RemoteClock.nowMs,
		log: @escaping (String) -> Void = { _ in }
	) {
		self.hub = hub
		self.timing = timing
		self.clock = clock
		self.log = log
		files = PhoneFileLinks(lifetimeMs: timing.fileLinkMs, clock: clock)
		hub.onDeviceStream = { [weak self] device, isOpen in self?.streamChanged(device: device, isOpen: isOpen) }
	}

	public func status() -> PhoneStatus {
		lock.lock()
		defer { lock.unlock() }
		return currentStatus()
	}

	func hello(_ hello: PhoneHelloDTO) {
		lock.lock()
		let isStreaming = hub.hasStream(device: hello.deviceId)
		device = Device(
			hello: hello, helloAt: clock(), isStreaming: isStreaming, droppedAt: isStreaming ? nil : clock())
		lastSeenMs = clock()
		let undelivered = isStreaming ? pending.values.filter { !$0.isDelivered } : []
		lock.unlock()
		let battery = hello.battery.map { ", battery \($0)%" } ?? ""
		log("phone: hello from \(hello.deviceId) v\(hello.appVersion), \(hello.tools.count) tools\(battery)")
		for item in undelivered { deliver(item) }
		if !isStreaming { scheduleGraceCheck() }
		notifyIfChanged()
	}

	func streamChanged(device id: String, isOpen: Bool) {
		lock.lock()
		guard device?.hello.deviceId == id else { return lock.unlock() }
		device?.isStreaming = isOpen
		device?.droppedAt = isOpen ? nil : clock()
		lastSeenMs = clock()
		let undelivered = isOpen ? pending.values.filter { !$0.isDelivered } : []
		lock.unlock()
		log("phone: stream \(isOpen ? "opened" : "closed")")
		for item in undelivered { deliver(item) }
		if !isOpen { scheduleGraceCheck() }
		notifyIfChanged()
	}

	func reset() {
		lock.lock()
		device = nil
		let all = Array(pending.values)
		pending = [:]
		lock.unlock()
		for item in all { item.finish(PhoneOutcome(text: "Remote access was turned off on the Mac.", isError: true)) }
		notifyIfChanged()
	}

	public func run(tool: String, version: Int, args: JSONValue) async -> PhoneOutcome {
		await withCheckedContinuation { continuation in
			start(tool: tool, version: version, args: args) { continuation.resume(returning: $0) }
		}
	}

	func start(tool: String, version: Int, args: JSONValue, finish: @escaping (PhoneOutcome) -> Void) {
		let status = self.status()
		guard status.isConnected else { return finish(offlineOutcome(lastSeen: status.lastSeenMs)) }
		guard status.tools.contains(PhoneToolDTO(name: tool, v: version)) else {
			return finish(PhoneOutcome(text: "The phone doesn't offer \(tool) right now.", isError: true))
		}
		var args = args
		var budget = timing.runMs
		if tool == Self.openFileTool, args["path"]?.string == nil {
			return finish(PhoneOutcome(text: "phone_open_file needs a path.", isError: true))
		}
		if let path = args["path"]?.string {
			do {
				let offer = try files.offer(path: path)
				args = Self.replacing(args, key: "path", with: offer)
				budget = timing.fileMs
			} catch {
				return finish(PhoneOutcome(text: "\(error)", isError: true))
			}
		}
		lock.lock()
		sequence += 1
		let command = PhoneCommandDTO(
			id: "p-\(sequence)-\(UUID().uuidString.prefix(6).lowercased())", tool: tool, v: version, args: args,
			deadline: clock() + budget)
		let item = Pending(command: command, finish: finish)
		pending[command.id] = item
		lock.unlock()
		log("phone: \(command.id) \(tool) sent")
		deliver(item)
		after(ms: timing.acceptMs) { [weak self] in self?.checkAccepted(id: command.id) }
		after(ms: budget) { [weak self] in self?.checkDeadline(id: command.id) }
	}

	@discardableResult
	func report(id: String, result: PhoneResultDTO) -> Bool {
		lock.lock()
		guard let item = pending[id] else {
			lock.unlock()
			return false
		}
		switch result.state {
		case .accepted:
			item.isAccepted = true
			lock.unlock()
			return true
		case .needsConfirm:
			item.isAccepted = true
			item.deadline = clock() + timing.confirmMs
			lock.unlock()
			after(ms: timing.confirmMs) { [weak self] in self?.checkDeadline(id: id) }
			return true
		case .done, .failed, .denied:
			pending[id] = nil
			lock.unlock()
			log("phone: \(id) \(result.state.rawValue)\(result.error.map { ": \($0)" } ?? "")")
			item.finish(Self.outcome(result))
			return true
		}
	}

	private func deliver(_ item: Pending) {
		lock.lock()
		let target = currentStatus().isConnected ? device?.hello.deviceId : nil
		lock.unlock()
		guard let target, hub.send(.phoneCommand(item.command), toDevice: target) > 0 else { return }
		lock.lock()
		item.isDelivered = true
		lock.unlock()
	}

	private func checkAccepted(id: String) {
		lock.lock()
		guard let item = pending[id], !item.isAccepted else { return lock.unlock() }
		pending[id] = nil
		lock.unlock()
		log("phone: \(id) not accepted in time")
		item.finish(
			PhoneOutcome(text: "The phone didn't respond; it may be asleep or offline.", isError: true))
	}

	private func checkDeadline(id: String) {
		lock.lock()
		guard let item = pending[id], clock() >= item.deadline else { return lock.unlock() }
		pending[id] = nil
		lock.unlock()
		log("phone: \(id) timed out")
		item.finish(PhoneOutcome(text: "The phone didn't finish in time.", isError: true))
	}

	private func scheduleGraceCheck() {
		after(ms: timing.graceMs + 50) { [weak self] in self?.notifyIfChanged() }
	}

	private func notifyIfChanged() {
		lock.lock()
		let status = currentStatus()
		var comparable = status
		comparable.lastSeenMs = lastReported.lastSeenMs
		comparable.battery = lastReported.battery
		let isChanged = comparable != lastReported
		if isChanged { lastReported = status }
		let notify = onChange
		lock.unlock()
		if isChanged { notify?(status) }
	}

	private func currentStatus() -> PhoneStatus {
		guard let device else {
			return PhoneStatus(
				isConnected: false, tools: [], isLocked: false, hasOverlay: false, lastSeenMs: lastSeenMs)
		}
		let isPresent = device.isStreaming || device.droppedAt.map { clock() - $0 < timing.graceMs } ?? false
		guard isPresent else {
			return PhoneStatus(
				isConnected: false, tools: [], isLocked: false, hasOverlay: false, lastSeenMs: lastSeenMs,
				appVersion: device.hello.appVersion)
		}
		return PhoneStatus(
			isConnected: true, tools: device.hello.tools, isLocked: device.hello.locked,
			hasOverlay: device.hello.overlay, lastSeenMs: clock(), appVersion: device.hello.appVersion,
			issues: device.hello.issues ?? [],
			battery: device.hello.battery.map { PhoneStatus.Battery(percent: $0, atMs: device.helloAt) })
	}

	private func after(ms: Int64, _ work: @escaping () -> Void) {
		queue.asyncAfter(deadline: .now() + .milliseconds(Int(ms)), execute: work)
	}

	private func offlineOutcome(lastSeen: Int64?) -> PhoneOutcome {
		guard let lastSeen else {
			return PhoneOutcome(text: "The phone is offline: it hasn't connected to this Mac.", isError: true)
		}
		let minutes = max(0, (clock() - lastSeen) / 60_000)
		let ago = minutes < 1 ? "under a minute ago" : minutes == 1 ? "1 minute ago" : "\(minutes) minutes ago"
		return PhoneOutcome(text: "The phone is offline, last seen \(ago).", isError: true)
	}

	static func outcome(_ result: PhoneResultDTO) -> PhoneOutcome {
		switch result.state {
		case .done:
			var text = "Done on the phone."
			var screen: String?
			var image: String?
			if case .object(var fields)? = result.result {
				if let message = fields.removeValue(forKey: "message")?.string { text = message }
				screen = fields.removeValue(forKey: "screen")?.string
				image = fields.removeValue(forKey: "screenshot")?.string
				if !fields.isEmpty { text += " " + JSONValue.object(fields).compactText }
			}
			if let screen { text += "\n" + screen }
			return PhoneOutcome(text: text, isError: false, image: image)
		case .denied:
			return PhoneOutcome(text: "Not allowed on the phone: \(result.error ?? "denied").", isError: true)
		default:
			return PhoneOutcome(text: "Failed on the phone: \(result.error ?? "unknown error").", isError: true)
		}
	}

	private static func replacing(_ args: JSONValue, key: String, with offer: PhoneFileOfferDTO) -> JSONValue {
		guard case .object(var fields) = args else { return args }
		fields[key] = nil
		fields["file"] = .object([
			"fileId": .string(offer.fileId), "name": .string(offer.name), "mime": .string(offer.mime),
			"bytes": .number(Double(offer.bytes)), "sha256": .string(offer.sha256),
		])
		return .object(fields)
	}
}
