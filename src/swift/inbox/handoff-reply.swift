import Foundation

/// A reply that came with handing work to a task. "On it" is already on screen; anything longer has something to say.
enum HandoffReply {
	static let acknowledgementWords = 12

	static func isBareAcknowledgement(_ text: String) -> Bool {
		!text.contains("?") && text.split(whereSeparator: \.isWhitespace).count <= acknowledgementWords
	}
}
