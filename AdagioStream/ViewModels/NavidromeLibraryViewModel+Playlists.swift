// NavidromeLibraryViewModel+Playlists.swift
// Playlist list/detail/editing domain (msl.2, msl.3, beads_mobilemusic-01a).
// Properties (`playlists`, `playlistsState`, `selectedPlaylist`,
// `playlistTracks`, `playlistTracksState`, `playlistTrackStarStates`,
// `playlistEditError`) stay on the main type — this file carries
// load/reset/edit logic only.

import Foundation

extension NavidromeLibraryViewModel {

    // MARK: - Load: playlists (msl.2)

    /// Fetches all playlists visible to the authenticated user via getPlaylists.
    /// A call while one is in flight waits for that one.
    public func loadPlaylists() async {
        if let running = playlistsLoad { return await running.value }
        let load = Task { await loadPlaylistsNow() }
        playlistsLoad = load
        await load.value
        playlistsLoad = nil
    }

    /// A list already shown stays shown while it loads, and stays if the refresh
    /// fails: the error then comes as the "Error" alert instead of replacing the
    /// list, and nothing is written (Android #123, beads_mobilemusic-ro03).
    func loadPlaylistsNow() async {
        let shown = playlistsState == .loaded || playlistsState == .empty
        if !shown { playlistsState = .loading }
        do {
            let loaded = try await api.getPlaylists()
            playlists = Self.sortedByName(loaded)
            playlistsState = loaded.isEmpty ? .empty : .loaded
        } catch {
            let message = NavidromeAPI.userMessage(for: error)
            if shown { showEditError(message) } else { playlistsState = .error(message) }
        }
    }

