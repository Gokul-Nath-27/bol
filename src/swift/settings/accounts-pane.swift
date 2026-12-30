import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AccountsPane: View {
	@ObservedObject var model: SettingsModel
	@State private var isAdding = false
	@State private var isAdvancedOpen = false
	@State private var dragging: String?
	private let refresh = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

	private var settings: ClaudeAccountSettings { model.config.claudeAccounts }

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			if model.accounts.isEmpty {
				firstAccount
			} else {
				accountList
				switching
				advanced
			}
		}
		.onAppear { model.refreshAccounts() }
		.onReceive(refresh) { _ in model.loadUsage() }
		.sheet(isPresented: sheetBinding) { AddAccountSheet(model: model, isPresented: sheetBinding) }
	}

	private var sheetBinding: Binding<Bool> {
		Binding(
			get: { isAdding || model.signIn != nil },
			set: { isShown in
				guard !isShown else { return }
				isAdding = false
				model.cancelSignIn()
			})
	}

	private var firstAccount: some View {
		SettingsGroup(
			footer: "Bol thinks with your Claude subscription. Your login stays with Claude Code, in your keychain."
		) {
			VStack(spacing: 14) {
				Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 30)).foregroundStyle(.secondary)
				Text("Sign in with Claude to get started").font(.system(size: 14, weight: .semibold))
				Button("Sign in with Claude") { isAdding = true }.buttonStyle(SubtleButtonStyle(isProminent: true))
			}
			.frame(maxWidth: .infinity)
			.padding(.vertical, 22)
		}
	}

	private var accountList: some View {
		SettingsGroup(
			title: "Your accounts",
			footer: model.accounts.count > 1 ? "Drag to set priority. The top account is tried first." : nil,
			trailing: AnyView(
				IconButton(symbol: "arrow.clockwise", help: "Refresh", isSpinning: model.isLoadingUsage) {
					model.refreshAccounts()
				})
		) {
			ForEach(Array(model.accounts.enumerated()), id: \.element.id) { index, account in
				AccountRow(model: model, account: account, position: index + 1, isDraggable: model.accounts.count > 1)
					.opacity(dragging == account.id ? 0.4 : 1)
					.onDrag {
						dragging = account.id
						return NSItemProvider(object: account.id as NSString)
					}
					.onDrop(
						of: [.text],
						delegate: AccountDropDelegate(target: account.id, model: model, dragging: $dragging))
			}
			HStack {
				Button {
					isAdding = true
				} label: {
					Label("Add account", systemImage: "plus")
				}
				.buttonStyle(SubtleButtonStyle(isProminent: true))
				Spacer()
			}
			.padding(.horizontal, 14).padding(.vertical, 10)
		}
	}

	private var switching: some View {
		SettingsGroup(title: "Switching") {
			if model.accounts.count > 1 {
				SettingsRow(
					"Mode", icon: "arrow.triangle.branch",
					help: settings.mode == .smart
						? "Bol picks the best account and moves on when one hits a limit"
						: "Bol stays on the account you pick, and only moves if it hits a limit"
				) {
					Picker(
						"",
						selection: Binding(get: { settings.mode }, set: { model.setMode($0) })
					) {
						Text("Smart").tag(ClaudeAccountSettings.Mode.smart)
						Text("Manual").tag(ClaudeAccountSettings.Mode.manual)
					}
					.pickerStyle(.segmented).labelsHidden().frame(width: 180)
				}
				if settings.mode == .manual {
					SettingsRow("Use", icon: "hand.point.right") {
						Select(
							options: model.accounts.map { SelectOption(id: $0.id, title: $0.name) },
							selection: Binding(
								get: { settings.pinned ?? model.activeAccount?.id ?? "" },
								set: { model.useNow(id: $0) }), width: 180)
					}
				}
			}
			HStack(alignment: .firstTextBaseline, spacing: 9) {
				Image(systemName: nowUsingIcon).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 16)
				Text(model.nowUsingText ?? "Checking which account to use…").font(UI.body)
					.fixedSize(horizontal: false, vertical: true)
				Spacer(minLength: 0)
			}
			.padding(.horizontal, 14).padding(.vertical, 12)
		}
	}

	private var nowUsingIcon: String {
		model.accountsReport?.isAllLimited == true ? "hourglass" : "checkmark.circle"
	}

	private var advanced: some View {
		VStack(alignment: .leading, spacing: 14) {
			Button {
				withAnimation(.easeOut(duration: 0.15)) { isAdvancedOpen.toggle() }
			} label: {
				HStack(spacing: 6) {
					Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
						.rotationEffect(.degrees(isAdvancedOpen ? 90 : 0))
					Text("Advanced").font(.system(size: 12, weight: .semibold))
				}
				.foregroundStyle(.secondary)
				.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			if isAdvancedOpen {
				AdvancedAccountSettings(model: model)
					.transition(.opacity)
			}
		}
	}
}

