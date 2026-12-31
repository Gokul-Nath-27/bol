import AVFoundation
import Foundation
import RemoteBridge

/// The phone's voice runs through the Mac's own speech providers, so it hears and sounds exactly like Bol here.
@MainActor
final class RemoteVoiceAdapter: RemoteVoice {
	private let config: () -> Config
	private let isFaked: Bool
	private let onListening: (Bool) -> Void

	/// `onListening`: the phone's microphone opened (true) or closed (false).
	init(config: @escaping () -> Config, isFaked: Bool = false, onListening: @escaping (Bool) -> Void = { _ in }) {
		self.onListening = onListening
		self.config = config
		self.isFaked = isFaked
	}

	func info() -> VoiceInfoDTO {
		let config = config()
		let listener = SpeechToTextProviders.active(config: config)
		let voice = TextToSpeechProviders.active(config: config)
		return VoiceInfoDTO(
			speechToText: VoiceInputInfoDTO(provider: listener.id.rawValue, isStreaming: listener.id == .claude),
			textToSpeech: VoiceOutputInfoDTO(provider: voice.id.rawValue, voice: Self.voiceName(voice.id, config)),
			endOfSpeechSeconds: config.endOfSpeechSeconds)
	}

	func startTranscription() throws -> RemoteTranscriber {
		let config = config()
		let provider = SpeechToTextProviders.active(config: config)
		let session = isFaked ? FakeSpeechToText() : provider.makeSession(config: config)
		onListening(true)
		let onListening = onListening
		return RemoteSpeechSession(
			session: session, providerID: provider.id, needsClaudeToken: provider.credential == .claudeSubscription,
			onClosed: { DispatchQueue.main.async { onListening(false) } },
			token: { await ClaudeAuth.accessToken(isUserAction: true) })
	}

	func synthesize(text: String) -> AsyncThrowingStream<Data, Error> {
		let config = config()
		return RemoteSpeechSynthesis.stream(
			text: SpeechText.cleaned(text: text), provider: TextToSpeechProviders.active(config: config),
			config: config)
	}

	private static func voiceName(_ id: TextToSpeechProviderID, _ config: Config) -> String {
		switch id {
		case .openai: return config.textToSpeech.openai.voice
		case .noiz: return config.textToSpeech.noiz.voiceId
		case .system: return config.textToSpeech.system.voiceId ?? "automatic"
		}
	}
}

final class RemoteSpeechSession: RemoteTranscriber, @unchecked Sendable {
	static let finishTimeoutSeconds: Double = 12

	private let session: SpeechToTextSession
	private let providerID: SpeechToTextProviderID
	private let onClosed: () -> Void
	private let lock = NSLock()
	private var pending = Data()
	private var isStarted = false
	private var isCancelled = false
	private var text = ListeningText()
	private var problem: ServiceProblem?
	private var starter: Task<Void, Never>?

	@MainActor
	init(
		session: SpeechToTextSession, providerID: SpeechToTextProviderID, needsClaudeToken: Bool,
		onClosed: @escaping () -> Void = {}, token: @escaping () async -> String?
	) {
		self.session = session
		self.providerID = providerID
		self.onClosed = onClosed
		session.onTranscript = { [weak self] transcript in self?.received(transcript) }
		session.onError = { [weak self] problem in self?.failed(problem) }
		starter = Task { @MainActor [weak self] in
			let token = needsClaudeToken ? await token() : nil
			guard let self else { return }
			if needsClaudeToken, token == nil {
				self.failed(
					ServiceProblem(title: "Not signed in to Claude Code", detail: "Sign in from Settings → Accounts."))
				return
			}
			guard !self.locked({ self.isCancelled }) else { return }
			session.start(claudeToken: token)
			self.locked {
				if !self.pending.isEmpty { session.send(pcm: self.pending) }
				self.pending = Data()
				self.isStarted = true
			}
		}
	}

	func append(pcm: Data) {
		locked {
			guard !isCancelled else { return }
			if isStarted { session.send(pcm: pcm) } else { pending.append(pcm) }
		}
	}

	var latestText: String { locked { text.raw } }

