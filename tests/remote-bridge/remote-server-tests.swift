import Foundation
import Network
import Security
import Testing

@testable import RemoteBridge

@MainActor
final class RecordingBackend: RemoteBackend {
	var sent: [(String, [URL])] = []
	var interrupted = false
	var stopped: [String] = []
	var messages: [(String, String)] = []
	var dismissed: [String] = []
	let task = TaskDTO(
		id: "t1", name: "Icon", state: "running", step: "Drawing", question: "", startedAt: 1, activityAt: 2, tokens: 3,
		costUsd: 0.1, isUnread: false)

	func status() -> StatusDTO { StatusDTO(version: "test", brain: "ready", runningTasks: 1, unread: 2) }
	func send(text: String, files: [URL]) { sent.append((text, files)) }
	func interrupt() { interrupted = true }
	func tasks() -> [TaskDTO] { [task] }
	func task(id: String) -> TaskDetailDTO? { id == "t1" ? TaskDetailDTO(task: task, result: "done") : nil }
	func stop(taskId: String) -> Bool {
		stopped.append(taskId)
		return taskId == "t1"
	}
	func message(taskId: String, text: String) -> Bool {
		messages.append((taskId, text))
		return taskId == "t1"
	}
	func inbox(unreadOnly: Bool) -> [InboxItemDTO] {
		[
			InboxItemDTO(
				id: "i1", taskId: "t1", name: "Icon", text: "Done", isError: false, state: "unread", createdAt: 5)
		]
	}
	func dismiss(inboxId: String) -> Bool {
		dismissed.append(inboxId)
		return inboxId == "i1"
	}
}

@MainActor
struct Harness {
	let backend = RecordingBackend()
	let bridge: RemoteBridge
	let token = TokenVault.generate()
	let port = UInt16.random(in: 20000..<40000)
	let uploads = FileManager.default.temporaryDirectory.appendingPathComponent("up-\(UUID().uuidString)")

	init(voice: RemoteVoice? = nil, store: TokenStore? = nil) {
		bridge = RemoteBridge(
			backend: backend, vault: TokenVault(store: store ?? MemoryTokenStore(token: token)),
			uploadsDirectory: uploads,
			voice: voice, log: { _ in })
		bridge.start(port: port)
	}

	func request(
		_ method: String, _ path: String, body: Data? = nil, token: String? = nil, headers: [String: String] = [:]
	) async throws -> (Int, Data) {
		var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1\(path)")!)
		request.httpMethod = method
		request.timeoutInterval = 10
		request.httpBody = body
		request.setValue("Bearer \(token ?? self.token)", forHTTPHeaderField: "Authorization")
		if token == "" { request.setValue(nil, forHTTPHeaderField: "Authorization") }
		for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
		for attempt in 0..<20 {
			do {
				let (data, response) = try await URLSession.shared.data(for: request)
				return ((response as! HTTPURLResponse).statusCode, data)
			} catch {
				if attempt == 19 { throw error }
				try await Task.sleep(nanoseconds: 50_000_000)
			}
		}
		throw URLError(.cannotConnectToHost)
	}

	func json(_ value: some Encodable) -> Data { try! RemoteJSON.encoder.encode(value) }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct ServerTests {
	@Test func healthNeedsNoTokenAndNothingElseDoesNot() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		#expect(try await h.request("GET", "/health", token: "").0 == 200)
		#expect(try await h.request("GET", "/status", token: "").0 == 401)
		#expect(try await h.request("GET", "/status", token: "wrong").0 == 401)
		#expect(try await h.request("GET", "/status").0 == 200)
	}

	@Test func anUnreadableKeychainAsksThePhoneToRetryInsteadOfRejectingIt() async throws {
		final class Refusing: TokenStore {
			func read(isInteractive: Bool) -> TokenRead { .failed(errSecAuthFailed) }
			func save(_ token: String) -> Bool { false }
		}
		let h = Harness(store: Refusing())
		defer { h.bridge.stop() }
		for _ in 0..<8 { #expect(try await h.request("GET", "/status").0 == 503) }
	}

	@Test func listensOnLoopbackOnly_whenTailscaleIsAbsent() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		_ = try await h.request("GET", "/health", token: "")
		let hosts = h.bridge.status().hosts
		#expect(hosts.contains("127.0.0.1"))
		#expect(!hosts.contains("0.0.0.0"))
		#expect(hosts.allSatisfy { $0 == "127.0.0.1" || $0.hasPrefix("100.") })
	}

