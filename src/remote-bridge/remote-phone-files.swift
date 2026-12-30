import CryptoKit
import Foundation
import UniformTypeIdentifiers

public enum PhoneFileError: Error, Equatable, CustomStringConvertible {
	case missing(String)
	case notAFile(String)
	case tooLarge(Int)

	public var description: String {
		switch self {
		case .missing(let path): return "There's no file at \(path)."
		case .notAFile(let path): return "\(path) is a folder, not a file."
		case .tooLarge(let bytes): return "The file is \(bytes / 1_048_576) MB; the limit is 200 MB."
		}
	}
}

struct PhoneFileLink {
	let url: URL
	let offer: PhoneFileOfferDTO
	let expiresAt: Int64
}

final class PhoneFileLinks {
	private let lock = NSLock()
	private var links: [String: PhoneFileLink] = [:]
	private let lifetimeMs: Int64
	private let clock: () -> Int64

	init(lifetimeMs: Int64 = 600_000, clock: @escaping () -> Int64 = RemoteClock.nowMs) {
		self.lifetimeMs = lifetimeMs
		self.clock = clock
	}

	func offer(path: String) throws -> PhoneFileOfferDTO {
		let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
		var isDirectory: ObjCBool = false
		guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
			throw PhoneFileError.missing(path)
		}
		guard !isDirectory.boolValue else { throw PhoneFileError.notAFile(path) }
		let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
		guard bytes <= PhoneAPI.maxFileBytes else { throw PhoneFileError.tooLarge(bytes) }
		let offer = PhoneFileOfferDTO(
			fileId: "f-" + UUID().uuidString.lowercased(), name: AttachmentStore.safeName(url.lastPathComponent),
			mime: Self.mime(for: url), bytes: bytes, sha256: try Self.sha256(of: url))
		lock.lock()
		let now = clock()
		links = links.filter { $0.value.expiresAt > now }
		links[offer.fileId] = PhoneFileLink(url: url, offer: offer, expiresAt: now + lifetimeMs)
		lock.unlock()
		return offer
	}

	func take(id: String) -> PhoneFileLink? {
		lock.lock()
		defer { lock.unlock() }
		guard let link = links.removeValue(forKey: id), link.expiresAt > clock() else { return nil }
		return link
	}

	static func mime(for url: URL) -> String {
		UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
	}

	static func sha256(of url: URL) throws -> String {
		let handle = try FileHandle(forReadingFrom: url)
		defer { try? handle.close() }
		var hasher = SHA256()
		while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
		return hasher.finalize().map { String(format: "%02x", $0) }.joined()
	}

	static func chunks(of url: URL) throws -> AsyncThrowingStream<Data, Error> {
		let handle = try FileHandle(forReadingFrom: url)
		return AsyncThrowingStream(unfolding: {
			guard let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty else {
				try? handle.close()
				return nil
			}
			return chunk
		})
	}
}
