import AVFoundation
import Foundation
import MediaPlayer
@preconcurrency import VLCKitSPM

// Audiobookshelf E2 (yu8.2 playback + chaining, yu8.3 sync/resume, yu8.4 chapters).
//
// Audiobook playback is a self-contained path that reuses the same VLC
// primitives as radio/library (retirePlayer, amem bridge, state timer, .ended
// chaining) but keeps its own book-global timeline. See AudiobookTimeline for
// the pure global↔file math (unit-tested); this file wires it to VLC + the ABS
// server (open session, sync progress, close).

/// Distinguishes a book session from a podcast-episode session sharing the
/// SAME `AudiobookSession`/`AudiobookTimeline` machinery (E2 / 72i.1, 72i.2).
/// A podcast episode is modeled as a one-file, no-chapter "book" — this is the
/// one flag callers branch on instead of forking a parallel session type.
enum AudiobookSessionKind: Equatable {
    case book
    /// `episodeId` is this episode's id within `context`; `context` carries the
    /// show's episode list + order for whole-show auto-play (72i.2).
    case podcast(episodeId: String, context: PodcastPlaybackContext)
}

/// Mutable session state for one playing audiobook (or podcast episode).
final class AudiobookSession {
    let book: Audiobook
    /// Changes, with the timeline, when the server's session has expired.
    var sessionID: String
    var timeline: AudiobookTimeline
    let api: AudiobookshelfAPI
    /// `api`'s user when it was opened, `AudiobookshelfAuth.users().first`: an edit to another
    /// user keeps the account, so the same item is then another user's (beads_mobilemusic-fj7w).
    let user: String?
    /// book vs. podcast-episode (E2 / 72i.1) — drives end-of-media chaining and
    /// progress keying without a parallel session type.
    let kind: AudiobookSessionKind

    /// Offline session (E3 / mkj.2): files play from local `file://` URLs and
    /// progress is queued via `ABSProgressSyncQueue` instead of `/session/sync`.
    let isOffline: Bool

    /// The file in the player, or the one being loaded.
    var currentFile: AudiobookTimeline.File {
        didSet { if currentFile.index != oldValue.index { lostAt = nil } }
    }
    /// Whether the player is this file's. Only in `.ready` do its state, time
    /// and end count.
    ///
    /// Another book or episode can be opening in each of them
    /// (`openingGeneration == playbackGeneration`): then a `.loading` file doesn't
    /// start, and if the other one can't be opened, anything but `.ready` pauses.
    /// `movingOnSince` goes with all of them too, until something is heard.
    enum Phase: Equatable {
        /// In the player, or paused.
        case ready
        /// Waiting for a token that works. The player may still have the last
        /// item. Only the latest request starts the file.
        case loading(UUID)
        /// Heard to the end. The next episode, or the listener's choice, is
        /// being opened.
        case ended
    }
    var phase = Phase.ready
    var isLoading: Bool { if case .loading = phase { true } else { false } }
    /// Where the current file was cut off last.
    var lostAt: Cut?
    struct Cut {
        var place: Double  // seconds into the file
        var networkChanges: Int
    }

    /// Book-global offset at which the currently-loaded file started playing.
    /// `globalTime == currentFile.startOffset + (VLC per-file seconds)`.
    var fileStartOffset: Double { currentFile.startOffset }

    /// Last book-global time reported to the server, for `timeListened` deltas.
    var lastSyncedGlobalTime: Double
    /// Wall-clock of the last successful sync, to throttle to ~20s.
    var lastSyncDate: Date

    /// The `ABSEpisodeProgressKey` for this session: episode-scoped for a
    /// podcast, item-scoped (nil episodeId) for a book. The one seam progress
    /// sync and session-open route through (E2 / 72i.1).
    var progressKey: ABSEpisodeProgressKey {
        switch kind {
        // For a book `libraryItemId == id`; for a podcast `book.id` is the
        // EPISODE id and the show/library-item id lives in `libraryItemId`.
        case .book: return ABSEpisodeProgressKey(libraryItemId: book.libraryItemId)
        case .podcast(let episodeId, _): return ABSEpisodeProgressKey(libraryItemId: book.libraryItemId, episodeId: episodeId)
        }
    }

    init(book: Audiobook, sessionID: String, timeline: AudiobookTimeline, api: AudiobookshelfAPI, startFile: AudiobookTimeline.File, startGlobalTime: Double, isOffline: Bool = false, kind: AudiobookSessionKind = .book, user: String? = nil) {
        self.book = book
        self.user = user
        self.sessionID = sessionID
        self.timeline = timeline
        self.api = api
        self.isOffline = isOffline
        self.currentFile = startFile
        self.lastSyncedGlobalTime = startGlobalTime
        self.lastSyncDate = Date()
        self.kind = kind
    }
}

extension AudioPlayerService {

    /// A stable per-install device id for the ABS `deviceInfo`. Reused across
    /// sessions so the server can dedupe our devices.
    static var absDeviceID: String {
        let key = "abs.deviceId"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    // MARK: - Playback speed (E2 / 72i.3 — supersedes bead alr)
    //
    // One global rate applied to both audiobooks and podcast episodes (VLC's
    // `mediaPlayer.rate`). Persisted directly to UserDefaults — same
    // lightweight pattern as `absDeviceID` above — rather than routing through
    // `AppSettings`/`PersistenceService`/`SettingsViewModel`: it's a single
    // scalar with no migration story, and this keeps it synchronously
    // testable with no I/O mocking. Music/radio don't read this (only the
    // audiobook/podcast VLC stream applies it), matching the task scope.

    private static let playbackRateKey = "abs.playbackRate"
    static let defaultPlaybackRate: Float = 1.0
    static let playbackRateRange: ClosedRange<Float> = 0.5...3.0
    /// Menu steps surfaced in NowPlayingView, Apple-Podcasts style.
    static let playbackRateSteps: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0]

    /// Clamps `rate` to `playbackRateRange`. Pure — unit-tested directly.
    static func clampPlaybackRate(_ rate: Float) -> Float {
        min(max(rate, playbackRateRange.lowerBound), playbackRateRange.upperBound)
    }

    /// The persisted playback rate, clamped on read so a bad/legacy stored
    /// value can never escape the valid range. Defaults to 1.0x when unset.
    public static var playbackRate: Float {
        get {
            let stored = UserDefaults.standard.object(forKey: playbackRateKey) as? Float ?? defaultPlaybackRate
            return clampPlaybackRate(stored)
        }
        set { UserDefaults.standard.set(clampPlaybackRate(newValue), forKey: playbackRateKey) }
    }

    /// Sets the rate, persists it, and applies it to the live VLC player
    /// immediately (if an audiobook/podcast stream is active).
    public func setPlaybackRate(_ rate: Float) {
        AudioPlayerService.playbackRate = rate
        applyPlaybackRateToPlayer()
        updateNowPlayingInfoForAudiobook()  // the lock screen moves at the new speed
    }

    /// The menu step after `rate`, wrapping; the first step when `rate` is off
    /// the menu. Android's `cycleSpeed` (parity-8ce): CarPlay's speed button.
    static func nextPlaybackRate(after rate: Float) -> Float {
        let index = playbackRateSteps.firstIndex { abs($0 - rate) < 0.01 } ?? -1
        return playbackRateSteps[(index + 1) % playbackRateSteps.count]
    }

    /// CarPlay's speed button: the next speed, saved like one picked in the app.
    public func cycleAudiobookPlaybackRate() {
        setPlaybackRate(Self.nextPlaybackRate(after: Self.playbackRate))
    }

    /// Re-applies the persisted rate to `mediaPlayer.rate`. Called after every
    /// new audiobook/podcast file load so a chained file (chapter file, next
    /// podcast episode, reopened session) keeps the user's chosen speed — VLC
    /// resets `rate` to 1.0 whenever `media` is replaced.
    internal func applyPlaybackRateToPlayer() {
        mediaPlayer.rate = AudioPlayerService.playbackRate
    }

    // MARK: - Pure helpers (unit-tested)

    /// Resume-position precedence (yu8.3): an explicit override wins, then the
    /// server's `/play` currentTime (seeded from user progress), then the caller's
    /// fallback (an episode's own progress; 0 for a book, gsvg). `nil` falls through.
    /// A finished item (of `total` seconds) starts over, as on Android: a saved place
    /// within `itemEndTolerance` of the end, a chosen one only at its very end, which
    /// can't be opened.
    static func resumePosition(override: Double?, sessionCurrentTime: Double?, bookCurrentTime: Double, total: Double = .infinity) -> Double {
        // An unknown (0) length can't say a place is at the end, as on Android.
        guard total > 0 else { return override ?? sessionCurrentTime ?? bookCurrentTime }
        if let override { return override >= total - SleepTimer.endTolerance ? 0 : override }
        let position = sessionCurrentTime ?? bookCurrentTime
        return isItemEnd(position, length: total) ? 0 : position
    }

