import Foundation
import Network

public enum PeerPolicy {
	public static func isAllowed(ipv4 b: [UInt8]) -> Bool {
		guard b.count == 4 else { return false }
		return b[0] == 127 || (b[0] == 100 && (64...127).contains(b[1]))
	}

	public static func isAllowed(ipv6 b: [UInt8]) -> Bool {
		guard b.count == 16 else { return false }
		if b == [UInt8](repeating: 0, count: 15) + [1] { return true }
		if b.prefix(6) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] { return true }
		if b.prefix(10).allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {
			return isAllowed(ipv4: Array(b.suffix(4)))
		}
		return false
	}

	static func isAllowed(host: NWEndpoint.Host) -> Bool {
		switch host {
		case .ipv4(let address): return isAllowed(ipv4: Array(address.rawValue))
		case .ipv6(let address): return isAllowed(ipv6: Array(address.rawValue))
		default: return false
		}
	}
}

public enum LocalAddresses {
	public static func tailscaleIPv4() -> String? {
		var list: UnsafeMutablePointer<ifaddrs>?
		guard getifaddrs(&list) == 0, let first = list else { return nil }
		defer { freeifaddrs(list) }
		for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
			let entry = pointer.pointee
			guard let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
				Int32(entry.ifa_flags) & IFF_UP != 0
			else { continue }
			let raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
			let bytes = withUnsafeBytes(of: raw) { Array($0) }
			if bytes[0] == 100, (64...127).contains(bytes[1]) { return bytes.map(String.init).joined(separator: ".") }
		}
		return nil
	}
}

final class HTTPServer {
	struct Binding: Equatable {
		let host: String
		let port: UInt16
	}

	private let router: RemoteRouter
	private let hub: EventHub
	private let log: (String) -> Void
	private let queue = DispatchQueue(label: "bol.remote.server")
	private var listeners: [String: NWListener] = [:]
	private var connections: [ObjectIdentifier: ConnectionHandler] = [:]
	private let maxConnections = 32

	init(router: RemoteRouter, hub: EventHub, log: @escaping (String) -> Void) {
		self.router = router
		self.hub = hub
		self.log = log
	}

	func bind(hosts: [String], port: UInt16, onFailure: @escaping (String, String) -> Void) {
		queue.sync {
			for host in hosts where listeners[host] == nil {
				guard let nwPort = NWEndpoint.Port(rawValue: port), let ip = IPv4Address(host) else { continue }
				let parameters = NWParameters.tcp
				parameters.allowLocalEndpointReuse = true
				parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: nwPort)
				guard let listener = try? NWListener(using: parameters) else {
					onFailure(host, "listener could not be created")
					continue
				}
				listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
				listener.stateUpdateHandler = { [weak self] state in
					switch state {
					case .failed(let error):
						self?.log("remote: listener \(host):\(port) failed: \(error)")
						self?.queue.async { self?.listeners[host] = nil }
						onFailure(host, "\(error)")
					case .ready: self?.log("remote: listening on \(host):\(port)")
					default: break
					}
				}
				listeners[host] = listener
				listener.start(queue: queue)
			}
		}
	}

	func unbind(host: String) {
		queue.sync {
			listeners[host]?.cancel()
			listeners[host] = nil
		}
	}

	func stop() {
		queue.sync {
			for listener in listeners.values { listener.cancel() }
			listeners = [:]
			for connection in Array(connections.values) { connection.close() }
		}
	}

	var boundHosts: [String] { queue.sync { Array(listeners.keys).sorted() } }

	private func accept(_ connection: NWConnection) {
		guard connections.count < maxConnections else {
			connection.cancel()
			return
		}
		if case .hostPort(let host, _) = connection.endpoint, !PeerPolicy.isAllowed(host: host) {
			log("remote: rejected a connection from outside loopback and Tailscale")
			connection.cancel()
			return
		}
		let handler = ConnectionHandler(connection: connection, queue: queue, router: router, hub: hub) {
			[weak self] id in
			self?.connections[id] = nil
		}
		connections[ObjectIdentifier(handler)] = handler
		handler.start()
	}
}

private final class ConnectionHandler {
	private let connection: NWConnection
	private let queue: DispatchQueue
	private let router: RemoteRouter
	private let hub: EventHub
	private let onClose: (ObjectIdentifier) -> Void
	private var buffer = Data()
	private var subscription: UUID?
	private var keepAlive: DispatchSourceTimer?
	private var headerTimeout: DispatchWorkItem?
	private var isClosed = false
	private var served = 0
	private static let idleSeconds: Double = 15
	private static let maxRequestsPerConnection = 200
	private var pumpTask: Task<Void, Never>?
	private var keepSelf: ConnectionHandler?
	private let peer: String

	init(
		connection: NWConnection, queue: DispatchQueue, router: RemoteRouter, hub: EventHub,
		onClose: @escaping (ObjectIdentifier) -> Void
	) {
		self.connection = connection
		self.queue = queue
		self.router = router
		self.hub = hub
		self.onClose = onClose
		if case .hostPort(let host, _) = connection.endpoint {
			peer = "\(host)".components(separatedBy: "%").first ?? "unknown"
		} else {
			peer = "unknown"
		}
	}

