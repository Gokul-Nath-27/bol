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

	private var utc: Calendar {
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = TimeZone(identifier: "UTC")!
		return calendar
	}

	private func day(_ offset: Int, hour: Int = 10) -> Date {
		let start = utc.startOfDay(for: now)
		return utc.date(byAdding: .hour, value: offset * 24 + hour, to: start)!
	}

	private func column(_ task: MissionTask, at date: Date? = nil) -> MissionColumn? {
		MissionOrder.column(of: task, now: date ?? now, calendar: utc)
	}

	private func dated(_ id: String, _ state: MissionState, started: Date, active: Date? = nil) -> MissionTask {
		var task = task(id, state)
		task.startedAt = started
		task.activityAt = active ?? started
		return task
	}

	@Test func columnsFollowWhatNeedsADecision() {
		#expect(column(task("a", .needsInput)) == .needsYou)
		#expect(column(task("b", .blocked)) == .needsYou)
		#expect(column(task("c", .failed, unread: true)) == .needsYou)
		#expect(column(task("d", .running)) == .running)
		#expect(column(task("e", .done)) == .doneToday)
		#expect(column(task("f", .done, unread: true)) == .doneToday)
	}

	@Test func handledFailuresAndClosedTasksGoToHistory() {
		#expect(column(task("a", .failed)) == nil)
		var closed = task("b", .running)
		closed.isClosed = true
		#expect(column(closed) == nil)
	}

	@Test func boardOrdersEachColumn() {
		let tasks = [
			task("run-old", .running, ago: 600), task("run-new", .running, ago: 10),
			task("fail", .failed, ago: 5, unread: true), task("blocked", .blocked, ago: 30),
			task("asks", .needsInput, ago: 90), task("asks-new", .needsInput, ago: 20), task("done", .done),
		]
		let board = MissionOrder.board(tasks: tasks, filter: "", now: now, calendar: utc)
		#expect(board.map(\.column) == [.needsYou, .running, .doneToday])
		#expect(board[0].tasks.map(\.id) == ["asks", "asks-new", "blocked", "fail"])
		#expect(board[1].tasks.map(\.id) == ["run-new", "run-old"])
		#expect(board[2].tasks.map(\.id) == ["done"])
	}

	@Test func boardIsFilteredByNameStepAndQuestion() {
		let tasks = [
			task("a", .running, step: "Reading invoices"), task("b", .needsInput, question: "Which folder?"),
		]
		func ids(_ filter: String) -> [String] {
			MissionOrder.board(tasks: tasks, filter: filter, now: now, calendar: utc).flatMap(\.tasks).map(\.id)
		}
		#expect(ids("invoices") == ["a"])
		#expect(ids("folder") == ["b"])
		#expect(ids("nothing").isEmpty)
		#expect(ids("").count == 2)
	}

	@Test func openTasksFromAnEarlierDayAreCarriedOver() {
		let today = dated("a", .running, started: day(0, hour: 1))
		let carried = dated("b", .needsInput, started: day(-1, hour: 23))
		#expect(MissionOrder.carryOverDays(of: today, now: now, calendar: utc) == 0)
		#expect(MissionOrder.sinceLabel(of: today, now: now, calendar: utc) == nil)
		#expect(MissionOrder.carryOverDays(of: carried, now: now, calendar: utc) == 1)
		#expect(MissionOrder.sinceLabel(of: carried, now: now, calendar: utc) == "since Thu")
		#expect(column(carried) == .needsYou)
	}

	@Test func staleMeansCarriedOverMoreThanTwoDays() {
		let twoDays = dated("a", .running, started: day(-2))
		let threeDays = dated("b", .running, started: day(-3))
		#expect(!MissionOrder.isStale(twoDays, now: now, calendar: utc))
		#expect(MissionOrder.isStale(threeDays, now: now, calendar: utc))
		let oldDone = dated("c", .done, started: day(-5))
		#expect(!MissionOrder.isStale(oldDone, now: now, calendar: utc))
	}

	@Test func doneTasksMoveToHistoryAtMidnight() {
		let finished = dated("a", .done, started: day(0, hour: 8), active: day(0, hour: 20))
		let beforeMidnight = utc.date(byAdding: .minute, value: -1, to: day(1, hour: 0))!
		#expect(column(finished, at: beforeMidnight) == .doneToday)
		#expect(column(finished, at: day(1, hour: 0)) == nil)
		let board = MissionOrder.board(tasks: [finished], filter: "", now: day(1, hour: 0), calendar: utc)
		#expect(board.flatMap(\.tasks).isEmpty)
		let history = MissionOrder.history(tasks: [finished], filter: "", now: day(1, hour: 0), calendar: utc)
		#expect(history.map(\.tasks.count) == [1])
	}

	@Test func historyGroupsByDayNewestFirstAndSearches() {
		let tasks = [
			dated("old", .done, started: day(-2, hour: 9)), dated("recent", .done, started: day(-1, hour: 9)),
			dated("recent-late", .done, started: day(-1, hour: 9), active: day(-1, hour: 18)),
			dated("failed", .failed, started: day(-1, hour: 12)), dated("run", .running, started: day(-1)),
			dated("today", .done, started: day(0, hour: 1)),
		]
		let groups = MissionOrder.history(tasks: tasks, filter: "", now: now, calendar: utc)
		#expect(groups.map(\.day) == [utc.startOfDay(for: day(-1)), utc.startOfDay(for: day(-2))])
		#expect(groups[0].tasks.map(\.id) == ["recent-late", "failed", "recent"])
		#expect(groups[1].tasks.map(\.id) == ["old"])
		let found = MissionOrder.history(tasks: tasks, filter: "task old", now: now, calendar: utc)
		#expect(found.flatMap(\.tasks).map(\.id) == ["old"])
	}

	@Test func closingATaskMovesItToHistory() throws {
		let model = try model()
		var stopped: [String] = []
		model.onStop = { stopped.append($0) }
		model.apply(job: "a", name: "A", update: MissionUpdate(state: .running), now: now)
		model.close(id: "a")
		#expect(stopped == ["a"])
		#expect(MissionOrder.column(of: model.task(id: "a")!, now: now) == nil)
	}

	@Test func retryRestartsAFailedTask() throws {
		let model = try model()
		var sent: [String] = []
		model.onReply = { id, _ in sent.append(id) }
		model.apply(job: "a", name: "A", update: MissionUpdate(state: .failed, step: "Boom"), now: now)
		model.retry(id: "a", now: now)
		#expect(sent == ["a"])
		#expect(model.task(id: "a")?.state == .running)
	}

	@Test func progressNeedsAKnownStepCount() {
		var running = task("a", .running)
		#expect(running.progress == nil)
		running.stepIndex = 3
		running.stepTotal = 5
		#expect(running.progress == 0.6)
	}

	@Test func jumpCyclesThroughTasksNeedingYou() {
		let tasks = [task("a", .needsInput, ago: 50), task("b", .failed, ago: 10, unread: true), task("c", .running)]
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
		#expect(model.task(id: "a")?.isUnread == false)
		model.setUnread(taskIds: ["a"])
		#expect(model.task(id: "a")?.isUnread == true)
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
		#expect(MissionOrder.elapsed(seconds: 3 * 86400 + 600) == "3d")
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
