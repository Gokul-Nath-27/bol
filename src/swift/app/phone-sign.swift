import AppKit
import RemoteBridge

/// The phone next to Bol's menu bar icon: solid when connected, an outline with a line through it when not,
/// so the shape says it without the colour.
enum PhoneSign: Equatable {
	case connected, away

	/// Nothing to show until a phone has linked once, or while Remote is off.
	init?(status: PhoneStatus, isRemoteOn: Bool) {
		guard isRemoteOn, status.isConnected || status.lastSeenMs != nil else { return nil }
		self = status.isConnected ? .connected : .away
	}

	static let width: CGFloat = 12

	var spoken: String { self == .connected ? "phone connected" : "phone not connected" }

	private func color(isDark: Bool) -> NSColor {
		switch (self, isDark) {
		case (.connected, true): return NSColor(srgbRed: 0.36, green: 0.86, blue: 0.55, alpha: 1)
		case (.connected, false): return NSColor(srgbRed: 0.05, green: 0.45, blue: 0.22, alpha: 1)
		case (.away, true): return NSColor(srgbRed: 1, green: 0.62, blue: 0.3, alpha: 1)
		case (.away, false): return NSColor(srgbRed: 0.7, green: 0.26, blue: 0, alpha: 1)
		}
	}

	func draw(in rect: NSRect, ink: NSColor, isDark: Bool) {
		let body = NSRect(x: rect.midX - 3.75, y: rect.midY - 6.5, width: 7.5, height: 13)
		if self == .connected {
			let shape = NSBezierPath(roundedRect: body, xRadius: 2, yRadius: 2)
			shape.appendRect(NSRect(x: body.midX - 1.25, y: body.minY + 1.5, width: 2.5, height: 1))
			shape.windingRule = .evenOdd
			color(isDark: isDark).setFill()
			shape.fill()
			return
		}
		let (from, to) = (
			NSPoint(x: rect.midX - 5, y: rect.midY - 5.5), NSPoint(x: rect.midX + 5, y: rect.midY + 5.5)
		)
		NSGraphicsContext.saveGraphicsState()
		let outside = NSBezierPath(rect: rect.insetBy(dx: -2, dy: -2))
		let length = hypot(to.x - from.x, to.y - from.y)
		let across = NSPoint(x: -(to.y - from.y) / length * 1.7, y: (to.x - from.x) / length * 1.7)
		outside.move(to: NSPoint(x: from.x + across.x, y: from.y + across.y))
		outside.line(to: NSPoint(x: to.x + across.x, y: to.y + across.y))
		outside.line(to: NSPoint(x: to.x - across.x, y: to.y - across.y))
		outside.line(to: NSPoint(x: from.x - across.x, y: from.y - across.y))
		outside.close()
		outside.windingRule = .evenOdd
		outside.addClip()
		let shape = NSBezierPath(roundedRect: body.insetBy(dx: 0.6, dy: 0.6), xRadius: 1.6, yRadius: 1.6)
		shape.lineWidth = 1.2
		ink.setStroke()
		shape.stroke()
		NSGraphicsContext.restoreGraphicsState()
		let slash = NSBezierPath()
		slash.move(to: from)
		slash.line(to: to)
		slash.lineCapStyle = .round
		slash.lineWidth = 1.5
		color(isDark: isDark).setStroke()
		slash.stroke()
	}
}

/// The phone's line in Bol's menu, from the same summary as Settings → Remote.
struct PhoneMenuLine: Equatable {
	var title: String
	var detail: String?
	var help: String?

	/// A battery reading only arrives with the phone's own messages, so an old one says how old it is.
	init(summary: PhoneSummary, battery: PhoneStatus.Battery?, now: Date = Date()) {
		var parts = [summary.link == .linked ? "Phone connected" : "Phone not connected"]
		if summary.link == .linked, let battery {
			let read = Date(timeIntervalSince1970: Double(battery.atMs) / 1000)
			let age = now.timeIntervalSince(read) > 1800 ? " " + Format.relative(date: read, now: now) : ""
			parts.append("Battery \(battery.percent)%\(age)")
		}
		if summary.link == .away { parts.append("Last seen \(summary.lastSeen)") }
		title = parts.joined(separator: " · ")
		if summary.isPaused {
			detail = "Phone control is off on the phone"
		} else if let first = summary.issues.first {
			let more = summary.issues.count - 1
			detail = "Not available: \(first.title)" + (more > 0 ? " and \(more) more" : "")
			help = summary.issues.map { "\($0.title): \($0.reason)" }.joined(separator: "\n\n")
		} else {
			help = summary.help
		}
	}
}
