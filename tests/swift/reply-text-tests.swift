import AppKit
import Testing

@testable import Bol

@MainActor @Suite struct ReplyTextTests {
	private let style = ReplyText.Style(fontSize: 15, opacity: 1)

	private func board() -> NSPasteboard {
		NSPasteboard(name: NSPasteboard.Name("bol-test-\(UUID())"))
	}

	private func view(reply: String) -> ReplyTextView {
		let view = ReplyTextView()
		view.isEditable = false
		view.isSelectable = true
		view.textStorage?.setAttributedString(ReplyText.attributed(text: reply, style: style))
		view.pasteboard = board()
		return view
	}

	@Test func rendersParagraphsAndItemsAsOneSelectableRun() {
		let text = ReplyText.attributed(text: "Done, **two** things.\n\n- first\n- second", style: style)
		#expect(text.string == "Done, two things.\n•\tfirst\n•\tsecond")
	}

	@Test func copiesExactlyTheSelectionAsPlainText() {
		let view = view(reply: "Your flight is **AI 302** at 9 pm.")
		view.setSelectedRange(NSRange(location: 15, length: 6))
		view.copy(nil)
		#expect(view.pasteboard.string(forType: .string) == "AI 302")
		#expect(view.pasteboard.types?.contains(.rtf) == false)
	}

	@Test func copyAcrossItemsKeepsMarkersWithoutTabs() {
		let view = view(reply: "Steps:\n\n1. Open it\n2. Close it")
		view.selectAll(nil)
		view.copy(nil)
		#expect(view.pasteboard.string(forType: .string) == "Steps:\n1. Open it\n2. Close it")
	}

	@Test func copyWithNoSelectionLeavesTheClipboardAlone() {
		let view = view(reply: "Hello")
		view.pasteboard.clearContents()
		view.pasteboard.setString("before", forType: .string)
		view.copy(nil)
		#expect(view.pasteboard.string(forType: .string) == "before")
	}

	@Test func contextMenuOffersCopy() {
		let view = view(reply: "Hello there")
		let event = NSEvent.mouseEvent(
			with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
			eventNumber: 0, clickCount: 1, pressure: 1)!
		let copy = view.menu(for: event)?.items.first
		#expect(copy?.title == "Copy")
		#expect(view.validateMenuItem(copy!) == false)
		view.setSelectedRange(NSRange(location: 0, length: 5))
		#expect(view.validateMenuItem(copy!) == true)
	}

	@Test func barPanelTakesKeysForASelectionOnlyWhenAsked() {
		let panel = BarPanel(
			contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: [.nonactivatingPanel, .borderless],
			backing: .buffered, defer: true)
		#expect(!panel.canBecomeKey)
		panel.isKeyForSelection = true
		#expect(panel.canBecomeKey)
	}

	@Test func selectionReportsToTheBar() {
		let panel = BarPanel(
			contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: [.nonactivatingPanel, .borderless],
			backing: .buffered, defer: true)
		var reported: [Bool] = []
		panel.onSelectionChange = { reported.append($0) }
		let view = view(reply: "Hello there")
		panel.contentView = view
		view.setSelectedRange(NSRange(location: 0, length: 5))
		view.setSelectedRange(NSRange(location: 0, length: 0))
		#expect(reported.suffix(2) == [true, false])
	}

	@Test func updatesCopyReadsLikeTheScreen() {
		let board = board()
		Clipboard.copy(reply: "**Done.** See [the file](https://x.y).", to: board)
		#expect(board.string(forType: .string) == "Done. See the file.")
	}
}
