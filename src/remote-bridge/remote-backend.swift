import Foundation

@MainActor
public protocol RemoteBackend: AnyObject {
	func status() -> StatusDTO
	func send(text: String, files: [URL])
	func interrupt()
	func tasks() -> [TaskDTO]
	func task(id: String) -> TaskDetailDTO?
	func stop(taskId: String) -> Bool
	func message(taskId: String, text: String) -> Bool
	func inbox(unreadOnly: Bool) -> [InboxItemDTO]
	func dismiss(inboxId: String) -> Bool
}