	func start() {
		keepSelf = self
		connection.stateUpdateHandler = { [weak self] state in
			switch state {
			case .failed, .cancelled: self?.close()
			default: break
			}
		}
		connection.start(queue: queue)
		armIdleTimeout()
		receive()
	}

	private func armIdleTimeout() {
		headerTimeout?.cancel()
		let timeout = DispatchWorkItem { [weak self] in self?.close() }
		headerTimeout = timeout
		queue.asyncAfter(deadline: .now() + Self.idleSeconds, execute: timeout)
	}

	private func receive() {
		connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
			[weak self] data, _, isComplete, error in
			guard let self, !self.isClosed else { return }
			if let data { self.buffer.append(data) }
			if error != nil || (isComplete && data == nil) { return self.close() }
			self.parseBuffered()
		}
	}

	private func parseBuffered() {
		switch HTTPParser.parse(buffer) {
		case .incomplete: receive()
		case .failure(let status, let code):
			finish(.error(status, code: code, message: "Bad request."), keepAlive: false)
		case .request(let request, let consumed):
			headerTimeout?.cancel()
			buffer = Data(buffer.dropFirst(consumed))
			let keepAlive =
				request.header("Connection")?.lowercased() != "close" && served < Self.maxRequestsPerConnection
			served += 1
			Task { [peer = self.peer] in
				let outcome = await self.router.handle(request, peer: peer)
				self.queue.async { self.deliver(outcome, keepAlive: keepAlive) }
			}
		}
	}

	private func deliver(_ outcome: RouteOutcome, keepAlive: Bool) {
		guard !isClosed else { return }
		switch outcome {
		case .response(let response): finish(response, keepAlive: keepAlive)
		case .events(let last, let device): stream(after: last, device: device)
		case .stream(let streamed): pump(streamed)
		}
	}

	private func pump(_ streamed: StreamedResponse) {
		write(HTTPResponse.rawStreamHead(headers: streamed.headers))
		if !streamed.first.isEmpty { write(streamed.first) }
		watchForDisconnect()
		pumpTask = Task { [weak self] in
			do {
				while let chunk = try await streamed.rest.next() {
					guard let self else { return }
					guard await self.send(chunk) else { return }
				}
			} catch {}
			self?.queue.async { self?.finishStream() }
		}
	}

	private func send(_ data: Data) async -> Bool {
		await withCheckedContinuation { continuation in
			queue.async {
				guard !self.isClosed else { return continuation.resume(returning: false) }
				self.connection.send(
					content: data,
					completion: .contentProcessed { error in continuation.resume(returning: error == nil) })
			}
		}
	}

	private func finishStream() {
		guard !isClosed else { return }
		connection.send(
			content: nil, contentContext: .finalMessage, isComplete: true,
			completion: .contentProcessed { [weak self] _ in self?.close() })
	}

	private func finish(_ response: HTTPResponse, keepAlive: Bool) {
		connection.send(
			content: response.serialized(keepAlive: keepAlive),
			completion: .contentProcessed { [weak self] error in
				guard let self else { return }
				guard keepAlive, error == nil, !self.isClosed else { return self.close() }
				self.armIdleTimeout()
				self.parseBuffered()
			})
	}

	private func stream(after last: Int?, device: String?) {
		connection.send(content: HTTPResponse.streamHead(), completion: .contentProcessed { _ in })
		subscription = hub.subscribe(
			after: last, device: device,
			replay: { events in
				self.write(Data(": connected\n\n".utf8))
				for event in events { self.write(event.frame()) }
			},
			live: { [weak self] event in self?.queue.async { self?.write(event.frame()) } },
			direct: { [weak self] frame in self?.queue.async { self?.write(frame) } })
		let timer = DispatchSource.makeTimerSource(queue: queue)
		timer.schedule(deadline: .now() + 15, repeating: 15)
		timer.setEventHandler { [weak self] in self?.write(Data(": ping\n\n".utf8)) }
		timer.resume()
		keepAlive = timer
		watchForDisconnect()
	}

	private func watchForDisconnect() {
		connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
			guard let self, !self.isClosed else { return }
			if isComplete || error != nil { self.close() } else { self.watchForDisconnect() }
		}
	}

	private func write(_ data: Data) {
		guard !isClosed else { return }
		connection.send(
			content: data,
			completion: .contentProcessed { [weak self] error in
				if error != nil { self?.close() }
			})
	}

	func close() {
		guard !isClosed else { return }
		isClosed = true
		if let subscription { hub.unsubscribe(subscription) }
		pumpTask?.cancel()
		keepAlive?.cancel()
		headerTimeout?.cancel()
		connection.cancel()
		onClose(ObjectIdentifier(self))
		keepSelf = nil
	}
}
