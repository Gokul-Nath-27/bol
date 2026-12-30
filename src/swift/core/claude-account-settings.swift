import Foundation

/// The Claude accounts Bol runs on, in priority order (`claudeAccounts` in config.json). The app is the only
/// writer; the brain reads it and decides which account to use (see account-policy.ts).
struct ClaudeAccountSettings: Codable, Equatable {
	enum Mode: String, Codable, CaseIterable {
		case smart, manual

		init(from decoder: Decoder) throws {
			self = Mode(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .smart
		}
	}

	enum Strategy: String, Codable, CaseIterable {
		case priority, soonestReset, mostHeadroom

		init(from decoder: Decoder) throws {
			self = Strategy(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .priority
		}

		var title: String {
			switch self {
			case .priority: return "Priority order"
			case .soonestReset: return "Soonest reset"
			case .mostHeadroom: return "Most headroom"
			}
		}

		var subtitle: String {
			switch self {
			case .priority: return "Top account until it hits a limit"
			case .soonestReset: return "Spend the allowance that renews first"
			case .mostHeadroom: return "Lowest weekly usage first"
			}
		}
	}

	struct Account: Codable, Equatable, Identifiable {
		let id: String
		var name: String
		/// Never changes: Claude Code keys the folder's keychain login by its path.
		let configDir: String
		var isEnabled = true

		init(id: String, name: String, configDir: String, isEnabled: Bool = true) {
			self.id = id
			self.name = name
			self.configDir = configDir
			self.isEnabled = isEnabled
		}

		init(from decoder: Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			id = try c.decode(String.self, forKey: .id)
			name = try c.decode(String.self, forKey: .name)
			configDir = try c.decode(String.self, forKey: .configDir)
			isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
		}

		var expandedPath: String { (configDir as NSString).expandingTildeInPath }
		var isDefaultFolder: Bool { ClaudeAccountSettings.isDefault(configDir: configDir) }
	}

	/// Lifts `account` to the top while the days (1 = Monday … 7 = Sunday) and local hours match.
	struct Rule: Codable, Equatable {
		var account: String
		var days: [Int] = [1, 2, 3, 4, 5]
		var from = "09:00"
		var to = "18:00"
	}

	var mode = Mode.smart
	var pinned: String? = nil
	var strategy = Strategy.priority
	var accounts: [Account] = []
	var rules: [Rule] = []

	init() {}

	init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: CodingKeys.self)
		mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .smart
		pinned = try? c.decodeIfPresent(String.self, forKey: .pinned)
		strategy = (try? c.decodeIfPresent(Strategy.self, forKey: .strategy)) ?? .priority
		accounts = (try? c.decodeIfPresent([Account].self, forKey: .accounts)) ?? []
		rules = (try? c.decodeIfPresent([Rule].self, forKey: .rules)) ?? []
	}

	func account(id: String?) -> Account? { accounts.first { $0.id == id } }

	static func isDefault(configDir: String) -> Bool {
		let path = (configDir as NSString).expandingTildeInPath
		let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
		return trimmed == NSHomeDirectory() + "/.claude"
	}

	/// "~/.claude" for paths in the home folder, so the file reads the same on every Mac.
	static func abbreviated(path: String) -> String {
		let home = NSHomeDirectory()
		return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
	}

	// MARK: Changes

	mutating func rename(id: String, to name: String) {
		let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, let i = accounts.firstIndex(where: { $0.id == id }) else { return }
		accounts[i].name = trimmed
	}

	mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
		var moved = accounts
		let items = source.sorted().map { moved[$0] }
		for index in source.sorted(by: >) { moved.remove(at: index) }
		let shift = source.filter { $0 < destination }.count
		moved.insert(contentsOf: items, at: max(0, min(moved.count, destination - shift)))
		accounts = moved
	}

	mutating func setEnabled(id: String, isEnabled: Bool) {
		guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
		accounts[i].isEnabled = isEnabled
	}

	/// Manual mode on this account.
	mutating func pin(id: String) {
		guard account(id: id) != nil else { return }
		mode = .manual
		pinned = id
		setEnabled(id: id, isEnabled: true)
	}

	mutating func useSmart() {
		mode = .smart
		pinned = nil
	}

	mutating func add(_ account: Account) {
		guard !accounts.contains(where: { $0.id == account.id || $0.expandedPath == account.expandedPath }) else {
			return
		}
		accounts.append(account)
	}

	/// Unlists it; a pinned account going away puts Bol back on Smart.
	mutating func remove(id: String) {
		accounts.removeAll { $0.id == id }
		rules.removeAll { $0.account == id }
		if pinned == id { useSmart() }
	}
}
