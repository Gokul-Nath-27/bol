import Foundation

struct StreamedResponse {
	var headers: [String: String]
	var first: Data
	var rest: ByteStream
}

enum RouteOutcome {
	case response(HTTPResponse)
	case events(lastEventId: Int?, device: String?)
	case stream(StreamedResponse)
}

final class RemoteRouter {
	private let vault: TokenVault
	private let limiter: RateLimiter
	private let backend: RemoteBackend
	private let prompts: PromptTracker
	private let attachments: AttachmentStore
	private let hub: EventHub
	private let voice: RemoteVoice?
	private let phone: PhoneBroker
	private let log: (String) -> Void
	private let transcriptions = TranscriptionSessions()

	init(
		vault: TokenVault, limiter: RateLimiter, backend: RemoteBackend, prompts: PromptTracker,
		attachments: AttachmentStore, hub: EventHub, phone: PhoneBroker, voice: RemoteVoice? = nil,
		log: @escaping (String) -> Void = { _ in }
	) {
		self.log = log
		self.voice = voice
		self.phone = phone
		self.vault = vault
		self.limiter = limiter
		self.backend = backend
		self.prompts = prompts
		self.attachments = attachments
		self.hub = hub
	}

	func handle(_ request: HTTPRequest, peer: String) async -> RouteOutcome {
		if case .tooManyRequests(let retry) = limiter.check(peer: peer) {
			return .response(
				.error(429, code: "rate_limited", message: "Slow down.", headers: ["Retry-After": String(retry)]))
		}
		let prefix = RemoteAPI.prefix
		guard request.path.hasPrefix(prefix + "/") else {
			return .response(.error(404, code: "not_found", message: "Unknown path."))
		}
		let parts = request.path.dropFirst(prefix.count + 1).split(separator: "/", omittingEmptySubsequences: false)
			.map(String.init)
		if request.method == "GET", parts == ["health"] {
			return .response(.json(OkDTO(ok: true, api: RemoteAPI.version)))
		}
		switch vault.check(header: request.header("Authorization")) {
		case .valid: break
		case .invalid:
			limiter.recordAuthFailure(peer: peer)
			log("remote: turned away \(peer): missing or wrong token")
			return .response(.error(401, code: "unauthorized", message: "Missing or wrong token."))
		case .unavailable:
			return .response(
				.error(503, code: "token_unavailable", message: "The Mac can't read its pairing token right now."))
		}
		limiter.recordAuthSuccess(peer: peer)
		return await route(request, parts: parts)
	}

