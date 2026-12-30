import Foundation
import Testing

@testable import Bol

@Suite struct AccountsMigrationTests {
	private let gokulsFile = """
		{
			"primary": "work",
			"active": "work",
			"accounts": [
				{ "name": "work", "configDir": "~/.claude" },
				{ "name": "personal", "configDir": "~/.claude-account2" }
			],
			"limitedUntil": {}
		}
		"""

	private func tempBol() throws -> URL {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bol-\(UUID())")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		return dir
	}

	@Test func keepsBothFoldersNamesOrderAndSmartBehaviour() throws {
		let settings = try #require(AccountsMigration.settings(legacyData: Data(gokulsFile.utf8)))
		#expect(settings.accounts.map(\.id) == ["work", "personal"])
		#expect(settings.accounts.map(\.name) == ["Work", "Personal"])
		#expect(settings.accounts.map(\.configDir) == ["~/.claude", "~/.claude-account2"])
		#expect(settings.accounts.map(\.isEnabled) == [true, true])
		#expect(settings.mode == .smart)
		#expect(settings.strategy == .soonestReset)
	}

	@Test func primaryFirstBecomesPriorityAndThePrimaryLeads() throws {
		let json = """
			{"primary":"home","active":"home","selection":"primary","accounts":[
			{"name":"office","configDir":"~/.claude"},{"name":"home","configDir":"~/.claude-home"}]}
			"""
		let settings = try #require(AccountsMigration.settings(legacyData: Data(json.utf8)))
		#expect(settings.accounts.map(\.id) == ["home", "office"])
		#expect(settings.strategy == .priority)
	}

	@Test func runsOnceAndKeepsTheOldFileAsMigrated() throws {
		let bol = try tempBol()
		let legacy = bol.appendingPathComponent("claude-accounts.json")
		try Data(gokulsFile.utf8).write(to: legacy)
		var config = Config()
		#expect(AccountsMigration.apply(config: &config, bolDirectory: bol, isSignedIn: { _ in false }))
		#expect(config.claudeAccounts.accounts.count == 2)
		#expect(!FileManager.default.fileExists(atPath: legacy.path))
		#expect(FileManager.default.fileExists(atPath: legacy.path + ".migrated"))
		#expect(!AccountsMigration.apply(config: &config, bolDirectory: bol, isSignedIn: { _ in true }))
	}

	@Test func aFreshInstallPicksASignedInClaudeFolderOnly() throws {
		let bol = try tempBol()
		var signedOut = Config()
		#expect(!AccountsMigration.apply(config: &signedOut, bolDirectory: bol, isSignedIn: { _ in false }))
		#expect(signedOut.claudeAccounts.accounts.isEmpty)
		var signedIn = Config()
		#expect(AccountsMigration.apply(config: &signedIn, bolDirectory: bol, isSignedIn: { $0 == "~/.claude" }))
		#expect(signedIn.claudeAccounts.accounts.map(\.configDir) == ["~/.claude"])
		#expect(signedIn.claudeAccounts.mode == .smart)
	}

	@Test func slugsAreStableAndUnique() throws {
		#expect(AccountsMigration.slug("Side Project!") == "side-project")
		let json = """
			{"primary":"a","accounts":[{"name":"Work","configDir":"~/.claude"},{"name":"work","configDir":"~/.claude-w"}]}
			"""
		let settings = try #require(AccountsMigration.settings(legacyData: Data(json.utf8)))
		#expect(settings.accounts.map(\.id) == ["work", "work-2"])
	}

	/// Run with BOL_MIGRATION_HOME=<a copy of ~/.bol> to migrate that copy and check every account's login.
	@Test func migratesACopyOfThisMacsBolFolder() async throws {
		guard let path = ProcessInfo.processInfo.environment["BOL_MIGRATION_HOME"] else { return }
		let bol = URL(fileURLWithPath: path)
		var config = try Config.decoded(data: Data(contentsOf: bol.appendingPathComponent("config.json")))
		AccountsMigration.apply(config: &config, bolDirectory: bol)
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
		try encoder.encode(config).write(to: bol.appendingPathComponent("config.json"))
		#expect(config.claudeAccounts.accounts.count >= 1)
		for account in config.claudeAccounts.accounts {
			let status = await ClaudeLogin.status(configDir: account.configDir)
			print(
				"migration check: \(account.id) \(account.name) \(account.configDir) signedIn=\(status?.isLoggedIn == true)"
			)
			#expect(status?.isLoggedIn == true)
		}
	}
}

