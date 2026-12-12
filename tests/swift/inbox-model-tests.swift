import Foundation
import Testing

@testable import Bol

@Suite struct InboxModelTests {
	@Test func badgeTitleCountsUpdates() {
		#expect(InboxModel.title(count: 1, errorCount: 0) == "1 update")
		#expect(InboxModel.title(count: 2, errorCount: 0) == "2 updates")
		#expect(InboxModel.title(count: 3, errorCount: 1) == "1 failed · 3 updates")
		#expect(InboxModel.title(count: 1, errorCount: 1) == "1 update")
	}

	@Test func menuBarCountStaysShort() {
		#expect(InboxModel.menuBarText(count: 0) == "")
		#expect(InboxModel.menuBarText(count: 2) == "2")
		#expect(InboxModel.menuBarText(count: 9) == "9")
		#expect(InboxModel.menuBarText(count: 10) == "9+")
	}

	@Test func theBadgeGoesRedOnlyForErrors() {
		let model = InboxModel()
		model.unread = [InboxItem(taskId: "a", name: "A", text: "x")]
		#expect(!model.hasError)
		model.unread.append(InboxItem(taskId: "b", name: "B", text: "failed", isError: true))
		#expect(model.hasError)
		#expect(model.count == 2)
		#expect(model.title == "1 failed · 2 updates")
	}

	@Test func listRowsShowTheFirstClause() {
		#expect(InboxModel.preview(item: InboxItem(name: "A", text: "Done. More below.")) == "Done")
		#expect(InboxModel.preview(item: InboxItem(name: "A", text: "No stop")) == "No stop")
	}

	@Test func theBadgeCountsTheItemBeingReadUntilItIsHeard() {
		let reading = InboxItem(id: "r", taskId: "a", name: "A", text: "x", state: .speaking)
		let waiting = InboxItem(id: "w", taskId: "b", name: "B", text: "y")
		let heard = InboxItem(id: "h", taskId: "c", name: "C", text: "z", state: .heard)
		let items = [heard, waiting, reading]
		#expect(InboxItem.pending(in: items).map(\.id) == ["r", "w"])
		#expect(InboxItem.unread(in: items).map(\.id) == ["w"])
	}

	@Test func theBadgeSurvivesItsStoreOnChange() {
		let store = InboxStore(file: nil)
		var changes = 0
		store.onChange = { changes += 1 }
		store.add(InboxItem(id: "a", taskId: "t", name: "A", text: "x"))
		store.update(id: "a") { $0.state = .heard }
		store.add(InboxItem(id: "a", taskId: "t", name: "A", text: "x"))  // replay: nothing changed
		#expect(changes == 2)
		#expect(store.pending.isEmpty)
	}
}
