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

@Suite struct InboxSummaryTests {
	private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

	private func item(
		_ id: String, name: String? = nil, error: Bool = false, age: TimeInterval = 10, text: String = "Done."
	)
		-> InboxItem
	{
		InboxItem(
			id: id, taskId: "t-\(id)", name: name ?? id, text: text, isError: error,
			createdAt: t0.addingTimeInterval(-age))
	}

	private func context(_ change: (inout DrainContext) -> Void = { _ in }) -> DrainContext {
		var context = DrainContext(voice: .idle, now: t0)
		change(&context)
		return context
	}

	@Test func threeResultsAreSummarisedAndTwoAreReadInOrder() {
		let three = [item("a", age: 30), item("b", age: 20), item("c", age: 10)]
		#expect(drainDecision(context: context(), queue: three) == .speakSummary(ids: ["a", "b", "c"]))
		let two = Array(three.prefix(2))
		#expect(drainDecision(context: context(), queue: two) == .speak(id: "a"))
	}

	@Test func fiveAtOnceSpeakAsOneSummaryListingEveryone() {
		let five = (0..<5).map { item("t\($0)", age: Double(50 - $0)) }
		#expect(drainDecision(context: context(), queue: five) == .speakSummary(ids: five.map(\.id)))
	}

	@Test func thresholdIsConfigurable() {
		let two = [item("a", age: 30), item("b", age: 20)]
		#expect(
			drainDecision(context: context { $0.summaryThreshold = 2 }, queue: two) == .speakSummary(ids: ["a", "b"]))
		let three = [item("a", age: 30), item("b", age: 20), item("c", age: 10)]
		#expect(drainDecision(context: context { $0.summaryThreshold = 4 }, queue: three) == .speak(id: "a"))
	}

	@Test func anErrorIsSpokenFirstThenTheRestAreSummarised() {
		let queue = [item("a", age: 30), item("b", age: 20), item("c", age: 10), item("boom", error: true, age: 1)]
		#expect(drainDecision(context: context(), queue: queue) == .speak(id: "boom"))
		let after = Array(queue.dropLast())
		#expect(drainDecision(context: context(), queue: after) == .speakSummary(ids: ["a", "b", "c"]))
	}

	@Test func aSummarisedItemWaitsUntilAskedFor() {
		let three = [item("a", age: 30), item("b", age: 20), item("c", age: 10)]
		#expect(drainDecision(context: context { $0.announced = ["a", "b", "c"] }, queue: three) == .wait)
		let asked = context {
			$0.announced = ["a", "b", "c"]
			$0.asked = ["a", "b", "c"]
		}
		#expect(drainDecision(context: asked, queue: three) == .speak(id: "a"))
	}

	@Test func aResultOlderThanTheWindowIsBadgeOnlyButAnErrorNeverExpires() {
		let stale = item("stale", age: 31 * 60)
		let fresh = item("fresh", age: 29 * 60)
		let oldError = item("old-error", error: true, age: 3 * 3600)
		#expect(drainDecision(context: context(), queue: [stale]) == .wait)
		#expect(drainDecision(context: context(), queue: [stale, fresh]) == .speak(id: "fresh"))
		#expect(drainDecision(context: context(), queue: [stale, oldError]) == .speak(id: "old-error"))
	}

	@Test func staleResultsDoNotCountTowardsASummary() {
		let queue = [item("s1", age: 2 * 3600), item("s2", age: 2 * 3600), item("a", age: 20), item("b", age: 10)]
		#expect(drainDecision(context: context(), queue: queue) == .speak(id: "a"))
	}

	@Test func askingForUpdatesReadsThemWhateverHoldsTheQueue() {
		let stale = [item("s1", age: 5 * 3600), item("s2", age: 4 * 3600)]
		let held = context {
			$0.isHeld = true
			$0.isSilent = true
			$0.asked = ["s1", "s2"]
		}
		#expect(drainDecision(context: held, queue: stale) == .speak(id: "s1"))
		// ...but never over someone who is talking or typing.
		var busy = held
		busy.voice = .listening
		#expect(drainDecision(context: busy, queue: stale) == .wait)
		busy.voice = .idle
		busy.isTyping = true
		#expect(drainDecision(context: busy, queue: stale) == .wait)
	}

	@Test func aHoldKeepsEverythingUnreadButWaiting() {
		let held = context { $0.isHeld = true }
		#expect(drainDecision(context: held, queue: [item("a")]) == .wait)
	}

	@Test func silentModeShowsTheOldestFreshOne() {
		let queue = [item("a", age: 20), item("b", age: 10)]
		#expect(drainDecision(context: context { $0.isSilent = true }, queue: queue) == .showSilently(id: "a"))
	}

	@Test func summarySentenceNamesTheTasks() {
		func items(_ names: [String]) -> [InboxItem] { names.map { InboxItem(name: $0, text: "x") } }
		#expect(
			InboxSpeech.summarySentence(items: items(["Icon", "Report", "Slides"]))
				== "Three tasks finished: Icon, Report and Slides. Want them one by one?")
		#expect(
			InboxSpeech.summarySentence(items: items(["A", "B", "C", "D", "E"]))
				== "Five tasks finished: A, B, C and 2 more. Want them one by one?")
		#expect(
			InboxSpeech.summarySentence(items: items(Array(repeating: "X", count: 14))).hasPrefix("14 tasks finished"))
	}

	@Test(arguments: [
		"Yes", "yeah", "Yes please", "go ahead", "one by one", "Read them", "sure", "OK read them one by one",
	])
	func yesAfterASummaryReadsThem(text: String) {
		#expect(Intent.summaryReply(text: text) == .readThem)
	}

	@Test(arguments: ["later", "Not now", "no", "no thanks", "leave them", "maybe later", "hold on"])
	func laterAfterASummaryHoldsThem(text: String) {
		#expect(Intent.summaryReply(text: text) == .later)
	}

	@Test(arguments: ["what's the weather", "yes and open Notes", "no I mean the other one", "read my email"])
	func anythingElseIsARequest(text: String) {
		#expect(Intent.summaryReply(text: text) == nil)
	}

	@Test func aLongResultSpeaksItsFirstSentencesAndPointsAtTheScreen() {
		let long =
			"I rewrote the icon set and exported every size. The app now uses the new set in all three places. "
			+ "Then I updated the README with screenshots. Finally I ran the full test suite and it passed twice. See https://example.com/long/link for more detail on the exports."
		let spoken = InboxSpeech.capped(text: long)
		#expect(
			spoken
				== "I rewrote the icon set and exported every size. The app now uses the new set in all three places. The full text is on screen."
		)
		#expect(!spoken.contains("http"))
	}

	@Test func aShortResultIsReadWhole() {
		#expect(InboxSpeech.capped(text: "Saved it to Downloads.") == "Saved it to Downloads.")
		let threeShort = "Done. Saved to Downloads. Opened it."
		#expect(InboxSpeech.capped(text: threeShort) == threeShort)
	}

	@Test func codeAndLinksAreNeverReadAloud() {
		let text =
			"Here is the fix:\n```swift\nlet x = 1\n```\nIt is in the file now. "
			+ String(repeating: "More words follow. ", count: 12)
		let spoken = InboxSpeech.capped(text: text)
		#expect(!spoken.contains("let x"))
		#expect(spoken.hasSuffix("The full text is on screen."))
	}

	@Test func oneHugeSentenceIsCutAtTheWordCap() {
		let huge = String(repeating: "word ", count: 200).trimmingCharacters(in: .whitespaces) + "."
		let spoken = InboxSpeech.capped(text: huge)
		#expect(spoken.split(separator: " ").count <= InboxSpeech.maxSpokenWords + 6)
		#expect(spoken.hasSuffix("The full text is on screen."))
	}
}

