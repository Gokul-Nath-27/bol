import Foundation

public final class AttachmentStore {
	private let directory: URL
	private let lock = NSLock()
	private var known: [String: URL] = [:]

	public init(directory: URL) { self.directory = directory }

	public static func safeName(_ raw: String?) -> String {
		let decoded = raw?.removingPercentEncoding ?? raw ?? ""
		let base = (decoded as NSString).lastPathComponent
		let cleaned = String(base.unicodeScalars.filter { $0.value >= 32 && $0 != "/" && $0 != "\\" && $0 != ":" })
			.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
		return cleaned.isEmpty ? "attachment" : String(cleaned.prefix(120))
	}

	public func save(data: Data, name: String?) throws -> AttachmentDTO {
		let id = UUID().uuidString.lowercased()
		let safe = Self.safeName(name)
		let folder = directory.appendingPathComponent(id, isDirectory: true)
		try FileManager.default.createDirectory(
			at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		let file = folder.appendingPathComponent(safe)
		try data.write(to: file, options: .atomic)
		try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
		lock.lock()
		known[id] = file
		lock.unlock()
		return AttachmentDTO(id: id, name: safe, bytes: data.count)
	}

	public func files(ids: [String]) -> [URL]? {
		lock.lock()
		defer { lock.unlock() }
		let urls = ids.compactMap { known[$0] }
		return urls.count == ids.count ? urls : nil
	}
}
