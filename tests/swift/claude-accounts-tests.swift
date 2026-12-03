import Foundation
import Testing

@testable import Bol

@Suite struct ClaudeAccountsTests {
	private func accounts(limitedUntil: [String: String]) throws -> ClaudeAccounts {
		let json: [String: Any] = [
			"primary": "work", "active": "personal",
			"accounts": [
				["name": "work", "configDir": "~/.claude"], ["name": "personal", "configDir": "~/.claude-account2"],
			],
			"limitedUntil": limitedUntil,
		]
		return try JSONDecoder().decode(ClaudeAccounts.self, from: JSONSerialization.data(withJSONObject: json))
	}

	@Test func readsTheBrainsFile() throws {
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("accounts-\(UUID()).json")
		try Data(#"{"primary":"work","active":"work","accounts":[{"name":"work","configDir":"~/.claude"}]}"#.utf8)
			.write(to: file)
		let loaded = ClaudeAccounts.load(file: file)
		#expect(loaded?.active == "work")
		#expect(loaded?.limitedUntil == nil)
		#expect(ClaudeAccounts.load(file: file.appendingPathExtension("missing")) == nil)
	}

	@Test func showsALimitOnlyUntilItResets() throws {
		let now = ISO8601DateFormatter().date(from: "2026-12-03T14:00:00Z")!
		let claude = try accounts(limitedUntil: ["work": "2026-12-03T15:30:00.000Z"])
		#expect(claude.limitedUntil(name: "work", now: now) != nil)
		#expect(claude.limitedUntil(name: "personal", now: now) == nil)
		#expect(claude.title(account: claude.accounts[0], now: now).hasPrefix("work (primary) · limited until"))
		#expect(claude.title(account: claude.accounts[1], now: now) == "personal")
		let later = now.addingTimeInterval(3 * 3600)
		#expect(claude.title(account: claude.accounts[0], now: later) == "work (primary)")
	}
}
