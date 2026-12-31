import RemoteBridge
import SwiftUI

/// What Settings → Remote says about the phone, in words.
struct PhoneSummary: Equatable {
	enum Link: Equatable { case linked, away, never }

	var link: Link
	var linkText: String
	var help: String?
	var version: String
	var tools: String
	var lastSeen: String
	var issues: [PhoneIssueDTO]
	var isPaused: Bool

	init(status: PhoneStatus, hasTailscale: Bool, now: Date = Date()) {
		let seen = status.lastSeenMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
		link = status.isConnected ? .linked : seen == nil ? .never : .away
		isPaused = status.isConnected && status.tools.isEmpty
		switch link {
		case .linked: linkText = isPaused ? "Linked, but phone access is off" : "Linked"
		case .away: linkText = "Not connected"
		case .never: linkText = "Not seen since Bol started"
		}
		if link != .linked {
			help =
				hasTailscale
				? "Check that Tailscale is connected on the phone and Phone access is on in the Bol app."
				: "Tailscale isn't running on this Mac, so the phone can't reach it."
		}
		version = status.appVersion.map { "Bol for Android \($0)" } ?? "Not known yet"
		tools = status.isConnected ? "\(status.tools.count) available" : "None while the phone is away"
		lastSeen = status.isConnected ? "Now" : seen.map { Format.relative(date: $0, now: now) } ?? "Not yet"
		issues = status.isConnected ? status.issues : []
	}
}

struct PhoneSection: View {
	let summary: PhoneSummary

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			SettingsGroup(title: "Phone") {
				SettingsRow("Link", icon: "iphone.gen3.radiowaves.left.and.right", help: summary.help) {
					StatusDot(text: summary.linkText, color: color)
				}
				SettingsRow("App", icon: "app.badge.checkmark") { value(summary.version) }
				SettingsRow("Phone tools", icon: "wrench.and.screwdriver") { value(summary.tools) }
				SettingsRow("Last seen", icon: "clock") { value(summary.lastSeen) }
			}
			if !summary.issues.isEmpty {
				SettingsGroup(title: "Not available on the phone") {
					ForEach(summary.issues, id: \.area) { issue in
						VStack(alignment: .leading, spacing: 2) {
							Text(issue.title).font(UI.body)
							Text(issue.reason).font(UI.caption).foregroundStyle(.secondary)
								.fixedSize(horizontal: false, vertical: true)
						}
						.frame(maxWidth: .infinity, alignment: .leading)
						.padding(.horizontal, 14).padding(.vertical, 10)
						.accessibilityElement(children: .combine)
					}
				}
			}
		}
	}

	private var color: Color {
		switch summary.link {
		case .linked: return summary.tools.hasPrefix("0 ") ? .orange : .green
		case .away: return .orange
		case .never: return .secondary
		}
	}

	private func value(_ text: String) -> some View {
		Text(text).font(UI.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
	}
}
