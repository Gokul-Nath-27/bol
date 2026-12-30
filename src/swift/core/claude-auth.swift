import CryptoKit
import Foundation

/// The Claude Code subscription login, read from the login keychain (the same credential
/// `claude` itself uses) and refreshed through the installed Claude Code when needed. Speech-to-text and the
/// health checks use the active account's login, else the first other account that's signed in.
enum ClaudeAuth {
	struct Account: Equatable {
		/// e.g. "Claude Max"; nil when the plan isn't recorded.
		let plan: String?
	}

	private struct Credentials: Sendable {
		let configDir: String
		let accessToken: String?
		let hasRefreshToken: Bool
		let expiresAt: Date
		let subscriptionType: String?
	}

	/// The last login read from the keychain, and the one refresh that may run at a time.
	private actor Store {
		var cached: (credentials: Credentials, readAt: Date)?
		var refresh: Task<Void, Never>?
		var lastFailedRefresh: Date?
		var configDirs = ["~/.claude"]

		func use(configDirs dirs: [String]) {
			let next = dirs.isEmpty ? ["~/.claude"] : dirs
			guard next != configDirs else { return }
			configDirs = next
			cached = nil
		}

		func credentials() async -> Credentials? {
			if let cached, -cached.readAt.timeIntervalSinceNow < ClaudeAuth.cacheSeconds { return cached.credentials }
			var found: Credentials?
			for dir in configDirs {
				guard let credentials = await ClaudeAuth.readCredentials(configDir: dir) else { continue }
				found = credentials
				if credentials.accessToken != nil || credentials.hasRefreshToken { break }
			}
			cached = found.map { ($0, Date()) }
			return found
		}

		func forget() { cached = nil }

		/// Asks Claude Code to refresh the login. Callers share a refresh that's running; after one fails, the
		/// next waits `refreshBackoffSeconds`, so a poller can't keep launching `claude` (e.g. offline overnight).
		/// Something the user just did (⌘J, a dictation, a setup test) skips that wait: it may be back online.
		func refreshLogin(isUserAction: Bool) async {
			if let refresh {
				await refresh.value
				return
			}
			if !isUserAction, let failed = lastFailedRefresh,
				-failed.timeIntervalSinceNow < ClaudeAuth.refreshBackoffSeconds
			{
				return
			}
			let env = ClaudeLogin.environment(configDir: cached?.credentials.configDir ?? configDirs[0])
			let task = Task {
				guard let claude = ClaudeCode.executable else { return }
				Log.info(message: "auth: token missing/expiring, asking Claude Code to refresh")
				await Shell.run(
					executable: claude, arguments: ["auth", "status"], environment: env, timeoutSeconds: 30)
				self.forget()
				if await ClaudeAuth.validToken(marginSeconds: ClaudeAuth.refreshMarginSeconds) != nil { return }
				// Any real request forces a refresh.
				await Shell.run(
					executable: claude, arguments: ["-p", "Reply with just: ok", "--model", "haiku"], environment: env,
					timeoutSeconds: 90)
				self.forget()
			}
			refresh = task
			await task.value
			refresh = nil
			let isRefreshed = await ClaudeAuth.validToken(marginSeconds: 0) != nil
			lastFailedRefresh = isRefreshed ? nil : Date()
		}
	}

	private static let store = Store()
	private static let securityTool = URL(fileURLWithPath: "/usr/bin/security")
	private static let keychainService = "Claude Code-credentials"
	/// Tokens closer than this to expiry are refreshed first.
	private static let refreshMarginSeconds: TimeInterval = 120
	/// How long a keychain read is trusted, so ⌘J and pollers don't launch `security` every time.
	private static let cacheSeconds: TimeInterval = 300
	/// After a refresh fails, how long before Bol asks Claude Code again.
	private static let refreshBackoffSeconds: TimeInterval = 600

	/// A valid access token, or nil when not signed in. `isUserAction`: the user is waiting on it (⌘J, a
	/// dictation, a setup test), so a refresh is tried even within the backoff after a failed one.
	static func accessToken(isUserAction: Bool = false) async -> String? {
		if let token = await validToken(marginSeconds: refreshMarginSeconds) { return token }
		await store.refreshLogin(isUserAction: isUserAction)
		return await validToken(marginSeconds: 0)
	}

	/// The folders to take the login from, best first (the active account, then the others).
	static func use(configDirs: [String]) async { await store.use(configDirs: configDirs) }

