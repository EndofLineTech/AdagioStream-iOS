import MediaPlayer

/// beads_mobilemusic-aqz.2: builds the `MPNowPlayingInfoCenter.nowPlayingInfo`
/// dictionary from an explicit snapshot. Pure: no service state, no VLC, no
/// MPNowPlayingInfoCenter writes. AudioPlayerService picks the values per
/// mode (radio / library track / audiobook), runs its own change-detection,
/// and publishes the result.
enum NowPlayingInfoBuilder {
    struct Snapshot {
        var title: String
        var artist: String
        /// nil omits `MPMediaItemPropertyAlbumTitle` (library tracks).
        var albumTitle: String?
        var isLive: Bool
        var rate: Double
        /// Seconds. nil omits `ElapsedPlaybackTime` (radio).
        var elapsed: Double?
        /// Seconds. nil omits `PlaybackDuration` (radio, or unknown length).
        var duration: Double?
        var artwork: MPMediaItemArtwork?
    }

    static func info(for snapshot: Snapshot) -> [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: snapshot.title,
            MPMediaItemPropertyArtist: snapshot.artist,
            MPNowPlayingInfoPropertyIsLiveStream: snapshot.isLive,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.rate,
        ]
        if let albumTitle = snapshot.albumTitle {
            info[MPMediaItemPropertyAlbumTitle] = albumTitle
        }
        if let elapsed = snapshot.elapsed {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        }
        if let duration = snapshot.duration {
            info[MPMediaItemPropertyPlaybackDuration] = NSNumber(value: duration)
        }
        if let artwork = snapshot.artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        return info
    }

    /// VLC position (ms) to seconds. `VLCTime.intValue` is -1 when no
    /// position is known yet; clamp to 0.
    static func elapsedSeconds(vlcTimeMs: Int32) -> Double {
        vlcTimeMs > 0 ? Double(vlcTimeMs) / 1000.0 : 0.0
    }

    /// Prefer VLC's runtime length (known once the stream is parsed), fall
    /// back to the database `Track.duration`; nil when neither is positive.
    static func trackDuration(vlcLengthMs: Int32, fallbackSeconds: Int?) -> Double? {
        if vlcLengthMs > 0 { return Double(vlcLengthMs) / 1000.0 }
        if let fallbackSeconds, fallbackSeconds > 0 { return Double(fallbackSeconds) }
        return nil
    }

    /// The app's play/pause button (AudioPlayerService.buttonPauses, n1y3).
    /// Connecting counts as playing, so the system keeps us as the
    /// now-playing app while a stream (re)fills.
    static func playbackState(buttonPauses: Bool) -> MPNowPlayingPlaybackState {
        buttonPauses ? .playing : .paused
    }
}
