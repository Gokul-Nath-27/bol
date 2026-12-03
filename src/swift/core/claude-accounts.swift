import Foundation

/// The Claude accounts Bol can run on (~/.bol/claude-accounts.json, kept by the brain: see accounts.ts). When
/// one hits its 5-hour or weekly limit the brain moves to the next, and back to the primary once it resets.
struct ClaudeAccounts: Decodable, Equatable {
	struct Account: Decodable, Equatable {
		let name: String
		let configDir: String
	}

	let primary: String
	let active: String
	let accounts: [Account]
	let limitedUntil: [String: String]?

	static func load(file: URL = Constants.claudeAccountsFile) -> ClaudeAccounts? {
		guard let data = try? Data(contentsOf: file) else { return nil }
		return try? JSONDecoder().decode(ClaudeAccounts.self, from: data)
	}

	/// When `name`'s limit resets, if it's limited now.
	func limitedUntil(name: String, now: Date = Date()) -> Date? {
		guard let text = limitedUntil?[name] else { return nil }
		let formatter = ISO8601DateFormatter()
		formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
		guard let date = formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text), date > now else {
			return nil
		}
		return date
	}

	/// The menu line for one account: "personal", "work · limited until 9:00 PM".
	func title(account: Account, now: Date = Date()) -> String {
		var title = account.name + (account.name == primary ? " (primary)" : "")
		if let until = limitedUntil(name: account.name, now: now) {
			let sameDay = Calendar.current.isDate(until, inSameDayAs: now)
			let style = DateFormatter()
			style.dateStyle = sameDay ? .none : .medium
			style.timeStyle = .short
			title += " · limited until \(style.string(from: until))"
		}
		return title
	}
}
