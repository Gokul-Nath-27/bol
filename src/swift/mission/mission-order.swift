import Foundation

enum MissionColumn: Int, CaseIterable {
	case needsYou, running, doneToday

	var title: String {
		switch self {
		case .needsYou: return "Needs you"
		case .running: return "Running"
		case .doneToday: return "Done today"
		}
	}
}

struct MissionDayGroup {
	let day: Date
	let tasks: [MissionTask]
}

enum MissionOrder {
	static let staleAfterDays = 2

	static func column(of task: MissionTask, now: Date = Date(), calendar: Calendar = .current) -> MissionColumn? {
		if task.isClosed { return nil }
		switch task.state {
		case .needsInput, .blocked: return .needsYou
		case .failed: return task.isUnread ? .needsYou : nil
		case .running: return .running
		case .done: return calendar.isDate(task.activityAt, inSameDayAs: now) ? .doneToday : nil
		}
	}

	static func carryOverDays(of task: MissionTask, now: Date = Date(), calendar: Calendar = .current) -> Int {
		guard let column = column(of: task, now: now, calendar: calendar), column != .doneToday else { return 0 }
		let from = calendar.startOfDay(for: task.startedAt)
		let to = calendar.startOfDay(for: now)
		return max(0, calendar.dateComponents([.day], from: from, to: to).day ?? 0)
	}

	static func isStale(_ task: MissionTask, now: Date = Date(), calendar: Calendar = .current) -> Bool {
		carryOverDays(of: task, now: now, calendar: calendar) > staleAfterDays
	}

	static func sinceLabel(of task: MissionTask, now: Date = Date(), calendar: Calendar = .current) -> String? {
		guard carryOverDays(of: task, now: now, calendar: calendar) > 0 else { return nil }
		let formatter = DateFormatter()
		formatter.calendar = calendar
		formatter.timeZone = calendar.timeZone
		formatter.locale = Locale(identifier: "en_US_POSIX")
		formatter.dateFormat = "EEE"
		return "since " + formatter.string(from: task.startedAt)
	}

	static func isOrdered(_ a: MissionTask, before b: MissionTask) -> Bool {
		let waitingA = a.isWaiting
		let waitingB = b.isWaiting
		if waitingA != waitingB { return waitingA }
		if waitingA || a.state == .failed || b.state == .failed {
			if a.state != b.state { return a.state == .needsInput || b.state == .failed }
			return a.activityAt < b.activityAt
		}
		if a.activityAt != b.activityAt { return a.activityAt > b.activityAt }
		return a.id < b.id
	}

	static func sorted(_ tasks: [MissionTask]) -> [MissionTask] {
		tasks.sorted(by: isOrdered)
	}

	static func board(
		tasks: [MissionTask], filter: String, now: Date = Date(), calendar: Calendar = .current
	) -> [(column: MissionColumn, tasks: [MissionTask])] {
		let shown = sorted(tasks.filter { matches(task: $0, filter: filter) })
		return MissionColumn.allCases.map { column in
			(column, shown.filter { Self.column(of: $0, now: now, calendar: calendar) == column })
		}
	}

	static func history(
		tasks: [MissionTask], filter: String, now: Date = Date(), calendar: Calendar = .current
	) -> [MissionDayGroup] {
		let past = tasks.filter {
			column(of: $0, now: now, calendar: calendar) == nil && $0.state != .running && !$0.isWaiting
				&& matches(task: $0, filter: filter)
		}
		let grouped = Dictionary(grouping: past) { calendar.startOfDay(for: $0.activityAt) }
		return grouped.keys.sorted(by: >).map { day in
			MissionDayGroup(
				day: day, tasks: grouped[day, default: []].sorted { ($0.activityAt, $0.id) > ($1.activityAt, $1.id) })
		}
	}

	static func matches(task: MissionTask, filter: String) -> Bool {
		let words = filter.lowercased().split(separator: " ").map(String.init)
		if words.isEmpty { return true }
		let haystack = [task.name, task.step, task.question, task.account ?? "", task.state.rawValue]
			.joined(separator: " ").lowercased()
		return words.allSatisfy { haystack.contains($0) }
	}

	static func attentionCount(tasks: [MissionTask], now: Date = Date()) -> Int {
		tasks.filter { column(of: $0, now: now) == .needsYou }.count
	}

	static func activeCount(tasks: [MissionTask], now: Date = Date()) -> Int {
		tasks.filter { [.needsYou, .running].contains(column(of: $0, now: now)) }.count
	}