    /// Offline resume for a downloaded book (beads_mobilemusic-gsvg): an explicit override, else the newest
    /// by time of this device's place (`offlineLocal`: queued, heard here, this user's own download place) and
    /// the list's (`offlineStart`, parity-txt), else 0. Never the library cache's `book.currentTime`: that
    /// table is keyed by book id alone, so its place may be another user's or another account's.
    static func downloadedBookResume(override: Double?, pending: ABSProgressUpdate?, here: Double? = nil, download: AudiobookDownloadRecord,
                                     users: [String], list: ABSMediaProgressDTO? = nil, total: Double) -> Double {
        let local = offlineLocal(pending: pending, here: here, saved: download.place(by: users), savedAt: download.updatedAt)
        return resumePosition(override: override, sessionCurrentTime: offlineStart(local: local?.place, localAt: local?.at, list: list), bookCurrentTime: 0, total: total)
    }

    /// Where an offline open starts (parity-txt, Android's `offlineStart`): `local`, this device's place, from
    /// `localAt` (Unix ms), or `list`, the server's place the screen showed, when that one is newer by time. Only
    /// timed places are compared: a list place with no place or time, or a local place with no time, leaves
    /// `local`; a finished list place too. A tie keeps `local`. With no local place, a timed list place is used.
    static func offlineStart(local: Double?, localAt: Int64?, list: ABSMediaProgressDTO?) -> Double? {
        guard let listTime = list?.currentTime, let listAt = list?.lastUpdate, list?.isFinished != true else { return local }
        guard let local else { return listTime }
        if let localAt, listAt > localAt { return listTime }
        return local
    }

    /// This device's place for an offline open, with when it was (Unix ms), as on Android: the queued place
    /// (its `lastUpdate`), else the one heard here (read `now`), else the download's saved place (its row's
    /// `updatedAt`). ponytail: `updatedAt` is whole seconds, rounded up here, and is also bumped by a file's
    /// download, so it can only err newer, as Android's row `updatedAt`: an older list place never wins by it.
    static func offlineLocal(pending: ABSProgressUpdate?, here: Double?, saved: Double?, savedAt: Int, now: Date = Date()) -> (place: Double, at: Int64?)? {
        if let pending { return (pending.currentTime, pending.lastUpdate) }
        if let here { return (here, Int64(now.timeIntervalSince1970 * 1000)) }
        return saved.map { ($0, Int64(savedAt + 1) * 1000) }
    }

    /// An episode's start, as a book's and as on Android (beads_mobilemusic-no7b): the place heard here,
    /// else the later of the queued place and the saved one (the server's online, the download's
    /// offline), else the list's, else 0. A list's place is the server's from when the list loaded:
    /// it never beats a queued or saved place. No caller passes a place the user picked.
    static func episodeResume(here: Double?, pending: Double?, saved: Double?, listPlace: Double?, total: Double) -> Double {
        resumePosition(override: here, sessionCurrentTime: maxIgnoringNil(pending, saved), bookCurrentTime: listPlace ?? 0, total: total)
    }

    /// `timeListened` for a sync: real seconds played from the last synced place `last` to `place`,
    /// at `rate`. Never below 0 (a backward seek), never more than `elapsed`, the time since the last
    /// sync. A seek passes the place before it, so the skipped part isn't listened (parity-b0w).
    static func timeListened(from last: Double, to place: Double, rate: Double, elapsed: TimeInterval) -> Double {
        max(0, min((place - last) / rate, elapsed))
    }

    /// The larger of two optional positions, ignoring `nil`. Used to prefer an
    /// unflushed offline position over the server's `/play` currentTime so a
    /// reconnect never resumes behind where the user listened offline (ymf.6).
    static func maxIgnoringNil(_ a: Double?, _ b: Double?) -> Double? {
        switch (a, b) {
        case let (x?, y?): return max(x, y)
        case let (x?, nil): return x
        case let (nil, y?): return y
        case (nil, nil): return nil
        }
    }

    // MARK: - Start / resume