private struct AccountDropDelegate: DropDelegate {
	let target: String
	let model: SettingsModel
	@Binding var dragging: String?

	func dropEntered(info: DropInfo) {
		guard let dragging, dragging != target,
			let from = model.accounts.firstIndex(where: { $0.id == dragging }),
			let to = model.accounts.firstIndex(where: { $0.id == target })
		else { return }
		withAnimation(.easeOut(duration: 0.15)) {
			model.moveAccounts(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
		}
	}

	func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

	func performDrop(info: DropInfo) -> Bool {
		dragging = nil
		return true
	}
}

private struct AccountRow: View {
	@ObservedObject var model: SettingsModel
	let account: ClaudeAccountSettings.Account
	let position: Int
	let isDraggable: Bool
	@State private var isRenaming = false
	@State private var draft = ""
	@FocusState private var isNameFocused: Bool

	private var status: AccountsReport.Status { model.status(of: account) }
	private var isActive: Bool { model.activeAccount?.id == account.id && status != .disabled }
	private var usage: AccountUsage? { model.accountUsages[account.id] }
	private var needsSignIn: Bool { status == .signedOut || model.isFolderMissing(account) }

	var body: some View {
		HStack(alignment: .center, spacing: 12) {
			if isDraggable {
				Image(systemName: "line.3.horizontal").font(.system(size: 11)).foregroundStyle(.tertiary)
					.help("Drag to change priority")
			}
			Text(account.name.prefix(1).uppercased())
				.font(.system(size: 13, weight: .semibold))
				.frame(width: 28, height: 28)
				.background(Color.accentColor.opacity(account.isEnabled ? 0.18 : 0.06), in: Circle())
			VStack(alignment: .leading, spacing: 3) {
				HStack(spacing: 6) {
					if isRenaming {
						TextField("Name", text: $draft)
							.textFieldStyle(.plain).font(UI.bodyMedium).frame(width: 160)
							.focused($isNameFocused)
							.onSubmit(commitRename)
							.onExitCommand { isRenaming = false }
					} else {
						Text(account.name).font(UI.bodyMedium)
					}
					tags
				}
				Text(subtitle).font(UI.caption).foregroundStyle(.secondary).lineLimit(1)
				if model.duplicateAccounts.contains(account.id) {
					Label(
						"Same Claude login as another account: they share limits",
						systemImage: "exclamationmark.triangle"
					)
					.font(UI.caption).foregroundStyle(.orange)
				}
			}
			Spacer(minLength: 8)
			if needsSignIn {
				Button("Sign in again") { model.signInAgain(id: account.id) }.buttonStyle(SubtleButtonStyle())
			} else if let usage {
				UsageBars(usage: usage)
			}
			menu
		}
		.padding(.horizontal, 14)
		.padding(.vertical, 10)
		.background(Color.primary.opacity(0.001))
		.onChange(of: isNameFocused) { focused in if !focused, isRenaming { commitRename() } }
	}

	@ViewBuilder private var tags: some View {
		if isActive { UsageTag(text: "Active") }
		switch status {
		case .limited:
			if let until = model.accountsReport?.entry(id: account.id)?.limitedUntil {
				UsageTag(text: "Limited until \(AccountsReport.clock(until))")
			} else {
				UsageTag(text: "Limited")
			}
		case .signedOut: UsageTag(text: model.isFolderMissing(account) ? "Folder missing" : "Signed out")
		case .disabled: UsageTag(text: "Off")
		case .ok: EmptyView()
		}
	}

