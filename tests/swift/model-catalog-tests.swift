import Foundation
import Testing

@testable import Bol

struct ModelCatalogTests {
	@Test func buildsFriendlyEntriesFromClaudeCode() throws {
		let catalog = try #require(
			ModelCatalog(reported: [
				.init(
					id: "claude-opus-5-5", displayName: "Opus",
					description: "Opus 5.5 · Best for everyday, complex tasks",
					isRecommended: true),
				.init(
					id: "claude-sonnet-5-5", displayName: "Sonnet",
					description: "Sonnet 5.5 · Efficient for routine tasks"),
				.init(id: "claude-sonnet-5-5", displayName: "Sonnet", description: "duplicate"),
				.init(id: "claude-next-7-0", displayName: "Next", description: "A new model"),
				.init(id: "claude-opus-4-5-20251101", displayName: "Opus 4.5", description: ""),
			]))
		#expect(
			catalog.entries == [
				.init(
					id: "claude-opus-5-5", title: "Claude Opus 5.5",
					subtitle: "Recommended · Best for everyday, complex tasks"),
				.init(id: "claude-sonnet-5-5", title: "Claude Sonnet 5.5", subtitle: "Efficient for routine tasks"),
				.init(id: "claude-next-7-0", title: "Claude Next 7.0", subtitle: "A new model"),
				.init(id: "claude-opus-4-5-20251101", title: "Claude Opus 4.5", subtitle: ""),
			])
	}

	@Test func ignoresAnEmptyReport() {
		#expect(ModelCatalog(reported: []) == nil)
	}

	@Test func keepsTheSelectedModelWhenItIsNoLongerListed() {
		let options = ModelCatalog.builtIn.options(selected: ClaudeModel(rawValue: "claude-retired-4-1-20250805"))
		#expect(options.count == ModelCatalog.builtIn.entries.count + 1)
		#expect(options.last?.title == "Claude Retired 4.1")
		#expect(ModelCatalog.builtIn.options(selected: .opus) == ModelCatalog.builtIn.entries)
	}

	@Test func titlesFromIds() {
		#expect(ModelCatalog.title(id: "claude-haiku-5-5") == "Claude Haiku 5.5")
		#expect(ModelCatalog.title(id: "claude-3-5-sonnet-20241022") == "Claude Sonnet 3.5")
		#expect(ModelCatalog.title(id: "opus") == "opus")
	}

	@Test func cachesOnDiskAndFallsBackToBuiltIn() throws {
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("models-\(UUID().uuidString).json")
		defer { try? FileManager.default.removeItem(at: file) }
		#expect(ModelCatalog.load(file: file) == .builtIn)
		let catalog = ModelCatalog(entries: [.init(id: "claude-new-6", title: "Claude New 6", subtitle: "")])
		catalog.save(file: file)
		#expect(ModelCatalog.load(file: file) == catalog)
		try Data("not json".utf8).write(to: file)
		#expect(ModelCatalog.load(file: file) == .builtIn)
	}
}
