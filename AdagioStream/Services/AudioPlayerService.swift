import AVFoundation
import Combine
import MediaPlayer
import SwiftUI
@preconcurrency import VLCKitSPM
#if os(iOS)
import CallKit
import UIKit
#endif

@MainActor
public final class AudioPlayerService: NSObject, ObservableObject, VLCMediaPlayerDelegate, VLCMediaDelegate {
    public static let shared = AudioPlayerService()
    internal let log = DebugLogger.shared

    /// beads_mobilemusic-t96.3: the single owner of `AppSettings` — set once
    /// by `SettingsViewModel.init`. `persistQueuePreferences()` routes writes
    /// through it instead of doing its own independent load-modify-save, which
    /// previously raced `SettingsViewModel.saveSettings()` for the same file.
    weak var settingsViewModel: SettingsViewModel?

    @Published public var currentChannel: Channel?

    // MARK: - PlaybackSource seam (d6q.7, Phase 1)
    //
    // Additive — currentChannel is kept exactly as-is; playbackSource mirrors
    // it.  Phase 1 always sets .radio; .library is reserved for d6q.2.
    @Published public var playbackSource: PlaybackSource? {
        didSet {
            guard let playbackSource else { return }
            sleepTimer.itemChanged(to: playbackSource)
            // Next or previous after a book or album stops: nothing, not the station before it (beads_mobilemusic-zwct).
            if case .radio = playbackSource {} else { lastPlayedChannel = nil }
        }
    }

    /// The item currently displayed in the Now Playing / mini-player UI.
    /// Derives from `playbackSource`; returns nil when nothing is playing.
    public var nowPlaying: (any NowPlayingItem)? {
        playbackSource?.currentItem
    }

    /// True when anything is playing that warrants the mini-player: a radio/
    /// library track OR an Audiobookshelf book. uxa.1 gave `PlaybackSource` an
    /// `.audiobook` case, so `nowPlaying` DOES return the book once one is
    /// playing (via `playbackSource?.currentItem`) — this is kept as a belt-
    /// and-suspenders `currentAudiobook != nil` check, not because
    /// `nowPlaying` is nil for audiobooks. Consumers that need audiobook-only
    /// state (chapter, global time) still must check `currentAudiobook`/
    /// `isAudiobookMode` — `NowPlayingItem` doesn't carry those fields.
    public var hasActivePlayback: Bool {
        nowPlaying != nil || currentAudiobook != nil
    }

    /// Plays the station set to start with the app or the car. The accounts may
    /// have taken a while to load, so this is where it's checked that nothing
    /// is loaded by now, paused or not, or waiting for a call to end.
    @discardableResult
    public func playStartupStation(_ channel: Channel, in channels: [Channel]) -> Bool {
        guard !hasActivePlayback, currentChannel == nil, interruptedSource == nil else { return false }
        self.channels = channels
        play(channel: channel)
        // Nobody chose it: in a call it waits, paused, and doesn't start after it (via1).
        if startsAfterCall { startsAfterCall = false; updateNowPlayingInfo() }
        return true
    }

    @Published public var isPlaying = false
    @Published public var isBuffering = false
    @Published public var error: String? {
        // A book's lock screen line shows it (parity-1yf); set after a pause has published.
        didSet { if error != oldValue, audiobookSession != nil { updateNowPlayingInfoForAudiobook() } }
    }
    @Published public var streamBitrateKbps: Double = 0
    @Published public var statusText: String = ""
    /// beads_mobilemusic-via1: what was chosen during a call waits for its end. Shown as `startsAfterCallText`.
    @Published public internal(set) var startsAfterCall = false
    @Published public var streamTitle: String?
    @Published public var streamArtist: String?
    /// The last title this station sent, shown again on rejoining live: ICY
    /// sends one only when the song changes (parity-2lq). Dropped on another
    /// channel or Stop.
    internal var lastStreamTitle: (title: String?, artist: String?)?
    /// Use `listeningStartDate` and `accumulatedListeningTime` to compute duration in views.
    public internal(set) var listeningStartDate: Date?
    public internal(set) var accumulatedListeningTime: TimeInterval = 0

    public let sxmService = SXMMetadataService.shared

    /// Placeholder player that exists only so `mediaPlayer` is non-optional.
    /// It never plays: every play path (radio `startStream`, library
    /// `startTrackStream`, audiobook `startAudiobookStream`) swaps it out via
    /// `retirePlayer(options:)` with its caching options before setting media,
    /// as does the buffered radio path. So it carries only the
    /// audio-only flags and no caching options. Like every creation site, it
    /// goes through `VLCPlayerOptions.make` (guarded by VLCPlayerOptionsTests).
    internal var mediaPlayer = VLCMediaPlayer(options: VLCPlayerOptions.make())
    private var sxmCancellable: AnyCancellable?
    private var espnCancellable: AnyCancellable?
    private var epgCancellable: AnyCancellable?
    internal var stateTimer: Timer?

    // MARK: - Wedge watchdog (bd a14)
    // Diagnostic-only. Samples the render pipeline every few seconds while we
    // believe audio is playing. If VLC reports playing but the AVAudioEngine
    // is dead or its render thread is frozen, the stream is silently wedged —
    // the unrecoverable CarPlay/Siri state that leaves no crash dump. We log a
    // full snapshot so the next field capture is unambiguous; no behavior change.
    internal var wedgeWatchdogTimer: Timer?
    internal var lastRenderCallSample = 0
    internal var lastPlayCallbackSample = 0
    internal var wedgeSuspectSince: Date?
    internal let fastPollInterval: TimeInterval = 0.5
    private let slowPollInterval: TimeInterval = 3.0
    private let backgroundPollInterval: TimeInterval = 10.0
    internal var currentPollInterval: TimeInterval = 0.5
    private var isInBackground = false
    internal var currentArtwork: MPMediaItemArtwork?
    internal var sxmArtwork: MPMediaItemArtwork?
    /// The track being played in `.library` mode; nil when in radio mode.
    internal var currentTrack: Track?

    // MARK: - Scrobble state (65x.1)

    /// Scrobble state + fire helpers.  Extracted to Scrobbler.swift; AudioPlayerService
    /// owns the instance and delegates reset/fire calls to it.
    internal let scrobbler = Scrobbler()

    /// Human-readable artist display name threaded in from the album context
    /// by `play(track:displayArtistName:via:)`.  Used to build the lock-screen
    /// now-playing info (`updateNowPlayingInfoForTrack`).
    /// Cleared each time a new track starts so stale names never bleed through.
    internal var currentTrackArtistName: String?

    /// Published mirror of `currentTrackArtistName` for the in-app mini/full
    /// player subtitle (bug hzl).  `Track.displaySubtitle` is nil (it only knows
    /// `artistId`), so the player reads this for the library subtitle instead of
    /// the now-playing item.  Nil when nothing is playing, in radio mode, or when
    /// no display artist was threaded (e.g. playlist/search playback).
    @Published public internal(set) var nowPlayingSubtitle: String?

    /// Resolved cover-art URL for the currently-playing library track, for the
    /// in-app mini/full player artwork (bug rendering).  `Track.artworkURL` is nil
    /// (the model can't build an authed getCoverArt URL without an API context),
    /// so the player reads this instead.  Built from `track.coverArt` via the
    /// queue API at track start; nil in radio mode or when the track has no art.
    @Published public internal(set) var nowPlayingArtworkURL: URL?

    /// Artwork loaded for the currently-playing track (cover art from Navidrome).
    internal var currentTrackArtwork: MPMediaItemArtwork?

    // MARK: - Audiobook playback state (Audiobookshelf E2 / yu8.2)

    /// Active audiobook session, or nil when not playing an audiobook.
    ///
    /// Audiobooks are a SELF-CONTAINED playback path — not shoehorned into the
    /// `.library` Track queue, which is Navidrome-coupled (scrobbles, cover-art
    /// URLs, stream URLs at every step). This holder carries everything the
    /// audiobook path needs: the timeline (global↔file math), the ABS API for
    /// progress sync, and the current file being fed to VLC. The player reuses
    /// the same VLC primitives (retirePlayer, amem bridge, state timer, .ended
    /// chaining) as radio and library tracks.
    internal var audiobookSession: AudiobookSession? {
        didSet {
            // The last one's place and end aren't the new one's.
            guard audiobookSession !== oldValue else { return }
            // viaz: the listener's choice opens during a call: it starts after it, as Android's playAudiobookFile marks it.
            // Only while interrupted or in a call: `callHolds` may activate the session. Not the counts, which
            // a stray `.ended` puts off for good (see CarPlay's `isInterrupted` note).
            if openingChoice != nil, audiobookSession != nil, !startsAfterCall,
               isInCall || AudioOutput.shared.isInterrupted, callHolds { markChoice() }
            sleepHold = nil
            hasPlayerEnded = false
            openingGeneration = nil
            openingChoice = nil
            chosenNext = nil
            if audiobookSession == nil { movingOnSince = nil }  // radio or music, say
        }
    }
    /// Progress on its way to the offline queue. Delete All My Data waits for it.
    internal var progressEnqueue: Task<Void, Never>?
    /// An audiobook's places on their way to the server, one at a time (beads_mobilemusic-x28s).
    internal let placeSends = PlaceSends()

    /// Pending initial per-file seek (f0d). VLCKit ignores a seek issued before
    /// the media is opened, and has no "ready to seek" callback, so the seek is
    /// deferred and applied once VLC reports it can seek (`isSeekable` + a known
    /// length) — observed via `syncState`, which fires on every VLC state change
    /// and on the poll timer. `pendingAudiobookSeekDeadline` is a bounded
    /// fallback so a stuck stream can't hang the seek forever.
    internal var pendingAudiobookSeekMs: Int32?
    internal var pendingAudiobookSeekDeadline: Date?
    /// Where the book is meant to be. While a file opens or a seek is under way
    /// the player reports the file's start or the old place, so until it has
    /// got there this is the position to show, save and sync.
    internal var audiobookTarget: AudiobookTarget?
    /// The last seek in a streamed file, until sound from there has come.
    internal var audiobookSeek: AudiobookSeek?

    /// Book-global playback position in seconds. Published for the UI (chapter
    /// display, scrubber). 0 when no audiobook is playing.
    @Published public internal(set) var audiobookGlobalTime: Double = 0

    /// Total duration of the current book in seconds; nil when none is playing.
    @Published public internal(set) var audiobookDuration: Double?

    /// The book currently playing (for the mini/full player), or nil.
    @Published public internal(set) var currentAudiobook: Audiobook?

    /// The current chapter, derived from `audiobookGlobalTime`. nil when none.
    @Published public internal(set) var currentChapter: AudiobookChapter?

    // MARK: - Elapsed + Duration (d6q.6)

    /// Current playback position in seconds for the active library track.
    /// 0.0 when in radio mode or when no track is playing.
    /// Updated every timer tick (0.5–3s) from VLC; the UI seek bar reads this
    /// and uses its own local @State while scrubbing so it doesn't fight the timer.
    @Published public internal(set) var trackElapsed: Double = 0.0 {
        // The song's place for Play with nothing loaded (beads_mobilemusic-vb7j). stop() clears the song first, so keeps it.
        didSet { if let id = currentTrack?.id { LastPlayedItem.savePlace(trackElapsed, trackID: id) } }
    }

    /// Duration in seconds of the active library track.
    /// Nil when unknown (radio, or library track whose duration is not yet parsed).
    /// Sourced first from VLC's parsed media length; falls back to `Track.duration`.
    @Published public internal(set) var trackDuration: Double? = nil

    // MARK: - Queue state + Repeat + Shuffle (d6q.1 / d6q.4, aqz.4)

    /// Library queue navigation state and math (index, shuffle order/cursor,
    /// repeat/shuffle modes, display artist, API). The tracks stay in
    /// `playbackSource`. One `@Published` value: views observing the facades
    /// below update via `objectWillChange`; Combine subscribers map
    /// `$playbackQueue` (see CarPlayTemplateManager). Settable only because the
    /// service is split across files; its fields are private(set), so it
    /// changes only through PlaybackQueue methods (and the two preferences).
    @Published internal var playbackQueue = PlaybackQueue()