@Suite struct ClaudeAccountSettingsTests {
	private func sample() -> ClaudeAccountSettings {
		var s = ClaudeAccountSettings()
		s.accounts = [
			.init(id: "a", name: "A", configDir: "~/.claude"), .init(id: "b", name: "B", configDir: "~/.claude-b"),
			.init(id: "c", name: "C", configDir: "~/.bol/accounts/c"),
		]
		return s
	}

	@Test func newInstallsDefaultToSmartAndPriority() {
		let s = Config().claudeAccounts
		#expect(s.mode == .smart && s.strategy == .priority && s.accounts.isEmpty && s.pinned == nil)
	}

	@Test func parsesFromConfigJSONAndToleratesBadValues() throws {
		let json = """
			{"claudeAccounts":{"mode":"weird","strategy":"mostHeadroom","pinned":"b",
			"accounts":[{"id":"a","name":"A","configDir":"~/.claude"},{"id":"b","name":"B","configDir":"~/x","isEnabled":false}],
			"rules":[{"account":"a","days":[6,7],"from":"10:00","to":"12:00"}]}}
			"""
		let s = try Config.decoded(data: Data(json.utf8)).claudeAccounts
		#expect(s.mode == .smart)
		#expect(s.strategy == .mostHeadroom)
		#expect(s.pinned == "b")
		#expect(s.accounts.map(\.isEnabled) == [true, false])
		#expect(s.rules == [.init(account: "a", days: [6, 7], from: "10:00", to: "12:00")])
	}

	@Test func roundTripsInTheShapeTheBrainReads() throws {
		var s = sample()
		s.pin(id: "b")
		let object = try #require(
			try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
		#expect(object["mode"] as? String == "manual")
		#expect(object["pinned"] as? String == "b")
		let accounts = try #require(object["accounts"] as? [[String: Any]])
		#expect(accounts.map { $0["id"] as? String } == ["a", "b", "c"])
		#expect(accounts.map { $0["isEnabled"] as? Bool } == [true, true, true])
	}

	@Test func reorderRenameEnableAndPin() {
		var s = sample()
		s.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
		#expect(s.accounts.map(\.id) == ["c", "a", "b"])
		s.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
		#expect(s.accounts.map(\.id) == ["a", "b", "c"])
		s.rename(id: "a", to: "  Work ")
		s.rename(id: "b", to: "   ")
		#expect(s.accounts.map(\.name) == ["Work", "B", "C"])
		#expect(s.accounts[0].id == "a")
		s.setEnabled(id: "c", isEnabled: false)
		s.pin(id: "c")
		#expect(s.mode == .manual && s.pinned == "c" && s.account(id: "c")?.isEnabled == true)
		s.useSmart()
		#expect(s.mode == .smart && s.pinned == nil)
	}

	@Test func removingThePinnedAccountGoesBackToSmartAndDropsItsRules() {
		var s = sample()
		s.rules = [.init(account: "b"), .init(account: "a")]
		s.pin(id: "b")
		s.remove(id: "b")
		#expect(s.mode == .smart && s.pinned == nil)
		#expect(s.rules.map(\.account) == ["a"])
	}

	@Test func theSameFolderIsNeverListedTwice() {
		var s = sample()
		s.add(.init(id: "z", name: "Z", configDir: NSHomeDirectory() + "/.claude-b"))
		#expect(s.accounts.count == 3)
	}
}

@Suite struct AccountStoreTests {
	private func tempRoot() throws -> URL {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bol-accounts-\(UUID())")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		return dir
	}

	@Test func removeTrashesOnlyBolManagedFolders() throws {
		let root = try tempRoot()
		let managed = try AccountStore.makeFolder(id: "k3f9q2", root: root)
		let attributes = try FileManager.default.attributesOfItem(atPath: (managed as NSString).expandingTildeInPath)
		#expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
		var s = ClaudeAccountSettings()
		s.accounts = [
			.init(id: "default", name: "Claude", configDir: "~/.claude"),
			.init(id: "k3f9q2", name: "Side", configDir: managed),
		]
		var trashed: [URL] = []
		let none = AccountStore.remove(id: "default", from: &s, root: root) { trashed.append($0) }
		#expect(none == nil && trashed.isEmpty)
		#expect(s.accounts.map(\.id) == ["k3f9q2"])
		let gone = AccountStore.remove(id: "k3f9q2", from: &s, root: root) { trashed.append($0) }
		#expect(gone != nil && trashed.count == 1)
		#expect(trashed[0].lastPathComponent == "k3f9q2")
		#expect(s.accounts.isEmpty)
	}

