import Foundation

/// The inbox on disk: ~/.bol/inbox.jsonl, append-only like tasks.jsonl. Every change to an item appends its whole
/// record as one more line; the latest line per id wins when the file is read. A result is saved here the moment
/// it arrives, so quitting, crashing or restarting never loses one. Main thread only.
final class InboxStore {
	/// Items in the order they arrived.
	private(set) var items: [InboxItem] = []
	private let file: URL?
	/// Called after every change (the badge and lists refresh from it).
	var onChange: (() -> Void)?
	private var indexById: [String: Int] = [:]

	/// Settled items older than this drop out of the list; unread ones never do.
	static let keepSettledSeconds: TimeInterval = 7 * 24 * 3600

	/// `file` nil keeps the inbox in memory only (tests, previews).
	init(file: URL?, now: Date = Date()) {
		self.file = file
		guard let file, let text = try? String(contentsOf: file, encoding: .utf8) else { return }
		replace(with: Self.parse(text: text, now: now))
	}

	private func replace(with loaded: [InboxItem]) {
		items = loaded
		indexById = Dictionary(uniqueKeysWithValues: loaded.enumerated().map { ($1.id, $0) })
	}

	// MARK: Reading

	func item(id: String) -> InboxItem? { indexById[id].map { items[$0] } }

	var unread: [InboxItem] { InboxItem.unread(in: items) }

	/// Unread, plus the one being read right now: what the badge counts.
	var pending: [InboxItem] { InboxItem.pending(in: items) }

	/// Items that aren't unread, newest first: what the list shows under "Earlier".
	var history: [InboxItem] { items.filter { !$0.isUnread }.sorted { $0.createdAt > $1.createdAt } }

	// MARK: Writing

	/// Saves a new item, first. A result with an id already here is a replay: it changes nothing and returns false.
	/// An unspoken older result of the same task is superseded (it stays in the history).
	@discardableResult
	func add(_ item: InboxItem) -> Bool {
		guard indexById[item.id] == nil else { return false }
		for old in items where !item.isError && old.state == .unread && old.taskId != nil && old.taskId == item.taskId {
			update(id: old.id) {
				$0.state = .superseded
				$0.supersededBy = item.id
			}
		}
		indexById[item.id] = items.count
		items.append(item)
		append(item)
		onChange?()
		return true
	}

	/// Changes an item and saves the new version.
	func update(id: String, _ change: (inout InboxItem) -> Void) {
		guard let i = indexById[id] else { return }
		change(&items[i])
		append(items[i])
		onChange?()
	}

	/// Dismisses every unread item (they stay in the history).
	@discardableResult
	func dismissAllUnread() -> Int {
		let ids = unread.map(\.id)
		for id in ids { update(id: id) { $0.state = .dismissed } }
		return ids.count
	}

	// MARK: File

	private func append(_ item: InboxItem) {
		guard let file, let line = try? Self.encoder.encode(item) else { return }
		var data = line
		data.append(0x0A)
		if let handle = try? FileHandle(forWritingTo: file) {
			defer { try? handle.close() }
			_ = try? handle.seekToEnd()
			try? handle.write(contentsOf: data)
		} else {
			try? FileManager.default.createDirectory(
				at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
			FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
		}
	}

	private static let encoder: JSONEncoder = {
		let encoder = JSONEncoder()
		encoder.dateEncodingStrategy = .millisecondsSince1970
		return encoder
	}()

	private static let decoder: JSONDecoder = {
		let decoder = JSONDecoder()
		decoder.dateDecodingStrategy = .millisecondsSince1970
		return decoder
	}()

	/// The items in `text`: the latest line per id, in order of first appearance. A line cut short (the app was
	/// killed mid-write) or from another version is skipped. Settled items past `keepSettledSeconds` are left out.
	static func parse(text: String, now: Date = Date()) -> [InboxItem] {
		var order: [String] = []
		var byId: [String: InboxItem] = [:]
		for line in text.split(whereSeparator: \.isNewline) {
			guard let item = try? decoder.decode(InboxItem.self, from: Data(line.utf8)) else { continue }
			if byId[item.id] == nil { order.append(item.id) }
			byId[item.id] = item
		}
		return order.compactMap { byId[$0] }.filter {
			$0.isUnread || now.timeIntervalSince($0.createdAt) < keepSettledSeconds
		}
	}
}