	static func waitingCount(tasks: [MissionTask]) -> Int {
		tasks.filter(\.isWaiting).count
	}

	static func nextNeedingMe(tasks: [MissionTask], after current: String?, now: Date = Date()) -> String? {
		let queue = sorted(tasks).filter { column(of: $0, now: now) == .needsYou }
		guard !queue.isEmpty else { return nil }
		guard let current, let index = queue.firstIndex(where: { $0.id == current }) else { return queue[0].id }
		return queue[(index + 1) % queue.count].id
	}

	static func menuBarText(attention: Int) -> String {
		attention <= 0 ? "" : "!\(min(attention, Mission.menuBarWidthLimit))"
	}

	static func elapsed(seconds: TimeInterval) -> String {
		let total = max(0, Int(seconds))
		if total < 60 { return "\(total)s" }
		if total < 3600 { return "\(total / 60)m" }
		let hours = total / 3600
		if hours >= 24 { return "\(hours / 24)d" }
		let minutes = (total % 3600) / 60
		return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
	}

	static func tokenText(_ tokens: Int) -> String {
		if tokens >= 1_000_000 { return String(format: "%.1fM tok", Double(tokens) / 1_000_000) }
		if tokens >= 1000 { return "\(tokens / 1000)k tok" }
		return "\(tokens) tok"
	}
}

enum MissionSummary {
	static func text(tasks: [MissionTask], now: Date) -> String {
		let sorted = MissionOrder.sorted(tasks)
		let running = sorted.filter { $0.state == .running }
		let waiting = sorted.filter(\.isWaiting)
		let failed = sorted.filter { $0.state == .failed && MissionOrder.column(of: $0, now: now) == .needsYou }
		let finished = sorted.filter {
			$0.state == .done && $0.isUnread && MissionOrder.column(of: $0, now: now) != nil
		}
		if running.isEmpty && waiting.isEmpty && failed.isEmpty && finished.isEmpty {
			return "Nothing is running and nothing needs you."
		}
		var counts: [String] = []
		counts.append(running.isEmpty ? "Nothing is running" : "\(running.count) running")
		if !waiting.isEmpty { counts.append("\(waiting.count) need\(waiting.count == 1 ? "s" : "") you") }
		if !failed.isEmpty { counts.append("\(failed.count) failed") }
		if !finished.isEmpty { counts.append("\(finished.count) finished and unread") }
		var sentences = [counts.joined(separator: ", ") + "."]
		if let first = waiting.first {
			let line = first.question.isEmpty ? first.step : first.question
			let verb = first.state == .blocked ? "is blocked" : "is asking"
			sentences.append("\(first.name) \(verb): \(line)")
		} else if let first = failed.first {
			sentences.append("\(first.name) failed.")
		}
		if let quiet = running.first(where: { $0.isQuiet(now: now) }) {
			sentences.append("\(quiet.name) has been quiet for \(quiet.quietMinutes(now: now)) minutes.")
		} else if let latest = running.first, waiting.isEmpty {
			sentences.append("\(latest.name) is \(latest.step.isEmpty ? "working" : lowered(latest.step)).")
		}
		return sentences.prefix(3).joined(separator: " ")
	}

	private static func lowered(_ text: String) -> String {
		guard let first = text.first else { return text }
		return first.lowercased() + text.dropFirst()
	}
}

extension Intent {
	static func isMissionQuery(text: String) -> Bool {
		let words = normalizedWords(text: text)
		let lead = "^(ok |okay |please |hey |bol )*"
		let tail = "( please| bol| now| right now| today| thanks)*$"
		let patterns = [
			"(what s|what is|whats) everyone doing", "what are (they|my tasks|the tasks|all my tasks) doing",
			"what are all (of )?(them|my tasks) doing", "what needs me", "what needs my (attention|input|answer)",
			"what is waiting (on|for) me", "what s waiting (on|for) me",
			"(anything|is anything|does anything) (need|needs) me",
			"what(s| is) (going on|happening) with (my|the) tasks", "mission control( status| summary)?",
			"(give me )?(a )?(task|tasks|mission) (status|summary|update)", "how are (my|the) tasks (doing|going)",
		]
		return patterns.contains { words.range(of: lead + $0 + tail, options: .regularExpression) != nil }
	}

	static func normalizedWords(text: String) -> String {
		text.lowercased().replacingOccurrences(of: "'", with: " ").replacingOccurrences(of: "’", with: " ").components(
			separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted
		).joined().split(separator: " ").joined(separator: " ")
	}
}
