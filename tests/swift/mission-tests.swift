import Foundation
import Testing

@testable import Bol

@Suite struct MissionTests {
	private let now = Date(timeIntervalSince1970: 1_800_000_000)

	private func task(
		_ id: String, _ state: MissionState, ago: TimeInterval = 0, unread: Bool = false, question: String = "",
		step: String = ""
	) -> MissionTask {
		var task = MissionTask(id: id, name: "Task \(id)", now: now.addingTimeInterval(-ago))
		task.state = state
		task.isUnread = unread
		task.question = question
		task.step = step
		return task
	}

	private func model(text: String = "") throws -> MissionModel {
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("tasks-\(UUID()).jsonl")
		try text.write(to: file, atomically: true, encoding: .utf8)
		return MissionModel(file: file)
	}

	@Test func ordersByWhatNeedsADecision() {
		let tasks = [
			task("run-old", .running, ago: 600), task("run-new", .running, ago: 10),
			task("read", .done), task("unread", .done, unread: true), task("fail", .failed, unread: true),
			task("blocked", .blocked, ago: 30), task("asks", .needsInput, ago: 90),
		]
		let ids = MissionOrder.sorted(tasks).map(\.id)
		#expect(ids == ["asks", "blocked", "fail", "unread", "run-new", "run-old", "read"])
	}

	@Test func readFailuresAndDoneCollapseIntoEarlier() {
		#expect(MissionOrder.tier(of: task("a", .failed)) == .earlier)
		#expect(MissionOrder.tier(of: task("b", .done)) == .earlier)
		#expect(MissionOrder.tier(of: task("c", .failed, unread: true)) == .failed)
		#expect(MissionOrder.tier(of: task("d", .needsInput)) == .needsYou)
	}

	@Test func sectionsAreFilteredByNameStepAndQuestion() {
		let tasks = [
			task("a", .running, step: "Reading invoices"), task("b", .needsInput, question: "Which folder?"),
		]
		#expect(MissionOrder.sections(tasks: tasks, filter: "invoices").flatMap(\.tasks).map(\.id) == ["a"])
		#expect(MissionOrder.sections(tasks: tasks, filter: "folder").flatMap(\.tasks).map(\.id) == ["b"])
		#expect(MissionOrder.sections(tasks: tasks, filter: "nothing").isEmpty)
		#expect(MissionOrder.sections(tasks: tasks, filter: "").count == 2)
	}

	@Test func jumpCyclesThroughTasksNeedingYou() {
		let tasks = [task("a", .needsInput, ago: 50), task("b", .failed, unread: true), task("c", .running)]
		#expect(MissionOrder.nextNeedingMe(tasks: tasks, after: nil) == "a")
		#expect(MissionOrder.nextNeedingMe(tasks: tasks, after: "a") == "b")
		#expect(MissionOrder.nextNeedingMe(tasks: tasks, after: "b") == "a")
		#expect(MissionOrder.nextNeedingMe(tasks: [task("c", .running)], after: nil) == nil)
	}

	@Test func aRunningTaskGoesQuietAfterTheThreshold() {
		var running = task("a", .running)
		running.activityAt = now.addingTimeInterval(-Double(Mission.quietMinutes) * 60 + 1)
		#expect(!running.isQuiet(now: now))
		running.activityAt = now.addingTimeInterval(-Double(Mission.quietMinutes) * 60)
		#expect(running.isQuiet(now: now))
		#expect(running.quietMinutes(now: now) == Mission.quietMinutes)
		var asking = running
		asking.state = .needsInput
		#expect(!asking.isQuiet(now: now))
	}

	@Test func liveEventsMoveTheStoredStatus() throws {
		let model = try model()
		model.apply(job: "t1", name: "Invoices", update: MissionUpdate(state: .running, step: "Reading"), now: now)
		#expect(model.task(id: "t1")?.state == .running)
		model.apply(
			job: "t1", name: "Invoices",
			update: MissionUpdate(state: .needsInput, step: "Waiting", question: "Which year?"), now: now)
		#expect(model.task(id: "t1")?.state == .needsInput)
		#expect(model.task(id: "t1")?.shownLine == "Which year?")
		#expect(model.attentionCount == 1)
		model.apply(job: "t1", name: "Invoices", update: MissionUpdate(state: .done, step: "Finished"), now: now)
		#expect(model.task(id: "t1")?.state == .done)
		#expect(model.attentionCount == 0)
	}

	@Test func replyingSendsAndResumesTheTask() throws {
		let model = try model()
		var sent: [(String, String)] = []
		model.onReply = { sent.append(($0, $1)) }
		model.apply(
			job: "t1", name: "Invoices", update: MissionUpdate(state: .needsInput, question: "Which year?"), now: now)
		model.reply(id: "t1", text: "  2025  ", now: now)
		#expect(sent.count == 1 && sent[0].1 == "2025")
		#expect(model.task(id: "t1")?.state == .running)
		model.reply(id: "t1", text: "   ", now: now)
		#expect(sent.count == 1)
	}

	@Test func aBrainRestartFailsRunningTasksOnly() throws {
		let model = try model()
		model.apply(job: "a", name: "A", update: MissionUpdate(state: .running), now: now)
		model.apply(job: "b", name: "B", update: MissionUpdate(state: .needsInput), now: now)
		model.markRunningFailed(reason: "Interrupted", now: now)
		#expect(model.task(id: "a")?.state == .failed)
		#expect(model.task(id: "b")?.state == .needsInput)
	}

