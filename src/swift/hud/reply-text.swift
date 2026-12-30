import AppKit
import SwiftUI

/// A reply's formatted text as one selectable run, so a selection can span paragraphs and list items.
enum ReplyText {
	struct Style {
		var fontSize: CGFloat
		var opacity: Double
	}

	static func attributed(text: String, style: Style) -> NSAttributedString {
		let out = NSMutableAttributedString()
		let color = NSColor.white.withAlphaComponent(style.opacity)
		let markerColor = NSColor.white.withAlphaComponent(style.opacity * 0.55)
		let paragraphs = ReplyFormat.paragraphs(display: ReplyFormat.display(text: text))
		for (p, paragraph) in paragraphs.enumerated() {
			for (b, block) in ReplyFormat.blocks(paragraph: paragraph).enumerated() {
				if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
				let spacing: CGFloat = p == 0 && b == 0 ? 0 : (b == 0 ? 9 : 4)
				let start = out.length
				let para = NSMutableParagraphStyle()
				para.lineSpacing = 3
				para.paragraphSpacingBefore = spacing
				switch block {
				case .text(let line):
					out.append(inline(line, size: style.fontSize, color: color))
				case .item(let marker, let line, let level):
					let markerFont = NSFont.monospacedDigitSystemFont(ofSize: style.fontSize, weight: .semibold)
					let markerWidth = (marker as NSString).size(withAttributes: [.font: markerFont]).width
					let indent = CGFloat(level) * 16
					let textStart = indent + max(12, ceil(markerWidth)) + 6
					para.firstLineHeadIndent = indent
					para.headIndent = textStart
					para.tabStops = [NSTextTab(textAlignment: .left, location: textStart)]
					out.append(
						NSAttributedString(
							string: marker + "\t", attributes: [.font: markerFont, .foregroundColor: markerColor]))
					out.append(inline(line, size: style.fontSize, color: color))
				}
				out.addAttribute(
					.paragraphStyle, value: para, range: NSRange(location: start, length: out.length - start))
			}
		}
		return out
	}

	private static func inline(_ line: String, size: CGFloat, color: NSColor) -> NSAttributedString {
		let out = NSMutableAttributedString()
		let parsed = ReplyFormat.attributed(paragraph: line.replacingOccurrences(of: "\n", with: "\u{2028}"))
		for run in parsed.runs {
			let intent = run.inlinePresentationIntent ?? []
			var font = NSFont.systemFont(ofSize: size)
			if intent.contains(.code) { font = NSFont.monospacedSystemFont(ofSize: size * 0.92, weight: .regular) }
			var traits: NSFontDescriptor.SymbolicTraits = []
			if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
			if intent.contains(.emphasized) { traits.insert(.italic) }
			if !traits.isEmpty {
				let descriptor = font.fontDescriptor.withSymbolicTraits(
					font.fontDescriptor.symbolicTraits.union(traits))
				font = NSFont(descriptor: descriptor, size: size) ?? font
			}
			out.append(
				NSAttributedString(
					string: String(parsed[run.range].characters), attributes: [.font: font, .foregroundColor: color]))
		}
		return out
	}

	/// What a copy of `range` puts on the clipboard: plain text, list markers kept, no tabs or styling.
	static func plain(_ string: String, range: NSRange) -> String {
		(string as NSString).substring(with: range)
			.replacingOccurrences(of: "\t", with: " ")
			.replacingOccurrences(of: "\u{2028}", with: "\n")
	}
}

final class ReplyTextView: NSTextView {
	var pasteboard = NSPasteboard.general
	private var resignObserver: Any?

	override var acceptsFirstResponder: Bool { true }
	override var mouseDownCanMoveWindow: Bool { false }
	override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

	private var bar: BarPanel? { window as? BarPanel }

	override func mouseDown(with event: NSEvent) {
		bar?.takeKeyForSelection()
		window?.makeFirstResponder(self)
		bar?.isDraggingSelection = true
		super.mouseDown(with: event)
		bar?.isDraggingSelection = false
		if selectedRange().length == 0 { bar?.selectionClickEnded() }
	}

	override func rightMouseDown(with event: NSEvent) {
		bar?.takeKeyForSelection()
		window?.makeFirstResponder(self)
		super.rightMouseDown(with: event)
	}

