import Foundation
import Security
import Testing

@testable import RemoteBridge

@Suite struct AuthTests {
	@Test func constantTimeComparesEqualAndUnequal() {
		#expect(ConstantTime.equal("abc", "abc"))
		#expect(!ConstantTime.equal("abc", "abd"))
		#expect(!ConstantTime.equal("abc", "abcd"))
		#expect(!ConstantTime.equal("", "a"))
	}

	@Test func generatedTokensAreLongUniqueAndUrlSafe() {
		let a = TokenVault.generate()
		let b = TokenVault.generate()
		#expect(a != b)
		#expect(a.count == 43)
		#expect(a.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
	}

	private let digests = FileManager.default.temporaryDirectory.appendingPathComponent("digest-\(UUID().uuidString)")

	private final class StubbornStore: TokenStore {
		var read: TokenRead
		var isPromptAnswered = false
		private(set) var prompts = 0
		private(set) var saves = 0
		private let token: String?

		init(_ read: TokenRead, token: String? = nil) {
			self.read = read
			self.token = token
		}

		func read(isInteractive: Bool) -> TokenRead {
			if isInteractive { prompts += 1 }
			if isInteractive, isPromptAnswered, let token { return .found(token) }
			return read
		}

		func save(_ token: String) -> Bool {
			saves += 1
			read = .found(token)
			return true
		}
	}

	@Test func vaultCreatesOnceAndKeepsTheToken() throws {
		let store = MemoryTokenStore()
		let first = try TokenVault(store: store).token().get()
		#expect(try TokenVault(store: store).token().get() == first)
	}

	@Test func regeneratingRevokesTheOldToken() throws {
		let vault = TokenVault(store: MemoryTokenStore(), digestFile: TokenDigestFile(url: digests))
		let old = try vault.token().get()
		#expect(vault.check(header: "Bearer \(old)") == .valid)
		let fresh = try vault.regenerate().get()
		#expect(vault.check(header: "Bearer \(old)") == .invalid)
		#expect(vault.check(header: "Bearer \(fresh)") == .valid)
	}

	@Test func headerMustBeABearerToken() {
		let token = String(repeating: "a", count: 43)
		let vault = TokenVault(store: MemoryTokenStore(token: token))
		#expect(vault.check(header: nil) == .invalid)
		#expect(vault.check(header: token) == .invalid)
		#expect(vault.check(header: "Basic \(token)") == .invalid)
		#expect(vault.check(header: "Bearer \(token)") == .valid)
	}

	@Test func aShortStoredTokenIsReplaced() throws {
		let vault = TokenVault(store: MemoryTokenStore(token: "short"))
		#expect(try vault.token().get().count == 43)
	}

	@Test func aRefusedKeychainNeverReplacesTheToken() {
		let store = StubbornStore(.failed(errSecAuthFailed))
		let vault = TokenVault(store: store)
		#expect(vault.token() == .failure(.keychainRefused(errSecAuthFailed)))
		#expect(vault.check(header: "Bearer \(TokenVault.generate())") == .unavailable)
		#expect(store.saves == 0)
	}

	@Test func aPairedPhoneSurvivesAReinstallWithoutAKeychainPrompt() throws {
		let token = try TokenVault(store: MemoryTokenStore(), digestFile: TokenDigestFile(url: digests)).token().get()
		let store = StubbornStore(.failed(errSecAuthFailed))
		let reinstalled = TokenVault(store: store, digestFile: TokenDigestFile(url: digests))
		#expect(reinstalled.check(header: "Bearer \(token)") == .valid)
		#expect(reinstalled.check(header: "Bearer \(TokenVault.generate())") == .invalid)
		#expect(store.prompts == 0 && store.saves == 0)
	}

	@Test func requestsNeverPromptAndWorkOnceTheKeychainIsAllowed() throws {
		let token = TokenVault.generate()
		let store = StubbornStore(.failed(errSecAuthFailed), token: token)
		let vault = TokenVault(store: store, digestFile: TokenDigestFile(url: digests))
		#expect(vault.check(header: "Bearer \(token)") == .unavailable)
		#expect(store.prompts == 0)
		store.isPromptAnswered = true
		#expect(try vault.token().get() == token)
		#expect(vault.check(header: "Bearer \(token)") == .valid)
	}

	@Test func aVanishedKeychainItemDoesNotSignThePhoneOut() throws {
		let token = try TokenVault(store: MemoryTokenStore(), digestFile: TokenDigestFile(url: digests)).token().get()
		let store = StubbornStore(.missing)
		let vault = TokenVault(store: store, digestFile: TokenDigestFile(url: digests))
		#expect(vault.token() == .failure(.tokenLost))
		#expect(vault.check(header: "Bearer \(token)") == .valid)
		#expect(store.saves == 0)
	}

