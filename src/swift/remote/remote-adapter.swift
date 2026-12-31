import AppKit
import Foundation
import RemoteBridge

@MainActor
final class RemoteAdapter: RemoteBackend {
	private nonisolated(unsafe) unowned let controller: Controller
	private var brainState = "starting"
	private var isActive = false
	private(set) lazy var bridge = RemoteBridge(
		backend: self,
		vault: TokenVault(
			store: KeychainTokenStore(),
			digestFile: TokenDigestFile(url: Constants.bolDirectory.appendingPathComponent("remote-token.sha256")),
			log: { Log.info(message: $0) }),
		uploadsDirectory: Constants.bolDirectory.appendingPathComponent("remote-uploads"),
		voice: RemoteVoiceAdapter(
			config: { [unowned controller] in controller.config }, isFaked: Controller.isSpeechFaked,
			onListening: { [unowned controller] in controller.phoneIsListening($0) }),
		log: { Log.info(message: $0) })

	nonisolated init(controller: Controller) { self.controller = controller }

	/// Something the menu bar shows about the phone changed.
	var onPhoneChange: (() -> Void)?

	/// The phone as the app shows it. When it was last seen survives a restart of Bol, which also tells whether
	/// a phone was ever paired.
	nonisolated func phoneStatus() -> PhoneStatus {
		var status = MainActor.assumeIsolated { bridge.phone.status() }
		if status.lastSeenMs == nil {
			status.lastSeenMs = UserDefaults.standard.object(forKey: Self.lastSeenKey) as? Int64
		} else {
			UserDefaults.standard.set(status.lastSeenMs, forKey: Self.lastSeenKey)
		}
		return status
	}

	nonisolated var hasTailscale: Bool { MainActor.assumeIsolated { bridge.status().hasTailscale } }

	private nonisolated static let lastSeenKey = "phoneLastSeenMs"

	private func wirePhone() {
		bridge.phone.onChange = { [weak self] status in
			DispatchQueue.main.async {
				Log.info(message: "phone: \(status.isConnected ? "linked, \(status.tools.count) tools" : "offline")")
				self?.controller.brain.phoneStatus(status)
				self?.onPhoneChange?()
			}
		}
	}

	private func runPhone(id: String, tool: String, v: Int, args: JSONValue) {
		guard isActive else {
			controller.brain.phoneResult(
				id: id,
				outcome: PhoneOutcome(
					text: "Remote access is off on this Mac, so the phone can't be reached.", isError: true))
			return
		}
		Log.info(message: "phone: \(id) \(tool)")
		let broker = bridge.phone
		Task {
			let outcome = await broker.run(tool: tool, version: v, args: args)
			Log.info(message: "phone: \(id) \(tool) \(outcome.logLine)")
			await MainActor.run { self.controller.brain.phoneResult(id: id, outcome: outcome) }
		}
	}

	var deviceName: String { Host.current().localizedName ?? "Mac" }

	nonisolated func apply(config: Config) {
		MainActor.assumeIsolated {
			if config.isRemoteEnabled {
				if !isActive { wirePhone() }
				isActive = true
				bridge.start(port: UInt16(clamping: config.remotePort))
			} else if isActive {
				isActive = false
				bridge.stop()
			}
			onPhoneChange?()
		}
	}

	nonisolated func observe(event: BrainBridge.Event) {
		MainActor.assumeIsolated { handle(event: event) }
	}

	nonisolated func claim(reply text: String, isError: Bool, isDelegated: Bool) -> Bool {
		MainActor.assumeIsolated {
			isActive && bridge.publishReply(text: text, isError: isError, delegated: isDelegated)
		}
	}

	nonisolated func added(item: InboxItem) {
		MainActor.assumeIsolated {
			guard isActive else { return }
			bridge.publishInbox(Self.dto(item: item))
		}
	}

	nonisolated func settle() {
		MainActor.assumeIsolated { if isActive { bridge.settlePrompts() } }
	}

	nonisolated func cancelPrompts() {
		MainActor.assumeIsolated { if isActive { bridge.cancelPrompts() } }
	}

