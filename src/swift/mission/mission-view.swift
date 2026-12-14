import AppKit
import SwiftUI

struct MissionView: View {
	@ObservedObject var model: MissionModel
	@State private var mode = Mode.board
	@FocusState private var isSearchFocused: Bool

	enum Mode: String, CaseIterable {
		case board = "Board"
		case history = "History"
	}

	var body: some View {
		TimelineView(.periodic(from: .now, by: 15)) { context in
			VStack(spacing: 0) {
				header(now: context.date)
				Divider()
				switch mode {
				case .board: board(now: context.date)
				case .history: history(now: context.date)
				}
			}
		}
		.frame(minWidth: 760, minHeight: 440)
		.background(shortcutButtons)
		.onAppear { model.load() }
	}

	private func header(now: Date) -> some View {
		HStack(spacing: 12) {
			Picker("", selection: $mode) {
				ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
			}
			.pickerStyle(.segmented).labelsHidden().frame(width: 160)
			Text("\(MissionOrder.activeCount(tasks: model.tasks, now: now)) active")
				.font(.system(size: 12)).foregroundStyle(.secondary)
			Spacer()
			TextField("Search tasks", text: $model.filter)
				.textFieldStyle(.roundedBorder)
				.frame(maxWidth: 220)
				.focused($isSearchFocused)
			Button {
				mode = .board
				model.jumpToNext()
			} label: {
				Label("Next needing me", systemImage: "arrow.down.to.line")
			}
			.help("Jump to the next task that needs you (⌘])")
		}
		.padding(.horizontal, 16).padding(.vertical, 12)
		.padding(.top, 14)
	}

	private func board(now: Date) -> some View {
		let columns = MissionOrder.board(tasks: model.tasks, filter: model.filter, now: now)
		return ScrollViewReader { proxy in
			HStack(alignment: .top, spacing: 12) {
				ForEach(columns, id: \.column) { column in
					boardColumn(column.column, tasks: column.tasks, now: now)
				}
			}
			.padding(14)
			.onChange(of: model.selectedId) { id in
				if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
			}
		}
	}

	private func boardColumn(_ column: MissionColumn, tasks: [MissionTask], now: Date) -> some View {
		VStack(alignment: .leading, spacing: 8) {
			HStack(spacing: 8) {
				Circle().fill(dotColor(column)).frame(width: 8, height: 8)
				Text(column.title).font(.system(size: 13, weight: .semibold))
				Text("\(tasks.count)").font(.system(size: 13)).foregroundStyle(.tertiary)
			}
			.padding(.horizontal, 4).padding(.bottom, 2)
			ScrollView {
				LazyVStack(spacing: 8) {
					ForEach(tasks) { task in
						MissionRow(task: task, now: now, isSelected: model.selectedId == task.id, model: model)
							.id(task.id)
					}
					if tasks.isEmpty {
						Text(emptyText(column)).font(.system(size: 12)).foregroundStyle(.tertiary).padding(.top, 20)
					}
					if column == .doneToday, !tasks.isEmpty {
						Text("Clears into History at midnight")
							.font(.system(size: 11.5)).foregroundStyle(.tertiary).padding(.vertical, 6)
					}
				}
			}
		}
		.padding(10)
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
		.background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
	}

	private func history(now: Date) -> some View {
		let groups = MissionOrder.history(tasks: model.tasks, filter: model.filter, now: now)
		return ScrollView {
			LazyVStack(alignment: .leading, spacing: 6) {
				if groups.isEmpty {
					Text(model.filter.isEmpty ? "Nothing in History yet." : "No task matches.")
						.foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 60)
				}
				ForEach(groups, id: \.day) { group in
					Text(dayTitle(group.day, now: now))
						.font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
						.textCase(.uppercase).padding(.top, 10)
					ForEach(group.tasks) { MissionHistoryRow(task: $0, model: model) }
				}
			}
			.padding(16)
		}
	}

	private func dayTitle(_ day: Date, now: Date) -> String {
		let calendar = Calendar.current
		if calendar.isDate(day, inSameDayAs: calendar.date(byAdding: .day, value: -1, to: now) ?? now) {
			return "Yesterday"
		}
		return day.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
	}

	private func dotColor(_ column: MissionColumn) -> Color {
		switch column {
		case .needsYou: return .orange
		case .running: return .cyan
		case .doneToday: return .gray
		}
	}

	private func emptyText(_ column: MissionColumn) -> String {
		switch column {
		case .needsYou: return "Nothing needs you"
		case .running: return "Nothing running"
		case .doneToday: return "Nothing finished today"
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
				w.setContentSize(NSSize(width: 1000, height: 640))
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