	@Test func theDigestFileIsPrivateAndHoldsNoToken() throws {
		let token = try TokenVault(store: MemoryTokenStore(), digestFile: TokenDigestFile(url: digests)).token().get()
		let mode = try FileManager.default.attributesOfItem(atPath: digests.path)[.posixPermissions] as? Int
		#expect(mode == 0o600)
		#expect(try !String(contentsOf: digests, encoding: .utf8).contains(token))
	}
}

@Suite struct RateLimiterTests {
	@Test func drainsThenRefillsTheBucket() {
		let limiter = RateLimiter(policy: .init(requestsPerSecond: 1, burst: 2))
		let start = Date()
		#expect(limiter.check(peer: "p", now: start) == .allowed)
		#expect(limiter.check(peer: "p", now: start) == .allowed)
		#expect(limiter.check(peer: "p", now: start) == .tooManyRequests(retryAfter: 1))
		#expect(limiter.check(peer: "p", now: start.addingTimeInterval(1.1)) == .allowed)
	}

	@Test func peersAreIndependent() {
		let limiter = RateLimiter(policy: .init(requestsPerSecond: 1, burst: 1))
		let now = Date()
		#expect(limiter.check(peer: "a", now: now) == .allowed)
		#expect(limiter.check(peer: "b", now: now) == .allowed)
	}

	@Test func fiveFailuresLockOutForFiveMinutes() {
		let limiter = RateLimiter()
		let now = Date()
		for _ in 0..<5 { limiter.recordAuthFailure(peer: "p", now: now) }
		#expect(limiter.check(peer: "p", now: now.addingTimeInterval(10)) == .tooManyRequests(retryAfter: 290))
		#expect(limiter.check(peer: "p", now: now.addingTimeInterval(301)) == .allowed)
	}

	@Test func oldFailuresDoNotAccumulate() {
		let limiter = RateLimiter()
		let now = Date()
		for i in 0..<4 { limiter.recordAuthFailure(peer: "p", now: now.addingTimeInterval(Double(i) * 30)) }
		#expect(limiter.check(peer: "p", now: now.addingTimeInterval(121)) == .allowed)
	}

	@Test func successClearsTheFailures() {
		let limiter = RateLimiter()
		let now = Date()
		for _ in 0..<4 { limiter.recordAuthFailure(peer: "p", now: now) }
		limiter.recordAuthSuccess(peer: "p")
		limiter.recordAuthFailure(peer: "p", now: now)
		#expect(limiter.check(peer: "p", now: now) == .allowed)
	}
}

@Suite struct HTTPParserTests {
	private func parse(_ text: String, maxBody: Int = 1000) -> HTTPParseResult {
		HTTPParser.parse(Data(text.utf8), maxBody: maxBody)
	}

	@Test func parsesAGetWithQuery() {
		guard
			case .request(let request, _) = parse(
				"GET /v1/inbox?unread=true HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer t\r\n\r\n")
		else {
			Issue.record("not parsed")
			return
		}
		#expect(request.method == "GET")
		#expect(request.path == "/v1/inbox")
		#expect(request.query == ["unread": "true"])
		#expect(request.header("authorization") == "Bearer t")
	}

	@Test func waitsForTheWholeBody() {
		#expect(parse("POST /v1/prompts HTTP/1.1\r\nContent-Length: 5\r\n\r\nab") == .incomplete)
		guard case .request(let request, let consumed) = parse("POST /p HTTP/1.1\r\nContent-Length: 2\r\n\r\nab")
		else {
			Issue.record("not parsed")
			return
		}
		#expect(String(decoding: request.body, as: UTF8.self) == "ab")
		#expect(consumed == 41)
	}

	@Test func rejectsOversizeAndChunkedAndGarbage() {
		#expect(parse("POST /p HTTP/1.1\r\nContent-Length: 5000\r\n\r\n") == .failure(status: 413, code: "too_large"))
		#expect(
			parse("POST /p HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")
				== .failure(status: 411, code: "length_required"))
		#expect(parse("nonsense\r\n\r\n") == .failure(status: 400, code: "bad_request"))
		#expect(parse("GET /p HTTP/1.1\r\nBroken header\r\n\r\n") == .failure(status: 400, code: "bad_request"))
		#expect(parse("GET /p HTTP/1.1\r\nContent-Length: -1\r\n\r\n") == .failure(status: 400, code: "bad_request"))
	}

	@Test func headersWithoutTerminatorStayIncompleteUntilTooLarge() {
		#expect(parse("GET /p HTTP/1.1\r\nHost: x") == .incomplete)
		let huge = "GET /p HTTP/1.1\r\n" + String(repeating: "A: b\r\n", count: 4000)
		#expect(parse(huge) == .failure(status: 400, code: "headers_too_large"))
	}

	@Test func decodesPercentEncodedQueryValues() {
		#expect(HTTPParser.splitTarget("/x?a=b%20c&d").1 == ["a": "b c", "d": ""])
	}
}

