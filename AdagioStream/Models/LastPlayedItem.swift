import Foundation

/// Typed record of the most recent thing the user played, across every
/// playback source (beads_mobilemusic-cpr kickback — CarPlay reconnect
/// resume's "last played" option must resume the previously playing ITEM,
/// not just radio channels).
///
/// Written at each of the four play funnels:
///   - `AudioPlayerService.play(channel:)`
///   - `AudioPlayerService+Audiobook.playAudiobook(_:via:startGlobalTime:)`
///   - `AudioPlayerService+Audiobook.playPodcastEpisode(_:via:context:listPlace:)`
///   - `AudioPlayerService+Queue.startLibraryTrack(_:inQueue:at:via:)`
/// and read by `CarPlayTemplateManager.resolveCarPlayResumeTarget()` and, for Play with
/// nothing loaded, `AudioPlayerService.reopenLastPlayed()`.
///
/// Persisted directly to UserDefaults as JSON — mirrors the pre-existing
/// `lastPlayedChannelID` key's write-on-every-play pattern rather than
/// routing through `AppSettings`/`PersistenceService`, which is for
/// user-configurable settings, not a last-played breadcrumb.
public enum LastPlayedItem: Codable, Equatable {
    case channel(id: String, providerName: String?)
    case audiobook(id: String)
    /// `queue`/`index`: the song's queue and where it is in it, as Android's `LastPlayed.LibraryTrack`, so Play
    /// reopens it there without the server, offline too (beads_mobilemusic-vb7j). A `Track` is IDs, titles and
    /// numbers: no login or URL. Nil in records from before they were saved.
    case libraryTrack(id: String, albumId: String, queue: [Track]? = nil, index: Int? = nil)
    case podcastEpisode(showId: String, episodeId: String)

    private static let storageKey = "lastPlayedItem"

    /// Test seam (cpr kickback round 2, Fix 3): overridden in tests to a
    /// dedicated suite so reads/writes here don't touch real app state or
    /// leak between tests. Production always uses `.standard`.
    static var defaults: UserDefaults = .standard

    public static func load() -> LastPlayedItem? {
        guard let data = defaults.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(LastPlayedItem.self, from: data)
    }

    public func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        Self.defaults.set(data, forKey: Self.storageKey)
    }

    public static func clear() {
        defaults.removeObject(forKey: storageKey)
        defaults.removeObject(forKey: placeKey)
    }

    private static let placeKey = "lastPlayedTrackPlace"

    /// Where the last-played song is, as Android's position sidecar: saved as it plays, so the queue isn't rewritten.
    static func savePlace(_ seconds: Double, trackID: String) {
        defaults.set(["id": trackID, "seconds": seconds], forKey: placeKey)
    }

    static func place(trackID: String) -> Double? {
        guard let saved = defaults.dictionary(forKey: placeKey), saved["id"] as? String == trackID else { return nil }
        return saved["seconds"] as? Double
    }
}
