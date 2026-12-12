import Testing

@testable import Bol

@Suite struct InboxIntentTests {
	@Test(arguments: [
		"What did I miss?", "what did I miss", "Read my updates", "read my updates please", "any updates",
		"Do I have any updates?",
		"tell me my updates", "play the updates", "OK what have I missed", "updates", "read them to me",
		"give me the new updates",
	])
	func recognizesWhatDidIMiss(text: String) {
		#expect(Intent.inboxCommand(text: text) == .whatDidIMiss)
	}

	@Test(arguments: [
		"Skip", "skip it", "Next", "next one", "skip this one", "please skip", "next update", "skip to the next one",
	])
	func recognizesSkip(text: String) {
		#expect(Intent.inboxCommand(text: text) == .skip)
	}

	@Test(arguments: [
		"Clear updates", "clear my updates", "dismiss all updates", "clear all the notifications", "mark them as read",
		"mark all read",
		"clear the inbox", "dismiss the updates please",
	])
	func recognizesClear(text: String) {
		#expect(Intent.inboxCommand(text: text) == .clear)
	}

	@Test(arguments: [
		"read it again", "Read that again", "play it again", "read that one more time", "read the last update",
	])
	func recognizesReadAgain(text: String) {
		#expect(Intent.inboxCommand(text: text) == .readAgain)
	}

	@Test(arguments: [
		"what did I miss in the standup notes", "read my email updates and summarise",
		"skip the intro and play the song",
		"next week's calendar", "clear the cache and restart", "dismiss the notification from Slack on my Mac",
		"read it again and fix the typo", "what are the updates to React 20", "update my resume",
	])
	func requestsThatMerelyUseTheseWordsAreRequests(text: String) {
		#expect(Intent.inboxCommand(text: text) == nil)
	}

	// "Stop" is a different command: it stops tasks and speech, and the inbox is untouched (see the
	// controller tests in the scripted run). Its phrases are never inbox commands.
	@Test(arguments: ["stop", "never mind", "cancel that", "forget it"])
	func stopIsNotAnInboxCommand(text: String) {
		#expect(Intent.inboxCommand(text: text) == nil)
		#expect(Intent.isStopCommand(text: text))
	}

	@Test func inboxCommandsAreNotStopOrBackgroundCommands() {
		for text in ["what did I miss", "skip", "clear updates", "read it again"] {
			#expect(!Intent.isStopCommand(text: text))
			#expect(!Intent.isBackgroundCommand(text: text))
			#expect(Intent.backgroundRequest(text: text) == nil)
			#expect(Intent.foregroundRequest(text: text) == nil)
		}
	}
}
