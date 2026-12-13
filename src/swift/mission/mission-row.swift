import SwiftUI

struct MissionRow: View {
	let task: MissionTask
	let now: Date
	let isSelected: Bool
	@ObservedObject var model: MissionModel
	@State private var reply = ""
	@FocusState private var isReplyFocused: Bool

	private var isQuiet: Bool { task.isQuiet(now: now) }
	private var isReplying: Bool { model.replyingId == task.id }

	var body: some View {
		VStack(alignment: .leading, spacing: 6) {
			HStack(alignment: .firstTextBaseline, spacing: 8) {
				Circle().fill(dotColor).frame(width: 9, height: 9)
				Text(task.name).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
				if isQuiet {
					Text("quiet for \(task.quietMinutes(now: now)) min")
						.font(.system(size: 11, weight: .medium))
						.foregroundStyle(.orange)
						.padding(.horizontal, 6).padding(.vertical, 1)
						.background(Capsule().fill(Color.orange.opacity(0.15)))
				}
				Spacer(minLength: 8)
				Text(timeText).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
			}
			Text(task.shownLine)
				.font(.system(size: 12.5))
				.foregroundStyle(task.isWaiting ? .primary : .secondary)
				.lineLimit(task.isWaiting ? 4 : 1)
				.padding(.leading, 17)
			HStack(spacing: 10) {
				Text(metaText).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
				Spacer()
				actions
			}
			.padding(.leading, 17)
			if isReplying {
				HStack(spacing: 8) {
					TextField("Reply to \(task.name)", text: $reply)
						.textFieldStyle(.roundedBorder)
						.focused($isReplyFocused)
						.onSubmit(send)
					Button("Send", action: send).disabled(reply.trimmingCharacters(in: .whitespaces).isEmpty)
				}
				.padding(.leading, 17)
				.onAppear { isReplyFocused = true }
			}
		}
		.padding(.horizontal, 12).padding(.vertical, 9)
		.background(
			RoundedRectangle(cornerRadius: 9, style: .continuous)
				.fill(Color.primary.opacity(isSelected ? 0.09 : 0.035))
		)
		.overlay(
			RoundedRectangle(cornerRadius: 9, style: .continuous)
				.strokeBorder(Color.accentColor.opacity(isSelected ? 0.6 : 0), lineWidth: 1.5)
		)
		.contentShape(Rectangle())
		.onTapGesture { model.selectedId = task.id }
	}

	private var actions: some View {
		HStack(spacing: 6) {
			Button(isReplying ? "Cancel" : "Reply") {
				model.replyingId = isReplying ? nil : task.id
				reply = ""
			}
			if task.state == .running { Button("Stop") { model.onStop(task.id) } }
			Button("Open thread") { model.onOpenThread(task.id) }
		}
		.buttonStyle(.link)
		.font(.system(size: 11.5, weight: .medium))
	}

	private func send() {
		model.reply(id: task.id, text: reply)
		reply = ""
	}

	private var dotColor: Color {
		switch task.state {
		case .needsInput: return .orange
		case .blocked: return .red
		case .failed: return .red.opacity(0.7)
		case .running: return isQuiet ? .yellow : .green
		case .done: return task.isUnread ? .blue : .gray
		}
	}

	private var timeText: String {
		switch task.state {
		case .running: return MissionOrder.elapsed(seconds: now.timeIntervalSince(task.startedAt))
		case .needsInput, .blocked:
			return "waiting " + MissionOrder.elapsed(seconds: now.timeIntervalSince(task.activityAt))
		case .failed, .done: return MissionOrder.elapsed(seconds: now.timeIntervalSince(task.activityAt)) + " ago"
		}
	}

	private var metaText: String {
		var parts: [String] = [stateTitle]
		if task.tokens > 0 { parts.append(MissionOrder.tokenText(task.tokens)) }
		if task.costUsd > 0 { parts.append(String(format: "$%.2f", task.costUsd)) }
		if let account = task.account { parts.append(account) }
		return parts.joined(separator: " · ")
	}

	private var stateTitle: String {
		switch task.state {
		case .running: return isQuiet ? "Running, quiet" : "Running"
		case .needsInput: return "Needs your answer"
		case .blocked: return "Blocked"
		case .failed: return "Failed"
		case .done: return task.isUnread ? "Done, unread" : "Done"
		}
	}
}
