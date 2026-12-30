import Foundation

public enum JSONValue: Codable, Equatable, Sendable {
	case null
	case bool(Bool)
	case number(Double)
	case string(String)
	case array([JSONValue])
	case object([String: JSONValue])

	public init(from decoder: Decoder) throws {
		let c = try decoder.singleValueContainer()
		if c.decodeNil() {
			self = .null
		} else if let value = try? c.decode(Bool.self) {
			self = .bool(value)
		} else if let value = try? c.decode(Double.self) {
			self = .number(value)
		} else if let value = try? c.decode(String.self) {
			self = .string(value)
		} else if let value = try? c.decode([JSONValue].self) {
			self = .array(value)
		} else {
			self = .object(try c.decode([String: JSONValue].self))
		}
	}

	public func encode(to encoder: Encoder) throws {
		var c = encoder.singleValueContainer()
		switch self {
		case .null: try c.encodeNil()
		case .bool(let value): try c.encode(value)
		case .number(let value): try c.encode(value)
		case .string(let value): try c.encode(value)
		case .array(let value): try c.encode(value)
		case .object(let value): try c.encode(value)
		}
	}

	public subscript(key: String) -> JSONValue? {
		if case .object(let fields) = self { return fields[key] }
		return nil
	}

	public var string: String? {
		if case .string(let value) = self { return value }
		return nil
	}

	public var compactText: String {
		guard let data = try? RemoteJSON.encoder.encode(self) else { return "" }
		return String(decoding: data, as: UTF8.self)
	}
}
