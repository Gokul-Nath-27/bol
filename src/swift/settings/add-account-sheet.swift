import SwiftUI

/// Name it, sign in with Claude in the browser, done. Also shown while an account signs in again.
struct AddAccountSheet: View {
	@ObservedObject var model: SettingsModel
	@Binding var isPresented: Bool
	@State private var name = ""

	var body: some View {
		VStack(alignment: .leading, spacing: 16) {
			Text(title).font(.system(size: 16, weight: .semibold))
			switch model.signIn?.phase {
			case nil: form
			case .waiting?: waiting
			case .done(let email, let plan, let isDuplicate)?: done(email: email, plan: plan, isDuplicate: isDuplicate)
			case .failed(let reason)?: failed(reason: reason)
			}
		}
		.padding(22)
		.frame(width: 460)
	}

	private var title: String {
		guard let attempt = model.signIn else {
			return model.accounts.isEmpty ? "Sign in with Claude" : "Add a Claude account"
		}
		return attempt.isNew ? "Add “\(attempt.name)”" : "Sign in to \(attempt.name) again"
	}

	private var form: some View {
		VStack(alignment: .leading, spacing: 16) {
			VStack(alignment: .leading, spacing: 6) {
				Text("Name").font(UI.bodyMedium)
				Field(placeholder: AccountStore.defaultName(settings: model.config.claudeAccounts), text: $name) {
					model.addAccount(name: name)
				}
				Text("Just for you, like Work or Personal. You can change it later.")
					.font(UI.caption).foregroundStyle(.secondary)
			}
			Text("Your browser opens Claude's sign-in page. Sign in with the Claude account you want Bol to use.")
				.font(UI.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
			HStack {
				Spacer()
				Button("Cancel") { isPresented = false }.buttonStyle(SubtleButtonStyle()).keyboardShortcut(
					.cancelAction)
				Button("Sign in with Claude") { model.addAccount(name: name) }
					.buttonStyle(SubtleButtonStyle(isProminent: true)).keyboardShortcut(.defaultAction)
			}
		}
	}

	private var waiting: some View {
		VStack(alignment: .leading, spacing: 16) {
			HStack(spacing: 10) {
				ProgressView().controlSize(.small)
				Text("Waiting for you to sign in in your browser…").font(UI.body)
			}
			HStack {
				Spacer()
				Button("Cancel") { isPresented = false }.buttonStyle(SubtleButtonStyle()).keyboardShortcut(
					.cancelAction)
			}
		}
	}

	private func done(email: String?, plan: String?, isDuplicate: Bool) -> some View {
		VStack(alignment: .leading, spacing: 12) {
			Label(
				"Signed in" + [email.map { " as \($0)" }, plan.map { " · \($0)" }].compactMap { $0 }.joined(),
				systemImage: "checkmark.circle.fill"
			)
			.font(UI.body).foregroundStyle(.green)
			if isDuplicate {
				Label(
					"Another account here uses this same Claude login. They share limits, so switching between them won't help.",
					systemImage: "exclamationmark.triangle.fill"
				)
				.font(UI.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
			}
			HStack {
				Spacer()
				Button("Done") { finish() }.buttonStyle(SubtleButtonStyle(isProminent: true)).keyboardShortcut(
					.defaultAction)
			}
		}
	}

	private func failed(reason: String) -> some View {
		VStack(alignment: .leading, spacing: 12) {
			Label(reason, systemImage: "exclamationmark.triangle.fill").font(UI.body).foregroundStyle(.orange)
			HStack {
				Spacer()
				Button("Close") { isPresented = false }.buttonStyle(SubtleButtonStyle()).keyboardShortcut(.cancelAction)
				Button("Try Again") { retry() }.buttonStyle(SubtleButtonStyle(isProminent: true))
			}
		}
	}

	private func retry() {
		guard let attempt = model.signIn else { return }
		if attempt.isNew {
			model.signIn = nil
		} else {
			model.signInAgain(id: attempt.accountID)
		}
	}

	private func finish() {
		model.signIn = nil
		name = ""
		isPresented = false
	}
}
