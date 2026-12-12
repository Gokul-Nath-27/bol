import Foundation

/// Dev-only stand-in for a speech-to-text session (defaults BolDevHooks + BolDevFakeSpeech): it hears nothing and
/// never touches the network or the microphone, so scripted tests can hold Bol in any listening state.
final class FakeSpeechToText: SpeechToTextSession {
	var onTranscript: ((Transcript) -> Void)?
	var onError: ((ServiceProblem) -> Void)?
	var onFinished: (() -> Void)?
	var isStreamingInterim: Bool { true }

	func start(claudeToken: String?) {}
	func send(pcm: Data) {}
	func flush() { DispatchQueue.main.async { [weak self] in self?.onFinished?() } }
	func cancel() {}
}
