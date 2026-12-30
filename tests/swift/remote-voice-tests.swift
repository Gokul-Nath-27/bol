import AVFoundation
import Foundation
import RemoteBridge
import Testing

@testable import Bol

final class ScriptedSpeechToText: SpeechToTextSession {
	var onTranscript: ((Transcript) -> Void)?
	var onError: ((ServiceProblem) -> Void)?
	var onFinished: (() -> Void)?
	let isStreamingInterim = true
	var startedWith: String?
	var received = Data()
	var problem: ServiceProblem?

	func start(claudeToken: String?) { startedWith = claudeToken }
	func send(pcm: Data) { received.append(pcm) }
	func flush() {
		DispatchQueue.main.async {
			if let problem = self.problem {
				self.onError?(problem)
			} else {
				self.onTranscript?(Transcript(text: "hello there", isFinal: false))
				self.onTranscript?(Transcript(text: "hello there", isFinal: true))
				self.onTranscript?(Transcript(text: "Bol", isFinal: true))
			}
			self.onFinished?()
		}
	}
	func cancel() {}
}

@MainActor
@Suite struct RemoteVoiceTests {
	@Test func audioSentBeforeTheProviderIsReadyIsKeptInOrder() async throws {
		let stt = ScriptedSpeechToText()
		let session = RemoteSpeechSession(session: stt, providerID: .claude, needsClaudeToken: true) {
			try? await Task.sleep(nanoseconds: 50_000_000)
			return "token"
		}
		session.append(pcm: Data([1, 2]))
		session.append(pcm: Data([3, 4]))
		let text = try await session.finish()
		session.append(pcm: Data([5, 6]))
		#expect(stt.startedWith == "token")
		#expect(stt.received.prefix(4) == Data([1, 2, 3, 4]))
		#expect(text == "hello there Bol")
	}

	@Test func aFailureWithNothingHeardIsReported() async {
		let stt = ScriptedSpeechToText()
		stt.problem = ServiceProblem(title: "Couldn't reach OpenAI", detail: "offline")
		let session = RemoteSpeechSession(session: stt, providerID: .openai, needsClaudeToken: false) { nil }
		await #expect(throws: RemoteVoiceError.self) { _ = try await session.finish() }
	}

	@Test func aMissingClaudeLoginFailsFast() async {
		let session = RemoteSpeechSession(
			session: ScriptedSpeechToText(), providerID: .claude, needsClaudeToken: true
		) { nil }
		await #expect(throws: RemoteVoiceError.self) { _ = try await session.finish() }
	}

	@Test func synthesizedAudioBecomes24kMonoInt16() throws {
		let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
		let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 4800)!
		buffer.frameLength = 4800
		for i in 0..<4800 { buffer.floatChannelData![0][i] = sin(Float(i) / 10) * 0.5 }
		var converters: [AVAudioFormat: AVAudioConverter] = [:]
		let data = try #require(RemoteSpeechSynthesis.encode(buffer, converters: &converters))
		#expect((3600...5200).contains(data.count))
		let same = PCM.buffer(int16Data: Data(count: 480), format: RemoteSpeechSynthesis.format)!
		#expect(RemoteSpeechSynthesis.encode(same, converters: &converters)?.count == 480)
	}

	@Test func theMacVoiceIsWhatThePhoneIsTold() {
		var config = Config()
		config.textToSpeech.provider = .system
		config.endOfSpeechSeconds = 1.4
		let info = RemoteVoiceAdapter(config: { config }).info()
		#expect(info.textToSpeech.provider == "system")
		#expect(info.endOfSpeechSeconds == 1.4)
		#expect(info.speechToText.provider == "claude" && info.speechToText.isStreaming)
	}
}
