import AppKit
import SwiftUI

// The voice bar's text field: while Bol listens for a request, what you've said and pasted shows here and you
// can type into it. Speech still being recognized shows under the field and joins the end of the text when
// it's final (see `ListeningText` and the controller's `heldSpeech`).

/// What a key in the text field does, beyond ordinary editing.
enum BarKeys {
	enum Action: Equatable {
		/// Return / keypad Enter: send the request.
		case submit
		/// Shift-Return: a line break in the request.
		case newline
		/// Esc: cancel.
		case cancel
	}

	/// The text view's command for a key (`insertNewline:`, `cancelOperation:` …), or nil to let it edit as usual.
	static func action(command: Selector, isShiftDown: Bool) -> Action? {
		switch command {
		case #selector(NSResponder.insertNewline(_:)): return isShiftDown ? .newline : .submit
		case #selector(NSResponder.cancelOperation(_:)): return .cancel
		default: return nil
		}
	}

	enum Edit: Equatable {
		case selectAll, copy, cut, paste, undo, redo
	}

	/// ⌘A / ⌘C / ⌘X / ⌘V / ⌘Z / ⇧⌘Z. Bol runs without a menu bar most of the time, and those shortcuts normally
	/// come from the Edit menu, so the field handles them itself.
	static func edit(key: String, modifiers: NSEvent.ModifierFlags) -> Edit? {
		let flags = modifiers.intersection([.command, .shift, .option, .control])
		let key = key.lowercased()
		if flags == .command {
			switch key {
			case "a": return .selectAll
			case "c": return .copy
			case "x": return .cut
			case "v": return .paste
			case "z": return .undo
			default: return nil
			}
		}
		if flags == [.command, .shift], key == "z" { return .redo }
		return nil
	}
}

/// Sizes the text field to its text: as wide as its longest line (or the hint), wrapping at the bar's width,
/// and up to `maxLines` tall before it scrolls.
enum BarInputLayout {
	static let fontSize: CGFloat = 15.5
	static var font: NSFont { .systemFont(ofSize: fontSize) }
	static let minWidth: CGFloat = 250
	/// The bar's widest content: its max width less its padding and the animated visual (640 − 12 − 38 − 13 − 18).
	static let maxWidth: CGFloat = 559
	static let maxLines: CGFloat = 6
	/// Room after the longest line for the cursor, so a line that fits doesn't wrap.
	private static let caretRoom: CGFloat = 8

	static var lineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: font)) }

	static func size(text: String, placeholder: String) -> CGSize {
		let attributes: [NSAttributedString.Key: Any] = [.font: font]
		let widest =
			(text.components(separatedBy: "\n") + [placeholder])
			.map { ($0 as NSString).size(withAttributes: attributes).width }
			.max() ?? 0
		let width = min(maxWidth, max(minWidth, ceil(widest) + caretRoom))
		return CGSize(
			width: width, height: min(max(lineHeight, height(text: text, width: width)), lineHeight * maxLines))
	}

	/// Laid out the way the text view lays it out (no padding), so a trailing line break counts as a line.
	static func height(text: String, width: CGFloat) -> CGFloat {
		guard !text.isEmpty else { return lineHeight }
		let storage = NSTextStorage(string: text, attributes: [.font: font])
		let layout = NSLayoutManager()
		let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
		container.lineFragmentPadding = 0
		layout.addTextContainer(container)
		storage.addLayoutManager(layout)
		layout.ensureLayout(for: container)
		return ceil(layout.usedRect(for: container).height)
	}
}

/// The text field with its hint, and the speech still being recognized under it.
struct BarInput: View {
	@ObservedObject var model: HUDModel
	let placeholder: String

	var body: some View {
		let size = BarInputLayout.size(text: model.text, placeholder: placeholder)
		VStack(alignment: .leading, spacing: 3) {
			BarTextField(model: model)
				.frame(width: size.width, height: size.height)
				.overlay(alignment: .topLeading) {
					if model.text.isEmpty {
						Text(placeholder)
							.font(.system(size: BarInputLayout.fontSize)).foregroundStyle(.white.opacity(0.38))
							.lineLimit(1)
							.allowsHitTesting(false)
					}
				}
			if !model.interim.isEmpty {
				Text(model.interim)
					.font(.system(size: 13.5)).italic().foregroundStyle(.white.opacity(0.5))
					.lineLimit(2).truncationMode(.head)
					.fixedSize(horizontal: false, vertical: true)
					.transition(.opacity)
			}
		}
	}
}

/// An AppKit text view (SwiftUI's TextField can't take Shift-Return or report Esc the way the bar needs).
struct BarTextField: NSViewRepresentable {
	@ObservedObject var model: HUDModel

	func makeCoordinator() -> Coordinator { Coordinator(model: model) }

	func makeNSView(context: Context) -> NSScrollView {
		let scroll = NSScrollView()
		scroll.drawsBackground = false
		scroll.borderType = .noBorder
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true
		scroll.scrollerStyle = .overlay
		let textView = BarTextView(frame: .zero)
		textView.delegate = context.coordinator
		textView.isRichText = false
		textView.importsGraphics = false
		textView.allowsUndo = true
		textView.drawsBackground = false
		textView.font = BarInputLayout.font
		textView.textColor = .white
		textView.insertionPointColor = .white
		textView.typingAttributes = Coordinator.attributes
		textView.isAutomaticQuoteSubstitutionEnabled = false
		textView.isAutomaticDashSubstitutionEnabled = false
		textView.isAutomaticTextReplacementEnabled = false
		textView.isVerticallyResizable = true
		textView.isHorizontallyResizable = false
		textView.minSize = .zero
		textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
		textView.autoresizingMask = [.width]
		textView.textContainerInset = .zero
		textView.textContainer?.lineFragmentPadding = 0
		textView.textContainer?.widthTracksTextView = true
		textView.onPaste = { [weak model] in model?.onPaste() ?? true }
		textView.onFocused = { [weak model] in DispatchQueue.main.async { model?.isFocusPending = false } }
		scroll.documentView = textView
		context.coordinator.textView = textView
		model.inputView = textView
		context.coordinator.apply(text: model.text)
		return scroll
	}

