import SwiftUI

struct GroupManagementView: View {
    @EnvironmentObject var providerManager: ProviderManager
    @State private var searchText = ""

    private struct GroupInfo: Identifiable {
        var id: String { name }
        let name: String
        let count: Int
    }

    private var allGroups: [GroupInfo] {
        // A merged group counts the provider channels its switch hides; custom-only groups have no switch.
        providerManager.allGroupCounts.map { GroupInfo(name: $0.key, count: providerManager.providerGroupCounts[$0.key] ?? $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var favoriteGroups: [GroupInfo] {
        providerManager.favoriteGroupOrder.compactMap { name in
            allGroups.first { $0.name == name }
        }
    }

    private var nonFavoriteGroups: [GroupInfo] {
        allGroups.filter { !providerManager.isGroupFavorite($0.name) }
    }

    private var filteredFavoriteGroups: [GroupInfo] {
        guard !searchText.isEmpty else { return favoriteGroups }
        return favoriteGroups.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    private var filteredNonFavoriteGroups: [GroupInfo] {
        guard !searchText.isEmpty else { return nonFavoriteGroups }
        return nonFavoriteGroups.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        List {
            if searchText.isEmpty {
                Section {
                } footer: {
                    Text("Tap \(Image(systemName: "plus.circle.fill")) to add a group to your favorites. Favorite groups appear first in your channel list and CarPlay.")
                }

                Section {
                    Button("Enable All") {
                        Task { await providerManager.setAllGroupsEnabled(true) }
                    }
                    .disabled(providerManager.enabledGroups == nil)
                    Button("Disable All") {
                        Task { await providerManager.setAllGroupsEnabled(false) }
                    }
                    .disabled(providerManager.enabledGroups?.isEmpty == true)
                }
            }

            if !filteredFavoriteGroups.isEmpty {
                Section {
                    ForEach(filteredFavoriteGroups) { group in
                        HStack {
                            groupLabel(group)
                            Spacer()
                            Button {
                                Task { await providerManager.toggleGroupFavorite(group.name) }
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.red)
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(group.name) from favorites")
                            enableToggle(group)
                        }
                    }
                    .onMove(perform: moveFavorites)
                } header: {
                    Text("Favorite Groups")
                } footer: {
                    Text("Favorite groups appear first in your channel list and CarPlay. Tap Edit to reorder them.")
                }
            }

            Section {
                ForEach(filteredNonFavoriteGroups) { group in
                    HStack {
                        groupLabel(group)
                        Spacer()
                        Button {
                            Task { await providerManager.toggleGroupFavorite(group.name) }
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(.green)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add \(group.name) to favorites")
                        enableToggle(group)
                    }
                }
            } header: {
                Text(favoriteGroups.isEmpty ? "Groups" : "Other Groups")
            }
        }
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search groups")
        .navigationTitle("Groups")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !favoriteGroups.isEmpty {
                EditButton()
            }
        }
    }

    /// Nil while searching, as on Android: the positions are those of the filtered list.
    /// Without it SwiftUI offers neither the drag handle nor its VoiceOver actions.
    private var moveFavorites: ((IndexSet, Int) -> Void)? {
        guard searchText.isEmpty else { return nil }
        return { providerManager.moveGroupFavorite(from: $0, to: $1) }
    }

    /// On and disabled for a group of only custom channels: hiding never hides the user's own
    /// (parity-t68.49, as on Android).
    @ViewBuilder
    private func enableToggle(_ group: GroupInfo) -> some View {
        if providerManager.canHideGroup(group.name) {
            Toggle("", isOn: Binding(
                get: { providerManager.isGroupEnabled(group.name) },
                set: { _ in Task { await providerManager.toggleGroupEnabled(group.name) } }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Enable \(group.name)")
        } else {
            Toggle("", isOn: .constant(true))
                .toggleStyle(.switch)
                .labelsHidden()
                .fixedSize()
                .disabled(true)
                .accessibilityLabel("Enable \(group.name)")
                .accessibilityHint("Your channels, always shown")
        }
    }

    private func groupLabel(_ group: GroupInfo) -> some View {
        HStack {
            Text(group.name)
            Text("\(group.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
