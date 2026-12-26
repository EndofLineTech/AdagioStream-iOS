import SwiftUI

struct CustomPlaylistDetailView: View {
    let playlistID: UUID
    @EnvironmentObject var playlistManager: CustomPlaylistManager
    @EnvironmentObject var audioPlayer: AudioPlayerService
    @State private var showingAddGroup = false
    @State private var newGroupName = ""
    /// Why the last New Group save failed; its alert shows again with the name (nnbj).
    @State private var addGroupFailure: String?
    @State private var showingAddEntry = false
    @State private var groupToDelete: CustomPlaylistGroup?
    /// The file being shared, deleted when the share sheet closes. Written only once sharing is sure, so a cancelled
    /// file with a login never stays in tmp (parity-ycn).
    @State private var exportURL: URL?
    @State private var showingShareLogins = false
    @State private var showingShareSheet = false
    @State private var shareError: String?

    private var playlist: CustomPlaylist? {
        playlistManager.playlists.first { $0.id == playlistID }
    }

    var body: some View {
        Group {
            if let playlist {
                if playlist.groups.isEmpty {
                    EmptyStateView(
                        title: "No Groups",
                        systemImage: "folder",
                        description: "Tap + to add a group to this playlist."
                    )
                } else {
                    List {
                        ForEach(playlist.groups) { group in
                            Section(isExpanded: .constant(true)) {
                                ForEach(group.entries) { entry in
                                    CustomPlaylistEntryRowView(entry: entry) {
                                        playEntry(entry, in: playlist)
                                    }
                                }
                                .onDelete { offsets in
                                    deleteEntries(at: offsets, in: group)
                                }
                                .onMove { source, destination in
                                    playlistManager.moveEntries(from: source, to: destination, in: group.id, in: playlistID)
                                }
                            } header: {
                                GroupHeader(group: group, playlistID: playlistID) {
                                    groupToDelete = group
                                }
                            }
                        }
                        .onDelete { offsets in
                            // `offsets.first` only ever has one element: List's
                            // built-in swipe-to-delete is single-row, and there
                            // is no multi-select UI for groups (unlike EditButton's
                            // reorder mode). Not a bug — just narrower than IndexSet
                            // implies (beads_mobilemusic-uxc kickback nit).
                            if let index = offsets.first {
                                groupToDelete = playlist.groups[index]
                            }
                        }
                        .onMove { source, destination in
                            playlistManager.moveGroups(from: source, to: destination, in: playlistID)
                        }
                    }
                }
            }
        }
        .navigationTitle(playlist?.name ?? "Playlist")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 16) {
                    if let playlist {
                        Button {
                            // The file is written from the same playlist once Share is tapped in the warning, as on
                            // Android; the alert blocks any change to it meanwhile.
                            if M3UExporter.holdsLogin(M3UExporter.export(playlist)) {
                                showingShareLogins = true
                            } else {
                                share(playlist)
                            }
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Share as M3U")
                    }
                    Button {
                        showingAddEntry = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add entry")
                    Button {
                        newGroupName = ""
                        addGroupFailure = nil
                        showingAddGroup = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    .accessibilityLabel("Add group")
                    EditButton()
                }
            }
        }
        .sheet(isPresented: $showingAddEntry) {
            AddManualEntryView(playlistID: playlistID)
        }
        .alert(M3UExporter.shareLoginsTitle, isPresented: $showingShareLogins) {
            Button("Cancel", role: .cancel) { }
            Button("Share") { if let playlist { share(playlist) } }
        } message: {
            Text(M3UExporter.shareLoginsMessage)
        }
        .sheet(isPresented: $showingShareSheet) {
            if let exportURL { try? FileManager.default.removeItem(at: exportURL) }
            exportURL = nil
        } content: {
            if let exportURL {
                ShareSheet(activityItems: [exportURL])
                    .presentationDetents([.medium, .large])
            }
        }
        .messageAlert("Playlist Not Shared", $shareError)
        // An alert closes when tapped: a failed save opens it again with the name and why (nnbj, Android p624).
        .alert("New Group", isPresented: $showingAddGroup) {
            TextField("Group name", text: $newGroupName)
            Button("Cancel", role: .cancel) { }
            Button("Add") {
                let name = newGroupName.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return }
                Task {
                    addGroupFailure = await playlistManager.saveNewGroup(CustomPlaylistGroup(name: name), in: playlistID)
                    if addGroupFailure != nil { showingAddGroup = true }
                }
            }
        } message: {
            if let addGroupFailure { Text(addGroupFailure) }
        }
        // uxc.6: group deletion (context menu + swipe) had no confirmation —
        // mirrors CustomPlaylistListView's playlist-delete confirmationDialog.
        .confirmationDialog(
            "Delete Group",
            isPresented: Binding(
                get: { groupToDelete != nil },
                set: { if !$0 { groupToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let group = groupToDelete {
                    playlistManager.deleteGroup(group.id, from: playlistID)
                }
                groupToDelete = nil
            }
            Button("Cancel", role: .cancel) { groupToDelete = nil }
        } message: {
            if let group = groupToDelete {
                Text("Are you sure you want to delete \"\(group.name)\"? Its channels will be removed.")
            }
        }
    }

    /// Fixed copy: the system's message names the file, which is the playlist's name.
    private func share(_ playlist: CustomPlaylist) {
        do {
            exportURL = try M3UExporter.exportToFile(playlist)
            showingShareSheet = true
        } catch {
            shareError = "The M3U file couldn't be made. Try again."
        }
    }

    private func playEntry(_ entry: CustomPlaylistEntry, in playlist: CustomPlaylist) {
        let allEntries = playlist.groups.flatMap(\.entries)
        let channels = allEntries.map { $0.asChannel }
        audioPlayer.channels = channels
        audioPlayer.play(channel: entry.asChannel)
    }

    private func deleteEntries(at offsets: IndexSet, in group: CustomPlaylistGroup) {
        for index in offsets {
            playlistManager.removeEntry(group.entries[index].id, from: group.id, in: playlistID)
        }
    }
}

private struct GroupHeader: View {
    let group: CustomPlaylistGroup
    let playlistID: UUID
    /// uxc.6: requests confirmation from the parent instead of deleting
    /// immediately — the parent owns the shared confirmationDialog.
    let onDeleteRequest: () -> Void
    @EnvironmentObject var playlistManager: CustomPlaylistManager
    @State private var showingRename = false
    @State private var renameText = ""
    @State private var renameFailure: String?

    var body: some View {
        Text(group.name)
            .contextMenu {
                Button {
                    renameText = group.name
                    renameFailure = nil
                    showingRename = true
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    onDeleteRequest()
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            .alert("Rename Group", isPresented: $showingRename) {
                TextField("Group name", text: $renameText)
                Button("Cancel", role: .cancel) { }
                Button("Rename") {
                    let name = renameText.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { return }
                    Task {
                        renameFailure = await playlistManager.saveGroupRename(group.id, to: name, in: playlistID)
                        if renameFailure != nil { showingRename = true }
                    }
                }
            } message: {
                if let renameFailure { Text(renameFailure) }
            }
    }
}