    /// The index of the currently-playing track within the `.library` queue.
    /// Nil when in radio mode or when nothing is playing.
    public var currentQueueIndex: Int? { playbackQueue.currentIndex }

    /// Repeat mode for the library queue (`.off` / `.all` / `.one`).
    ///
    /// - `.off`: Play through the queue once and stop at the end.
    /// - `.all`: After the last track, wrap to index 0 and continue.
    /// - `.one`: On natural track-end, restart the same track.  Manual
    ///           next/previous still moves to the adjacent track — `.one` only
    ///           governs auto-advance, not user-initiated navigation.
    ///
    /// Radio is unaffected; this value is ignored when `playbackSource == .radio`.
    public var repeatMode: RepeatMode {
        get { playbackQueue.repeatMode }
        set { playbackQueue.repeatMode = newValue }
    }

    /// Whether the library queue plays in shuffled order.
    ///
    /// **Order model:** the canonical `[Track]` queue inside `PlaybackSource`
    /// is never mutated by shuffle.  `PlaybackQueue.shuffleOrder` holds a
    /// permutation of indices into it; `shufflePosition` is the cursor.
    /// Toggle-on pins the current track first; toggle-off clears the order and
    /// resumes from `currentQueueIndex`; repeat-all wrap reshuffles from
    /// scratch.  Setting this directly (preferences) does not rebuild the
    /// order — use `toggleShuffle()`.
    ///
    /// Radio is unaffected.
    public var shuffleEnabled: Bool {
        get { playbackQueue.shuffleEnabled }
        set { playbackQueue.shuffleEnabled = newValue }
    }

    /// Read-only views onto queue-owned state (mutated only by PlaybackQueue).
    internal var shuffleOrder: [Int] { playbackQueue.shuffleOrder }
    internal var shufflePosition: Int { playbackQueue.shufflePosition }
    internal var queueDisplayArtistName: String? { playbackQueue.displayArtistName }
    /// The NavidromeAPI the current library queue was started with; nil when
    /// no library queue is loaded (next/previous/advance no-op).
    internal var queueAPI: NavidromeAPI? { playbackQueue.api }

    /// The ordered list of `Track` objects in the current library queue.
    /// Derived from `playbackSource` so it is always in sync with the
    /// authoritative state.  Returns `[]` when in radio mode.
    public var currentLibraryQueue: [Track] {
        guard case .library(let queue, _) = playbackSource else { return [] }
        return queue
    }
    private var lastPlayedChannel: Channel?
    internal var interruptedChannel: Channel?

    // MARK: - Interruption capture state (d6q.8)
    //
    // Full PlaybackSource snapshot taken at interruption .began.  The legacy
    // `interruptedChannel` field is kept intact because `stop()` checks it to
    // decide whether to preserve the AVAudioEngine (interruption path vs. user
    // stop).  The new fields carry what `interruptedChannel` cannot: the full
    // library queue + index + API needed to cold-restart a library track.
    //
    // Invariants:
    //   - Both are set together at .began and cleared together at .ended/.resume.
    //   - For `.radio`, `interruptedSource` mirrors `interruptedChannel`; the
    //     `.ended` path still routes through `reactivateAndPlay(channel:)` so
    //     existing radio behaviour is provably unchanged.
    //   - For `.library`, `interruptedSource` carries the full queue snapshot
    //     captured *before* any `stop()` tears it down.  `interruptedQueueAPI`
    //     carries the NavidromeAPI reference (also cleared by `stop()`).
    //   - `interruptedElapsedSeconds`: VLC elapsed at capture (seconds, ≥ 0).
    //     Nil if position was not yet known (track just started).  Used only
    //     for `.library`; ignored for radio.
    internal var interruptedSource: PlaybackSource?
    internal var interruptedQueueAPI: NavidromeAPI?
    internal var interruptedElapsedSeconds: Double?
    /// beads_mobilemusic-lir: queue-level state stop() wipes (display artist,
    /// shuffle order/cursor), carried so a long-interruption resume can
    /// restore next/previous navigation. Library only.
    internal var interruptedQueueContext: InterruptionSnapshot.LibraryQueueContext?
    // beads_mobilemusic-via1: a choice during a call, see AudioPlayerService+Interruption.
    /// The app's Play during this call, which iOS let play: it plays until the call ends.
    internal var playsThroughCall = false
    /// Looks for the call's end while something waits for it.
    internal var callWatch: Timer?
    /// The station the call interrupted, with its saved audio, while something else is chosen: until that starts.
    internal var setAside: (channel: Channel, hold: RadioHold, stream: LiveStream, id: UUID)?
    /// When a call was last known to be on. A choice noticed long after it waits no more.
    internal var callLastSeenAt: Date?
    /// Test seam: the clock for `callLastSeenAt`.
    internal var callClock: () -> Date = Date.init
    #if os(iOS)
    internal let callObserver = CXCallObserver()
    #endif

