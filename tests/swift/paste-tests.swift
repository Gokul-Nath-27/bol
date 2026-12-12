import AppKit
import Foundation
import Testing

@testable import Bol

@Suite struct ListeningTextTests {
	@Test func joinsSpeechAndPasteInOrder() {
		var text = ListeningText()
		text.append(final: "  summarize   this ")
		let isAdded = text.append(pasted: "\nline one\nline two\n")
		#expect(isAdded)
		text.interim = "please"
		#expect(text.raw == "summarize this line one\nline two please")
		#expect(text.hasPaste)
	}

	@Test func ignoresBlankPastes() {
		var text = ListeningText()
		let isAdded = text.append(pasted: " \n\t")
		#expect(!isAdded)
		#expect(text.parts.isEmpty)
		#expect(text.command == "")
	}

	@Test func aPasteAloneIsARequest() {
		var text = ListeningText()
		text.append(pasted: "What does this error mean?")
		#expect(text.command == "What does this error mean?")
	}

	@Test func punctuationAloneIsNotARequest() {
		var text = ListeningText()
		text.append(final: " . ")
		#expect(text.command == "")
	}
}

@Suite struct BarPasteTests {
	private func board() -> NSPasteboard {
		let board = NSPasteboard(name: NSPasteboard.Name("bol-test-\(UUID())"))
		board.clearContents()
		return board
	}

	@Test func readsText() {
		let board = board()
		board.setString("hello\nworld", forType: .string)
		#expect(BarPaste.content(board: board) == .text("hello\nworld"))
	}

	@Test func filesWinOverTheirNames() throws {
		let board = board()
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("paste-\(UUID()).txt")
		try Data("x".utf8).write(to: file)
		board.writeObjects([file as NSURL])
		board.addTypes([.string], owner: nil)
		board.setString(file.lastPathComponent, forType: .string)
		#expect(BarPaste.content(board: board) == .files([file]))
	}

	@Test func textWinsOverAPictureOfIt() {
		let board = board()
		let image = NSImage(size: NSSize(width: 4, height: 4))
		image.lockFocus()
		NSColor.red.setFill()
		NSRect(x: 0, y: 0, width: 4, height: 4).fill()
		image.unlockFocus()
		board.writeObjects([image])
		board.addTypes([.string], owner: nil)
		board.setString("caption", forType: .string)
		#expect(BarPaste.content(board: board) == .text("caption"))
	}

	@Test func savesAnImageOnItsOwn() throws {
		let board = board()
		let image = NSImage(size: NSSize(width: 4, height: 4))
		image.lockFocus()
		NSColor.blue.setFill()
		NSRect(x: 0, y: 0, width: 4, height: 4).fill()
		image.unlockFocus()
		board.writeObjects([image])
		#expect(BarPaste.content(board: board) == .image)
		let url = try #require(BarPaste.saveImage(board: board))
		#expect(url.pathExtension == "png")
		#expect(url.lastPathComponent.hasPrefix("Pasted image"))
		try? FileManager.default.removeItem(at: url)
	}

	@Test func emptyClipboardIsNothing() {
		#expect(BarPaste.content(board: board()) == .nothing)
	}
}