    nonisolated static func sortedByName(_ playlists: [Playlist]) -> [Playlist] {
        playlists.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Load: tracks for a playlist (msl.2)

    /// Fetches the track list for the given playlist via getPlaylist(id:).
    ///
    /// beads_mobilemusic-aihb: every call asks the server, and only the newest
    /// call's answer is used. Reloads after an add, a remove and the first
    /// load can overlap; an older answer landing last would bring back rows
    /// the server no longer has, and the next remove by index would hit the
    /// wrong song.
    ///
    /// Only the playlist whose screen is open is loaded: a reload after a
    /// remove on playlist A that finishes once B is open must not show A's
    /// songs on B's screen (or push out B's own load).
    public func loadPlaylist(id: String) async {
        guard id == openPlaylistID else { return }
        playlistLoadGeneration += 1
        let generation = playlistLoadGeneration
        playlistTracks = []
        playlistTracksState = .loading
        playlistTrackStarStates = [:]
        do {
            let (playlist, tracks, trackStates) = try await api.getPlaylistWithStarState(id: id)
            guard generation == playlistLoadGeneration, id == openPlaylistID else { return }
            selectedPlaylist = playlist
            playlistTracks = tracks
            playlistTrackStarStates = trackStates
            playlistTracksState = tracks.isEmpty ? .empty : .loaded
            backfillDownloadedDetails(tracks)
        } catch {
            guard generation == playlistLoadGeneration, id == openPlaylistID else { return }
            playlistTracksState = .error(NavidromeAPI.userMessage(for: error))
        }
    }

    // MARK: - Reset helpers: playlist (msl.2)

    /// Clears the playlist screen. `id` is the playlist about to be shown;
    /// `nil` when none is (e.g. after a delete).
    public func resetPlaylistDetail(opening id: String? = nil) {
        openPlaylistID = id
        playlistLoadGeneration += 1  // a load still in flight must not fill the reset screen
        selectedPlaylist = nil
        playlistTracks = []
        playlistTracksState = .idle
        playlistTrackStarStates = [:]
    }

    // MARK: - Playlist editing actions (msl.3)

    /// Dismisses the shown message. The next one waiting, if any, comes on the
    /// next run loop: set in the same update as the dismissal, SwiftUI may
    /// never present it and the error would stay set for good.
    public func clearPlaylistEditError() {
        playlistEditError = nil
        guard !pendingEditErrors.isEmpty else { return }
        Task { @MainActor in
            // A second clear meanwhile schedules a second hand-over; only one may pop.
            guard playlistEditError == nil, !pendingEditErrors.isEmpty else { return }
            playlistEditError = pendingEditErrors.removeFirst()
        }
    }

    /// Shows `message`, or queues it behind the one shown (or the ones about to
    /// be handed over); the same words twice show once.
    func showEditError(_ message: String) {
        if playlistEditError == nil, pendingEditErrors.isEmpty {
            playlistEditError = message
        } else if message != playlistEditError, !pendingEditErrors.contains(message) {
            pendingEditErrors.append(message)
        }
    }

    /// Creates a new playlist with the given name and optional initial song IDs,
    /// then refreshes the playlist list.
    ///
    /// On success returns the new `Playlist` (if the server echoes it) or `nil`.
    /// On failure surfaces the error in `playlistEditError`.
    @discardableResult
    public func createPlaylist(name: String, songIds: [String] = []) async -> Playlist? {
        do {
            let created = try await api.createPlaylist(name: name, songIds: songIds)
            // Refresh the list regardless of whether the server echoed the playlist.
            // Not a load already in flight: it may have started before the create.
            await loadPlaylistsNow()
            return created
        } catch {
            showEditError(NavidromeAPI.editMessage(for: error, fallback: "Failed to create playlist."))
            return nil
        }
    }

    /// Deletes a playlist. Its row goes at once; on failure only it is put back
    /// and the error shown. On success `deletedPlaylistID` tells its detail
    /// screen to leave (Android #123, beads_mobilemusic-ro03).
    public func deletePlaylist(id: String) async {
        isDeletingPlaylist = true
        defer { isDeletingPlaylist = false }
        let removed = playlists.first { $0.id == id }
        playlists.removeAll { $0.id == id }
        if playlists.isEmpty, playlistsState == .loaded { playlistsState = .empty }
        do {
            try await api.deletePlaylist(id: id)
            if selectedPlaylist?.id == id || openPlaylistID == id {
                resetPlaylistDetail()
            }
            deletedPlaylistID = id
        } catch {
            if let removed, !playlists.contains(where: { $0.id == id }) {
                playlists = Self.sortedByName(playlists + [removed])
                if playlistsState == .empty { playlistsState = .loaded }
            }
            showEditError(NavidromeAPI.editMessage(for: error, fallback: "Failed to delete playlist."))
        }
    }

    /// Sets the name of playlist `id` wherever it is shown, if it is now `from` (any name when nil).
    private func showName(id: String, to name: String, from: String? = nil) {
        func renamed(_ p: Playlist) -> Playlist {
            guard p.id == id, from == nil || p.name == from else { return p }
            var p = p
            p.name = name
            return p
        }
        playlists = Self.sortedByName(playlists.map(renamed))
        selectedPlaylist = selectedPlaylist.map(renamed)
    }

    /// Renames a playlist. The new name shows at once and is set again on
    /// success, in case a reload meanwhile brought back the old one. On failure
    /// only the name is put back, and only where it is still the new name, so
    /// newer changes stay (Android #123, beads_mobilemusic-ro03).
    public func renamePlaylist(id: String, newName: String) async {
        let oldName = (playlists.first { $0.id == id } ?? selectedPlaylist.flatMap { $0.id == id ? $0 : nil })?.name
        showName(id: id, to: newName)
        do {
            try await api.updatePlaylist(playlistId: id, name: newName)
            showName(id: id, to: newName)
        } catch {
            if let oldName { showName(id: id, to: oldName, from: newName) }
            showEditError(NavidromeAPI.editMessage(for: error, fallback: "Failed to rename playlist."))
        }
    }

    /// Removes the song the user swiped (row `index`, song `songId`).
    ///
    /// beads_mobilemusic-aihb: Subsonic removes by position, and the list on
    /// screen can be out of date (a lost answer, a late reload, an edit on
    /// another device). So the server's list is read just before sending and
    /// checked against the screen (see `removalPosition`). If the position
    /// can't be trusted, nothing is sent. The playlist is reloaded afterwards
    /// in every case.
    ///
    /// beads_mobilemusic-jz3d: Navidrome before 0.65 leaves missing files and
    /// songs from libraries the user can't see out of `getPlaylist` but counts
    /// them in `songIndexToRemove`, so a position could hit a hidden song
    /// (0.55-0.60 drop every hidden song instead). On those servers nothing
    /// is sent while the playlist holds hidden songs (see `hasHiddenSongs`).
    public func removeTracksFromPlaylist(playlistId: String, index: Int, songId: String) async {
        // Two removes at once would both read the list before either lands;
        // the screen disables Remove while this is true, so this is a backstop.
        guard !isRemovingPlaylistTracks else { return }
        isRemovingPlaylistTracks = true
        defer { isRemovingPlaylistTracks = false }
        let onScreen = playlistTracks.map(\.id)
        // The row goes at once (Android #123); the reload below puts back the server's list.
        if onScreen.indices.contains(index), onScreen[index] == songId {
            playlistTracks.remove(at: index)
        }
        do {
            let (fetched, tracks) = try await api.getPlaylist(id: playlistId)
            let onServer = tracks.map(\.id)
            let refusal: String?
            if let hidden = try await hiddenSongsRefusal(fetched, shown: onServer.count) {
                refusal = hidden
            } else if let position = Self.removalPosition(of: songId, tapped: index,
                                                          onScreen: onScreen, onServer: onServer) {
                try await api.updatePlaylist(playlistId: playlistId, songIndexesToRemove: [position])
                refusal = nil
            } else {
                refusal = Self.playlistChangedMessage
            }
            if let refusal { showEditError(refusal) }
        } catch {
            showEditError(NavidromeAPI.editMessage(for: error, fallback: "Failed to remove track."))
        }
        await loadPlaylist(id: playlistId)
    }

    /// The position to remove on the server, or nil when it can't be told
    /// which copy was meant (same rule as Android):
    /// - the tapped row, if the server's list is exactly the screen's;
    /// - else the song's position, if it is there exactly once on the screen
    ///   and exactly once on the server;
    /// - else nothing.
    nonisolated static func removalPosition(of songId: String, tapped index: Int,
                                            onScreen: [String], onServer: [String]) -> Int? {
        if onServer == onScreen, onServer.indices.contains(index), onServer[index] == songId {
            return index
        }
        let onServerAt = onServer.indices.filter { onServer[$0] == songId }
        guard onScreen.filter({ $0 == songId }).count == 1, onServerAt.count == 1 else { return nil }
        return onServerAt[0]
    }

    static let playlistChangedMessage = "The playlist changed. It has been reloaded."

    static let playlistHiddenSongsMessage =
        "This playlist has songs the server can't play, so songs can't be removed here. Remove them on the server first."

    /// Why a remove must not be sent because of songs `getPlaylist` hid, or nil
    /// if it may. Only Navidrome before 0.65 hides them. `fetched`'s own
    /// songCount can't tell (it is the number shown); `getPlaylists` reads the
    /// stored count, which counts every entry. A playlist `getPlaylists` no
    /// longer lists was changed elsewhere (deleted, or made private), as Android.
    private func hiddenSongsRefusal(_ fetched: Playlist, shown: Int) async throws -> String? {
        guard let version = fetched.navidromeVersion, Self.navidromeHidesSongsFromIndex(version) else { return nil }
        guard let stored = try await api.getPlaylists().first(where: { $0.id == fetched.id }) else {
            return Self.playlistChangedMessage
        }
        return stored.songCount == shown ? nil : Self.playlistHiddenSongsMessage
    }

    /// True for Navidrome before 0.65.0, whose `songIndexToRemove` counts songs
    /// `getPlaylist` hides (fixed by navidrome PR #6468). A version it can't
    /// read ("dev", "") counts as old, and so does a 0.65.0 pre-release
    /// ("0.65.0-SNAPSHOT"), which may predate the fix, as Android: the extra
    /// check only costs one request.
    nonisolated static func navidromeHidesSongsFromIndex(_ serverVersion: String) -> Bool {
        let numbers = serverVersion.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        let parts = numbers.split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { return true }
        let preRelease = numbers.hasSuffix(".0") && serverVersion.dropFirst(numbers.count).hasPrefix("-")
        return major == 0 && (minor < 65 || minor == 65 && preRelease)
    }

    /// Adds a track to an existing playlist, then refreshes the playlist detail
    /// if that playlist is currently selected.
    public func addTrackToPlaylist(playlistId: String, trackId: String) async {
        do {
            try await api.updatePlaylist(playlistId: playlistId, songIdsToAdd: [trackId])
            if selectedPlaylist?.id == playlistId {
                await loadPlaylist(id: playlistId)
            }
        } catch {
            showEditError(NavidromeAPI.editMessage(for: error, fallback: "Failed to add track to playlist."))
        }
    }
}
