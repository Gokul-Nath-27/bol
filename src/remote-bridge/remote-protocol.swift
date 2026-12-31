import Foundation

public enum RemoteAPI {
	public static let version = 3
	public static let prefix = "/v1"
	public static let defaultPort: Int = 8765
	public static let maxUploadBytes = 25 * 1024 * 1024
	public static let maxPromptCharacters = 20_000
	public static let replayCapacity = 200
}

public struct StatusDTO: Codable, Equatable {
	public var app: String
	public var version: String
	public var api: Int
	public var brain: String
	public var runningTasks: Int
	public var unread: Int
	public var serverTime: Int64

	public init(
		app: String = "Bol", version: String, api: Int = RemoteAPI.version, brain: String, runningTasks: Int,
		unread: Int, serverTime: Int64 = RemoteClock.nowMs()
	) {
		self.app = app
		self.version = version
		self.api = api
		self.brain = brain
		self.runningTasks = runningTasks
		self.unread = unread
		self.serverTime = serverTime
	}
}

public struct TaskDTO: Codable, Equatable {
	public var id: String
	public var name: String
	public var state: String
	public var step: String
	public var question: String
	public var startedAt: Int64
	public var activityAt: Int64
	public var tokens: Int
	public var costUsd: Double
	public var isUnread: Bool

	public init(
		id: String, name: String, state: String, step: String, question: String, startedAt: Int64,
		activityAt: Int64, tokens: Int, costUsd: Double, isUnread: Bool
	) {
		self.id = id
		self.name = name
		self.state = state
		self.step = step
		self.question = question
		self.startedAt = startedAt
		self.activityAt = activityAt
		self.tokens = tokens
		self.costUsd = costUsd
		self.isUnread = isUnread
	}
}

public struct TaskDetailDTO: Codable, Equatable {
	public var task: TaskDTO
	public var result: String?

	public init(task: TaskDTO, result: String?) {
		self.task = task
		self.result = result
	}

	private enum Key: String, CodingKey {
		case id, name, state, step, question, startedAt, activityAt, tokens, costUsd, isUnread, result
	}

	public init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: Key.self)
		task = TaskDTO(
			id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
			state: try c.decode(String.self, forKey: .state), step: try c.decode(String.self, forKey: .step),
			question: try c.decode(String.self, forKey: .question),
			startedAt: try c.decode(Int64.self, forKey: .startedAt),
			activityAt: try c.decode(Int64.self, forKey: .activityAt),
			tokens: try c.decode(Int.self, forKey: .tokens), costUsd: try c.decode(Double.self, forKey: .costUsd),
			isUnread: try c.decode(Bool.self, forKey: .isUnread))
		result = try c.decodeIfPresent(String.self, forKey: .result)
	}

	public func encode(to encoder: Encoder) throws {
		var c = encoder.container(keyedBy: Key.self)
		try c.encode(task.id, forKey: .id)
		try c.encode(task.name, forKey: .name)
		try c.encode(task.state, forKey: .state)
		try c.encode(task.step, forKey: .step)
		try c.encode(task.question, forKey: .question)
		try c.encode(task.startedAt, forKey: .startedAt)
		try c.encode(task.activityAt, forKey: .activityAt)
		try c.encode(task.tokens, forKey: .tokens)
		try c.encode(task.costUsd, forKey: .costUsd)
		try c.encode(task.isUnread, forKey: .isUnread)
		try c.encodeIfPresent(result, forKey: .result)
	}
}

public struct InboxItemDTO: Codable, Equatable {
	public var id: String
	public var taskId: String?
	public var name: String
	public var text: String
	public var isError: Bool
	public var state: String
	public var createdAt: Int64
	/// This Mac has said it aloud, by itself or in a summary, so the phone needn't.
	public var isTold: Bool?

	public init(
		id: String, taskId: String?, name: String, text: String, isError: Bool, state: String, createdAt: Int64,
		isTold: Bool? = nil
	) {
		self.id = id
		self.taskId = taskId
		self.name = name
		self.text = text
		self.isError = isError
		self.state = state
		self.createdAt = createdAt
		self.isTold = isTold
	}
}

