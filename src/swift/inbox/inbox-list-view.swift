import SwiftUI

/// The Threads window's updates list: what finished while you were busy, with Play, Open and Dismiss on each.
struct InboxListView: View {
	@ObservedObject var model: InboxModel
	/// Re-read every so often so "5 min ago" stays right.
	var now: Date = Date()

	var body: some View {
		VStack(spacing: 0) {
			header
			Rectangle().fill(UI.hairline).frame(height: 1)
			if model.unread.isEmpty && model.history.isEmpty {
				VStack(spacing: 8) {
					Image(systemName: "tray").font(.system(size: 28, weight: .light)).foregroundStyle(.tertiary)
					Text("Nothing waiting").font(UI.bodyMedium)
					Text("Results from Bol's background tasks land here until you've heard or read them.")
						.font(UI.caption).foregroundStyle(.secondary)
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity)
			} else {
				ScrollView {
					LazyVStack(alignment: .leading, spacing: 0) {
						if !model.unread.isEmpty {
							section(title: "Unread", items: model.unread, isUnread: true)
						}
						if !model.history.isEmpty {
							section(title: "Earlier", items: Array(model.history.prefix(30)), isUnread: false)
						}
					}
					.padding(.horizontal, 24)
					.padding(.vertical, 12)
					.frame(maxWidth: 760, alignment: .leading)
					.frame(maxWidth: .infinity)
				}
			}
		}
	}

	private var header: some View {
		HStack(spacing: 10) {
			Image(systemName: "tray.full").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
			VStack(alignment: .leading, spacing: 2) {
				Text("Updates").font(.system(size: 17, weight: .semibold))
				Text(model.unread.isEmpty ? "All caught up" : model.title)
					.font(UI.caption).foregroundStyle(model.hasError ? Color.red : Color.secondary)
			}
			Spacer(minLength: 0)
			if !model.unread.isEmpty {
				Button("Read all") { model.onPlayAll() }.help("Hear every unread update, one by one")
				Button("Clear all") { model.onDismissAll() }.help(
					"Dismiss every unread update (they stay under Earlier)")
			}
		}
		.padding(.horizontal, 24)
		.padding(.vertical, 14)
	}

	private func section(title: String, items: [InboxItem], isUnread: Bool) -> some View {
		VStack(alignment: .leading, spacing: 0) {
			Text(title.uppercased())
				.font(.system(size: 10, weight: .semibold)).tracking(0.5)
				.foregroundStyle(.tertiary)
				.padding(.top, 14)
				.padding(.bottom, 6)
			ForEach(items) { item in
				InboxRow(item: item, isUnread: isUnread, now: now, model: model)
				Rectangle().fill(UI.hairline).frame(height: 1)
			}
		}
	}
}

private struct InboxRow: View {
	let item: InboxItem
	let isUnread: Bool
	let now: Date
	let model: InboxModel

	var body: some View {
		HStack(alignment: .top, spacing: 12) {
			Image(systemName: item.isError ? "exclamationmark.triangle.fill" : (isUnread ? "circle.fill" : "checkmark"))
				.font(.system(size: isUnread && !item.isError ? 7 : 11))
				.foregroundStyle(item.isError ? Color.red : (isUnread ? Color.accentColor : Color.secondary))
				.frame(width: 14, height: 16)
			VStack(alignment: .leading, spacing: 3) {
				HStack(spacing: 8) {
					Text(item.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
					Text(Format.relative(date: item.createdAt, now: now))
						.font(UI.caption).foregroundStyle(.tertiary)
					if !isUnread { Text(label).font(UI.caption).foregroundStyle(.tertiary) }
				}
				Text(InboxModel.preview(item: item))
					.font(UI.body).foregroundStyle(.secondary).lineLimit(2)
			}
			Spacer(minLength: 8)
			HStack(spacing: 6) {
				Button(isUnread ? "Play" : "Play again") { model.onPlay(item.id) }
				if let taskId = item.taskId { Button("Open") { model.onOpen(taskId) } }
				if isUnread { Button("Dismiss") { model.onDismiss(item.id) } }
			}
			.controlSize(.small)
		}
		.padding(.vertical, 10)
	}

	private var label: String {
		switch item.state {
		case .heard: return "heard"
		case .skipped: return "skipped"
		case .dismissed: return "dismissed"
		case .superseded: return "replaced by a newer result"
		case .unread, .speaking: return ""
		}
	}
}
