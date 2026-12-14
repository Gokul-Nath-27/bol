import Carbon.HIToolbox
import Foundation
import Testing

@testable import Bol

@Suite struct ShortcutTests {
	@Test func showsModifiersInMacOrder() {
		let shortcut = Shortcut(keyCode: kVK_ANSI_V, modifiers: [.shift, .option])
		#expect(shortcut.plainText == "⌥⇧V")
		#expect(shortcut.spokenText == "Option Shift V")
		#expect(shortcut.glyphs.map(\.symbol) == ["option", "shift", nil])
		#expect(shortcut.carbonModifiers == optionKey | shiftKey)
		#expect(shortcut.menuKeyEquivalent == "v")
		#expect(shortcut.menuModifierMask == [.option, .shift])
	}

	@Test func defaultsAreTalkAndPasteLast() {
		let settings = ShortcutSettings()
		#expect(settings.talk?.plainText == "⌘J")
		#expect(settings.pasteLastDictation?.plainText == "⌥⇧V")
		#expect(settings.openBol == nil)
		#expect(settings.newConversation == nil)
	}

	@Test func refusesCombinationsThatGetInTheWay() {
		let settings = ShortcutSettings()
		let plainLetter = Shortcut(keyCode: kVK_ANSI_K, modifiers: [.shift])
		#expect(settings.problem(shortcut: plainLetter, action: .openBol) != nil)
		let copy = Shortcut(keyCode: kVK_ANSI_C, modifiers: [.command])
		#expect(settings.problem(shortcut: copy, action: .openBol) == "⌘C is Copy in every app")
		let taken = Shortcut(keyCode: kVK_ANSI_J, modifiers: [.command])
		#expect(settings.problem(shortcut: taken, action: .openBol) == "Already used for Talk to Bol")
		#expect(settings.problem(shortcut: taken, action: .talk) == nil)  // its own shortcut again
		#expect(settings.problem(shortcut: Shortcut(keyCode: kVK_F5, modifiers: []), action: .openBol) == nil)
		#expect(
			settings.problem(shortcut: Shortcut(keyCode: kVK_ANSI_B, modifiers: [.control, .option]), action: .openBol)
				== nil)
	}

	@Test func aClearedShortcutStaysCleared() throws {
		var config = Config()
		config.shortcuts.talk = nil
		config.shortcuts.openBol = Shortcut(keyCode: kVK_ANSI_B, modifiers: [.command, .option])
		let reloaded = try Config.decoded(data: JSONEncoder().encode(config))
		#expect(reloaded.shortcuts.talk == nil)
		#expect(reloaded.shortcuts.openBol == config.shortcuts.openBol)
		#expect(reloaded.shortcuts.pasteLastDictation == ShortcutSettings().pasteLastDictation)
	}

	@Test func missingShortcutsTakeTheirDefaults() throws {
		let config = try Config.decoded(data: Data(#"{"shortcuts": {"openBol": null}}"#.utf8))
		#expect(config.shortcuts.talk == ShortcutSettings().talk)
		#expect(config.shortcuts.openBol == nil)
	}

	@Test func theOldPasteLastSwitchClearsItsShortcut() throws {
		let off = try Config.decoded(data: Data(#"{"dictation": {"isPasteLastEnabled": false}}"#.utf8))
		#expect(off.shortcuts.pasteLastDictation == nil)
		let on = try Config.decoded(data: Data(#"{"dictation": {"isPasteLastEnabled": true}}"#.utf8))
		#expect(on.shortcuts.pasteLastDictation == ShortcutSettings().pasteLastDictation)
	}

	@Test func namesSpecialKeys() {
		#expect(KeyNames.glyph(keyCode: kVK_Space).plain == "Space")
		#expect(KeyNames.glyph(keyCode: kVK_F12).plain == "F12")
		#expect(KeyNames.glyph(keyCode: kVK_Return).symbol == "return")
		#expect(DictationKey.rightOption.glyph.plain == "right ⌥")
	}
}

@Suite struct UpdatesPanelTests {
	private func item(_ id: String, minutesAgo: Double, state: InboxState = .heard) -> InboxItem {
		InboxItem(
			id: id, name: id, text: id, createdAt: Date(timeIntervalSince1970: 100_000 - minutesAgo * 60), state: state)
	}

	@Test func updatesShortcutDefaultsToCommandShiftUAndIsUnique() {
		let settings = ShortcutSettings()
		#expect(settings.updates?.plainText == "⇧⌘U")
		#expect(ShortcutAction.updates.title == "Updates")
		let others = ShortcutAction.allCases.filter { $0 != .updates }.compactMap { settings[$0] }
		#expect(!others.contains(settings.updates!))
		#expect(settings.problem(shortcut: settings.updates!, action: .updates) == nil)
	}

	@Test func oldConfigsGetTheUpdatesDefaultAndCanClearIt() throws {
		let old = try JSONDecoder().decode(ShortcutSettings.self, from: Data(#"{"talk": null}"#.utf8))
		#expect(old.updates == ShortcutAction.updates.defaultShortcut)
		var cleared = ShortcutSettings()
		cleared.updates = nil
		let again = try JSONDecoder().decode(ShortcutSettings.self, from: JSONEncoder().encode(cleared))
		#expect(again.updates == nil)
	}

	@Test func showsNewestTenAcrossUnreadAndHistory() {
		let unread = (0..<3).map { item("u\($0)", minutesAgo: Double($0), state: .unread) }
		let history = (0..<12).map { item("h\($0)", minutesAgo: Double($0) + 0.5) }
		let shown = UpdatesPanelLogic.items(unread: unread, history: history)
		#expect(shown.count == UpdatesPanelLogic.itemLimit)
		#expect(shown.map(\.id).prefix(4) == ["u0", "h0", "u1", "h1"])
	}

	@Test func selectionMovesAndStaysInRange() {
		#expect(UpdatesPanelLogic.moved(from: nil, by: 1, count: 3) == 0)
		#expect(UpdatesPanelLogic.moved(from: nil, by: -1, count: 3) == 2)
		#expect(UpdatesPanelLogic.moved(from: 0, by: -1, count: 3) == 0)
		#expect(UpdatesPanelLogic.moved(from: 2, by: 1, count: 3) == 2)
		#expect(UpdatesPanelLogic.moved(from: 1, by: 1, count: 3) == 2)
		#expect(UpdatesPanelLogic.moved(from: 0, by: 1, count: 0) == nil)
	}

	@Test func sitsTopRightInsideTheVisibleFrame() {
		let visible = CGRect(x: 100, y: 0, width: 1440, height: 875)
		let frame = UpdatesPanelLogic.frame(visibleFrame: visible, contentHeight: 9999)
		#expect(frame.maxX == visible.maxX - UpdatesPanelLogic.margin)
		#expect(frame.maxY == visible.maxY - UpdatesPanelLogic.margin)
		#expect(frame.height == UpdatesPanelLogic.size.height)
		let small = UpdatesPanelLogic.frame(
			visibleFrame: CGRect(x: 0, y: 0, width: 800, height: 300), contentHeight: 9999)
		#expect(small.minY >= UpdatesPanelLogic.margin)
	}
}
