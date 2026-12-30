import Combine
import Foundation

final class MissionModel: ObservableObject {
	static let shared = MissionModel()

	@Published private(set) var tasks: [MissionTask] = []
	@Published var filter = ""
	@Published var selectedId: String?
	@Published var replyingId: String?

	var onReply: (_ id: String, _ text: String) -> Void = { _, _ in }
	var onStop: (_ id: String) -> Void = { _ in }
	var onOpenThread: (_ id: String) -> Void = { _ in }
	var onChange: () -> Void = {}

	private var liveIds: Set<String> = []
	private var unreadIds: Set<String> = []
	private var closedIds: Set<String> = []
	private var subscription: AnyCancellable?
	private let file: URL

	init(file: URL = Constants.tasksFile) {
		self.file = file
	}

	func observe(inbox: InboxModel) {
		subscription = inbox.$unread.receive(on: DispatchQueue.main).sink { [weak self] items in
			self?.setUnread(taskIds: Set(items.compactMap(\.taskId)))
		}
	}

	func load() {
		let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
		let records = TaskIndex.records(text: text)
		var byId = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
		let recordIds = Set(records.map(\.taskId))
		for record in records where !liveIds.contains(record.taskId) {
			byId[record.taskId] = MissionTask(record: record)
		}
		for id in byId.keys where !recordIds.contains(id) && !liveIds.contains(id) { byId[id] = nil }
		replace(tasks: Array(byId.values))
	}

	func apply(job: String, name: String, update: MissionUpdate, sessionId: String? = nil, now: Date = Date()) {
		var current = tasks.first { $0.id == job } ?? MissionTask(id: job, name: name, now: now)
		current.name = name
		var update = update
		if update.activityAt == nil { update.activityAt = now }
		let wasRunning = current.state == .running
		current.apply(update)
		if update.state == .running, !wasRunning { current.startedAt = now }
		if let sessionId { current.sessionId = sessionId }
		liveIds.insert(job)
		upsert(current)
	}

	func markRunningFailed(reason: String, now: Date = Date()) {
		var changed = tasks
		for index in changed.indices where changed[index].state == .running {
			changed[index].state = .failed
			changed[index].step = reason
			changed[index].activityAt = now
		}
		replace(tasks: changed)
	}

	func setUnread(taskIds: Set<String>) {
		unreadIds = taskIds
		replace(tasks: tasks)
	}

	func reply(id: String, text: String, now: Date = Date()) {
		let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return }
		apply(
			job: id, name: task(id: id)?.name ?? "",
			update: MissionUpdate(state: .running, step: "Working on your reply"), now: now)
		replyingId = nil
		onReply(id, trimmed)
	}

	func retry(id: String, now: Date = Date()) {
		guard let current = task(id: id) else { return }
		apply(
			job: id, name: current.name, update: MissionUpdate(state: .running, step: "Retrying", question: ""),
			now: now)
		onReply(id, "Please retry.")
	}

	func close(id: String) {
		guard let current = task(id: id) else { return }
		if current.state == .running { onStop(id) }
		closedIds.insert(id)
		replace(tasks: tasks)
	}

	func jumpToNext() {
		selectedId = MissionOrder.nextNeedingMe(tasks: tasks, after: selectedId)
	}

	func task(id: String) -> MissionTask? { tasks.first { $0.id == id } }

	var attentionCount: Int { MissionOrder.attentionCount(tasks: tasks) }

	func summaryText(now: Date = Date()) -> String { MissionSummary.text(tasks: tasks, now: now) }

	private func upsert(_ task: MissionTask) {
		var all = tasks
		if let index = all.firstIndex(where: { $0.id == task.id }) { all[index] = task } else { all.append(task) }
		replace(tasks: all)
	}

	private func replace(tasks all: [MissionTask]) {
		var marked = all
		for index in marked.indices {
			marked[index].isUnread = unreadIds.contains(marked[index].id)
			marked[index].isClosed = closedIds.contains(marked[index].id)
		}
		tasks = marked
		onChange()
	}
}
