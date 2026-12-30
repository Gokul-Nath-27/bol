import Foundation

/// What the brain last decided about the accounts: the one in use, why, and each account's state.
struct AccountsReport: Decodable, Equatable {
	enum Status: String, Decodable {
		case ok, limited, signedOut, disabled

		init(from decoder: Decoder) throws {
			self = Status(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .ok
		}
	}

	struct Entry: Decodable, Equatable {
		let id: String
		let status: Status
		let limitedUntil: Date?

		private enum CodingKeys: String, CodingKey { case id, status, limitedUntil }

		init(id: String, status: Status, limitedUntil: Date? = nil) {
			self.id = id
			self.status = status
			self.limitedUntil = limitedUntil
		}

		init(from decoder: Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			id = try c.decode(String.self, forKey: .id)
			status = try c.decode(Status.self, forKey: .status)
			limitedUntil = AccountsReport.date(try c.decodeIfPresent(String.self, forKey: .limitedUntil))
		}
	}

	let active: String?
	let reason: String
	let isAllLimited: Bool
	let resumesAt: Date?
	let accounts: [Entry]

	private enum CodingKeys: String, CodingKey { case active, reason, isAllLimited, resumesAt, accounts }

	init(active: String?, reason: String, isAllLimited: Bool = false, resumesAt: Date? = nil, accounts: [Entry]) {
		self.active = active
		self.reason = reason
		self.isAllLimited = isAllLimited
		self.resumesAt = resumesAt
		self.accounts = accounts
	}

	init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: CodingKeys.self)
		active = try c.decodeIfPresent(String.self, forKey: .active)
		reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
		isAllLimited = try c.decodeIfPresent(Bool.self, forKey: .isAllLimited) ?? false
		resumesAt = AccountsReport.date(try c.decodeIfPresent(String.self, forKey: .resumesAt))
		accounts = try c.decodeIfPresent([Entry].self, forKey: .accounts) ?? []
	}

	func entry(id: String) -> Entry? { accounts.first { $0.id == id } }

	static func date(_ text: String?) -> Date? {
		guard let text else { return nil }
		let fractional = ISO8601DateFormatter()
		fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
		return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
	}

	static func clock(_ date: Date, now: Date = Date()) -> String {
		let style = DateFormatter()
		if Calendar.current.isDate(date, inSameDayAs: now) {
			style.timeStyle = .short
		} else {
			style.dateFormat = "EEE h:mm a"
		}
		return style.string(from: date)
	}
}
