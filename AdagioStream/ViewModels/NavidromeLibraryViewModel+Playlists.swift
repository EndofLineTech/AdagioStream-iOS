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
    public func loadPlaylists() async {
        guard playlistsState != .loading else { return }
        playlists = []
        playlistsState = .loading
        do {
            let loaded = try await api.getPlaylists()
            playlists = loaded.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            playlistsState = loaded.isEmpty ? .empty : .loaded
        } catch let apiErr as NavidromeAPI.APIError {
            playlistsState = .error(apiErr.errorDescription ?? "Unknown error")
        } catch {
            playlistsState = .error(error.localizedDescription)
        }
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
        } catch let apiErr as NavidromeAPI.APIError {
            guard generation == playlistLoadGeneration, id == openPlaylistID else { return }
            playlistTracksState = .error(apiErr.errorDescription ?? "Unknown error")
        } catch {
            guard generation == playlistLoadGeneration, id == openPlaylistID else { return }
            playlistTracksState = .error(error.localizedDescription)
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

    /// Clears any surfaced playlist edit error.
    public func clearPlaylistEditError() {
        playlistEditError = nil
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
            await loadPlaylists()
            return created
        } catch let apiErr as NavidromeAPI.APIError {
            playlistEditError = apiErr.errorDescription ?? "Failed to create playlist."
            return nil
        } catch {
            playlistEditError = error.localizedDescription
            return nil
        }
    }

    /// Deletes a playlist by ID, then refreshes the playlist list.
    public func deletePlaylist(id: String) async {
        do {
            try await api.deletePlaylist(id: id)
            // If we were viewing this playlist, reset the detail.
            if selectedPlaylist?.id == id {
                resetPlaylistDetail()
            }
            await loadPlaylists()
        } catch let apiErr as NavidromeAPI.APIError {
            playlistEditError = apiErr.errorDescription ?? "Failed to delete playlist."
        } catch {
            playlistEditError = error.localizedDescription
        }
    }

    /// Renames an existing playlist, then refreshes the playlist list and
    /// the detail view if the renamed playlist is currently selected.
    public func renamePlaylist(id: String, newName: String) async {
        do {
            try await api.updatePlaylist(playlistId: id, name: newName)
            // Refresh both list and detail.
            await loadPlaylists()
            if selectedPlaylist?.id == id {
                await loadPlaylist(id: id)
            }
        } catch let apiErr as NavidromeAPI.APIError {
            playlistEditError = apiErr.errorDescription ?? "Failed to rename playlist."
        } catch {
            playlistEditError = error.localizedDescription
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
        // Two removes at once would both read the list before either lands.
        guard !isRemovingPlaylistTracks else { return }
        isRemovingPlaylistTracks = true
        defer { isRemovingPlaylistTracks = false }
        let onScreen = playlistTracks.map(\.id)
        do {
            let (fetched, tracks) = try await api.getPlaylist(id: playlistId)
            let onServer = tracks.map(\.id)
            let refusal: String?
            if try await hasHiddenSongs(fetched, shown: onServer.count) {
                refusal = Self.playlistHiddenSongsMessage
            } else if let position = Self.removalPosition(of: songId, tapped: index,
                                                          onScreen: onScreen, onServer: onServer) {
                try await api.updatePlaylist(playlistId: playlistId, songIndexesToRemove: [position])
                refusal = nil
            } else {
                refusal = "The playlist changed. It has been reloaded."
            }
            if let refusal { playlistEditError = refusal }
        } catch let apiErr as NavidromeAPI.APIError {
            playlistEditError = apiErr.errorDescription ?? "Failed to remove track."
        } catch {
            playlistEditError = error.localizedDescription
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

    static let playlistHiddenSongsMessage =
        "This playlist has songs the server can't play, so songs can't be removed here. Remove them on the server first."

    /// True if `fetched` comes from Navidrome before 0.65 and `getPlaylist`
    /// hid some of its songs. Its own songCount can't tell (it is the number
    /// shown); `getPlaylists` reads the stored count, which counts every entry.
    /// A playlist missing from `getPlaylists` counts as hiding songs.
    private func hasHiddenSongs(_ fetched: Playlist, shown: Int) async throws -> Bool {
        guard let version = fetched.navidromeVersion, Self.navidromeHidesSongsFromIndex(version) else { return false }
        let stored = try await api.getPlaylists().first { $0.id == fetched.id }?.songCount
        return stored != shown
    }

    /// True for Navidrome before 0.65.0, whose `songIndexToRemove` counts songs
    /// `getPlaylist` hides (fixed by navidrome PR #6468). A version it can't
    /// read ("dev", "") counts as old: the extra check only costs one request.
    nonisolated static func navidromeHidesSongsFromIndex(_ serverVersion: String) -> Bool {
        let parts = serverVersion.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }.split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { return true }
        return major == 0 && minor < 65
    }

    /// Adds a track to an existing playlist, then refreshes the playlist detail
    /// if that playlist is currently selected.
    public func addTrackToPlaylist(playlistId: String, trackId: String) async {
        do {
            try await api.updatePlaylist(playlistId: playlistId, songIdsToAdd: [trackId])
            if selectedPlaylist?.id == playlistId {
                await loadPlaylist(id: playlistId)
            }
        } catch let apiErr as NavidromeAPI.APIError {
            playlistEditError = apiErr.errorDescription ?? "Failed to add track to playlist."
        } catch {
            playlistEditError = error.localizedDescription
        }
    }
}
