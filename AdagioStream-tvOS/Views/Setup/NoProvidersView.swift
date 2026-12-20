import SwiftUI

struct NoProvidersView: View {
    @EnvironmentObject private var providerManager: ProviderManager

    var body: some View {
        VStack(spacing: 32) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 96))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(providerManager.accountsProblem == nil ? "No Providers Configured" : "Can't Read Accounts")
                .font(.title)

            VStack(spacing: 8) {
                if let problem = providerManager.accountsProblem {
                    Text(problem.message(for: "saved accounts"))
                } else {
                    Text("Add providers on your iPhone or iPad.")
                    Text("They'll sync to this Apple TV via iCloud Keychain.")
                }
            }
            .font(.title3)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

            if providerManager.accountsProblem == .locked {
                Button("Try Again") { Task { await providerManager.loadChannels() } }
            }
        }
        .padding(80)
    }
}