	/// Whether `configDir` has a Claude Code login stored, without reading the secret.
	static func hasStoredLogin(configDir: String) -> Bool {
		let path = (configDir as NSString).expandingTildeInPath
		if FileManager.default.fileExists(atPath: path + "/.credentials.json") { return true }
		let process = Process()
		process.executableURL = securityTool
		process.arguments = ["find-generic-password", "-s", keychainService(configDir: path)]
		process.standardOutput = FileHandle.nullDevice
		process.standardError = FileHandle.nullDevice
		guard (try? process.run()) != nil else { return false }
		process.waitUntilExit()
		return process.terminationStatus == 0
	}

	/// What reading one account's login (without touching it) found.
	enum StoredToken: Equatable {
		case token(String)
		case missing
		case expired
	}

	/// The access token of the Claude Code login in `configDir`, strictly read-only: no refresh, no write, no
	/// cache. Claude Code keeps it in the keychain under "Claude Code-credentials", plus "-" and the first 8
	/// hex digits of the SHA-256 of the folder's path when the folder isn't the default ~/.claude; older
	/// installs keep a .credentials.json in the folder instead.
	static func storedToken(configDir: String) async -> StoredToken {
		let path = (configDir as NSString).expandingTildeInPath
		let result = await Shell.run(
			executable: securityTool,
			arguments: ["find-generic-password", "-s", keychainService(configDir: path), "-w"], timeoutSeconds: 10)
		var json = result.isSuccess ? result.output : nil
		if json == nil {
			json = (try? String(contentsOfFile: path + "/.credentials.json", encoding: .utf8))
		}
		guard let data = json?.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
			let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			let oauth = object["claudeAiOauth"] as? [String: Any],
			let token = oauth["accessToken"] as? String
		else { return .missing }
		let expiresAtMs = (oauth["expiresAt"] as? NSNumber)?.doubleValue ?? 0
		let expiresAt = Date(timeIntervalSince1970: expiresAtMs / 1000)
		return expiresAt.timeIntervalSinceNow > 0 ? .token(token) : .expired
	}

	/// The keychain service Claude Code stores the login of the (already expanded) `configDir` under.
	static func keychainService(configDir: String) -> String {
		let trimmed = configDir.count > 1 && configDir.hasSuffix("/") ? String(configDir.dropLast()) : configDir
		let defaultDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path
		if trimmed == defaultDir { return keychainService }
		let digest = SHA256.hash(data: Data(trimmed.utf8)).map { String(format: "%02x", $0) }.joined()
		return "\(keychainService)-\(digest.prefix(8))"
	}

	/// The signed-in account, or nil when Claude Code has no stored login.
	static func account() async -> Account? {
		guard let credentials = await store.credentials(),
			credentials.accessToken != nil || credentials.hasRefreshToken
		else { return nil }
		return Account(plan: planTitle(subscriptionType: credentials.subscriptionType))
	}

	/// A server turned the token down (signed out, or replaced by a newer login): read the keychain again next time.
	static func forgetCachedLogin() async { await store.forget() }

	private static func validToken(marginSeconds: TimeInterval) async -> String? {
		guard let credentials = await store.credentials(), let token = credentials.accessToken,
			credentials.expiresAt.timeIntervalSinceNow > marginSeconds
		else { return nil }
		return token
	}

	/// Shells out to /usr/bin/security: it's on the keychain item's ACL, so there's no prompt.
	private static func readCredentials(configDir: String) async -> Credentials? {
		let path = (configDir as NSString).expandingTildeInPath
		let result = await Shell.run(
			executable: securityTool,
			arguments: ["find-generic-password", "-s", keychainService(configDir: path), "-w"], timeoutSeconds: 10)
		let json =
			result.isSuccess
			? result.output : (try? String(contentsOfFile: path + "/.credentials.json", encoding: .utf8))
		guard let json,
			let data = json.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
			let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			let oauth = object["claudeAiOauth"] as? [String: Any]
		else { return nil }
		let expiresAtMs = (oauth["expiresAt"] as? NSNumber)?.doubleValue ?? 0
		return Credentials(
			configDir: configDir, accessToken: oauth["accessToken"] as? String,
			hasRefreshToken: oauth["refreshToken"] is String,
			expiresAt: Date(timeIntervalSince1970: expiresAtMs / 1000),
			subscriptionType: oauth["subscriptionType"] as? String)
	}

	static func planTitle(subscriptionType: String?) -> String? {
		switch subscriptionType?.lowercased() {
		case "max": return "Claude Max"
		case "pro": return "Claude Pro"
		case "team": return "Claude Team"
		case "enterprise": return "Claude Enterprise"
		case let other?: return other.capitalized
		case nil: return nil
		}
	}
}
