import Foundation

/// The Claude models Bol offers: the active account's live catalogue from the Models API. The brain reports
/// them at startup and when Settings opens; the last list is kept in ~/.bol/models.json, and a built-in list covers
/// a first run without one.
struct ModelCatalog: Codable, Equatable {
	struct Entry: Codable, Equatable, Identifiable {
		let id: String
		let title: String
		let subtitle: String
	}

	/// A model as the brain reports it ("Opus 5.5 · Best for everyday, complex tasks", or no description).
	struct Reported: Decodable, Equatable {
		let id: String
		let displayName: String
		let description: String
		var isRecommended: Bool? = nil
	}

	private(set) var entries: [Entry]

	static let builtIn = ModelCatalog(entries: [
		Entry(id: "claude-opus-5-6", title: "Claude Opus 5.6", subtitle: ""),
		Entry(
			id: "claude-opus-5-5", title: "Claude Opus 5.5", subtitle: "Recommended · Best for everyday, complex tasks"),
		Entry(id: "claude-fable-5-2", title: "Claude Fable 5.2", subtitle: "Most capable for your hardest tasks"),
		Entry(id: "claude-sonnet-5-6", title: "Claude Sonnet 5.6", subtitle: ""),
		Entry(id: "claude-sonnet-5-5", title: "Claude Sonnet 5.5", subtitle: "Efficient for routine tasks"),
		Entry(id: "claude-haiku-5-5", title: "Claude Haiku 5.5", subtitle: "Fastest for quick answers"),
	])

	init(entries: [Entry]) { self.entries = entries }

	/// Nil when nothing usable was reported, so the previous list stays.
	init?(reported: [Reported]) {
		var seen = Set<String>()
		let entries = reported.compactMap { model -> Entry? in
			guard !model.id.isEmpty, seen.insert(model.id).inserted else { return nil }
			return Self.entry(model: model)
		}
		guard !entries.isEmpty else { return nil }
		self.entries = entries
	}

	/// Every listed model, plus the selected one when it is no longer listed.
	func options(selected: ClaudeModel) -> [Entry] {
		guard !entries.contains(where: { $0.id == selected.rawValue }) else { return entries }
		return entries + [
			Entry(id: selected.rawValue, title: Self.title(id: selected.rawValue), subtitle: "No longer listed")
		]
	}

	static func load(file: URL = Constants.modelsFile) -> ModelCatalog {
		guard let data = try? Data(contentsOf: file),
			let cached = try? JSONDecoder().decode(ModelCatalog.self, from: data), !cached.entries.isEmpty
		else { return .builtIn }
		return cached
	}

	func save(file: URL = Constants.modelsFile) {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
		do {
			try encoder.encode(self).write(to: file, options: .atomic)
		} catch {
			Log.info(message: "models: couldn't save \(error)")
		}
	}

	private static func entry(model: Reported) -> Entry {
		let parts = model.description.components(separatedBy: " · ")
		let hasName = parts.count > 1 && !parts[0].isEmpty
		let title =
			hasName
			? (parts[0].hasPrefix("Claude") ? parts[0] : "Claude \(parts[0])")
			: model.id.hasPrefix("claude-") ? title(id: model.id) : model.displayName
		let detail = hasName ? parts.dropFirst().joined(separator: " · ") : model.description
		let subtitle =
			model.isRecommended == true ? (detail.isEmpty ? "Recommended" : "Recommended · \(detail)") : detail
		return Entry(id: model.id, title: title, subtitle: subtitle)
	}

	/// "claude-opus-5-5" → "Claude Opus 5.5"; a date suffix is dropped and an id that isn't Claude's is kept.
	static func title(id: String) -> String {
		guard id.hasPrefix("claude-") else { return id }
		let tokens = id.dropFirst("claude-".count).split(separator: "-").map(String.init)
		let words = tokens.filter { $0.first?.isLetter == true }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
		let numbers = tokens.filter { $0.allSatisfy(\.isNumber) && $0.count < 8 }
		return (["Claude"] + words + (numbers.isEmpty ? [] : [numbers.joined(separator: ".")])).joined(separator: " ")
	}
}
