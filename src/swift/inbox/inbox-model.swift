import Foundation

/// What the badge, the menu bar and the Threads window's updates list show, and what they can ask for.
/// The controller keeps it current; the views only read it and call back.
final class InboxModel: ObservableObject {
	static let shared = InboxModel()

	/// Waiting to be heard or read, in the order they will be told.
	@Published var unread: [InboxItem] = []
	/// Settled items, newest first (heard, skipped, dismissed, replaced).
	@Published var history: [InboxItem] = []
	/// The Threads window is showing the updates list instead of a thread.
	@Published var isShown = false

	var onPlay: (_ id: String) -> Void = { _ in }
	var onPlayAll: () -> Void = {}
	var onDismiss: (_ id: String) -> Void = { _ in }
	var onDismissAll: () -> Void = {}
	/// Open the task that produced an item (by item id), in the Threads window.
	var onOpen: (_ id: String) -> Void = { _ in }
	/// Open the updates list (the badge was clicked).
	var onShowList: () -> Void = {}

	var count: Int { unread.count }
	var hasError: Bool { unread.contains(where: \.isError) }

	/// "1 update", "2 updates"; with failures, they are said first: "1 failed, 3 updates".
	static func title(count: Int, errorCount: Int) -> String {
		let updates = count == 1 ? "1 update" : "\(count) updates"
		return errorCount > 0 && count > 1 ? "\(errorCount) failed · \(updates)" : updates
	}

	var title: String { Self.title(count: count, errorCount: unread.filter(\.isError).count) }

	/// The menu bar's count next to its icon: nothing for none, a number up to 9, then "9+".
	static func menuBarText(count: Int) -> String {
		count <= 0 ? "" : (count > 9 ? "9+" : "\(count)")
	}

	/// First line of an item for a list row.
	static func preview(item: InboxItem) -> String {
		let line = InboxSpeech.firstClause(text: item.text)
		return line.isEmpty ? item.text : line
	}
}
