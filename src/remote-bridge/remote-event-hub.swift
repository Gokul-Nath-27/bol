import Foundation

public struct SequencedEvent: Equatable {
	public let id: Int
	public let event: RemoteEvent

	func frame() -> Data {
		var text = "id: \(id)\nevent: \(event.name)\ndata: "
		text += String(decoding: event.payload(), as: UTF8.self)
		return Data((text + "\n\n").utf8)
	}

	static func directFrame(_ event: RemoteEvent) -> Data {
		Data("event: \(event.name)\ndata: \(String(decoding: event.payload(), as: UTF8.self))\n\n".utf8)
	}
}

public final class EventHub {
	public typealias Subscriber = (SequencedEvent) -> Void

	private struct Subscription {
		let device: String?
		let live: Subscriber
		let direct: (Data) -> Void
	}

	private let lock = NSLock()
	private let capacity: Int
	private var nextId = 1
	private var buffer: [SequencedEvent] = []
	private var subscribers: [UUID: Subscription] = [:]
	var onDeviceStream: ((String, Bool) -> Void)?

	public init(capacity: Int = RemoteAPI.replayCapacity) { self.capacity = capacity }

	@discardableResult
	public func publish(_ event: RemoteEvent) -> SequencedEvent {
		lock.lock()
		let sequenced = SequencedEvent(id: nextId, event: event)
		nextId += 1
		buffer.append(sequenced)
		if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
		let targets = subscribers.values.map(\.live)
		lock.unlock()
		for deliver in targets { deliver(sequenced) }
		return sequenced
	}

	@discardableResult
	func send(_ event: RemoteEvent, toDevice device: String) -> Int {
		lock.lock()
		let targets = subscribers.values.filter { $0.device == device }.map(\.direct)
		lock.unlock()
		let frame = SequencedEvent.directFrame(event)
		for deliver in targets { deliver(frame) }
		return targets.count
	}

	func subscribe(
		after lastId: Int?, device: String? = nil, replay: ([SequencedEvent]) -> Void,
		live: @escaping Subscriber, direct: @escaping (Data) -> Void = { _ in }
	) -> UUID {
		lock.lock()
		let token = UUID()
		replay(lastId.map { last in buffer.filter { $0.id > last } } ?? [])
		let isFirst = device.map { d in !subscribers.values.contains { $0.device == d } } ?? false
		subscribers[token] = Subscription(device: device, live: live, direct: direct)
		let notify = onDeviceStream
		lock.unlock()
		if isFirst, let device { notify?(device, true) }
		return token
	}

	func unsubscribe(_ token: UUID) {
		lock.lock()
		let device = subscribers.removeValue(forKey: token)?.device
		let isLast = device.map { d in !subscribers.values.contains { $0.device == d } } ?? false
		let notify = onDeviceStream
		lock.unlock()
		if isLast, let device { notify?(device, false) }
	}

	func hasStream(device: String) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		return subscribers.values.contains { $0.device == device }
	}

	var latestId: Int {
		lock.lock()
		defer { lock.unlock() }
		return nextId - 1
	}
}
