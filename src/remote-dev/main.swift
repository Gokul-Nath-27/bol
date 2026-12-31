import Foundation
import RemoteBridge

@MainActor
final class FakeBackend: RemoteBackend {
	var bridge: RemoteBridge?
	private var items = [
		InboxItemDTO(
			id: "i1", taskId: "t2", name: "Weekly report", text: "The report is ready.", isError: false,
			state: "unread", createdAt: RemoteClock.nowMs() - 60_000)
	]
	private var running = [
		TaskDTO(
			id: "t1", name: "Build the icon", state: "running", step: "Drawing", question: "",
			startedAt: RemoteClock.nowMs() - 30_000, activityAt: RemoteClock.nowMs(), tokens: 1200, costUsd: 0.04,
			isUnread: false),
		TaskDTO(
			id: "t2", name: "Weekly report", state: "done", step: "Done", question: "",
			startedAt: RemoteClock.nowMs() - 900_000, activityAt: RemoteClock.nowMs() - 60_000, tokens: 9000,
			costUsd: 0.5, isUnread: true),
	]

	func status() -> StatusDTO {
		StatusDTO(version: "dev", brain: "ready", runningTasks: 1, unread: items.count)
	}

	func send(text: String, files: [URL]) {
		let names = files.map(\.lastPathComponent).joined(separator: ", ")
		Task { @MainActor in
			bridge?.publishActivity(label: "Thinking")
			try? await Task.sleep(nanoseconds: 700_000_000)
			bridge?.publishNarration(text: "Looking at that.")
			try? await Task.sleep(nanoseconds: 700_000_000)
			bridge?.publishReply(
				text: "You said: \(text)" + (names.isEmpty ? "" : " (files: \(names))"), isError: false,
				delegated: false)
		}
	}

	func interrupt() {}
	func tasks() -> [TaskDTO] { running }
	func task(id: String) -> TaskDetailDTO? {
		running.first { $0.id == id }.map {
			TaskDetailDTO(task: $0, result: $0.state == "done" ? "The report is ready." : nil)
		}
	}
	func stop(taskId: String) -> Bool {
		guard let index = running.firstIndex(where: { $0.id == taskId }) else { return false }
		running[index].state = "failed"
		bridge?.publishTask(running[index])
		return true
	}
	func message(taskId: String, text: String) -> Bool { running.contains { $0.id == taskId } }
	func inbox(unreadOnly: Bool) -> [InboxItemDTO] { items }
	func dismiss(inboxId: String) -> Bool {
		let had = items.contains { $0.id == inboxId }
		items.removeAll { $0.id == inboxId }
		return had
	}
}

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
let port = UInt16(arguments.dropFirst().first ?? "") ?? 18765
let tokenFile = arguments.dropFirst(2).first

MainActor.assumeIsolated {
	let vault = TokenVault(
		store: MemoryTokenStore(
			token: tokenFile.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.trimmingCharacters(
				in: .whitespacesAndNewlines)))
	let backend = FakeBackend()
	let bridge = RemoteBridge(
		backend: backend, vault: vault,
		uploadsDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("bol-remote-dev-uploads"),
		log: { print($0) })
	backend.bridge = bridge
	bridge.start(port: port)
	print("bol-remote-dev on port \(port)")
	Task { print("pairing: \((try? await bridge.pairingURI(name: "dev").get()) ?? "-")") }
	print("phone: type `<tool> <json args>`, e.g. phone_open_app {\"name\":\"YouTube\"}")
	bridge.phone.onChange = { print("phone: \($0.isConnected ? "linked, \($0.tools.map(\.name))" : "offline")") }
	let phone = bridge.phone
	Thread.detachNewThread {
		while let line = readLine() {
			let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
			guard let tool = parts.first else { continue }
			let args = parts.count > 1 ? (try? JSONDecoder().decode(JSONValue.self, from: Data(parts[1].utf8))) : nil
			Task {
				let outcome = await phone.run(tool: tool, version: 1, args: args ?? .object([:]))
				if let image = outcome.image, let folder = ProcessInfo.processInfo.environment["BOL_DEV_SHOTS"] {
					let file = URL(fileURLWithPath: folder).appendingPathComponent("\(RemoteClock.nowMs()).jpg")
					try? Data(base64Encoded: image)?.write(to: file)
				}
				print("phone \(tool): \(outcome.isError ? "error: " : "")\(outcome.text)")
			}
		}
	}
}
RunLoop.main.run()