@Suite struct InboxBatchTests {
	private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

	@Test func aLoneResultWaitsOnlyForTheQuietWindow() {
		#expect(InboxSpeech.batchPause(firstArrival: t0, now: t0) == t0.addingTimeInterval(2))
	}

	@Test func eachNeighbourExtendsTheWait() {
		#expect(InboxSpeech.batchPause(firstArrival: t0, now: t0.addingTimeInterval(1.5)) == t0.addingTimeInterval(3.5))
	}

	@Test func theFirstResultNeverWaitsMoreThanFiveSeconds() {
		#expect(InboxSpeech.batchPause(firstArrival: t0, now: t0.addingTimeInterval(4)) == t0.addingTimeInterval(5))
		#expect(InboxSpeech.batchPause(firstArrival: t0, now: t0.addingTimeInterval(30)) == t0.addingTimeInterval(5))
	}

	@Test func threeResultsInABurstLandInOneSummary() {
		var context = DrainContext(voice: .idle, now: t0.addingTimeInterval(5))
		context.pausedUntil = InboxSpeech.batchPause(firstArrival: t0, now: t0.addingTimeInterval(3))
		let queue = (0..<3).map {
			InboxItem(
				id: "r\($0)", taskId: "t\($0)", name: "T\($0)", text: "x", createdAt: t0.addingTimeInterval(Double($0)))
		}
		#expect(drainDecision(context: context, queue: queue) == .speakSummary(ids: ["r0", "r1", "r2"]))
		context.now = t0.addingTimeInterval(4.9)
		#expect(drainDecision(context: context, queue: queue) == .wait)
	}
}
