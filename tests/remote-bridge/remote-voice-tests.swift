import Foundation
import Testing

@testable import RemoteBridge

final class EchoTranscriber: RemoteTranscriber, @unchecked Sendable {
	private let lock = NSLock()
	private var bytes = 0
	var cancelled = false
	var failure: RemoteVoiceError?

	func append(pcm: Data) {
		lock.lock()
		bytes += pcm.count
		lock.unlock()
	}

	var latestText: String {
		lock.lock()
		defer { lock.unlock() }
		return "heard \(bytes)"
	}

	func finish() async throws -> String {
		if let failure { throw failure }
		return "final \(latestText)"
	}

	func cancel() { cancelled = true }
}

@MainActor
final class FakeVoice: RemoteVoice {
	var transcribers: [EchoTranscriber] = []
	var spoken: [String] = []
	var speechFailure: Error?
	var failNext: RemoteVoiceError?

	func info() -> VoiceInfoDTO {
		VoiceInfoDTO(
			speechToText: VoiceInputInfoDTO(provider: "claude", isStreaming: true),
			textToSpeech: VoiceOutputInfoDTO(provider: "openai", voice: "shimmer"), endOfSpeechSeconds: 1.4)
	}

	func startTranscription() throws -> RemoteTranscriber {
		let transcriber = EchoTranscriber()
		transcriber.failure = failNext
		transcribers.append(transcriber)
		return transcriber
	}

	func synthesize(text: String) -> AsyncThrowingStream<Data, Error> {
		spoken.append(text)
		let failure = speechFailure
		return AsyncThrowingStream { continuation in
			if let failure { return continuation.finish(throwing: failure) }
			continuation.yield(Data(repeating: 1, count: 4800))
			continuation.yield(Data(repeating: 2, count: 4800))
			continuation.finish()
		}
	}
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct VoiceRouteTests {
	@Test func voiceNeedsTheTokenAndDescribesTheMacVoice() async throws {
		let h = Harness(voice: FakeVoice())
		defer { h.bridge.stop() }
		#expect(try await h.request("GET", "/voice", token: "").0 == 401)
		let (status, data) = try await h.request("GET", "/voice")
		#expect(status == 200)
		let info = try RemoteJSON.decoder.decode(VoiceInfoDTO.self, from: data)
		#expect(info.version == RemoteVoiceAPI.version && info.textToSpeech.voice == "shimmer")
		#expect(info.speechToText.sampleRate == 16000 && info.textToSpeech.sampleRate == 24000)
		#expect(info.endOfSpeechSeconds == 1.4)
	}

	@Test func withoutVoiceTheRoutesSayUnavailable() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		let (status, data) = try await h.request("GET", "/voice")
		#expect(status == 503)
		#expect(String(decoding: data, as: UTF8.self).contains("voice_unavailable"))
	}

	@Test func audioChunksBuildATranscriptThatFinishesOnce() async throws {
		let voice = FakeVoice()
		let h = Harness(voice: voice)
		defer { h.bridge.stop() }
		let (created, body) = try await h.request("POST", "/voice/transcriptions", body: Data(count: 100))
		#expect(created == 201)
		let id = try RemoteJSON.decoder.decode(TranscriptionDTO.self, from: body).id
		let (_, partial) = try await h.request("POST", "/voice/transcriptions/\(id)/audio", body: Data(count: 50))
		#expect(try RemoteJSON.decoder.decode(TranscriptionDTO.self, from: partial).text == "heard 150")
		let (done, final) = try await h.request("POST", "/voice/transcriptions/\(id)/finish", body: Data(count: 10))
		#expect(done == 200)
		let result = try RemoteJSON.decoder.decode(TranscriptionDTO.self, from: final)
		#expect(result.text == "final heard 160" && result.isFinal)
		#expect(try await h.request("POST", "/voice/transcriptions/\(id)/finish").0 == 404)
	}