	private func route(_ request: HTTPRequest, parts: [String]) async -> RouteOutcome {
		let id = parts.count > 1 ? parts[1] : ""
		switch (request.method, parts.first ?? "", parts.count, parts.last ?? "") {
		case ("GET", "status", 1, _):
			return await respond { .json(self.backend.status()) }
		case ("POST", "prompts", 1, _):
			return await submitPrompt(request)
		case ("GET", "prompts", 2, _):
			guard let prompt = prompts.prompt(id: id) else { return notFound() }
			return .response(.json(prompt))
		case ("POST", "interrupt", 1, _):
			return await respond {
				self.backend.interrupt()
				for cancelled in self.prompts.cancelAll() { self.hub.publish(.promptResult(cancelled)) }
				return .json(OkDTO())
			}
		case ("POST", "attachments", 1, _):
			return upload(request)
		case ("GET", "tasks", 1, _):
			return await respond { .json(self.backend.tasks()) }
		case ("GET", "tasks", 2, _):
			return await respond { self.backend.task(id: id).map { .json($0) } ?? self.notFoundResponse() }
		case ("POST", "tasks", 3, "stop"):
			return await respond { self.backend.stop(taskId: id) ? .json(OkDTO()) : self.notFoundResponse() }
		case ("POST", "tasks", 3, "messages"):
			guard let body = decode(TextBody.self, from: request), !body.text.trimmed.isEmpty else {
				return badRequest()
			}
			return await respond {
				self.backend.message(taskId: id, text: body.text.trimmed) ? .json(OkDTO()) : self.notFoundResponse()
			}
		case ("GET", "inbox", 1, _):
			let unreadOnly = request.query["unread"] == "true"
			return await respond { .json(self.backend.inbox(unreadOnly: unreadOnly)) }
		case ("POST", "inbox", 3, "dismiss"):
			return await respond { self.backend.dismiss(inboxId: id) ? .json(OkDTO()) : self.notFoundResponse() }
		case ("GET", "events", 1, _):
			let last =
				request.header("Last-Event-ID").flatMap { Int($0) } ?? request.query["lastEventId"].flatMap { Int($0) }
			let device = request.header(PhoneAPI.deviceHeader) ?? request.query["deviceId"]
			return .events(lastEventId: last, device: device.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) })
		case (_, "voice", _, _):
			return await routeVoice(request, parts: Array(parts.dropFirst()))
		case (_, "phone", _, _):
			return routePhone(request, parts: Array(parts.dropFirst()))
		default:
			let known = [
				"status", "prompts", "interrupt", "attachments", "tasks", "inbox", "events", "health", "phone",
			]
			if let first = parts.first, known.contains(first) {
				return .response(.error(405, code: "method_not_allowed", message: "Wrong method for this path."))
			}
			return notFound()
		}
	}

	private func submitPrompt(_ request: HTTPRequest) async -> RouteOutcome {
		guard let body = decode(PromptRequest.self, from: request) else { return badRequest() }
		let text = body.text.trimmed
		guard !body.clientId.isEmpty, body.clientId.count <= 64, text.count <= RemoteAPI.maxPromptCharacters,
			!text.isEmpty || !body.attachmentIds.isEmpty
		else { return badRequest() }
		guard let files = attachments.files(ids: body.attachmentIds) else {
			return .response(.error(400, code: "unknown_attachment", message: "An attachment id is unknown."))
		}
		let registered = prompts.register(clientId: body.clientId, text: text, isVoice: body.isVoice)
		if registered.isNew {
			await MainActor.run {
				backend.send(text: text, files: files)
				prompts.markSent(id: registered.prompt.id)
			}
		}
		return .response(.json(PromptAcceptedDTO(promptId: registered.prompt.id), status: 202))
	}

	private func upload(_ request: HTTPRequest) -> RouteOutcome {
		guard !request.body.isEmpty else { return badRequest() }
		do {
			let saved = try attachments.save(data: request.body, name: request.header("X-Filename"))
			return .response(.json(saved))
		} catch {
			return .response(.error(503, code: "storage_failed", message: "Couldn't save the upload."))
		}
	}

	private func routeVoice(_ request: HTTPRequest, parts: [String]) async -> RouteOutcome {
		guard let voice else {
			return .response(.error(503, code: "voice_unavailable", message: "This Mac has no remote voice."))
		}
		let id = parts.count > 1 ? parts[1] : ""
		switch (request.method, parts.first ?? "", parts.count, parts.last ?? "") {
		case ("GET", _, 0, _):
			return await respond { .json(voice.info()) }
		case ("POST", "transcriptions", 1, _):
			let started: Result<RemoteTranscriber, RemoteVoiceError> = await MainActor.run {
				do { return .success(try voice.startTranscription()) } catch {
					return .failure(error as? RemoteVoiceError ?? Self.voiceFailure(error))
				}
			}
			switch started {
			case .failure(let error): return voiceError(error)
			case .success(let transcriber):
				guard let id = transcriptions.add(transcriber) else {
					transcriber.cancel()
					return .response(.error(429, code: "too_many_sessions", message: "Too many open transcriptions."))
				}
				if !request.body.isEmpty { transcriber.append(pcm: request.body) }
				return .response(.json(TranscriptionDTO(id: id, text: "", isFinal: false), status: 201))
			}
		case ("POST", "transcriptions", 3, "audio"):
			guard let transcriber = transcriptions.get(id) else { return notFound() }
			if !request.body.isEmpty { transcriber.append(pcm: request.body) }
			return .response(.json(TranscriptionDTO(id: id, text: transcriber.latestText, isFinal: false)))
		case ("POST", "transcriptions", 3, "finish"):
			guard let transcriber = transcriptions.remove(id) else { return notFound() }
			if !request.body.isEmpty { transcriber.append(pcm: request.body) }
			do {
				let text = try await transcriber.finish()
				return .response(.json(TranscriptionDTO(id: id, text: text, isFinal: true)))
			} catch {
				return voiceError(error as? RemoteVoiceError ?? Self.voiceFailure(error))
			}
		case ("POST", "transcriptions", 3, "cancel"):
			transcriptions.remove(id)?.cancel()
			return .response(.json(OkDTO()))
		case ("POST", "speech", 1, _):
			guard let body = decode(SpeechRequest.self, from: request),
				!body.text.trimmed.isEmpty, body.text.count <= RemoteVoiceAPI.maxSpeechCharacters
			else { return badRequest() }
			let info = await MainActor.run { voice.info() }
			let stream = ByteStream(await MainActor.run { voice.synthesize(text: body.text) })
			do {
				guard let first = try await stream.next() else {
					return voiceError(RemoteVoiceError(code: "no_audio", message: "Nothing to say."))
				}
				let headers = [
					"Content-Type": "audio/L16;rate=\(RemoteVoiceAPI.outputSampleRate);channels=1",
					"X-Voice-Provider": info.textToSpeech.provider,
				]
				return .stream(StreamedResponse(headers: headers, first: first, rest: stream))
			} catch {
				return voiceError(error as? RemoteVoiceError ?? Self.voiceFailure(error))
			}
		default:
			return .response(.error(404, code: "not_found", message: "Unknown voice path."))
		}
	}

	private func routePhone(_ request: HTTPRequest, parts: [String]) -> RouteOutcome {
		let id = parts.count > 1 ? parts[1] : ""
		switch (request.method, parts.first ?? "", parts.count) {
		case ("POST", "hello", 1):
			guard let hello = decode(PhoneHelloDTO.self, from: request), !hello.deviceId.isEmpty,
				hello.deviceId.count <= 64, hello.tools.count <= 100, (hello.issues?.count ?? 0) <= 20
			else { return badRequest() }
			phone.hello(hello)
			return .response(.json(OkDTO(ok: true, api: RemoteAPI.version)))
		case ("POST", "results", 2):
			guard let result = decode(PhoneResultDTO.self, from: request) else { return badRequest() }
			return phone.report(id: id, result: result) ? .response(.json(OkDTO())) : notFound()
		case ("GET", "files", 2):
			guard let link = phone.files.take(id: id), let stream = try? PhoneFileLinks.chunks(of: link.url) else {
				return notFound()
			}
			let headers = [
				"Content-Type": link.offer.mime, "Content-Length": String(link.offer.bytes),
				"X-Filename": link.offer.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file",
				"X-Sha256": link.offer.sha256,
			]
			return .stream(StreamedResponse(headers: headers, first: Data(), rest: ByteStream(stream)))
		default:
			return .response(.error(404, code: "not_found", message: "Unknown phone path."))
		}
	}

	private static func voiceFailure(_ error: Error) -> RemoteVoiceError {
		RemoteVoiceError(code: "voice_failed", message: "\(error)")
	}

	private func voiceError(_ error: RemoteVoiceError) -> RouteOutcome {
		.response(.error(503, code: error.code, message: error.message))
	}

	private func respond(_ work: @escaping @MainActor () -> HTTPResponse) async -> RouteOutcome {
		.response(await MainActor.run { work() })
	}

	private func decode<T: Decodable>(_ type: T.Type, from request: HTTPRequest) -> T? {
		try? RemoteJSON.decoder.decode(type, from: request.body)
	}

	private func notFound() -> RouteOutcome { .response(notFoundResponse()) }
	private func notFoundResponse() -> HTTPResponse { .error(404, code: "not_found", message: "Not found.") }
	private func badRequest() -> RouteOutcome {
		.response(.error(400, code: "bad_request", message: "The request body is invalid."))
	}
}

extension String {
	fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
