import Foundation
import Security

public protocol TokenStore: AnyObject {
	func load() -> String?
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

	public func load() -> String? {
		var request = query
		request[kSecReturnData as String] = true
		request[kSecMatchLimit as String] = kSecMatchLimitOne
		var result: AnyObject?
		guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data
		else { return nil }
		return String(data: data, encoding: .utf8)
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
	public func load() -> String? { token }
	public func save(_ token: String) -> Bool {
		self.token = token
		return true
	}
}

public final class TokenVault {
	private let store: TokenStore
	private let lock = NSLock()
	private var cached: String?

	public init(store: TokenStore) { self.store = store }

	public static func generate() -> String {
		var bytes = [UInt8](repeating: 0, count: 32)
		let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
		precondition(status == errSecSuccess, "no secure randomness")
		return Data(bytes).base64EncodedString()
			.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: "=", with: "")
	}

	public func token() -> String? {
		lock.lock()
		defer { lock.unlock() }
		if let cached { return cached }
		if let stored = store.load(), stored.count >= 32 {
			cached = stored
			return stored
		}
		let fresh = Self.generate()
		guard store.save(fresh) else { return nil }
		cached = fresh
		return fresh
	}

	@discardableResult
	public func regenerate() -> String? {
		lock.lock()
		defer { lock.unlock() }
		let fresh = Self.generate()
		guard store.save(fresh) else { return nil }
		cached = fresh
		return fresh
	}

	public func isValid(header: String?) -> Bool {
		guard let expected = token(), let header, header.hasPrefix("Bearer ") else { return false }
		return ConstantTime.equal(String(header.dropFirst(7)), expected)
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
