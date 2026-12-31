import Foundation

public final class PromptTracker {
	public static let keepLimit = 100

	private let lock = NSLock()
	private var prompts: [String: PromptDTO] = [:]
	private var order: [String] = []
	private var byClient: [String: String] = [:]
	private var pending: [String] = []
	private var sent: Set<String> = []

	public init() {}

	public func register(clientId: String, text: String, isVoice: Bool) -> (prompt: PromptDTO, isNew: Bool) {
		lock.lock()
		defer { lock.unlock() }
		if let id = byClient[clientId], let existing = prompts[id] { return (existing, false) }
		let prompt = PromptDTO(
			id: UUID().uuidString.lowercased(), text: text, isVoice: isVoice,
			status: pending.isEmpty ? .working : .queued)
		prompts[prompt.id] = prompt
		order.append(prompt.id)
		byClient[clientId] = prompt.id
		pending.append(prompt.id)
		trim()
		return (prompt, true)
	}

	public func prompt(id: String) -> PromptDTO? {
		lock.lock()
		defer { lock.unlock() }
		return prompts[id]
	}

	/// The brain has this one: from now on it can be settled.
	public func markSent(id: String) {
		lock.lock()
		defer { lock.unlock() }
		sent.insert(id)
	}

	/// The brain has nothing left to do, so requests still waiting were answered together with the one before them.
	/// Without this they would take the replies to whatever is asked next.
	public func settle() -> [PromptResultDTO] {
		lock.lock()
		defer { lock.unlock() }
		let settled = pending.filter { sent.contains($0) }
		pending.removeAll { sent.contains($0) }
		sent = []
		return settled.map { id in
			prompts[id]?.status = .done
			prompts[id]?.reply = ""
			prompts[id]?.activity = nil
			return PromptResultDTO(promptId: id, text: "", isError: false, delegated: false)
		}
	}

	public var hasPending: Bool {
		lock.lock()
		defer { lock.unlock() }
		return !pending.isEmpty
	}

	public func activity(label: String) -> PromptActivityDTO? {
		lock.lock()
		defer { lock.unlock() }
		guard let id = pending.first else { return nil }
		prompts[id]?.status = .working
		prompts[id]?.activity = label
		return PromptActivityDTO(promptId: id, label: label)
	}

	public func narration(text: String) -> PromptTextDTO? {
		lock.lock()
		defer { lock.unlock() }
		guard let id = pending.first else { return nil }
		prompts[id]?.status = .working
		return PromptTextDTO(promptId: id, text: text)
	}

	public func result(text: String, isError: Bool, delegated: Bool) -> PromptResultDTO? {
		lock.lock()
		defer { lock.unlock() }
		guard let id = pending.first else { return nil }
		pending.removeFirst()
		sent.remove(id)
		prompts[id]?.status = isError ? .failed : .done
		prompts[id]?.reply = text
		prompts[id]?.isError = isError
		prompts[id]?.delegated = delegated
		prompts[id]?.activity = nil
		if let next = pending.first { prompts[next]?.status = .working }
		return PromptResultDTO(promptId: id, text: text, isError: isError, delegated: delegated)
	}

	public func cancelAll() -> [PromptResultDTO] {
		lock.lock()
		defer { lock.unlock() }
		let cancelled = pending
		pending = []
		sent = []
		return cancelled.map { id in
			prompts[id]?.status = .cancelled
			prompts[id]?.activity = nil
			return PromptResultDTO(promptId: id, text: "Stopped.", isError: false, delegated: false)
		}
	}

	private func trim() {
		while order.count > Self.keepLimit, let oldest = order.first, !pending.contains(oldest) {
			order.removeFirst()
			prompts[oldest] = nil
			byClient = byClient.filter { $0.value != oldest }
		}
	}
}
