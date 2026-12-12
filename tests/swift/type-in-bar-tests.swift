import AppKit
import Foundation
import Testing

@testable import Bol

@Suite struct TypedTextTests {
	@Test func anEditReplacesEverythingAndSpeechFollowsIt() {
		var text = ListeningText()
		text.append(final: "open my")
		text.append(pasted: "notes.txt")
		text.replace(edited: "open my notes.md\nand")
		#expect(text.committed == "open my notes.md\nand")
		text.append(final: " summarize it ")
		text.interim = "please"
		#expect(text.committed == "open my notes.md\nand summarize it")
		#expect(text.raw == "open my notes.md\nand summarize it please")
	}

	@Test func speechAfterATrailingSpaceOrLineBreakAddsNoSpace() {
		var text = ListeningText()
		text.replace(edited: "first line\n")
		text.append(final: "second")
		#expect(text.committed == "first line\nsecond")
		text.replace(edited: "hello ")
		text.append(final: "world")
		#expect(text.committed == "hello world")
	}

	@Test func typedTextKeepsItsSpacingButTheRequestIsTrimmed() {
		var text = ListeningText()
		text.replace(edited: "  two  spaces \n")
		#expect(text.committed == "  two  spaces \n")
		#expect(text.command == "two  spaces")
	}

	@Test func clearingTheFieldClearsTheRequest() {
		var text = ListeningText()
		text.append(final: "something")
		text.replace(edited: "")
		#expect(text.parts.isEmpty)
		#expect(text.command == "")
	}
}

@Suite struct BarKeysTests {
	@Test func returnSendsShiftReturnBreaksTheLineEscCancels() {
		let newline = #selector(NSResponder.insertNewline(_:))
		#expect(BarKeys.action(command: newline, isShiftDown: false) == .submit)
		#expect(BarKeys.action(command: newline, isShiftDown: true) == .newline)
		#expect(BarKeys.action(command: #selector(NSResponder.cancelOperation(_:)), isShiftDown: false) == .cancel)
	}

	@Test func editingKeysAreLeftToTheField() {
		for command in [
			#selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteWordBackward(_:)),
			#selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveWordRight(_:)),
		] {
			#expect(BarKeys.action(command: command, isShiftDown: false) == nil)
		}
	}

	@Test func commandShortcuts() {
		#expect(BarKeys.edit(key: "a", modifiers: .command) == .selectAll)
		#expect(BarKeys.edit(key: "c", modifiers: .command) == .copy)
		#expect(BarKeys.edit(key: "x", modifiers: .command) == .cut)
		#expect(BarKeys.edit(key: "v", modifiers: .command) == .paste)
		#expect(BarKeys.edit(key: "z", modifiers: .command) == .undo)
		#expect(BarKeys.edit(key: "Z", modifiers: [.command, .shift]) == .redo)
		#expect(BarKeys.edit(key: "v", modifiers: [.command, .capsLock]) == .paste)
		#expect(BarKeys.edit(key: "v", modifiers: [.command, .option]) == nil)
		#expect(BarKeys.edit(key: "j", modifiers: .command) == nil)
		#expect(BarKeys.edit(key: "a", modifiers: []) == nil)
	}
}

@Suite struct BarInputTests {
	@Test func fieldGrowsWithItsTextUpToALimit() {
		let empty = BarInputLayout.size(text: "", placeholder: "Talk")
		#expect(empty.width == BarInputLayout.minWidth)
		#expect(empty.height == BarInputLayout.lineHeight)
		let long = BarInputLayout.size(text: String(repeating: "word ", count: 200), placeholder: "")
		#expect(long.width == BarInputLayout.maxWidth)
		#expect(long.height == BarInputLayout.lineHeight * BarInputLayout.maxLines)
	}

	@Test func aTrailingLineBreakAddsALine() {
		let one = BarInputLayout.height(text: "hello", width: 300)
		let two = BarInputLayout.height(text: "hello\n", width: 300)
		#expect(two > one)
	}

	@MainActor @Test func speechJoinsTheEndWithoutMovingTheCursor() throws {
		let model = HUDModel()
		var edits: [String] = []
		model.onEdit = { edits.append($0) }
		let field = BarTextField(model: model)
		let coordinator = field.makeCoordinator()
		let textView = BarTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
		textView.delegate = coordinator
		coordinator.textView = textView

		coordinator.apply(text: "open notes")
		#expect(textView.string == "open notes")
		textView.setSelectedRange(NSRange(location: 4, length: 0))  // cursor after "open"
		coordinator.apply(text: "open notes and read them")
		#expect(textView.string == "open notes and read them")
		#expect(textView.selectedRange() == NSRange(location: 4, length: 0))

		// Cursor at the end follows the new words.
		textView.setSelectedRange(NSRange(location: 24, length: 0))
		coordinator.apply(text: "open notes and read them aloud")
		#expect(textView.selectedRange() == NSRange(location: 30, length: 0))

		// Putting the model's text in isn't reported back as your edit; typing is.
		#expect(edits.isEmpty)
		textView.insertText("!", replacementRange: textView.selectedRange())
		#expect(edits == ["open notes and read them aloud!"])
	}
}