    /// Opens a playback session for `book` and starts playing at the server's
    /// resume position (or `startGlobalTime` if given). Reuses the VLC pipeline.
    ///
    /// Offline routing (E3 / mkj.2): if the book is fully downloaded AND either
    /// offline mode is on or the server session can't be opened, play from local
    /// files instead. Respects the existing `offlineMode` app setting.
    /// `listPlace`: the server's place the screen showed, for an offline open (parity-txt). A car, auto-play or
    /// unasked resume passes none. `unasked`: nobody tapped it (see `openUnasked`). A finished book then starts
    /// nothing, and a failure shows nothing.
    public func playAudiobook(_ book: Audiobook, via api: AudiobookshelfAPI, startGlobalTime: Double? = nil, listPlace: ABSMediaProgressDTO? = nil, unasked: Bool = false) {
        log.log("playAudiobook: \"\(book.title)\" id=\(book.id)", category: .player)
        // evf: clear any prior error up front (as play(channel:) does) so a
        // repeated failure is a fresh value change and no stale error lingers.
        // Covers the playDownloaded* variants, which are only reached from here.
        error = nil
        movingOnSince = nil
        markChoice()
        chosenNext = nil
        openingChoice = .init(account: api.auth.providerID) { [weak self] in self?.playAudiobook(book, via: api, startGlobalTime: startGlobalTime, listPlace: listPlace, unasked: unasked) }
        // beads_mobilemusic-cpr kickback: this is the single entry funnel for
        // both live and offline audiobook playback (playDownloadedAudiobook
        // below is only ever reached from here), so one write covers both.
        LastPlayedItem.audiobook(id: book.id).save()

        let offlineMode = settingsViewModel?.settings.offlineMode ?? false
        let downloaded = DownloadManager.shared.downloadedBook(itemID: book.id, accountID: api.auth.providerID)

        // Offline mode + a local copy → play offline directly, no network.
        if offlineMode, let downloaded {
            playDownloadedAudiobook(book, download: downloaded, via: api, startGlobalTime: startGlobalTime, listPlace: listPlace, unasked: unasked)
            return
        }
        // Offline mode but no local copy → surface a clear error.
        if offlineMode {
            self.openingFailed("This audiobook isn't downloaded for offline listening.", unasked: unasked)
            return
        }

        // Opening takes a while. Whatever is chosen meanwhile, or a pause or
        // stop, changes the generation, and this one must not start any more.
        playbackGeneration += 1
        openingGeneration = playbackGeneration
        let generation = playbackGeneration
        Task { @MainActor in
            do {
                // ymf.6: flush any offline progress for THIS book before opening a
                // live session, so the server holds the offline-max position first.
                // If the flush doesn't land (network), seed the resume from the
                // still-queued position so the live session can't rewind to an
                // older server currentTime under last-writer-wins.
                // A place queued before the flush is newer than `book`'s progress, fetched before it.
                let queuedBefore = unasked ? await ABSProgressSyncQueue.shared.pendingPosition(forBook: book.id, via: api) : nil
                await ABSProgressSyncQueue.shared.flush(via: api)
                let offlinePending = await ABSProgressSyncQueue.shared.pendingPosition(forBook: book.id, via: api)
                // The session of a finished book begins at 0, so it doesn't tell; the item's progress does, as Android,
                // which asks after the flush. One the flush sent (started again, or finished, offline) is asked
                // again; unanswered, nothing starts. A place the flush didn't send is checked below, as the place.
                if unasked, offlinePending == nil {
                    var isFinished = book.isFinished
                    if queuedBefore != nil {
                        let item = try? await api.item(id: book.id)
                        isFinished = item.map { $0.userMediaProgress?.isFinished == true } ?? true
                    }
                    if isFinished {
                        if self.playbackGeneration == generation { self.openingFailed("", unasked: true) }
                        return
                    }
                }

                let session = try await api.openPlaybackSession(itemID: book.id, deviceID: AudioPlayerService.absDeviceID)
                let cover = await api.coverURL(itemID: book.id)
                let user = await api.auth.users().first
                let here = startGlobalTime == nil ? await self.loadedPlace(of: ABSEpisodeProgressKey(libraryItemId: book.libraryItemId), via: api) : nil
                guard self.playbackGeneration == generation else {
                    await api.closeSession(sessionID: session.id)
                    return
                }
                let timeline = AudiobookTimeline(session: session, bookId: book.id)
                guard !timeline.files.isEmpty else {
                    self.openingFailed("This audiobook has no playable files.", unasked: unasked)
                    return
                }
                let place = startGlobalTime ?? here ?? AudioPlayerService.maxIgnoringNil(offlinePending, session.currentTime)
                if Self.isOver(unasked: unasked, place: place, total: timeline.totalDuration) {
                    await api.closeSession(sessionID: session.id)
                    return self.openingFailed("", unasked: true)
                }
                // Resume point: explicit override → offline-max (unflushed) →
                // server currentTime → 0. Never rewind past a position the user
                // reached offline (ymf.6). Not `book.currentTime`: the library
                // cache has no owner (beads_mobilemusic-gsvg).
                let resume = AudioPlayerService.resumePosition(
                    override: startGlobalTime ?? here,
                    sessionCurrentTime: AudioPlayerService.maxIgnoringNil(offlinePending, session.currentTime),
                    bookCurrentTime: 0,
                    total: timeline.totalDuration
                )
                guard let located = timeline.locate(global: resume) else { return }

                let abs = AudiobookSession(
                    book: book,
                    sessionID: session.id,
                    timeline: timeline,
                    api: api,
                    startFile: located.file,
                    startGlobalTime: resume,
                    user: user
                )
                self.endAudiobookSession()  // the last book's
                self.audiobookSession = abs
                self.currentAudiobook = book
                self.audiobookDuration = timeline.totalDuration
                self.audiobookGlobalTime = resume
                self.audiobookTarget = .init(position: resume)  // not the last player's
                self.currentChapter = timeline.chapter(at: resume)
                // Resolve cover art for the in-app player + lock screen.
                self.currentTrackArtwork = nil
                self.nowPlayingArtworkURL = cover
                self.loadAudiobookArtwork(itemID: book.id, api: api)
                self.loadAudiobookFile(located.file, fileOffset: located.fileOffset)
            } catch {
                guard self.playbackGeneration == generation else { return }
                // Server unreachable but we have a local copy → play offline.
                if let downloaded {
                    self.log.log("playAudiobook: server failed, falling back to offline", category: .player)
                    self.playDownloadedAudiobook(book, download: downloaded, via: api, startGlobalTime: startGlobalTime, listPlace: listPlace, unasked: unasked)
                    return
                }
                self.openingFailed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, unasked: unasked)
                self.log.log("playAudiobook failed: \(error.redactedForLog)", category: .player)
            }
        }
    }

    /// Plays a fully-downloaded book from local files. Rebuilds the SAME
    /// `AudiobookTimeline` as streaming from the persisted manifest (each file's
    /// global `startOffset`), so chaining, seeking, and chapter math are
    /// identical — only the URLs are `file://` and progress is queued offline.
    ///
    /// Resume (beads_mobilemusic-uxc kickback, extended by uxi): consults the
    /// offline progress queue the SAME way the live path (`playAudiobook`)
    /// does — a prior offline (or offline-fallback) session for this book
    /// queues its position there and it persists to disk, so it survives an
    /// app relaunch even before the next reconnect flush. `download.currentTime`
    /// (uxi: the local resume cache, updated on EVERY sync — online or
    /// offline) closes the gap where the last play was online and the queue
    /// has nothing. Else 0: never `book.currentTime`, the library cache has no owner (gsvg).
    /// parity-txt: the start is the newest place by time, this device's or the list's (`downloadedBookResume`).
    public func playDownloadedAudiobook(_ book: Audiobook, download: AudiobookDownloadRecord, via api: AudiobookshelfAPI, startGlobalTime: Double? = nil, listPlace: ABSMediaProgressDTO? = nil, unasked: Bool = false) {
        let timeline = download.timeline()
        guard !timeline.files.isEmpty else {
            self.openingFailed("This download is incomplete.", unasked: unasked)
            return
        }
        playbackGeneration += 1
        openingGeneration = playbackGeneration
        let generation = playbackGeneration
        Task { @MainActor in
            let offlinePending = await ABSProgressSyncQueue.shared.pendingPlace(forBook: book.id, via: api)
            let here = await self.loadedPlace(of: ABSEpisodeProgressKey(libraryItemId: book.libraryItemId), via: api)
            // Only this user's saved place: an edit to another user keeps the account (beads_mobilemusic-fj7w).
            let users = await api.auth.users()
            guard self.playbackGeneration == generation else { return }
            // Where it would go on: the same place as `downloadedBookResume`'s start (Android's isOver(place)).
            let local = AudioPlayerService.offlineLocal(pending: offlinePending, here: here, saved: download.place(by: users), savedAt: download.updatedAt)
            let place = startGlobalTime ?? AudioPlayerService.offlineStart(local: local?.place, localAt: local?.at, list: listPlace)
            if Self.isOver(unasked: unasked, place: place, total: timeline.totalDuration) { return self.openingFailed("", unasked: true) }
            let resume = AudioPlayerService.downloadedBookResume(
                override: startGlobalTime, pending: offlinePending, here: here, download: download, users: users, list: listPlace, total: timeline.totalDuration
            )
            guard let located = timeline.locate(global: resume) else { return }

            let abs = AudiobookSession(
                book: book,
                sessionID: "",            // no server session offline
                timeline: timeline,
                api: api,
                startFile: located.file,
                startGlobalTime: resume,
                isOffline: true,
                user: users.first
            )
            self.endAudiobookSession()  // the last book's
            self.audiobookSession = abs
            self.currentAudiobook = book
            self.audiobookDuration = timeline.totalDuration
            self.audiobookGlobalTime = resume
            self.currentChapter = timeline.chapter(at: resume)
            self.currentTrackArtwork = nil
            self.nowPlayingArtworkURL = nil
            self.loadAudiobookFile(located.file, fileOffset: located.fileOffset)
        }
    }

    // MARK: - Podcast episode playback (E2 / 72i.1, 72i.2)

    /// Plays one episode of `context.libraryItemId`'s show as a single-file,
    /// no-chapter "book" — reuses the exact `AudiobookTimeline`/`AudiobookSession`
    /// machinery `playAudiobook` uses, only the session-open path and progress
    /// keying differ (both routed through `ABSEpisodeProgressKey`, see
    /// `AudiobookSession.progressKey`). `context` carries the show's episode
    /// list + order so `audiobookFileEnded()` can auto-play the next episode
    /// (72i.2) when this one ends.
    ///
    /// Offline routing (E4 / 6b5.1): mirrors `playAudiobook`'s offline check —
    /// if this exact episode is downloaded AND either offline mode is on or the
    /// server session can't be opened, play from the local file instead.
    /// `listPlace`: the server's progress the screen showed (parity-txt); a car or auto-play passes none.
    /// `unasked`: as `playAudiobook`'s.
    public func playPodcastEpisode(_ episode: ABSEpisodeDTO, via api: AudiobookshelfAPI, context: PodcastPlaybackContext, listPlace: ABSMediaProgressDTO? = nil, unasked: Bool = false) {
        log.log("playPodcastEpisode: \"\(episode.title ?? episode.id)\" show=\(context.showTitle ?? context.libraryItemId)", category: .player)
        // evf: clear any prior error up front (as play(channel:) does) so a
        // repeated failure is a fresh value change and no stale error lingers.
        // Covers the playDownloaded* variants, which are only reached from here.
        error = nil
        movingOnSince = nil
        markChoice()
        chosenNext = nil
        openingChoice = .init(account: api.auth.providerID) { [weak self] in self?.playPodcastEpisode(episode, via: api, context: context, listPlace: listPlace, unasked: unasked) }
        // beads_mobilemusic-cpr kickback round 2 (Fix 2): this is the single
        // entry funnel for both live and offline episode playback
        // (playDownloadedEpisode below is only ever reached from here), so one
        // write covers both — mirrors playAudiobook's LastPlayedItem write above.
        LastPlayedItem.podcastEpisode(showId: context.libraryItemId, episodeId: episode.id).save()

        let offlineMode = settingsViewModel?.settings.offlineMode ?? false
        let downloaded = DownloadManager.shared.downloadedEpisode(showID: context.libraryItemId, episodeID: episode.id, accountID: api.auth.providerID)

        if offlineMode, let downloaded {
            playDownloadedEpisode(episode, download: downloaded, via: api, context: context, listPlace: listPlace, unasked: unasked)
            return
        }
        if offlineMode {
            self.openingFailed("This episode isn't downloaded for offline listening.", unasked: unasked)
            return
        }

        // As in playAudiobook: what is chosen meanwhile wins.
        playbackGeneration += 1
        openingGeneration = playbackGeneration
        let generation = playbackGeneration
        Task { @MainActor in
            do {
                // As a book's (ymf.6) and as on Android: places queued offline go out first, and one
                // the server didn't take is the start, so the session can't open at an older place.
                await ABSProgressSyncQueue.shared.flush(via: api)
                let offlinePending = await ABSProgressSyncQueue.shared.pendingPosition(forBook: context.libraryItemId, episodeId: episode.id, via: api)
                // The session of a finished episode begins at 0, so it doesn't tell; its progress does, asked
                // after the flush, as Android. A place the flush didn't send is checked below, as the place.
                if unasked, offlinePending == nil,
                   PodcastPlaybackContext.isFinished(await api.episodeProgress(libraryItemId: context.libraryItemId, episodeId: episode.id)) {
                    if self.playbackGeneration == generation { self.openingFailed("", unasked: true) }
                    return
                }
                let session = try await api.openPlaybackSession(itemID: context.libraryItemId, episodeID: episode.id, deviceID: AudioPlayerService.absDeviceID)
                let cover = await api.coverURL(itemID: context.libraryItemId)
                let user = await api.auth.users().first
                // Every caller's place is the server's, so the one heard here goes first.
                let here = await self.loadedPlace(of: ABSEpisodeProgressKey(libraryItemId: context.libraryItemId, episodeId: episode.id), via: api)
                guard self.playbackGeneration == generation else {
                    await api.closeSession(sessionID: session.id)
                    return
                }
                let timeline = AudiobookTimeline(session: session, bookId: context.libraryItemId)
                guard !timeline.files.isEmpty else {
                    self.openingFailed("This episode has no playable audio.", unasked: unasked)
                    return
                }
                // Where it would go on: the resume position's order.
                let place = here ?? AudioPlayerService.maxIgnoringNil(offlinePending, session.currentTime) ?? (listPlace ?? episode.userMediaProgress)?.currentTime
                if Self.isOver(unasked: unasked, place: place, total: timeline.totalDuration) {
                    await api.closeSession(sessionID: session.id)
                    return self.openingFailed("", unasked: true)
                }
                let resume = AudioPlayerService.episodeResume(
                    here: here, pending: offlinePending, saved: session.currentTime,
                    listPlace: (listPlace ?? episode.userMediaProgress)?.currentTime, total: timeline.totalDuration
                )
                guard let located = timeline.locate(global: resume) else { return }

                // A display-only record — never written to the audiobooks DB table.
                // `currentAudiobook` is what NowPlayingView reads for title/author/
                // artwork, so an episode is represented the same way a book is.
                let episodeRecord = Audiobook(
                    id: episode.id,
                    libraryItemId: context.libraryItemId,
                    libraryId: "",
                    title: episode.title ?? "Episode",
                    author: context.showTitle,
                    duration: timeline.totalDuration,
                    currentTime: resume,
                    updatedAt: Int(Date().timeIntervalSince1970)
                )

                let abs = AudiobookSession(
                    book: episodeRecord,
                    sessionID: session.id,
                    timeline: timeline,
                    api: api,
                    startFile: located.file,
                    startGlobalTime: resume,
                    kind: .podcast(episodeId: episode.id, context: context),
                    user: user
                )
                self.endAudiobookSession()  // the last book's
                self.audiobookSession = abs
                self.currentAudiobook = episodeRecord
                self.audiobookDuration = timeline.totalDuration
                self.audiobookGlobalTime = resume
                self.audiobookTarget = .init(position: resume)  // not the last player's
                self.currentChapter = nil // podcast episodes carry no chapters (E2 scope)
                self.currentTrackArtwork = nil
                self.nowPlayingArtworkURL = cover
                self.loadAudiobookArtwork(itemID: context.libraryItemId, api: api)
                self.loadAudiobookFile(located.file, fileOffset: located.fileOffset)
            } catch {
                guard self.playbackGeneration == generation else { return }
                // Server unreachable but we have a local copy → play offline.
                if let downloaded {
                    self.log.log("playPodcastEpisode: server failed, falling back to offline", category: .player)
                    self.playDownloadedEpisode(episode, download: downloaded, via: api, context: context, listPlace: listPlace, unasked: unasked)
                    return
                }
                self.openingFailed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, unasked: unasked)
                self.log.log("playPodcastEpisode failed: \(error.redactedForLog)", category: .player)
            }
        }
    }

    /// Plays a downloaded episode from its local file. Mirrors
    /// `playDownloadedAudiobook` exactly (single-file `timeline()` rebuild,
    /// `isOffline` session, offline progress queueing) with `kind: .podcast`
    /// so `progressKey`/auto-play-next keep working offline.
    ///
    /// Resume (beads_mobilemusic-uxc kickback): a manifest-reconstructed
    /// `ABSEpisodeDTO` (built by the offline browser with no network fetch)
    /// carries `userMediaProgress == nil`, so `bookCurrentTime` alone would
    /// always resume at 0. Consults the offline progress queue keyed by BOTH
    /// show id and episode id (`pendingPosition(forBook:episodeId:)`) — this
    /// is episode-aware specifically so two episodes of the same show (same
    /// `libraryItemId`) can't collide. The queue persists to disk, so this
    /// resumes correctly even after an app relaunch, as long as the last play
    /// of this episode happened offline (or fell back to offline) and hasn't
    /// flushed yet.
    ///
    /// uxi: progress from an ONLINE-only play of this episode is now also
    /// covered — `download.currentTime` is a durable per-item resume cache on
    /// `AudiobookDownloadRecord`, updated at every progress sync
    /// (`AudioPlayerService.syncAudiobookProgress`) regardless of whether that
    /// play was online or offline. The queue first, as on Android: every sync
    /// queues its place before the record's, so a queued place is the newer.
    ///
    /// parity-txt: the start is the newest place by time, this device's or `listPlace` (`offlineStart`); with
    /// neither, the episode's own untimed progress, as before.
    public func playDownloadedEpisode(_ episode: ABSEpisodeDTO, download: AudiobookDownloadRecord, via api: AudiobookshelfAPI, context: PodcastPlaybackContext, listPlace: ABSMediaProgressDTO? = nil, unasked: Bool = false) {
        let timeline = download.timeline()
        guard !timeline.files.isEmpty else {
            self.openingFailed("This download is incomplete.", unasked: unasked)
            return
        }
        playbackGeneration += 1
        openingGeneration = playbackGeneration
        let generation = playbackGeneration
        Task { @MainActor in
            let offlinePending = await ABSProgressSyncQueue.shared.pendingPlace(forBook: context.libraryItemId, episodeId: episode.id, via: api)
            let here = await self.loadedPlace(of: ABSEpisodeProgressKey(libraryItemId: context.libraryItemId, episodeId: episode.id), via: api)
            // Only this user's saved place: an edit to another user keeps the account (beads_mobilemusic-fj7w).
            let users = await api.auth.users()
            guard self.playbackGeneration == generation else { return }
            let local = AudioPlayerService.offlineLocal(pending: offlinePending, here: here, saved: download.place(by: users), savedAt: download.updatedAt)
            // Where it would go on: the same place as the start below (Android's isOver(place)).
            let place = AudioPlayerService.offlineStart(local: local?.place, localAt: local?.at, list: listPlace) ?? (listPlace ?? episode.userMediaProgress)?.currentTime
            if Self.isOver(unasked: unasked, place: place, total: timeline.totalDuration) { return self.openingFailed("", unasked: true) }
            let resume = AudioPlayerService.resumePosition(
                override: nil,
                sessionCurrentTime: AudioPlayerService.offlineStart(local: local?.place, localAt: local?.at, list: listPlace),
                bookCurrentTime: (listPlace ?? episode.userMediaProgress)?.currentTime ?? 0, total: timeline.totalDuration
            )
            guard let located = timeline.locate(global: resume) else { return }

            let episodeRecord = Audiobook(
                id: episode.id,
                libraryItemId: context.libraryItemId,
                libraryId: "",
                title: episode.title ?? "Episode",
                author: context.showTitle,
                duration: timeline.totalDuration,
                currentTime: resume,
                updatedAt: Int(Date().timeIntervalSince1970)
            )

            let abs = AudiobookSession(
                book: episodeRecord,
                sessionID: "",            // no server session offline
                timeline: timeline,
                api: api,
                startFile: located.file,
                startGlobalTime: resume,
                isOffline: true,
                kind: .podcast(episodeId: episode.id, context: context),
                user: users.first
            )
            self.endAudiobookSession()  // the last book's
            self.audiobookSession = abs
            self.currentAudiobook = episodeRecord
            self.audiobookDuration = timeline.totalDuration
            self.audiobookGlobalTime = resume
            self.currentChapter = nil
            self.currentTrackArtwork = nil
            self.nowPlayingArtworkURL = nil
            self.loadAudiobookFile(located.file, fileOffset: located.fileOffset)
        }
    }

    /// After the end of an item this waits there, so that one Play opens what
    /// follows, and so does the network when it comes back.
    ///
    /// The next episode, which nobody chose, shows Buffering and is tried again
    /// for 5 minutes, as on Android (beads_mobilemusic-d56f). Pause, Stop, a
    /// choice or the sleep timer change `playbackGeneration`, which ends that.
    /// So is the listener's own choice once an episode has ended, as on Android
    /// (beads_mobilemusic-afgv). Offline nothing is tried again, but the
    /// choice still comes next, as on Android.
    /// One that nobody tapped (`unasked`) stops opening and says nothing, as Android's `resumeUnasked`.
    private func openingFailed(_ message: String, unasked: Bool) {
        guard unasked else { return openingFailed(message) }
        log.log("Reopen: nothing started (\(message.isEmpty ? "finished" : "failed to open"))", category: .player)
        openingGeneration = nil
        openingChoice = nil
    }

    private func openingFailed(_ message: String, tryAgain: Bool = true) {
        openingGeneration = nil
        let chosen = openingChoice
        openingChoice = nil
        guard let session = audiobookSession, session.phase == .ended, case .podcast = session.kind else { return failed(message) }
        if let chosen { chosenNext = chosen }
        if tryAgain, !(settingsViewModel?.settings.offlineMode ?? false), let since = movingOnSince ?? chosen.map({ _ in Date() }) {
            if chosen != nil, movingOnSince == nil {  // a new choice: its own 5 minutes
                nextTries = 0
                movingOnSince = since
            }
            return tryNextAgain(since: since)
        }
        failed(message)
    }

    private func failed(_ message: String) {
        if let session = audiobookSession, session.phase != .ready {
            let since = movingOnSince
            pause(bufferingRadio: false)
            movingOnSince = since
        }
        error = message
    }

    private func tryNextAgain(since: Date) {
        let generation = playbackGeneration
        let tries = nextTries + 1
        isBuffering = true
        log.log("podcast: the next episode couldn't be opened, try \(tries)", category: .player)
        retryNextAfter(Self.nextRetryWaits[min(nextTries, Self.nextRetryWaits.count - 1)]) { [weak self] in
            guard let self, self.playbackGeneration == generation, let session = self.audiobookSession, session.phase == .ended else { return }
            let since = self.movingOnSince ?? since
            guard Date().timeIntervalSince(since) < 300 else {
                self.log.log("podcast: gave up on the next episode after 5 minutes", category: .player)
                return self.openingFailed("Couldn't open the next item", tryAgain: false)
            }
            // In a call the episode is opened, and held there by loadAudiobookFile.
            session.phase = .ready
            self.audiobookFileEnded()
            self.movingOnSince = since  // not a new start of the 5 minutes
            self.nextTries = tries
        }
    }

    /// Loads one file into VLC seeked to `fileOffset` seconds. Mirrors the
    /// library-track VLC bootstrap; audiobooks never use the radio-only reconnect
    /// / probe / interruption-fallback machinery.
    internal func loadAudiobookFile(_ file: AudiobookTimeline.File, fileOffset: Double) {
        guard let session = audiobookSession else { return }
        audiobookGlobalTime = file.startOffset + fileOffset
        audiobookTarget = .init(position: audiobookGlobalTime)
        pendingAudiobookSeekMs = nil  // the last file's
        audiobookSeek = nil
        sleepHold = nil
        session.currentFile = file
        // uxa.1: mirror into the PlaybackSource seam (matches d6q.7's radio/
        // library mirroring) — this is what CarPlay's Now Playing button and
        // root "Now Playing" shortcut key off of. Covers both audiobooks and
        // podcast episodes (audiobookSession.book is the episode-shaped
        // Audiobook record for a podcast — see AudiobookSessionKind).
        playbackSource = .audiobook(session.book)
        remoteCommands.update(for: playbackSource)  // the whole item can be scrubbed (parity-1yf)
        // Offline: contentPath is an absolute local file path → play it directly.
        if session.isOffline {
            startAudiobookStream(url: URL(fileURLWithPath: file.contentPath), seekTo: fileOffset)
            return
        }
        let load = UUID(), generation = playbackGeneration
        session.phase = .loading(load)
        isPlaying = false
        isBuffering = true
        error = nil
        updateNowPlayingInfoForAudiobook()
        Task { @MainActor in
            // After a pause the access token may have expired. The player can't
            // refresh it, so a small request of our own does.
            await session.api.checkToken(for: session.progressKey)
            let url = await session.api.streamURL(contentPath: file.contentPath)
            // Meanwhile something else was chosen, or another place in the book,
            // or it was paused, perhaps by the sleep timer. Play loads it again.
            guard self.audiobookSession === session, session.phase == .loading(load), self.playbackGeneration == generation else { return }
            guard let url else {
                self.openingFailed("Could not build audiobook stream URL.")
                return
            }
            self.startAudiobookStream(url: url, seekTo: fileOffset)
        }
    }

    private func startAudiobookStream(url: URL, seekTo fileOffset: Double) {
        // Radio/library-shared VLC teardown + fresh player.
        setAsideSavedAudio()
        discardTimeShift()
        currentChannel = nil
        currentTrack = nil
        // uxa kickback (finding 2): trackDuration/trackElapsed are the library
        // mini-player hairline's inputs (MiniPlayerView). startLibraryTrack
        // resets both at track start (AudioPlayerService+Queue.swift); this
        // path never did, so a library→audiobook transition without an
        // intervening stop() left the hairline frozen at the last library
        // track's stale position for the whole audiobook session.
        trackElapsed = 0.0
        trackDuration = nil
        if let file = audiobookSession?.currentFile {
            // Also the same book, opened somewhere else.
            sleepTimer.retargetChapter(end: chapterEnd(after: file.startOffset + fileOffset))
        }
        audiobookSession?.phase = .ready
        streamStartTime = Date()
        lastLoggedVLCState = nil
        stateTimer?.invalidate()

        let hadActiveMedia = mediaPlayer.media != nil || isActiveSession
        if hadActiveMedia {
            timed("startAudiobookStream: mediaPlayer.stop()") { mediaPlayer.stop() }
            timed("startAudiobookStream: mediaPlayer.media=nil") { mediaPlayer.media = nil }
            VLCAudioCallbackBridge.flushBuffer()
            lastTeardownTime = Date()
        }

        // beads_mobilemusic-via1: it waits at its place. Play opens it there.
        if heldByCall() { return updateNowPlayingInfoForAudiobook() }
        assertSessionOwnership(context: "startAudiobookStream")

        let cacheMs = Int(bufferDuration * 1000)
        retirePlayer(options: ["--network-caching=\(cacheMs)"])

        let media = VLCMedia(url: url)
        media.addOptions(["http-user-agent": "AdagioStream/1.0"])
        media.delegate = self
        mediaPlayer.media = media
        mediaPlayer.audio?.volume = 100

        AudioOutput.shared.start()
        VLCAudioCallbackBridge.resetRenderCounters()
        _ = VLCAudioCallbackBridge.attachAudioCallbacks(
            to: mediaPlayer,
            sampleRate: AudioOutput.sampleRate,
            channels: AudioOutput.channelCount
        )

        isActiveSession = false
        isBuffering = true
        isPlaying = false
        error = nil
        listeningStartDate = Date()

        mediaPlayer.play()
        applyPlaybackRateToPlayer()
        // Seek within the file once VLC actually reports it can seek (f0d). We
        // arm a pending seek here and apply it from `syncState` when VLC becomes
        // seekable, instead of a blind wall-clock delay. `applyPendingAudiobookSeek`
        // carries a bounded fallback so a stuck stream can't hang the seek.
        if fileOffset > 0.5 {
            pendingAudiobookSeekMs = Int32(exactly: (fileOffset * 1000).rounded()) ?? 0
            pendingAudiobookSeekDeadline = Date().addingTimeInterval(AudioPlayerService.audiobookSeekFallbackTimeout)
        } else {
            pendingAudiobookSeekMs = nil
            pendingAudiobookSeekDeadline = nil
        }
        audiobookTarget?.armedAt = soundHeard
        isActiveSession = true
        updateNowPlayingInfoForAudiobook()

        currentPollInterval = fastPollInterval
        startStateTimer(interval: fastPollInterval)
        log.log("startAudiobookStream: file=\(mediaPlayerFileLabel()) seek=\(String(format: "%.1f", fileOffset))s", category: .player)
    }

    private func mediaPlayerFileLabel() -> String {
        audiobookSession.map { "\($0.currentFile.index)/\($0.timeline.files.count)" } ?? "?"
    }

    // MARK: - Global position + chaining (called from syncState on the .ended path)

    /// Current book-global time from VLC's per-file position.
    internal var audiobookCurrentGlobalTime: Double {
        guard let session = audiobookSession else { return 0 }
        if let sleepHoldPosition { return sleepHoldPosition }
        if let audiobookTarget { return audiobookTarget.position }
        // Paused or stopped: the player's time comes late, and the place is where Play goes on
        // (beads_mobilemusic-izn9). Pause syncs before it stops being active.
        guard isActiveSession else { return audiobookGlobalTime }
        return playerGlobalTime(in: session)
    }

    /// Asks libVLC. Behind a main thread that hung, VLCKit's `time` is still the
    /// one from before, even from before a seek, or 0, and would be saved.
    private func playerGlobalTime(in session: AudiobookSession) -> Double {
        let time = VLCAudioCallbackBridge.time(of: mediaPlayer)
        return globalTime(atPlayerTime: time >= 0 ? time : Int64(mediaPlayer.time.intValue), in: session)
    }

    private func globalTime(atPlayerTime vlcMs: Int64, in session: AudiobookSession) -> Double {
        let fileSeconds = vlcMs > 0 ? Double(vlcMs) / 1000.0 : 0
        return session.timeline.globalTime(file: session.currentFile, fileOffset: fileSeconds)
    }

    struct AudiobookTarget {
        let position: Double
        /// `soundHeard` when the player was last told to go there (or started,
        /// with the seek still to come). nil: it hasn't been told yet.
        var armedAt: TimeInterval?
    }

    /// Lets go of the target once the player is there. If it isn't after 3 s of
    /// sound, more than was queued before the seek, the seek has failed, and
    /// what is heard is the place.
    internal func settleAudiobookTarget() {
        guard let target = audiobookTarget, let armedAt = target.armedAt, pendingAudiobookSeekMs == nil,
              let session = audiobookSession else { return }
        let heard = soundHeard - armedAt
        // Not libVLC's own time, which is the target as soon as it is told to go there.
        let ahead = globalTime(atPlayerTime: Int64(mediaPlayer.time.intValue), in: session) - target.position
        let isThere = ahead > -1.5 && ahead < heard * Double(AudioPlayerService.playbackRate) + 1.5
        if heard > 3 || (isThere && heard > 0.2) { audiobookTarget = nil }
    }

    /// Called each timer tick while an audiobook plays: publishes global time,
    /// current chapter, and drives the ~20s progress sync.
    internal func tickAudiobook() {
        guard let session = audiobookSession else { return }
        let global = audiobookCurrentGlobalTime
        if abs(global - audiobookGlobalTime) > 0.2 { audiobookGlobalTime = global }
        let chapter = session.timeline.chapter(at: global)
        if chapter != currentChapter {
            currentChapter = chapter
            updateNowPlayingInfoForAudiobook()
        }
        // Throttled progress sync (yu8.3).
        if Date().timeIntervalSince(session.lastSyncDate) >= 20 {
            syncAudiobookProgress()
        }
    }

    /// Called from the VLC `.ended` branch when an audiobook file (or podcast
    /// episode) finishes.
    ///
    /// Branches on `session.kind` (E2 / 72i.2): a podcast episode is always a
    /// single file, so `timeline.fileAfter` is always nil for it — auto-play
    /// to the next episode in the show is handled here, BEFORE the book
    /// multi-file chaining path, so books are completely untouched. A book
    /// keeps its exact pre-72i.2 chain-next-file-or-stop behavior.
    internal func audiobookFileEnded() {
        guard let session = audiobookSession, session.phase == .ready else { return }
        session.phase = .ended
        audiobookTarget = .init(position: session.currentFile.endOffset)  // the player's last time is a second or more early
        // Report the file/episode boundary as progress before chaining.
        syncAudiobookProgress(force: true)

        // The listener has chosen something else, which is being opened. If that
        // fails, this waits at its end.
        guard openingGeneration != playbackGeneration else { return }
        movingOnSince = Date()
        nextTries = 0

        if let chosen = chosenNext {
            log.log("audiobook: item ended — opening the listener's choice again", category: .player)
            chosen.open()
            if openingGeneration == playbackGeneration { chosenNext = chosen }  // still comes next while it opens
            return
        }

        if case .podcast(let episodeId, let context) = session.kind {
            let api = session.api
            let owner = api.auth.providerID  // read now: the next item may be on another account (oi1h)
            let playedBy = session.user
            let behavior = settingsViewModel?.settings.podcastEpisodeEndBehavior ?? .nextUnplayed
            let generation = playbackGeneration
            Task { @MainActor in
                let next = await self.nextPodcastEpisode(after: episodeId, context: context, behavior: behavior, api: api)
                let settingOn = self.settingsViewModel?.settings.autoDeleteEpisodeAfterPlayed ?? false
                // Read before the guard, so no wait comes between it and auto-play: a choice the
                // listener makes meanwhile wins. Only with the setting on: no Keychain read otherwise.
                let accountUser = settingOn ? await ProviderManager.shared.bookUser(ofAccount: owner) : nil
                guard self.playbackGeneration == generation else { return }
                // Auto-delete (E4 / 6b5.4): episode-only, checked here where "this
                // episode just finished" is unambiguous — never touches books.
                // Not before the guard: paused, the episode stays loaded.
                if AudioPlayerService.shouldAutoDeleteEpisode(
                    finished: true,
                    settingOn: settingOn,
                    playedBy: playedBy,
                    accountUser: accountUser
                ) {
                    DownloadManager.shared.deletePlayedEpisode(showID: context.libraryItemId, episodeID: episodeId, accountID: owner)
                }
                if let next {
                    self.log.log("podcast: episode \(episodeId) ended — auto-playing next episode \(next.id)", category: .player)
                    let since = self.movingOnSince
                    self.playPodcastEpisode(next, via: api, context: context)
                    self.movingOnSince = since  // not the listener's choice
                    self.openingChoice = nil
                    self.chosenNext = nil  // nor if it failed at once
                } else {
                    self.log.log("podcast: reached end of show \"\(context.showTitle ?? context.libraryItemId)\"", category: .player)
                    self.stopAudiobook()
                    self.isActiveSession = false
                    self.isBuffering = false
                    self.sleepTimer.playbackStopped()
                }
            }
            return
        }

        if let next = session.timeline.fileAfter(session.currentFile) {
            log.log("audiobook: file \(session.currentFile.index) ended — chaining to \(next.index)", category: .player)
            loadAudiobookFile(next, fileOffset: 0)
        } else {
            log.log("audiobook: reached end of book \"\(session.book.title)\"", category: .player)
            stopAudiobook()
            sleepTimer.playbackStopped()
        }
    }

    /// Resolves the next podcast episode to auto-play per `behavior`
    /// (beads_mobilemusic-5aj.2), hydrating per-episode server progress ONLY
    /// as needed to answer "is this candidate finished" — never the whole
    /// show up front. `PodcastPlaybackContext.nextEpisode` is the pure
    /// selector (no I/O); this loop feeds it a growing `finishedIds` set,
    /// hydrating one new candidate per iteration via `episodeProgress`, until
    /// the selector converges on an episode whose finished-state is already
    /// known (i.e. it's actually unfinished) or returns nil. Bounded by the
    /// show's episode count — each iteration hydrates a distinct episode id.
    private func nextPodcastEpisode(
        after episodeId: String,
        context: PodcastPlaybackContext,
        behavior: PodcastEpisodeEndBehavior,
        api: AudiobookshelfAPI
    ) async -> ABSEpisodeDTO? {
        var finishedIds = Set<String>()
        var checkedIds = Set<String>()
        while true {
            guard let candidate = PodcastPlaybackContext.nextEpisode(
                in: context.episodes,
                after: episodeId,
                order: context.order,
                behavior: behavior,
                isFinished: { finishedIds.contains($0) }
            ) else { return nil }

            if checkedIds.contains(candidate.id) {
                // Already hydrated and known unfinished — the selector is
                // stably re-selecting it, so it's the answer.
                return candidate
            }
            checkedIds.insert(candidate.id)
            let progress = await api.episodeProgress(libraryItemId: context.libraryItemId, episodeId: candidate.id)
            if PodcastPlaybackContext.isFinished(progress) {
                finishedIds.insert(candidate.id)
                continue // re-run the selector so it skips this one
            }
            return candidate
        }
    }

    /// Auto-delete decision (E4 / 6b5.4) — pure so it's unit-testable without
    /// VLC/DownloadManager. `finished` is the caller's own "did this episode
    /// just end" signal (always `true` at the one call site, `audiobookFileEnded`'s
    /// podcast branch); kept as an explicit parameter so the truth table is
    /// exhaustively testable: setting off → always keep; setting on → delete
    /// only when finished. And only when `playedBy`, the session's user, is still
    /// `accountUser`, the account's user now: after an edit to another user the
    /// copy is theirs, and they did not play it (beads_mobilemusic-zytt, Android's `deletePlayed`).
    nonisolated static func shouldAutoDeleteEpisode(finished: Bool, settingOn: Bool, playedBy: String?, accountUser: String?) -> Bool {
        finished && settingOn && playedBy == accountUser
    }

    // MARK: - Initial per-file seek (f0d — state-observed)

    /// Upper bound on how long we wait for VLC to report seekable before applying
    /// the initial seek anyway. VLCKit has no ready-to-seek callback for network
    /// media; observing `isSeekable` is the primary signal, this is the ceiling.
    // ponytail: fixed fallback ceiling; raise only if slow streams miss the seek.
    static let audiobookSeekFallbackTimeout: TimeInterval = 5.0

    /// Whether the armed initial seek should fire now: apply as soon as VLC says
    /// it can seek (and has parsed a length), or once the fallback deadline passes.
    /// Pure so the trigger logic is unit-testable without VLC.
    nonisolated static func shouldApplyAudiobookSeek(isSeekable: Bool, hasLength: Bool, now: Date, deadline: Date) -> Bool {
        (isSeekable && hasLength) || now >= deadline
    }

    /// Called from `syncState` while an audiobook is active: applies the armed
    /// initial per-file seek once VLC is ready (or the fallback fires), then
    /// disarms it. No-op when nothing is pending.
    internal func applyPendingAudiobookSeek() {
        defer {
            settleAudiobookTarget()
            if pendingAudiobookSeekMs == nil, soundSinceSeek ?? 0 >= 1 { audiobookSeek = nil }
        }
        guard let ms = pendingAudiobookSeekMs, let deadline = pendingAudiobookSeekDeadline else { return }
        let hasLength = mediaPlayer.media?.length.intValue ?? 0 > 0
        guard AudioPlayerService.shouldApplyAudiobookSeek(
            isSeekable: mediaPlayer.isSeekable,
            hasLength: hasLength,
            now: Date(),
            // Time without sound, with the app suspended say, isn't a stuck seek.
            deadline: soundHeard > audiobookTarget?.armedAt ?? 0 ? deadline : .distantFuture
        ) else { return }
        mediaPlayer.time = VLCTime(int: ms)
        audiobookTarget?.armedAt = soundHeard
        audiobookSeek?.received = VLCAudioCallbackBridge.totalReceivedFrames
        pendingAudiobookSeekMs = nil
        pendingAudiobookSeekDeadline = nil
        log.log("audiobook: applied initial seek to \(ms)ms (seekable=\(mediaPlayer.isSeekable))", category: .player)
    }

    // MARK: - Seek (book-global) + chapter skip (yu8.4)

    /// Seeks to a book-global time. If the target lands in a different file,
    /// loads that file seeked to the right per-file offset; otherwise seeks VLC
    /// within the current file. Reuses `AudiobookTimeline.locate`.
    public func seekAudiobook(toGlobal t: Double) {
        guard let session = audiobookSession, let located = session.timeline.locate(global: t) else { return }
        settleAudiobookTarget()  // as a sync reads it
        let listenedTo = audiobookCurrentGlobalTime  // the jump isn't listened (Android's seekTo)
        movingOnSince = nil
        chosenNext = nil  // back into this item, instead of what comes next
        audiobookGlobalTime = located.file.startOffset + located.fileOffset
        audiobookTarget = .init(position: audiobookGlobalTime, armedAt: soundHeard)
        currentChapter = session.timeline.chapter(at: audiobookGlobalTime)
        sleepTimer.retargetChapter(end: chapterEnd(after: audiobookGlobalTime))
        if sleepHold != nil {
            sleepHold?.position = audiobookGlobalTime
            sleepHold?.atEnd = false
        }
        // Moved back at the end, when the player is already done: load it again.
        // That wins over a next episode which is being opened.
        if isPlayerDone { playbackGeneration += 1 }
        if located.file.index == session.currentFile.index, !session.isLoading, !(isActiveSession && isPlayerDone) {
            let ms = Int32(exactly: (located.fileOffset * 1000).rounded()) ?? 0
            if pendingAudiobookSeekMs != nil {
                pendingAudiobookSeekMs = ms  // still opening: go here instead
            } else {
                mediaPlayer.time = VLCTime(int: ms)
                audiobookSeek = session.isOffline ? nil : .init(place: audiobookGlobalTime)
            }
            updateNowPlayingInfoForAudiobook()
        } else if !isActiveSession, !session.isLoading {
            // Paused (also by the sleep timer, or in a call): it waits at the new place, as within
            // the file. Play opens that file there (beads_mobilemusic-h9wk, Android's zd9v).
            updateNowPlayingInfoForAudiobook()
        } else {
            loadAudiobookFile(located.file, fileOffset: located.fileOffset)
        }
        syncAudiobookProgress(force: true, listenedTo: listenedTo)
    }

    struct AudiobookSeek {
        let place: Double  // book-global
        /// Frames from the player by the time it was told to go there. libVLC
        /// drops what it has before it asks the server, so more is from there.
        var received = VLCAudioCallbackBridge.totalReceivedFrames
        var isSecondTry = false
    }

    /// Seconds of the book the player has put out since the last seek, heard or not.
    private var soundSinceSeek: Double? {
        guard let seek = audiobookSeek else { return nil }
        return Double(VLCAudioCallbackBridge.totalReceivedFrames - seek.received) / Double(AudioOutput.sampleRate) * Double(AudioPlayerService.playbackRate)
    }

    /// Whether a player that is done brought next to nothing after the last
    /// seek, although the file goes on there.
    internal var isSeekCutOff: Bool {
        guard let sound = soundSinceSeek, let seek = audiobookSeek, let file = audiobookSession?.currentFile else { return false }
        let left = file.endOffset - seek.place
        // With an address that works, so close to the end it really was the
        // end: files are often a little shorter than the server says.
        return sound < min(1, left / 2) && !(seek.isSecondTry && left < 2)
    }

    /// libVLC seeks by asking the server again at the address the file was
    /// opened with. Once the token in it has expired that is refused, and the
    /// stream ends there. Opens the file at the target with a fresh address,
    /// once for each seek. False when that isn't what happened.
    internal func reopenAfterSeek() -> Bool {
        guard let timeline = audiobookSession?.timeline, let seek = audiobookSeek, !seek.isSecondTry, isSeekCutOff,
              openingGeneration != playbackGeneration, let located = timeline.locate(global: seek.place) else { return false }
        log.log("audiobook: nothing came after the seek, opening the file again", category: .player)
        loadAudiobookFile(located.file, fileOffset: located.fileOffset)
        audiobookSeek = .init(place: seek.place, isSecondTry: true)
        return true
    }

    /// Skips to the next chapter (global-timeline seek). No-op past the last.
    public func skipToNextChapter() {
        guard let session = audiobookSession,
              let start = session.timeline.nextChapterStart(after: audiobookCurrentGlobalTime) else { return }
        seekAudiobook(toGlobal: start)
    }

    /// Skips to the previous chapter (or restarts current — iOS Music behaviour).
    public func skipToPreviousChapter() {
        guard let session = audiobookSession,
              let start = session.timeline.previousChapterStart(from: audiobookCurrentGlobalTime) else { return }
        seekAudiobook(toGlobal: start)
    }

    // MARK: - Progress sync (yu8.3)

    /// Reports book-global progress to the server. Throttled by `tickAudiobook`;
    /// `force` bypasses the throttle (pause, seek, background, file boundary,
    /// stop). On a 404 the session expired — reopen via `/play` at the current
    /// position so playback continues syncing. Returns what sends it.
    ///
    /// Each place is in the offline queue before it is sent: a failed send, or one the app ends
    /// waiting for, leaves it there. An item's places go out one at a time, the newest only
    /// (`PlaceSends`, beads_mobilemusic-x28s). `isLast`: the item is left, so it goes at once.
    /// `listenedTo`: where listening stopped, when that isn't the place (a seek).
    @discardableResult
    internal func syncAudiobookProgress(force: Bool = false, isLast: Bool = false, listenedTo: Double? = nil) -> Task<Void, Never>? {
        guard let session = audiobookSession else { return nil }
        settleAudiobookTarget()
        let global = audiobookCurrentGlobalTime
        let listened = AudioPlayerService.timeListened(from: session.lastSyncedGlobalTime, to: listenedTo ?? global,
                                                       rate: Double(AudioPlayerService.playbackRate),
                                                       elapsed: Date().timeIntervalSince(session.lastSyncDate))
        let duration = session.timeline.totalDuration
        session.lastSyncedGlobalTime = global
        session.lastSyncDate = Date()
        let sessionID = session.sessionID
        let api = session.api
        let book = session.book
        let kind = session.kind

        // beads_mobilemusic-uxi: update the local download record's resume
        // cache (if this item is downloaded) on every sync — online AND
        // offline — so an item last played ONLINE still has a local position
        // to resume from on the next offline play. No-op when the item has no
        // download record. One funnel: this runs for pause/stop/periodic/seek,
        // same as the offline-queue enqueue and the online sync call below.
        let downloadRecordID: String = {
            switch kind {
            case .book: return book.id
            case .podcast(let episodeId, _): return AudiobookDownloadRecord.episodeRecordID(showID: book.libraryItemId, episodeID: episodeId)
            }
        }()
        DownloadManager.shared.updateDownloadedCurrentTime(itemID: downloadRecordID, via: api, currentTime: global)

        // Queued first, in the order read; offline that is all, for a batched flush on reconnect.
        // Routes through `progressKey` (E2 / 72i.1) so a podcast episode's
        // queued update carries `episodeId`; a book's is unchanged (nil).
        let key = session.progressKey
        let update = key.progressUpdate(currentTime: global, duration: duration, isFinished: Self.isItemEnd(global, length: duration))
        let enqueue = enqueuePlace(update, via: api)
        if session.isOffline { return enqueue }

        // Sent out of turn, an older place may land after it: sent again from the queue once that's done.
        // Queued again first, as a flush may have sent it and taken it out meanwhile (Android's runFinalSync).
        let again: @MainActor () async -> Void = {
            await self.enqueuePlace(update, via: api).value
            _ = await ABSProgressSyncQueue.shared.flush(via: api)
        }
        let item = Self.placeSendsItem(key, via: api, user: session.user)
        return placeSends.run(item, wait: !isLast, again: again) { outOfTurn in
            await enqueue.value
            do {
                let status = try await api.syncSession(
                    sessionID: sessionID,
                    currentTime: global,
                    timeListened: listened,
                    duration: duration
                )
                // This place, and what was queued before, is out of date once the server has it. Out
                // of turn it stays, for `again`.
                if (200...299).contains(status) {
                    // +1.5 ms: the limit is whole millis, after this place's.
                    let after = Date(timeIntervalSince1970: (Double(update.lastUpdate) + 1.5) / 1000)
                    if !outOfTurn { await ABSProgressSyncQueue.shared.removeOutdated(key, before: after, via: api) }
                    return
                }
                if status == 404, self.audiobookSession?.sessionID == sessionID {
                    // Only reopen if we're still playing this same book.
                    self.log.log("audiobook sync 404 — session expired, reopening", category: .player)
                    self.reopenAudiobookSession(session)
                }
                // Not taken (a 5xx, or an expired session): it stays queued, sent when the server
                // takes places again, unless it has a newer one by then (beads_mobilemusic-mla2).
                self.log.log("audiobook sync HTTP \(status) — place queued", category: .player)
            } catch {
                // Queued already: the last place of a book that is switched or stopped has no later
                // sync to make up for it (beads_mobilemusic-mla2).
                self.log.log("audiobook sync error: \(error.redactedForLog)", category: .player)
            }
        }
    }

    /// The item `PlaceSends` keeps one place of at a time: of one account and one user, as an edit
    /// to another user keeps the account, and the last user's place must not be passed over by
    /// the next one's (beads_mobilemusic-fj7w, Android's finding). Kept in memory only.
    static func placeSendsItem(_ key: ABSEpisodeProgressKey, via api: AudiobookshelfAPI, user: String?) -> String {
        "\(api.auth.providerID) \(user ?? "") \(key.libraryItemId) \(key.episodeId ?? "")"
    }

    /// Queues `update` after the places queued before it. Delete All My Data waits for it.
    private func enqueuePlace(_ update: ABSProgressUpdate, via api: AudiobookshelfAPI) -> Task<Void, Never> {
        let enqueue = Task { [progressEnqueue] in
            await progressEnqueue?.value
            await ABSProgressSyncQueue.shared.enqueue(update, via: api)
        }
        progressEnqueue = enqueue
        return enqueue
    }

    /// Where `key` is now, when it is the item playing: picked again, /play answers before its last
    /// place is sent, with an older one (beads_mobilemusic-mla2). Only with its own account: the
    /// same item ID on another account is another copy, with its own place (beads_mobilemusic-piby).
    /// And only with its own user: an account edited to another user keeps its ID (beads_mobilemusic-aaem).
    func loadedPlace(of key: ABSEpisodeProgressKey, via api: AudiobookshelfAPI) async -> Double? {
        guard let session = audiobookSession, session.progressKey == key,
              session.api.auth.providerID == api.auth.providerID else { return nil }
        let playing = await session.api.auth.users().first
        let opening = await api.auth.users().first
        // The session may have changed while waiting.
        guard playing == opening, audiobookSession === session else { return nil }
        return audiobookCurrentGlobalTime
    }

    /// Opens a fresh `/play` session for `session` after a 404. Only its id and
    /// file URLs change: by the time the reply is there, the next file may be
    /// playing, or the item may have ended. Another book's session is left alone.
    private func reopenAudiobookSession(_ session: AudiobookSession) {
        let episodeID: String? = { if case .podcast(let episodeId, _) = session.kind { return episodeId }; return nil }()
        // The reopen's item id must be the SHOW / library-item id, not the
        // episode id: for a podcast `book.id` is the episode id and the show id
        // is `book.libraryItemId` (matches the initial open's `context.libraryItemId`).
        // For a book `libraryItemId == id`, so books reopen unchanged.
        let itemID = session.book.libraryItemId
        let expired = session.sessionID
        Task { @MainActor in
            guard let fresh = try? await session.api.openPlaybackSession(itemID: itemID, episodeID: episodeID, deviceID: AudioPlayerService.absDeviceID) else { return }
            let timeline = AudiobookTimeline(session: fresh, bookId: itemID)
            guard self.audiobookSession === session, session.sessionID == expired, !timeline.files.isEmpty else {
                await session.api.closeSession(sessionID: fresh.id)
                return
            }
            session.sessionID = fresh.id
            session.timeline = timeline
        }
    }

    // MARK: - Pause / stop

    /// Pauses an audiobook: keeps the session, flushes a progress sync.
    internal func pauseAudiobook() {
        syncAudiobookProgress(force: true)
        guard let session = audiobookSession else { return }
        audiobookGlobalTime = session.lastSyncedGlobalTime  // where Play goes on
        if session.isLoading { session.phase = .ready }
    }

    /// Stops an audiobook, closing the server session (releases transcode
    /// resources) and clearing state.
    public func stopAudiobook() {
        guard audiobookSession != nil else { return }
        endAudiobookSession()
        audiobookSession = nil
        audiobookTarget = nil
        currentAudiobook = nil
        audiobookDuration = nil
        audiobookGlobalTime = 0
        currentChapter = nil
        playbackSource = nil   // uxa.1: mirror into PlaybackSource seam (matches stop()'s d6q.7 clear)
        remoteCommands.update(for: nil)
    }

    /// Before the session is replaced or stopped: sends (or queues) its last place, then closes
    /// it on the server. Sent in that order, or the place would come to a closed session
    /// (beads_mobilemusic-mla2). Neither is waited for. The place goes at once, also while an
    /// older one is on its way (beads_mobilemusic-x28s).
    internal func endAudiobookSession() {
        guard let session = audiobookSession else { return }
        let sync = syncAudiobookProgress(force: true, isLast: true)
        guard !session.isOffline else { return }
        let sessionID = session.sessionID
        let api = session.api
        Task {
            await sync?.value
            await api.closeSession(sessionID: sessionID)
        }
    }

    // MARK: - Now Playing (yu8.4 — chapter title + book metadata)

    /// Publishes lock-screen / Control Center info for the current audiobook:
    /// chapter title as the track title, book title as album, author as artist,
    /// with book-global elapsed/duration so the scrubber spans the whole book.
    internal func updateNowPlayingInfoForAudiobook() {
        guard let session = audiobookSession else { return }
        let global = audiobookGlobalTime
        let chapterTitle = currentChapter?.title
        let title = chapterTitle ?? session.book.title
        let rate: Double = isPlaying ? Double(AudioPlayerService.playbackRate) : 0.0
        let state = NowPlayingInfoBuilder.playbackState(buttonPauses: buttonPauses)

        var info = NowPlayingInfoBuilder.info(for: .init(
            title: title, artist: Self.audiobookStatusLine(error: error, startsAfterCall: startsAfterCall, author: session.book.author),
            albumTitle: session.book.title, isLive: false, rate: rate, elapsed: global,
            duration: session.timeline.totalDuration, artwork: currentTrackArtwork
        ))
        // The chosen speed while paused too: CarPlay's speed button shows it.
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = Double(AudioPlayerService.playbackRate)
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = state
    }

    /// The artist line of a book or episode: why it is paused or failed takes it
    /// over while that shows, then the author returns (parity-1yf, Android's
    /// `pausedMessage ?: author`). Same order as the mini player.
    nonisolated static func audiobookStatusLine(error: String?, startsAfterCall: Bool, author: String?) -> String {
        error ?? (startsAfterCall ? startsAfterCallText : author ?? "")
    }

    /// Loads the book cover into `currentTrackArtwork` for the lock screen /
    /// Control Center. UIKit-only (no artwork on tvOS lock screen here).
    private func loadAudiobookArtwork(itemID: String, api: AudiobookshelfAPI) {
        #if canImport(UIKit)
        Task { @MainActor in
            guard let url = await api.coverURL(itemID: itemID),
                  let image = await ImageCacheService.shared.image(for: url) else { return }
            guard self.audiobookSession?.book.id == itemID else { return }
            self.currentTrackArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.updateNowPlayingInfoForAudiobook()
        }
        #endif
    }
}

