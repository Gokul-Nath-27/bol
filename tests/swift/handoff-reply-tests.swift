import Testing

@testable import Bol

@Suite struct HandoffReplyTests {
	@Test(arguments: ["On it, I'll tell you when it's done.", "On it.", "", "Started. It'll take about ten minutes."])
	func aBareAcknowledgementStaysQuiet(text: String) {
		#expect(HandoffReply.isBareAcknowledgement(text))
	}

	@Test(arguments: [
		"Yes, it should. If you say play, it should play. I'm changing that now, and it takes about fifteen minutes.",
		"On it. Which one, Arun G?",
	])
	func aReplyWithSomethingToSayIsSpoken(text: String) {
		#expect(!HandoffReply.isBareAcknowledgement(text))
	}
}