	@Test func aFailedTranscriptionIsA503WithItsReason() async throws {
		let voice = FakeVoice()
		voice.failNext = RemoteVoiceError(code: "transcription_failed", message: "Not signed in")
		let h = Harness(voice: voice)
		defer { h.bridge.stop() }
		let (_, body) = try await h.request("POST", "/voice/transcriptions")
		let id = try RemoteJSON.decoder.decode(TranscriptionDTO.self, from: body).id
		let (status, data) = try await h.request("POST", "/voice/transcriptions/\(id)/finish")
		#expect(status == 503)
		#expect(String(decoding: data, as: UTF8.self).contains("Not signed in"))
	}

	@Test func cancelEndsTheSession() async throws {
		let voice = FakeVoice()
		let h = Harness(voice: voice)
		defer { h.bridge.stop() }
		let (_, body) = try await h.request("POST", "/voice/transcriptions")
		let id = try RemoteJSON.decoder.decode(TranscriptionDTO.self, from: body).id
		#expect(try await h.request("POST", "/voice/transcriptions/\(id)/cancel").0 == 200)
		#expect(voice.transcribers.first?.cancelled == true)
		#expect(try await h.request("POST", "/voice/transcriptions/\(id)/audio", body: Data(count: 2)).0 == 404)
	}

	@Test func speechStreamsRawPCMUntilTheProviderIsDone() async throws {
		let voice = FakeVoice()
		let h = Harness(voice: voice)
		defer { h.bridge.stop() }
		let (status, data) = try await h.request("POST", "/voice/speech", body: h.json(SpeechRequest(text: "Hello")))
		#expect(status == 200)
		#expect(data.count == 9600)
		#expect(data.first == 1 && data.last == 2)
		#expect(voice.spoken == ["Hello"])
		#expect(try await h.request("POST", "/voice/speech", body: h.json(SpeechRequest(text: "  "))).0 == 400)
	}

	@Test func speechThatFailsBeforeAudioIsAJsonError() async throws {
		let voice = FakeVoice()
		voice.speechFailure = RemoteVoiceError(code: "speech_failed", message: "No key")
		let h = Harness(voice: voice)
		defer { h.bridge.stop() }
		let (status, data) = try await h.request("POST", "/voice/speech", body: h.json(SpeechRequest(text: "Hi")))
		#expect(status == 503)
		#expect(String(decoding: data, as: UTF8.self).contains("No key"))
	}

	@Test func sessionsAreCappedAndExpire() {
		let sessions = TranscriptionSessions(idleSeconds: 10, capacity: 2)
		let start = Date()
		let first = EchoTranscriber()
		#expect(sessions.add(first, now: start) != nil)
		#expect(sessions.add(EchoTranscriber(), now: start) != nil)
		#expect(sessions.add(EchoTranscriber(), now: start) == nil)
		#expect(sessions.add(EchoTranscriber(), now: start.addingTimeInterval(11)) != nil)
		#expect(first.cancelled)
		#expect(sessions.count == 1)
	}
}

private final class MetricsRecorder: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
	var reused: [Bool] = []
	func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
		reused.append(metrics.transactionMetrics.last?.isReusedConnection ?? false)
	}
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct KeepAliveTests {
	@Test func oneConnectionServesSeveralRequests() async throws {
		let h = Harness(voice: FakeVoice())
		defer { h.bridge.stop() }
		_ = try await h.request("GET", "/health", token: "")
		let recorder = MetricsRecorder()
		let session = URLSession(configuration: .ephemeral, delegate: recorder, delegateQueue: nil)
		var request = URLRequest(url: URL(string: "http://127.0.0.1:\(h.port)/v1/voice")!)
		request.setValue("Bearer \(h.token)", forHTTPHeaderField: "Authorization")
		for _ in 0..<3 {
			let (_, response) = try await session.data(for: request)
			#expect((response as! HTTPURLResponse).statusCode == 200)
		}
		try await Task.sleep(nanoseconds: 100_000_000)
		#expect(recorder.reused.count == 3 && recorder.reused.dropFirst().allSatisfy { $0 })
	}
}
