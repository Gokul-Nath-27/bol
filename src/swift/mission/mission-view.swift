import AppKit
import SwiftUI

struct MissionView: View {
	@ObservedObject var model: MissionModel
	@State private var isEarlierShown = false
	@FocusState private var isSearchFocused: Bool

	var body: some View {
		TimelineView(.periodic(from: .now, by: 15)) { context in
			VStack(spacing: 0) {
				header
				Divider()
				list(now: context.date)
			}
		}
		.frame(minWidth: 560, minHeight: 420)
		.background(shortcutButtons)
		.onAppear { model.load() }
	}

	private var header: some View {
		HStack(spacing: 12) {
			Text("Mission Control").font(.system(size: 15, weight: .semibold))
			if model.attentionCount > 0 {
				Text("\(model.attentionCount) need you")
					.font(.system(size: 11, weight: .semibold))
					.foregroundStyle(.white)
					.padding(.horizontal, 8).padding(.vertical, 2)
					.background(Capsule().fill(Color.orange))
			}
			Spacer()
			TextField("Search tasks", text: $model.filter)
				.textFieldStyle(.roundedBorder)
				.frame(maxWidth: 220)
				.focused($isSearchFocused)
			Button {
				model.jumpToNext()
			} label: {
				Label("Next needing me", systemImage: "arrow.down.to.line")
			}
			.help("Jump to the next task that needs you (⌘])")
		}
		.padding(.horizontal, 16).padding(.vertical, 12)
		.padding(.top, 14)
	}

	private func list(now: Date) -> some View {
		let sections = MissionOrder.sections(tasks: model.tasks, filter: model.filter)
		return ScrollViewReader { proxy in
			ScrollView {
				LazyVStack(alignment: .leading, spacing: 8) {
					if sections.isEmpty {
						Text(model.tasks.isEmpty ? "No tasks yet. Ask Bol to start one." : "No task matches.")
							.foregroundStyle(.secondary)
							.frame(maxWidth: .infinity).padding(.top, 60)
					}
					ForEach(sections, id: \.tier) { section in
						sectionHeader(section.tier, count: section.tasks.count)
						if section.tier != .earlier || isEarlierShown || !model.filter.isEmpty {
							ForEach(section.tasks) { task in
								MissionRow(task: task, now: now, isSelected: model.selectedId == task.id, model: model)
									.id(task.id)
							}
						}
					}
				}
				.padding(16)
			}
			.onChange(of: model.selectedId) { id in
				if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
			}
		}
	}

	@ViewBuilder private func sectionHeader(_ tier: MissionTier, count: Int) -> some View {
		let title = Text("\(tier.title) · \(count)")
			.font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
			.textCase(.uppercase)
		if tier == .earlier {
			Button {
				isEarlierShown.toggle()
			} label: {
				HStack(spacing: 4) {
					Image(systemName: isEarlierShown ? "chevron.down" : "chevron.right").font(.system(size: 9))
					title
				}
			}
			.buttonStyle(.plain).padding(.top, 6)
		} else {
			title.padding(.top, 6)
		}
	}

	private var shortcutButtons: some View {
		ZStack {
			Button("") { model.jumpToNext() }.keyboardShortcut("]", modifiers: .command)
			Button("") { isSearchFocused = true }.keyboardShortcut("f", modifiers: .command)
		}
		.opacity(0).frame(width: 0, height: 0)
	}
}

final class MissionWindowController: NSObject, NSWindowDelegate {
	private let model: MissionModel
	private var window: NSWindow?

	init(model: MissionModel) {
		self.model = model
		super.init()
	}

	@MainActor func show() {
		if window == nil {
			let w = NSWindow(contentViewController: NSHostingController(rootView: MissionView(model: model)))
			w.title = "Mission Control"
			w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
			w.titlebarAppearsTransparent = true
			w.isReleasedWhenClosed = false
			w.setFrameAutosaveName("BolMissionControl")
			w.delegate = self
			if !w.setFrameUsingName("BolMissionControl") {
				w.setContentSize(NSSize(width: 720, height: 600))
				w.center()
			}
			window = w
		}
		model.load()
		if model.selectedId == nil { model.jumpToNext() }
		if let window { AppPresence.show(window: window) }
	}

	func windowWillClose(_ notification: Notification) {
		AppPresence.windowClosed()
		DispatchQueue.main.async { [weak self] in
			guard let self, self.window?.isVisible != true else { return }
			self.window?.delegate = nil
			self.window = nil
		}
	}
}