public enum PromptStatus: String, Codable, Equatable {
	case queued, working, done, failed, cancelled

	var isFinished: Bool { self == .done || self == .failed || self == .cancelled }
}

public struct PromptDTO: Codable, Equatable {
	public var id: String
	public var text: String
	public var isVoice: Bool
	public var status: PromptStatus
	public var activity: String?
	public var reply: String?
	public var isError: Bool?
	public var delegated: Bool?
	public var createdAt: Int64

	public init(
		id: String, text: String, isVoice: Bool, status: PromptStatus, activity: String? = nil,
		reply: String? = nil, isError: Bool? = nil, delegated: Bool? = nil, createdAt: Int64 = RemoteClock.nowMs()
	) {
		self.id = id
		self.text = text
		self.isVoice = isVoice
		self.status = status
		self.activity = activity
		self.reply = reply
		self.isError = isError
		self.delegated = delegated
		self.createdAt = createdAt
	}
}

public struct PromptRequest: Codable, Equatable {
	public var clientId: String
	public var text: String
	public var isVoice: Bool
	public var attachmentIds: [String]

	public init(clientId: String, text: String, isVoice: Bool = false, attachmentIds: [String] = []) {
		self.clientId = clientId
		self.text = text
		self.isVoice = isVoice
		self.attachmentIds = attachmentIds
	}

	private enum Key: String, CodingKey { case clientId, text, isVoice, attachmentIds }

	public init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: Key.self)
		clientId = try c.decode(String.self, forKey: .clientId)
		text = try c.decode(String.self, forKey: .text)
		isVoice = try c.decodeIfPresent(Bool.self, forKey: .isVoice) ?? false
		attachmentIds = try c.decodeIfPresent([String].self, forKey: .attachmentIds) ?? []
	}
}

public struct PromptAcceptedDTO: Codable, Equatable {
	public var promptId: String
}

public struct TextBody: Codable, Equatable {
	public var text: String
}

public struct AttachmentDTO: Codable, Equatable {
	public var id: String
	public var name: String
	public var bytes: Int
}

public struct OkDTO: Codable, Equatable {
	public var ok: Bool
	public var api: Int?

	public init(ok: Bool = true, api: Int? = nil) {
		self.ok = ok
		self.api = api
	}
}

public struct ErrorDTO: Codable, Equatable {
	public struct Body: Codable, Equatable {
		public var code: String
		public var message: String
	}
	public var error: Body

	public init(code: String, message: String) { error = Body(code: code, message: message) }
}

public struct StatusEventDTO: Codable, Equatable {
	public var brain: String
	public var runningTasks: Int
	public var unread: Int

	public init(brain: String, runningTasks: Int, unread: Int) {
		self.brain = brain
		self.runningTasks = runningTasks
		self.unread = unread
	}
}

public struct PromptActivityDTO: Codable, Equatable {
	public var promptId: String
	public var label: String
}

public struct PromptTextDTO: Codable, Equatable {
	public var promptId: String
	public var text: String
}

public struct PromptResultDTO: Codable, Equatable {
	public var promptId: String
	public var text: String
	public var isError: Bool
	public var delegated: Bool
}

public enum PhoneAPI {
	public static let version = 1
	public static let deviceHeader = "X-Bol-Device"
	public static let maxFileBytes = 200 * 1024 * 1024
}

public struct PhoneToolDTO: Codable, Equatable, Sendable {
	public var name: String
	public var v: Int

	public init(name: String, v: Int) {
		self.name = name
		self.v = v
	}
}

/// Something the phone can't offer right now, and why, in words the user can read.
public struct PhoneIssueDTO: Codable, Equatable, Sendable {
	public var area: String
	public var title: String
	public var reason: String
	/// False when the phone itself undoes the fix, so asking the user to switch it on again is pointless.
	public var canFix: Bool

