import MediaPlayer
@preconcurrency import VLCKitSPM

// beads_mobilemusic-t96.14: mechanical split of AudioPlayerService along MARK
// boundaries. Zero behavior change from the pre-split file.
// MPNowPlayingInfoCenter publishing (radio + library track) and the
// remote-command seek action (registration: RemoteCommandConfigurator).
extension AudioPlayerService {
    /// Updates `MPNowPlayingInfoCenter` for a track playing in `.library` mode.
    ///
    /// Sets elapsed time, duration, and playback rate so the lock-screen /
    /// Control Center / CarPlay show a live progress bar and a functional
    /// scrubber.  iOS extrapolates the moving position from
    /// `MPNowPlayingInfoPropertyElapsedPlaybackTime` + `PlaybackRate`, so
    /// updates on every timer tick (0.5–3 s) are sufficient — no tight timer needed.
    ///
    /// Called from `startLibraryTrack`, the async artwork fetch, `syncState`
    /// (via the per-mode dispatch at the bottom of the state machine), and
    /// `pause()`.  The radio path continues to call `updateNowPlayingInfo()` unchanged.
    ///
    /// **Elapsed change-detection:**
    /// The `changed` guard is intentionally bypassed for elapsed / rate so that
    /// pause→resume transitions are always flushed even when title / artist
    /// haven't changed.  A rate change from 0.0→1.0 without a matching elapsed
    /// update would freeze the lock-screen scrubber at the paused position.
    internal func updateNowPlayingInfoForTrack() {
        guard let track = currentTrack else { return }

        let title = track.title
        // Artist for the lock screen: the display name threaded in from the album
        // context (via play(track:displayArtistName:via:)).  When none was supplied
        // (e.g. playlist/search playback) we show an empty string rather than the
        // opaque artistId — Track has no denormalised artist name (bug hzl).
        let artist = startsAfterCall ? Self.startsAfterCallText : currentTrackArtistName ?? ""
        let artwork = currentTrackArtwork
        let isLive = false
        // Rate: 1.0 only while audio is actually playing (iOS interpolates);
        // 0.0 when paused or buffering, so the scrubber holds still during a
        // fill.  playbackState follows buttonPauses (connecting is .playing,
        // see NowPlayingInfoBuilder.playbackState) so we stay the now-playing app.
        let rate: Double = isPlaying ? 1.0 : 0.0
        let state = NowPlayingInfoBuilder.playbackState(buttonPauses: buttonPauses)
        let elapsed = sleepHoldPosition ?? NowPlayingInfoBuilder.elapsedSeconds(vlcTimeMs: mediaPlayer.time.intValue)
        let duration = NowPlayingInfoBuilder.trackDuration(
            vlcLengthMs: mediaPlayer.media?.length.intValue ?? 0,
            fallbackSeconds: track.duration
        )

        // Metadata fields that warrant a full re-publish (title, artist, etc.)
        let metaChanged = title != lastNowPlayingTitle
            || artist != lastNowPlayingArtist
            || isLive != lastNowPlayingIsLive
            || artwork !== lastNowPlayingArtwork

        // Rate / elapsed always re-published on rate change or elapsed drift > 1 s.
        // This ensures pause→resume and seek flush the scrubber immediately.
        let elapsedDrift = abs(elapsed - (lastNowPlayingElapsed ?? -99))
        let rateChanged = rate != lastNowPlayingRate
        let stateChanged = state != lastNowPlayingState
        let needsElapsedUpdate = rateChanged || stateChanged || elapsedDrift > 1.0

        guard metaChanged || needsElapsedUpdate else { return }

        lastNowPlayingTitle = title
        lastNowPlayingArtist = artist
        lastNowPlayingIsLive = isLive
        lastNowPlayingRate = rate
        lastNowPlayingState = state
        lastNowPlayingArtwork = artwork
        lastNowPlayingElapsed = elapsed

        let info = NowPlayingInfoBuilder.info(for: .init(
            title: title, artist: artist, albumTitle: nil,
            isLive: isLive, rate: rate, elapsed: elapsed, duration: duration, artwork: artwork
        ))

        // d6q.6: Publish elapsed + duration for the in-app seek bar.
        // Only update when the value changed meaningfully (>0.1s drift) to
        // avoid spurious SwiftUI redraws on every timer tick.
        if abs(elapsed - trackElapsed) > 0.1 { trackElapsed = elapsed }
        if trackDuration != duration { trackDuration = duration }

        publishNowPlayingInfo(info, state: state)
        log.log("NowPlaying (track): title=\"\(title)\", artist=\"\(artist)\", isLive=false, state=\(nowPlayingStateName(state)), elapsed=\(String(format: "%.1f", elapsed))s, duration=\(duration.map { String(format: "%.1f", $0) } ?? "nil")s, rate=\(rate)", category: .player)
    }
    // MARK: - Now Playing Info

