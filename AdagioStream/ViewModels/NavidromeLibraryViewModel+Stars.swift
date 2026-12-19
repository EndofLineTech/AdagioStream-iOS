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

    /// Toggles the star for a song, album or artist.
    ///
    /// A star belongs to the item, not to a screen, so the caller passes the state
    /// the user is looking at (`currentlyStarred`) and every loaded copy of `id`
    /// of the same `kind` is set to the opposite before the request, and back
    /// again if it fails. A song and an album sharing an id are separate items.
    public func toggleStar(id: String, kind: NavidromeAPI.StarKind, currentlyStarred: Bool) async {
        setStarred(!currentlyStarred, id: id, kind: kind)
        do {
            if currentlyStarred {
                try await api.unstar(id: id, kind: kind)
            } else {
                try await api.star(id: id, kind: kind)
            }
        } catch let apiErr as NavidromeAPI.APIError {
            setStarred(currentlyStarred, id: id, kind: kind)
            starError = apiErr.errorDescription ?? "Failed to update star."
        } catch {
            setStarred(currentlyStarred, id: id, kind: kind)
            starError = error.localizedDescription
        }
    }

    /// Writes `starred` into every loaded state that holds `id` as `kind`. Never inserts.
    private func setStarred(_ starred: Bool, id: String, kind: NavidromeAPI.StarKind) {
        update(id: id, kind: kind) { $0.starred = starred }
    }

    /// Writes `rating` (nil clears) into every loaded copy of `id`. Never inserts.
    private func setLocalRating(_ rating: Int?, id: String, kind: NavidromeAPI.StarKind) {
        update(id: id, kind: kind) { $0.userRating = rating }
    }

    private func apply(_ states: inout [String: NavidromeAPI.StarState], _ id: String,
                       _ change: (inout NavidromeAPI.StarState) -> Void) {
        if var v = states[id] { change(&v); states[id] = v }
    }

    private func update(id: String, kind: NavidromeAPI.StarKind,
                        _ change: (inout NavidromeAPI.StarState) -> Void) {
        switch kind {
        case .song:
            apply(&albumTrackStarStates, id, change)
            apply(&playlistTrackStarStates, id, change)
            apply(&genreTrackStarStates, id, change)
            apply(&searchSongStarStates, id, change)
        case .album:
            apply(&browseAlbumStarStates, id, change)
            apply(&searchAlbumStarStates, id, change)
            if id == selectedAlbum?.id, var v = selectedAlbumStarState { change(&v); selectedAlbumStarState = v }
        case .artist:
            if id == selectedArtist?.id, var v = selectedArtistStarState { change(&v); selectedArtistStarState = v }
        }
    }

    /// Sets a 0–5 rating for a song or album.  0 clears the rating.
    ///
    /// Like `toggleStar`, the caller passes the rating the user is looking at
    /// (`currentRating`); every loaded copy of `id` takes the new value before the
    /// request and goes back to `currentRating` if it fails.
    public func setRating(id: String, kind: NavidromeAPI.StarKind, rating: Int, currentRating: Int?) async {
        setLocalRating(rating == 0 ? nil : rating, id: id, kind: kind)
        do {
            try await api.setRating(id: id, rating: rating)
        } catch let apiErr as NavidromeAPI.APIError {
            setLocalRating(currentRating, id: id, kind: kind)
            starError = apiErr.errorDescription ?? "Failed to set rating."
        } catch {
            setLocalRating(currentRating, id: id, kind: kind)
            starError = error.localizedDescription
        }
    }
}
