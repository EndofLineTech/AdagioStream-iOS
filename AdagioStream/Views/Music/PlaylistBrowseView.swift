// msl.2 — Navidrome playlist browse + play-as-queue in Music tab
// msl.3 — Playlist editing: create / delete / rename / remove tracks / add-to-playlist
// 65x.2 — Star/unstar toggle on playlist track rows
//
// Two-level navigation:
//   PlaylistListView  (fetches getPlaylists, shows name + song count + cover art)
//     └── PlaylistDetailView  (fetches getPlaylist(id:), shows header + track list)
//
// Editing affordances:
//   PlaylistListView:
//     • "+" toolbar button → create new playlist (alert with name field)
//     • Swipe on a row → Rename (rename alert) or Delete (confirm → deletePlaylist)
//       — same dialogs as the detail screen (Android parity, beads_mobilemusic-yaaf)
//
//   PlaylistDetailView:
//     • Toolbar "Rename" → rename alert
//     • Toolbar "Delete Playlist" → confirm → deletePlaylist; a busy bar shows
//       while it is sent and the screen leaves once the server deleted it
//       (Android #123, beads_mobilemusic-ro03)
//     • Edit mode → swipe-to-delete on track rows → removeTracksFromPlaylist (row + song ID)
//     • Track context menu → "Add to Playlist" → NavidromeAddToPlaylistSheet
//
// Track playback: tapping a row calls
//   audioPlayer.setQueue(tracks, startIndex: index, displayArtistName: nil, via: api)
// so the entire playlist is loaded as the queue and next/previous navigation works
// across all tracks without returning to this view.
//
// A "Play" toolbar button enqueues from track 0.
// A "Shuffle" toolbar button toggles shuffle then enqueues from track 0.
//
// Loading / empty / error states mirror the existing album and genre browse screens.
// EmptyStateView is reused for empty and error conditions.

#if canImport(UIKit)
import SwiftUI

// MARK: - Playlist list

struct PlaylistListView: View {
    @ObservedObject var viewModel: NavidromeLibraryViewModel
    let api: NavidromeAPI

    @State private var showNewPlaylistAlert = false
    @State private var newPlaylistName = ""
    @State private var playlistToDelete: Playlist?
    @State private var showDeleteConfirm = false
    @State private var playlistToRename: Playlist?
    @State private var showRenameAlert = false
    @State private var renameText = ""
    @State private var isCreating = false

    var body: some View {
        content
            .navigationTitle("Playlists")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        newPlaylistName = ""
                        showNewPlaylistAlert = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("New playlist")
                    .disabled(isCreating)
                }
            }
            .task {
                if viewModel.playlistsState == .idle {
                    await viewModel.loadPlaylists()
                }
            }
            .alert("New Playlist", isPresented: $showNewPlaylistAlert) {
                TextField("Playlist name", text: $newPlaylistName)
                    .autocorrectionDisabled()
                Button("Create") {
                    let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    Task {
                        isCreating = true
                        await viewModel.createPlaylist(name: name)
                        isCreating = false
                    }
                }
                .disabled(newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {
                    newPlaylistName = ""
                }
            } message: {
                Text("Enter a name for the new playlist.")
            }
            .serverPlaylistDeleteDialog(name: playlistToDelete?.name ?? "", isPresented: $showDeleteConfirm) {
                guard let playlist = playlistToDelete else { return }
                Task { await viewModel.deletePlaylist(id: playlist.id) }
            }
            .serverPlaylistRenameAlert(isPresented: $showRenameAlert, text: $renameText,
                                       current: playlistToRename?.name ?? "") { name in
                guard let playlist = playlistToRename else { return }
                Task { await viewModel.renamePlaylist(id: playlist.id, newName: name) }
            }
            .alert(
                "Error",
                isPresented: Binding(
                    get: { viewModel.playlistEditError != nil },
                    set: { if !$0 { viewModel.clearPlaylistEditError() } }
                )
            ) {
                Button("OK") {}  // the binding clears it; clearing here too would skip the next queued error
            } message: {
                Text(viewModel.playlistEditError ?? "")
            }
    }

    @ViewBuilder
    private var content: some View {
        LoadableContent(
            state: viewModel.playlistsState,
            loadingText: "Loading playlists…",
            emptyTitle: "No Playlists",
            emptySystemImage: "music.note.list",
            emptyDescription: "Tap + to create your first playlist.",
            errorTitle: "Couldn't Load Playlists",
            retry: { Task { await viewModel.loadPlaylists() } }
        ) {
            playlistList
        }
    }

    private var playlistList: some View {
        List(viewModel.playlists, id: \.id) { playlist in
            NavigationLink {
                PlaylistDetailView(
                    viewModel: viewModel,
                    playlist: playlist,
                    api: api
                )
            } label: {
                PlaylistRowView(playlist: playlist, api: api)
            }
            .accessibilityLabel(playlist.name)
            .accessibilityHint(
                "\(playlist.songCount) \(playlist.songCount == 1 ? "song" : "songs")"
            )
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    playlistToDelete = playlist
                    showDeleteConfirm = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .accessibilityLabel("Delete \(playlist.name)")

                Button {
                    playlistToRename = playlist
                    renameText = playlist.name
                    showRenameAlert = true
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                .tint(.indigo)
                .accessibilityLabel("Rename \(playlist.name)")
            }
        }
        .listStyle(.plain)
        .refreshable {
            await viewModel.loadPlaylists()
        }
    }
}