    public func refreshNowPlayingInfo() {
        // Force a full re-publish, not just an artwork refresh.  Clearing
        // every change-detection field guarantees the next updateNowPlayingInfo
        // writes to MPNowPlayingInfoCenter regardless of whether values
        // appear unchanged — needed because some CarPlay head units only
        // pick up metadata after a fresh write, even if MPNowPlayingInfoCenter
        // already holds the right data (bd 651.1).
        lastNowPlayingTitle = nil
        lastNowPlayingArtist = nil
        lastNowPlayingIsLive = nil
        lastNowPlayingRate = nil
        lastNowPlayingState = nil
        lastNowPlayingArtwork = nil
        lastNowPlayingElapsed = nil
        if currentTrack != nil {
            updateNowPlayingInfoForTrack()
        } else {
            updateNowPlayingInfo()
        }
    }

    internal func updateNowPlayingInfo() {
        guard let channel = currentChannel else { return }

        let title: String
        var artist: String
        let artwork: MPMediaItemArtwork?
        let source: String

        let stillLoading = isBuffering && !isPlaying

        if channelNameOverlayActive {
            // Briefly show the channel name so the user knows which station
            // they switched to (e.g. via steering-wheel controls on CarPlay).
            title = channel.name
            artist = channel.group
            artwork = currentArtwork
            source = "channelNameOverlay"
        } else if let track = sxmService.currentTrack,
                  !SXMSportsPriority.gameOutranksTrack(ESPNScoreService.shared.gamesByChannel[channel.id], preferScores: SXMSportsPriority.preferScores) {
            title = track.title
            artist = track.artistDisplay
            artwork = artworkDisplayMode == .coverArt ? (sxmArtwork ?? currentArtwork) : currentArtwork
            source = "sxm"
        } else if let game = ESPNScoreService.shared.gamesByChannel[channel.id] {
            title = game.nowPlayingTitle
            artist = game.nowPlayingSubtitle
            artwork = currentArtwork
            source = "espn"
        } else if let st = streamTitle {
            title = st
            artist = streamArtist ?? channel.name
            artwork = currentArtwork
            source = "streamMetadata"
        } else if let epg = ProviderManager.shared.epgData.entries(for: channel)?.first(where: \.isCurrentlyAiring) {
            title = epg.title
            artist = channel.name
            artwork = currentArtwork
            source = "epg"
        } else {
            title = channel.name
            artist = stillLoading ? "Loading..." : channel.group
            artwork = currentArtwork
            source = stillLoading ? "fallback-loading" : "fallback-channel"
        }

        // Paused, interrupted or behind live: the subtitle is the status line.
        // Coarse, so a growing buffer re-publishes every 5 s and not every 1 s.
        if !channelNameOverlayActive, let timeShiftStatus {
            artist = TimeShift.statusLine(TimeShift.coarse(timeShiftStatus))
        }
        if startsAfterCall { artist = Self.startsAfterCallText }

        let isLive = radioDelay == 0
        // Live radio has no scrubber, so the rate can follow the button (n1y3):
        // iOS draws the lock screen / CarPlay play/pause icon from it.
        let rate: Double = buttonPauses ? 1.0 : 0.0
        let state = NowPlayingInfoBuilder.playbackState(buttonPauses: buttonPauses)

        // Skip IPC call if nothing changed
        let changed = title != lastNowPlayingTitle
            || artist != lastNowPlayingArtist
            || isLive != lastNowPlayingIsLive
            || rate != lastNowPlayingRate
            || state != lastNowPlayingState
            || artwork !== lastNowPlayingArtwork
        guard changed else { return }

        lastNowPlayingTitle = title
        lastNowPlayingArtist = artist
        lastNowPlayingIsLive = isLive
        lastNowPlayingRate = rate
        lastNowPlayingState = state
        lastNowPlayingArtwork = artwork

        let info = NowPlayingInfoBuilder.info(for: .init(
            title: title, artist: artist, albumTitle: channel.name,
            isLive: isLive, rate: rate, elapsed: nil, duration: nil, artwork: artwork
        ))

        publishNowPlayingInfo(info, state: state)
        log.log("NowPlaying set: source=\(source), title=\"\(title)\", artist=\"\(artist)\", album=\"\(channel.name)\", isLive=\(isLive), state=\(nowPlayingStateName(state)), rate=\(rate), hasArtwork=\(artwork != nil)", category: .player)
    }

