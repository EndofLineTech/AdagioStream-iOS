import SwiftUI

struct SharedURLEntry: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let url: URL
}

struct SharedURLSheet: View {
    let entry: SharedURLEntry
    @EnvironmentObject var playlistManager: CustomPlaylistManager
    @Environment(\.dismiss) private var dismiss

    @State private var entryName: String
    @State private var selectedPlaylistID: UUID?
    @State private var selectedGroupID: UUID?
    @State private var showingNewPlaylist = false
    @State private var newPlaylistName = ""
    @State private var showingNewGroup = false
    @State private var newGroupName = ""
    /// Why the last save failed, shown here so the shared stream and what was typed are kept (8hl5, as nnbj).
    @State private var newPlaylistFailure: String?
    @State private var newGroupFailure: String?
    @State private var addFailure: String?
    @State private var isSaving = false

    init(entry: SharedURLEntry) {
        self.entry = entry
        _entryName = State(initialValue: entry.name)
    }

    private var selectedPlaylist: CustomPlaylist? {
        guard let id = selectedPlaylistID else { return nil }
        return playlistManager.playlists.first { $0.id == id }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Stream") {
                    TextField("Name", text: $entryName)
                    // The host alone: a login can be anywhere else in the address (lv2d).
                    if let host = entry.url.displayHost {
                        HStack {
                            Text("Host")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(host)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Section {
                    ForEach(playlistManager.playlists) { playlist in
                        Button {
                            selectedPlaylistID = playlist.id
                            selectedGroupID = playlist.groups.first?.id
                        } label: {
                            HStack {
                                Label(playlist.name, systemImage: "music.note.list")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if selectedPlaylistID == playlist.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.accent)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                        .accessibilityAddTraits(selectedPlaylistID == playlist.id ? .isSelected : [])
                    }

                    Button {
                        newPlaylistName = ""
                        newPlaylistFailure = nil
                        showingNewPlaylist = true
                    } label: {
                        Label("New Playlist...", systemImage: "plus")
                    }
                } header: {
                    Text("Playlist")
                } footer: {
                    if let addFailure {
                        Text(addFailure)
                            .foregroundStyle(.red)
                    }
                }

                if let playlist = selectedPlaylist {
                    Section("Group") {
                        ForEach(playlist.groups) { group in
                            Button {
                                selectedGroupID = group.id
                            } label: {
                                HStack {
                                    Label(group.name, systemImage: "folder")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if selectedGroupID == group.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(.accent)
                                            .accessibilityHidden(true)
                                    }
                                }
                            }
                            .accessibilityAddTraits(selectedGroupID == group.id ? .isSelected : [])
                        }

                        Button {
                            newGroupName = ""
                            newGroupFailure = nil
                            showingNewGroup = true
                        } label: {
                            Label("New Group...", systemImage: "plus")
                        }
                    }
                }
            }
            .navigationTitle("Add Shared URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Not while saving, so a failure always shows here (nnbj).
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        addEntry()
                    }
                    .disabled(selectedPlaylistID == nil || selectedGroupID == nil || isSaving
                              || entryName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            // An alert closes when tapped: a failed save opens it again with the name and why.
            .alert("New Playlist", isPresented: $showingNewPlaylist) {
                TextField("Playlist name", text: $newPlaylistName)
                Button("Cancel", role: .cancel) { }
                Button("Create") {
                    let name = newPlaylistName.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { return }
                    let playlist = CustomPlaylist(name: name)
                    isSaving = true
                    Task {
                        newPlaylistFailure = await playlistManager.saveNewPlaylist(playlist)
                        isSaving = false
                        if newPlaylistFailure == nil {
                            selectedPlaylistID = playlist.id
                            selectedGroupID = nil
                        } else {
                            showingNewPlaylist = true
                        }
                    }
                }
            } message: {
                if let newPlaylistFailure { Text(newPlaylistFailure) }
            }
            .alert("New Group", isPresented: $showingNewGroup) {
                TextField("Group name", text: $newGroupName)
                Button("Cancel", role: .cancel) { }
                Button("Create") {
                    let name = newGroupName.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty, let playlistID = selectedPlaylistID else { return }
                    let group = CustomPlaylistGroup(name: name)
                    isSaving = true
                    Task {
                        newGroupFailure = await playlistManager.saveNewGroup(group, in: playlistID)
                        isSaving = false
                        if newGroupFailure == nil { selectedGroupID = group.id } else { showingNewGroup = true }
                    }
                }
            } message: {
                if let newGroupFailure { Text(newGroupFailure) }
            }
            .interactiveDismissDisabled(isSaving)
            .onAppear {
                selectedPlaylistID = playlistManager.playlists.first?.id
                selectedGroupID = playlistManager.playlists.first?.groups.first?.id
            }
        }
    }

    /// Closes only once stored; a failure stays here with the shared stream, so it isn't lost (8hl5).
    private func addEntry() {
        guard !isSaving, let playlistID = selectedPlaylistID, let groupID = selectedGroupID,
              ProviderFormValidation.isAllowedStreamURL(entry.url) else { return }
        let playlistEntry = CustomPlaylistEntry(
            name: ProviderFormValidation.sharedEntryName(typed: entryName, url: entry.url),
            streamURL: entry.url
        )
        isSaving = true
        Task {
            addFailure = await playlistManager.saveNewEntry(playlistEntry, to: groupID, in: playlistID)
            isSaving = false
            if addFailure == nil { dismiss() }
        }
    }
}