// MARK: - Shared rename / delete dialogs (list and detail; copy matches Android, beads_mobilemusic-yaaf)

enum ServerPlaylistDialogs {
    static let deleteTitle = "Delete Playlist?"

    static func deleteMessage(for name: String) -> String {
        "\"\(name)\" will be permanently deleted from Navidrome."
    }

    /// Rename is offered only for a non-blank name that differs from the current one.
    static func canRename(_ text: String, from current: String) -> Bool {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name != current
    }
}

extension View {
    /// Rename alert; `rename` gets the trimmed name.
    func serverPlaylistRenameAlert(isPresented: Binding<Bool>, text: Binding<String>, current: String,
                                   rename: @escaping (String) -> Void) -> some View {
        alert("Rename Playlist", isPresented: isPresented) {
            TextField("Playlist name", text: text)
                .autocorrectionDisabled()
            Button("Rename") {
                guard ServerPlaylistDialogs.canRename(text.wrappedValue, from: current) else { return }
                rename(text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            .disabled(!ServerPlaylistDialogs.canRename(text.wrappedValue, from: current))
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter a new name for the playlist.")
        }
    }

    func serverPlaylistDeleteDialog(name: String, isPresented: Binding<Bool>,
                                    delete: @escaping () -> Void) -> some View {
        confirmationDialog(ServerPlaylistDialogs.deleteTitle, isPresented: isPresented, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: delete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ServerPlaylistDialogs.deleteMessage(for: name))
        }
    }
}

// MARK: - Playlist row

struct PlaylistRowView: View {
    let playlist: Playlist
    let api: NavidromeAPI

