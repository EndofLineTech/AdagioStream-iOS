import Foundation

/// What Play with nothing loaded, or the CarPlay reconnect resume, starts: the last-played item.
enum LastPlayedTarget: Equatable {
    case channel(Channel)
    case audiobook(id: String)
    case podcastEpisode(showId: String, episodeId: String)
    case libraryTrack(id: String, albumId: String, queue: [Track]? = nil, index: Int? = nil)
}

/// Play with nothing loaded — lock screen, Control Center, headphones, CarPlay, Siri; after a book
/// ended, a stop or a relaunch — reopens the last-played item, as Android's `onPlaybackResumption`
/// (beads_mobilemusic-d97g, parity-c2a).
extension AudioPlayerService {

    /// Android's `ResumptionPolicy.resolve`: a channel that is gone, or an item whose kind of account
    /// is, is nothing. `channel` finds a saved channel ID (and its account's name) in the loaded list.
    /// No record: the channel-only one from before `LastPlayedItem`.
    nonisolated static func lastPlayedTarget(
        _ item: LastPlayedItem?, legacyChannelID: String?,
        channel: (_ id: String, _ account: String?) -> Channel?,
        hasAudiobookshelf: Bool, hasSubsonic: Bool
    ) -> LastPlayedTarget? {
        switch item {
        case .channel(let id, let account): return channel(id, account).map(LastPlayedTarget.channel)
        case .audiobook(let id): return hasAudiobookshelf ? .audiobook(id: id) : nil
        case .podcastEpisode(let show, let episode): return hasAudiobookshelf ? .podcastEpisode(showId: show, episodeId: episode) : nil
        case .libraryTrack(let id, let albumId, let queue, let index):
            return hasSubsonic ? .libraryTrack(id: id, albumId: albumId, queue: queue, index: index) : nil
        case nil: return legacyChannelID.flatMap { channel($0, nil) }.map(LastPlayedTarget.channel)
        }
    }

    /// Android's `Request.isOver`: a finished book or episode starts over only when the listener
    /// taps it (parity-t68.66). One that nobody tapped, at its end, starts nothing. `place`: where it would go on.
    nonisolated static func isOver(unasked: Bool, place: Double?, total: Double) -> Bool {
        guard unasked, let place, total > 0 else { return false }
        return place >= total - itemEndTolerance
    }

