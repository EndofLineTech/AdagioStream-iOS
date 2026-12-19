import Foundation

/// Finds and starts what was played last (`LastPlayedItem`), for CarPlay's
/// reconnect and the widget's Play button.
@MainActor
struct LastPlayedResume {
    /// A channel comes from the loaded list. The others carry the ids to fetch
    /// them with, which happens in `playOnDemand`.
    enum Target {
        case channel(Channel)
        case audiobook(id: String)
        case libraryTrack(id: String, albumId: String)
        case podcastEpisode(showId: String, episodeId: String)
    }

    let audioPlayer: AudioPlayerService
    let providerManager: ProviderManager

    /// Stored by versions before `LastPlayedItem`, for channels only.
    private var oldChannelID: String? { LastPlayedItem.defaults.string(forKey: "lastPlayedChannelID") }

    var isAnythingStored: Bool { LastPlayedItem.load() != nil || oldChannelID != nil }

    /// nil when nothing was played yet, or the channel isn't in the loaded list.
    func target() -> Target? {
        switch LastPlayedItem.load() {
        case .channel(let id, let providerName):
            return providerManager.visibleChannels
                .first { $0.id == id && $0.providerName == providerName }
                .map { .channel($0) }
        case .audiobook(let id):
            return .audiobook(id: id)
        case .libraryTrack(let id, let albumId):
            return .libraryTrack(id: id, albumId: albumId)
        case .podcastEpisode(let showId, let episodeId):
            return .podcastEpisode(showId: showId, episodeId: episodeId)
        case nil:
            guard let id = oldChannelID else { return nil }
            return providerManager.visibleChannels.first { $0.id == id }.map { .channel($0) }
        }
    }

    /// Remembers this moment. The answer turns false once anything was started,
    /// paused or stopped since: looking something up takes time, and by then
    /// the listener may have chosen something else.
    func stillWanted() -> @MainActor () -> Bool {
        let generation = audioPlayer.playbackGeneration
        let item = LastPlayedItem.load()
        return { [audioPlayer] in
            !audioPlayer.hasActivePlayback && audioPlayer.playbackGeneration == generation && LastPlayedItem.load() == item
        }
    }

    /// Fetches a book, episode or track, then plays it unless something else
    /// was started meanwhile. False, and silent, when it can't be found.
    @discardableResult
    func playOnDemand(_ target: Target, reason: String) async -> Bool {
        let stillWanted = stillWanted()
        // Offline mode skips the network; a failed fetch falls back to the download.
        let offlineMode = audioPlayer.settingsViewModel?.settings.offlineMode ?? false
        switch target {
        case .channel:
            return false

        case .audiobook(let id):
            guard let api = providerManager.audiobookshelfAPI else { return false }
            let dto = offlineMode ? nil : try? await api.item(id: id)
            let book: Audiobook
            if let dto {
                book = dto.toRecord(libraryIdFallback: "", updatedAt: Int(Date().timeIntervalSince1970))
            } else if let downloaded = DownloadManager.shared.downloadedBook(itemID: id) {
                book = Audiobook(
                    id: downloaded.id,
                    libraryItemId: downloaded.id,
                    libraryId: "",
                    title: downloaded.title,
                    author: downloaded.author,
                    duration: downloaded.duration,
                    updatedAt: downloaded.updatedAt
                )
            } else {
                return false
            }
            guard stillWanted() else { return false }
            log("\(reason): playing audiobook \"\(book.title)\"")
            // playAudiobook finds the position to resume at.
            audioPlayer.playAudiobook(book, via: api)
            return true

        case .podcastEpisode(let showId, let episodeId):
            guard let api = providerManager.audiobookshelfAPI else { return false }
            let item = offlineMode ? nil : try? await api.item(id: showId)
            let resolved: (episode: ABSEpisodeDTO, context: PodcastPlaybackContext)?
            if let item, let episode = item.episodes().first(where: { $0.id == episodeId }) {
                let episodes = PodcastPlaybackContext.sortedEpisodes(item.episodes(), order: .newestFirst)
                resolved = (episode, PodcastPlaybackContext(libraryItemId: showId, showTitle: item.showTitle, episodes: episodes, order: .newestFirst))
            } else {
                resolved = DownloadManager.shared.downloadedEpisode(showID: showId, episodeID: episodeId)?.reconstructedEpisode()
            }
            guard let (episode, context) = resolved, stillWanted() else { return false }
            log("\(reason): playing podcast episode \"\(episode.title ?? episode.id)\"")
            audioPlayer.playPodcastEpisode(episode, via: api, context: context, startGlobalTime: episode.userMediaProgress?.currentTime)
            return true

        case .libraryTrack(let id, let albumId):
            guard let api = providerManager.subsonicAPI,
                  let (_, tracks) = try? await api.getAlbum(id: albumId),
                  let track = tracks.first(where: { $0.id == id }),
                  stillWanted() else { return false }
            log("\(reason): playing track \"\(track.title)\"")
            // One track: the rest of the queue isn't stored.
            audioPlayer.play(track: track, via: api)
            return true
        }
    }

    private func log(_ message: String) { DebugLogger.shared.log(message, category: .player) }
}