	@Test func unreadComesFromTheInbox() throws {
		let model = try model()
		model.apply(job: "a", name: "A", update: MissionUpdate(state: .done), now: now)
		#expect(MissionOrder.tier(of: model.task(id: "a")!) == .earlier)
		model.setUnread(taskIds: ["a"])
		#expect(MissionOrder.tier(of: model.task(id: "a")!) == .doneUnread)
	}

	@Test func oldRecordsWithoutStatusFieldsStillLoad() throws {
		let old =
			#"{"taskId":"t1","name":"Old task","sessionId":"s1","threadId":"th","at":"2026-11-28T13:30:30.770Z"}"#
		let new =
			#"{"taskId":"t2","name":"New task","sessionId":"s2","threadId":null,"at":"2026-12-01T10:00:00.000Z","state":"needs_input","step":"Waiting","question":"Which one?","account":"work","tokens":1500,"costUsd":0.42,"activityAt":1800000000000}"#
		let model = try model(text: old + "\n" + new + "\nnot json\n")
		model.load()
		#expect(model.tasks.count == 2)
		let loadedOld = try #require(model.task(id: "t1"))
		#expect(loadedOld.state == .done && loadedOld.step == "" && loadedOld.tokens == 0)
		let loadedNew = try #require(model.task(id: "t2"))
		#expect(loadedNew.state == .needsInput && loadedNew.question == "Which one?")
		#expect(loadedNew.account == "work" && loadedNew.tokens == 1500 && loadedNew.costUsd == 0.42)
		#expect(loadedNew.activityAt == Date(timeIntervalSince1970: 1_800_000_000))
	}

	@Test func anUnknownStateInTheFileFallsBackToDone() throws {
		let line =
			#"{"taskId":"t1","name":"X","sessionId":"s","threadId":null,"at":"2026-12-01T10:00:00.000Z","state":"weird"}"#
		let model = try model(text: line)
		model.load()
		#expect(model.task(id: "t1")?.state == .done)
	}

	@Test func liveStateSurvivesAReload() throws {
		let line = #"{"taskId":"t1","name":"X","sessionId":"s","threadId":null,"at":"2026-12-01T10:00:00.000Z"}"#
		let model = try model(text: line)
		model.apply(job: "t1", name: "X", update: MissionUpdate(state: .running, step: "Live"), now: now)
		model.load()
		#expect(model.task(id: "t1")?.state == .running)
	}

	@Test func summaryCountsAndNamesWhatNeedsYou() {
		let tasks = [
			task("a", .running, step: "Reading files"), task("b", .running),
			task("c", .needsInput, question: "Which year should I use?"),
		]
		let text = MissionSummary.text(tasks: tasks, now: now)
		#expect(text.hasPrefix("2 running, 1 needs you."))
		#expect(text.contains("Task c is asking: Which year should I use?"))
		#expect(text.split(separator: ".").count <= 3)
	}

	@Test func summaryMentionsQuietAndFailedTasks() {
		var quiet = task("q", .running)
		quiet.activityAt = now.addingTimeInterval(-7 * 60)
		let text = MissionSummary.text(tasks: [quiet, task("f", .failed, unread: true)], now: now)
		#expect(text.contains("1 failed"))
		#expect(text.contains("Task f failed."))
		let onlyQuiet = MissionSummary.text(tasks: [quiet], now: now)
		#expect(onlyQuiet.contains("Task q has been quiet for 7 minutes."))
	}

	@Test func summaryOfNothing() {
		#expect(MissionSummary.text(tasks: [task("a", .done)], now: now) == "Nothing is running and nothing needs you.")
	}

	@Test(arguments: [
		"what's everyone doing", "What is everyone doing?", "what needs me", "What needs me right now",
		"what are my tasks doing", "mission control", "how are my tasks going", "what's waiting for me",
	])
	func recognizesMissionQueries(text: String) {
		#expect(Intent.isMissionQuery(text: text))
	}

	@Test(arguments: [
		"what needs me to install for Python", "tell everyone what I am doing", "open mission control in the browser",
		"what did I miss",
	])
	func otherRequestsAreNotMissionQueries(text: String) {
		#expect(!Intent.isMissionQuery(text: text))
	}

	@Test func formatsElapsedTimeTokensAndBadge() {
		#expect(MissionOrder.elapsed(seconds: 42) == "42s")
		#expect(MissionOrder.elapsed(seconds: 125) == "2m")
		#expect(MissionOrder.elapsed(seconds: 3900) == "1h 5m")
		#expect(MissionOrder.tokenText(1500) == "1k tok")
		#expect(MissionOrder.menuBarText(attention: 0) == "")
		#expect(MissionOrder.menuBarText(attention: 2) == "!2")
		#expect(MissionOrder.menuBarText(attention: 40) == "!9")
	}

	@Test func missionControlShortcutDefaultsAndOldConfigsStillDecode() throws {
		#expect(ShortcutAction.missionControl.defaultShortcut == Mission.defaultShortcut)
		let old = #"{"talk":{"keyCode":38,"modifiers":["command"]},"openBol":null}"#
		let settings = try JSONDecoder().decode(ShortcutSettings.self, from: Data(old.utf8))
		#expect(settings.missionControl == Mission.defaultShortcut)
		#expect(settings.openBol == nil)
	}
}
