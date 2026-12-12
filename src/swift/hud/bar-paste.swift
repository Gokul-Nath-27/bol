import AppKit

/// ⌘V on the voice bar: what's on the clipboard, read the way a paste into the bar should take it.
enum BarPaste {
	enum Content: Equatable {
		/// Files copied in Finder (or anywhere that copies file URLs): attached.
		case files([URL])
		/// Text: added to the request.
		case text(String)
		/// An image with no text (a screenshot copied with ⌃⇧⌘4): saved and attached.
		case image
		case nothing
	}

	private static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff]

	/// Files win over text (Finder also copies the file names as text), and text wins over an image (apps
	/// like Pages or Word copy a picture of the selection alongside its text).
	static func content(board: NSPasteboard) -> Content {
		let types = board.types ?? []
		if types.contains(.fileURL) {
			let files =
				board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
			if !files.isEmpty { return .files(files) }
		}
		if let text = board.string(forType: .string),
			!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
		{
			return .text(text)
		}
		if types.contains(where: imageTypes.contains) || NSImage.canInit(with: board) { return .image }
		return .nothing
	}

	/// The clipboard's image saved as a PNG in the drops folder, so Claude can read it by path.
	static func saveImage(board: NSPasteboard) -> URL? {
		guard let image = NSImage(pasteboard: board) else { return nil }
		return FileDrop.save(image: image, name: "Pasted image")
	}
}
