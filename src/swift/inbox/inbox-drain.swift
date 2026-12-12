import Foundation

/// What the voice loop is doing, as far as the inbox cares.
enum DrainVoice: Equatable {
	case starting
	case idle
	/// Listening for a request (⌘J or a follow-up).
	case listening
	/// The dictation key is down: audio never plays over it.
	case dictating
	/// A request you're watching is being worked on: its own reply goes first.
	case thinking
	case speaking
}

/// Everything besides the queue that decides whether Bol may talk now.
struct DrainContext: Equatable {
	var voice: DrainVoice
	/// You're typing in the bar.
	var isTyping = false
	/// You pressed Esc twice: the queue waits until you ask for it.
	var isHeld = false
	/// Silent mode: results are shown, never spoken.
	var isSilent = false
	var now = Date()
	/// A short pause between items, or after a stop, before the next one starts.
	var pausedUntil = Date.distantPast
	/// Items you were already told about (listed at launch, or summarised): they wait to be asked for.
	var announced: Set<String> = []
	/// This many unread results at once are summarised instead of read one by one.
	var summaryThreshold = 3
	/// A result older than this is no longer read out unasked (an error never expires): it waits in the list.
	var speechWindow: TimeInterval = 30 * 60
	/// Items you asked to hear ("what did I miss"): they are read one by one whatever else holds the queue back
	/// (a hold, a quiet mode, a summary, their age).
	var asked: Set<String> = []
}

enum DrainDecision: Equatable {
	case wait
	/// Read this item aloud.
	case speak(id: String)
	/// Several finished at once: say how many, and wait to be asked for them.
	case speakSummary(ids: [String])
	/// Silent mode: show this item and chime, no speech.
	case showSilently(id: String)
}

/// The drain rule: when Bol is idle, nobody is typing or dictating, and an item is unread, start the next one.
/// Pure, so every state can be tested. The controller runs it on every state change and on a 1 s watchdog, so a
/// missed edge can't strand an item.
func drainDecision(context: DrainContext, queue: [InboxItem]) -> DrainDecision {
	guard context.voice == .idle, !context.isTyping, context.now >= context.pausedUntil else { return .wait }
	if let next = InboxItem.unread(in: queue).first(where: { context.asked.contains($0.id) }) {
		return .speak(id: next.id)
	}
	guard !context.isHeld else { return .wait }
	// Told about already, or too old to be read out unasked: badge only. Errors never go stale.
	let waiting = InboxItem.unread(in: queue).filter {
		!context.announced.contains($0.id)
			&& ($0.isError || context.now.timeIntervalSince($0.createdAt) < context.speechWindow)
	}
	guard let next = waiting.first else { return .wait }
	if context.isSilent { return .showSilently(id: next.id) }
	if next.isError { return .speak(id: next.id) }
	let results = waiting.filter { !$0.isError }
	return results.count >= context.summaryThreshold ? .speakSummary(ids: results.map(\.id)) : .speak(id: next.id)
}
