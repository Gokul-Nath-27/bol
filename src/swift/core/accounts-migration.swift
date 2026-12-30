import Foundation

/// Fills `claudeAccounts` once: from the old brain-written claude-accounts.json (folders untouched, so every
/// login keeps working), or on a fresh install with ~/.claude when Claude Code is signed in there.
enum AccountsMigration {
	private struct Legacy: Decodable {
		struct Entry: Decodable {
			let name: String
			let configDir: String
		}
		let primary: String?
		let accounts: [Entry]
		let selection: String?
	}

	static func settings(legacyData data: Data) -> ClaudeAccountSettings? {
		guard let legacy = try? JSONDecoder().decode(Legacy.self, from: data), !legacy.accounts.isEmpty else {
			return nil
		}
		let ordered =
			legacy.accounts.filter { $0.name == legacy.primary } + legacy.accounts.filter { $0.name != legacy.primary }
		var settings = ClaudeAccountSettings()
		settings.mode = .smart
		settings.strategy = legacy.selection == "primary" ? .priority : .soonestReset
		var ids = Set<String>()
		for entry in ordered {
			let id = uniqueID(base: slug(entry.name), taken: ids)
			ids.insert(id)
			settings.add(.init(id: id, name: displayName(entry.name), configDir: entry.configDir))
		}
		return settings
	}

	static func slug(_ name: String) -> String {
		let s = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
		let trimmed = String(s).split(separator: "-").joined(separator: "-")
		return trimmed.isEmpty ? "account" : trimmed
	}

	static func displayName(_ name: String) -> String { name.prefix(1).uppercased() + name.dropFirst() }

	private static func uniqueID(base: String, taken: Set<String>) -> String {
		var id = base
		var n = 2
		while taken.contains(id) {
			id = "\(base)-\(n)"
			n += 1
		}
		return id
	}

	/// Returns whether `config` changed. `isSignedIn` tells if a folder has a stored Claude Code login.
	@discardableResult
	static func apply(
		config: inout Config, bolDirectory: URL = Constants.bolDirectory,
		isSignedIn: (String) -> Bool = ClaudeAuth.hasStoredLogin(configDir:)
	) -> Bool {
		guard config.claudeAccounts.accounts.isEmpty else { return false }
		let legacy = bolDirectory.appendingPathComponent("claude-accounts.json")
		if let data = try? Data(contentsOf: legacy), let migrated = settings(legacyData: data) {
			config.claudeAccounts = migrated
			let done = legacy.appendingPathExtension("migrated")
			if FileManager.default.fileExists(atPath: done.path) {
				try? FileManager.default.trashItem(at: done, resultingItemURL: nil)
			}
			try? FileManager.default.moveItem(at: legacy, to: done)
			Log.info(message: "accounts: migrated \(migrated.accounts.count) from claude-accounts.json")
			return true
		}
		guard isSignedIn("~/.claude") else { return false }
		config.claudeAccounts.add(.init(id: "default", name: "Claude", configDir: "~/.claude"))
		Log.info(message: "accounts: using the signed-in ~/.claude")
		return true
	}
}
