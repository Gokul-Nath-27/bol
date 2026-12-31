import AppKit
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

	// MARK: The menu bar

	private func line(_ status: PhoneStatus, battery: PhoneStatus.Battery? = nil) -> PhoneMenuLine {
		PhoneMenuLine(summary: PhoneSummary(status: status, hasTailscale: true, now: now), battery: battery, now: now)
	}

	private func battery(_ percent: Int, minutesAgo: Double) -> PhoneStatus.Battery {
		PhoneStatus.Battery(percent: percent, atMs: Int64((now.timeIntervalSince1970 - minutesAgo * 60) * 1000))
	}

	@Test func theSignNeedsARemoteThatIsOnAndAPhoneThatWasPaired() {
		let linked = status(isConnected: true, tools: 3, seenAgo: 0)
		let away = status(isConnected: false, seenAgo: 90)
		#expect(PhoneSign(status: linked, isRemoteOn: true) == .connected)
		#expect(PhoneSign(status: away, isRemoteOn: true) == .away)
		#expect(PhoneSign(status: status(isConnected: false), isRemoteOn: true) == nil)
		#expect(
			PhoneSign(status: linked, isRemoteOn: false) == nil && PhoneSign(status: away, isRemoteOn: false) == nil)
	}

	@Test func theMenuLineSaysStateBatteryAndWhatIsMissing() {
		var phone = status(isConnected: true, tools: 3, seenAgo: 0)
		#expect(line(phone, battery: battery(64, minutesAgo: 5)).title == "Phone connected · Battery 64%")
		#expect(line(phone).title == "Phone connected")
		#expect(line(phone).detail == "Not available: Screen" && line(phone).help == "Screen: Kept off.")
		phone.issues.append(PhoneIssueDTO(area: "calls", title: "Calls", reason: "No permission."))
		#expect(line(phone).detail == "Not available: Screen and 1 more")
		phone.tools = []
		#expect(line(phone).detail == "Phone control is off on the phone")
	}

	@Test func anOldBatteryReadingSaysSoAndIsLeftOutWhileAway() {
		let phone = status(isConnected: true, tools: 3, seenAgo: 0)
		let old = line(phone, battery: battery(64, minutesAgo: 120)).title
		#expect(old.hasPrefix("Phone connected · Battery 64% ") && old.count > "Phone connected · Battery 64% ".count)
		let away = line(status(isConnected: false, seenAgo: 20), battery: battery(64, minutesAgo: 1))
		#expect(away.title == "Phone not connected · Last seen just now")
		#expect(away.detail == nil && away.help?.contains("Tailscale") == true)
	}

	@Test func theSignDiffersInShapeNotOnlyInColour() throws {
		func inked(_ sign: PhoneSign?) throws -> Int {
			let image = BarsIcon.image(heights: BarsIcon.idle, phone: sign)
			let rep = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
			return (0..<rep.pixelsWide).reduce(0) { sum, x in
				sum + (0..<rep.pixelsHigh).filter { (rep.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.5 }.count
			}
		}
		let (none, connected, away) = (try inked(nil), try inked(.connected), try inked(.away))
		#expect(away > none && connected > away + (away - none) / 4)
		#expect(BarsIcon.image(heights: BarsIcon.idle).isTemplate)
	}
}