	private var subtitle: String {
		let detail = model.accountStatuses[account.id]
		let place =
			AccountStore.isManaged(configDir: account.configDir)
			? "Bol-managed folder" : account.configDir
		return [detail?.plan, detail?.maskedEmail, place].compactMap { $0 }.joined(separator: " · ")
	}

	private var menu: some View {
		Menu {
			Button("Rename") { startRename() }
			Button("Use now") { model.useNow(id: account.id) }.disabled(!account.isEnabled)
			Button("Sign in again") { model.signInAgain(id: account.id) }
			Divider()
			Button("Remove…", role: .destructive) { confirmRemove() }
		} label: {
			Image(systemName: "ellipsis").font(.system(size: 12, weight: .medium))
				.frame(width: 26, height: 26)
				.contentShape(Circle())
		}
		.menuStyle(.borderlessButton)
		.menuIndicator(.hidden)
		.fixedSize()
		.help("Rename, use now, sign in again or remove")
	}

	private func startRename() {
		draft = account.name
		isRenaming = true
		DispatchQueue.main.async { isNameFocused = true }
	}

	private func commitRename() {
		model.rename(id: account.id, to: draft)
		isRenaming = false
	}

	private func confirmRemove() {
		let alert = NSAlert()
		alert.messageText = "Remove “\(account.name)”?"
		alert.informativeText =
			AccountStore.isManaged(configDir: account.configDir)
			? "Bol stops using it, and its folder goes to the Trash, where you can put it back."
			: "Bol stops using it. Its folder (\(account.configDir)) stays exactly as it is."
		alert.addButton(withTitle: "Remove")
		alert.addButton(withTitle: "Cancel")
		alert.buttons.first?.hasDestructiveAction = true
		guard alert.runModal() == .alertFirstButtonReturn else { return }
		model.remove(id: account.id)
	}
}

private struct UsageBars: View {
	let usage: AccountUsage

	var body: some View {
		if let reason = usage.unavailableReason {
			Text(reason).font(UI.caption).foregroundStyle(.tertiary)
		} else {
			VStack(alignment: .trailing, spacing: 5) {
				if let session = usage.session { bar(title: "Session", limit: session) }
				if let weekly = usage.weekly { bar(title: "Weekly", limit: weekly) }
			}
		}
	}

	private func bar(title: String, limit: PlanLimit) -> some View {
		let tint: Color = limit.percent >= 90 ? .red : limit.percent >= 75 ? .orange : .green
		return HStack(spacing: 8) {
			Text("\(title) \(Int(limit.percent.rounded()))%").font(.system(size: 11).monospacedDigit())
				.foregroundStyle(.secondary).frame(width: 84, alignment: .trailing)
			ZStack(alignment: .leading) {
				Capsule().fill(Color.primary.opacity(0.08))
				Capsule().fill(tint.gradient).frame(
					width: max(limit.percent > 0 ? 3 : 0, 90 * min(1, limit.percent / 100)))
			}
			.frame(width: 90, height: 5)
		}
		.help(PlanUsage.resetText(date: limit.resetsAt))
	}
}

private struct AdvancedAccountSettings: View {
	@ObservedObject var model: SettingsModel
	private var settings: ClaudeAccountSettings { model.config.claudeAccounts }

