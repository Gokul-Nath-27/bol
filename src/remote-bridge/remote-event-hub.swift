import Foundation

public struct SequencedEvent: Equatable {
	public let id: Int
	public let event: RemoteEvent

	func frame() -> Data {
		var text = "id: \(id)\nevent: \(event.name)\ndata: "
		text += String(decoding: event.payload(), as: UTF8.self)
		return Data((text + "\n\n").utf8)
	}
}

public final class EventHub {
	public typealias Subscriber = (SequencedEvent) -> Void

	private let lock = NSLock()
	private let capacity: Int
	private var nextId = 1
	private var buffer: [SequencedEvent] = []
	private var subscribers: [UUID: Subscriber] = [:]

	public init(capacity: Int = RemoteAPI.replayCapacity) { self.capacity = capacity }

	@discardableResult
	public func publish(_ event: RemoteEvent) -> SequencedEvent {
		lock.lock()
		let sequenced = SequencedEvent(id: nextId, event: event)
		nextId += 1
		buffer.append(sequenced)
		if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
		let targets = Array(subscribers.values)
		lock.unlock()
		for deliver in targets { deliver(sequenced) }
		return sequenced
	}

	func subscribe(after lastId: Int?, replay: ([SequencedEvent]) -> Void, live: @escaping Subscriber) -> UUID {
		lock.lock()
		defer { lock.unlock() }
		let token = UUID()
		replay(lastId.map { last in buffer.filter { $0.id > last } } ?? [])
		subscribers[token] = live
		return token
	}

	func unsubscribe(_ token: UUID) {
		lock.lock()
		subscribers[token] = nil
		lock.unlock()
	}

	var latestId: Int {
		lock.lock()
		defer { lock.unlock() }
		return nextId - 1
	}
}
