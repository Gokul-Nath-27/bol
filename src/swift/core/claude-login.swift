import Foundation

/// Claude Code's own sign-in, run for one config folder. Bol only starts `claude auth login` and reads
/// `claude auth status`; the login itself stays in Claude Code's keychain entry for that folder.
enum ClaudeLogin {
	/// From `claude auth status`. The email is only kept in memory, never written by Bol.
	struct Status: Equatable {
		let isLoggedIn: Bool
		let email: String?
		let orgName: String?
		let subscriptionType: String?

		var plan: String? { ClaudeAuth.planTitle(subscriptionType: subscriptionType) }

		var maskedEmail: String? {
			guard let email, let at = email.firstIndex(of: "@") else { return email }
			return "\(email.prefix(1))***\(email[at...])"
		}
	}

	enum Failure: Error, Equatable {
		case notInstalled, cancelled, timedOut, failed
	}

	static func parse(json: String) -> Status? {
		guard let start = json.firstIndex(of: "{"),
			let object = try? JSONSerialization.jsonObject(with: Data(json[start...].utf8)) as? [String: Any]
		else { return nil }
		return Status(
			isLoggedIn: object["loggedIn"] as? Bool ?? false, email: object["email"] as? String,
			orgName: object["orgName"] as? String, subscriptionType: object["subscriptionType"] as? String)
	}

	static func environment(configDir: String) -> [String: String] {
		ClaudeAccountSettings.isDefault(configDir: configDir)
			? [:] : ["CLAUDE_CONFIG_DIR": (configDir as NSString).expandingTildeInPath]
	}

	static func status(configDir: String) async -> Status? {
		guard let claude = ClaudeCode.executable else { return nil }
		let result = await Shell.run(
			executable: claude, arguments: ["auth", "status"], environment: environment(configDir: configDir),
			timeoutSeconds: 20)
		return parse(json: result.output)
	}

	/// One running sign-in: the browser opens Claude's login page; `finish` gets the folder's status after.
	final class Session {
		private var process: Process?
		private var isCancelled = false
		private let configDir: String

		init(configDir: String) { self.configDir = configDir }

		func start(timeoutSeconds: TimeInterval = 600, finish: @escaping (Result<Status, Failure>) -> Void) {
			guard let claude = ClaudeCode.executable else {
				finish(.failure(.notInstalled))
				return
			}
			let path = (configDir as NSString).expandingTildeInPath
			try? FileManager.default.createDirectory(
				atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
			let process = Process()
			process.executableURL = claude
			process.arguments = ["auth", "login", "--claudeai"]
			process.environment = Shell.environment.merging(ClaudeLogin.environment(configDir: configDir)) { $1 }
			process.standardInput = FileHandle.nullDevice
			process.standardOutput = FileHandle.nullDevice
			process.standardError = FileHandle.nullDevice
			let configDir = configDir
			process.terminationHandler = { [weak self] stopped in
				let code = stopped.terminationStatus
				Task { @MainActor in
					guard let self else { return }
					if self.isCancelled { return finish(.failure(.cancelled)) }
					let status = await ClaudeLogin.status(configDir: configDir)
					if let status, status.isLoggedIn, code == 0 {
						finish(.success(status))
					} else {
						finish(.failure(stopped.terminationReason == .uncaughtSignal ? .timedOut : .failed))
					}
				}
			}
			do {
				try process.run()
				self.process = process
				Log.info(message: "accounts: sign-in started for \(ClaudeAccountSettings.abbreviated(path: path))")
			} catch {
				finish(.failure(.failed))
				return
			}
			DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) { [weak process] in
				if process?.isRunning == true { process?.terminate() }
			}
		}

		func cancel() {
			isCancelled = true
			if process?.isRunning == true { process?.terminate() }
		}
	}
}
