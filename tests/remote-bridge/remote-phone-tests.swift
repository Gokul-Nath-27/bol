import Foundation
import Testing

@testable import RemoteBridge

final class PhoneClock: @unchecked Sendable {
	var now: Int64 = 1_000_000
	func callAsFunction() -> Int64 { now }
}

final class Box<T>: @unchecked Sendable {
	private let lock = NSLock()
	private var stored: T
	init(_ value: T) { stored = value }
	var value: T {
		get { lock.withLock { stored } }
		set { lock.withLock { stored = newValue } }
	}
}

struct PhoneRig {
	let hub: EventHub
	let broker: PhoneBroker
	let frames = Box<[String]>([])
	static let tools = [PhoneToolDTO(name: "phone_open_app", v: 1), PhoneToolDTO(name: "phone_open_file", v: 1)]

	init(timing: PhoneTiming = PhoneRig.fast, clock: (() -> Int64)? = nil) {
		let hub = EventHub()
		self.hub = hub
		broker = clock.map { PhoneBroker(hub: hub, timing: timing, clock: $0) } ?? PhoneBroker(hub: hub, timing: timing)
	}

	static var fast: PhoneTiming {
		var timing = PhoneTiming()
		timing.acceptMs = 150
		timing.runMs = 400
		timing.fileMs = 400
		timing.confirmMs = 600
		timing.graceMs = 200
		return timing
	}

	@discardableResult
	func connect(device: String = "phone-1", tools: [PhoneToolDTO] = PhoneRig.tools) -> UUID {
		let frames = self.frames
		let token = hub.subscribe(
			after: nil, device: device, replay: { _ in }, live: { _ in },
			direct: { frames.value.append(String(decoding: $0, as: UTF8.self)) })
		broker.hello(PhoneHelloDTO(deviceId: device, appVersion: "0.4", tools: tools))
		return token
	}

	func lastCommand() throws -> PhoneCommandDTO {
		let frame = try #require(frames.value.last)
		#expect(frame.hasPrefix("event: phone.command\n"))
		#expect(!frame.contains("id: "))
		let json = try #require(frame.components(separatedBy: "data: ").last)
		return try RemoteJSON.decoder.decode(PhoneCommandDTO.self, from: Data(json.utf8))
	}

	func waitForCommand() async throws -> PhoneCommandDTO {
		for _ in 0..<100 where frames.value.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
		return try lastCommand()
	}
}

@Suite struct PhoneBrokerTests {
	@Test func aCommandIsAcceptedAndDone() async throws {
		let rig = PhoneRig()
		rig.connect()
		async let outcome = rig.broker.run(
			tool: "phone_open_app", version: 1, args: .object(["name": .string("YouTube")]))
		let command = try await rig.waitForCommand()
		#expect(command.tool == "phone_open_app" && command.args["name"] == .string("YouTube"))
		#expect(rig.broker.report(id: command.id, result: PhoneResultDTO(state: .accepted)))
		let result = JSONValue.object(["message": .string("Opened YouTube."), "locked": .bool(false)])
		#expect(rig.broker.report(id: command.id, result: PhoneResultDTO(state: .done, result: result)))
		#expect(await outcome == PhoneOutcome(text: "Opened YouTube. {\"locked\":false}", isError: false))
		#expect(!rig.broker.report(id: command.id, result: PhoneResultDTO(state: .done)))
	}

	@Test func notificationContentsNeverReachTheLog() async throws {
		let hub = EventHub()
		let lines = Box<[String]>([])
		let broker = PhoneBroker(hub: hub, timing: PhoneRig.fast, log: { lines.value.append($0) })
		let ids = Box<[String]>([])
		let token = hub.subscribe(
			after: nil, device: "phone-1", replay: { _ in }, live: { _ in },
			direct: { frame in
				let json = String(decoding: frame, as: UTF8.self).components(separatedBy: "data: ").last ?? ""
				let command = try? RemoteJSON.decoder.decode(PhoneCommandDTO.self, from: Data(json.utf8))
				if let command { ids.value.append(command.id) }
			})
		defer { hub.unsubscribe(token) }
		let tool = PhoneToolDTO(name: "phone_notifications", v: 1)
		broker.hello(PhoneHelloDTO(deviceId: "phone-1", appVersion: "0.5", tools: [tool]))
		async let outcome = broker.run(tool: tool.name, version: 1, args: .object(["app": .string("WhatsApp")]))
		for _ in 0..<100 where ids.value.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
		let result = JSONValue.object(["message": .string("1 notification."), "notifications": .string("secret plan")])
		#expect(broker.report(id: try #require(ids.value.first), result: PhoneResultDTO(state: .done, result: result)))
		#expect(await outcome.text.contains("secret plan"))
		#expect(!lines.value.isEmpty && !lines.value.joined().contains("secret"))
	}