	@Test func aPromptReachesTheBackendOnceAndRepliesStreamBack() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		let body = h.json(PromptRequest(clientId: "c1", text: "  hello  ", isVoice: true))
		let (status, data) = try await h.request("POST", "/prompts", body: body)
		#expect(status == 202)
		let accepted = try RemoteJSON.decoder.decode(PromptAcceptedDTO.self, from: data)
		_ = try await h.request("POST", "/prompts", body: body)
		#expect(h.backend.sent.count == 1)
		#expect(h.backend.sent[0].0 == "hello")
		#expect(h.bridge.hasPendingPrompt)
		h.bridge.publishActivity(label: "Searching")
		#expect(h.bridge.publishReply(text: "Hi!", isError: false, delegated: false))
		let (_, polled) = try await h.request("GET", "/prompts/\(accepted.promptId)")
		let prompt = try RemoteJSON.decoder.decode(PromptDTO.self, from: polled)
		#expect(prompt.status == .done && prompt.reply == "Hi!" && prompt.isVoice)
	}

	@Test func rejectsBadPromptBodies() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		#expect(try await h.request("POST", "/prompts", body: Data("nope".utf8)).0 == 400)
		#expect(
			try await h.request("POST", "/prompts", body: h.json(PromptRequest(clientId: "c", text: "   "))).0 == 400)
		let unknown = PromptRequest(clientId: "c", text: "x", attachmentIds: ["missing"])
		#expect(try await h.request("POST", "/prompts", body: h.json(unknown)).0 == 400)
		#expect(h.backend.sent.isEmpty)
	}

	@Test func anUploadBecomesAFileTheBackendReceives() async throws {
		let h = Harness()
		defer {
			h.bridge.stop()
			try? FileManager.default.trashItem(at: h.uploads, resultingItemURL: nil)
		}
		let (status, data) = try await h.request(
			"POST", "/attachments", body: Data("pic".utf8), headers: ["X-Filename": "../a b.png"])
		#expect(status == 200)
		let saved = try RemoteJSON.decoder.decode(AttachmentDTO.self, from: data)
		#expect(saved.name == "a b.png" && saved.bytes == 3)
		let prompt = PromptRequest(clientId: "c", text: "look", attachmentIds: [saved.id])
		#expect(try await h.request("POST", "/prompts", body: h.json(prompt)).0 == 202)
		let files = h.backend.sent[0].1
		#expect(files.count == 1 && files[0].lastPathComponent == "a b.png")
		#expect(try String(contentsOf: files[0], encoding: .utf8) == "pic")
	}

	@Test func anOversizeUploadIsRefused() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		_ = try await h.request("GET", "/health", token: "")
		// Headers only: the server answers from Content-Length, and URLSession can stall when it does so mid-upload.
		let head =
			"POST /v1/attachments HTTP/1.1\r\nAuthorization: Bearer \(h.token)\r\n"
			+ "Content-Length: \(RemoteAPI.maxUploadBytes + 1)\r\n\r\n"
		#expect(try await rawReply(port: h.port, sending: head).hasPrefix("HTTP/1.1 413 "))
	}

	@Test func taskAndInboxRoutesCallTheBackend() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		#expect(try await h.request("GET", "/tasks").0 == 200)
		#expect(try await h.request("GET", "/tasks/t1").0 == 200)
		#expect(try await h.request("GET", "/tasks/zzz").0 == 404)
		#expect(try await h.request("POST", "/tasks/t1/stop").0 == 200)
		#expect(try await h.request("POST", "/tasks/zzz/stop").0 == 404)
		let reply = h.json(TextBodyForTest(text: " yes "))
		#expect(try await h.request("POST", "/tasks/t1/messages", body: reply).0 == 200)
		#expect(try await h.request("POST", "/tasks/t1/messages", body: h.json(TextBodyForTest(text: " "))).0 == 400)
		#expect(try await h.request("GET", "/inbox?unread=true").0 == 200)
		#expect(try await h.request("POST", "/inbox/i1/dismiss").0 == 200)
		#expect(try await h.request("POST", "/inbox/x/dismiss").0 == 404)
		#expect(try await h.request("POST", "/interrupt").0 == 200)
		#expect(h.backend.stopped == ["t1", "zzz"])
		#expect(h.backend.messages.map(\.1) == ["yes"])
		#expect(h.backend.dismissed == ["i1", "x"])
		#expect(h.backend.interrupted)
	}

	@Test func wrongMethodsAndUnknownPaths() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		#expect(try await h.request("DELETE", "/tasks").0 == 405)
		#expect(try await h.request("GET", "/nothing").0 == 404)
	}

	@Test func repeatedBadTokensAreLockedOut() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		var codes: [Int] = []
		for _ in 0..<6 { codes.append(try await h.request("GET", "/status", token: "bad").0) }
		#expect(codes == [401, 401, 401, 401, 401, 429])
		#expect(try await h.request("GET", "/status").0 == 429)
	}

	@Test func theEventStreamReplaysAndDeliversLiveEvents() async throws {
		let h = Harness()
		defer { h.bridge.stop() }
		_ = try await h.request("GET", "/health", token: "")
		h.bridge.publishTask(h.backend.task)
		var request = URLRequest(url: URL(string: "http://127.0.0.1:\(h.port)/v1/events")!)
		request.setValue("Bearer \(h.token)", forHTTPHeaderField: "Authorization")
		request.setValue("0", forHTTPHeaderField: "Last-Event-ID")
		request.timeoutInterval = 5
		let (bytes, response) = try await URLSession.shared.bytes(for: request)
		#expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "text/event-stream")
		Task { @MainActor in
			try? await Task.sleep(nanoseconds: 300_000_000)
			h.bridge.publishInbox(
				InboxItemDTO(id: "i9", taskId: nil, name: "n", text: "t", isError: false, state: "unread", createdAt: 1)
			)
		}
		var names: [String] = []
		for try await line in bytes.lines {
			if line.hasPrefix("event: ") { names.append(String(line.dropFirst(7))) }
			if names.count == 2 { break }
		}
		#expect(names == ["task", "inbox"])
	}
}

private func rawReply(port: UInt16, sending text: String) async throws -> String {
	let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
	defer { connection.cancel() }
	connection.start(queue: .global())
	connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
	return try await withCheckedThrowingContinuation { done in
		connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
			if let data {
				done.resume(returning: String(decoding: data, as: UTF8.self))
			} else {
				done.resume(throwing: error ?? .posix(.ECONNRESET))
			}
		}
	}
}

struct TextBodyForTest: Encodable { let text: String }