/// One place of an item at a time, in the order they were read, and only the newest
/// (beads_mobilemusic-x28s, Android's `InOrder`): the server takes whatever place comes last, so
/// an older one still on its way must not land after a newer one. A newer place takes the turn of
/// an older one still waiting. ponytail: on the main actor, where places are read, so the order
/// they come in is the order they were read.
@MainActor final class PlaceSends {
    private var newest: [String: Int] = [:]
    /// The last send of each item in line, and how many are in line.
    private var line: [String: (last: Task<Void, Never>, count: Int)] = [:]
    private var reads = 0

    /// `wait` false: at once, for the last place of an item that is left. It takes the turn when it
    /// is free. Else an older one is on its way and may land after it: then `again` runs once that
    /// is done too, unless a newer place was read. `send` is told whether it went out of turn.
    /// Returns what sends it.
    @discardableResult
    func run(_ key: String, wait: Bool = true, again: @escaping @MainActor () async -> Void = {},
             send: @escaping @MainActor (_ outOfTurn: Bool) async -> Void) -> Task<Void, Never> {
        reads += 1
        let order = reads
        newest[key] = order
        let before = line[key]?.last
        let outOfTurn = !wait && before != nil ? Task { await send(true) } : nil
        let mine = Task {
            await before?.value
            if let outOfTurn {
                await outOfTurn.value
                if self.newest[key] == order { await again() }
            } else if !wait || self.newest[key] == order {
                await send(false)
            }
            self.leaveLine(key)
        }
        line[key] = (mine, (line[key]?.count ?? 0) + 1)
        return outOfTurn ?? mine
    }

    private func leaveLine(_ key: String) {
        guard let (last, count) = line[key] else { return }
        if count > 1 {
            line[key] = (last, count - 1)
        } else {
            line[key] = nil
            newest[key] = nil
        }
    }
}
