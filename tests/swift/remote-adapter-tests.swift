import Foundation
import RemoteBridge
import Testing

@testable import Bol

@Suite struct RemoteAdapterTests {
	@Test func remoteIsOffByDefaultAndSurvivesAnOldConfig() throws {
		#expect(Config().isRemoteEnabled == false)
		#expect(Config().remotePort == RemoteAPI.defaultPort)
		let old = try Config.decoded(data: Data("{}".utf8))
		#expect(old.isRemoteEnabled == false)
	}

	@Test func aTaskMapsToItsWireShape() {
		var task = MissionTask(id: "t1", name: "Icon", now: Date(timeIntervalSince1970: 100))
		task.state = .needsInput
		task.question = "Which colour?"
		task.tokens = 12
		task.isUnread = true
		let dto = RemoteAdapter.dto(task: task)
		#expect(dto.id == "t1" && dto.state == "needs_input" && dto.question == "Which colour?")
		#expect(dto.startedAt == 100_000 && dto.tokens == 12 && dto.isUnread)
	}

	@Test func anInboxItemMapsToItsWireShape() {
		let item = InboxItem(
			id: "i", taskId: "t", name: "Icon", text: "Done", isError: true, createdAt: Date(timeIntervalSince1970: 5),
			state: .heard)
		let dto = RemoteAdapter.dto(item: item)
		#expect(
			dto
				== InboxItemDTO(
					id: "i", taskId: "t", name: "Icon", text: "Done", isError: true, state: "heard", createdAt: 5000))
	}
}
