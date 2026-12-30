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

	@Test func anAccountWhoseUsageCantBeReadSaysWhy() {
		let usage = AccountUsage(result: .failure(ServiceProblem(title: "Not signed in", detail: "")))
		#expect(usage.unavailableReason == "Not signed in" && usage.limits.isEmpty)
		let limits = PlanUsage.parse(object: [
			"five_hour": ["utilization": 55], "seven_day": ["utilization": 20],
		])
		let ok = AccountUsage(result: .success(limits))
		#expect(ok.session?.percent == 55 && ok.weekly?.percent == 20)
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
}
