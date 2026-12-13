import Foundation

enum MissionTier: Int, CaseIterable {
	case needsYou, failed, doneUnread, running, earlier

	var title: String {
		switch self {
		case .needsYou: return "Needs you"
		case .failed: return "Failed"
		case .doneUnread: return "Done"
		case .running: return "Running"
		case .earlier: return "Earlier"
		}
	}
}

enum MissionOrder {
	static func tier(of task: MissionTask) -> MissionTier {
		switch task.state {
		case .needsInput, .blocked: return .needsYou
		case .failed: return task.isUnread ? .failed : .earlier
		case .done: return task.isUnread ? .doneUnread : .earlier
		case .running: return .running
		}
	}

	static func isOrdered(_ a: MissionTask, before b: MissionTask) -> Bool {
		let (ta, tb) = (tier(of: a), tier(of: b))
		if ta != tb { return ta.rawValue < tb.rawValue }
		if ta == .needsYou {
			if a.state != b.state { return a.state == .needsInput }
			return a.activityAt < b.activityAt
		}
		if a.activityAt != b.activityAt { return a.activityAt > b.activityAt }
		return a.id < b.id
	}

	static func sorted(_ tasks: [MissionTask]) -> [MissionTask] {
		tasks.sorted(by: isOrdered)
	}

	static func sections(tasks: [MissionTask], filter: String) -> [(tier: MissionTier, tasks: [MissionTask])] {
		let shown = sorted(tasks.filter { matches(task: $0, filter: filter) })
		return MissionTier.allCases.compactMap { tier in
			let inTier = shown.filter { Self.tier(of: $0) == tier }
			return inTier.isEmpty ? nil : (tier, inTier)
		}
	}

	static func matches(task: MissionTask, filter: String) -> Bool {
		let words = filter.lowercased().split(separator: " ").map(String.init)
		if words.isEmpty { return true }
		let haystack = [task.name, task.step, task.question, task.account ?? "", task.state.rawValue]
			.joined(separator: " ").lowercased()
		return words.allSatisfy { haystack.contains($0) }
	}

	static func attentionCount(tasks: [MissionTask]) -> Int {
		tasks.filter { [.needsYou, .failed].contains(tier(of: $0)) }.count
	}

	static func waitingCount(tasks: [MissionTask]) -> Int {
		tasks.filter(\.isWaiting).count
	}

	static func nextNeedingMe(tasks: [MissionTask], after current: String?) -> String? {
		let queue = sorted(tasks).filter { [.needsYou, .failed].contains(tier(of: $0)) }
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
		let failed = sorted.filter { MissionOrder.tier(of: $0) == .failed }
		let finished = sorted.filter { MissionOrder.tier(of: $0) == .doneUnread }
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
