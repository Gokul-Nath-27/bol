import Foundation
import RemoteBridge
import Testing

@testable import Bol

@Suite struct PhoneSummaryTests {
	private let now = Date(timeIntervalSince1970: 1_800_000_000)

	private func status(isConnected: Bool, tools: Int = 0, seenAgo: Double? = nil) -> PhoneStatus {
		var status = PhoneStatus.offline
		status.isConnected = isConnected
		status.tools = (0..<tools).map { PhoneToolDTO(name: "tool-\($0)", v: 1) }
		status.lastSeenMs = seenAgo.map { Int64((now.timeIntervalSince1970 - $0) * 1000) }
		status.appVersion = seenAgo == nil ? nil : "0.8"
		status.issues = [PhoneIssueDTO(area: "screen", title: "Screen", reason: "Kept off.")]
		return status
	}

	@Test func aLinkedPhoneShowsItsToolsAndWhatIsMissing() {
		let summary = PhoneSummary(
			status: status(isConnected: true, tools: 18, seenAgo: 0), hasTailscale: true, now: now)
		#expect(summary.linkText == "Linked" && summary.help == nil && summary.lastSeen == "Now")
		#expect(summary.tools == "18 available" && summary.version == "Bol for Android 0.8")
		#expect(summary.issues.map(\.reason) == ["Kept off."])
	}

	@Test func aPhoneThatLeftSaysWhenAndWhatToCheck() {
		let summary = PhoneSummary(status: status(isConnected: false, seenAgo: 20), hasTailscale: true, now: now)
		#expect(summary.link == .away && summary.lastSeen == "just now" && summary.issues.isEmpty)
		#expect(summary.help?.contains("on the phone") == true)
		let noTailscale = PhoneSummary(status: status(isConnected: false), hasTailscale: false, now: now)
		#expect(noTailscale.link == .never && noTailscale.help?.contains("on this Mac") == true)
	}

	@Test func switchingPhoneAccessOffIsNotAFullLink() {
		let summary = PhoneSummary(status: status(isConnected: true, seenAgo: 0), hasTailscale: true, now: now)
		#expect(summary.linkText == "Linked, but phone access is off")
	}
}
