import AppKit

enum Clipboard {
	static func copy(text: String, to board: NSPasteboard = .general) {
		board.clearContents()
		board.setString(text, forType: .string)
	}

	/// A reply as it reads on screen: structure kept, Markdown symbols dropped.
	static func copy(reply: String, to board: NSPasteboard = .general) {
		copy(text: ReplyFormat.plain(text: reply), to: board)
	}
}
