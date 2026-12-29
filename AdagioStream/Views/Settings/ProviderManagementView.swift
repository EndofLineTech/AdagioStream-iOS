import SwiftUI

struct ProviderManagementView: View {
    @EnvironmentObject var providerManager: ProviderManager
    @State private var showAddProvider = false
    @State private var providerToEdit: Provider?
    @State private var providerToDelete: Provider?
    @State private var changeError: String?
    @State private var confirmingStartOver = false

    var body: some View {
        Group {
            // beads_mobilemusic-uxb.4: guidance for users who skipped onboarding,
            // deleted their last account, or used Delete All My Data — previously
            // this screen rendered nothing but the toolbar "+". Mirrors the
            // (now-deleted) dead ProviderListView's EmptyStateView usage.
            if providerManager.serverProviders.isEmpty {
                VStack {
                    EmptyStateView(
                        title: providerManager.accountsProblem == nil ? "No Accounts" : "Can't Read Accounts",
                        systemImage: "server.rack",
                        description: providerManager.accountsMessage
                            ?? "Add a Navidrome, Audiobookshelf, or Xtream Codes account to get started.",
                        actionLabel: "Add Account"
                    ) {
                        showAddProvider = true
                    }
                    // parity-t68.67: only for accounts no version can read, see offersStartOver.
                    if providerManager.offersStartOver {
                        Button("Start over with accounts only") { confirmingStartOver = true }
                    }
                }
            } else {
                List {
                    Section {
                        ForEach(providerManager.serverProviders) { provider in
                            providerRow(provider)
                        }
                        .onDelete { indexSet in
                            if let index = indexSet.first {
                                providerToDelete = providerManager.serverProviders[index]
                            }
                        }
                    } footer: {
                        Text("Swipe right to edit an account. Swipe left to delete.")
                    }

                    Section {
                        Button {
                            Task { await providerManager.loadChannels() }
                        } label: {
                            HStack {
                                Label("Reload All Channels", systemImage: "arrow.clockwise")
                                Spacer()
                                if providerManager.isLoading {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                        }
                        .disabled(providerManager.isLoading || providerManager.providers.isEmpty)
                    }
                }
            }
        }
        .navigationTitle("Accounts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAddProvider = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add account")
            }
        }
        .sheet(isPresented: $showAddProvider) {
            AddProviderView()
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $providerToEdit) { provider in
            AddProviderView(editing: provider)
                .presentationDetents([.medium, .large])
        }
        .alert("Account Ready", isPresented: .init(
            get: { providerManager.newProviderInfo != nil },
            set: { if !$0 { providerManager.newProviderInfo = nil } }
        )) {
            Button("OK") { providerManager.newProviderInfo = nil }
        } message: {
            if let info = providerManager.newProviderInfo {
                Text("\"\(info.providerName)\" loaded \(info.channelCount) channels in \(info.groupCount) groups. New groups start hidden — enable the ones you want in Settings → Channels & Accounts → Groups.")
            }
        }
        .alert("Delete Account", isPresented: .init(
            get: { providerToDelete != nil },
            set: { if !$0 { providerToDelete = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let provider = providerToDelete {
                    Task {
                        // Reloading clears the error, so only after a delete that worked.
                        if await providerManager.deleteProvider(provider) {
                            await providerManager.loadChannels()
                        } else {
                            changeError = providerManager.error
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let provider = providerToDelete {
                Text(Self.deleteConfirmationMessage(for: provider))
            }
        }
        .alert("Start over with accounts only?", isPresented: $confirmingStartOver) {
            Button("Start Over", role: .destructive) {
                Task {
                    if await !providerManager.startOverWithAccountsOnly() { changeError = providerManager.error }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your saved accounts will be removed, and you can add them again. "
                + "Your favorites, loved songs, playlists, settings and downloads stay.")
        }
        .messageAlert("Account Not Changed", $changeError)
    }

    /// beads_mobilemusic-uxb.5: Subsonic/Audiobookshelf contribute zero
    /// channels to the live pipeline (ProviderManager.loadChannels(from:)
    /// returns [] for both) — "Its channels will be removed" is wrong for
    /// them, so word the confirmation per provider type.
    static func deleteConfirmationMessage(for provider: Provider) -> String {
        switch provider.type {
        case .m3u, .xtreamCodes:
            return "Are you sure you want to delete \"\(provider.name)\"? Its channels will be removed."
        case .subsonic:
            return "Are you sure you want to delete \"\(provider.name)\"? You'll lose access to its Navidrome library."
        case .audiobookshelf:
            // beads_mobilemusic-vlhf: its downloads go too (Android's `deleteAccountMessage`).
            return "Are you sure you want to delete \"\(provider.name)\"? You'll lose access to its Audiobookshelf library. "
                + "Its downloaded audiobooks and podcast episodes will also be removed from this device."
        }
    }

    private func providerRow(_ provider: Provider) -> some View {
        Toggle(isOn: Binding(
            get: { provider.isEnabled },
            set: { _ in
                Task {
                    if await !providerManager.toggleProviderEnabled(provider) { changeError = providerManager.error }
                }
            }
        )) {
            VStack(alignment: .leading, spacing: 4) {
                Text(provider.name)
                    .font(.headline)
                HStack(spacing: 8) {
                    Text(providerTypeLabel(provider))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let count = providerManager.channelCountByProvider[provider.id] {
                        Text("\(count) channels")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .toggleStyle(.switch)
        .swipeActions(edge: .leading) {
            Button { providerToEdit = provider } label: {
                Label("Edit", systemImage: "pencil")
            }
            .tint(.blue)
        }
        .contextMenu {
            Button { providerToEdit = provider } label: {
                Label("Edit", systemImage: "pencil")
            }
            Button(role: .destructive) { providerToDelete = provider } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func providerTypeLabel(_ provider: Provider) -> String {
        switch provider.type {
        case .m3u: return "M3U Playlist"
        case .xtreamCodes: return "Xtream Codes"
        case .subsonic: return "Navidrome"
        case .audiobookshelf: return "Audiobookshelf"
        }
    }
}

extension View {
    /// Says why something was not changed.
    func messageAlert(_ title: String, _ message: Binding<String?>) -> some View {
        alert(title, isPresented: .init(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}
