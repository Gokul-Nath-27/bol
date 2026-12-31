import AppKit
import RemoteBridge
import SwiftUI

/// Debug aid: `Bol --render-settings <dir>` renders each Settings pane to a PNG and logs the width
/// it asks for, which must fit the window's content column.
enum SettingsPreview {
	/// The window's widest content column: 860 minus the sidebar, its hairline and the padding.
	static let columnWidth: CGFloat = SettingsView.width - 200 - 1 - 56

	@MainActor static func render(to directory: String) {
		try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
		for pane in Pane.allCases {
			let model = SettingsModel(config: Config())
			let content: AnyView
			switch pane {
			case .assistant: content = AnyView(AssistantPane(model: model))
			case .accounts: content = AnyView(AccountsPane(model: sampleAccounts()))
			case .voice: content = AnyView(VoicePane(model: model))
			case .listening: content = AnyView(ListeningPane(model: model))
			case .dictation: content = AnyView(DictationPane(model: model, history: model.dictations))
			case .shortcuts: content = AnyView(ShortcutsPane(model: model))
			case .memory: content = AnyView(MemoryPane(model: model))
			case .remote: content = AnyView(RemotePane(model: sampleRemote()))
			case .general: content = AnyView(GeneralPane(model: model))
			}
			let natural = NSHostingView(rootView: content.fixedSize())
			let wanted = natural.fittingSize
			print("\(pane.rawValue): wants \(Int(wanted.width)) × \(Int(wanted.height)), column is \(Int(columnWidth))")
			let host = NSHostingView(
				rootView: content.frame(width: columnWidth).padding(28)
					.background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .dark))
			host.appearance = NSAppearance(named: .darkAqua)
			host.frame = NSRect(origin: .zero, size: host.fittingSize)
			host.layoutSubtreeIfNeeded()
			RunLoop.current.run(until: Date().addingTimeInterval(0.3))
			guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
			host.cacheDisplay(in: host.bounds, to: rep)
			try? rep.representation(using: .png, properties: [:])?.write(
				to: URL(fileURLWithPath: directory).appendingPathComponent("\(pane.rawValue).png"))
		}
		renderMenuBarIcons(to: directory)
		renderWindow(to: directory)
	}

	/// Bol's menu bar icon without a phone, connected and not connected, on a light and a dark bar.
	private static func renderMenuBarIcons(to directory: String) {
		let signs: [PhoneSign?] = [nil, .connected, .away]
		let scale: CGFloat = 8
		for (name, appearance, bar) in [
			("light", NSAppearance.Name.aqua, NSColor(white: 0.93, alpha: 1)),
			("dark", .darkAqua, NSColor(white: 0.12, alpha: 1)),
		] {
			let sheet = NSImage(size: NSSize(width: 130 * scale, height: 24 * scale), flipped: false) { rect in
				bar.setFill()
				rect.fill()
				for (index, sign) in signs.enumerated() {
					let icon = BarsIcon.image(heights: BarsIcon.idle, phone: sign)
					icon.draw(
						in: NSRect(
							x: (6 + CGFloat(index) * 42) * scale, y: 4 * scale, width: icon.size.width * scale,
							height: icon.size.height * scale))
				}
				return true
			}
			NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
				guard let data = sheet.tiffRepresentation, let rep = NSBitmapImageRep(data: data) else { return }
				try? rep.representation(using: .png, properties: [:])?.write(
					to: URL(fileURLWithPath: directory).appendingPathComponent("menu-bar-\(name).png"))
			}
		}
	}

	/// A linked phone that has paused screen control.
	@MainActor static func sampleRemote() -> SettingsModel {
		var config = Config()
		config.isRemoteEnabled = true
		let model = SettingsModel(config: config)
		var phone = PhoneStatus.offline
		phone.isConnected = true
		phone.tools = (1...18).map { PhoneToolDTO(name: "tool-\($0)", v: 1) }
		phone.appVersion = "0.8"
		phone.issues = [
			PhoneIssueDTO(
				area: "screen", title: "See and use the screen",
				reason:
					"The phone pauses it while its own Settings is open and switches it back on by itself, usually within a minute of leaving Settings. So Bol can open a settings page, but the user has to tap there.",
				canFix: false)
		]
		model.remote = RemoteControl(
			status: { .init(isRunning: true, port: 8765, hosts: [], hasTailscale: true, problem: nil) },
			phone: { phone }, pairingURI: { .success("") }, regenerateToken: { .success("") })
		return model
	}

	/// Three accounts: one active, one limited, one signed out.
	@MainActor static func sampleAccounts() -> SettingsModel {
		var config = Config()
		config.claudeAccounts.strategy = .soonestReset
		config.claudeAccounts.accounts = [
			.init(id: "work", name: "Work", configDir: "~/.claude"),
			.init(id: "personal", name: "Personal", configDir: "~/.claude-account2"),
			.init(id: "k3f9q2", name: "Side project", configDir: "~/.bol/accounts/k3f9q2"),
		]
		let model = SettingsModel(config: config)
		model.accountsReport = AccountsReport(
			active: "work", reason: "Work resets its weekly limit first (Fri 9:30 AM)",
			accounts: [
				.init(id: "work", status: .ok),
				.init(id: "personal", status: .limited, limitedUntil: Date() + 3 * 3600),
				.init(id: "k3f9q2", status: .signedOut),
			])
		return model
	}

	/// The real window, built the way SettingsWindowController builds it, on each pane.
	@MainActor private static func renderWindow(to directory: String) {
		let model = SettingsModel(config: Config())
		model.checkEngine()
		let deadline = Date().addingTimeInterval(15)
		while model.engine == nil, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
		UpdateChecker.shared.showPreview(
			release: Release(
				version: "0.1.7", build: 8, url: Constants.updateFeedURL, minimumSystemVersion: nil, notes: nil))
		for pane in Pane.allCases {
			UserDefaults.standard.set(pane.rawValue, forKey: "settingsPane")
			let controller = NSHostingController(rootView: SettingsView(model: model).environment(\.colorScheme, .dark))
			let window = NSWindow(contentViewController: controller)
			window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
			window.titlebarAppearsTransparent = true
			window.appearance = NSAppearance(named: .darkAqua)
			RunLoop.current.run(until: Date().addingTimeInterval(0.5))
			let view = controller.view
			print("window on \(pane.rawValue): \(Int(window.frame.width)) × \(Int(window.frame.height))")
			guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
			view.cacheDisplay(in: view.bounds, to: rep)
			try? rep.representation(using: .png, properties: [:])?.write(
				to: URL(fileURLWithPath: directory).appendingPathComponent("window-\(pane.rawValue).png"))
		}
	}
}
