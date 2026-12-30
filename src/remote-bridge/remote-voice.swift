import Foundation

public enum RemoteVoiceAPI {
	public static let version = 1
	public static let inputSampleRate = 16000
	public static let outputSampleRate = 24000
	public static let encoding = "pcm_s16le"
	public static let maxSessions = 4
	public static let sessionIdleSeconds: TimeInterval = 120
	public static let maxSpeechCharacters = 8000
}

public struct VoiceInputInfoDTO: Codable, Equatable {
	public var provider: String
	public var isStreaming: Bool
	public var sampleRate: Int
	public var encoding: String

	public init(provider: String, isStreaming: Bool) {
		self.provider = provider
		self.isStreaming = isStreaming
		sampleRate = RemoteVoiceAPI.inputSampleRate
		encoding = RemoteVoiceAPI.encoding
	}
}

public struct VoiceOutputInfoDTO: Codable, Equatable {
	public var provider: String
	public var voice: String
	public var sampleRate: Int
	public var encoding: String

	public init(provider: String, voice: String) {
		self.provider = provider
		self.voice = voice
		sampleRate = RemoteVoiceAPI.outputSampleRate
		encoding = RemoteVoiceAPI.encoding
	}
}

public struct VoiceInfoDTO: Codable, Equatable {
	public var version: Int
	public var speechToText: VoiceInputInfoDTO
	public var textToSpeech: VoiceOutputInfoDTO
	public var endOfSpeechSeconds: Double

	public init(
		speechToText: VoiceInputInfoDTO, textToSpeech: VoiceOutputInfoDTO, endOfSpeechSeconds: Double,
		version: Int = RemoteVoiceAPI.version
	) {
		self.version = version
		self.speechToText = speechToText
		self.textToSpeech = textToSpeech
		self.endOfSpeechSeconds = endOfSpeechSeconds
	}
}

public struct TranscriptionDTO: Codable, Equatable {
	public var id: String
	public var text: String
	public var isFinal: Bool

	public init(id: String, text: String, isFinal: Bool) {
		self.id = id
		self.text = text
		self.isFinal = isFinal
	}
}

public struct SpeechRequest: Codable, Equatable {
	public var text: String
	public init(text: String) { self.text = text }
}

public struct RemoteVoiceError: Error, Equatable {
	public var code: String
	public var message: String
	public init(code: String, message: String) {
		self.code = code
		self.message = message
	}
}

public protocol RemoteTranscriber: AnyObject, Sendable {
	func append(pcm: Data)
	var latestText: String { get }
	func finish() async throws -> String
	func cancel()
}

@MainActor
public protocol RemoteVoice: AnyObject {
	func info() -> VoiceInfoDTO
	func startTranscription() throws -> RemoteTranscriber
	/// Mono s16le PCM at `RemoteVoiceAPI.outputSampleRate`, as it is synthesized.
	func synthesize(text: String) -> AsyncThrowingStream<Data, Error>
}

final class TranscriptionSessions: @unchecked Sendable {
	private struct Entry {
		let transcriber: RemoteTranscriber
		var touched: Date
	}

	private let lock = NSLock()
	private var entries: [String: Entry] = [:]
	private let idleSeconds: TimeInterval
	private let capacity: Int

	init(idleSeconds: TimeInterval = RemoteVoiceAPI.sessionIdleSeconds, capacity: Int = RemoteVoiceAPI.maxSessions) {
		self.idleSeconds = idleSeconds
		self.capacity = capacity
	}

	func add(_ transcriber: RemoteTranscriber, now: Date = Date()) -> String? {
		let expired = sweep(now: now)
		expired.forEach { $0.cancel() }
		lock.lock()
		defer { lock.unlock() }
		guard entries.count < capacity else { return nil }
		let id = UUID().uuidString.lowercased()
		entries[id] = Entry(transcriber: transcriber, touched: now)
		return id
	}

	func get(_ id: String, now: Date = Date()) -> RemoteTranscriber? {
		lock.lock()
		defer { lock.unlock() }
		entries[id]?.touched = now
		return entries[id]?.transcriber
	}

	func remove(_ id: String) -> RemoteTranscriber? {
		lock.lock()
		defer { lock.unlock() }
		return entries.removeValue(forKey: id)?.transcriber
	}

	var count: Int {
		lock.lock()
		defer { lock.unlock() }
		return entries.count
	}

	private func sweep(now: Date) -> [RemoteTranscriber] {
		lock.lock()
		defer { lock.unlock() }
		let stale = entries.filter { now.timeIntervalSince($0.value.touched) > idleSeconds }
		for key in stale.keys { entries[key] = nil }
		return stale.values.map(\.transcriber)
	}
}

final class ByteStream: @unchecked Sendable {
	private var iterator: AsyncThrowingStream<Data, Error>.AsyncIterator

	init(_ stream: AsyncThrowingStream<Data, Error>) { iterator = stream.makeAsyncIterator() }

	func next() async throws -> Data? { try await iterator.next() }
}
