import CryptoKit
import Foundation
import Security

public enum TokenRead: Equatable {
	case found(String)
	case missing
	case failed(OSStatus)
}

public protocol TokenStore: AnyObject {
	func read(isInteractive: Bool) -> TokenRead
	func save(_ token: String) -> Bool
}

public final class KeychainTokenStore: TokenStore {
	private let service: String
	private let account: String

	public init(service: String = "com.agentbol.bol.remote", account: String = "token") {
		self.service = service
		self.account = account
	}

	private var query: [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
			kSecAttrAccount as String: account,
		]
	}

	public func read(isInteractive: Bool) -> TokenRead {
		var request = query
		request[kSecReturnData as String] = true
		request[kSecMatchLimit as String] = kSecMatchLimitOne
		var result: AnyObject?
		if !isInteractive { SecKeychainSetUserInteractionAllowed(false) }
		let status = SecItemCopyMatching(request as CFDictionary, &result)
		if !isInteractive { SecKeychainSetUserInteractionAllowed(true) }
		if status == errSecItemNotFound { return .missing }
		guard status == errSecSuccess else { return .failed(status) }
		guard let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
			return .failed(errSecDecode)
		}
		return .found(token)
	}

	public func save(_ token: String) -> Bool {
		let data = Data(token.utf8)
		let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
		if update == errSecSuccess { return true }
		var add = query
		add[kSecValueData as String] = data
		add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
		return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
	}
}

public final class MemoryTokenStore: TokenStore {
	private var token: String?
	public init(token: String? = nil) { self.token = token }
	public func read(isInteractive: Bool) -> TokenRead { token.map(TokenRead.found) ?? .missing }
	public func save(_ token: String) -> Bool {
		self.token = token
		return true
	}
}

/// The Keychain ties an item to one build of a locally signed app, so checking requests against it would
/// break after every reinstall. A digest of the random 256-bit token is enough to check them and reveals nothing.
public final class TokenDigestFile {
	private let url: URL

	public init(url: URL) { self.url = url }

	static func digest(of token: String) -> String {
		SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
	}

	func load() -> String? {
		guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
		let digest = text.trimmingCharacters(in: .whitespacesAndNewlines)
		return digest.count == 64 ? digest : nil
	}

	func save(_ digest: String) -> Bool {
		let files = FileManager.default
		let staged = url.appendingPathExtension("new")
		try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		guard files.createFile(atPath: staged.path, contents: Data(digest.utf8), attributes: [.posixPermissions: 0o600])
		else { return false }
		return rename(staged.path, url.path) == 0
	}
}

public enum TokenProblem: Error, Equatable {
	case keychainRefused(OSStatus)
	case tokenLost
	case saveFailed

	public var message: String {
		switch self {
		case .keychainRefused:
			return "macOS didn't let Bol read the pairing code. Try again and choose Always Allow."
		case .tokenLost: return "The saved pairing code is gone from the Keychain. Regenerate it to pair a phone."
		case .saveFailed: return "The new pairing code couldn't be saved in the Keychain."
		}
	}
}

public final class TokenVault {
	enum Check: Equatable { case valid, invalid, unavailable }

	static let minimumLength = 32

	private let store: TokenStore
	private let digestFile: TokenDigestFile?
	private let log: (String) -> Void
	private let keychain = NSLock()
	private let state = NSLock()
	private var cached: String?
	private var digest: String?
	private var hasLoggedFailure = false

	public init(store: TokenStore, digestFile: TokenDigestFile? = nil, log: @escaping (String) -> Void = { _ in }) {
		self.store = store
		self.digestFile = digestFile
		self.log = log
		digest = digestFile?.load()
	}

	public static func generate() -> String {
		var bytes = [UInt8](repeating: 0, count: 32)
		let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
		precondition(status == errSecSuccess, "no secure randomness")
		return Data(bytes).base64EncodedString()
			.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: "=", with: "")
	}

	/// May show a Keychain prompt and wait for the answer: never call it on the main thread.
	public func token() -> Result<String, TokenProblem> {
		keychain.lock()
		defer { keychain.unlock() }
		if let cached = state.withLock({ cached }) { return .success(cached) }
		switch store.read(isInteractive: true) {
		case .found(let stored) where stored.count >= Self.minimumLength:
			remember(stored)
			return .success(stored)
		case .failed(let status):
			logFailure(status)
			return .failure(.keychainRefused(status))
		case .missing, .found:
			guard state.withLock({ digest }) == nil else { return .failure(.tokenLost) }
			return replace()
		}
	}

	@discardableResult
	public func regenerate() -> Result<String, TokenProblem> {
		keychain.lock()
		defer { keychain.unlock() }
		return replace()
	}

	func check(header: String?) -> Check {
		guard let header, header.hasPrefix("Bearer ") else { return .invalid }
		let offered = TokenDigestFile.digest(of: String(header.dropFirst(7)))
		if let digest = state.withLock({ digest }) {
			return ConstantTime.equal(offered, digest) ? .valid : .invalid
		}
		guard keychain.try() else { return .unavailable }
		defer { keychain.unlock() }
		switch store.read(isInteractive: false) {
		case .found(let stored) where stored.count >= Self.minimumLength:
			remember(stored)
			return ConstantTime.equal(offered, TokenDigestFile.digest(of: stored)) ? .valid : .invalid
		case .failed(let status):
			logFailure(status)
			return .unavailable
		case .missing, .found:
			return .invalid
		}
	}

	private func replace() -> Result<String, TokenProblem> {
		let fresh = Self.generate()
		guard store.save(fresh) else { return .failure(.saveFailed) }
		remember(fresh)
		return .success(fresh)
	}

	private func remember(_ token: String) {
		let fresh = TokenDigestFile.digest(of: token)
		let isNew = state.withLock {
			cached = token
			defer { digest = fresh }
			return digest != fresh
		}
		if isNew, let digestFile, !digestFile.save(fresh) { log("remote: couldn't save the token's digest") }
	}

	private func logFailure(_ status: OSStatus) {
		let isFirst = state.withLock {
			defer { hasLoggedFailure = true }
			return !hasLoggedFailure
		}
		if isFirst { log("remote: the Keychain refused the pairing token (\(status)); keeping it as it is") }
	}
}

public enum ConstantTime {
	public static func equal(_ a: String, _ b: String) -> Bool {
		let x = Array(a.utf8)
		let y = Array(b.utf8)
		var diff = UInt8(truncatingIfNeeded: x.count ^ y.count)
		for i in 0..<max(x.count, y.count) {
			diff |= (i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0)
		}
		return diff == 0
	}
}
