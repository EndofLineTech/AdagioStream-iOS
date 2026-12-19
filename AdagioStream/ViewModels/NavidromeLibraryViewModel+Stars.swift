// NavidromeLibraryViewModel+Stars.swift
// Star/rating actions domain (65x.2, beads_mobilemusic-01a). This is the one
// genuinely cross-domain slice: toggling a star or setting a rating has to
// reach into whichever entity (album/playlist/genre track, the selected
// album, or the selected artist) currently owns the given id. Those
// properties (`selectedAlbumStarState`, `albumTrackStarStates`,
// `selectedArtistStarState`, `playlistTrackStarStates`, `starError`) stay on
// the main type — this file carries the toggle/rate/clear logic only.

import Foundation

extension NavidromeLibraryViewModel {

    public func clearStarError() { starError = nil }

    /// Toggles the star for any Navidrome entity (track, album, or artist).
    ///
    /// A star belongs to the item, not to a screen, so the caller passes the state
    /// the user is looking at (`currentlyStarred`) and every loaded copy of `id`
    /// (album, playlist, genre, browse and search state) is set to the opposite
    /// before the request, and back again if it fails.
    public func toggleStar(id: String, currentlyStarred: Bool) async {
        setStarred(!currentlyStarred, id: id)
        do {
            if currentlyStarred {
                try await api.unstar(id: id)
            } else {
                try await api.star(id: id)
            }
        } catch let apiErr as NavidromeAPI.APIError {
            setStarred(currentlyStarred, id: id)
            starError = apiErr.errorDescription ?? "Failed to update star."
        } catch {
            setStarred(currentlyStarred, id: id)
            starError = error.localizedDescription
        }
    }

    /// Writes `starred` into every loaded state that holds `id`. Never inserts.
    private func setStarred(_ starred: Bool, id: String) {
        albumTrackStarStates[id]?.starred = starred
        playlistTrackStarStates[id]?.starred = starred
        genreTrackStarStates[id]?.starred = starred
        searchSongStarStates[id]?.starred = starred
        browseAlbumStarStates[id]?.starred = starred
        searchAlbumStarStates[id]?.starred = starred
        if id == selectedAlbum?.id { selectedAlbumStarState?.starred = starred }
        if id == selectedArtist?.id { selectedArtistStarState?.starred = starred }
    }

    /// Sets a 0–5 rating for a track or album.  0 clears the rating.
    ///
    /// Updates the local star-state dictionary optimistically, then reverts on failure.
    public func setRating(id: String, rating: Int) async {
        let previousRating: Int?
        if albumTrackStarStates[id] != nil {
            previousRating = albumTrackStarStates[id]?.userRating
            albumTrackStarStates[id]?.userRating = rating == 0 ? nil : rating
        } else if id == selectedAlbum?.id {
            previousRating = selectedAlbumStarState?.userRating
            selectedAlbumStarState?.userRating = rating == 0 ? nil : rating
        } else {
            return
        }
        do {
            try await api.setRating(id: id, rating: rating)
        } catch let apiErr as NavidromeAPI.APIError {
            // Revert
            if albumTrackStarStates[id] != nil {
                albumTrackStarStates[id]?.userRating = previousRating
            } else {
                selectedAlbumStarState?.userRating = previousRating
            }
            starError = apiErr.errorDescription ?? "Failed to set rating."
        } catch {
            if albumTrackStarStates[id] != nil {
                albumTrackStarStates[id]?.userRating = previousRating
            } else {
                selectedAlbumStarState?.userRating = previousRating
            }
            starError = error.localizedDescription
        }
    }
}
