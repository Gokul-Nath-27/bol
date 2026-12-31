import Foundation

@MainActor
public final class RemoteBridge {
	public struct Status: Equatable {
		public var isRunning: Bool
		public var port: UInt16
		public var hosts: [String]
		public var hasTailscale: Bool
		public var problem: String?

		public init(isRunning: Bool, port: UInt16, hosts: [String], hasTailscale: Bool, problem: String? = nil) {
			self.isRunning = isRunning
			self.port = port
			self.hosts = hosts
			self.hasTailscale = hasTailscale
			self.problem = problem
		}
	}

	public static let loopback = "127.0.0.1"

	private let vault: TokenVault
	private let hub = EventHub()
	private let prompts = PromptTracker()
	public let phone: PhoneBroker
	private let server: HTTPServer
	private let log: (String) -> Void
	private var port: UInt16 = 0
	private var isRunning = false
	private var problem: String?
	private var refresher: Timer?

	public init(
		backend: RemoteBackend, vault: TokenVault, uploadsDirectory: URL, voice: RemoteVoice? = nil,
		phoneTiming: PhoneTiming = PhoneTiming(), log: @escaping (String) -> Void
	) {
		self.vault = vault
		self.log = log
		phone = PhoneBroker(hub: hub, timing: phoneTiming, log: log)
		let router = RemoteRouter(
			vault: vault, limiter: RateLimiter(), backend: backend, prompts: prompts,
			attachments: AttachmentStore(directory: uploadsDirectory), hub: hub, phone: phone, voice: voice, log: log)
		server = HTTPServer(router: router, hub: hub, log: log)
	}

	public func start(port: UInt16) {
		if isRunning, self.port == port { return }
		stop()
		self.port = port
		isRunning = true
		problem = nil
		refresh()
		refresher = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
			MainActor.assumeIsolated { self?.refresh() }
		}
	}

	public func stop() {
		refresher?.invalidate()
		refresher = nil
		server.stop()
		phone.reset()
		isRunning = false
		problem = nil
	}

	public func status() -> Status {
		Status(
			isRunning: isRunning, port: port, hosts: server.boundHosts,
			hasTailscale: LocalAddresses.tailscaleIPv4() != nil, problem: problem)
	}

	/// The Keychain may ask the user first, so it is read off the main thread.
	public func pairingURI(name: String) async -> Result<String, TokenProblem> {
		let vault = vault
		let token = await Self.offMain { vault.token() }
		let host = LocalAddresses.tailscaleIPv4() ?? Self.loopback
		return token.map { RemotePairing.uri(host: host, port: port, token: $0, name: name) }
	}

	@discardableResult
	public func regenerateToken() async -> Result<String, TokenProblem> {
		let vault = vault
		return await Self.offMain { vault.regenerate() }
	}

	private nonisolated static func offMain<T>(_ work: @escaping () -> T) async -> T {
		await withCheckedContinuation { done in
			DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: work()) }
		}
	}

	public var hasPendingPrompt: Bool { prompts.hasPending }

	public func registerPrompt(clientId: String, text: String, isVoice: Bool) -> PromptDTO {
		prompts.register(clientId: clientId, text: text, isVoice: isVoice).prompt
	}

	public func publishStatus(_ status: StatusEventDTO) { hub.publish(.status(status)) }
	public func publishTask(_ task: TaskDTO) { hub.publish(.task(task)) }
	public func publishInbox(_ item: InboxItemDTO) { hub.publish(.inbox(item)) }

	public func publishActivity(label: String) {
		if let event = prompts.activity(label: label) { hub.publish(.promptActivity(event)) }
	}

	public func publishNarration(text: String) {
		if let event = prompts.narration(text: text) { hub.publish(.promptText(event)) }
	}

	@discardableResult
	public func publishReply(text: String, isError: Bool, delegated: Bool) -> Bool {
		guard let event = prompts.result(text: text, isError: isError, delegated: delegated) else { return false }
		hub.publish(.promptResult(event))
		return true
	}

	/// The brain is done: see `PromptTracker.settle`.
	public func settlePrompts() {
		for event in prompts.settle() { hub.publish(.promptResult(event)) }
	}

	public func cancelPrompts() {
		for event in prompts.cancelAll() { hub.publish(.promptResult(event)) }
	}

	private func refresh() {
		guard isRunning else { return }
		var wanted = [Self.loopback]
		if let tailscale = LocalAddresses.tailscaleIPv4() { wanted.append(tailscale) }
		for host in server.boundHosts where !wanted.contains(host) { server.unbind(host: host) }
		server.bind(hosts: wanted, port: port) { [weak self] host, reason in
			Task { @MainActor in self?.problem = "\(host): \(reason)" }
		}
	}
}
