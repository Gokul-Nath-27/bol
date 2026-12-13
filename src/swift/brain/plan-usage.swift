import Foundation

/// One Claude subscription limit (session, weekly...).
struct PlanLimit: Identifiable, Equatable {
	enum Severity: String {
		case normal, warning, critical

		/// The API's open-ended severity names; anything unknown reads as normal.
		init(apiValue: String?) {
			switch apiValue {
			case "critical", "exceeded", "blocked": self = .critical
			case "warning": self = .warning
			default: self = .normal
			}
		}
	}

	let id: String
	let title: String
	let subtitle: String
	/// 0...100.
	let percent: Double
	let severity: Severity
	let resetsAt: Date?
	let isActive: Bool
}

/// One Claude account's usage card: who it is, whether Bol is on it or it's out of limit, and its limits or why
/// they couldn't be read.
struct AccountUsage: Identifiable, Equatable {
	let name: String
	let isPrimary: Bool
	/// The account Bol is really running on.
	let isActive: Bool
	/// When the account's limit resets, while it's limited.
	let limitedUntil: Date?
	let limits: [PlanLimit]
	/// Short reason the usage couldn't be read.
	let unavailableReason: String?

	var id: String { name }

	init(
		account: ClaudeAccounts.Account, in accounts: ClaudeAccounts, result: Result<[PlanLimit], ServiceProblem>,
		now: Date = Date()
	) {
		name = account.name
		isPrimary = account.name == accounts.primary
		isActive = account.name == accounts.active
		limitedUntil = accounts.limitedUntil(name: account.name, now: now)
		switch result {
		case .success(let limits):
			self.limits = limits
			unavailableReason = nil
		case .failure(let problem):
			limits = []
			unavailableReason = problem.title
		}
	}

	/// The account Bol is running on first, the rest below it in their configured order.
	static func activeFirst(_ usages: [AccountUsage]) -> [AccountUsage] {
		usages.filter(\.isActive) + usages.filter { !$0.isActive }
	}

	/// The weekly "all models" limit.
	var weekly: PlanLimit? { limits.first { $0.title == "Weekly · all models" } }

	/// "Work", "Personal".
	var title: String { name.prefix(1).uppercased() + name.dropFirst() }

	/// "Limit reached, available again at 9:00 PM" (with the day when it isn't today).
	func limitText(now: Date = Date()) -> String? {
		guard let limitedUntil else { return nil }
		let style = DateFormatter()
		style.dateStyle = Calendar.current.isDate(limitedUntil, inSameDayAs: now) ? .none : .medium
		style.timeStyle = .short
		return "Limit reached, available again at \(style.string(from: limitedUntil))"
	}
}

/// Which account Bol prefers for the next conversation, and why (mirrors the brain's choice in accounts.ts).
struct AccountPreference: Equatable {
	let name: String
	let reason: String

	static func choose(
		usages: [AccountUsage], primary: String, isSmart: Bool, now: Date = Date()
	) -> AccountPreference? {
		let free = usages.filter { $0.limitedUntil == nil }
		guard let first = free.first ?? usages.first else { return nil }
		let primaryFirst = free.first { $0.isPrimary } ?? first
		func fallback(_ why: String) -> AccountPreference {
			AccountPreference(name: primaryFirst.title, reason: why)
		}
		if free.isEmpty { return AccountPreference(name: first.title, reason: "every account is at a limit") }
		if !isSmart { return fallback("Primary first") }
		let unknown = free.filter {
			guard let weekly = $0.weekly else { return true }
			return weekly.resetsAt.map { $0 <= now } ?? false
		}
		if !unknown.isEmpty {
			return fallback(
				"usage unavailable for \(unknown.map(\.title).joined(separator: ", ")), using primary first")
		}
		let room = free.filter { ($0.weekly?.percent ?? 100) < 100 }
		if room.isEmpty { return fallback("no account has weekly room left") }
		let ranked = room.enumerated().sorted { a, b in
			let ra = a.element.weekly?.resetsAt ?? .distantFuture
			let rb = b.element.weekly?.resetsAt ?? .distantFuture
			if ra != rb { return ra < rb }
			if a.element.isPrimary != b.element.isPrimary { return a.element.isPrimary }
			return a.offset < b.offset
		}
		let best = ranked[0].element
		let weekly = best.weekly
		var detail = "\(Int((weekly?.percent ?? 0).rounded()))% used"
		if let date = weekly?.resetsAt {
			let style = DateFormatter()
			style.dateFormat = "EEE h:mm a"
			detail = "resets \(style.string(from: date)), \(detail)"
		}
		let why = room.count > 1 ? "weekly limit resets first (\(detail))" : "only account with weekly room (\(detail))"
		return AccountPreference(name: best.title, reason: why)
	}
}

/// Claude subscription usage, from the same endpoint Claude Code's /usage uses.
enum PlanUsage {
	private static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

	/// Throws a `ServiceProblem` that says what went wrong.
	static func fetch() async throws -> [PlanLimit] {
		guard let token = await ClaudeAuth.accessToken() else {
			throw ServiceProblem(
				title: "Not signed in to Claude Code", detail: "Sign in from Settings → Assistant.",
				fix: .signInToClaude)
		}
		return try await fetch(token: token, forgetsRejectedLogin: true)
	}