	func updateNSView(_ scroll: NSScrollView, context: Context) {
		context.coordinator.model = model
		context.coordinator.apply(text: model.text)
		if model.isFocusPending { context.coordinator.textView?.focus() }
	}

	final class Coordinator: NSObject, NSTextViewDelegate {
		var model: HUDModel
		weak var textView: BarTextView?
		/// The model's text is being put into the field: not an edit of yours.
		private var isApplying = false

		static var attributes: [NSAttributedString.Key: Any] {
			[.font: BarInputLayout.font, .foregroundColor: NSColor.white]
		}

		init(model: HUDModel) { self.model = model }

		/// Shows `text` in the field. Speech joining the end is inserted as an undoable change and leaves the
		/// cursor where it was (unless it was at the end: then it follows the text). Anything else replaces it.
		func apply(text new: String) {
			guard let textView, textView.string != new else { return }
			let old = textView.string
			isApplying = true
			defer { isApplying = false }
			let oldEnd = NSRange(location: (old as NSString).length, length: 0)
			if !old.isEmpty, new.hasPrefix(old) {
				let wasAtEnd = textView.selectedRange() == oldEnd
				let added = String(new.dropFirst(old.count))
				if textView.shouldChangeText(in: oldEnd, replacementString: added) {
					textView.textStorage?.replaceCharacters(
						in: oldEnd, with: NSAttributedString(string: added, attributes: Self.attributes))
					textView.didChangeText()
				}
				if wasAtEnd { textView.setSelectedRange(NSRange(location: (new as NSString).length, length: 0)) }
			} else {
				textView.textStorage?.setAttributedString(NSAttributedString(string: new, attributes: Self.attributes))
				textView.undoManager?.removeAllActions()
				textView.setSelectedRange(NSRange(location: (new as NSString).length, length: 0))
			}
			textView.scrollRangeToVisible(textView.selectedRange())
		}

		func textDidChange(_ notification: Notification) {
			guard !isApplying, let textView else { return }
			model.onEdit(textView.string)
		}

		func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
			let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
			switch BarKeys.action(command: commandSelector, isShiftDown: flags.contains(.shift)) {
			case .submit?: model.onSubmit()
			case .newline?: textView.insertNewlineIgnoringFieldEditor(nil)
			case .cancel?: model.onCancel()
			case nil: return false
			}
			return true
		}
	}
}

final class BarTextView: NSTextView {
	/// ⌘V: true if the clipboard was taken some other way (attachments); otherwise its text is pasted here.
	var onPaste: () -> Bool = { false }
	var onFocused: () -> Void = {}
	private var isFocusPending = false

	/// Puts the cursor here, as soon as the field is in its window.
	func focus() {
		guard let window else {
			isFocusPending = true
			return
		}
		isFocusPending = false
		if window.firstResponder !== self { window.makeFirstResponder(self) }
		onFocused()
	}

	override func viewDidMoveToWindow() {
		super.viewDidMoveToWindow()
		if isFocusPending { focus() }
	}

	override func performKeyEquivalent(with event: NSEvent) -> Bool {
		guard event.type == .keyDown, window?.firstResponder === self,
			let edit = BarKeys.edit(key: event.charactersIgnoringModifiers ?? "", modifiers: event.modifierFlags)
		else { return super.performKeyEquivalent(with: event) }
		switch edit {
		case .selectAll: selectAll(nil)
		case .copy: copy(nil)
		case .cut: cut(nil)
		case .paste: paste(nil)
		case .undo: if undoManager?.canUndo == true { undoManager?.undo() }
		case .redo: if undoManager?.canRedo == true { undoManager?.redo() }
		}
		return true
	}

	override func paste(_ sender: Any?) {
		if !onPaste() { pasteAsPlainText(sender) }
	}
}

/// The voice bar's window. It never activates Bol (the app you're in stays in front, for screen context and
/// dictation), but while the bar is open for a request it can take the keyboard so you can type into it.
final class BarPanel: NSPanel {
	var acceptsKeys = false
	/// Esc reaching the panel itself (not the text field).
	var onCancel: () -> Void = {}

	/// Holding the keyboard only so ⌘C reaches a selection in the reply.
	var isKeyForSelection = false
	var isDraggingSelection = false
	var onSelectionChange: (Bool) -> Void = { _ in }
	/// Keys pressed while the reply text has focus; true if handled.
	var onStrayKey: (NSEvent) -> Bool = { _ in false }
	var onSelectionKeyDone: () -> Void = {}

	override var canBecomeKey: Bool { acceptsKeys || isKeyForSelection }
	override var canBecomeMain: Bool { false }

	func takeKeyForSelection() {
		if !acceptsKeys { isKeyForSelection = true }
		if !isKeyWindow { makeKey() }
	}

	func selectionClickEnded() {
		if isKeyForSelection { onSelectionKeyDone() }
	}

	override func cancelOperation(_ sender: Any?) { onCancel() }
}