    /// Publishes now-playing info to the system — the tail shared by
    /// `updateNowPlayingInfo` (radio) and `updateNowPlayingInfoForTrack`
    /// (library). Source selection and change-detection differ per caller
    /// and stay inline in each; only the actual publish is common.
    private func publishNowPlayingInfo(_ info: [String: Any], state: MPNowPlayingPlaybackState) {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = state
    }

    private func nowPlayingStateName(_ state: MPNowPlayingPlaybackState) -> String {
        switch state {
        case .playing: return "playing"
        case .paused: return "paused"
        case .stopped: return "stopped"
        case .interrupted: return "interrupted"
        case .unknown: return "unknown"
        @unknown default: return "raw(\(state.rawValue))"
        }
    }

    internal func fetchSXMArtwork(url: URL, trackID: String) {
        Task {
            guard let image = await ImageCacheService.shared.ephemeralImage(for: url) else { return }
            guard self.sxmService.currentTrack?.id == trackID else { return }
            self.sxmArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.updateNowPlayingInfo()
        }
    }

    internal func fetchArtwork(for channel: Channel) {
        guard let logoURL = channel.logoURL else { return }
        Task {
            guard let image = await ImageCacheService.shared.image(for: logoURL) else { return }
            guard self.currentChannel?.id == channel.id else { return }
            self.currentArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.updateNowPlayingInfo()
        }
    }

    internal func clearNowPlayingInfo() {
        log.log("NowPlaying cleared", category: .player)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        lastNowPlayingTitle = nil
        lastNowPlayingArtist = nil
        lastNowPlayingIsLive = nil
        lastNowPlayingRate = nil
        lastNowPlayingState = nil
        lastNowPlayingArtwork = nil
        lastNowPlayingElapsed = nil
    }

    // MARK: - Remote Commands

    /// Seek requested by the lock-screen / CarPlay scrubber. Registration and
    /// the source gate live in RemoteCommandConfigurator (aqz.3). A book's
    /// position is book-global, so it goes through the in-app book seek: the
    /// right file of a multi-file book, and the place saved (parity-1yf).
    internal func seekFromRemoteCommand(toSeconds positionSeconds: Double) {
        if case .audiobook = playbackSource { return seekAudiobook(toGlobal: positionSeconds) }
        seek(to: positionSeconds)
    }
}

extension AudioPlayerService: RemoteCommandTarget {}
