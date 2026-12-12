import AppKit
import SwiftUI

/// The "2 updates" pill: it stays on screen above the voice bar for as long as anything is unread, however
/// often the bar itself comes and goes. Red when any of it is an error. Click it to open the list.
struct InboxBadgeView: View {
	@ObservedObject var model: InboxModel
	var onClick: () -> Void = {}

	var body: some View {
		Button(action: onClick) {
			HStack(spacing: 6) {
				Image(systemName: model.hasError ? "exclamationmark.triangle.fill" : "tray.full.fill")
					.font(.system(size: 11, weight: .semibold))
				Text(model.title).font(.system(size: 12, weight: .semibold))
			}
			.foregroundStyle(.white)
			.padding(.horizontal, 12)
			.padding(.vertical, 6)
			.background(
				Capsule().fill(
					model.hasError ? Color(red: 0.86, green: 0.2, blue: 0.22) : Color(red: 0.4, green: 0.3, blue: 0.85))
			)
			.overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
			.shadow(color: .black.opacity(0.3), radius: 8, y: 3)
		}
		.buttonStyle(.plain)
		.help("Show the updates waiting for you")
		.padding(10)  // room for the shadow
		.environment(\.colorScheme, .dark)
	}
}

/// The badge's own small window, so it can outlive the voice bar's auto-hide.
final class InboxBadge {
	private let panel: NSPanel
	private let host: NSHostingView<InboxBadgeView>
	private let model: InboxModel
	private weak var hud: HUD?
	private var tracker: Timer?
	private var lastLogged = ""

	/// Whether the pill is on screen right now.
	var isVisible: Bool { panel.isVisible }

	init(model: InboxModel, hud: HUD) {
		self.model = model
		self.hud = hud
		panel = NSPanel(
			contentRect: NSRect(x: 0, y: 0, width: 160, height: 44),
			styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
		host = NSHostingView(rootView: InboxBadgeView(model: model, onClick: { model.onShowList() }))
		panel.contentView = host
		panel.isFloatingPanel = true
		panel.level = .statusBar
		panel.backgroundColor = .clear
		panel.isOpaque = false
		panel.hasShadow = false
		panel.hidesOnDeactivate = false
		panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
		panel.sharingType = .readOnly
	}

	/// Shows or hides the pill for what's unread now, and sizes it to its text.
	func refresh() {
		guard model.count > 0 else {
			guard panel.isVisible else { return }
			panel.orderOut(nil)
			tracker?.invalidate()
			tracker = nil
			lastLogged = ""
			Log.info(message: "badge: hidden")
			return
		}
		host.rootView = InboxBadgeView(model: model, onClick: { [model] in model.onShowList() })
		let size = host.fittingSize
		if panel.frame.size != size { panel.setContentSize(size) }
		position()
		if lastLogged != model.title + "\(model.hasError)" {
			lastLogged = model.title + "\(model.hasError)"
			Log.info(message: "badge: \(model.title) red=\(model.hasError) visible=\(panel.isVisible)")
		}
		if !panel.isVisible {
			panel.orderFrontRegardless()

		}
		if tracker == nil {
			let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.position() }
			RunLoop.main.add(timer, forMode: .common)
			tracker = timer
		}
	}

	/// Just above the voice bar while it is up, otherwise where the bar rests.
	private func position() {
		guard let hud else { return }
		let origin = hud.origin(above: panel.frame.size)
		if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
	}
}