    /// Android's `lastPlayedTarget(hiddenToo: true)`: the app may have just started, so this waits for the
    /// accounts, and for a channel the channels, up to 20 s (Android's `PLAY_REQUEST_LIMIT_MS`). A pick,
    /// pause, stop or call meanwhile starts nothing.
    func reopenLastPlayed(providers: ProviderManager = .shared) {
        if let reopenLastHook { return reopenLastHook() }
        let generation = playbackGeneration
        let item = LastPlayedItem.load()
        let legacy = UserDefaults.standard.string(forKey: "lastPlayedChannelID")
        let needsChannels: Bool
        switch item {
        case .channel: needsChannels = true
        case nil: needsChannels = legacy != nil
        default: needsChannels = false
        }
        Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(20)
            // ponytail: polls; a publisher if 250 ms ever matters.
            while !providers.didHydrateProviders || (needsChannels && providers.visibleChannels.isEmpty), Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let self, self.mayReopen(since: generation) else { return }
            let target = Self.lastPlayedTarget(
                item, legacyChannelID: legacy,
                channel: { ($1 == nil ? providers.channel(savedAs: $0) : providers.channel(savedAs: $0, account: $1)) ?? providers.loadedChannel(savedAs: $0) },  // hidden ones too, as Android
                hasAudiobookshelf: providers.audiobookshelfAPI != nil, hasSubsonic: providers.subsonicAPI != nil
            )
            guard let target else { return self.log.log("Play with nothing loaded: nothing to reopen", category: .player) }
            if case .channel(let channel) = target {
                self.log.log("Play with nothing loaded: reopening channel \"\(channel.name)\"", category: .player)
                // Next and previous keep the list it was tapped in, if this run still has it.
                if !self.channels.contains(where: { $0.id == channel.id }) { self.channels = providers.visibleChannels }
                return self.play(channel: channel)
            }
            self.openUnasked(target, providers: providers) { [weak self] in self?.mayReopen(since: generation) == true }
        }
    }

    /// Android's `ResumptionPolicy` for a song: paused at its very end, nothing would play from there, so from the start.
    nonisolated static func songPlace(_ place: Double?, duration: Int?) -> Double {
        guard let place else { return 0 }
        guard let duration, duration > 0 else { return place }
        return place >= Double(duration) - 1 ? 0 : place
    }

    private func mayReopen(since generation: Int) -> Bool {
        playbackGeneration == generation && !hasActivePlayback && !callHolds
    }

    /// Opens the last book, episode or track, which nobody tapped, through its normal open path: that
    /// path finds the place (queued, saved or the server's), never this. Android's `resumeUnasked`:
    /// a finished book or episode starts nothing, and nothing failing to open shows an error.
    /// Offline (or the server can't be reached), a book or episode plays from its download if it has one.
    /// `mayStart` is asked after each fetch. A channel is the caller's.
    func openUnasked(_ target: LastPlayedTarget, providers: ProviderManager, mayStart: @escaping @MainActor () -> Bool) {
        let offlineMode = settingsViewModel?.settings.offlineMode ?? false
        switch target {
        case .channel:
            return

        case .audiobook(let id):
            guard let api = providers.audiobookshelfAPI else { return }
            Task { @MainActor [weak self] in
                // Fresh, with this user's progress: whether it is finished.
                let dto = offlineMode ? nil : try? await api.item(id: id)
                let book = dto?.toRecord(libraryIdFallback: "", updatedAt: Int(Date().timeIntervalSince1970))
                    ?? DownloadManager.shared.downloadedBook(itemID: id, accountID: api.auth.providerID)?.reconstructedBook()
                guard let book, let self, mayStart() else { return }
                self.log.log("Reopening audiobook \"\(book.title)\"", category: .player)
                self.playAudiobook(book, via: api, unasked: true)
            }

        case .podcastEpisode(let showId, let episodeId):
            guard let api = providers.audiobookshelfAPI else { return }
            Task { @MainActor [weak self] in
                let item = offlineMode ? nil : try? await api.item(id: showId)
                let resolved: (episode: ABSEpisodeDTO, context: PodcastPlaybackContext)?
                if let item, let episode = item.episodes().first(where: { $0.id == episodeId }) {
                    let episodes = PodcastPlaybackContext.sortedEpisodes(item.episodes(), order: .newestFirst)
                    resolved = (episode, PodcastPlaybackContext(libraryItemId: showId, showTitle: item.showTitle, episodes: episodes, order: .newestFirst))
                } else {
                    resolved = DownloadManager.shared.downloadedEpisode(showID: showId, episodeID: episodeId, accountID: api.auth.providerID)?.reconstructedEpisode()
                }
                guard let (episode, context) = resolved, let self, mayStart() else { return }
                self.log.log("Reopening podcast episode \"\(episode.title ?? episode.id)\"", category: .player)
                self.playPodcastEpisode(episode, via: api, context: context, unasked: true)
            }

        case .libraryTrack(let id, let albumId, let queue, let index):
            guard let api = providers.subsonicAPI else { return }
            // Android's ResumeLibraryTrack (beads_mobilemusic-vb7j): its saved queue, at its place, and nothing from
            // the server. A download plays from its file (resolvePlaybackURL); one that isn't is streamed, so offline
            // it fails there, as on Android.
            if let queue, let index, queue.indices.contains(index), queue[index].id == id {
                guard mayStart() else { return }
                let track = queue[index]
                log.log("Reopening track \"\(track.title)\" at \(index + 1)/\(queue.count)", category: .player)
                markChoice()
                return restartLibraryTrack(track, inQueue: queue, at: index, via: api,
                                           seekTo: Self.songPlace(LastPlayedItem.place(trackID: id), duration: track.duration), queueContext: nil)
            }
            Task { @MainActor [weak self] in
                // Saved before the queue was: the album is the queue, as a tap on the track in it, from its start.
                guard let (_, tracks) = try? await api.getAlbum(id: albumId),
                      let index = tracks.firstIndex(where: { $0.id == id }),
                      let self, mayStart() else { return }
                self.log.log("Reopening track \"\(tracks[index].title)\"", category: .player)
                self.setQueue(tracks, startIndex: index, via: api)  // each track names its own artist
            }
        }
    }
}