    // Gates the wedge watchdog (see startWedgeWatchdog/stopWedgeWatchdog): the
    // watchdog only matters while we intend to be playing, which is exactly
    // what this flag already tracks (it stays true through interruption
    // ride-out — see handleAudioInterruption — since the wedge detector exists
    // precisely for stuck-during-intended-playback states).
    internal var isActiveSession = false {
        didSet {
            sleepTimer.playbackChanged(isActive: isActiveSession)
            guard isActiveSession != oldValue else { return }
            if isActiveSession {
                startWedgeWatchdog()
            } else {
                stopWedgeWatchdog()
            }
        }
    }
    internal var lastToggleTime: Date = .distantPast
    internal var lastLoggedVLCState: VLCMediaPlayerState?
    internal var channelChangeRetryCount = 0
    internal var vlcZeroByteRetryCount = 0
    internal let maxVLCZeroByteRetries = 5
    /// Since when the station has played without a break: 30 s of it reset
    /// `vlcZeroByteRetryCount`, as Android's STABLE_PLAYBACK_RESET_MS (parity-dgz).
    internal var playingSince: Date?
    internal var streamProbeTask: URLSessionDataTask?
    internal var probeStartTime: Date?
    internal let probeTimeout: TimeInterval = 45
    internal var lastProbeHTTPStatus: Int?
    internal var pendingPlayWorkItem: DispatchWorkItem?
    /// True when `pendingPlayWorkItem` was scheduled by a reconnect path that
    /// is holding the shared reconnect guard (beads_mobilemusic-t96.26).  The
    /// guard must survive play()'s debounce, not just the synchronous call —
    /// this flag is how cancellation (a fresh play() superseding the pending
    /// one) knows to release the guard it would otherwise leak.
    internal var pendingPlayOwnsReconnectGuard = false
    internal var channelNameOverlayActive = false
    private var channelNameOverlayWorkItem: DispatchWorkItem?
    internal var lastTeardownTime: Date = .distantPast
    // MARK: - Time shift (see AudioPlayerService+TimeShift)
    /// Set while radio is paused or interrupted with its station still loaded.
    internal var radioHold: RadioHold? {
        didSet { VLCAudioCallbackBridge.setOutputHeld(radioHold != nil) }
    }
    /// Set while a station plays through our own capture.
    internal var liveStream: LiveStream?
    /// Tells late events of a closed stream from the current one's.
    internal var liveStreamID = UUID()
    /// The last capture started. The next one waits until it has hung up.
    internal var closingCapture: LiveCapture?
    /// Stations libVLC has to open itself, for this session.
    internal var directStations: Set<URL> = []
    /// Whether LIVE is offered: behind live, or saved audio is held.
    @Published public internal(set) var isTimeShifted = false
    /// Drives `statusText`, its spoken form and the lock-screen subtitle. nil when live.
    @Published internal var timeShiftStatus: TimeShift.Status?
    /// Up for 3 s; see `showToast`.
    @Published public internal(set) var toast: String?
    internal var toastWorkItem: DispatchWorkItem?
    /// The app's one sleep timer (docs/design/sleep-timer.md).
    public private(set) lazy var sleepTimer = makeSleepTimer()
    /// Where an on-demand item is paused (`SleepHold`), until it plays again.
    internal var sleepHold: SleepHold?
    /// A dropped buffer is reconnecting live; toast once audio is back.
    internal var rejoiningLive = false
    internal var holdTimer: Timer?
    #if os(iOS)
    internal var holdBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif
    internal var streamStartTime: Date?
    /// When the current player was made, which is right before it plays.
    internal var playerStartTime: Date = .distantPast
    /// The player is done with a track or book file, but the last of it is
    /// still being heard.
    internal var hasPlayerEnded = false
    private var lastSoundEnd = Date.distantPast
    private var lastSoundDeadline = Date.distantPast
    private var lastSoundCheck: DispatchWorkItem?
    /// Since when a book or show has been waiting to go on: the next file or
    /// episode is being opened, or the connection was lost. The network coming
    /// back goes on by itself, but only for a while, and not once the listener
    /// has paused or chosen something else.
    internal var movingOnSince: Date?
    /// When the network last changed or came back.
    internal var lastPathTransition = Date.distantPast
    /// What the player of a streamed book had received, and since when.
    private var bookIntake: (bytes: Int32, frames: Int, bytesSince: Date, framesSince: Date)?
    /// A cut whose last data came this soon after the network changed is opened
    /// again at once: the player had played on from what it had. Android's `NETWORK_CUT_MS`.
    nonisolated static let networkCutWindow: TimeInterval = 30
    /// Waits between tries to open the next episode, the last one repeated
    /// until `movingOnSince` is 5 minutes old. Android's `NEXT_RETRY_MS`
    /// (beads_mobilemusic-d56f).
    nonisolated static let nextRetryWaits: [TimeInterval] = [2, 4, 8, 15]
    /// Tries since the next episode was first asked for.
    internal var nextTries = 0
    /// A book or episode the listener chose: Android's `Choice`.
    internal struct ListenerChoice {
        let account: String
        /// A pause holds it until then, Android's `heldUntil`.
        var heldUntil = Date().addingTimeInterval(300)
        let open: @MainActor () -> Void
    }
    /// The book or episode the listener chose last, while it is being opened.
    internal var openingChoice: ListenerChoice?
    /// The listener's choice that couldn't be opened after an episode ended: it
    /// comes next, not the episode after the ended one. Android's `chosenNext`
    /// (beads_mobilemusic-afgv).
    internal var chosenNext: ListenerChoice?
    /// The listener's choice their pause kept from opening: their next Play opens it,
    /// if it comes soon. Android's `held` (beads_mobilemusic-vlda).
    internal var heldChoice: ListenerChoice?
    /// Test seam: stands in for `reopenLastPlayed()`.
    internal var reopenLastHook: (() -> Void)?
    /// Whether the account is still there. Test seam.
    internal var accountExists: @MainActor (String) -> Bool = { id in ProviderManager.shared.providers.contains { $0.id.uuidString == id } }
    /// Test seam: runs a try to open the next episode after the wait.
    internal var retryNextAfter: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { wait, run in
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
            run()
        }
    }
    /// `playbackGeneration` of the book or episode that is being opened.
    internal var openingGeneration: Int?
    internal var wasAwaitingInitialBuffer = false
    internal var hasReceivedData = false
    internal var isReducedBufferRetry = false
    private let bufferingTimeoutInterval: TimeInterval = 20
    private let reducedBufferDuration: TimeInterval = 3
    /// Last decoded audio frame count observed with active data flow.
    internal var lastActiveDecodedAudio: Int32 = 0
    /// Tracked for detecting mid-stream buffer loss (audio blips).
    internal var lastLoggedLostAudioBuffers: Int32 = 0
    internal var lastLoggedDiscontinuity: Int32 = 0
    /// When data flow was last seen (demux or input bitrate > 0).
    internal var lastDataFlowTime: Date?
    /// How long data flow can be absent before triggering auto-reconnect.
    private let dataFlowStaleTimeout: TimeInterval = 8
    #if os(iOS)
    private var bufferingBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif
    internal var lastNowPlayingTitle: String?
    internal var lastNowPlayingArtist: String?
    internal var lastNowPlayingIsLive: Bool?
    internal var lastNowPlayingRate: Double?
    internal var lastNowPlayingState: MPNowPlayingPlaybackState?
    internal var lastNowPlayingArtwork: MPMediaItemArtwork?
    /// Last elapsed time (seconds) written to MPNowPlayingInfoCenter for change-detection.
    /// nil when in radio mode or nothing is playing.
    internal var lastNowPlayingElapsed: Double?
    internal var interruptionTime: Date?
    /// True while an audio session interruption is active and VLC is being
    /// kept alive (short-interruption path).  Suppresses syncState reactions.
    internal var isRidingOutInterruption = false
    /// beads_mobilemusic-crr: bumped at the top of stop() so delayed
    /// post-interruption resume blocks can detect an intervening stop.
    /// A block captures the generation when it is scheduled; if stop() ran
    /// before the block fires (e.g. CarPlay disconnect right after
    /// interruption .ended), the generations mismatch and the block must
    /// not restart playback — otherwise music resurrects on the phone speaker.
    internal var playbackGeneration: Int = 0
    /// Fires when a short interruption exceeds bufferDuration, falling back
    /// to the old stop-and-capture path.
    internal var interruptionFallbackWorkItem: DispatchWorkItem?
    /// Diagnostic counters for began/ended pairing.  A Siri-initiated call can
    /// post multiple .began with a single .ended; the asymmetry is a clue that
    /// another interruption (e.g. an active call) is still outstanding when we
    /// resume.  Instrumentation only — see beads_mobilemusic-lfn.
    internal var interruptionBeganCount = 0
    internal var interruptionEndedCount = 0
    // ponytail: intentionally permanent, never cancelled. Cost is one OS
    // network-state subscription. `networkPathSummary` exposes the monitor's
    // last path to SettingsViewModel's debug snapshot independent of
    // playback state, so this can't be gated to "intended playback" the way
    // the wedge watchdog is — a paused user opening the debug snapshot would
    // see a stale "unknown" instead of live network status.
    internal let networkPathMonitor = NetworkPathMonitor()
    internal let remoteCommands = RemoteCommandConfigurator()
    /// Test seam: replaces the play() call a path-transition reconnect makes.
    internal var pathReconnectPlayHook: ((Channel) -> Void)?
    /// Test seam: what `isOtherAudioPlaying` answers.
    internal var otherAudioPlayingOverride: Bool?
    /// Test seam: what iOS answers when asked for the audio session.
    internal var sessionAvailableOverride: Bool?
    /// Test seam: whether CallKit lists a call.
    internal var callActiveOverride: Bool?
    /// Test seam: the delay of the output itself, long over AirPlay.
    internal var outputLatencyOverride: TimeInterval?
    /// Test seam: what `isOnSpeaker` answers.
    internal var onSpeakerOverride: Bool?
    /// Whether the phone itself, its speaker or its receiver (in a call), is an output now.
    internal var isOnSpeaker: Bool {
        onSpeakerOverride ?? AVAudioSession.sharedInstance().currentRoute.outputs.contains { [.builtInSpeaker, .builtInReceiver].contains($0.portType) }
    }
    /// Whether another app, or a call, owns the audio session.
    internal var isOtherAudioPlaying: Bool {
        otherAudioPlayingOverride ?? AVAudioSession.sharedInstance().isOtherAudioPlaying
    }
    internal var lastPathReconnectTime: Date = .distantPast
    /// Minimum interval between path-monitor-triggered reconnects.  A subway
    /// or tower handoff can fire several path events in quick succession;
    /// without a cooldown we'd tear down and rebuild the player repeatedly.
    internal let pathReconnectCooldown: TimeInterval = 5
    /// Pending retry for an automatic reconnect that was deferred because
    /// other audio (a phone call, a nav prompt, another media app) owned the
    /// session at takeover time.  Polls until that audio releases.
    internal var deferredReconnectWorkItem: DispatchWorkItem?
    /// How long an automatic reconnect keeps waiting for other audio to
    /// release before giving up (leaving the channel set for manual resume).
    internal let deferredReconnectMaxAttempts = 90

    /// beads_mobilemusic-t96.4: shared in-flight guard across the four
    /// independent reconnect/retry paths (path-monitor force-play, deferred
    /// reconnect, probe-and-retry, watchdog restart) — generalizes
    /// `pathReconnectCooldown` so only one path owns a reconnect attempt at a
    /// time and they don't tear down/rebuild the VLC player concurrently.
    /// Set when a path claims an attempt; cleared on that attempt's
    /// completion, failure, or timeout. `reconnectGuardStaleAfter` is a
    /// staleness escape so a bug that forgets to clear the flag can't wedge
    /// recovery forever.
    internal var reconnectInFlightSince: Date? {
        // n1y3: buttonPauses reads it, and the guard can change on its own (a
        // deferred reconnect giving up, a reclaim), so the controls redraw on
        // every change, and once more when this claim goes stale.
        didSet {
            objectWillChange.send()
            guard let claimed = reconnectInFlightSince else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + reconnectGuardStaleAfter + 1) { [weak self] in
                guard let self, self.reconnectInFlightSince == claimed else { return }
                self.objectWillChange.send()
                self.updateNowPlayingInfo()
            }
        }
    }
    /// Longest bound of any single retry path (deferred reconnect polls for
    /// up to `deferredReconnectMaxAttempts` seconds) plus margin. A guard
    /// older than this is treated as stale/abandoned and ignored.
    internal let reconnectGuardStaleAfter: TimeInterval = 120

    public var channels: [Channel] = []
    public var bufferDuration: TimeInterval = Constants.defaultBufferDuration
    public var artworkDisplayMode: ArtworkDisplayMode = .coverArt

    /// Run `block` and log how long it took.  Used to stamp every VLC
    /// teardown call so a future main-thread stall leaves an unambiguous
    /// fingerprint: the 0x8BADF00D scene-update watchdog gives us 10 s
    /// before SIGKILL, and without per-call timing we cannot tell from the
    /// log alone which call burned the budget.
    @discardableResult
    internal func timed<T>(_ name: String, _ block: () -> T) -> T {
        let start = Date()
        let result = block()
        let elapsedMs = Int((Date().timeIntervalSince(start) * 1000).rounded())
        log.log("\(name) elapsed=\(elapsedMs)ms", category: .player)
        return result
    }

    /// Replace the current VLCMediaPlayer with a fresh instance, retiring the
    /// old one so that its `libvlc_media_player_destroy` (which calls
    /// `pthread_join` on VLC's internal threads) runs on a background queue
    /// instead of blocking the main thread.  Without this, a stalled network
    /// read in VLC's stream thread can block the join for >10 s, triggering
    /// the iOS 0x8BADF00D watchdog kill.
    ///
    /// - Parameter options: extra VLC instance-level options (e.g. `--network-caching=8000`);
    ///   `VLCPlayerOptions.audioOnly` is always prepended.
    ///   Caching options MUST be set here — VLCKit's per-media `addOptions` uses
    ///   `libvlc_media_add_option` which silently rejects `network-caching` and
    ///   `live-caching` as "unsafe" options.  Instance-level options are always trusted.
    internal func retirePlayer(options: [String] = []) {
        sleepHold = nil
        let old = mediaPlayer
        // Detach the media input *before* stop().  stop() synchronously
        // drains VLC's input/decoder threads; if the input thread is sitting
        // in poll() on a stalled socket, stop() inherits that block.
        // Clearing media first signals the input layer to exit so stop() has
        // nothing left to wait on.  Same logic for the delegate — clear it
        // before stop() so no late VLC callbacks land on a half-torn player.
        timed("retirePlayer: old.media=nil") { old.media = nil }
        timed("retirePlayer: old.delegate=nil") { old.delegate = nil }
        timed("retirePlayer: old.stop()") { old.stop() }
        timed("retirePlayer: new VLCMediaPlayer") {
            mediaPlayer = VLCMediaPlayer(options: VLCPlayerOptions.make(options))
        }
        playerStartTime = Date()
        hasPlayerEnded = false
        lastSoundCheck?.cancel()
        mediaPlayer.delegate = self
        // Release on a background thread so pthread_join can't block main.
        // The closure strong-captures `old`; the actual dealloc runs when the
        // closure exits.  Log on entry and exit so we can confirm the path
        // executed and bound how long the dealloc itself blocked the utility
        // queue (which is harmless — main is what matters for the watchdog).
        DispatchQueue.global(qos: .utility).async { @Sendable [old] in
            let start = Date()
            DebugLogger.shared.log("retirePlayer: utility-queue dispose entered", category: .player)
            _ = old
            // dealloc fires here as the closure scope exits — measured by the
            // gap between this log and the next teardown log on this queue.
            let elapsedMs = Int((Date().timeIntervalSince(start) * 1000).rounded())
            DebugLogger.shared.log("retirePlayer: utility-queue dispose pre-exit elapsed=\(elapsedMs)ms", category: .player)
        }
    }

    private override init() {
        super.init()
        log.log("AudioPlayerService init", category: .player)
        mediaPlayer.delegate = self
        configureAudioSession()
        remoteCommands.configure(target: self)
        configureNetworkPathMonitor()
        TimeShiftStore.removeLegacyFiles()
        // Live Activity disabled — system Now Playing widget is sufficient

        sxmCancellable = sxmService.$currentTrack
            .receive(on: DispatchQueue.main)
            .sink { [weak self] track in
                guard let self else { return }
                self.sxmArtwork = nil
                if let track, let artworkURL = track.artworkURL {
                    self.fetchSXMArtwork(url: artworkURL, trackID: track.id)
                }
                self.updateNowPlayingInfo()
            }

        espnCancellable = ESPNScoreService.shared.$gamesByChannel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateNowPlayingInfo()
            }

        // A guide may arrive after tuning. Publishes only if it changes the title.
        epgCancellable = ProviderManager.shared.$epgData
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateNowPlayingInfo()
            }
    }

    // MARK: - Playback

    /// - Parameter userInitiated: `true` for an explicit user action (channel
    ///   tap, next/prev, Play/resume) — only these may pull audio focus away
    ///   from another app or an active phone call.  `false` for automatic
    ///   plays (network-path reconnects, retries, interruption recovery): these
    ///   must never seize the session from other audio; they defer and retry
    ///   once it releases.  See beads_mobilemusic-lfn.
    public func play(channel: Channel, userInitiated: Bool = true) {
        if userInitiated {
            markChoice()
            playbackGeneration += 1
        }
        // A fresh play() supersedes any deferred automatic reconnect. That
        // reconnect holds the shared guard across its poll chain (claimed
        // once at attempt 0) — cancelling it here without releasing would
        // leak the claim until the staleness escape kicks in
        // (beads_mobilemusic-t96.26).
        if deferredReconnectWorkItem != nil {
            deferredReconnectWorkItem?.cancel()
            deferredReconnectWorkItem = nil
            releaseReconnectGuard()
        }
        // Closes its session. Left open, pause, play and interruptions would
        // act on the book instead of this station.
        if audiobookSession != nil {
            stopAudiobook()
            if channel.id == currentChannel?.id {
                // The book hadn't started yet: the station is as it was.
                playbackSource = .radio(channel)
                LastPlayedItem.channel(id: channel.id, providerName: channel.providerName).save()
                syncState()
                refreshNowPlayingInfo()
            }
        }
        // Playing the paused station picks up from its buffer. LIVE and the
        // automatic paths clear the hold or pass userInitiated: false.
        // via1: the call is over, not yet noticed: the interrupted station goes on from its saved audio.
        if userInitiated, !startsAfterCall, setAside?.channel.id == channel.id {
            currentChannel = channel
            currentTrack = nil
            playbackSource = .radio(channel)
            restoreSetAside()
        }
        if userInitiated, radioHold != nil, channel.id == currentChannel?.id {
            if startsAfterCall { return updateNowPlayingInfo() }  // from its saved audio, after the call
            if resumeFromBuffer() { return }
        }
        // Don't tear down an active stream to restart the same channel.
        // During CarPlay reconnect, multiple PLAY commands and channel
        // selections can fire within seconds — each would needlessly
        // destroy and recreate the VLC player for no benefit.
        //
        // But only skip when playback is GENUINELY alive.  After a long
        // interruption (Siri / read-aloud), the session can be left wedged:
        // isActiveSession stays true while VLC has stopped or the render
        // engine was stopped by a route change.  In that state a bare PLAY
        // or re-selecting the same station must rebuild the stream rather
        // than be swallowed here — otherwise the only recovery is switching
        // to a different channel.
        let vlcLooksAlive = (liveStream != nil && liveStream?.pipe == nil)  // our capture is still connecting
            || mediaPlayer.isPlaying
            || mediaPlayer.state == .buffering
            || mediaPlayer.state == .opening
        if channel.id == currentChannel?.id, isActiveSession,
           vlcLooksAlive, AudioOutput.shared.isRunning {
            log.log("play() skipped: \"\(channel.name)\" already active", category: .player)
            // A reconnect path may have claimed the guard before calling in —
            // no work item is scheduled on this early-return path, so release
            // here or the claim leaks until the staleness escape kicks in.
            if !userInitiated {
                releaseReconnectGuard()
            }
            return
        }

        log.log("play() channel=\"\(channel.name)\" group=\"\(channel.group)\" url=\(channel.streamURL.redactedForLog)", category: .player)

        // Cancel any pending stream start from a previous rapid channel tap.
        // If that pending start was a reconnect path's debounced play, this
        // supersedes it — release the guard here so the superseding call
        // (user tap or a newer reconnect) never gets blocked by a claim whose
        // owner just got cancelled (beads_mobilemusic-t96.26).
        pendingPlayWorkItem?.cancel()
        pendingPlayWorkItem = nil
        if pendingPlayOwnsReconnectGuard {
            pendingPlayOwnsReconnectGuard = false
            releaseReconnectGuard()
        }
        streamProbeTask?.cancel()
        streamProbeTask = nil
        if probeStartTime != nil { releaseReconnectGuard() }  // the probe chain held it
        probeStartTime = nil
        clearInterruptionState()
        isRidingOutInterruption = false
        interruptionFallbackWorkItem?.cancel()
        interruptionFallbackWorkItem = nil
        let wasRejoiningLive = rejoiningLive
        setAsideSavedAudio()
        discardTimeShift()
        // An automatic retry is still on its way back to live.
        rejoiningLive = wasRejoiningLive && !userInitiated && channel.id == currentChannel?.id
        interruptionTime = nil
        lastLoggedVLCState = nil
        stateTimer?.invalidate()
        endBufferingBackgroundTask()

        // Stop the current player so Xtream Codes' per-account connection
        // limit isn't hit when the new stream opens.  Don't replace the
        // VLCMediaPlayer here — startStream() replaces it via
        // retirePlayer(options:) with the caching args after the debounce;
        // an intermediate player here would just be thrown away.
        let hadActiveMedia = mediaPlayer.media != nil || isActiveSession
        let otherPlayingBeforeStop = AVAudioSession.sharedInstance().isOtherAudioPlaying
        log.log("play() entry: otherAudio=\(otherPlayingBeforeStop), hadActiveMedia=\(hadActiveMedia)", category: .audioSession)
        if hadActiveMedia {
            log.log("Stopping old VLCMediaPlayer to release connection", category: .player)
            timed("play(): mediaPlayer.stop()") { mediaPlayer.stop() }
            timed("play(): mediaPlayer.media=nil") { mediaPlayer.media = nil }
            // Drop whatever's still queued from the old stream so the
            // tail of channel A doesn't leak into channel B's first
            // moments through our ring buffer.  The AVAudioSourceNode
            // render block will see an empty buffer and emit silence
            // until the new stream's first play_cb arrives.  Detached, as
            // stop() is asynchronous and the old player may deliver more.
            VLCAudioCallbackBridge.detachPlayer()
            lastTeardownTime = Date()
            let otherPlayingAfterStop = AVAudioSession.sharedInstance().isOtherAudioPlaying
            log.log("play() post-stop: otherAudio=\(otherPlayingAfterStop), droppedFrames=\(VLCAudioCallbackBridge.droppedFrameCount)", category: .audioSession)
        }

        // Take audio focus from any other app currently producing audio
        // (Apple Music, podcast app, etc.).  No-op when otherAudio is
        // already false (typical channel change), so this is essentially
        // a cold-start hook.  The amem pipeline keeps VLC from touching
        // the session at all, so we only need the explicit takeover at
        // the moment of first-play; channel-to-channel transitions never
        // release ownership in the first place.
        //
        // An automatic play must NOT pull focus from other audio here — an
        // incoming call's cellular-path flap can fire a reconnect, and seizing
        // the session would deactivate the call's audio.  Defer the takeover to
        // startStream's guard, which re-checks after the debounce.
        if !startsAfterCall, userInitiated || !isOtherAudioPlaying {
            assertSessionOwnership(context: "play(): takeover")
        } else {
            log.log("play(): takeover skipped — automatic play while other audio active", category: .audioSession)
        }

        let channelChanged = currentChannel?.id != channel.id
        let sameStation = !channelChanged && currentChannel?.providerID == channel.providerID  // id + account
        currentChannel = channel
        playbackSource = .radio(channel)   // d6q.7: mirror into PlaybackSource seam
        // d6q.5: disable scrubber for radio (live streams are not seekable).
        remoteCommands.update(for: playbackSource)
        UserDefaults.standard.set(channel.id, forKey: "lastPlayedChannelID")
        LastPlayedItem.channel(id: channel.id, providerName: channel.providerName).save()
        isActiveSession = false
        isBuffering = !startsAfterCall  // a held choice shows Play
        isPlaying = false
        error = nil
        streamBitrateKbps = 0
        statusText = ""
        if !sameStation { lastStreamTitle = nil }
        streamTitle = lastStreamTitle?.title
        streamArtist = lastStreamTitle?.artist
        vlcZeroByteRetryCount = 0
        if channelChanged {
            channelChangeRetryCount = 0
            isReducedBufferRetry = false
            accumulatedListeningTime = 0
            currentArtwork = nil
            fetchArtwork(for: channel)
            // Show channel name briefly on the Now Playing screen so the user
            // knows which station they switched to (especially useful for
            // steering-wheel channel changes on CarPlay).
            channelNameOverlayWorkItem?.cancel()
            channelNameOverlayActive = true
            let overlayWork = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.channelNameOverlayActive = false
                self.updateNowPlayingInfo()
            }
            channelNameOverlayWorkItem = overlayWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: overlayWork)
        }
        listeningStartDate = Date()
        updateNowPlayingInfo()
        sxmService.channelChanged(to: channel)

        // Debounce: each tap resets a 1.5s timer.  The stream only starts
        // once the user has stopped switching for 1.5s.  This prevents
        // opening (and immediately tearing down) connections while the
        // user scrolls through channels, which upsets Xtream Codes servers.
        let needsDelay = lastTeardownTime.timeIntervalSince1970 > 0
            && Date().timeIntervalSince(lastTeardownTime) < 10

        // A reconnect path (path-monitor / deferred-reconnect) claims the
        // shared guard before calling play(:userInitiated: false). Carry
        // that ownership through the debounce so the guard stays held until
        // startStream() actually runs, instead of being released the moment
        // this synchronous call returns — closing the cross-path collision
        // window the guard exists to prevent (beads_mobilemusic-t96.26).
        // A user-initiated call never claims the guard, so this is always
        // false for a manual tap regardless of guard state.
        let ownsReconnectGuard = Self.playCallOwnsReconnectGuard(userInitiated: userInitiated, reconnectInFlightSince: reconnectInFlightSince)
        pendingPlayOwnsReconnectGuard = ownsReconnectGuard

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            defer {
                if ownsReconnectGuard {
                    self.pendingPlayOwnsReconnectGuard = false
                    self.releaseReconnectGuard()
                }
            }
            guard self.currentChannel?.id == channel.id else {
                self.log.log("Channel changed during debounce, aborting play for \(channel.name)", category: .player)
                return
            }
            let otherNow = AVAudioSession.sharedInstance().isOtherAudioPlaying
            self.log.log("startStream entry: otherAudio=\(otherNow)", category: .audioSession)
            self.startStream(for: channel, userInitiated: userInitiated)
        }
        pendingPlayWorkItem = workItem

        if needsDelay {
            log.log("Debouncing 1.5s before starting stream", category: .player)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: workItem)
        } else {
            workItem.perform()
        }
    }

    internal func startStream(for channel: Channel, userInitiated: Bool) {
        // A retry that outlived a pause must not restart the station.
        guard radioHold == nil else { return }
        if userInitiated, heldByCall() { return updateNowPlayingInfo() }
        streamStartTime = Date()
        wasAwaitingInitialBuffer = false
        hasReceivedData = false
        lastDataFlowTime = nil
        lastActiveDecodedAudio = 0
        lastLoggedLostAudioBuffers = 0
        lastLoggedDiscontinuity = 0

        // Ensure the audio session is active before VLC connects.
        // After CarPlay disconnects, iOS fires interruption .began but
        // never sends .ended — leaving the session in an indeterminate
        // state.  Without this, VLC can stall (20s timeout) or do a
        // false-start play→buffering cycle.
        if isRidingOutInterruption {
            log.log("Clearing stale interruption state before stream start", category: .audioSession)
            isRidingOutInterruption = false
            clearInterruptionState()
            interruptionFallbackWorkItem?.cancel()
            interruptionFallbackWorkItem = nil
        }
        // An automatic reconnect/retry must never seize the session from other
        // audio.  This is the reliable guard point: it runs after play()'s
        // debounce, by which time an incoming call's audio has actually engaged
        // (isOtherAudioPlaying becomes true ~1s after the path flap that
        // triggered the reconnect).  Seizing here is exactly what played music
        // over a live call (beads_mobilemusic-lfn).  Defer and retry instead.
        if !userInitiated, isOtherAudioPlaying {
            log.log("startStream deferred: other audio owns the session during an automatic reconnect for \"\(channel.name)\" — not seizing", category: .audioSession)
            isActiveSession = false
            isBuffering = false
            scheduleDeferredReconnect(for: channel)
            return
        }

        // Belt-and-braces: play() already asserted ownership before the
        // debounce timer.  This handles the retry paths that call
        // startStream() directly (reconnect / channel-change retry).
        // When play() already took over, isOtherAudioPlaying is false here
        // and this becomes a cheap setActive(true) no-op.
        let otherPlaying = assertSessionOwnership(context: "startStream")

        if otherPlaying {
            // Force now-playing info re-assertion after session takeover so
            // the system picks up our metadata even if values haven't changed.
            lastNowPlayingTitle = nil
            lastNowPlayingArtist = nil
            lastNowPlayingState = nil
            lastNowPlayingRate = nil
            updateNowPlayingInfo()
        }

        // Request background execution time so the 20s buffering timeout
        // can fire even when iOS would otherwise suspend the process
        // (e.g., CarPlay with phone locked and VLC not yet producing audio).
        endBufferingBackgroundTask()
        #if os(iOS)
        bufferingBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "StreamBuffering") { [weak self] in
            self?.endBufferingBackgroundTask()
        }
        #endif

        let effectiveBuffer = isReducedBufferRetry ? reducedBufferDuration : bufferDuration
        isActiveSession = true
        // Poll state as a reliable fallback since VLC delegate
        // fires on a background thread that can miss MainActor updates
        currentPollInterval = fastPollInterval
        startStateTimer(interval: fastPollInterval)
        if usesBufferedPath(channel.streamURL) {
            AudioOutput.shared.start()
            openBuffered(channel.streamURL, bufferSeconds: effectiveBuffer)
        } else {
            openDirect(channel.streamURL, bufferSeconds: effectiveBuffer)
        }
    }

    /// libVLC opens the station itself.
    internal func openDirect(_ url: URL, bufferSeconds: TimeInterval) {
        // Always create a fresh VLC player right before use.  During rapid
        // next/prev switching the player pre-created in play() may carry
        // stale libvlc state — it was allocated while the previous player's
        // async teardown was still in progress.  Deferring creation to here
        // (after the debounce) maximises the gap between old socket close
        // and new connection open, avoiding Xtream Codes connection-limit
        // rejections that leave VLC stuck in buffering with 0 bytes.
        //
        // Caching options are set at the instance level because VLCKit's
        // per-media addOptions uses libvlc_media_add_option which silently
        // rejects network-caching and live-caching as "unsafe" options.
        closeLiveStream()
        liveStreamID = UUID()  // a hand-over still waiting must not replace this station
        let cacheMs = Int(bufferSeconds * 1000)
        log.log("VLC instance options: network-caching=\(cacheMs)ms, live-caching=\(cacheMs)ms, http-reconnect", category: .player)
        retirePlayer(options: [
            "--network-caching=\(cacheMs)",
            "--live-caching=\(cacheMs)",
            // Auto-reconnect on HTTP drops.  Dropped --http-continuous and
            // --audio-time-stretch in 1.1.x after they caused audible pitch
            // artifacts ("skipping") and forward-skips ("jump aheads") on
            // cellular drives.  Tried --ipv4-timeout / --ipv6-timeout in
            // build 144 and they crashed the libvlc instance init
            // (libvlc_media_player_new with NULL p_libvlc) — those options
            // are not recognized by this MobileVLCKit's bundled libvlc, and
            // an unrecognized instance option fails libvlc_new, so creating
            // the player crashes.  Steady-state socket reads can NOT be bounded via
            // libvlc options anyway; the data-flow stale watchdog in
            // syncState() is the only mechanism for that.
            "--http-reconnect",
        ])

        let media = VLCMedia(url: url)
        media.addOptions([
            "http-user-agent": "AdagioStream/1.0",
        ])
        startPlayer(media)
    }

    /// Plays `media` on the fresh `mediaPlayer` through our audio output.
    internal func startPlayer(_ media: VLCMedia) {
        media.delegate = self
        mediaPlayer.media = media
        mediaPlayer.audio?.volume = 100

        // Lazy-start the AVAudioEngine on the first real playback
        // (idempotent — subsequent streams find it already running).
        AudioOutput.shared.start()
        // Render-block counters are cumulative-since-launch by default;
        // resetting at stream start makes per-stream underrun rate
        // observable (otherwise the buffering window's natural empty-
        // ring underruns dominate the signal).
        VLCAudioCallbackBridge.resetRenderCounters()

        // Route VLC's decoded PCM through our amem ring buffer →
        // AVAudioEngine pipeline instead of letting VLC's audiounit_ios
        // module own the audio output.  Phase 1 proved this prevents
        // the setActive(false, .notifyOthersOnDeactivation) that
        // resurrects Apple Music on channel change; phase 2 connects
        // the samples to AVAudioSourceNode so audio is actually heard.
        let preAttachPlay = VLCAudioCallbackBridge.playCallbackCount
        let attached = VLCAudioCallbackBridge.attachAudioCallbacks(
            to: mediaPlayer,
            sampleRate: AudioOutput.sampleRate,
            channels: AudioOutput.channelCount
        )
        log.log("amem bridge: attached=\(attached), rate=\(AudioOutput.sampleRate), channels=\(AudioOutput.channelCount), priorPlayCount=\(preAttachPlay)", category: .audioSession)

        mediaPlayer.play()
        log.log("play() started: playerState=\(vlcStateName(mediaPlayer.state)), willPlay=\(mediaPlayer.willPlay)", category: .player)
    }

    /// End any active background task requested for buffering timeout.
    /// No-op on tvOS — the iOS background-task model doesn't apply there.
    internal func endBufferingBackgroundTask() {
        #if os(iOS)
        if bufferingBackgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bufferingBackgroundTaskID)
            bufferingBackgroundTaskID = .invalid
        }
        #endif
    }
    /// Called when the app enters/leaves the background.
    public func setBackgroundMode(_ background: Bool) {
        isInBackground = background
        // Audiobookshelf E2 (yu8.3): flush progress when backgrounding so the
        // server has an up-to-date position if the app is suspended. Then every
        // account's queued places (parity-nwl), as on Android.
        if background { sendPlacesInBackground(after: audiobookSession != nil ? syncAudiobookProgress(force: true) : nil) }
        if background {
            if !isOpening { adjustPollRate(to: backgroundPollInterval) }
        } else {
            if isPlaying && !isBuffering && error == nil {
                adjustPollRate(to: slowPollInterval)
            } else {
                adjustPollRate(to: fastPollInterval)
            }
            recoverStaleInterruption()
        }
    }

    /// Sends the playing item's place (`sync`), then each account's queued places, in a background
    /// task so it can finish once the app is in the background.
    private func sendPlacesInBackground(after sync: Task<Void, Never>?) {
        #if os(iOS)
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "BookPlaces") {
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        #endif
        let offline = settingsViewModel?.settings.offlineMode ?? false
        Task {
            await Self.flushQueuedPlaces(after: sync, offline: offline) { id in
                ProviderManager.shared.providers.first { $0.id.uuidString == id }
                    .flatMap { provider in ProviderManager.audiobookshelfAPI(for: provider).map { ($0, provider.isEnabled) } }
            }
            #if os(iOS)
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            #endif
        }
    }

    /// Flushes the queued places of each account that has some, after `sync`: it takes older places
    /// out of the queue (Android's `onAppBackground`, `sendAllQueuedPlaces`). Each goes only to its own
    /// account (the flush's own-places rule). None in offline mode; a deleted (`account` nil) or switched-off
    /// account is skipped, its places stay queued.
    static func flushQueuedPlaces(after sync: Task<Void, Never>? = nil, queue: ABSProgressSyncQueue = .shared, offline: Bool = false,
                                  account: @MainActor (String) -> (api: AudiobookshelfAPI, isEnabled: Bool)?) async {
        await sync?.value
        guard !offline else { return }
        for id in await queue.queuedAccounts().sorted() {
            guard let (api, isEnabled) = account(id), isEnabled else { continue }
            await queue.flush(via: api)
        }
    }

    /// Pre-warm iOS's "now playing app" assertion at CarPlay connect time.
    /// After a CarPlay-only cold launch the audio session was activated by
    /// init() but iOS may not yet route MPRemoteCommandCenter events to us
    /// until something convinces it we're a now-playing candidate.  Writing
    /// a placeholder MPNowPlayingInfoCenter payload (rate=0, no title) is
    /// the documented signal that we intend to take that role; it's
    /// overwritten by updateNowPlayingInfo() as soon as a channel plays.
    /// Also logs the audio session and now-playing state so bd 651.2 has
    /// visible evidence of what iOS saw at connect time.
    public func prewarmRemoteCommands() {
        let session = AVAudioSession.sharedInstance()
        let category = session.category.rawValue
        let mode = session.mode.rawValue
        let outputs = session.currentRoute.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        let center = MPNowPlayingInfoCenter.default()
        let existingInfo = center.nowPlayingInfo
        let stateName: String
        switch center.playbackState {
        case .playing: stateName = "playing"
        case .paused: stateName = "paused"
        case .stopped: stateName = "stopped"
        case .interrupted: stateName = "interrupted"
        case .unknown: stateName = "unknown"
        @unknown default: stateName = "raw(\(center.playbackState.rawValue))"
        }
        log.log("prewarmRemoteCommands: session=\(category)/\(mode), outputs=[\(outputs)], existingInfo=\(existingInfo == nil ? "nil" : "present"), state=\(stateName)", category: .player)

        // Take ownership only if no one else has set NowPlayingInfo yet —
        // otherwise we'd stomp the active-stream payload on a CarPlay
        // reconnect that finds the app already playing.
        if existingInfo == nil {
            center.nowPlayingInfo = [
                MPNowPlayingInfoPropertyPlaybackRate: 0.0,
                MPNowPlayingInfoPropertyIsLiveStream: true,
            ]
            center.playbackState = .stopped
            log.log("prewarmRemoteCommands: wrote placeholder NowPlayingInfo to assert now-playing role", category: .player)
        }

        // Ensure the audio session is active.  If it was already activated
        // by init() this is a no-op; if a prior interruption left it
        // inactive without a delivered .ended event, this restores it so
        // MPRemoteCommandCenter targets become reachable.
        do {
            try session.setActive(true)
            log.log("prewarmRemoteCommands: session.setActive(true) OK", category: .audioSession)
        } catch {
            log.log("prewarmRemoteCommands: session.setActive(true) FAILED: \(error.localizedDescription)", category: .audioSession)
        }
    }

    /// Recover from an interruption whose ENDED event was never delivered.
    /// Called when the app returns to foreground or CarPlay reconnects.
    /// If `interruptedChannel` has been set for longer than 30 s with no
    /// active playback, the interruption handler clearly missed the resume
    /// event — force-clear and restart.
    public func recoverStaleInterruption() {
        // beads_mobilemusic-irg: heal AudioOutput's isInterrupted gate
        // independently of interruptedChannel below. A CarPlay disconnect
        // mid-interruption routes through stopAndClearInterruption(), which
        // nils interruptedChannel/interruptionTime without touching
        // AudioOutput.isInterrupted — if the .ended notification is then
        // dropped (common on CarPlay disconnect), the guard below never
        // fires and the gate would stay latched until the next deliberate
        // play. AudioOutput tracks its own began-timestamp that survives
        // that cleanup, so this call proves staleness (or doesn't) on its
        // own evidence. Deliberately NOT inside the interruptedChannel guard
        // below — interruptedChannel being nil is exactly the case this
        // exists to cover.
        //
        // Gated on an unmatched .began (beganCount > endedCount) so this
        // never touches AudioOutput.shared when no interruption has ever
        // occurred — recoverStaleInterruption() runs on every foreground
        // transition (AdagioStreamApp's scenePhase → setBackgroundMode),
        // including the very first one at cold launch, and constructing
        // AudioOutput.shared for the first time outside a real interruption
        // is the same singleton-construction hazard documented in
        // AudioOutputRestartPredicateTests.swift (deadlocks the simulator's
        // CoreAudio in the test target). When a real interruption has
        // occurred, AudioOutput.shared was already safely constructed by
        // noteInterruptionBegan() at that point, so this is cheap.
        // "Has ever" latch, not a live-state check: these counters only ever
        // increment, so this is true whenever ANY .began has gone unmatched
        // over the process lifetime — not necessarily the current moment.
        if interruptionBeganCount > interruptionEndedCount {
            AudioOutput.shared.healStaleInterruptionGateIfNeeded(
                isPlaying: isPlaying,
                isBuffering: isBuffering,
                isRidingOutInterruption: isRidingOutInterruption
            )
        }

        guard let channel = interruptedChannel,
              let elapsed = interruptionTime.map({ Date().timeIntervalSince($0) }),
              elapsed > 30,
              !isPlaying, !isBuffering else { return }
        // Still interrupted (e.g. a call in progress): keep recording.
        if radioHold != nil, isOtherAudioPlaying { return }

        log.log("Stale interruption detected (\(Int(elapsed))s) for \"\(channel.name)\" — force-recovering", category: .interruption)

        // Clean up orphaned state
        isRidingOutInterruption = false
        interruptionFallbackWorkItem?.cancel()
        interruptionFallbackWorkItem = nil
        clearInterruptionState()
        interruptionTime = nil

        resumeAfterInterruption(channel)
    }

    /// Not playing from its place yet. libVLC doesn't report when it does, so
    /// until then the timer stays fast in the background too. Otherwise a book
    /// plays from the start of its file, and shows as loading, for up to 10 s.
    private var isOpening: Bool { isActiveSession && (isBuffering || pendingAudiobookSeekMs != nil) }

    /// Reschedule the state timer at a new interval if it differs from the current one.
    private func adjustPollRate(to interval: TimeInterval) {
        guard abs(currentPollInterval - interval) > 0.1 else { return }
        currentPollInterval = interval
        startStateTimer(interval: interval)
    }

    /// (Re)starts the polling fallback timer that calls `syncState()` — VLC's
    /// delegate fires on a background thread that can miss MainActor updates.
    /// Invalidates any existing timer first.
    internal func startStateTimer(interval: TimeInterval) {
        stateTimer?.invalidate()
        stateTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncState()
            }
        }
    }
    public func pause() {
        pause(bufferingRadio: true)
    }

    /// - Parameter bufferingRadio: false pauses radio without recording it, so
    ///   the next play is live (sleep timer, spec §5). Ignored for other sources.
    public func pause(bufferingRadio: Bool) {
        // A choice still opening waits for the listener's Play, as on Android (beads_mobilemusic-vlda).
        if openingGeneration == playbackGeneration, let choice = openingChoice { heldChoice = choice }
        // beads_mobilemusic-crr: pause = playback intent withdrawn — cancels
        // any scheduled post-interruption restart (same as stop()).
        playbackGeneration += 1
        startsAfterCall = false
        playsThroughCall = false
        if setAside == nil {  // which still goes at the call's end
            callWatch?.invalidate()
            callWatch = nil
        }
        log.log("pause() channel=\"\(currentChannel?.name ?? "nil")\"", category: .player)
        movingOnSince = nil
        holdAtEndOfItem()
        // Audiobookshelf E2: flush a progress sync before the stream pauses.
        if audiobookSession != nil { pauseAudiobook() }
        clearInterruptionState()
        isRidingOutInterruption = false
        interruptionFallbackWorkItem?.cancel()
        interruptionFallbackWorkItem = nil
        if currentChannel != nil, audiobookSession == nil {
            interruptionTime = nil
            holdRadio(.paused, buffering: bufferingRadio)
            return
        }
        cancelPendingStarts()
        discardTimeShift()
        isActiveSession = false
        stateTimer?.invalidate()
        stateTimer = nil
        bankListeningTime()
        timed("pause(): mediaPlayer.stop()") { mediaPlayer.stop() }
        // Drop anything still in the ring buffer so resuming doesn't
        // splash out the tail of pre-pause audio, and anything the player
        // still delivers: stop() is asynchronous. The next play has a new one.
        VLCAudioCallbackBridge.detachPlayer()
        isPlaying = false
        isBuffering = false
        sxmService.stopPolling()
        // Update the correct now-playing surface: library tracks need elapsed/rate
        // cleared to 0 immediately on pause so the scrubber doesn't keep advancing.
        if audiobookSession != nil {
            updateNowPlayingInfoForAudiobook()
        } else if currentTrack != nil {
            updateNowPlayingInfoForTrack()
        } else {
            updateNowPlayingInfo()
        }

        // NOTE: deliberately do NOT deactivate the audio session here.
        // The AVAudioEngine in AudioOutput is running on this session;
        // setActive(false) tears the engine down and the next play
        // would produce no audio because engine.isRunning quietly
        // flips to false without raising an error.  Holding the
        // session active across pause is cheap (no audio is actually
        // flowing — the engine renders silence from the empty ring
        // buffer) and lets resume() pick up cleanly.
    }

    /// Play on the lock screen, in Control Center, on headphones, in the car or from Siri.
    public func playPressed() { resume(reopensLast: true) }

    public func resume() { resume(reopensLast: false) }

    /// - Parameter reopensLast: an explicit Play, which with nothing loaded reopens the last-played item,
    ///   as Android's onPlaybackResumption (parity-c2a). Nothing else starts what nobody chose.
    private func resume(reopensLast: Bool) {
        // In a call too, as Android's `listenerPlays`: the choice opens, and starts after the call (viaz).
        if let held = heldChoice {
            heldChoice = nil
            if Date() < held.heldUntil, accountExists(held.account) {
                log.log("resume(): opening the choice a pause held", category: .player)
                return held.open()
            }
        }
        // Not a headset's or the car's Play, nor what follows an end: nothing starts in a call (via1).
        if callHolds { return log.log("resume() held back — in a call", category: .player) }
        if resumeAfterEndOfItem() { return }
        // Audiobookshelf E2: a paused audiobook reloads its current file at the
        // saved book-global position (pause() called mediaPlayer.stop()).
        if let session = audiobookSession,
           let located = session.timeline.locate(global: audiobookGlobalTime) {
            if movingOnSince != nil { movingOnSince = Date() }
            log.log("resume() audiobook \"\(session.book.title)\" @\(String(format: "%.1f", audiobookGlobalTime))s", category: .player)
            loadAudiobookFile(located.file, fileOffset: located.fileOffset)
            return
        }

        // bug 9nf: pause() leaves playbackSource/queueAPI untouched (only
        // stop() clears them), so a paused library track is still
        // identifiable here. Without this check resume() fell through to
        // currentChannel ?? lastPlayedChannel — always nil/stale radio state
        // while a library track is paused — and restarted the last radio
        // station instead of the track.
        if case .library(let queue, let index) = playbackSource,
           let api = queueAPI, index < queue.count {
            let track = queue[index]
            log.log("resume() library track=\"\(track.title)\" index=\(index)", category: .player)
            reactivateAndPlayLibraryTrack(track, inQueue: queue, at: index, via: api, seekTo: trackElapsed,
                                          queueContext: .init(displayArtistName: queueDisplayArtistName, shuffleOrder: shuffleOrder, shufflePosition: shufflePosition))
            return
        }

        let channelName = (currentChannel ?? lastPlayedChannel)?.name ?? "nil"
        log.log("resume() channel=\"\(channelName)\"", category: .player)
        guard let channel = currentChannel ?? lastPlayedChannel else {
            log.log("resume(): nothing loaded\(reopensLast ? ", reopening the last played" : "")", category: .player)
            if reopensLast { reopenLastPlayed() }
            return
        }
        play(channel: channel)
    }

    /// beads_mobilemusic-n1y3 (parity-t68.64): whether the play/pause control
    /// pauses. Its icon, its VoiceOver label, the lock screen / CarPlay state
    /// and togglePlayPause() all come from here, so a station that is still
    /// connecting, or has a retry pending, shows Pause, as a tap cancels the
    /// start. An error with nothing pending shows Play, and a tap reopens.
    /// Android: PlaybackContract.buttonPauses (sb7a).
    nonisolated static func buttonPauses(isPlaying: Bool, isBuffering: Bool, isActiveSession: Bool,
                                         isLoadingBook: Bool, hasError: Bool, reconnectPending: Bool) -> Bool {
        isPlaying || isBuffering || isLoadingBook || reconnectPending || (isActiveSession && !hasError)
    }

    public var buttonPauses: Bool {
        Self.buttonPauses(isPlaying: isPlaying, isBuffering: isBuffering, isActiveSession: isActiveSession,
                          isLoadingBook: audiobookSession?.isLoading == true, hasError: error != nil,
                          // The reconnect guard: held from a path change through play()'s
                          // 1.5 s debounce, a probe chain or a deferred reconnect.
                          // Only a retry of the loaded station counts.
                          reconnectPending: currentChannel != nil
                              && !Self.canClaimReconnectGuard(claimedAt: reconnectInFlightSince, now: Date(),
                                                              staleAfter: reconnectGuardStaleAfter))
    }

    /// A headset, the car, the lock screen.
    public func togglePlayPause() { togglePlayPause(fromApp: false) }

    /// - Parameter fromApp: the app's own button, which alone plays during a call.
    public func togglePlayPause(fromApp: Bool) {
        let now = Date()
        guard now.timeIntervalSince(lastToggleTime) > 0.5 else {
            log.log("togglePlayPause() debounced", category: .player)
            return
        }
        lastToggleTime = now
        log.log("togglePlayPause() isActive=\(isActiveSession)", category: .player)

        if buttonPauses {
            pause()
        } else {
            // Only once iOS lets it play: a phone call keeps the session, and then nothing changes.
            if fromApp, isInCall, !isSessionRefused {
                log.log("The app's Play during a call: playing anyway", category: .player)
                playsThroughCall = true
                watchCall()  // which ends it with the call
            }
            resume(reopensLast: true)
        }
    }

    /// Full session teardown — clears interruption state so the stream
    /// won't auto-resume on next CarPlay connect.  Use this when the user
    /// explicitly ends a session (e.g. CarPlay disconnect).
    public func stopAndClearInterruption() {
        // beads_mobilemusic-irg (review kickback): record the drop-risk
        // evidence BEFORE clearing interruptedChannel/interruptionTime below.
        // This IS the CarPlay-disconnect-mid-interruption moment the heal
        // predicate needs distinguishing evidence for — no-op if nothing is
        // currently interrupted.
        AudioOutput.shared.noteInterruptionDropRisk()
        stopFromUser()
    }

    /// beads_mobilemusic-lir (PO): a user-initiated Stop (mini-player button,
    /// remote stop command) withdraws intent, so it must also cancel any
    /// pending interruption resume. Plain stop() keeps interrupted* because
    /// the ride-out fallback calls it and still needs .ended to resume.
    public func stopFromUser() {
        clearInterruptionState()
        interruptionTime = nil
        stop()
    }

    public func stop() {
        // beads_mobilemusic-crr: invalidate any delayed post-interruption
        // resume blocks scheduled before this stop — they compare against
        // the generation they captured at scheduling time.
        playbackGeneration += 1
        heldChoice = nil
        endCallWait()
        log.log("stop() channel=\"\(currentChannel?.name ?? "nil")\"", category: .player)
        // Audiobookshelf E2: close the server session (releases transcode
        // resources) and clear audiobook state. stopAudiobook is a no-op when
        // no audiobook is playing.
        if audiobookSession != nil { stopAudiobook() }
        // Note: do NOT clear interruptedChannel / interruptedSource here —
        // stop() is called by the interruption handler after saving the source
        // to resume.  Only pause() and play() should clear them (explicit user
        // actions).  The d6q.8 fields (interruptedSource, interruptedQueueAPI,
        // interruptedElapsedSeconds) follow the same rule.
        isRidingOutInterruption = false
        interruptionFallbackWorkItem?.cancel()
        interruptionFallbackWorkItem = nil
        // A stop cancels any pending automatic reconnect so it can't resurrect
        // playback after the user (or the system) has stopped, and releases
        // the guard it held.
        cancelPendingStarts()
        discardTimeShift()
        isActiveSession = false
        stateTimer?.invalidate()
        stateTimer = nil
        endBufferingBackgroundTask()
        vlcZeroByteRetryCount = 0
        listeningStartDate = nil
        accumulatedListeningTime = 0
        timed("stop(): mediaPlayer.stop()") { mediaPlayer.stop() }
        timed("stop(): mediaPlayer.media=nil") { mediaPlayer.media = nil }
        // Faded by the sleep timer, what is left must not come out with the next play.
        VLCAudioCallbackBridge.detachPlayer()
        lastPlayedChannel = currentChannel
        currentChannel = nil
        currentTrack = nil                 // d6q.2: clear track state on stop
        currentTrackArtwork = nil
        currentTrackArtistName = nil
        nowPlayingSubtitle = nil           // bug hzl: clear in-app player subtitle
        nowPlayingArtworkURL = nil         // clear in-app player artwork on stop
        playbackQueue.clear()              // d6q.1/d6q.4: clear queue index, API, artist, shuffle state on stop
        trackElapsed = 0.0                 // d6q.6: clear scrubber on stop
        trackDuration = nil
        playbackSource = nil               // d6q.7: mirror into PlaybackSource seam
        // d6q.5: disable scrubber when no source is active.
        remoteCommands.update(for: nil)
        isPlaying = false
        isBuffering = false
        currentArtwork = nil
        sxmArtwork = nil
        // Tear the render engine down too. Without this the config-change
        // observer restarts it on the post-stop route change and leaves it
        // running idle, which reads as "the session never ended" (bd tpu).
        finishGenuineStopTeardown()
        streamTitle = nil
        streamArtist = nil
        lastStreamTitle = nil
        clearNowPlayingInfo()
    }

    /// Tail of a genuine (non-interruption) stop: drop the time-shift bookkeeping,
    /// stop SXM polling and the render engine. Also used when a long
    /// interruption ends without a resume (beads_mobilemusic-lir).
    internal func finishGenuineStopTeardown() {
        interruptionTime = nil
        sxmService.stopPolling()
        AudioOutput.shared.stop()
        // Not when a call has only interrupted a track that is to come back.
        if playbackSource == nil, interruptedSource == nil { sleepTimer.playbackStopped() }
    }

    public func playNext() { step(1) }

    public func playPrevious() { step(-1) }

    private func step(_ step: Int) {
        let list = channels.isEmpty ? ProviderManager.shared.channels : channels
        guard let current = currentChannel ?? lastPlayedChannel,
              let index = Self.neighbourIndex(of: current.id, in: list, step: step) else { return }
        channels = list
        play(channel: list[index])
    }

    /// The index `step` (1 or -1) from `id`'s first row in `list`, wrapping, past its copies: one
    /// entry can be in two playlists, so copies can sit side by side (beads_mobilemusic-wu6z).
    nonisolated static func neighbourIndex(of id: String, in list: [Channel], step: Int) -> Int? {
        guard let start = list.firstIndex(where: { $0.id == id }) else { return nil }
        var index = start
        for _ in list.indices {
            index = (index + step + list.count) % list.count
            if list[index].id != id { break }
        }
        return index
    }

    public func updateBufferDuration(_ duration: TimeInterval) {
        let previous = bufferDuration
        bufferDuration = duration
        if abs(previous - duration) > 0.01 {
            log.log("bufferDuration set to \(Int(duration))s (was \(Int(previous))s)", category: .player)
        }
    }

    // MARK: - State Sync

    static let neverPlayedMessage = "This stream couldn't be played."
    /// A library track that failed after audio played (parity-fu3).
    static let playbackErrorMessage = "Playback error"

    /// j41: halt a source that stopped/ended without ever playing audio and
    /// tell the user, instead of silence or a silent auto-advance.
    private func failNeverPlayed() { failPlayback(played: false) }

    /// Halts, no advance: nothing spins, Play reopens the item. The copy says whether it had played.
    private func failPlayback(played: Bool) {
        log.log("VLC \(vlcStateName(mediaPlayer.state)), \(played ? "after playing" : "never played") — halting, no advance", category: .vlcState)
        isActiveSession = false
        // As Android's Playing → Error syncNow(). After the line above: the place, not the dead player's time.
        if audiobookSession != nil, played { syncAudiobookProgress(force: true) }
        stateTimer?.invalidate()
        stateTimer = nil
        endBufferingBackgroundTask()
        isPlaying = false
        isBuffering = false
        error = played ? Self.playbackErrorMessage : Self.neverPlayedMessage
    }

    /// Radio connection ended (.stopped or .ended) before receiving any data —
    /// network unreachable, DNS failure, server not ready, or an Icecast server
    /// at its listener cap closing with an empty body — or dropped after it
    /// played (hrrk, as Android's retryOrFail).  Probe the server with a
    /// lightweight HTTP request before retrying VLC, so we don't burn attempts
    /// on a dead network.
    internal func probeZeroByteRadio() {
        log.log("Radio ended, failed or got no data (VLC \(vlcStateName(mediaPlayer.state))) — probing server reachability, channel=\"\(currentChannel?.name ?? "nil")\"", category: .vlcState)
        isActiveSession = false
        stateTimer?.invalidate()
        stateTimer = nil
        isBuffering = true
        // Claim the guard once, at the true start of a probe chain
        // (probeStartTime nil). Recursive re-probes inside
        // probeAndRetryStream already hold it.
        if probeStartTime == nil, claimReconnectGuard(path: "probe-and-retry") {
            probeStartTime = Date()
            if let channel = currentChannel {
                probeAndRetryStream(for: channel)
            }
        }
    }

    /// Buffering too long with no meaningful data: retry with a smaller buffer
    /// once, then give up.
    internal func retryAfterBufferingTimeout() {
        guard let start = streamStartTime, !hasReceivedData,
              Date().timeIntervalSince(start) > bufferingTimeoutInterval,
              let channel = currentChannel else { return }
        if !isReducedBufferRetry {
            if claimReconnectGuard(path: "watchdog-buffering-timeout") {
                log.log("Buffering timeout (\(Int(bufferingTimeoutInterval))s with no data) — retrying with reduced buffer (\(Int(reducedBufferDuration))s), channel=\"\(channel.name)\"", category: .player)
                isReducedBufferRetry = true
                lastLoggedVLCState = nil
                startStream(for: channel, userInitiated: false)
                releaseReconnectGuard()
            }
        } else {
            log.log("Reduced-buffer retry also timed out — giving up, channel=\"\(channel.name)\"", category: .player)
            isActiveSession = false
            stateTimer?.invalidate()
            stateTimer = nil
            endBufferingBackgroundTask()
            let wasRejoiningLive = rejoiningLive
            discardTimeShift()
            // The network may come back: then it is Back to live, as on Android (beads_mobilemusic-oe4u).
            rejoiningLive = wasRejoiningLive
            timed("giveup: mediaPlayer.stop()") { mediaPlayer.stop() }
            timed("giveup: mediaPlayer.media=nil") { mediaPlayer.media = nil }
            isPlaying = false
            isBuffering = false
            error = "Unable to connect — no data received after multiple attempts. Check your network or provider status."
        }
    }

    /// beads_mobilemusic-6ccp: a streamed book or episode that should be playing has
    /// had nothing from the server and nothing to play for `dataFlowStaleTimeout`,
    /// after it played. Its connection went quiet without closing (Wi-Fi to
    /// cellular, a tunnel): a cut, as on Android, whose system closes such a
    /// connection. libVLC only waits, showing Buffering, and keeps its last bitrates.
    /// Returns when the last data came, or nil.
    private func bookConnectionWentQuiet(_ state: VLCMediaPlayerState) -> Date? {
        guard currentChannel == nil, audiobookSession?.phase == .ready, !hasPlayerEnded,
              let media = mediaPlayer.media, media.url?.isFileURL == false, media.statistics.decodedAudio > 0,
              [.playing, .buffering, .opening].contains(state) else {
            bookIntake = nil
            return nil
        }
        // Followed while it plays too: what was received may play on for long after the last data.
        let now = Date(), bytes = media.statistics.readBytes, frames = VLCAudioCallbackBridge.totalReceivedFrames
        var intake = bookIntake ?? (bytes, frames, now, now)
        if intake.bytes != bytes { (intake.bytes, intake.bytesSince) = (bytes, now) }
        if intake.frames != frames { (intake.frames, intake.framesSince) = (frames, now) }
        bookIntake = intake
        guard VLCAudioCallbackBridge.bufferedFrames == 0,
              now.timeIntervalSince(max(intake.bytesSince, intake.framesSince)) > dataFlowStaleTimeout else { return nil }
        return intake.bytesSince
    }

    /// libVLC is done 1 to 2 s before the listener is. True: not all has been
    /// heard, so nothing next may cut it off yet. syncState() runs again then.
    private func waitForLastOfSound() -> Bool {
        let now = Date()
        let unheard = Double(VLCAudioCallbackBridge.bufferedFrames) / Double(AudioOutput.sampleRate)
        let end = now.addingTimeInterval(unheard + latencyBeforeStop)
        if !hasPlayerEnded {
            hasPlayerEnded = true
            lastSoundEnd = end
            // The output may be running and still take nothing.
            lastSoundDeadline = end.addingTimeInterval(2)
        }
        if unheard > 0 { lastSoundEnd = min(end, lastSoundDeadline) }
        lastSoundCheck?.cancel()
        guard now < lastSoundEnd, AudioOutput.shared.isRunning else { return false }
        let check = DispatchWorkItem { [weak self] in self?.syncState() }
        lastSoundCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + lastSoundEnd.timeIntervalSince(now), execute: check)
        return true
    }

    /// The end of the queue stops the output, with what is still on its way to
    /// the speaker (AirPlay, Bluetooth). Anything else leaves it running.
    private var latencyBeforeStop: TimeInterval {
        guard case .library(let queue, let index) = playbackSource else { return 0 }
        var order = playbackQueue
        guard order.advance(from: index, count: queue.count) == nil else { return 0 }
        return outputLatencyOverride ?? AVAudioSession.sharedInstance().outputLatency
    }

    internal func syncState() {
        guard isActiveSession else { return }
        // The player still has the last item, or is done, and the new one isn't there yet.
        if audiobookSession?.isLoading == true { return }

        // Apply the armed initial audiobook seek once VLC reports it's seekable
        // (f0d). Cheap no-op when nothing is pending.
        if audiobookSession != nil { applyPendingAudiobookSeek() }

        // While riding out a short interruption, VLC's state may fluctuate
        // as iOS silences its audio output.  Don't react to state changes
        // (no probing, no retries, no error handling) until the interruption
        // ends and we can assess VLC's actual health.
        if isRidingOutInterruption { return }

        let vlcIsPlaying = mediaPlayer.isPlaying
        // libVLC goes on to .stopped by itself.
        let vlcState = hasPlayerEnded ? .ended : mediaPlayer.state

        if superviseLiveStream() {
            updateStreamStats()
            updateNowPlayingInfo()
            return
        }

        // VLC reports .buffering state and isPlaying=false continuously
        // for live streams even while audio is actively playing.
        // Use demux bitrate as a reliable indicator of actual playback.
        let hasDataFlow: Bool = {
            guard let media = mediaPlayer.media else { return false }
            let stats = media.statistics
            return stats.demuxBitrate > 0 || stats.inputBitrate > 0
        }()

        // During the initial buffer fill, VLC reports isPlaying=true after
        // ~1.3s when it identifies the stream format, but zero audio frames
        // have been decoded — the 8s network-caching is still filling.
        // Don't declare "playing" until audio frames are actually decoded.
        let audioDecoded = mediaPlayer.media?.statistics.decodedAudio ?? 0
        let awaitingInitialBuffer = streamStartTime != nil && audioDecoded == 0
        // j41: nothing was ever heard from this source.  VLC can reach .playing
        // and then .ended/.stopped at time 0 with no audio output (an MP4 with
        // moov at the end on a server without Range support decodes 0–1 blocks,
        // so decodedAudio alone isn't a reliable signal; played buffers are).
        let neverPlayedAudio = !hasPlayerEnded && (mediaPlayer.media?.statistics.playedAudioBuffers ?? 0) == 0
            && mediaPlayer.time.intValue == 0

        // Track data flow for the silent-dropout watchdog.
        if hasDataFlow || vlcIsPlaying {
            lastDataFlowTime = Date()
            lastActiveDecodedAudio = audioDecoded
        }

        if let lastData = bookConnectionWentQuiet(vlcState) {
            log.log("audiobook: nothing received or to play for \(Int(dataFlowStaleTimeout))s — the connection went quiet", category: .player)
            return audiobookConnectionLost(lastData: lastData)
        }

        // Log when the initial buffer fill completes (awaitingInitialBuffer flips true→false).
        if wasAwaitingInitialBuffer && !awaitingInitialBuffer, let start = streamStartTime {
            let elapsed = Date().timeIntervalSince(start)
            let bytesRead = mediaPlayer.media?.statistics.readBytes ?? 0
            log.log("Initial buffer filled: elapsed=\(String(format: "%.1f", elapsed))s, decodedAudio=\(audioDecoded), readBytes=\(bytesRead), vlcState=\(vlcStateName(vlcState)), isPlaying=\(vlcIsPlaying)", category: .player)
            wasAwaitingInitialBuffer = false
        }

        // Detect mid-stream audio buffer loss (causes audible blips/stutters).
        if let media = mediaPlayer.media, !awaitingInitialBuffer {
            let stats = media.statistics
            let lostDelta = stats.lostAudioBuffers - lastLoggedLostAudioBuffers
            let discDelta = stats.demuxDiscontinuity - lastLoggedDiscontinuity
            if lostDelta > 0 || discDelta > 0 {
                log.log("Buffer underrun: lostAudio=+\(lostDelta) (total=\(stats.lostAudioBuffers)), discontinuity=+\(discDelta) (total=\(stats.demuxDiscontinuity)), played=\(stats.playedAudioBuffers), in=\(Self.kbps(stats.inputBitrate))kbps, demux=\(Self.kbps(stats.demuxBitrate))kbps, read=\(stats.readBytes)B", category: .player)
                lastLoggedLostAudioBuffers = stats.lostAudioBuffers
                lastLoggedDiscontinuity = stats.demuxDiscontinuity
            }
        }

        if (vlcIsPlaying || vlcState == .playing) && !awaitingInitialBuffer {
            isPlaying = true
            isBuffering = false
            error = nil
            endBufferingBackgroundTask()
        } else if hasDataFlow && !awaitingInitialBuffer && (vlcState == .buffering || vlcState == .opening) {
            // VLC says buffering but data is flowing — audio is actually playing
            isPlaying = true
            isBuffering = false
            error = nil
            endBufferingBackgroundTask()
        } else if awaitingInitialBuffer && (vlcIsPlaying || hasDataFlow)
                    && vlcState != .stopped && vlcState != .ended && vlcState != .error {
            // VLC engine is running but no audio decoded yet — still filling
            // the network-caching buffer.  Keep showing buffering state.
            // j41: never for a terminal state — VLC 3 keeps the last stats
            // snapshot after the input ends, so a slow (>~1 s) download still
            // reports inputBitrate > 0 and this branch would spin forever.
            // (A 0-byte stop has 0 bitrate, so the probe path never came here.)
            wasAwaitingInitialBuffer = true
            isBuffering = true
            isPlaying = false
            let bytesRead = mediaPlayer.media?.statistics.readBytes ?? 0
            if bytesRead > 0 { hasReceivedData = true }
        } else if vlcState == .ended || vlcState == .error, reopenAfterSeek() {
            return
        } else {
            switch vlcState {
            case .buffering, .opening:
                isBuffering = true
                // Track when data first arrives
                let bytesRead = mediaPlayer.media?.statistics.readBytes ?? 0
                if bytesRead > 0 { hasReceivedData = true }

                // Silent dropout watchdog: stream was previously playing
                // (has received data, decoded audio frames) but data flow
                // has now stopped without any VLC error or state change.
                // Auto-reconnect after dataFlowStaleTimeout seconds.
                // On the buffered path LiveCapture does the reconnecting.
                if liveStream == nil, hasReceivedData, lastActiveDecodedAudio > 0,
                   let lastFlow = lastDataFlowTime,
                   Date().timeIntervalSince(lastFlow) > dataFlowStaleTimeout,
                   let channel = currentChannel {
                    if claimReconnectGuard(path: "watchdog-silent-dropout") {
                        log.log("Silent dropout detected — no data flow for \(Int(dataFlowStaleTimeout))s after \(lastActiveDecodedAudio) decoded frames, reconnecting channel=\"\(channel.name)\"", category: .player)
                        lastLoggedVLCState = nil
                        isReducedBufferRetry = false
                        startStream(for: channel, userInitiated: false)
                        releaseReconnectGuard()
                    }
                }
                else {
                    retryAfterBufferingTimeout()
                }
            case .paused:
                isPlaying = false
                isBuffering = false
            case .stopped:
                // A fresh player is also .stopped until it opens, even when a
                // fast server's data is already there.
                if Date().timeIntervalSince(playerStartTime) < 2 {
                    isBuffering = true
                } else if currentChannel == nil, playbackSource != nil, neverPlayedAudio,
                   audiobookSession != nil || (mediaPlayer.media?.statistics.readBytes ?? 0) > 0 {
                    // j41: library track / audiobook got data but never played,
                    // or a book file couldn't be opened: Play tries it again.
                    failNeverPlayed()
                } else if currentChannel != nil {
                    isPlaying = false
                    if isActiveSession {
                        let bytesRead = mediaPlayer.media?.statistics.readBytes ?? 0
                        if bytesRead == 0 {
                            probeZeroByteRadio()
                        } else if !neverPlayedAudio, audiobookSession == nil {
                            // hrrk (parity-dgz): played, then dropped — retried as Android's retryOrFail.
                            probeZeroByteRadio()
                        } else {
                            isBuffering = false
                            log.log("VLC stopped unexpectedly after \(bytesRead) bytes, channel=\"\(currentChannel?.name ?? "nil")\"", category: .vlcState)
                            isActiveSession = false
                            stateTimer?.invalidate()
                            stateTimer = nil
                            if neverPlayedAudio { error = Self.neverPlayedMessage }
                        }
                    } else {
                        isBuffering = false
                    }
                }
            case .error where currentChannel != nil && audiobookSession == nil:
                // Every station error is retried, as Android's retryOrFail("Error"): one
                // that couldn't open (same as a 0-byte .stopped), one that failed before
                // a sound (ba2o) and one that played (hrrk, parity-dgz).
                isPlaying = false
                probeZeroByteRadio()
            case .error:
                log.log("VLC ERROR state for channel=\"\(currentChannel?.name ?? "nil")\"", category: .vlcState)
                // parity-fu3: halt, no skip; copy as on Android. Ends the session (ba2o):
                // libVLC's .stopped right after would raise the spinner under the error.
                if !neverPlayedAudio, isSeekCutOff { audiobookConnectionLost() }
                else { failPlayback(played: !neverPlayedAudio) }
            case .ended:
                if !neverPlayedAudio, currentChannel == nil, waitForLastOfSound() { break }
                isPlaying = false
                isBuffering = audiobookSession?.phase == .ended  // what follows is being opened
                if currentChannel != nil, (mediaPlayer.media?.statistics.readBytes ?? 0) == 0 {
                    // Radio ended with 0 bytes (e.g. Icecast at its listener
                    // cap closes with an empty body) — same as a 0-byte .stopped.
                    // isPlaying/isBuffering were reset above; the probe re-raises
                    // the spinner.
                    probeZeroByteRadio()
                } else if neverPlayedAudio {
                    // j41: a source "ended" without ever playing — report it
                    // instead of silently skipping ahead (or, for radio, going
                    // quiet with nothing on screen).
                    failNeverPlayed()
                } else if audiobookSession != nil, !isAtEndOfItem {
                    audiobookConnectionLost()
                } else if openingGeneration != playbackGeneration, sleepTimerTakesEndOfItem() {
                    break
                } else if audiobookSession != nil {
                    // Audiobookshelf E2: a book file finished — chain to the next
                    // file on the global timeline, or close the session at end.
                    audiobookFileEnded()
                    isBuffering = isActiveSession && audiobookSession != nil
                } else if case .library = playbackSource {
                    // d6q.3: Library track reached natural end-of-media.
                    //
                    // Branch on playbackSource so radio streams are never
                    // touched here.  Radio .ended does not fall through to
                    // `default` (Swift cases don't fall through): a 0-byte end
                    // probes and retries (above); one that never played hits
                    // the j41 never-played branch; one after real playback
                    // is retried by the currentChannel branch below (hrrk).
                    //
                    // Runaway-advance guard: we call advance() ONLY on
                    // .ended (genuine track completion), never on .error or
                    // .stopped.  If a track fails to start, VLC will report
                    // .stopped or .error — those branches leave the queue
                    // halted (with an error message when nothing ever played,
                    // j41).  An .ended with no audio played is caught by the
                    // never-played branch above.  See the advance()
                    // doc-comment for the full guard rationale.
                    //
                    // 65x.1: Natural end-of-track counts as sufficient play;
                    // fire the submission scrobble if not already sent.
                    if let track = currentTrack, let api = queueAPI {
                        fireSubmissionScrobbleIfNeeded(trackID: track.id, via: api)
                    }
                    log.log("Library track ended naturally — auto-advancing queue (d6q.3)", category: .player)
                    advance()
                } else if currentChannel != nil {
                    // hrrk (parity-dgz): a live stream doesn't end — retried as Android's retryOrFail("Stream ended").
                    probeZeroByteRadio()
                }
            default:
                break
            }
        }

        if isPlaying {
            finishRejoiningLive()
            movingOnSince = nil
            let since = playingSince ?? Date()
            playingSince = since
            if Date().timeIntervalSince(since) >= 30 { vlcZeroByteRetryCount = 0 }
        } else {
            playingSince = nil
        }

        // 65x.1: Scrobble submission threshold check — library only.
        // Runs every timer tick so even a final tick just before .ended can
        // satisfy the threshold.  The `scrobbler.submissionSent` guard ensures
        // exactly one submission per track play.
        if case .library = playbackSource,
           let track = currentTrack,
           let api = queueAPI,
           isPlaying {
            let elapsed = Double(mediaPlayer.time.intValue > 0 ? mediaPlayer.time.intValue : 0) / 1000.0
            let duration: Double? = {
                let vlcMs = mediaPlayer.media?.length.intValue ?? 0
                if vlcMs > 0 { return Double(vlcMs) / 1000.0 }
                if let d = track.duration, d > 0 { return Double(d) }
                return nil
            }()
            if AudioPlayerService.scrobbleShouldSubmit(elapsed: elapsed, duration: duration) {
                fireSubmissionScrobbleIfNeeded(trackID: track.id, via: api)
            }
        }

        updateStreamStats()
        // Dispatch to the correct now-playing updater based on playback mode.
        if audiobookSession != nil {
            tickAudiobook()
            updateNowPlayingInfoForAudiobook()
        } else if currentTrack != nil {
            updateNowPlayingInfoForTrack()
        } else {
            updateNowPlayingInfo()
        }

        // Adaptive timer: background → very slow once it plays, stable play → slow, transitions → fast.
        // Audiobooks keep the fast poll while foregrounded so the primary
        // elapsed-time + scrubber advance smoothly (bug 4xw.2) — the slow 3s
        // poll made audiobookGlobalTime jump only every few seconds.
        if isInBackground, !isOpening {
            adjustPollRate(to: backgroundPollInterval)
        } else if audiobookSession != nil {
            adjustPollRate(to: fastPollInterval)
        } else if isPlaying && !isBuffering && error == nil {
            adjustPollRate(to: slowPollInterval)
        } else {
            adjustPollRate(to: fastPollInterval)
        }
    }

    // MARK: - Stream Stats

    /// libVLC counts bytes per microsecond.
    static func kbps(_ rate: Float) -> Double { (Double(rate) * 80_000).rounded() / 10 }

    private func updateStreamStats() {
        guard currentChannel != nil else {
            if !statusText.isEmpty { statusText = "" }
            if streamBitrateKbps != 0 { streamBitrateKbps = 0 }
            return
        }

        if let media = mediaPlayer.media {
            let stats = media.statistics
            let currentKbps = Self.kbps(stats.demuxBitrate)

            if currentKbps > 1 {
                // Smooth with EMA so initial buffer-fill spikes settle.
                // Round to integer to avoid publishing micro-changes.
                let newKbps: Double
                if streamBitrateKbps < 1 {
                    newKbps = currentKbps
                } else {
                    newKbps = streamBitrateKbps * 0.8 + currentKbps * 0.2
                }
                let rounded = (newKbps * 10).rounded() / 10
                if abs(rounded - streamBitrateKbps) >= 0.5 {
                    streamBitrateKbps = rounded
                }
            }
        }

        let newText: String
        if let timeShiftStatus {
            newText = TimeShift.statusLine(timeShiftStatus)
        } else if isBuffering {
            newText = "Buffering... (cache: \(Int(bufferDuration))s)"
        } else if isPlaying {
            if streamBitrateKbps > 1 {
                let formatted = streamBitrateKbps >= 1000
                    ? String(format: "%.1f Mbps", streamBitrateKbps / 1000)
                    : "\(Int(streamBitrateKbps)) kbps"
                newText = "Live \u{00B7} \(formatted)"
            } else {
                newText = "Live"
            }
        } else {
            newText = ""
        }
        if statusText != newText { statusText = newText }
    }

}
