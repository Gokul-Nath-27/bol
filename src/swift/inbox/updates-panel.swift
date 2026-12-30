import AppKit
import SwiftUI

final class UpdatesPanelState: ObservableObject {
	@Published var selected: String?
	@Published var hovered: String?
}

struct UpdatesPanelView: View {
	@ObservedObject var model: InboxModel
	@ObservedObject var state: UpdatesPanelState
	let onOpenAll: () -> Void

	private var items: [InboxItem] { UpdatesPanelLogic.items(unread: model.unread, history: model.history) }

	var body: some View {
		VStack(spacing: 0) {
			HStack {
				Image(systemName: "tray.full").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
				Text("Updates").font(.system(size: 13, weight: .semibold))
				Spacer()
				Text(model.unread.isEmpty ? "All caught up" : model.title).font(UI.caption).foregroundStyle(.secondary)
			}
			.padding(.horizontal, 14).padding(.vertical, 11)
			Rectangle().fill(UI.hairline).frame(height: 1)
			if items.isEmpty {
				Text("Nothing yet").font(UI.body).foregroundStyle(.secondary)
					.frame(maxWidth: .infinity, maxHeight: .infinity)
			} else {
				ScrollViewReader { proxy in
					ScrollView {
						VStack(spacing: 2) {
							ForEach(items) { item in
								UpdatesPanelRow(
									item: item, isSelected: state.selected == item.id,
									isHovered: state.hovered == item.id,
									onPlay: { play(item.id) }
								)
								.id(item.id)
								.contextMenu {
									Button("Copy") { Clipboard.copy(reply: item.text) }
								}
								.onHover { inside in
									if inside {
										state.hovered = item.id
									} else if state.hovered == item.id {
										state.hovered = nil
									}
								}
							}
						}
						.padding(6)
					}
					.onChange(of: state.selected) { id in
						if let id { proxy.scrollTo(id) }
					}
				}
			}
			Rectangle().fill(UI.hairline).frame(height: 1)
			Button(action: onOpenAll) {
				Text("Open all in Bol").font(UI.caption).foregroundStyle(.secondary)
					.frame(maxWidth: .infinity)
			}
			.buttonStyle(.plain).padding(.vertical, 9)
		}
		.frame(width: UpdatesPanelLogic.size.width)
		.preferredColorScheme(.dark)
	}

	private func play(_ id: String) {
		state.selected = id
		model.onPlay(id)
	}
}

private struct UpdatesPanelRow: View {
	let item: InboxItem
	let isSelected: Bool
	let isHovered: Bool
	let onPlay: () -> Void

	var body: some View {
		HStack(alignment: .top, spacing: 10) {
			Circle().fill(item.isUnread ? Color.accentColor : Color.clear).frame(width: 7, height: 7).padding(.top, 5)
			VStack(alignment: .leading, spacing: 3) {
				HStack(spacing: 6) {
					Text(item.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
					Text(Format.relative(date: item.createdAt, now: Date())).font(UI.caption).foregroundStyle(.tertiary)
				}
				Text(InboxSpeech.plainSpeech(text: item.text))
					.font(UI.body).foregroundStyle(.secondary).lineLimit(2)
			}
			Spacer(minLength: 4)
			Button(action: onPlay) {
				Image(systemName: "play.fill").font(.system(size: 10)).frame(width: 24, height: 24)
					.background(Circle().fill(Color.primary.opacity(0.1)))
			}
			.buttonStyle(.plain).help("Play")
		}
		.padding(.horizontal, 8).padding(.vertical, 7)
		.background(
			RoundedRectangle(cornerRadius: 8).fill(
				Color.primary.opacity(isSelected ? 0.14 : (isHovered ? 0.07 : 0)))
		)
		.contentShape(Rectangle())
	}
}

final class UpdatesPanel: NSPanel {
	var onKey: (NSEvent) -> Bool = { _ in false }

	override var canBecomeKey: Bool { true }
	override var canBecomeMain: Bool { false }

