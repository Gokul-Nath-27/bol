import Foundation
import Testing

@testable import Bol

@Suite struct InboxStoreTests {
	private func tempFile() -> URL {
		FileManager.default.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString).jsonl")
	}

	private func item(_ id: String, task: String? = "t1", text: String = "Done.", at offset: TimeInterval = 0)
		-> InboxItem
	{
		InboxItem(id: id, taskId: task, name: "Icon", text: text, createdAt: Date(timeIntervalSinceNow: -offset))
	}

	@Test func survivesARestartWithItsUnreadItems() {
		let file = tempFile()
		defer { try? FileManager.default.trashItem(at: file, resultingItemURL: nil) }
		let first = InboxStore(file: file)
		first.add(item("a", task: "t1", at: 20))
		first.add(item("b", task: "t2", at: 10))
		first.update(id: "a") { $0.state = .heard }
		// "Kill the app": a new store reads the same file.
		let second = InboxStore(file: file)
		#expect(second.items.map(\.id) == ["a", "b"])
		#expect(second.unread.map(\.id) == ["b"])
		#expect(second.item(id: "a")?.state == .heard)
	}

	@Test func twoUnreadSurviveTheRestartIntact() {
		let file = tempFile()
		defer { try? FileManager.default.trashItem(at: file, resultingItemURL: nil) }
		let first = InboxStore(file: file)
		first.add(item("a", task: "t1", text: "First done.", at: 20))
		first.add(item("b", task: "t2", text: "Second done.", at: 10))
		let second = InboxStore(file: file)
		#expect(second.unread.map(\.text) == ["First done.", "Second done."])
		#expect(second.unread.allSatisfy { $0.state == .unread })
	}

	@Test func aReplayedResultIsIgnored() {
		let store = InboxStore(file: nil)
		#expect(store.add(item("same")))
		#expect(!store.add(item("same", text: "Changed")))
		#expect(store.items.count == 1)
		#expect(store.items[0].text == "Done.")
	}

	@Test func aReplayStaysIgnoredAfterARestart() {
		let file = tempFile()
		defer { try? FileManager.default.trashItem(at: file, resultingItemURL: nil) }
		InboxStore(file: file).add(item("same"))
		let second = InboxStore(file: file)
		#expect(!second.add(item("same")))
		#expect(InboxStore(file: file).items.count == 1)
	}

	@Test func aNewerResultOfTheSameTaskSupersedesAnUnspokenOne() {
		let store = InboxStore(file: nil)
		store.add(item("old", task: "t1", at: 10))
		store.add(item("other", task: "t2", at: 8))
		store.add(item("new", task: "t1", at: 1))
		#expect(store.item(id: "old")?.state == .superseded)
		#expect(store.item(id: "old")?.supersededBy == "new")
		#expect(store.unread.map(\.id) == ["other", "new"])
		#expect(store.history.map(\.id) == ["old"])
	}

	@Test func aSpokenResultIsNotSuperseded() {
		let store = InboxStore(file: nil)
		store.add(item("old", task: "t1", at: 10))
		store.update(id: "old") { $0.state = .heard }
		store.add(item("new", task: "t1", at: 1))
		#expect(store.item(id: "old")?.state == .heard)
	}

	@Test func anErrorNeverSupersedes() {
		let store = InboxStore(file: nil)
		store.add(item("result", task: "t1", at: 10))
		store.add(InboxItem(id: "boom", taskId: "t1", name: "Icon", text: "Failed", isError: true))
		#expect(store.item(id: "result")?.state == .unread)
		#expect(store.unread.map(\.id) == ["boom", "result"])
	}

	@Test func latestLinePerIdWinsAndBrokenLinesAreSkipped() {
		let file = tempFile()
		defer { try? FileManager.default.trashItem(at: file, resultingItemURL: nil) }
		let store = InboxStore(file: file)
		store.add(item("a"))
		store.update(id: "a") { $0.state = .speaking }
		store.update(id: "a") {
			$0.state = .skipped
			$0.heardMs = 1200
		}
		// A half-written line from a killed app, and one from a newer version.
		let handle = try! FileHandle(forWritingTo: file)
		handle.seekToEndOfFile()
		handle.write(Data("{\"id\":\"b\",\"name\":\"cut sho\n{\"unrelated\":true}\n".utf8))
		try? handle.close()
		let reloaded = InboxStore(file: file)
		#expect(reloaded.items.count == 1)
		#expect(reloaded.items[0].state == .skipped)
		#expect(reloaded.items[0].heardMs == 1200)
		#expect(try! String(contentsOf: file, encoding: .utf8).split(separator: "\n").count == 5)
	}

	@Test func settledItemsExpireAfterAWeekButUnreadOnesNever() {
		let now = Date()
		let old = now.addingTimeInterval(-8 * 24 * 3600)
		let lines = [
			InboxItem(id: "old-heard", name: "A", text: "x", createdAt: old, state: .heard),
			InboxItem(id: "old-unread", name: "B", text: "y", createdAt: old),
			InboxItem(id: "fresh", name: "C", text: "z", createdAt: now, state: .heard),
		]
		let encoder = JSONEncoder()
		encoder.dateEncodingStrategy = .millisecondsSince1970
		let text = lines.map { String(data: try! encoder.encode($0), encoding: .utf8)! }.joined(separator: "\n")
		let kept = InboxStore.parse(text: text, now: now)
		#expect(kept.map(\.id) == ["old-unread", "fresh"])
	}

	@Test func dismissingClearsUnreadButKeepsTheHistory() {
		let store = InboxStore(file: nil)
		store.add(item("a", task: "t1"))
		store.add(item("b", task: "t2"))
		#expect(store.dismissAllUnread() == 2)
		#expect(store.unread.isEmpty)
		#expect(store.history.count == 2)
		#expect(store.items.allSatisfy { $0.state == .dismissed })
	}

	@Test func itemsThatFinishedTogetherKeepTheirArrivalOrder() {
		let now = Date()
		let items = (0..<6).map {
			InboxItem(id: "id-\(5 - $0)", taskId: "t\($0)", name: "N", text: "x", createdAt: now)
		}
		#expect(InboxItem.unread(in: items).map(\.id) == items.map(\.id))
	}

	@Test func theFileIsPrivate() throws {
		let file = tempFile()
		defer { try? FileManager.default.trashItem(at: file, resultingItemURL: nil) }
		InboxStore(file: file).add(item("a"))
		let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
		#expect(permissions == 0o600)
	}
}
