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
}

enum DrainDecision: Equatable {
	case wait
	/// Read this item aloud.
	case speak(id: String)
	/// Silent mode: show this item and chime, no speech.
	case showSilently(id: String)
}

/// The drain rule: when Bol is idle, nobody is typing or dictating, and an item is unread, start the next one.
/// Pure, so every state can be tested. The controller runs it on every state change and on a 1 s watchdog, so a
/// missed edge can't strand an item.
func drainDecision(context: DrainContext, queue: [InboxItem]) -> DrainDecision {
	guard context.voice == .idle, !context.isTyping, !context.isHeld, context.now >= context.pausedUntil,
		let next = InboxItem.unread(in: queue).first(where: { !context.announced.contains($0.id) })
	else { return .wait }
	return context.isSilent ? .showSilently(id: next.id) : .speak(id: next.id)
}