    var body: some View {
        HStack(spacing: 12) {
            // uxd.4: no longer blanket-hidden — SubsonicCoverArt manages its
            // own accessibilityHidden state so the failed-load retry button
            // stays reachable.
            SubsonicCoverArt(
                api: api,
                coverArtID: playlist.coverArt,
                size: 80,
                width: 44,
                height: 44,
                cornerRadius: 8
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(
                    "\(playlist.songCount) \(playlist.songCount == 1 ? "song" : "songs")"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Playlist detail

struct PlaylistDetailView: View {
    @ObservedObject var viewModel: NavidromeLibraryViewModel
    let playlist: Playlist
    let api: NavidromeAPI

    @EnvironmentObject private var audioPlayer: AudioPlayerService
    @EnvironmentObject private var downloadManager: DownloadManager

    @State private var isEditingTracks = false
    @State private var showRenameAlert = false
    @State private var renameText = ""
    @State private var trackForAddToPlaylist: Track?
    @State private var showDeleteConfirm = false

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.isDeletingPlaylist {
                ProgressView()
                    .progressViewStyle(.linear)
                    .accessibilityLabel("Deleting playlist")
            }
            content
        }
            .onChange(of: viewModel.deletedPlaylistID) { _, id in
                if id == playlist.id { dismiss() }
            }
            .serverPlaylistDeleteDialog(name: viewModel.selectedPlaylist?.name ?? playlist.name,
                                        isPresented: $showDeleteConfirm) {
                Task { await viewModel.deletePlaylist(id: playlist.id) }
            }
            .navigationTitle(playlist.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                toolbarContent
            }
            .task {
                if viewModel.selectedPlaylist?.id != playlist.id {
                    viewModel.resetPlaylistDetail(opening: playlist.id)
                    await viewModel.loadPlaylist(id: playlist.id)
                }
            }
            .serverPlaylistRenameAlert(isPresented: $showRenameAlert, text: $renameText,
                                       current: viewModel.selectedPlaylist?.name ?? playlist.name) { name in
                Task { await viewModel.renamePlaylist(id: playlist.id, newName: name) }
            }
            .alert(
                "Error",
                isPresented: Binding(
                    get: { viewModel.playlistEditError != nil && trackForAddToPlaylist == nil },
                    set: { if !$0 { viewModel.clearPlaylistEditError() } }
                )
            ) {
                Button("OK") {}  // the binding clears it; clearing here too would skip the next queued error
            } message: {
                Text(viewModel.playlistEditError ?? "")
            }
            .sheet(item: $trackForAddToPlaylist) { track in
                NavidromeAddToPlaylistSheet(
                    track: track,
                    viewModel: viewModel,
                    api: api
                )
            }
            .alert(
                "Star Error",
                isPresented: Binding(
                    get: { viewModel.starError != nil },
                    set: { if !$0 { viewModel.clearStarError() } }
                )
            ) {
                Button("OK") { viewModel.clearStarError() }
            } message: {
                Text(viewModel.starError ?? "")
            }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if case .loaded = viewModel.playlistTracksState,
           !viewModel.playlistTracks.isEmpty {
            ToolbarItemGroup(placement: .primaryAction) {
                if !isEditingTracks {
                    Button {
                        shuffleAndPlay()
                    } label: {
                        Label("Shuffle", systemImage: "shuffle")
                    }
                    .accessibilityLabel("Shuffle playlist")

                    Button {
                        playFromStart()
                    } label: {
                        Label("Play", systemImage: "play.fill")
                    }
                    .accessibilityLabel("Play playlist from beginning")
                }
            }
        }

        ToolbarItemGroup(placement: .secondaryAction) {
            Button {
                renameText = viewModel.selectedPlaylist?.name ?? playlist.name
                showRenameAlert = true
            } label: {
                Label("Rename Playlist", systemImage: "pencil")
            }
            .accessibilityLabel("Rename playlist")
            .disabled(viewModel.isDeletingPlaylist)

            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Label("Delete Playlist", systemImage: "trash")
            }
            .accessibilityLabel("Delete playlist")
            .disabled(viewModel.isDeletingPlaylist)

            if case .loaded = viewModel.playlistTracksState,
               !viewModel.playlistTracks.isEmpty {
                Button {
                    isEditingTracks.toggle()
                } label: {
                    Label(
                        isEditingTracks ? "Done Editing" : "Edit Tracks",
                        systemImage: isEditingTracks ? "checkmark.circle" : "list.bullet"
                    )
                }
                .accessibilityLabel(isEditingTracks ? "Done editing tracks" : "Edit tracks")
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        LoadableContent(
            state: viewModel.playlistTracksState,
            loadingText: "Loading tracks…",
            emptyTitle: "Empty Playlist",
            emptySystemImage: "music.note.list",
            emptyDescription: "\"\(playlist.name)\" has no tracks yet.",
            errorTitle: "Couldn't Load Tracks",
            retry: { Task { await viewModel.loadPlaylist(id: playlist.id) } }
        ) {
            trackList
        }
    }

    private var trackList: some View {
        List {
            // Playlist header (hidden in edit mode to keep focus on tracks)
            if !isEditingTracks {
                Section {
                    playlistHeader
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets())
            }

            // Track rows
            Section {
                let tracks = viewModel.playlistTracks
                // Position as the row ID: a playlist can hold the same song
                // twice, and a swipe must carry its own row's index.
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    TrackRowView(
                        track: track,
                        leading: .position(index + 1),
                        starred: viewModel.playlistTrackStarStates[track.id]?.starred,
                        onToggleStar: {
                            Task { await viewModel.toggleStar(id: track.id, kind: .song, currentlyStarred: viewModel.playlistTrackStarStates[track.id]?.starred ?? false) }
                        },
                        downloadAPI: api,
                        showsInlinePlayButton: true,
                        onPlay: { play(track: track) }
                    )
                    .accessibilityLabel(playlistTrackAccessibilityLabel(track, position: index + 1))
                    .accessibilityHint(isEditingTracks ? "Swipe to remove from playlist" : "Tap to play")
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if isEditingTracks {
                            Button(role: .destructive) {
                                Task {
                                    await viewModel.removeTracksFromPlaylist(
                                        playlistId: playlist.id,
                                        index: index,
                                        songId: track.id
                                    )
                                }
                            } label: {
                                Label("Remove", systemImage: "minus.circle")
                            }
                            // One remove at a time (Android); greyed while one runs.
                            .disabled(viewModel.isRemovingPlaylistTracks)
                            .accessibilityLabel("Remove \(track.title) from playlist")
                        }
                    }
                    .contextMenu {
                        Button {
                            trackForAddToPlaylist = track
                        } label: {
                            Label("Add to Playlist…", systemImage: "music.note.list")
                        }
                        .accessibilityLabel("Add \(track.title) to a playlist")
                        downloadContextMenuItem(for: track)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .environment(\.editMode, isEditingTracks ? .constant(.active) : .constant(.inactive))
        .refreshable {
            await viewModel.loadPlaylist(id: playlist.id)
        }
    }

    private var playlistHeader: some View {
        VStack(spacing: 12) {
            // 15c: Download All above the art, matching the album screen.
            if case .loaded = viewModel.playlistTracksState, !viewModel.playlistTracks.isEmpty {
                playlistDownloadAllButton
            }

            // uxd.4: no longer blanket-hidden — SubsonicCoverArt manages its
            // own accessibilityHidden state so the failed-load retry button
            // stays reachable.
            SubsonicCoverArt(
                api: api,
                coverArtID: playlist.coverArt,
                size: 600,
                width: 200,
                height: 200,
                cornerRadius: 12
            )

            VStack(spacing: 4) {
                Text(viewModel.selectedPlaylist?.name ?? playlist.name)
                    .font(.title3)
                    .fontWeight(.semibold)
                    .multilineTextAlignment(.center)

                let p = viewModel.selectedPlaylist ?? playlist
                let songWord = p.songCount == 1 ? "song" : "songs"
                Text("\(p.songCount) \(songWord) · \(formatDuration(p.duration))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    // MARK: - Download actions (l31.2)

    /// Aggregate download state across the playlist's tracks (uxc.4) —
    /// replaces the old binary all-downloaded/not-downloaded check with the
    /// same determinate `.downloading(completed:total:)` derivation
    /// `AlbumDownloadAllButton` uses.
    private var aggregateDownloadState: AggregateDownloadState {
        let statuses = viewModel.playlistTracks.map { track in
            downloadManager.downloads.first(where: { $0.id == track.id })?.status
        }
        return AggregateDownloadState.derive(statuses: statuses)
    }

    @ViewBuilder
    private var playlistDownloadAllButton: some View {
        switch aggregateDownloadState {
        case .allDownloaded:
            Label("All Downloaded", systemImage: "checkmark.circle.fill")
                .accessibilityLabel("All tracks downloaded")

        case .downloading(let completed, let total, let failed):
            Button {
                enqueueAllPlaylistTracks()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Downloading \(completed) of \(total)", systemImage: "arrow.down.circle")
                    ProgressView(value: Double(completed), total: Double(total))
                        .progressViewStyle(.linear)
                    // See AlbumDownloadAllButton — same failed-vs-in-progress
                    // distinction (beads_mobilemusic-uxc kickback).
                    if failed > 0 {
                        Label("\(failed) failed", systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .accessibilityLabel("Downloading \(completed) of \(total) tracks" + (failed > 0 ? ", \(failed) failed" : ""))
            .accessibilityValue("\(completed) of \(total) complete" + (failed > 0 ? ", \(failed) failed" : ""))

        case .none:
            Button {
                enqueueAllPlaylistTracks()
            } label: {
                Label("Download All", systemImage: "arrow.down.circle")
            }
            .accessibilityLabel("Download all tracks in this playlist")
        }
    }

    private func enqueueAllPlaylistTracks() {
        for track in viewModel.playlistTracks {
            downloadManager.download(track: track, via: api)
        }
    }

    @ViewBuilder
    private func downloadContextMenuItem(for track: Track) -> some View {
        let record = downloadManager.downloads.first { $0.id == track.id }
        switch record?.status {
        case .none, .failed, .paused:
            Button {
                downloadManager.download(track: track, via: api)
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .accessibilityLabel("Download \(track.title)")
        case .queued, .downloading:
            Button {
                downloadManager.cancelDownload(trackID: track.id)
            } label: {
                Label("Cancel Download", systemImage: "xmark.circle")
            }
            .accessibilityLabel("Cancel download of \(track.title)")
        case .completed:
            Button(role: .destructive) {
                downloadManager.deleteDownload(trackID: track.id)
            } label: {
                Label("Remove Download", systemImage: "trash")
            }
            .accessibilityLabel("Remove downloaded \(track.title)")
        }
    }

    // MARK: - Playback actions

    private func play(track: Track) {
        guard !isEditingTracks else { return }
        let tracks = viewModel.playlistTracks
        let startIndex = tracks.firstIndex(where: { $0.id == track.id }) ?? 0
        audioPlayer.setQueue(
            tracks,
            startIndex: startIndex,
            displayArtistName: nil,
            via: api
        )
    }

    private func playFromStart() {
        let tracks = viewModel.playlistTracks
        guard !tracks.isEmpty else { return }
        audioPlayer.setQueue(tracks, startIndex: 0, displayArtistName: nil, via: api)
    }

    private func shuffleAndPlay() {
        let tracks = viewModel.playlistTracks
        guard !tracks.isEmpty else { return }
        if !audioPlayer.shuffleEnabled {
            audioPlayer.toggleShuffle()
        }
        audioPlayer.setQueue(tracks, startIndex: 0, displayArtistName: nil, via: api)
    }

    // MARK: - Helpers

    private func playlistTrackAccessibilityLabel(_ track: Track, position: Int) -> String {
        var parts: [String] = []
        parts.append("Track \(position)")
        parts.append(track.title)
        return parts.joined(separator: ", ")
    }

    private func formatDuration(_ seconds: Int) -> String {
        let totalMinutes = seconds / 60
        if totalMinutes < 60 {
            return "\(totalMinutes) min"
        } else {
            let hours = totalMinutes / 60
            let mins = totalMinutes % 60
            if mins == 0 {
                return "\(hours) hr"
            } else {
                return "\(hours) hr \(mins) min"
            }
        }
    }
}

// MARK: - Track conformance to Identifiable for sheet(item:)

extension Track: Identifiable {}

// MARK: - Preview

#Preview("Playlist List") {
    let api = NavidromeAPI(
        host: URL(string: "https://demo.navidrome.org")!,
        username: "demo",
        password: "demo"
    )
    return NavigationStack {
        PlaylistListView(
            viewModel: NavidromeLibraryViewModel(api: api),
            api: api
        )
    }
    .environmentObject(AudioPlayerService.shared)
    .environmentObject(DownloadManager.shared)
}
#endif // canImport(UIKit)
