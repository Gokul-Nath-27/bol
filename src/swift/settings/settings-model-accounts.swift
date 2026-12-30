import SwiftUI

/// A sign-in running from Settings or setup: adding an account, or signing one in again.
struct AccountSignIn: Equatable {
	enum Phase: Equatable {
		case waiting
		case done(email: String?, plan: String?, isDuplicate: Bool)
		case failed(String)
	}

	let accountID: String
	let name: String
	let isNew: Bool
	var phase = Phase.waiting
}

extension SettingsModel {
	var accounts: [ClaudeAccountSettings.Account] { config.claudeAccounts.accounts }

	var activeAccount: ClaudeAccountSettings.Account? {
		config.claudeAccounts.account(id: accountsReport?.active) ?? accounts.first { $0.isEnabled }
	}

	/// "Now using Work because Work is first in your list".
	var nowUsingText: String? {
		guard let report = accountsReport, let active = activeAccount else { return nil }
		guard !report.reason.isEmpty else { return "Now using \(active.name)" }
		let reason = report.reason
		let keepsCase = accounts.contains { reason.hasPrefix($0.name) }
		return
			"Now using \(active.name) because \(keepsCase ? reason : reason.prefix(1).lowercased() + reason.dropFirst())"
	}

	func status(of account: ClaudeAccountSettings.Account) -> AccountsReport.Status {
		if !account.isEnabled { return .disabled }
		if accountStatuses[account.id]?.isLoggedIn == false { return .signedOut }
		return accountsReport?.entry(id: account.id)?.status ?? .ok
	}

	func isFolderMissing(_ account: ClaudeAccountSettings.Account) -> Bool {
		!AccountStore.folderExists(configDir: account.configDir)
	}

	var duplicateAccounts: Set<String> {
		AccountStore.duplicates(emails: accountStatuses.compactMapValues(\.email))
	}

	// MARK: Refresh

	func refreshAccounts() {
		onRequestAccounts?()
		loadUsage()
		let accounts = accounts
		Task { @MainActor in
			var statuses: [String: ClaudeLogin.Status] = [:]
			await withTaskGroup(of: (String, ClaudeLogin.Status?).self) { group in
				for account in accounts {
					group.addTask { (account.id, await ClaudeLogin.status(configDir: account.configDir)) }
				}
				for await (id, status) in group { statuses[id] = status }
			}
			accountStatuses = statuses.compactMapValues { $0 }
		}
	}

	func loadUsage() {
		guard !isLoadingUsage else { return }
		isLoadingUsage = true
		let accounts = accounts
		Task { @MainActor in
			let all = await PlanUsage.fetchAll(accounts: accounts)
			withAnimation(.easeOut(duration: 0.25)) { accountUsages = all }
			usageUpdatedAt = Date()
			isLoadingUsage = false
		}
	}

	func applyAuthOrder() {
		let settings = config.claudeAccounts
		let active = settings.account(id: accountsReport?.active)
		let ordered = (active.map { [$0] } ?? []) + settings.accounts.filter { $0.isEnabled && $0.id != active?.id }
		let dirs = ordered.map(\.configDir)
		Task { await ClaudeAuth.use(configDirs: dirs) }
	}

	// MARK: Changes

	func setMode(_ mode: ClaudeAccountSettings.Mode) {
		if mode == .smart {
			config.claudeAccounts.useSmart()
		} else if let id = accountsReport?.active ?? accounts.first?.id {
			config.claudeAccounts.pin(id: id)
		}
	}

	func useNow(id: String) { config.claudeAccounts.pin(id: id) }
	func rename(id: String, to name: String) { config.claudeAccounts.rename(id: id, to: name) }
	func setEnabled(id: String, isEnabled: Bool) { config.claudeAccounts.setEnabled(id: id, isEnabled: isEnabled) }

	func moveAccounts(fromOffsets source: IndexSet, toOffset destination: Int) {
		config.claudeAccounts.move(fromOffsets: source, toOffset: destination)
	}