	@Test func aScreenAndItsPictureArriveButAreNeverLogged() throws {
		let result = JSONValue.object([
			"message": .string("Read the screen."), "screen": .string("app: \"Notes\"\n[1.1] text \"secret plan\""),
			"screenshot": .string("U0VDUkVU"),
		])
		let outcome = PhoneBroker.outcome(PhoneResultDTO(state: .done, result: result))
		#expect(outcome.text == "Read the screen.\napp: \"Notes\"\n[1.1] text \"secret plan\"")
		#expect(outcome.image == "U0VDUkVU" && outcome.logLine == "done")
		let denied = PhoneBroker.outcome(PhoneResultDTO(state: .denied, error: "Declined on the phone"))
		#expect(denied.logLine.contains("Declined") && denied.image == nil)
	}

	@Test func noAcceptanceMeansThePhoneDidNotRespond() async throws {
		let rig = PhoneRig()
		rig.connect()
		let outcome = await rig.broker.run(tool: "phone_open_app", version: 1, args: .object([:]))
		#expect(outcome.isError && outcome.text.contains("didn't respond"))
	}

	@Test func anAcceptedCommandStillHasADeadline() async throws {
		let rig = PhoneRig()
		rig.connect()
		async let outcome = rig.broker.run(tool: "phone_open_app", version: 1, args: .object([:]))
		let command = try await rig.waitForCommand()
		rig.broker.report(id: command.id, result: PhoneResultDTO(state: .accepted))
		let result = await outcome
		#expect(result.isError && result.text.contains("didn't finish in time"))
	}

	@Test func waitingForConfirmationExtendsTheDeadline() async throws {
		let rig = PhoneRig()
		rig.connect()
		async let outcome = rig.broker.run(tool: "phone_open_app", version: 1, args: .object([:]))
		let command = try await rig.waitForCommand()
		rig.broker.report(id: command.id, result: PhoneResultDTO(state: .needsConfirm))
		try await Task.sleep(nanoseconds: 450_000_000)
		rig.broker.report(id: command.id, result: PhoneResultDTO(state: .denied, error: "Gokul said no"))
		#expect(await outcome == PhoneOutcome(text: "Not allowed on the phone: Gokul said no.", isError: true))
	}

	@Test func offlineIsReportedWithoutQueueing() async throws {
		let clock = PhoneClock()
		let rig = PhoneRig(clock: { clock() })
		let never = await rig.broker.run(tool: "phone_open_app", version: 1, args: .object([:]))
		#expect(never.text.contains("hasn't connected"))
		let token = rig.connect()
		rig.hub.unsubscribe(token)
		clock.now += 4 * 60_000
		let outcome = await rig.broker.run(tool: "phone_open_app", version: 1, args: .object([:]))
		#expect(outcome == PhoneOutcome(text: "The phone is offline, last seen 4 minutes ago.", isError: true))
		#expect(rig.frames.value.isEmpty)
	}

	@Test func presenceSurvivesAShortDropAndDeliversOnReconnect() async throws {
		let rig = PhoneRig()
		let changes = Box<[Bool]>([])
		rig.broker.onChange = { changes.value.append($0.isConnected) }
		let token = rig.connect()
		rig.hub.unsubscribe(token)
		#expect(rig.broker.status().isConnected)
		async let outcome = rig.broker.run(tool: "phone_open_app", version: 1, args: .object([:]))
		try await Task.sleep(nanoseconds: 50_000_000)
		#expect(rig.frames.value.isEmpty)
		rig.connect()
		let command = try await rig.waitForCommand()
		rig.broker.report(id: command.id, result: PhoneResultDTO(state: .done))
		#expect(await outcome == PhoneOutcome(text: "Done on the phone.", isError: false))
		#expect(changes.value == [true])
	}

