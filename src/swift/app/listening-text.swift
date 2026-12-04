import Foundation

/// What you've said, pasted and typed so far while Bol listens, in order. Speech is tidied into single spaces;
/// pasted and typed text keeps its own line breaks (a pasted log or snippet stays readable for Claude).
///
/// The voice bar's text field shows `committed`; speech still being recognized (`interim`) is shown under it
/// and joins the end of the text once it's final. Editing the field replaces everything committed with what
/// the field holds (`replace(edited:)`), so later speech appends after your edits.
struct ListeningText: Equatable {
	struct Part: Equatable {
		var text: String
		/// Kept as is (pasted or typed), rather than tidied like speech.
		var isPasted: Bool
	}

	private(set) var parts: [Part] = []
	/// Speech still being recognized: it comes after everything final.
	var interim = ""

	mutating func append(final text: String) {
		parts.append(Part(text: text, isPasted: false))
	}

	/// Adds pasted text; returns false (and adds nothing) if it's only whitespace.
	@discardableResult mutating func append(pasted text: String) -> Bool {
		let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return false }
		parts.append(Part(text: trimmed, isPasted: true))
		return true
	}

	/// The text field was edited: what it holds now is the whole request so far, exactly as typed.
	mutating func replace(edited text: String) {
		parts = text.isEmpty ? [] : [Part(text: text, isPasted: true)]
	}

	var hasPaste: Bool { parts.contains(where: \.isPasted) }

	/// Everything final (no interim speech): what the voice bar's text field holds.
	var committed: String { Self.join(parts) }

	var raw: String { Self.join(parts + [Part(text: interim, isPasted: false)]) }

	/// The request, or "" if it has no actual words.
	var command: String {
		let raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		let words = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
		return words.isEmpty ? "" : raw
	}

	/// Parts in order, a space between them unless the text before already ends in a space or line break.
	private static func join(_ parts: [Part]) -> String {
		var out = ""
		for part in parts {
			let text =
				part.isPasted
				? part.text
				: part.text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
					.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !text.isEmpty else { continue }
			if let last = out.last, !last.isWhitespace, !(text.first?.isWhitespace ?? false) { out += " " }
			out += text
		}
		return out
	}
}