	@Test func onlyFoldersInsideTheRootCountAsManaged() throws {
		let root = try tempRoot()
		#expect(AccountStore.isManaged(configDir: root.appendingPathComponent("abc").path, root: root))
		#expect(!AccountStore.isManaged(configDir: root.path, root: root))
		#expect(!AccountStore.isManaged(configDir: root.appendingPathComponent("../x").path, root: root))
		#expect(!AccountStore.isManaged(configDir: "~/.claude", root: root))
	}

	@Test func offersUnlistedClaudeFoldersForImport() throws {
		let home = try tempRoot()
		for name in [".claude", ".claude-account2", ".claude-empty", ".claudex"] {
			try FileManager.default.createDirectory(
				at: home.appendingPathComponent(name), withIntermediateDirectories: true)
		}
		for name in [".claude", ".claude-account2"] {
			try Data("{}".utf8).write(to: home.appendingPathComponent(name).appendingPathComponent(".claude.json"))
		}
		var s = ClaudeAccountSettings()
		#expect(AccountStore.importable(settings: s, home: home).count == 2)
		s.accounts = [.init(id: "a", name: "A", configDir: home.appendingPathComponent(".claude").path)]
		#expect(
			AccountStore.importable(settings: s, home: home).map { ($0 as NSString).lastPathComponent } == [
				".claude-account2"
			])
	}

	@Test func flagsTwoFoldersOnTheSameEmail() {
		let dupes = AccountStore.duplicates(emails: ["a": "Me@x.com", "b": "me@x.com", "c": "you@x.com"])
		#expect(dupes == ["a", "b"])
	}

	@Test func newIDsAndNamesDontCollide() {
		let id = AccountStore.newID(taken: ["abc"])
		#expect(id.count == 6 && id != "abc")
		var s = ClaudeAccountSettings()
		s.accounts = [.init(id: "a", name: "Account 2", configDir: "~/.claude")]
		#expect(AccountStore.defaultName(settings: s) == "Account 3")
	}
}

@Suite struct AccountsProtocolTests {
	@Test func readsClaudeAuthStatus() {
		let json = """
			{"loggedIn": true, "authMethod": "claude.ai", "email": "gokul@example.com", "orgName": "Paperflite",
			"subscriptionType": "team"}
			"""
		let status = ClaudeLogin.parse(json: json)
		#expect(status?.isLoggedIn == true)
		#expect(status?.maskedEmail == "g***@example.com")
		#expect(status?.plan == "Claude Team")
		#expect(ClaudeLogin.parse(json: #"{"loggedIn": false, "authMethod": "none"}"#)?.isLoggedIn == false)
		#expect(ClaudeLogin.parse(json: "garbage") == nil)
	}

	@Test func theDefaultFolderSignsInWithoutConfigDir() {
		#expect(ClaudeLogin.environment(configDir: "~/.claude").isEmpty)
		#expect(
			ClaudeLogin.environment(configDir: "~/.bol/accounts/x")["CLAUDE_CONFIG_DIR"] == NSHomeDirectory()
				+ "/.bol/accounts/x")
	}

	@Test func decodesTheBrainsReport() throws {
		let json = """
			{"type":"accounts","active":"work","reason":"Work is first in your list","isAllLimited":false,
			"resumesAt":null,"accounts":[{"id":"work","status":"ok","limitedUntil":null},
			{"id":"personal","status":"limited","limitedUntil":"2026-12-30T15:30:00.000Z"},
			{"id":"x","status":"somethingNew","limitedUntil":null}]}
			"""
		let report = try JSONDecoder().decode(AccountsReport.self, from: Data(json.utf8))
		#expect(report.active == "work")
		#expect(report.entry(id: "personal")?.status == .limited)
		#expect(report.entry(id: "personal")?.limitedUntil != nil)
		#expect(report.entry(id: "x")?.status == .ok)
	}

	@Test func nowUsingLineReadsNaturally() {
		var config = Config()
		config.claudeAccounts.accounts = [
			.init(id: "work", name: "Work", configDir: "~/.claude"),
			.init(id: "personal", name: "Personal", configDir: "~/.claude-account2"),
		]
		let model = SettingsModel(config: config)
		model.accountsReport = AccountsReport(
			active: "personal", reason: "Personal resets its weekly limit first", accounts: [])
		#expect(model.nowUsingText == "Now using Personal because Personal resets its weekly limit first")
		model.accountsReport = AccountsReport(active: "work", reason: "You picked Work", accounts: [])
		#expect(model.nowUsingText == "Now using Work because you picked Work")
	}
}
