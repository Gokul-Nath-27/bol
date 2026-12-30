import Foundation

/// Folders behind the accounts: new ones Bol makes under ~/.bol/accounts, and existing Claude Code folders it
/// can import. Only Bol's own folders are ever moved to the Trash; an imported one (like ~/.claude) is just unlisted.
enum AccountStore {
	static var managedRoot: URL { Constants.bolDirectory.appendingPathComponent("accounts") }

	static func newID(taken: Set<String>) -> String {
		let letters = Array("abcdefghijkmnpqrstuvwxyz23456789")
		while true {
			let id = String((0..<6).map { _ in letters.randomElement()! })
			if !taken.contains(id) { return id }
		}
	}

	static func defaultName(settings: ClaudeAccountSettings) -> String {
		var n = settings.accounts.count + 1
		while settings.accounts.contains(where: { $0.name == "Account \(n)" }) { n += 1 }
		return "Account \(n)"
	}

	/// A new, private (0700) folder for one account, as the path stored in the settings.
	static func makeFolder(id: String, root: URL = managedRoot) throws -> String {
		let folder = root.appendingPathComponent(id)
		try FileManager.default.createDirectory(
			at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		return ClaudeAccountSettings.abbreviated(path: folder.path)
	}

	static func isManaged(configDir: String, root: URL = managedRoot) -> Bool {
		let path = URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath).standardizedFileURL.path
		let base = root.standardizedFileURL.path + "/"
		return path.hasPrefix(base) && path.count > base.count
	}

	static func folderExists(configDir: String) -> Bool {
		var isDirectory: ObjCBool = false
		let exists = FileManager.default.fileExists(
			atPath: (configDir as NSString).expandingTildeInPath, isDirectory: &isDirectory)
		return exists && isDirectory.boolValue
	}

	/// Unlists the account; its folder goes to the Trash only when Bol made it. Returns the trashed folder.
	@discardableResult
	static func remove(
		id: String, from settings: inout ClaudeAccountSettings, root: URL = managedRoot,
		trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
	) -> URL? {
		guard let account = settings.account(id: id) else { return nil }
		settings.remove(id: id)
		guard isManaged(configDir: account.configDir, root: root), folderExists(configDir: account.configDir) else {
			return nil
		}
		let folder = URL(fileURLWithPath: account.expandedPath)
		do {
			try trash(folder)
			return folder
		} catch {
			Log.info(message: "accounts: couldn't trash \(folder.path): \(error)")
			return nil
		}
	}

	/// Claude Code folders in the home folder that aren't listed yet: ~/.claude and ~/.claude-*.
	static func importable(settings: ClaudeAccountSettings, home: URL = URL(fileURLWithPath: NSHomeDirectory()))
		-> [String]
	{
		let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
		let listed = Set(settings.accounts.map { URL(fileURLWithPath: $0.expandedPath).standardizedFileURL.path })
		return ([".claude"] + names.filter { $0.hasPrefix(".claude-") }.sorted())
			.map { home.appendingPathComponent($0) }
			.filter { url in
				let fm = FileManager.default
				return fm.fileExists(atPath: url.appendingPathComponent(".claude.json").path)
					|| fm.fileExists(atPath: url.appendingPathComponent("settings.json").path)
					|| fm.fileExists(atPath: url.appendingPathComponent(".credentials.json").path)
			}
			.filter { !listed.contains($0.standardizedFileURL.path) }
			.map { ClaudeAccountSettings.abbreviated(path: $0.path) }
	}

	static func importedName(configDir: String, status: ClaudeLogin.Status?) -> String {
		if let org = status?.orgName, !org.isEmpty, !org.contains("@") { return org }
		if ClaudeAccountSettings.isDefault(configDir: configDir) { return "Claude" }
		let folder = URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath).lastPathComponent
		return AccountsMigration.displayName(folder.replacingOccurrences(of: ".claude-", with: ""))
	}

	/// Ids of accounts signed in to the same email as another listed one: they share limits.
	static func duplicates(emails: [String: String]) -> Set<String> {
		var byEmail: [String: [String]] = [:]
		for (id, email) in emails { byEmail[email.lowercased(), default: []].append(id) }
		return Set(byEmail.values.filter { $0.count > 1 }.flatMap { $0 })
	}
}