	override func keyDown(with event: NSEvent) {
		if !onKey(event) { super.keyDown(with: event) }
	}

	override func performKeyEquivalent(with event: NSEvent) -> Bool {
		if event.type == .keyDown, onKey(event) { return true }
		return super.performKeyEquivalent(with: event)
	}

}

final class UpdatesPanelController: NSObject {
	private let model: InboxModel
	private let state = UpdatesPanelState()
	private let onOpenAll: () -> Void
	private var panel: UpdatesPanel?
	private var clickMonitor: Any?

	init(model: InboxModel, onOpenAll: @escaping () -> Void) {
		self.model = model
		self.onOpenAll = onOpenAll
		super.init()
	}

	var isShown: Bool { panel?.isVisible == true }

	@MainActor func toggle() { isShown ? close() : show() }

	@MainActor func show() {
		let panel = self.panel ?? makePanel()
		self.panel = panel
		let items = UpdatesPanelLogic.items(unread: model.unread, history: model.history)
		state.selected = items.first?.id
		state.hovered = nil
		let visible = Self.screen().visibleFrame
		let rowsHeight = CGFloat(items.count) * 62 + 110
		panel.setFrame(UpdatesPanelLogic.frame(visibleFrame: visible, contentHeight: rowsHeight), display: true)
		panel.orderFrontRegardless()
		panel.makeKey()
		clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
			[weak self] _ in
			DispatchQueue.main.async { self?.close() }
		}
	}

	@MainActor func close() {
		if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
		clickMonitor = nil
		panel?.orderOut(nil)
	}

	private static func screen() -> NSScreen {
		let mouse = NSEvent.mouseLocation
		return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
	}

	@MainActor private func makePanel() -> UpdatesPanel {
		let panel = UpdatesPanel(
			contentRect: CGRect(origin: .zero, size: UpdatesPanelLogic.size),
			styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
		panel.level = .statusBar
		panel.isFloatingPanel = true
		panel.hidesOnDeactivate = false
		panel.isOpaque = false
		panel.backgroundColor = .clear
		panel.hasShadow = true
		panel.isReleasedWhenClosed = false
		panel.appearance = NSAppearance(named: .darkAqua)
		panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
		panel.onKey = { [weak self] event in self?.handle(event) ?? false }
		let effect = NSVisualEffectView()
		effect.material = .hudWindow
		effect.state = .active
		effect.blendingMode = .behindWindow
		effect.wantsLayer = true
		effect.layer?.cornerRadius = 14
		effect.layer?.masksToBounds = true
		let host = NSHostingView(
			rootView: UpdatesPanelView(model: model, state: state, onOpenAll: { [weak self] in self?.openAll() }))
		host.translatesAutoresizingMaskIntoConstraints = false
		effect.addSubview(host)
		NSLayoutConstraint.activate([
			host.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
			host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
			host.topAnchor.constraint(equalTo: effect.topAnchor),
			host.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
		])
		panel.contentView = effect
		return panel
	}

	@MainActor private func openAll() {
		close()
		onOpenAll()
	}

	@MainActor private func handle(_ event: NSEvent) -> Bool {
		let items = UpdatesPanelLogic.items(unread: model.unread, history: model.history)
		if BarKeys.edit(key: event.charactersIgnoringModifiers ?? "", modifiers: event.modifierFlags) == .copy {
			guard let item = items.first(where: { $0.id == state.selected }) else { return false }
			Clipboard.copy(reply: item.text)
			return true
		}
		if event.modifierFlags.contains(.command) { return false }
		switch Int(event.keyCode) {
		case 53:
			close()
		case 125, 126:
			let current = items.firstIndex { $0.id == state.selected }
			let next = UpdatesPanelLogic.moved(from: current, by: event.keyCode == 125 ? 1 : -1, count: items.count)
			state.selected = next.map { items[$0].id }
		case 36, 76:
			if let id = state.selected { model.onPlay(id) }
		default:
			return false
		}
		return true
	}
}
