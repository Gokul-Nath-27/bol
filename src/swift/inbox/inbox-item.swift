import Foundation

/// Where an inbox item is in its life. `unread` items wait to be spoken; the rest are history.
enum InboxState: String, Codable, Equatable {
	/// Queued: not heard or read yet.
	case unread
	/// Being read aloud right now.
	case speaking
	/// Spoken to the end (or, when you barged in, mostly heard).
	case heard
	/// You pressed Esc while it was speaking.
	case skipped
	/// You cleared it.
	case dismissed
	/// A newer result for the same task replaced it before it was spoken.
	case superseded
}

/// One task result (or a reply that came back out of sight) waiting for you. It is saved the moment it
/// arrives; speaking it is only one way to consume it.
struct InboxItem: Codable, Equatable, Identifiable {
	/// Errors and "needs your input" jump the queue.
	static let errorPriority = 2
	/// A reply to a request that was handled out of sight.
	static let replyPriority = 1
	/// A finished task's result.
	static let resultPriority = 0

	var id: String
	/// The task that produced it (nil for a reply to a request you made out of sight).
	var taskId: String?
	/// The task's name, or the request it answers.
	var name: String
	var text: String
	var isError: Bool
	var priority: Int
	var createdAt: Date
	var state: InboxState
	/// The newer item that replaced this one.
	var supersededBy: String?
	/// How much of it you heard, when it was cut short.
	var heardMs: Int
	/// You interrupted it early: it stays unread, and is read from the start again.
	var needsReplay: Bool

	init(
		id: String = UUID().uuidString, taskId: String? = nil, name: String, text: String, isError: Bool = false,
		priority: Int? = nil, createdAt: Date = Date(), state: InboxState = .unread, supersededBy: String? = nil,
		heardMs: Int = 0, needsReplay: Bool = false
	) {
		self.id = id
		self.taskId = taskId
		self.name = name
		self.text = text
		self.isError = isError
		self.priority =
			priority ?? (isError ? Self.errorPriority : (taskId == nil ? Self.replyPriority : Self.resultPriority))
		self.createdAt = createdAt
		self.state = state
		self.supersededBy = supersededBy
		self.heardMs = heardMs
		self.needsReplay = needsReplay
	}

	var isUnread: Bool { state == .unread }

	/// Highest priority first, then in the order they finished.
	static func isOrderedBefore(_ a: InboxItem, _ b: InboxItem) -> Bool {
		if a.priority != b.priority { return a.priority > b.priority }
		return a.createdAt < b.createdAt
	}

	/// What the badge counts: unread, plus the one being read until it has been heard to the end.
	static func pending(in items: [InboxItem]) -> [InboxItem] {
		let waiting = unread(in: items)
		return items.filter { $0.state == .speaking } + waiting
	}

	/// The unread items, in the order they should be told.
	static func unread(in items: [InboxItem]) -> [InboxItem] {
		// Offsets break ties, so items that finished together keep the order they arrived in.
		items.enumerated().filter { $1.isUnread }
			.sorted {
				isOrderedBefore($0.element, $1.element)
					|| (!isOrderedBefore($1.element, $0.element) && $0.offset < $1.offset)
			}
			.map(\.element)
	}
}

/// What Bol says for an item, and how long that takes.
enum InboxSpeech {
	/// "The icon task failed: couldn't find the file", from a failure's full text: its first clause only.
	static func errorSentence(item: InboxItem) -> String {
		let clause = firstClause(text: item.text)
		let lead = item.taskId == nil ? "That didn't work" : "The \(item.name) task failed"
		return clause.isEmpty ? "\(lead)." : "\(lead): \(clause)"
	}

	/// The first sentence or clause of `text`, without a trailing full stop.
	static func firstClause(text: String) -> String {
		let line =
			text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
			.first { !$0.isEmpty } ?? ""
		var end = line.endIndex
		for (index, character) in zip(line.indices, line) where ".!?;".contains(character) {
			let next = line.index(after: index)
			if next == line.endIndex || line[next].isWhitespace {
				end = index
				break
			}
		}
		return String(line[..<end]).trimmingCharacters(in: .whitespaces)
	}

