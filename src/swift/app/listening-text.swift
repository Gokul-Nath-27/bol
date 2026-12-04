import Foundation

/// What you've said and pasted so far while Bol listens, in order. Speech is tidied into single spaces;
/// pasted text keeps its own line breaks (a pasted log or snippet stays readable for Claude).
struct ListeningText: Equatable {
	struct Part: Equatable {
		var text: String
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

	var hasPaste: Bool { parts.contains(where: \.isPasted) }

	var raw: String {
		(parts + [Part(text: interim, isPasted: false)])
			.map { part in
				part.isPasted
					? part.text
					: part.text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
						.trimmingCharacters(in: .whitespacesAndNewlines)
			}
			.filter { !$0.isEmpty }
			.joined(separator: " ")
	}

	/// The request, or "" if it has no actual words.
	var command: String {
		let raw = raw
		let words = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
		return words.isEmpty ? "" : raw
	}
}