	override func menu(for event: NSEvent) -> NSMenu? {
		let menu = NSMenu()
		let copy = menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "c")
		copy.target = self
		let all = menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "a")
		all.target = self
		return menu
	}

	override func validateMenuItem(_ item: NSMenuItem) -> Bool {
		if item.action == #selector(copy(_:)) { return selectedRange().length > 0 }
		return super.validateMenuItem(item)
	}

	override func copy(_ sender: Any?) {
		let range = selectedRange()
		guard range.length > 0 else { return }
		pasteboard.clearContents()
		pasteboard.setString(ReplyText.plain(string, range: range), forType: .string)
	}

	override func performKeyEquivalent(with event: NSEvent) -> Bool {
		guard event.type == .keyDown, window?.firstResponder === self else {
			return super.performKeyEquivalent(with: event)
		}
		switch BarKeys.edit(key: event.charactersIgnoringModifiers ?? "", modifiers: event.modifierFlags) {
		case .copy?: copy(nil)
		case .selectAll?: selectAll(nil)
		case nil: return super.performKeyEquivalent(with: event)
		default: return bar?.onStrayKey(event) ?? false
		}
		return true
	}

	override func keyDown(with event: NSEvent) {
		if event.modifierFlags.contains(.command) || !(bar?.onStrayKey(event) ?? false) { super.keyDown(with: event) }
	}

	override func cancelOperation(_ sender: Any?) { bar?.onCancel() }

	override func setSelectedRanges(
		_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
	) {
		super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
		bar?.onSelectionChange(selectedRange().length > 0)
	}

	override func viewDidMoveToWindow() {
		super.viewDidMoveToWindow()
		if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
		resignObserver = nil
		guard let window else { return }
		resignObserver = NotificationCenter.default.addObserver(
			forName: NSWindow.didResignKeyNotification, object: window, queue: .main
		) { [weak self] _ in
			guard let self, self.selectedRange().length > 0 else { return }
			self.setSelectedRange(NSRange(location: 0, length: 0))
		}
	}

	override func removeFromSuperview() {
		if selectedRange().length > 0 { bar?.onSelectionChange(false) }
		super.removeFromSuperview()
	}

	deinit {
		if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
	}
}

/// The reply in the voice bar: selectable and copyable, scrolling once it's taller than `maxHeight`.
struct SelectableReplyText: NSViewRepresentable {
	let text: NSAttributedString
	let maxHeight: CGFloat
	@Binding var isScrolling: Bool

	func makeNSView(context: Context) -> NSScrollView {
		let scroll = NSScrollView()
		scroll.drawsBackground = false
		scroll.hasVerticalScroller = true
		scroll.autohidesScrollers = true
		scroll.scrollerStyle = .overlay
		scroll.verticalScrollElasticity = .none
		scroll.automaticallyAdjustsContentInsets = false
		let view = ReplyTextView()
		view.isEditable = false
		view.isSelectable = true
		view.isRichText = true
		view.drawsBackground = false
		view.textContainerInset = .zero
		view.textContainer?.lineFragmentPadding = 0
		view.textContainer?.widthTracksTextView = true
		view.isVerticallyResizable = true
		view.isHorizontallyResizable = false
		view.autoresizingMask = [.width]
		view.selectedTextAttributes = [.backgroundColor: NSColor.white.withAlphaComponent(0.28)]
		view.textStorage?.setAttributedString(text)
		scroll.documentView = view
		return scroll
	}

	func updateNSView(_ scroll: NSScrollView, context: Context) {
		guard let view = scroll.documentView as? ReplyTextView, let storage = view.textStorage else { return }
		if !storage.isEqual(to: text) { storage.setAttributedString(text) }
	}

	@available(macOS 13.0, *)
	func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
		let width = proposal.width ?? 400
		let height = Self.height(of: text, width: width)
		let scrolls = height > maxHeight + 0.5
		scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: scrolls ? 14 : 0, right: 0)
		if scrolls != isScrolling { DispatchQueue.main.async { isScrolling = scrolls } }
		return CGSize(width: width, height: min(ceil(height), maxHeight))
	}

	static func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
		let storage = NSTextStorage(attributedString: text)
		let layout = NSLayoutManager()
		let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
		container.lineFragmentPadding = 0
		layout.addTextContainer(container)
		storage.addLayoutManager(layout)
		layout.ensureLayout(for: container)
		return layout.usedRect(for: container).height
	}
}
