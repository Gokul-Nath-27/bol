import Foundation
import Testing

@testable import Bol

@Suite struct PlanUsageTests {
	@Test func listsTheCurrentSessionFirst() {
		let limits = PlanUsage.parse(object: [
			"limits": [
				["kind": "session", "group": "session", "percent": 40],
				["kind": "weekly", "group": "weekly", "percent": 12],
				[
					"kind": "weekly", "group": "weekly", "percent": 30,
					"scope": ["model": ["display_name": "Opus"]],
				],
			]
		])
		#expect(limits.map(\.title) == ["Current session", "Weekly · all models", "Weekly · Opus"])
	}

	@Test func readsTheSessionInOlderResponsesToo() {
		let limits = PlanUsage.parse(object: [
			"five_hour": ["utilization": 55], "seven_day": ["utilization": 20], "seven_day_opus": NSNull(),
		])
		#expect(limits.map(\.title) == ["Current session", "Weekly · all models"])
		#expect(PlanUsage.parse(object: ["five_hour": NSNull()]).isEmpty)
	}

	private func accounts() throws -> ClaudeAccounts {
		let json = #"""
			{"primary":"work","active":"personal","accounts":[{"name":"work","configDir":"~/.claude"},
			{"name":"personal","configDir":"~/.claude-account2"}],"limitedUntil":{"work":"2026-12-13T00:00:00.000Z"}}
			"""#
		return try JSONDecoder().decode(ClaudeAccounts.self, from: Data(json.utf8))
	}

	@Test func marksOnlyTheAccountBolIsUsingAsActive() throws {
		let claude = try accounts()
		let now = ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z")!
		let work = AccountUsage(account: claude.accounts[0], in: claude, result: .success([]), now: now)
		let personal = AccountUsage(account: claude.accounts[1], in: claude, result: .success([]), now: now)
		#expect(work.isPrimary && !work.isActive && work.title == "Work")
		#expect(personal.isActive && !personal.isPrimary)
		#expect(work.limitText(now: now)?.hasPrefix("Limit reached, available again at") == true)
		#expect(personal.limitText(now: now) == nil)
	}

	@Test func anAccountThatFailsKeepsItsReasonAndNoLimits() throws {
		let claude = try accounts()
		let problem = ServiceProblem(title: "Not signed in", detail: "")
		let usage = AccountUsage(account: claude.accounts[1], in: claude, result: .failure(problem))
		#expect(usage.unavailableReason == "Not signed in" && usage.limits.isEmpty)
	}

	@Test func findsEachFoldersKeychainItem() {
		let home = FileManager.default.homeDirectoryForCurrentUser.path
		#expect(ClaudeAuth.keychainService(configDir: home + "/.claude") == "Claude Code-credentials")
		#expect(
			ClaudeAuth.keychainService(configDir: "/Users/gokul/.claude-account2") == "Claude Code-credentials-d26c7d48"
		)
		#expect(
			ClaudeAuth.keychainService(configDir: "/Users/gokul/.claude-account2/")
				== "Claude Code-credentials-d26c7d48")
	}

	@Test func putsTheActiveAccountFirstWhicheverItIs() throws {
		let claude = try accounts()
		let usages = claude.accounts.map { AccountUsage(account: $0, in: claude, result: .success([])) }
		#expect(AccountUsage.activeFirst(usages).map(\.name) == ["personal", "work"])
		#expect(AccountUsage.activeFirst(usages.reversed()).map(\.name) == ["personal", "work"])
	}
}