	func remove(id: String) {
		var settings = config.claudeAccounts
		let trashed = AccountStore.remove(id: id, from: &settings)
		config.claudeAccounts = settings
		accountStatuses[id] = nil
		accountUsages[id] = nil
		if let trashed { Log.info(message: "accounts: moved \(trashed.lastPathComponent) to the Trash") }
	}

	func importFolder(configDir: String) {
		Task { @MainActor in
			let status = await ClaudeLogin.status(configDir: configDir)
			let id = AccountStore.newID(taken: Set(accounts.map(\.id)))
			let name = AccountStore.importedName(configDir: configDir, status: status)
			config.claudeAccounts.add(.init(id: id, name: name, configDir: configDir))
			refreshAccounts()
		}
	}

	// MARK: Sign-in

	/// The folder a new account signs in to: Claude Code's own when nothing uses it yet, else a new Bol folder.
	private func folderForNewAccount(id: String) throws -> String {
		let defaultListed = accounts.contains { $0.isDefaultFolder }
		if !defaultListed, !ClaudeAuth.hasStoredLogin(configDir: "~/.claude") { return "~/.claude" }
		return try AccountStore.makeFolder(id: id)
	}

	func addAccount(name: String) {
		let id = AccountStore.newID(taken: Set(accounts.map(\.id)))
		let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
		let configDir: String
		do {
			configDir = try folderForNewAccount(id: id)
		} catch {
			signIn = AccountSignIn(
				accountID: id, name: trimmed, isNew: true, phase: .failed("Couldn't make its folder."))
			return
		}
		startSignIn(
			AccountSignIn(
				accountID: id,
				name: trimmed.isEmpty ? AccountStore.defaultName(settings: config.claudeAccounts) : trimmed, isNew: true
			),
			configDir: configDir, keepsName: !trimmed.isEmpty)
	}

	func signInAgain(id: String) {
		guard let account = config.claudeAccounts.account(id: id) else { return }
		startSignIn(
			AccountSignIn(accountID: id, name: account.name, isNew: false), configDir: account.configDir,
			keepsName: true)
	}

	func cancelSignIn() {
		loginSession?.cancel()
		loginSession = nil
		signIn = nil
	}

	private func startSignIn(_ attempt: AccountSignIn, configDir: String, keepsName: Bool) {
		loginSession?.cancel()
		signIn = attempt
		let session = ClaudeLogin.Session(configDir: configDir)
		loginSession = session
		session.start { [weak self, weak session] result in
			guard let self, let session, session === self.loginSession else { return }
			self.loginSession = nil
			self.finishSignIn(attempt, configDir: configDir, keepsName: keepsName, result: result)
		}
	}

	private func finishSignIn(
		_ attempt: AccountSignIn, configDir: String, keepsName: Bool,
		result: Result<ClaudeLogin.Status, ClaudeLogin.Failure>
	) {
		switch result {
		case .success(let status):
			let others = accountStatuses.filter { $0.key != attempt.accountID }.compactMapValues(\.email)
			let isDuplicate =
				status.email.map { email in others.values.contains { $0.lowercased() == email.lowercased() } } ?? false
			if attempt.isNew {
				let name = keepsName ? attempt.name : AccountStore.importedName(configDir: configDir, status: status)
				config.claudeAccounts.add(.init(id: attempt.accountID, name: name, configDir: configDir))
			}
			accountStatuses[attempt.accountID] = status
			signIn?.phase = .done(email: status.maskedEmail, plan: status.plan, isDuplicate: isDuplicate)
			Log.info(message: "accounts: \(attempt.isNew ? "added" : "signed in again") \(attempt.accountID)")
			refreshAccounts()
		case .failure(let failure):
			if attempt.isNew, AccountStore.isManaged(configDir: configDir) {
				try? FileManager.default.trashItem(
					at: URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath), resultingItemURL: nil)
			}
			switch failure {
			case .cancelled: signIn = nil
			case .notInstalled:
				signIn?.phase = .failed("Claude Code isn't installed. Run Setup from Settings → General.")
			case .timedOut: signIn?.phase = .failed("The sign-in timed out. Try again.")
			case .failed: signIn?.phase = .failed("The sign-in didn't finish. Try again.")
			}
		}
	}
}
