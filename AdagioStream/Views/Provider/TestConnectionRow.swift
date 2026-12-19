import SwiftUI

/// The Test Connection button and its result, shared by the Navidrome and
/// Audiobookshelf forms in Settings and first-run setup (parity-t68.11).
/// It only reads the form's fields; it never saves or changes an account.
struct TestConnectionRow: View {
    @ObservedObject var model: ConnectionTestModel
    let target: ConnectionTester.Target
    let host: String
    let username: String
    let password: String

    /// Any change to a tested field (or the account type) drops the result and
    /// cancels a running test. The display name is deliberately not part of this.
    private struct Inputs: Equatable {
        let target: ConnectionTester.Target
        let host: String, username: String, password: String
    }

    private var inputs: Inputs {
        Inputs(target: target, host: host, username: username, password: password)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Test Connection") { run() }
                .buttonStyle(.borderless)
                .disabled(model.isTesting || !ConnectionTester.canTest(host: host, username: username, password: password))
            status
        }
        .onChange(of: inputs) { _, _ in model.reset() }
        .onDisappear { model.reset() }
        .onChange(of: model.state) { _, state in announce(state) }
    }

    @ViewBuilder
    private var status: some View {
        switch model.state {
        case .idle:
            EmptyView()
        case .testing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Testing…").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .success:
            Label {
                Text("Connection successful")
            } icon: {
                Image(systemName: "checkmark.circle.fill").accessibilityHidden(true)
            }
            .foregroundStyle(.green)
            .font(.footnote)
        case .failure(let message):
            Label {
                Text(message)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
            }
            .foregroundStyle(.red)
            .font(.footnote)
        }
    }

    private func run() {
        guard let url = ProviderFormValidation.trimmedURL(host) else { return }
        let (target, username, password) = (target, username, password)
        model.start {
            try await ConnectionTester.test(target, host: url, username: username, password: password)
        }
    }

    /// One announcement per result, so VoiceOver users hear the outcome without
    /// having to find the row.
    private func announce(_ state: ConnectionTestModel.State) {
        switch state {
        case .success: AccessibilityNotification.Announcement("Connection successful").post()
        case .failure(let message): AccessibilityNotification.Announcement(message).post()
        case .idle, .testing: break
        }
    }
}
