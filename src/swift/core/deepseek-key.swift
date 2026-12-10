import Foundation
import Security

/// The DeepSeek API key, kept in the macOS Keychain (never in config.json or logs). Only the app reads it and
/// hands it to the brain over its stdin pipe.
enum DeepSeekKey {
	private static let service = "com.agentbol.bol.deepseek"
	private static let account = "api-key"

	private static var query: [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
		]
	}

	static func load() -> String? {
		var q = query
		q[kSecReturnData as String] = true
		q[kSecMatchLimit as String] = kSecMatchLimitOne
		var out: CFTypeRef?
		guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
		let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
		return key.isEmpty ? nil : key
	}

	@discardableResult
	static func save(_ key: String) -> Bool {
		let data = Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
		let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
		if update == errSecSuccess { return true }
		var add = query
		add[kSecValueData as String] = data
		return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
	}
}
