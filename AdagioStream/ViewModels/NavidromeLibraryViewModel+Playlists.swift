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

    /// Removes tracks from a playlist by their **index** positions, then
    /// refreshes the playlist detail.
    ///
    /// Subsonic removal is index-based (0-origin position in the playlist).
    /// The caller must pass the correct indices relative to the current track list.
    ///
    /// beads_mobilemusic-aihb: the playlist is reloaded after a failure too.
    /// A lost answer (timeout, dropped connection) can hide a remove the server
    /// already made; keeping the old list would make the next index point at
    /// the wrong song. If that reload fails, `loadPlaylist` leaves an empty
    /// list in the error state, so nothing stale can be removed.
    public func removeTracksFromPlaylist(playlistId: String, indexes: [Int]) async {
        guard !isRemovingPlaylistTracks else { return }
        isRemovingPlaylistTracks = true
        defer { isRemovingPlaylistTracks = false }
        do {
            try await api.updatePlaylist(playlistId: playlistId, songIndexesToRemove: indexes)
        } catch let apiErr as NavidromeAPI.APIError {
            playlistEditError = apiErr.errorDescription ?? "Failed to remove track."
        } catch {
            playlistEditError = error.localizedDescription
        }
        await loadPlaylist(id: playlistId)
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