	/// One account's usage with that account's own login, which is only read: never refreshed or rewritten.
	static func fetch(configDir: String) async throws -> [PlanLimit] {
		switch await ClaudeAuth.storedToken(configDir: configDir) {
		case .token(let token): return try await fetch(token: token, forgetsRejectedLogin: false)
		case .missing:
			throw ServiceProblem(
				title: "Not signed in", detail: "Sign in to this account with Claude Code.", fix: .signInToClaude)
		case .expired:
			throw ServiceProblem(
				title: "Login expired", detail: "Claude Code refreshes it the next time this account runs.")
		}
	}

	/// Every configured account's usage, fetched side by side; a failure only affects its own account.
	static func fetchAll(accounts: ClaudeAccounts, now: Date = Date()) async -> [AccountUsage] {
		await withTaskGroup(of: (Int, AccountUsage).self) { group in
			for (index, account) in accounts.accounts.enumerated() {
				group.addTask {
					let result: Result<[PlanLimit], ServiceProblem>
					do {
						result = .success(try await fetch(configDir: account.configDir))
					} catch let problem as ServiceProblem {
						result = .failure(problem)
					} catch {
						result = .failure(ServiceDiagnosis.planUsage(status: nil, error: error))
					}
					return (index, AccountUsage(account: account, in: accounts, result: result, now: now))
				}
			}
			var all: [(Int, AccountUsage)] = []
			for await item in group { all.append(item) }
			return AccountUsage.activeFirst(all.sorted { $0.0 < $1.0 }.map(\.1))
		}
	}

	private static func fetch(token: String, forgetsRejectedLogin: Bool) async throws -> [PlanLimit] {
		var request = URLRequest(url: endpoint)
		request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
		request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
		request.timeoutInterval = 15
		let data: Data
		let response: URLResponse
		do {
			(data, response) = try await URLSession.shared.data(for: request)
		} catch {
			throw ServiceDiagnosis.planUsage(status: nil, error: error)
		}
		let status = (response as? HTTPURLResponse)?.statusCode ?? 0
		if status == 401, forgetsRejectedLogin { await ClaudeAuth.forgetCachedLogin() }
		guard status == 200, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			throw ServiceDiagnosis.planUsage(status: status, error: nil)
		}
		return parse(object: object)
	}

	static func parse(object: [String: Any]) -> [PlanLimit] {
		let isoFractional = ISO8601DateFormatter()
		isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
		let isoPlain = ISO8601DateFormatter()
		func date(value: Any?) -> Date? {
			guard let text = value as? String else { return nil }
			return isoFractional.date(from: text) ?? isoPlain.date(from: text)
		}
		var limits: [PlanLimit] = []
		for (i, limit) in ((object["limits"] as? [[String: Any]]) ?? []).enumerated() {
			let kind = limit["kind"] as? String ?? "limit"
			let group = limit["group"] as? String ?? ""
			let model = ((limit["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
			let isSession = group == "session" || group == "five_hour"
			let title: String
			let subtitle: String
			if group == "weekly" {
				title = model.map { "Weekly · \($0)" } ?? "Weekly · all models"
				subtitle = "Resets every 7 days"
			} else if isSession {
				title = model.map { "Session · \($0)" } ?? "Current session"
				subtitle = "5-hour window"
			} else {
				title = model ?? kind.replacingOccurrences(of: "_", with: " ").capitalized
				subtitle = ""
			}
			limits.append(
				PlanLimit(
					id: "\(kind)-\(i)", title: title, subtitle: subtitle,
					percent: (limit["percent"] as? NSNumber)?.doubleValue ?? 0,
					severity: PlanLimit.Severity(apiValue: limit["severity"] as? String),
					resetsAt: date(value: limit["resets_at"]), isActive: limit["is_active"] as? Bool ?? false))
		}
		// Older responses: top-level windows.
		if limits.isEmpty {
			let windows = [
				("five_hour", "Current session", "5-hour window"),
				("seven_day", "Weekly · all models", "Resets every 7 days"),
				("seven_day_opus", "Weekly · Opus", "Resets every 7 days"),
				("seven_day_sonnet", "Weekly · Sonnet", "Resets every 7 days"),
			]
			for (key, title, subtitle) in windows {
				guard let window = object[key] as? [String: Any],
					let utilization = (window["utilization"] as? NSNumber)?.doubleValue
				else { continue }
				let severity: PlanLimit.Severity =
					utilization >= 90 ? .critical : utilization >= 75 ? .warning : .normal
				limits.append(
					PlanLimit(
						id: key, title: title, subtitle: subtitle, percent: utilization, severity: severity,
						resetsAt: date(value: window["resets_at"]), isActive: true))
			}
		}
		// The 5-hour session reads first, above the weekly limits.
		return limits.filter { $0.subtitle == "5-hour window" } + limits.filter { $0.subtitle != "5-hour window" }
	}

	static func resetText(date: Date?) -> String {
		guard let date else { return "Starts with your next request" }
		let seconds = date.timeIntervalSinceNow
		guard seconds > 0 else { return "Resetting now" }
		let hours = Int(seconds) / 3600
		let minutes = (Int(seconds) % 3600) / 60
		if hours < 24 { return hours > 0 ? "Resets in \(hours)h \(minutes)m" : "Resets in \(minutes)m" }
		let formatter = DateFormatter()
		formatter.dateFormat = "EEE h:mm a"
		return "Resets \(formatter.string(from: date))"
	}
}
