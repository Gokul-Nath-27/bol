import SwiftUI

struct MissionRow: View {
	let task: MissionTask
	let now: Date
	let isSelected: Bool
	@ObservedObject var model: MissionModel
	@State private var reply = ""
	@FocusState private var isReplyFocused: Bool

	private var column: MissionColumn? { MissionOrder.column(of: task, now: now) }
	private var isFailed: Bool { task.state == .failed }
	private var isReplying: Bool { model.replyingId == task.id }
	private var isStale: Bool { MissionOrder.isStale(task, now: now) }

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			Text(task.name).font(.system(size: 13, weight: .semibold)).lineLimit(2)
			if !task.step.isEmpty, !(task.isWaiting && !task.question.isEmpty) {
				Text(task.step)
					.font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).padding(.top, 3)
			}
			if task.isWaiting, !task.question.isEmpty {
				Text(task.question)
					.font(.system(size: 12))
					.foregroundStyle(Color.orange)
					.lineLimit(4)
					.padding(.horizontal, 9).padding(.vertical, 7)
					.frame(maxWidth: .infinity, alignment: .leading)
					.background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
					.padding(.top, 8)
			}
			if column == .running, let progress = task.progress {
				ProgressView(value: progress).progressViewStyle(.linear).controlSize(.mini).padding(.top, 8)
			}
			if column == .needsYou { actions.padding(.top, 8) }
			if isReplying {
				HStack(spacing: 6) {
					TextField("Reply", text: $reply)
						.textFieldStyle(.roundedBorder)
						.focused($isReplyFocused)
						.onSubmit(send)
					Button("Send", action: send).disabled(reply.trimmingCharacters(in: .whitespaces).isEmpty)
				}
				.padding(.top, 8)
				.onAppear { isReplyFocused = true }
			}
			meta.padding(.top, 8)
		}
		.padding(.horizontal, 11).padding(.vertical, 10)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.07)))
		.overlay(
			RoundedRectangle(cornerRadius: 8, style: .continuous)
				.strokeBorder(
					isSelected ? Color.accentColor.opacity(0.8) : Color.primary.opacity(0.08),
					lineWidth: isSelected ? 1.5 : 1)
		)
		.opacity(column == .doneToday ? 0.8 : 1)
		.contentShape(Rectangle())
		.onTapGesture {
			model.selectedId = task.id
			model.onOpenThread(task.id)
		}
		.contextMenu { MissionCopyMenu(task: task) }
	}

	private var actions: some View {
		HStack(spacing: 6) {
			if isFailed {
				Button("Retry") { model.retry(id: task.id) }.buttonStyle(MissionButtonStyle(isPrimary: true))
			} else {
				Button(isReplying ? "Cancel" : "Reply") {
					model.replyingId = isReplying ? nil : task.id
					reply = ""
				}
				.buttonStyle(MissionButtonStyle(isPrimary: true))
			}
			Button("Open") { model.onOpenThread(task.id) }.buttonStyle(MissionButtonStyle(isPrimary: false))
		}
	}

	private var meta: some View {
		HStack(spacing: 6) {
			if isFailed { MissionTag(text: "Failed", tint: .red) }
			if let tag = task.modelName ?? task.account { MissionTag(text: tag, tint: nil) }
			if let since = MissionOrder.sinceLabel(of: task, now: now) { MissionTag(text: since, tint: nil) }
			if isStale {
				MissionTag(text: "Stale", tint: .orange)
			}
			Text(timeText).font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1)
			Spacer(minLength: 0)
			if isStale {
				Button("Close") { model.close(id: task.id) }.buttonStyle(MissionButtonStyle(isPrimary: false))
			}
		}
	}

	private func send() {
		model.reply(id: task.id, text: reply)
		reply = ""
	}

	private var timeText: String {
		let elapsed = { (from: Date) in MissionOrder.elapsed(seconds: now.timeIntervalSince(from)) }
		var parts: [String] = []
		switch task.state {
		case .running: parts.append(elapsed(task.startedAt))
		case .needsInput, .blocked, .failed: parts.append(elapsed(task.activityAt))
		case .done:
			parts.append(task.activityAt.formatted(date: .omitted, time: .shortened))
			parts.append(MissionOrder.elapsed(seconds: task.activityAt.timeIntervalSince(task.startedAt)))
		}
		if column == .running, let index = task.stepIndex, let total = task.stepTotal, total > 0 {
			parts.append("step \(index) of \(total)")
		}
		return parts.joined(separator: " · ")
	}
}

struct MissionHistoryRow: View {
	let task: MissionTask
	@ObservedObject var model: MissionModel

	var body: some View {
		HStack(alignment: .firstTextBaseline, spacing: 10) {
			Circle().fill(task.state == .failed ? Color.red : Color.secondary.opacity(0.6)).frame(width: 7, height: 7)
			VStack(alignment: .leading, spacing: 2) {
				Text(task.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
				if !task.step.isEmpty {
					Text(task.step).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
				}
			}
			Spacer(minLength: 8)
			if task.state == .failed { MissionTag(text: "Failed", tint: .red) }
			if task.isClosed { MissionTag(text: "Closed", tint: nil) }
			Text(task.activityAt.formatted(date: .omitted, time: .shortened))
				.font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
		}
		.padding(.horizontal, 12).padding(.vertical, 8)
		.background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
		.contentShape(Rectangle())
		.onTapGesture {
			model.selectedId = task.id
			model.onOpenThread(task.id)
		}
		.contextMenu { MissionCopyMenu(task: task) }
	}
}

struct MissionCopyMenu: View {
	let task: MissionTask

	var body: some View {
		if !task.step.isEmpty {
			Button(task.state == .done ? "Copy Result" : "Copy Step") { Clipboard.copy(reply: task.step) }
		}
		if !task.question.isEmpty { Button("Copy Question") { Clipboard.copy(reply: task.question) } }
		Button("Copy Task Name") { Clipboard.copy(text: task.name) }
	}
}

struct MissionTag: View {
	let text: String
	let tint: Color?

	var body: some View {
		Text(text)
			.font(.system(size: 10.5, weight: .semibold))
			.foregroundStyle(tint ?? Color.secondary)
			.padding(.horizontal, 6).padding(.vertical, 1)
			.background(
				RoundedRectangle(cornerRadius: 4).fill((tint ?? Color.primary).opacity(tint == nil ? 0.08 : 0.16)))
	}
}

struct MissionButtonStyle: ButtonStyle {
	let isPrimary: Bool

	func makeBody(configuration: Configuration) -> some View {
		configuration.label
			.font(.system(size: 11.5, weight: .medium))
			.padding(.horizontal, 10).padding(.vertical, 3)
			.foregroundStyle(isPrimary ? Color(nsColor: .windowBackgroundColor) : Color.primary)
			.background(
				RoundedRectangle(cornerRadius: 5).fill(isPrimary ? Color.primary : Color.primary.opacity(0.14))
			)
			.opacity(configuration.isPressed ? 0.7 : 1)
	}
}
