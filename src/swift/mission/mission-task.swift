import Carbon.HIToolbox
import Foundation

enum MissionState: String, Equatable {
	case running
	case needsInput = "needs_input"
	case blocked
	case failed
	case done
}

enum Mission {
	static let quietMinutes = 5
	static let defaultShortcut = Shortcut(keyCode: kVK_ANSI_M, modifiers: [.command, .shift])
	static let menuBarWidthLimit = 9
}

struct MissionUpdate: Equatable {
	var state: MissionState?
	var step: String?
	var question: String?
	var account: String?
	var tokens: Int?
	var costUsd: Double?
	var activityAt: Date?

	init(
		state: MissionState? = nil, step: String? = nil, question: String? = nil, account: String? = nil,
		tokens: Int? = nil, costUsd: Double? = nil, activityAt: Date? = nil
	) {
		self.state = state
		self.step = step
		self.question = question
		self.account = account
		self.tokens = tokens
		self.costUsd = costUsd
		self.activityAt = activityAt
	}

	init(json: [String: Any]) {
		state = (json["state"] as? String).flatMap(MissionState.init(rawValue:))
		step = json["step"] as? String
		question = json["question"] as? String
		account = json["account"] as? String
		tokens = (json["tokens"] as? NSNumber)?.intValue
		costUsd = (json["costUsd"] as? NSNumber)?.doubleValue
		activityAt = (json["activityAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
	}
}

struct MissionTask: Identifiable, Equatable {
	let id: String
	var name: String
	var state: MissionState
	var step: String
	var question: String
	var startedAt: Date
	var activityAt: Date
	var account: String?
	var tokens: Int
	var costUsd: Double
	var sessionId: String?
	var threadId: String?
	var isUnread = false

	var isWaiting: Bool { state == .needsInput || state == .blocked }

	func isQuiet(now: Date, minutes: Int = Mission.quietMinutes) -> Bool {
		state == .running && now.timeIntervalSince(activityAt) >= Double(minutes) * 60
	}

	func quietMinutes(now: Date) -> Int { Int(now.timeIntervalSince(activityAt) / 60) }

	var shownLine: String {
		if isWaiting, !question.isEmpty { return question }
		return step
	}

	mutating func apply(_ update: MissionUpdate) {
		if let state = update.state { self.state = state }
		if let step = update.step { self.step = step }
		if let question = update.question { self.question = question }
		if let account = update.account { self.account = account }
		if let tokens = update.tokens { self.tokens = tokens }
		if let costUsd = update.costUsd { self.costUsd = costUsd }
		if let activityAt = update.activityAt { self.activityAt = activityAt }
	}

	init(record: TaskIndex.Record) {
		let update = record.mission
		id = record.taskId
		name = record.name
		state = update.state ?? .done
		step = update.step ?? ""
		question = update.question ?? ""
		startedAt = record.at
		activityAt = update.activityAt ?? record.at
		account = update.account
		tokens = update.tokens ?? 0
		costUsd = update.costUsd ?? 0
		sessionId = record.sessionId
		threadId = record.threadId
	}

	init(id: String, name: String, now: Date = Date()) {
		self.id = id
		self.name = name
		state = .running
		step = "Starting"
		question = ""
		startedAt = now
		activityAt = now
		tokens = 0
		costUsd = 0
	}
}