	private static let dayPresets: [(id: String, title: String, days: [Int])] = [
		("weekdays", "Mon–Fri", [1, 2, 3, 4, 5]), ("weekend", "Sat–Sun", [6, 7]), ("daily", "Every day", Array(1...7)),
	]
	private static let hours = (0..<24).map { String(format: "%02d:00", $0) }

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			SettingsGroup(title: "Smart prefers", footer: "Smart always skips accounts at a limit or signed out.") {
				SettingsRow("Strategy", icon: "slider.horizontal.3") {
					Select(
						options: ClaudeAccountSettings.Strategy.allCases.map {
							SelectOption(id: $0.rawValue, title: $0.title, subtitle: $0.subtitle)
						},
						selection: Binding(
							get: { settings.strategy.rawValue },
							set: { model.config.claudeAccounts.strategy = .init(rawValue: $0) ?? .priority }))
				}
			}
			rules
			SettingsGroup(
				title: "Accounts in rotation", footer: "An account that's off stays listed but is never used."
			) {
				ForEach(model.accounts) { account in
					SettingsRow(account.name, icon: "person.crop.circle") {
						Toggle(
							"",
							isOn: Binding(
								get: { account.isEnabled },
								set: { model.setEnabled(id: account.id, isEnabled: $0) })
						)
						.toggleStyle(.switch).labelsHidden().controlSize(.small)
					}
				}
			}
			importSection
		}
	}

	private var rules: some View {
		SettingsGroup(
			title: "Time rules",
			footer: "A matching rule puts that account first. Limits still move Bol to another account."
		) {
			ForEach(Array(settings.rules.enumerated()), id: \.offset) { index, rule in
				HStack(spacing: 8) {
					Select(
						options: model.accounts.map { SelectOption(id: $0.id, title: $0.name) },
						selection: ruleBinding(index: index, \.account), width: 130)
					Select(
						options: Self.dayPresets.map { SelectOption(id: $0.id, title: $0.title) },
						selection: Binding(
							get: { Self.dayPresets.first { $0.days == rule.days }?.id ?? "daily" },
							set: { id in
								model.config.claudeAccounts.rules[index].days =
									Self.dayPresets.first { $0.id == id }?.days ?? Array(1...7)
							}), width: 110)
					Text("from").font(UI.caption).foregroundStyle(.secondary)
					Select(
						options: Self.hours.map { SelectOption(id: $0, title: $0) },
						selection: ruleBinding(index: index, \.from), width: 84)
					Text("to").font(UI.caption).foregroundStyle(.secondary)
					Select(
						options: Self.hours.map { SelectOption(id: $0, title: $0) },
						selection: ruleBinding(index: index, \.to), width: 84)
					Spacer()
					IconButton(symbol: "minus.circle", help: "Remove rule") {
						model.config.claudeAccounts.rules.remove(at: index)
					}
				}
				.padding(.horizontal, 14).padding(.vertical, 8)
			}
			HStack {
				Button("Add Rule") {
					guard let first = model.accounts.first else { return }
					model.config.claudeAccounts.rules.append(.init(account: first.id))
				}
				.buttonStyle(SubtleButtonStyle())
				Spacer()
			}
			.padding(.horizontal, 14).padding(.vertical, 10)
		}
	}

	private func ruleBinding(index: Int, _ key: WritableKeyPath<ClaudeAccountSettings.Rule, String>) -> Binding<String>
	{
		Binding(
			get: { settings.rules.indices.contains(index) ? settings.rules[index][keyPath: key] : "" },
			set: { value in
				guard model.config.claudeAccounts.rules.indices.contains(index) else { return }
				model.config.claudeAccounts.rules[index][keyPath: key] = value
			})
	}

	private var importSection: some View {
		SettingsGroup(
			title: "Import existing folder",
			footer: "Uses a Claude Code folder that's already signed in, as it is: nothing is copied or moved."
		) {
			ForEach(AccountStore.importable(settings: settings), id: \.self) { dir in
				SettingsRow(dir, icon: "folder") {
					Button("Import") { model.importFolder(configDir: dir) }.buttonStyle(SubtleButtonStyle())
				}
			}
			HStack {
				Button("Choose Folder…") { chooseFolder() }.buttonStyle(SubtleButtonStyle())
				Spacer()
			}
			.padding(.horizontal, 14).padding(.vertical, 10)
		}
	}

	private func chooseFolder() {
		let panel = NSOpenPanel()
		panel.canChooseDirectories = true
		panel.canChooseFiles = false
		panel.showsHiddenFiles = true
		panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
		panel.message = "Choose a Claude Code config folder (like ~/.claude)"
		guard panel.runModal() == .OK, let url = panel.url else { return }
		model.importFolder(configDir: ClaudeAccountSettings.abbreviated(path: url.path))
	}
}