	public init(area: String, title: String, reason: String, canFix: Bool = true) {
		self.area = area
		self.title = title
		self.reason = reason
		self.canFix = canFix
	}

	public init(from decoder: Decoder) throws {
		let fields = try decoder.container(keyedBy: CodingKeys.self)
		area = String(try fields.decode(String.self, forKey: .area).prefix(40))
		title = String(try fields.decode(String.self, forKey: .title).prefix(80))
		reason = String(try fields.decode(String.self, forKey: .reason).prefix(300))
		canFix = try fields.decodeIfPresent(Bool.self, forKey: .canFix) ?? true
	}
}

public struct PhoneHelloDTO: Codable, Equatable {
	public var deviceId: String
	public var appVersion: String
	public var phoneApi: Int
	public var tools: [PhoneToolDTO]
	public var locked: Bool
	public var overlay: Bool
	public var a11y: Bool?
	public var notif: Bool?
	public var issues: [PhoneIssueDTO]?
	public var battery: Int?

	public init(
		deviceId: String, appVersion: String, phoneApi: Int = PhoneAPI.version, tools: [PhoneToolDTO],
		locked: Bool = false, overlay: Bool = true, a11y: Bool? = nil, notif: Bool? = nil,
		issues: [PhoneIssueDTO]? = nil, battery: Int? = nil
	) {
		self.deviceId = deviceId
		self.appVersion = appVersion
		self.phoneApi = phoneApi
		self.tools = tools
		self.locked = locked
		self.overlay = overlay
		self.a11y = a11y
		self.notif = notif
		self.issues = issues
		self.battery = battery
	}
}

public struct PhoneCommandDTO: Codable, Equatable {
	public var id: String
	public var tool: String
	public var v: Int
	public var args: JSONValue
	public var deadline: Int64
}

public enum PhoneResultState: String, Codable, Equatable {
	case accepted, done, failed, denied
	case needsConfirm = "needs_confirm"
}

public struct PhoneResultDTO: Codable, Equatable {
	public var state: PhoneResultState
	public var result: JSONValue?
	public var error: String?

	public init(state: PhoneResultState, result: JSONValue? = nil, error: String? = nil) {
		self.state = state
		self.result = result
		self.error = error
	}
}

public struct PhoneFileOfferDTO: Codable, Equatable {
	public var fileId: String
	public var name: String
	public var mime: String
	public var bytes: Int
	public var sha256: String
}

public enum RemoteEvent: Equatable {
	case status(StatusEventDTO)
	case promptActivity(PromptActivityDTO)
	case promptText(PromptTextDTO)
	case promptResult(PromptResultDTO)
	case task(TaskDTO)
	case inbox(InboxItemDTO)
	case phoneCommand(PhoneCommandDTO)

	public var name: String {
		switch self {
		case .status: return "status"
		case .promptActivity: return "prompt.activity"
		case .promptText: return "prompt.text"
		case .promptResult: return "prompt.result"
		case .task: return "task"
		case .inbox: return "inbox"
		case .phoneCommand: return "phone.command"
		}
	}

	func payload() -> Data {
		let encoder = RemoteJSON.encoder
		switch self {
		case .status(let dto): return (try? encoder.encode(dto)) ?? Data("{}".utf8)
		case .promptActivity(let dto): return (try? encoder.encode(dto)) ?? Data("{}".utf8)
		case .promptText(let dto): return (try? encoder.encode(dto)) ?? Data("{}".utf8)
		case .promptResult(let dto): return (try? encoder.encode(dto)) ?? Data("{}".utf8)
		case .task(let dto): return (try? encoder.encode(dto)) ?? Data("{}".utf8)
		case .inbox(let dto): return (try? encoder.encode(dto)) ?? Data("{}".utf8)
		case .phoneCommand(let dto): return (try? encoder.encode(dto)) ?? Data("{}".utf8)
		}
	}
}

public enum RemoteJSON {
	public static let encoder: JSONEncoder = {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
		return encoder
	}()
	public static let decoder = JSONDecoder()
}

public enum RemoteClock {
	public static func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
}
