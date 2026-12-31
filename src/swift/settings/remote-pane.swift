import AppKit
import RemoteBridge
import SwiftUI

struct RemotePane: View {
	@ObservedObject var model: SettingsModel
	@State private var status: RemoteBridge.Status?
	@State private var phone: PhoneStatus?
	@State private var code: String?
	@State private var problem: String?
	@State private var isWaiting = false
	@State private var isCopied = false
	private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			SettingsGroup(
				title: "Android app",
				footer:
					"Only this Mac's own address and your Tailscale address can reach it, never your Wi-Fi or the internet. Install Tailscale on both devices first."
			) {
				SettingsRow(
					"Allow the Bol Android app", icon: "iphone.gen3",
					help: "Talk to Bol and see its tasks from your phone"
				) {
					Toggle("", isOn: $model.config.isRemoteEnabled).labelsHidden().toggleStyle(.switch)
						.controlSize(.small)
				}
				if model.config.isRemoteEnabled {
					SettingsRow("Status", icon: "network") { statusView }
				}
			}
			if model.config.isRemoteEnabled {
				if let phone {
					PhoneSection(summary: PhoneSummary(status: phone, hasTailscale: status?.hasTailscale ?? true))
				}
				pairing
			}
		}
		.onAppear(perform: refresh)
		.onDisappear { code = nil }
		.onReceive(tick) { _ in refresh() }
		.animation(.easeOut(duration: 0.2), value: model.config.isRemoteEnabled)
	}

	private var pairing: some View {
		SettingsGroup(
			title: "Pair a phone",
			footer: "Open Bol on the phone and scan this. The code holds the access token: don't share it."
		) {
			if let code, let image = RemotePairing.qrImage(text: code) {
				HStack {
					Spacer()
					Image(decorative: image, scale: 1).interpolation(.none).resizable().frame(width: 200, height: 200)
						.padding(10).background(Color.white).clipShape(RoundedRectangle(cornerRadius: UI.radius))
						.accessibilityLabel("Pairing QR code")
					Spacer()
				}
				.padding(.vertical, 8)
			}
			if let problem {
				SettingsRow("Couldn't get the code", icon: "exclamationmark.triangle", help: problem) { EmptyView() }
			}
			SettingsRow(
				code != nil ? "Hide pairing code" : "Show pairing code", icon: "qrcode",
				help: status?.hasTailscale == false
					? "Tailscale isn't running here, so the code points at this Mac only" : nil
			) {
				Button(code != nil ? "Hide" : "Show") {
					if code != nil { code = nil } else { fetch { code = $0 } }
				}.buttonStyle(SubtleButtonStyle()).disabled(isWaiting)
			}
			SettingsRow("Pairing link", icon: "link", help: "For typing into the phone by hand") {
				Button(isCopied ? "Copied" : "Copy") { fetch(then: copy) }.buttonStyle(SubtleButtonStyle())
					.disabled(isWaiting)
			}
			SettingsRow(
				"New token", icon: "arrow.triangle.2.circlepath", help: "Signs the phone out until you scan again"
			) {
				Button("Regenerate") {
					code = nil
					run({ await $0.regenerateToken() }) { _ in }
				}.buttonStyle(SubtleButtonStyle()).disabled(isWaiting)
			}
		}
	}

	@ViewBuilder private var statusView: some View {
		if let status {
			if let problem = status.problem {
				StatusDot(text: problem, color: .red)
			} else if status.isRunning {
				StatusDot(
					text: status.hasTailscale
						? "Listening on port \(status.port) (Tailscale on)"
						: "Listening on this Mac only: Tailscale not found",
					color: status.hasTailscale ? .green : .orange)
			} else {
				StatusDot(text: "Starting…", color: .secondary, isSpinning: true)
			}
		}
	}

	private func refresh() {
		status = model.remote?.status()
		phone = model.remote?.phone()
	}

	private func fetch(then use: @escaping (String) -> Void) { run({ await $0.pairingURI() }, then: use) }

	private func run(
		_ work: @escaping (RemoteControl) async -> Result<String, TokenProblem>, then use: @escaping (String) -> Void
	) {
		guard let remote = model.remote else { return }
		isWaiting = true
		Task { @MainActor in
			let result = await work(remote)
			isWaiting = false
			switch result {
			case .success(let value):
				problem = nil
				use(value)
			case .failure(let failure): problem = failure.message
			}
		}
	}

	private func copy(_ uri: String) {
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(uri, forType: .string)
		isCopied = true
		DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { isCopied = false }
	}
}