	@Test func presenceEndsAfterTheGracePeriod() async throws {
		let rig = PhoneRig()
		let changes = Box<[Bool]>([])
		rig.broker.onChange = { changes.value.append($0.isConnected) }
		rig.hub.unsubscribe(rig.connect())
		try await Task.sleep(nanoseconds: 400_000_000)
		#expect(!rig.broker.status().isConnected)
		#expect(changes.value == [true, false])
	}

	@Test func onlyToolsThePhoneOffersRun() async throws {
		let rig = PhoneRig()
		rig.connect(tools: [PhoneToolDTO(name: "phone_open_app", v: 1)])
		let outcome = await rig.broker.run(tool: "phone_dial", version: 1, args: .object([:]))
		#expect(outcome.isError && outcome.text.contains("doesn't offer"))
		let stale = await rig.broker.run(tool: "phone_open_app", version: 2, args: .object([:]))
		#expect(stale.isError)
	}

	@Test func commandsAreNeverReplayed() async throws {
		let rig = PhoneRig()
		rig.connect()
		async let outcome = rig.broker.run(tool: "phone_open_app", version: 1, args: .object([:]))
		let command = try await rig.waitForCommand()
		var replayed: [SequencedEvent] = []
		_ = rig.hub.subscribe(after: 0, replay: { replayed = $0 }, live: { _ in })
		#expect(replayed.isEmpty)
		rig.broker.report(id: command.id, result: PhoneResultDTO(state: .failed, error: "No such app"))
		#expect(await outcome == PhoneOutcome(text: "Failed on the phone: No such app.", isError: true))
	}

	@Test func aFileIsOfferedAsAOneTimeLink() async throws {
		let rig = PhoneRig()
		rig.connect()
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("report-\(UUID().uuidString).html")
		try Data("<p>hi</p>".utf8).write(to: file)
		defer { try? FileManager.default.trashItem(at: file, resultingItemURL: nil) }
		async let outcome = rig.broker.run(
			tool: "phone_open_file", version: 1, args: .object(["path": .string(file.path)]))
		let command = try await rig.waitForCommand()
		#expect(command.args["path"] == nil)
		let fileId = try #require(command.args["file"]?["fileId"]?.string)
		#expect(command.args["file"]?["mime"] == .string("text/html"))
		#expect(command.args["file"]?["sha256"]?.string?.count == 64)
		let link = try #require(rig.broker.files.take(id: fileId))
		#expect(link.url.lastPathComponent == file.lastPathComponent)
		#expect(rig.broker.files.take(id: fileId) == nil)
		rig.broker.report(id: command.id, result: PhoneResultDTO(state: .done))
		_ = await outcome
	}