	/// What the speaker reads for `item`: an error as one short clause, a long result as its first sentences.
	static func spokenText(item: InboxItem) -> String {
		item.isError ? errorSentence(item: item) : capped(text: item.text)
	}

	/// Results up to this many words are read whole.
	static let wholeResultWords = 30
	/// A longer one is read as its first sentences, never more than this many words (about 25 seconds), then
	/// pointed at the screen.
	static let maxSpokenWords = 65
	static let maxSpokenSentences = 2
	static let onScreenNote = "The full text is on screen."

	/// A long result as speech: its first sentence or two, with code and links left out, and a note that the
	/// rest is on screen. The bar, the thread and the inbox always keep the full text.
	static func capped(text: String) -> String {
		var plain = SpeechText.cleaned(text: text)
		plain = plain.replacingOccurrences(of: "https?://\\S+", with: "", options: .regularExpression)
		plain = plain.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
			.trimmingCharacters(in: .whitespaces)
		let words = plain.split(whereSeparator: \.isWhitespace)
		guard words.count > wholeResultWords else { return plain }
		var sentences: [String] = []
		plain.enumerateSubstrings(in: plain.startIndex..., options: .bySentences) { sentence, _, _, _ in
			if let sentence = sentence?.trimmingCharacters(in: .whitespaces), !sentence.isEmpty {
				sentences.append(sentence)
			}
		}
		var spoken: [String] = []
		var count = 0
		for sentence in sentences.prefix(maxSpokenSentences) {
			let n = sentence.split(whereSeparator: \.isWhitespace).count
			if count + n > maxSpokenWords {
				if spoken.isEmpty { spoken.append(words.prefix(maxSpokenWords).joined(separator: " ") + "…") }
				break
			}
			spoken.append(sentence)
			count += n
		}
		return (spoken + [onScreenNote]).joined(separator: " ")
	}

	/// "Three tasks finished: Icon, Report and Slides. Want them one by one?"
	static func summarySentence(items: [InboxItem]) -> String {
		let names = items.map(\.name)
		let listed = names.prefix(3).map { String($0) }
		let list: String
		if names.count > 3 {
			list = listed.joined(separator: ", ") + " and \(names.count - 3) more"
		} else if listed.count > 1 {
			list = listed.dropLast().joined(separator: ", ") + " and " + listed[listed.count - 1]
		} else {
			list = listed.first ?? ""
		}
		return "\(countWord(items.count)) tasks finished: \(list). Want them one by one?"
	}

	private static func countWord(_ n: Int) -> String {
		let words = [
			"Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine", "Ten", "Eleven", "Twelve",
		]
		return n < words.count ? words[n] : "\(n)"
	}

	/// Rough reading time, for working out how much of an interrupted item was heard.
	static func estimatedSeconds(text: String) -> Double {
		max(1, Double(text.split(whereSeparator: \.isWhitespace).count) / 2.6)
	}

	/// Results that land close together are told together: a new one waits for this long of quiet...
	static let batchQuietSeconds = 2.0
	/// ...but never makes the first of them wait longer than this.
	static let batchMaxSeconds = 5.0

	/// When a result that just arrived may start being read, if it began a burst at `firstArrival`: after
	/// `batchQuietSeconds` of quiet, capped at `batchMaxSeconds` from the first. Three tasks finishing a second or
	/// two apart then become one summary instead of three interruptions.
	static func batchPause(firstArrival: Date, now: Date) -> Date {
		min(firstArrival.addingTimeInterval(batchMaxSeconds), now.addingTimeInterval(batchQuietSeconds))
	}

	/// Cut off before this much of the speech played: the item stays unread, to be read again.
	static let replayBelowFraction = 0.5

	/// What becomes of an item you interrupted after hearing `heardMs` of about `totalMs`.
	static func outcome(afterBargeInHeardMs heardMs: Int, totalMs: Int) -> InboxState {
		guard totalMs > 0 else { return .heard }
		return Double(heardMs) / Double(totalMs) < replayBelowFraction ? .unread : .heard
	}
}