@Suite struct PeerPolicyTests {
	@Test func allowsOnlyLoopbackAndTailscale() {
		#expect(PeerPolicy.isAllowed(ipv4: [127, 0, 0, 1]))
		#expect(PeerPolicy.isAllowed(ipv4: [100, 64, 0, 1]))
		#expect(PeerPolicy.isAllowed(ipv4: [100, 127, 255, 254]))
		#expect(!PeerPolicy.isAllowed(ipv4: [100, 128, 0, 1]))
		#expect(!PeerPolicy.isAllowed(ipv4: [100, 63, 0, 1]))
		#expect(!PeerPolicy.isAllowed(ipv4: [192, 168, 1, 5]))
		#expect(!PeerPolicy.isAllowed(ipv4: [10, 0, 0, 2]))
		#expect(!PeerPolicy.isAllowed(ipv4: [8, 8, 8, 8]))
	}

	@Test func ipv6AllowsLoopbackTailscaleAndMappedAddresses() {
		let loopback = [UInt8](repeating: 0, count: 15) + [1]
		#expect(PeerPolicy.isAllowed(ipv6: loopback))
		#expect(PeerPolicy.isAllowed(ipv6: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] + [UInt8](repeating: 1, count: 10)))
		#expect(PeerPolicy.isAllowed(ipv6: [UInt8](repeating: 0, count: 10) + [0xff, 0xff, 100, 70, 1, 2]))
		#expect(!PeerPolicy.isAllowed(ipv6: [UInt8](repeating: 0, count: 10) + [0xff, 0xff, 192, 168, 1, 2]))
		#expect(!PeerPolicy.isAllowed(ipv6: [0x20, 0x01] + [UInt8](repeating: 0, count: 14)))
	}
}

@Suite struct PromptTrackerTests {
	@Test func aRetriedClientIdReturnsTheSamePrompt() {
		let tracker = PromptTracker()
		let first = tracker.register(clientId: "c", text: "hi", isVoice: false)
		let again = tracker.register(clientId: "c", text: "hi", isVoice: false)
		#expect(first.isNew && !again.isNew)
		#expect(first.prompt.id == again.prompt.id)
	}

	@Test func repliesAnswerPromptsInOrder() {
		let tracker = PromptTracker()
		let a = tracker.register(clientId: "a", text: "one", isVoice: false).prompt
		let b = tracker.register(clientId: "b", text: "two", isVoice: false).prompt
		#expect(b.status == .queued)
		#expect(tracker.activity(label: "Searching")?.promptId == a.id)
		#expect(tracker.result(text: "first", isError: false, delegated: false)?.promptId == a.id)
		#expect(tracker.prompt(id: b.id)?.status == .working)
		#expect(tracker.result(text: "second", isError: true, delegated: false)?.promptId == b.id)
		#expect(tracker.prompt(id: b.id)?.status == .failed)
		#expect(tracker.result(text: "stray", isError: false, delegated: false) == nil)
		#expect(!tracker.hasPending)
	}

	@Test func aDelegatedReplyIsRecorded() {
		let tracker = PromptTracker()
		let p = tracker.register(clientId: "a", text: "long job", isVoice: false).prompt
		_ = tracker.result(text: "On it.", isError: false, delegated: true)
		#expect(tracker.prompt(id: p.id)?.delegated == true)
		#expect(tracker.prompt(id: p.id)?.status == .done)
	}

	@Test func cancelEndsEveryPendingPrompt() {
		let tracker = PromptTracker()
		let a = tracker.register(clientId: "a", text: "one", isVoice: false).prompt
		_ = tracker.register(clientId: "b", text: "two", isVoice: false)
		#expect(tracker.cancelAll().count == 2)
		#expect(tracker.prompt(id: a.id)?.status == .cancelled)
		#expect(!tracker.hasPending)
	}

	@Test func promptsAnsweredTogetherDontTakeTheNextReply() {
		let tracker = PromptTracker()
		let a = tracker.register(clientId: "a", text: "one", isVoice: true).prompt
		let b = tracker.register(clientId: "b", text: "and two", isVoice: true).prompt
		tracker.markSent(id: a.id)
		tracker.markSent(id: b.id)
		#expect(tracker.result(text: "both", isError: false, delegated: false)?.promptId == a.id)
		let c = tracker.register(clientId: "c", text: "three", isVoice: true).prompt
		#expect(tracker.settle().map(\.promptId) == [b.id])
		#expect(tracker.prompt(id: b.id)?.status == .done)
		#expect(tracker.prompt(id: b.id)?.reply == "")
		#expect(tracker.settle().isEmpty)
		#expect(tracker.result(text: "third", isError: false, delegated: false)?.promptId == c.id)
	}