	@Test func theStatusCarriesVersionAndReasonsAndKeepsTheVersionWhileAway() throws {
		let clock = PhoneClock()
		let rig = PhoneRig(clock: { clock() })
		let json = """
			{"deviceId":"phone-1","appVersion":"0.8","phoneApi":1,"tools":[{"name":"phone_open_app","v":1}],"locked":false,
			"overlay":true,"battery":81,"issues":[{"area":"screen","title":"Screen","reason":"Kept off."}]}
			"""
		let token = rig.connect()
		rig.broker.hello(try RemoteJSON.decoder.decode(PhoneHelloDTO.self, from: Data(json.utf8)))
		let linked = rig.broker.status()
		#expect(
			linked.appVersion == "0.8"
				&& linked.issues == [PhoneIssueDTO(area: "screen", title: "Screen", reason: "Kept off.")])
		#expect(linked.lastSeenMs == clock.now)
		#expect(linked.battery == PhoneStatus.Battery(percent: 81, atMs: clock.now))
		rig.hub.unsubscribe(token)
		let left = clock.now
		clock.now += 60_000
		let away = rig.broker.status()
		#expect(!away.isConnected && away.appVersion == "0.8" && away.issues.isEmpty && away.lastSeenMs == left)
	}

	@Test func aMissingFileFailsBeforeReachingThePhone() async throws {
		let rig = PhoneRig()
		rig.connect()
		let outcome = await rig.broker.run(
			tool: "phone_open_file", version: 1, args: .object(["path": .string("/nope/missing.html")]))
		#expect(outcome.isError && outcome.text.contains("no file"))
		#expect(rig.frames.value.isEmpty)
	}

	@Test func fileLinksExpire() throws {
		let clock = PhoneClock()
		let links = PhoneFileLinks(lifetimeMs: 600_000, clock: { clock() })
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("x-\(UUID().uuidString).txt")
		try Data("x".utf8).write(to: file)
		defer { try? FileManager.default.trashItem(at: file, resultingItemURL: nil) }
		let offer = try links.offer(path: file.path)
		clock.now += 600_001
		#expect(links.take(id: offer.fileId) == nil)
	}
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PhoneRouteTests {
	@Test func phoneRoutesNeedTheToken() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		let hello = h.json(PhoneHelloDTO(deviceId: "d", appVersion: "0.4", tools: []))
		#expect(try await h.request("POST", "/phone/hello", body: hello, token: "").0 == 401)
		#expect(try await h.request("POST", "/phone/results/p-1", body: Data("{}".utf8), token: "bad").0 == 401)
		#expect(try await h.request("GET", "/phone/files/f-1", token: "").0 == 401)
		#expect(try await h.request("POST", "/phone/hello", body: hello).0 == 200)
		#expect(try await h.request("POST", "/phone/hello", body: Data("{}".utf8)).0 == 400)
		let late = h.json(PhoneResultDTO(state: .done))
		#expect(try await h.request("POST", "/phone/results/p-404", body: late).0 == 404)
		#expect(try await h.request("GET", "/phone/files/f-404").0 == 404)
	}

	@Test func turningRemoteOffClosesOpenStreams() async throws {
		let h = Harness()
		_ = try await h.request("GET", "/health", token: "")
		var request = URLRequest(url: URL(string: "http://127.0.0.1:\(h.port)/v1/events")!)
		request.setValue("Bearer \(h.token)", forHTTPHeaderField: "Authorization")
		request.timeoutInterval = 5
		let (bytes, _) = try await URLSession.shared.bytes(for: request)
		h.bridge.stop()
		do { for try await _ in bytes.lines {} } catch { #expect((error as? URLError)?.code != .timedOut) }
	}

	@Test func aCommandTravelsOverTheStreamAndAFileDownloadsOnce() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		_ = try await h.request("GET", "/health", token: "")
		var request = URLRequest(url: URL(string: "http://127.0.0.1:\(h.port)/v1/events")!)
		request.setValue("Bearer \(h.token)", forHTTPHeaderField: "Authorization")
		request.setValue("phone-9", forHTTPHeaderField: PhoneAPI.deviceHeader)
		request.timeoutInterval = 5
		let (bytes, _) = try await URLSession.shared.bytes(for: request)
		let tools = [PhoneToolDTO(name: "phone_open_file", v: 1)]
		_ = try await h.request(
			"POST", "/phone/hello", body: h.json(PhoneHelloDTO(deviceId: "phone-9", appVersion: "0.4", tools: tools)))
		#expect(h.bridge.phone.status().isConnected)
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("walk-\(UUID().uuidString).html")
		try Data("<h1>report</h1>".utf8).write(to: file)
		defer { try? FileManager.default.trashItem(at: file, resultingItemURL: nil) }
		let broker = h.bridge.phone
		let run = Task.detached {
			await broker.run(tool: "phone_open_file", version: 1, args: .object(["path": .string(file.path)]))
		}
		var data = ""
		for try await line in bytes.lines where line.hasPrefix("data: ") {
			data = String(line.dropFirst(6))
			break
		}
		let command = try RemoteJSON.decoder.decode(PhoneCommandDTO.self, from: Data(data.utf8))
		let fileId = try #require(command.args["file"]?["fileId"]?.string)
		let (status, body) = try await h.request("GET", "/phone/files/\(fileId)")
		#expect(status == 200 && String(decoding: body, as: UTF8.self) == "<h1>report</h1>")
		#expect(try await h.request("GET", "/phone/files/\(fileId)").0 == 404)
		let done = PhoneResultDTO(state: .done, result: .object(["message": .string("Opened walk.html in Chrome.")]))
		#expect(try await h.request("POST", "/phone/results/\(command.id)", body: h.json(done)).0 == 200)
		#expect(await run.value == PhoneOutcome(text: "Opened walk.html in Chrome.", isError: false))
	}
}