	/// The phone is there to answer for this Mac.
	nonisolated var isPhoneLinked: Bool {
		MainActor.assumeIsolated { isActive && bridge.phone.status().isConnected }
	}

	private func handle(event: BrainBridge.Event) {
		switch event {
		case .phone(let id, let tool, let v, let args):
			return runPhone(id: id, tool: tool, v: v, args: args)
		case .ready:
			controller.brain.phoneStatus(isActive ? bridge.phone.status() : .offline)
		default:
			break
		}
		guard isActive else { return }
		switch event {
		case .tool(let name, let summary, nil):
			bridge.publishActivity(label: HUD.describe(tool: name, summary: summary).label)
		case .narration(let text, nil):
			bridge.publishNarration(text: text)
		case .mission(let job, _, _, _):
			if let task = controller.missionModel.task(id: job) { bridge.publishTask(Self.dto(task: task)) }
			bridge.publishStatus(statusEvent())
		case .ready:
			brainState = "ready"
			bridge.publishStatus(statusEvent())
		case .restarted:
			brainState = "restarting"
			bridge.publishStatus(statusEvent())
		default:
			break
		}
	}

	private func statusEvent() -> StatusEventDTO {
		StatusEventDTO(brain: brainState, runningTasks: runningCount, unread: controller.unreadItems.count)
	}

	private var runningCount: Int { controller.missionModel.tasks.filter { $0.state == .running }.count }

	// MARK: RemoteBackend

	func status() -> StatusDTO {
		StatusDTO(
			version: UpdateChecker.currentVersion, brain: brainState, runningTasks: runningCount,
			unread: controller.unreadItems.count)
	}

	func send(text: String, files: [URL]) { controller.sendFromRemote(text: text, files: files) }

	func interrupt() { controller.interruptFromRemote() }

	func tasks() -> [TaskDTO] {
		controller.missionModel.tasks.filter { !$0.isClosed }.sorted { $0.activityAt > $1.activityAt }
			.map(Self.dto(task:))
	}

	func task(id: String) -> TaskDetailDTO? {
		guard let task = controller.missionModel.task(id: id) else { return nil }
		let result = controller.store.items.last { $0.taskId == id && $0.state != .superseded }?.text
		return TaskDetailDTO(task: Self.dto(task: task), result: result)
	}

	func stop(taskId: String) -> Bool {
		guard controller.missionModel.task(id: taskId) != nil else { return false }
		controller.stop(task: taskId)
		return true
	}

	func message(taskId: String, text: String) -> Bool {
		guard controller.missionModel.task(id: taskId) != nil else { return false }
		controller.missionModel.reply(id: taskId, text: text)
		return true
	}

	func inbox(unreadOnly: Bool) -> [InboxItemDTO] {
		let items = unreadOnly ? controller.store.unread : controller.store.items.filter { $0.state != .superseded }
		return items.sorted { $0.createdAt > $1.createdAt }.prefix(100).map {
			var dto = Self.dto(item: $0)
			dto.isTold = controller.toldAloud.contains($0.id)
			return dto
		}
	}

	func dismiss(inboxId: String) -> Bool {
		guard controller.store.item(id: inboxId) != nil else { return false }
		controller.dismiss(item: inboxId)
		return true
	}

	// MARK: Mapping

	nonisolated static func dto(task: MissionTask) -> TaskDTO {
		TaskDTO(
			id: task.id, name: task.name, state: task.state.rawValue, step: task.step, question: task.question,
			startedAt: milliseconds(task.startedAt), activityAt: milliseconds(task.activityAt), tokens: task.tokens,
			costUsd: task.costUsd, isUnread: task.isUnread)
	}

	nonisolated static func dto(item: InboxItem) -> InboxItemDTO {
		InboxItemDTO(
			id: item.id, taskId: item.taskId, name: item.name, text: item.text, isError: item.isError,
			state: item.state.rawValue, createdAt: milliseconds(item.createdAt))
	}

	private nonisolated static func milliseconds(_ date: Date) -> Int64 {
		Int64((date.timeIntervalSince1970 * 1000).rounded())
	}
}