	@Test func keepsAtMostTheLimit() {
		let tracker = PromptTracker()
		var first: String?
		for i in 0..<(PromptTracker.keepLimit + 20) {
			let p = tracker.register(clientId: "c\(i)", text: "t", isVoice: false).prompt
			if first == nil { first = p.id }
			_ = tracker.result(text: "ok", isError: false, delegated: false)
		}
		#expect(tracker.prompt(id: first!) == nil)
	}
}

@Suite struct AttachmentTests {
	@Test func fileNamesAreMadeSafe() {
		#expect(AttachmentStore.safeName("../../etc/passwd") == "passwd")
		#expect(AttachmentStore.safeName("a%2Fb.png") == "b.png")
		#expect(AttachmentStore.safeName("..") == "attachment")
		#expect(AttachmentStore.safeName(nil) == "attachment")
		#expect(AttachmentStore.safeName("my photo.jpg") == "my photo.jpg")
		#expect(AttachmentStore.safeName(String(repeating: "x", count: 500)).count == 120)
	}

	@Test func savedFilesAreReadableOnlyByIdWithPrivatePermissions() throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("att-\(UUID().uuidString)")
		defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
		let store = AttachmentStore(directory: dir)
		let saved = try store.save(data: Data("hello".utf8), name: "n.txt")
		let urls = try #require(store.files(ids: [saved.id]))
		#expect(try String(contentsOf: urls[0], encoding: .utf8) == "hello")
		let mode = try FileManager.default.attributesOfItem(atPath: urls[0].path)[.posixPermissions] as? Int
		#expect(mode == 0o600)
		#expect(store.files(ids: [saved.id, "nope"]) == nil)
	}
}

@Suite struct EventHubTests {
	@Test func replaysEventsAfterTheLastId() {
		let hub = EventHub(capacity: 3)
		for i in 0..<5 { hub.publish(.status(StatusEventDTO(brain: "ready", runningTasks: i, unread: 0))) }
		var replayed: [Int] = []
		let token = hub.subscribe(after: 3, replay: { replayed = $0.map(\.id) }, live: { _ in })
		hub.unsubscribe(token)
		#expect(replayed == [4, 5])
		var tooOld: [Int] = []
		_ = hub.subscribe(after: 0, replay: { tooOld = $0.map(\.id) }, live: { _ in })
		#expect(tooOld == [3, 4, 5])
	}

	@Test func deliversLiveEventsUntilUnsubscribed() {
		let hub = EventHub()
		var live: [Int] = []
		let token = hub.subscribe(after: nil, replay: { _ in }, live: { live.append($0.id) })
		hub.publish(.status(StatusEventDTO(brain: "ready", runningTasks: 0, unread: 0)))
		hub.unsubscribe(token)
		hub.publish(.status(StatusEventDTO(brain: "ready", runningTasks: 0, unread: 0)))
		#expect(live == [1])
	}

	@Test func framesFollowTheSSEFormat() {
		let frame = SequencedEvent(
			id: 7, event: .promptResult(PromptResultDTO(promptId: "p", text: "hi", isError: false, delegated: false))
		).frame()
		let text = String(decoding: frame, as: UTF8.self)
		#expect(text.hasPrefix("id: 7\nevent: prompt.result\ndata: {"))
		#expect(text.hasSuffix("}\n\n"))
	}
}

@Suite struct ProtocolTests {
	@Test func promptRequestDefaultsOptionalFields() throws {
		let request = try RemoteJSON.decoder.decode(
			PromptRequest.self, from: Data(#"{"clientId":"c","text":"t"}"#.utf8))
		#expect(request == PromptRequest(clientId: "c", text: "t"))
	}

	@Test func taskDetailIsFlatOnTheWire() throws {
		let task = TaskDTO(
			id: "t", name: "n", state: "done", step: "s", question: "", startedAt: 1, activityAt: 2, tokens: 3,
			costUsd: 0.5, isUnread: true)
		let data = try RemoteJSON.encoder.encode(TaskDetailDTO(task: task, result: "R"))
		let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
		#expect(json["id"] as? String == "t")
		#expect(json["result"] as? String == "R")
		#expect(try RemoteJSON.decoder.decode(TaskDetailDTO.self, from: data) == TaskDetailDTO(task: task, result: "R"))
	}

	@Test func pairingURICarriesHostPortTokenAndName() throws {
		let uri = RemotePairing.uri(host: "100.64.1.2", port: 8765, token: "tok-en_1", name: "Gokul's Mac")
		let components = try #require(URLComponents(string: uri))
		let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
		#expect(components.scheme == "bol" && components.host == "pair")
		#expect(items == ["v": "1", "host": "100.64.1.2", "port": "8765", "token": "tok-en_1", "name": "Gokul's Mac"])
		#expect(RemotePairing.qrImage(text: uri) != nil)
	}
}