	func finish() async throws -> String {
		onClosed()
		await starter?.value
		let isClosed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
			DispatchQueue.main.async {
				let once = Once(continuation)
				if self.locked({ self.problem != nil && !self.isStarted }) { return once.resume(false) }
				self.session.onFinished = { once.resume(true) }
				self.session.flush()
				DispatchQueue.main.asyncAfter(deadline: .now() + Self.finishTimeoutSeconds) { once.resume(false) }
			}
		}
		let (heard, problem) = locked { (text.command, self.problem) }
		if heard.isEmpty, let problem {
			throw RemoteVoiceError(code: "transcription_failed", message: "\(problem.title). \(problem.detail)")
		}
		if heard.isEmpty, !isClosed {
			throw RemoteVoiceError(code: "transcription_timeout", message: "Transcription took too long.")
		}
		return heard
	}

	func cancel() {
		onClosed()
		locked { isCancelled = true }
		starter?.cancel()
		DispatchQueue.main.async { self.session.cancel() }
	}

	private func received(_ transcript: Transcript) {
		locked {
			if transcript.isFinal {
				text.interim = ""
				text.append(final: transcript.text)
			} else {
				text.interim = transcript.text
			}
		}
	}

	private func failed(_ problem: ServiceProblem) {
		Log.info(message: "remote stt error: \(problem.title): \(problem.detail)")
		if providerID == .claude, problem.isOutage { SpeechToTextOutage.record(problem: problem) }
		locked { self.problem = problem }
	}

	private func locked<T>(_ work: () -> T) -> T {
		lock.lock()
		defer { lock.unlock() }
		return work()
	}
}

private final class Once: @unchecked Sendable {
	private var continuation: CheckedContinuation<Bool, Never>?
	private let lock = NSLock()

	init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

	func resume(_ value: Bool) {
		lock.lock()
		let pending = continuation
		continuation = nil
		lock.unlock()
		pending?.resume(returning: value)
	}
}

/// Mirrors `Speaker`: the active provider's audio, and the macOS voice for whatever a cloud voice failed to say.
enum RemoteSpeechSynthesis {
	static let format = PCM.int16Format(sampleRate: Double(RemoteVoiceAPI.outputSampleRate))

	static func stream(text: String, provider: TextToSpeechProvider, config: Config) -> AsyncThrowingStream<
		Data, Error
	> {
		AsyncThrowingStream { continuation in
			let task = Task {
				guard !text.isEmpty else { return continuation.finish() }
				do {
					try await play(text: text, provider: provider, config: config, into: continuation)
					continuation.finish()
				} catch {
					continuation.finish(throwing: RemoteVoiceError(code: "speech_failed", message: "\(error)"))
				}
			}
			continuation.onTermination = { _ in task.cancel() }
		}
	}

	private static func play(
		text: String, provider: TextToSpeechProvider, config: Config,
		into continuation: AsyncThrowingStream<Data, Error>.Continuation
	) async throws {
		var converters: [AVAudioFormat: AVAudioConverter] = [:]
		var hasYielded = false
		do {
			for try await buffer in provider.synthesize(text: text, config: config) {
				try Task.checkCancellation()
				guard let data = encode(buffer, converters: &converters), !data.isEmpty else { continue }
				continuation.yield(data)
				hasYielded = true
			}
		} catch is CancellationError {
			throw CancellationError()
		} catch {
			let failure =
				error as? TextToSpeechFailure
				?? TextToSpeechFailure(reason: "\(error)", unspokenText: hasYielded ? nil : text)
			Log.info(message: "remote tts: \(provider.id) failed: \(failure.reason)")
			guard provider.id != .system, let unspoken = failure.unspokenText else { throw error }
			try await play(text: unspoken, provider: SystemTextToSpeech(), config: config, into: continuation)
		}
	}

	static func encode(_ buffer: AVAudioPCMBuffer, converters: inout [AVAudioFormat: AVAudioConverter]) -> Data? {
		let output: AVAudioPCMBuffer
		if buffer.format == format {
			output = buffer
		} else {
			guard let converter = converters[buffer.format] ?? AVAudioConverter(from: buffer.format, to: format),
				let converted = PCM.convert(buffer: buffer, converter: converter)
			else { return nil }
			converters[buffer.format] = converter
			output = converted
		}
		guard let samples = output.int16ChannelData?[0] else { return nil }
		return Data(bytes: samples, count: Int(output.frameLength) * 2)
	}
}
