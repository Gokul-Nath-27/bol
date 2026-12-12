import Foundation
import Testing

@testable import Bol

@Suite struct InboxDrainTests {
	private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

	private func item(
		_ id: String, name: String = "Task", error: Bool = false, taskId: String? = "t", at offset: TimeInterval = 0,
		state: InboxState = .unread
	) -> InboxItem {
		InboxItem(
			id: id, taskId: taskId, name: name, text: "Done.", isError: error,
			createdAt: t0.addingTimeInterval(offset), state: state)
	}

	private func context(_ voice: DrainVoice, now: TimeInterval = 100, change: (inout DrainContext) -> Void = { _ in })
		-> DrainContext
	{
		var context = DrainContext(voice: voice, now: t0.addingTimeInterval(now))
		change(&context)
		return context
	}

	@Test func speaksTheNextUnreadItemWhenIdle() {
		let queue = [item("a"), item("b", at: 1)]
		#expect(drainDecision(context: context(.idle), queue: queue) == .speak(id: "a"))
	}

	@Test func waitsWhenThereIsNothingUnread() {
		#expect(drainDecision(context: context(.idle), queue: []) == .wait)
		let history = [item("a", state: .heard), item("b", state: .skipped), item("c", state: .dismissed)]
		#expect(drainDecision(context: context(.idle), queue: history) == .wait)
	}

	@Test(arguments: [DrainVoice.starting, .listening, .dictating, .thinking, .speaking])
	func neverTalksOverAnythingElse(voice: DrainVoice) {
		#expect(drainDecision(context: context(voice), queue: [item("a")]) == .wait)
	}

	@Test func waitsWhileYouTypeOrAfterTwoEscapes() {
		#expect(drainDecision(context: context(.idle) { $0.isTyping = true }, queue: [item("a")]) == .wait)
		#expect(drainDecision(context: context(.idle) { $0.isHeld = true }, queue: [item("a")]) == .wait)
	}

	@Test func waitsOutAPause() {
		let paused = context(.idle, now: 100) { $0.pausedUntil = t0.addingTimeInterval(101) }
		#expect(drainDecision(context: paused, queue: [item("a")]) == .wait)
		let over = context(.idle, now: 101.5) { $0.pausedUntil = t0.addingTimeInterval(101) }
		#expect(drainDecision(context: over, queue: [item("a")]) == .speak(id: "a"))
	}

	@Test func silentModeShowsInsteadOfSpeaking() {
		#expect(
			drainDecision(context: context(.idle) { $0.isSilent = true }, queue: [item("a")])
				== .showSilently(id: "a"))
	}

	@Test func errorsJumpTheQueueAndTheRestKeepTheirOrder() {
		let queue = [item("a", at: 0), item("b", at: 1), item("boom", error: true, at: 5)]
		#expect(drainDecision(context: context(.idle), queue: queue) == .speak(id: "boom"))
		#expect(InboxItem.unread(in: queue).map(\.id) == ["boom", "a", "b"])
	}

	@Test func repliesComeBeforeTaskResults() {
		let queue = [item("task", at: 0), item("reply", taskId: nil, at: 5)]
		#expect(InboxItem.unread(in: queue).map(\.id) == ["reply", "task"])
	}

	// The reported bug: A speaks, B lands, Esc in the follow-up window. Whatever Esc does to the voice loop, the
	// moment it is idle again with B unread, the drain must pick B.
	@Test func anItemLandedDuringTheFollowUpWindowSpeaksOnceTheWindowCloses() {
		let queue = [item("a", state: .heard), item("b", at: 5)]
		#expect(drainDecision(context: context(.listening), queue: queue) == .wait)
		#expect(drainDecision(context: context(.idle), queue: queue) == .speak(id: "b"))
	}

	@Test func anItemBeingSpokenIsNotPickedAgain() {
		#expect(drainDecision(context: context(.idle), queue: [item("a", state: .speaking)]) == .wait)
	}

	@Test func anInterruptedItemThatWasMostlyHeardIsDone() {
		#expect(InboxSpeech.outcome(afterBargeInHeardMs: 6000, totalMs: 10000) == .heard)
		#expect(InboxSpeech.outcome(afterBargeInHeardMs: 3000, totalMs: 10000) == .unread)
		#expect(InboxSpeech.outcome(afterBargeInHeardMs: 5000, totalMs: 10000) == .heard)
		#expect(InboxSpeech.outcome(afterBargeInHeardMs: 0, totalMs: 0) == .heard)
	}

	@Test func errorsAreSpokenAsOneShortClause() {
		let failed = InboxItem(
			taskId: "t", name: "icon", text: "Couldn't find the file. I looked in three folders.\nMore detail.",
			isError: true)
		#expect(InboxSpeech.errorSentence(item: failed) == "The icon task failed: Couldn't find the file")
		let reply = InboxItem(name: "open notes", text: "The app crashed", isError: true)
		#expect(InboxSpeech.errorSentence(item: reply) == "That didn't work: The app crashed")
		#expect(
			InboxSpeech.errorSentence(item: InboxItem(taskId: "t", name: "icon", text: "", isError: true))
				== "The icon task failed.")
		#expect(InboxSpeech.spokenText(item: item("a")) == "Done.")
	}

	@Test func firstClauseKeepsDecimalsAndStopsAtSentenceEnds() {
		#expect(InboxSpeech.firstClause(text: "Version 2.5 is out. Done") == "Version 2.5 is out")
		#expect(InboxSpeech.firstClause(text: "") == "")
		#expect(InboxSpeech.firstClause(text: "No stop here") == "No stop here")
	}
}

@Suite struct InboxAnnouncedTests {
	@Test func announcedItemsWaitUntilAsked() {
		let queue = [
			InboxItem(id: "old", taskId: "t", name: "A", text: "x"),
			InboxItem(id: "new", taskId: "u", name: "B", text: "y"),
		]
		var context = DrainContext(voice: .idle)
		context.announced = ["old"]
		#expect(drainDecision(context: context, queue: queue) == .speak(id: "new"))
		context.announced = ["old", "new"]
		#expect(drainDecision(context: context, queue: queue) == .wait)
	}
}
